// macOS 27 System Settings 第三方 .prefPane 二次切回零重启无缝承载（halo_prefpane_heal.m）
//
// 根因说明：macOS 27.3 的 System Settings 在同一窗口从第三方 .prefPane 切走（didUnselect）
// 再切回时，苹果自身 PrefPaneModel.reloadMainView 不会重新挂载 legacyLoader-arm64 远程视图，
// 右侧 AXScrollArea 变空（黑屏）。
//
// 零掉帧三层同步架构：
// 1. 状态判定层（低频 / AXObserver 事件驱动）：仅在 System Settings 位于 Halo 页且右侧 AXScrollArea 为空时挂载；
// 2. HID 零延迟同步层（只读被动 CGEventTap，kCGHIDEventTap + kCGEventTapOptionListenOnly）：
//    仅在贴合面板可见时启用。用户按住 System Settings 标题栏拖动时，在 HID 鼠标事件进入 WindowServer 的
//    同一微秒内按 (winStart + mouseDelta) 同步平移 HaloMirrorPanel（抢在当帧 VSync 之前提交），
//    彻底消除跨进程轮询必然产生的 1~2 帧相位差与 30fps 抖动感；
// 3. VSync 校验层（CADisplayLink 60~120Hz）：仅在拖停/缩放/撞边时以单窗 CGWindowListCopyWindowInfo
//    （实测 0.16ms/次）逐像素校准，静置 24 帧自动挂起 0% CPU。

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#include <stdbool.h>
#include <sys/stat.h>
#include <unistd.h>

extern void halo_native_log(const char *msg_utf8);
extern void halo_snap_yield_adjacent_for_wide_window(int32_t owner_pid, double x, double y, double w, double h);

static NSString *const kSystemSettingsBid = @"com.apple.systempreferences";
static NSString *const kHaloBid           = @"com.halo.desktop";
static NSString *const kPrefPaneBid       = @"com.halo.desktop.prefpane";

typedef NS_ENUM(NSInteger, HaloMirrorDragMode) {
    HaloMirrorDragNone = 0,
    HaloMirrorDragMoveCandidate,
    HaloMirrorDragMoveActive,
    HaloMirrorDragResize,
};

static NSString *HaloPrefPanePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/PreferencePanes/Halo.prefPane"];
}

/// 加载 `~/Library/PreferencePanes/Halo.prefPane` 前的强制安全校验：
/// 1. 路径归属与防符号链接逃逸 + 仅允许当前用户所有且不可组/全局写；
/// 2. `SecStaticCodeCheckValidity` 校验代码签名完整性；
/// 3. 要求签名标识匹配 `com.halo.desktop.prefpane`；
/// 4. 若当前 `Halo.app` 具有非空 Team ID，严格要求 `.prefPane` 的 Team ID 一致（杜绝 TCC 提权加载第三方 bundle）。
static BOOL HaloVerifyPrefPaneSignature(NSString *bundlePath) {
    if (bundlePath.length == 0) return NO;
    NSString *expectedDir = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/PreferencePanes"] stringByResolvingSymlinksInPath];
    NSString *resolved = [bundlePath stringByResolvingSymlinksInPath];
    if (![[resolved stringByDeletingLastPathComponent] isEqualToString:expectedDir]) {
        halo_native_log("prefpane security: rejected symlink/path escape outside ~/Library/PreferencePanes");
        return NO;
    }

    struct stat st;
    if (lstat(bundlePath.fileSystemRepresentation, &st) != 0 || S_ISLNK(st.st_mode)) {
        halo_native_log("prefpane security: rejected missing or symlinked prefPane");
        return NO;
    }
    if (st.st_uid != geteuid() || (st.st_mode & 0022) != 0) {
        halo_native_log("prefpane security: rejected unsafe ownership/permissions on Halo.prefPane");
        return NO;
    }

    NSString *exePath = [resolved stringByAppendingPathComponent:@"Contents/MacOS/HaloPrefPane"];
    struct stat exeSt;
    if (lstat(exePath.fileSystemRepresentation, &exeSt) != 0 || S_ISLNK(exeSt.st_mode)
        || exeSt.st_uid != geteuid() || (exeSt.st_mode & 0022) != 0) {
        halo_native_log("prefpane security: rejected unsafe executable inside Halo.prefPane");
        return NO;
    }

    SecStaticCodeRef paneCode = NULL;
    NSURL *url = [NSURL fileURLWithPath:resolved];
    OSStatus status = SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &paneCode);
    if (status != errSecSuccess || !paneCode) {
        halo_native_log("prefpane security: SecStaticCodeCreateWithPath failed");
        return NO;
    }

    status = SecStaticCodeCheckValidity(paneCode, kSecCSStrictValidate, NULL);
    if (status != errSecSuccess) {
        CFRelease(paneCode);
        halo_native_log("prefpane security: code signature validation failed");
        return NO;
    }

    CFDictionaryRef paneInfo = NULL;
    status = SecCodeCopySigningInformation(paneCode, kSecCSSigningInformation, &paneInfo);
    CFRelease(paneCode);
    if (status != errSecSuccess || !paneInfo) {
        halo_native_log("prefpane security: failed to inspect signing information");
        return NO;
    }

    NSDictionary *paneDict = (__bridge_transfer NSDictionary *)paneInfo;
    NSString *paneId = paneDict[(__bridge NSString *)kSecCodeInfoIdentifier];
    NSString *paneTeam = paneDict[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
    if (![paneId isKindOfClass:[NSString class]] || ![paneId isEqualToString:kPrefPaneBid]) {
        halo_native_log("prefpane security: bundle signing identifier mismatch");
        return NO;
    }

    // 读取宿主 Halo.app 自身的 Team ID：正式签名下必须完全一致；ad-hoc 本地开发构建则要求同样无第三方 Team 混装。
    NSString *selfTeam = nil;
    SecCodeRef selfCode = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &selfCode) == errSecSuccess && selfCode) {
        SecStaticCodeRef selfStatic = NULL;
        if (SecCodeCopyStaticCode(selfCode, kSecCSDefaultFlags, &selfStatic) == errSecSuccess && selfStatic) {
            CFDictionaryRef selfInfo = NULL;
            if (SecCodeCopySigningInformation(selfStatic, kSecCSSigningInformation, &selfInfo) == errSecSuccess && selfInfo) {
                NSDictionary *selfDict = (__bridge_transfer NSDictionary *)selfInfo;
                id t = selfDict[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
                if ([t isKindOfClass:[NSString class]] && ((NSString *)t).length > 0) {
                    selfTeam = (NSString *)t;
                }
            }
            CFRelease(selfStatic);
        }
        CFRelease(selfCode);
    }

    if (selfTeam.length > 0) {
        if (![paneTeam isKindOfClass:[NSString class]] || ![paneTeam isEqualToString:selfTeam]) {
            halo_native_log("prefpane security: Team ID mismatch with Halo.app, refusing dynamic load");
            return NO;
        }
    } else if ([paneTeam isKindOfClass:[NSString class]] && paneTeam.length > 0) {
        halo_native_log("prefpane security: ad-hoc Halo.app refusing third-party Team ID prefpane");
        return NO;
    }
    return YES;
}

static NSString *HaloPrefPaneState(void) {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@".halo/prefpane-state"];
    NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

static void HaloClearPrefPaneState(void) {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@".halo/prefpane-state"];
    [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
}

// ── AX 工具（仅在切页/首次贴合时使用，绝不在拖动热路径遍历） ────────────────

static NSString *PrefHealAXStr(AXUIElementRef el, CFStringRef attr) {
    if (!el) return @"";
    AXUIElementSetMessagingTimeout(el, 0.25f);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return @"";
    NSString *res = @"";
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)val copy];
    }
    CFRelease(val);
    return res;
}

static BOOL PrefHealAXRect(AXUIElementRef el, CGRect *outRect) {
    if (!el || !outRect) return NO;
    AXUIElementSetMessagingTimeout(el, 0.25f);
    CFTypeRef pv = NULL, sv = NULL;
    CGPoint pt = CGPointZero;
    CGSize sz = CGSizeZero;
    BOOL okP = (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pv) == kAXErrorSuccess && pv &&
                CFGetTypeID(pv) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)pv, kAXValueCGPointType, &pt));
    BOOL okS = (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &sv) == kAXErrorSuccess && sv &&
                CFGetTypeID(sv) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)sv, kAXValueCGSizeType, &sz));
    if (pv) CFRelease(pv);
    if (sv) CFRelease(sv);
    if (!okP || !okS) return NO;
    *outRect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
    return YES;
}

static BOOL PrefHealFindRightScrollArea(AXUIElementRef el, CGRect winRect, int depth, CGRect *outBox, NSUInteger *outChildCount) {
    if (!el || depth > 8) return NO;
    AXUIElementSetMessagingTimeout(el, 0.25f);
    NSString *role = PrefHealAXStr(el, kAXRoleAttribute);
    if ([role isEqualToString:@"AXOutline"]) return NO;

    CGRect box = CGRectZero;
    if ([role isEqualToString:@"AXScrollArea"] && PrefHealAXRect(el, &box)) {
        if (box.origin.x >= winRect.origin.x + 200.0 && box.size.width >= 320.0 && box.size.height >= 260.0) {
            if (outBox) *outBox = box;
            NSUInteger count = 0;
            CFTypeRef ch = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &ch) == kAXErrorSuccess && ch) {
                if (CFGetTypeID(ch) == CFArrayGetTypeID()) {
                    NSArray *arr = (__bridge NSArray *)ch;
                    for (id item in arr) {
                        NSString *cr = PrefHealAXStr((__bridge AXUIElementRef)item, kAXRoleAttribute);
                        if (cr.length > 0 && ![cr isEqualToString:@"AXScrollBar"]) count++;
                    }
                }
                CFRelease(ch);
            }
            if (outChildCount) *outChildCount = count;
            return YES;
        }
    }

    CFTypeRef chVal = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &chVal) != kAXErrorSuccess || !chVal) return NO;
    BOOL found = NO;
    if (CFGetTypeID(chVal) == CFArrayGetTypeID()) {
        NSArray *arr = (__bridge NSArray *)chVal;
        NSUInteger limit = MIN(arr.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < limit; i++) {
            if (PrefHealFindRightScrollArea((__bridge AXUIElementRef)arr[i], winRect, depth + 1, outBox, outChildCount)) {
                found = YES;
                break;
            }
        }
    }
    CFRelease(chVal);
    return found;
}

// ── CGWindowServer 极速单窗查询（实测 ~0.16ms/次） ────────────────────────

static CGWindowID PrefHealFindSystemSettingsWindowID(pid_t ssPid, CGRect expectedRect) {
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return kCGNullWindowID;
    NSArray *arr = (__bridge_transfer NSArray *)list;

    CGWindowID bestID = kCGNullWindowID;
    CGFloat bestScore = 1e9;
    for (NSDictionary *info in arr) {
        NSNumber *pid = info[(id)kCGWindowOwnerPID];
        if (!pid || pid.intValue != ssPid) continue;
        NSNumber *layer = info[(id)kCGWindowLayer];
        if (!layer || layer.integerValue != 0) continue;
        NSDictionary *bd = info[(id)kCGWindowBounds];
        CGRect r = CGRectZero;
        if (!bd || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &r)) continue;
        if (r.size.width < 500.0 || r.size.height < 360.0) continue;

        CGFloat score = fabs(r.origin.x - expectedRect.origin.x) + fabs(r.origin.y - expectedRect.origin.y) +
                        fabs(r.size.width - expectedRect.size.width) + fabs(r.size.height - expectedRect.size.height);
        if (score < bestScore) {
            bestScore = score;
            bestID = (CGWindowID)[info[(id)kCGWindowNumber] unsignedIntValue];
        }
    }
    return bestID;
}

static BOOL PrefHealQueryWindowBounds(CGWindowID wid, CGRect *outRect, BOOL *outOnScreen) {
    if (wid == kCGNullWindowID || !outRect) return NO;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid);
    if (!list) return NO;
    NSArray *arr = (__bridge_transfer NSArray *)list;
    NSDictionary *info = arr.firstObject;
    if (!info) return NO;
    if (outOnScreen) {
        NSNumber *on = info[(id)kCGWindowIsOnscreen];
        *outOnScreen = on ? on.boolValue : YES;
    }
    NSDictionary *bd = info[(id)kCGWindowBounds];
    if (!bd) return NO;
    return CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, outRect);
}

static CGFloat PrefHealMenuBarBottomCGForPoint(CGPoint cgPt) {
    NSScreen *primary = NSScreen.screens.firstObject;
    CGFloat primaryH = primary ? primary.frame.size.height : 956.0;
    NSPoint cocoaPt = NSMakePoint(cgPt.x, primaryH - cgPt.y);
    NSScreen *screen = primary;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(cocoaPt, s.frame)) {
            screen = s;
            break;
        }
    }
    if (!screen) return 25.0;
    return primaryH - NSMaxY(screen.visibleFrame);
}

// ── 精准匹配 macOS 27 System Settings 右侧内容区底色（深色 & 浅色纯白） ─────

@interface HaloMirrorSurfaceView : NSView
@end

@implementation HaloMirrorSurfaceView
- (BOOL)wantsUpdateLayer { return YES; }
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:YES];
}
- (void)updateLayer {
    BOOL isDark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]] isEqualToString:NSAppearanceNameDarkAqua];
    self.layer.cornerRadius = 12.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.maskedCorners = kCALayerMaxXMinYCorner; // 仅右下角贴合系统设置窗体圆角
    self.layer.masksToBounds = YES;
    // 实测取色：macOS 27 System Settings 右侧底色在深色模式为 RGB(31,30,36)，浅色模式为纯白 RGB(255,255,255)
    self.layer.backgroundColor = isDark
        ? [NSColor colorWithSRGBRed:0.1216 green:0.1176 blue:0.1412 alpha:1.0].CGColor
        : [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0].CGColor;
}
@end

@interface HaloMirrorPanel : NSPanel
@end

@implementation HaloMirrorPanel
- (BOOL)canBecomeKeyWindow { return YES; }
@end

// ── 主控制器：AXObserver 状态判定 + HID 零延迟锁帧 + VSync 校准 ────────────

@interface HaloPrefPaneHealer : NSObject
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (void)openCleanly;
- (void)handleAXNotification:(CFStringRef)notif;
- (void)handleHIDEvent:(CGEventRef)event type:(CGEventType)type;
@end

static void HaloSSAXCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)observer; (void)element;
    HaloPrefPaneHealer *selfRef = (__bridge HaloPrefPaneHealer *)refcon;
    if (selfRef) {
        [selfRef handleAXNotification:notification];
    }
}

static CGEventRef HaloMirrorHIDTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *userInfo) {
    (void)proxy;
    HaloPrefPaneHealer *selfRef = (__bridge HaloPrefPaneHealer *)userInfo;
    if (!selfRef) return event;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        [selfRef handleHIDEvent:NULL type:type];
        return event;
    }
    [selfRef handleHIDEvent:event type:type];
    return event;
}

@implementation HaloPrefPaneHealer {
    BOOL _started;
    pid_t _observedPID;
    AXObserverRef _axObserver;
    AXUIElementRef _observedApp;

    NSBundle *_prefBundle;
    Class _factoryClass;
    HaloMirrorPanel *_mirrorPanel;
    HaloMirrorSurfaceView *_surfaceView;
    NSView *_settingsView;
    BOOL _mirrorShown;

    // 窗口几何与 VSync
    CGWindowID _ssWindowID;
    CGFloat _insetLeft;
    CGFloat _insetTop;
    CGFloat _insetRight;
    CGFloat _insetBottom;
    NSRect _lastAppliedFrame;
    id _displayLink;
    NSInteger _idleTicks;

    // HID 零延迟拖动锁帧状态（只读监听，绝不拦截事件）
    CFMachPortRef _hidTap;
    CFRunLoopSourceRef _hidTapSource;
    HaloMirrorDragMode _dragMode;
    CGPoint _dragMouseStart;
    CGRect _dragWinStart;
    CGPoint _grabOffset;
    BOOL _dragVerifiedMoving;
    NSInteger _unverifiedDragPackets;
    CFTimeInterval _lastHIDDragTime;

    NSTimer *_stateWatchTimer;
    id _fallbackClickMonitor;
    CGRect _lastYieldedRect;
    CFTimeInterval _emptyRightSince;
}

+ (instancetype)shared {
    static HaloPrefPaneHealer *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HaloPrefPaneHealer alloc] init];
    });
    return inst;
}

- (void)start {
    if (_started) return;
    _started = YES;
    _insetLeft = 232.0;
    _insetTop = 52.0;
    _insetRight = 0.0;
    _insetBottom = 0.0;

    NSNotificationCenter *wnc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wnc addObserver:self selector:@selector(onWorkspaceAppChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    [wnc addObserver:self selector:@selector(onWorkspaceAppTerminated:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [wnc addObserver:self selector:@selector(onActiveSpaceChanged:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];

    // 侧边栏切换检测（鼠标抬起后复核当前是否在 Halo 页）
    __weak HaloPrefPaneHealer *weakSelf = self;
    _fallbackClickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseUp
                                                                   handler:^(NSEvent *e) {
        (void)e;
        HaloPrefPaneHealer *strong = weakSelf;
        if (!strong || !strong->_started) return;
        NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
        NSString *bid = front.bundleIdentifier ?: @"";
        if (![bid isEqualToString:kSystemSettingsBid] && ![bid isEqualToString:kHaloBid]) {
            if (strong->_mirrorShown) [strong hideMirror];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [strong syncMirrorStateNow];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.42 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [strong syncMirrorStateNow];
        });
    }];

    [self attachObserverIfNeeded];
    [self updateStateWatchTimer];
}

- (void)stop {
    _started = NO;
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    if (_fallbackClickMonitor) {
        [NSEvent removeMonitor:_fallbackClickMonitor];
        _fallbackClickMonitor = nil;
    }
    [_stateWatchTimer invalidate];
    _stateWatchTimer = nil;
    [self detachObserver];
    [self hideMirror];
}

// ── 只读被动 HID EventTap（仅在贴合窗显示期间挂载，隐藏时彻底摘除） ──────────

- (void)installHIDTapIfNeeded {
    if (_hidTap || !AXIsProcessTrusted()) return;
    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown)
        | CGEventMaskBit(kCGEventLeftMouseDragged)
        | CGEventMaskBit(kCGEventLeftMouseUp);
    CFMachPortRef tap = CGEventTapCreate(
        kCGHIDEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionListenOnly,
        mask,
        HaloMirrorHIDTapCallback,
        (__bridge void *)self
    );
    if (!tap) return;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (!src) {
        CFRelease(tap);
        return;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    _hidTap = tap;
    _hidTapSource = src;
}

- (void)removeHIDTap {
    _dragMode = HaloMirrorDragNone;
    _dragVerifiedMoving = NO;
    if (_hidTap) {
        CGEventTapEnable(_hidTap, false);
    }
    if (_hidTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _hidTapSource, kCFRunLoopCommonModes);
        CFRelease(_hidTapSource);
        _hidTapSource = NULL;
    }
    if (_hidTap) {
        CFMachPortInvalidate(_hidTap);
        CFRelease(_hidTap);
        _hidTap = NULL;
    }
}

- (void)handleHIDEvent:(CGEventRef)event type:(CGEventType)type {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (_hidTap && _mirrorShown) CGEventTapEnable(_hidTap, true);
        return;
    }
    if (!_mirrorShown || !_mirrorPanel || _ssWindowID == kCGNullWindowID || !event) return;

    CGPoint mpt = CGEventGetLocation(event);

    if (type == kCGEventLeftMouseDown) {
        _dragMode = HaloMirrorDragNone;
        _dragVerifiedMoving = NO;
        _unverifiedDragPackets = 0;
        _lastHIDDragTime = 0;

        CGRect winR = CGRectZero;
        BOOL onScreen = YES;
        if (!PrefHealQueryWindowBounds(_ssWindowID, &winR, &onScreen) || !onScreen) return;

        // 仅当按下落在 System Settings 窗口范围内才进入拖动追踪
        if (!CGRectContainsPoint(CGRectInset(winR, -6.0, -6.0), mpt)) return;

        // 落在贴合面板右侧内容区（正文交互）→ 不作为拖窗
        CGRect mirrorCG = CGRectMake(
            winR.origin.x + _insetLeft,
            winR.origin.y + _insetTop,
            MAX(320.0, winR.size.width - _insetLeft - _insetRight),
            MAX(260.0, winR.size.height - _insetTop - _insetBottom)
        );
        if (CGRectContainsPoint(CGRectInset(mirrorCG, 6.0, 6.0), mpt)) return;

        // 判断是窗边缩放还是顶部标题栏拖移
        BOOL onResizeEdge = (fabs(mpt.x - CGRectGetMinX(winR)) <= 8.0 ||
                             fabs(mpt.x - CGRectGetMaxX(winR)) <= 8.0 ||
                             fabs(mpt.y - CGRectGetMinY(winR)) <= 6.0 ||
                             fabs(mpt.y - CGRectGetMaxY(winR)) <= 8.0);
        if (onResizeEdge) {
            _dragMode = HaloMirrorDragResize;
            [self wakeDisplayLink];
            return;
        }

        // 标题栏（避开红黄绿交通灯与左上角前进后退按钮）
        BOOL inTitlebar = (mpt.y >= winR.origin.y && mpt.y <= winR.origin.y + _insetTop + 4.0);
        BOOL onTrafficLights = (mpt.x < winR.origin.x + 76.0);
        BOOL onNavButtons = (mpt.x >= winR.origin.x + _insetLeft + 4.0 && mpt.x <= winR.origin.x + _insetLeft + 84.0);
        if (inTitlebar && !onTrafficLights && !onNavButtons) {
            _dragMode = HaloMirrorDragMoveCandidate;
            _dragMouseStart = mpt;
            _dragWinStart = winR;
            _grabOffset = CGPointMake(winR.origin.x - mpt.x, winR.origin.y - mpt.y);
            [self wakeDisplayLink];
        }
        return;
    }

    if (type == kCGEventLeftMouseDragged) {
        // 非拖窗/非缩放的普通拖拽（如点击设置项或在其它窗口划选）直接放行，避免 1000Hz 查 CGWindowList。
        if (_dragMode == HaloMirrorDragNone) {
            return;
        }
        _lastHIDDragTime = CACurrentMediaTime();
        [self wakeDisplayLink];

        if (_dragMode == HaloMirrorDragMoveCandidate) {
            if (hypot(mpt.x - _dragMouseStart.x, mpt.y - _dragMouseStart.y) < 1.5) return;
            _dragMode = HaloMirrorDragMoveActive;
        }

        if (_dragMode == HaloMirrorDragMoveActive) {
            // 至少经过 3 个拖拽包后，确认一次 WindowServer 是否真的开始移动窗口（排除不可拖动区划动，同时防止首个快滑包误判）
            if (!_dragVerifiedMoving) {
                _unverifiedDragPackets++;
                CGRect liveR = CGRectZero;
                BOOL onScreen = YES;
                if (PrefHealQueryWindowBounds(_ssWindowID, &liveR, &onScreen) && onScreen) {
                    CGFloat winMoved = hypot(liveR.origin.x - _dragWinStart.origin.x, liveR.origin.y - _dragWinStart.origin.y);
                    if (winMoved >= 1.5) {
                        _dragVerifiedMoving = YES;
                        CGFloat mouseMovedX = mpt.x - _dragMouseStart.x;
                        CGFloat mouseMovedY = mpt.y - _dragMouseStart.y;
                        CGFloat errX = (liveR.origin.x - _dragWinStart.origin.x) - mouseMovedX;
                        CGFloat errY = (liveR.origin.y - _dragWinStart.origin.y) - mouseMovedY;
                        if (fabs(errX) <= 3.0) _grabOffset.x += errX;
                        if (fabs(errY) <= 3.0) _grabOffset.y += errY;
                    } else if (_unverifiedDragPackets >= 4 && hypot(mpt.x - _dragMouseStart.x, mpt.y - _dragMouseStart.y) >= 24.0) {
                        // 连续多帧且拖过 24pt 窗口仍纹丝不动 → 并非拖窗，立即退回精确同步
                        _dragMode = HaloMirrorDragNone;
                        [self fastSyncGeometryNow];
                        return;
                    }
                }
            }

            // 同帧零延迟预测位置（与 WindowServer 拖窗共享同一颗 HID 鼠标坐标，0 帧相位差）
            CGFloat topLimit = PrefHealMenuBarBottomCGForPoint(mpt);
            CGFloat predX = round(mpt.x + _grabOffset.x);
            CGFloat predY = round(MAX(topLimit, mpt.y + _grabOffset.y));
            CGRect predWin = CGRectMake(predX, predY, _dragWinStart.size.width, _dragWinStart.size.height);
            [self applyMirrorGeometryForWindowBounds:predWin];
            return;
        }

        // 仅在确认的 HaloMirrorDragResize 期间走单窗查询
        [self fastSyncGeometryNow];
        return;
    }

    if (type == kCGEventLeftMouseUp) {
        BOOL wasActive = (_dragMode != HaloMirrorDragNone);
        _dragMode = HaloMirrorDragNone;
        _dragVerifiedMoving = NO;
        _lastHIDDragTime = 0;
        if (wasActive) {
            [self fastSyncGeometryNow];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.025 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self->_mirrorShown) [self fastSyncGeometryNow];
            });
        }
        return;
    }
}

// ── 状态监控与 AXObserver ────────────────────────────────────────────────

- (void)updateStateWatchTimer {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    NSString *bid = front.bundleIdentifier ?: @"";
    BOOL ssActive = [bid isEqualToString:kSystemSettingsBid] || ([bid isEqualToString:kHaloBid] && _mirrorShown);
    if (ssActive && _started) {
        if (!_stateWatchTimer) {
            __weak HaloPrefPaneHealer *weakSelf = self;
            _stateWatchTimer = [NSTimer scheduledTimerWithTimeInterval:0.30 repeats:YES block:^(NSTimer * _Nonnull t) {
                (void)t;
                HaloPrefPaneHealer *strong = weakSelf;
                if (!strong) return;
                if (strong->_mirrorShown && (strong->_dragMode != HaloMirrorDragNone || ([NSEvent pressedMouseButtons] & 1) != 0)) return;
                [strong syncMirrorStateNow];
            }];
        }
    } else {
        [_stateWatchTimer invalidate];
        _stateWatchTimer = nil;
    }
}

- (void)onWorkspaceAppChanged:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    NSString *bid = app.bundleIdentifier ?: @"";
    if ([bid isEqualToString:kSystemSettingsBid]) {
        [self attachObserverIfNeeded];
        [self updateStateWatchTimer];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self syncMirrorStateNow];
        });
    } else if (![bid isEqualToString:kHaloBid]) {
        [self hideMirror];
        [self updateStateWatchTimer];
    }
}

- (void)onWorkspaceAppTerminated:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if ([app.bundleIdentifier isEqualToString:kSystemSettingsBid]) {
        [self detachObserver];
        [self hideMirror];
        HaloClearPrefPaneState();
    }
}

- (void)onActiveSpaceChanged:(NSNotification *)note {
    (void)note;
    if (!_started) return;
    if (_mirrorShown) {
        [self fastSyncGeometryNow];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self syncMirrorStateNow];
    });
}

- (void)attachObserverIfNeeded {
    if (!AXIsProcessTrusted()) return;
    NSRunningApplication *ss = [NSRunningApplication runningApplicationsWithBundleIdentifier:kSystemSettingsBid].firstObject;
    if (!ss) {
        [self detachObserver];
        return;
    }
    if (_observedPID == ss.processIdentifier && _axObserver) return;

    [self detachObserver];
    AXObserverRef obs = NULL;
    if (AXObserverCreate(ss.processIdentifier, HaloSSAXCallback, &obs) != kAXErrorSuccess || !obs) return;

    AXUIElementRef appEl = AXUIElementCreateApplication(ss.processIdentifier);
    CFStringRef notifs[] = {
        kAXTitleChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMovedNotification,
        kAXResizedNotification,
        kAXWindowMiniaturizedNotification,
        kAXUIElementDestroyedNotification,
    };
    for (size_t i = 0; i < sizeof(notifs) / sizeof(notifs[0]); i++) {
        AXObserverAddNotification(obs, appEl, notifs[i], (__bridge void *)self);
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);

    _observedPID = ss.processIdentifier;
    _axObserver = obs;
    _observedApp = appEl;
}

- (void)detachObserver {
    if (_axObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(_axObserver), kCFRunLoopCommonModes);
        CFRelease(_axObserver);
        _axObserver = NULL;
    }
    if (_observedApp) {
        CFRelease(_observedApp);
        _observedApp = NULL;
    }
    _observedPID = 0;
    _ssWindowID = kCGNullWindowID;
}

- (void)handleAXNotification:(CFStringRef)notif {
    if (CFEqual(notif, kAXWindowMiniaturizedNotification) || CFEqual(notif, kAXUIElementDestroyedNotification)) {
        [self hideMirror];
        return;
    }
    if (CFEqual(notif, kAXMovedNotification) || CFEqual(notif, kAXResizedNotification)) {
        // HID 主动锁帧拖动期间跳过滞后的 AXMoved，避免把预测位置往回拽产生抖动
        if (_dragMode == HaloMirrorDragMoveActive) return;
        if (_mirrorShown && _ssWindowID != kCGNullWindowID) {
            [self wakeDisplayLink];
            [self fastSyncGeometryNow];
            return;
        }
    }
    [self syncMirrorStateNow];
}

// ── VSync 60~120Hz 校准引擎 ──────────────────────────────────────────────

- (void)startDisplayLinkIfNeeded {
    if (!_displayLink && _mirrorPanel) {
        SEL dlSel = NSSelectorFromString(@"displayLinkWithTarget:selector:");
        if ([_mirrorPanel respondsToSelector:dlSel]) {
            id (*fn)(id, SEL, id, SEL) = (id (*)(id, SEL, id, SEL))[_mirrorPanel methodForSelector:dlSel];
            id dl = fn(_mirrorPanel, dlSel, self, @selector(onDisplayLinkTick:));
            if (dl) {
                SEL addSel = NSSelectorFromString(@"addToRunLoop:forMode:");
                if ([dl respondsToSelector:addSel]) {
                    void (*addFn)(id, SEL, NSRunLoop *, NSRunLoopMode) = (void (*)(id, SEL, NSRunLoop *, NSRunLoopMode))[dl methodForSelector:addSel];
                    addFn(dl, addSel, [NSRunLoop mainRunLoop], NSRunLoopCommonModes);
                }
                _displayLink = dl;
            }
        }
    }
    _idleTicks = 0;
    if (_displayLink) {
        [_displayLink setValue:@NO forKey:@"paused"];
    }
}

- (void)wakeDisplayLink {
    _idleTicks = 0;
    if (_displayLink) {
        [_displayLink setValue:@NO forKey:@"paused"];
    } else if (_mirrorShown) {
        [self startDisplayLinkIfNeeded];
    }
}

- (void)stopDisplayLink {
    if (_displayLink) {
        SEL invSel = NSSelectorFromString(@"invalidate");
        if ([_displayLink respondsToSelector:invSel]) {
            void (*invFn)(id, SEL) = (void (*)(id, SEL))[_displayLink methodForSelector:invSel];
            invFn(_displayLink, invSel);
        }
        _displayLink = nil;
    }
}

- (void)onDisplayLinkTick:(id)link {
    (void)link;
    if (!_mirrorShown || _ssWindowID == kCGNullWindowID) {
        [self stopDisplayLink];
        return;
    }

    // 正在 HID 零延迟锁帧拖动且鼠标仍在持续移动（最近 35ms 内有包）：
    // 不拿可能滞后半帧的 CGWindowList 把贴合窗往回拉；一旦手指停顿 >35ms 立即用实测坐标对齐
    if (_dragMode == HaloMirrorDragMoveActive) {
        _idleTicks = 0;
        if (CACurrentMediaTime() - _lastHIDDragTime < 0.035) {
            return;
        }
        [self fastSyncGeometryNow];
        return;
    }

    BOOL moved = [self fastSyncGeometryNow];
    if (moved || ([NSEvent pressedMouseButtons] & 1) != 0) {
        _idleTicks = 0;
    } else {
        _idleTicks++;
        if (_idleTicks >= 24 && _displayLink) {
            [_displayLink setValue:@YES forKey:@"paused"];
        }
    }
}

- (NSRect)cocoaRectForWindowBounds:(CGRect)winRect {
    CGFloat x = winRect.origin.x + _insetLeft;
    CGFloat y = winRect.origin.y + _insetTop;
    CGFloat w = MAX(320.0, winRect.size.width - _insetLeft - _insetRight);
    CGFloat h = MAX(260.0, winRect.size.height - _insetTop - _insetBottom);
    NSScreen *primary = NSScreen.screens.firstObject;
    CGFloat primaryH = primary ? primary.frame.size.height : 956.0;
    return NSMakeRect(round(x), round(primaryH - y - h), round(w), round(h));
}

- (BOOL)applyMirrorGeometryForWindowBounds:(CGRect)winRect {
    NSRect target = [self cocoaRectForWindowBounds:winRect];
    if (NSEqualRects(target, _lastAppliedFrame)) return NO;

    BOOL sameSize = (fabs(target.size.width - _lastAppliedFrame.size.width) < 0.5 &&
                     fabs(target.size.height - _lastAppliedFrame.size.height) < 0.5);
    _lastAppliedFrame = target;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (sameSize) {
        [_mirrorPanel setFrameOrigin:target.origin];
    } else {
        [_mirrorPanel setFrame:target display:NO animate:NO];
    }
    [CATransaction commit];
    return YES;
}

- (BOOL)fastSyncGeometryNow {
    if (!_mirrorShown || !_mirrorPanel || _ssWindowID == kCGNullWindowID) return NO;

    CGRect winRect = CGRectZero;
    BOOL onScreen = YES;
    if (!PrefHealQueryWindowBounds(_ssWindowID, &winRect, &onScreen)) return NO;
    if (!onScreen || winRect.size.width < 500.0 || winRect.size.height < 360.0) {
        [self hideMirror];
        return NO;
    }
    return [self applyMirrorGeometryForWindowBounds:winRect];
}

// ── 加载共享的 HaloSettingsViewFactory（与 Halo.prefPane 100% 同一份代码） ─

- (BOOL)ensureMirrorReadyWithSize:(NSSize)sz {
    if (!_factoryClass) {
        NSString *path = HaloPrefPanePath();
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;
        if (!HaloVerifyPrefPaneSignature(path)) {
            return NO;
        }
        _prefBundle = [NSBundle bundleWithPath:path];
        NSError *err = nil;
        if (![_prefBundle loadAndReturnError:&err]) {
            NSString *msg = [NSString stringWithFormat:@"prefpane mirror load failed: %@", err.localizedDescription ?: @"unknown"];
            halo_native_log(msg.UTF8String);
            return NO;
        }
        _factoryClass = NSClassFromString(@"HaloSettingsViewFactory");
        if (!_factoryClass) return NO;
    }

    if (!_mirrorPanel) {
        NSRect rect = NSMakeRect(0, 0, MAX(508.0, sz.width), MAX(400.0, sz.height));
        HaloMirrorPanel *p = [[HaloMirrorPanel alloc] initWithContentRect:rect
                                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                                  backing:NSBackingStoreBuffered
                                                                    defer:NO];
        p.level = NSFloatingWindowLevel;
        p.opaque = NO;
        p.backgroundColor = [NSColor clearColor];
        p.hasShadow = NO;
        p.hidesOnDeactivate = NO;
        p.releasedWhenClosed = NO;
        p.animationBehavior = NSWindowAnimationBehaviorNone;
        // 严禁 MoveToActiveSpace：避免切桌面 Space 时贴合窗单独漂移
        p.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;

        HaloMirrorSurfaceView *surf = [[HaloMirrorSurfaceView alloc] initWithFrame:rect];
        surf.wantsLayer = YES;
        surf.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        SEL createSel = NSSelectorFromString(@"createViewWithFrame:");
        if (![_factoryClass respondsToSelector:createSel]) return NO;
        NSView *(*createFn)(id, SEL, NSRect) = (NSView *(*)(id, SEL, NSRect))[_factoryClass methodForSelector:createSel];
        NSView *sv = createFn(_factoryClass, createSel, surf.bounds);
        if (!sv) return NO;
        sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [surf addSubview:sv];

        p.contentView = surf;
        _mirrorPanel = p;
        _surfaceView = surf;
        _settingsView = sv;
    }
    return YES;
}

- (void)showMirrorAtCocoaRect:(NSRect)cocoaRect {
    if (![self ensureMirrorReadyWithSize:cocoaRect.size]) return;

    BOOL wasHidden = !_mirrorShown;
    _mirrorShown = YES;
    if (!NSEqualRects(cocoaRect, _lastAppliedFrame)) {
        _lastAppliedFrame = cocoaRect;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [_mirrorPanel setFrame:cocoaRect display:wasHidden animate:NO];
        [CATransaction commit];
    }
    if (wasHidden) {
        SEL resetSel = NSSelectorFromString(@"resetView:");
        if ([_factoryClass respondsToSelector:resetSel]) {
            void (*resetFn)(id, SEL, NSView *) = (void (*)(id, SEL, NSView *))[_factoryClass methodForSelector:resetSel];
            resetFn(_factoryClass, resetSel, _settingsView);
        }
        [_mirrorPanel orderFrontRegardless];
        SEL startSel = NSSelectorFromString(@"startView:");
        if ([_factoryClass respondsToSelector:startSel]) {
            void (*startFn)(id, SEL, NSView *) = (void (*)(id, SEL, NSView *))[_factoryClass methodForSelector:startSel];
            startFn(_factoryClass, startSel, _settingsView);
        }
        [self installHIDTapIfNeeded];
        [self startDisplayLinkIfNeeded];
        halo_native_log("prefpane zero-restart mirror attached to System Settings right pane");
    }
}

- (void)hideMirror {
    [self removeHIDTap];
    [self stopDisplayLink];
    _lastAppliedFrame = NSZeroRect;
    _ssWindowID = kCGNullWindowID;
    _emptyRightSince = 0;
    if (!_mirrorShown) return;
    _mirrorShown = NO;
    if (_factoryClass && _settingsView) {
        SEL stopSel = NSSelectorFromString(@"stopView:");
        if ([_factoryClass respondsToSelector:stopSel]) {
            void (*stopFn)(id, SEL, NSView *) = (void (*)(id, SEL, NSView *))[_factoryClass methodForSelector:stopSel];
            stopFn(_factoryClass, stopSel, _settingsView);
        }
    }
    [_mirrorPanel orderOut:nil];
}

// ── 低频页面状态检查（判断当前是否在 Halo 页且原生视图为空） ─────────────────

- (void)syncMirrorStateNow {
    if (!_started || !AXIsProcessTrusted()) {
        [self hideMirror];
        return;
    }

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    NSString *frontBid = front.bundleIdentifier ?: @"";
    if (![frontBid isEqualToString:kSystemSettingsBid] && ![frontBid isEqualToString:kHaloBid]) {
        [self hideMirror];
        return;
    }

    NSRunningApplication *ss = [NSRunningApplication runningApplicationsWithBundleIdentifier:kSystemSettingsBid].firstObject;
    if (!ss || ss.isHidden) {
        [self hideMirror];
        return;
    }
    [self attachObserverIfNeeded];

    AXUIElementRef appEl = _observedApp ?: AXUIElementCreateApplication(ss.processIdentifier);
    BOOL releaseApp = (_observedApp == NULL);
    if (appEl) {
        // 限制跨进程 AX IPC 超时为 0.25s，防止 System Settings 卡顿时冻结主线程 6 秒。
        AXUIElementSetMessagingTimeout(appEl, 0.25f);
    }
    CFTypeRef winVal = NULL;
    AXError wErr = appEl ? AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &winVal) : kAXErrorFailure;
    if (appEl && (wErr != kAXErrorSuccess || !winVal)) {
        wErr = AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute, &winVal);
    }
    if (releaseApp && appEl) CFRelease(appEl);

    if (wErr != kAXErrorSuccess || !winVal) {
        [self hideMirror];
        return;
    }

    AXUIElementRef winEl = (AXUIElementRef)winVal;
    AXUIElementSetMessagingTimeout(winEl, 0.25f);
    NSString *title = PrefHealAXStr(winEl, kAXTitleAttribute);
    if (![title isEqualToString:@"Halo"]) {
        CFRelease(winEl);
        _lastYieldedRect = CGRectZero;
        [self hideMirror];
        return;
    }

    CGRect winRect = CGRectZero;
    if (!PrefHealAXRect(winEl, &winRect) || winRect.size.width < 500.0 || winRect.size.height < 360.0) {
        CFRelease(winEl);
        [self hideMirror];
        return;
    }

    // 处于贴边分屏状态且被 macOS 撑宽到 ~900pt 时，自动让对侧分屏搭档（如 Gemini）让位到剩余宽度，零遮挡
    if (winRect.size.width >= 860.0 && !CGRectEqualToRect(winRect, _lastYieldedRect)) {
        _lastYieldedRect = winRect;
        halo_snap_yield_adjacent_for_wide_window(ss.processIdentifier, winRect.origin.x, winRect.origin.y, winRect.size.width, winRect.size.height);
    }

    CGRect rightBox = CGRectZero;
    NSUInteger rightChildren = 0;
    BOOL foundScroll = PrefHealFindRightScrollArea(winEl, winRect, 0, &rightBox, &rightChildren);
    CFRelease(winEl);

    NSString *st = HaloPrefPaneState();
    if ([st isEqualToString:@"active"] && foundScroll && rightChildren > 0) {
        _emptyRightSince = 0;
        [self hideMirror];
        return;
    }
    if (foundScroll && rightChildren > 0 && !_mirrorShown) {
        _emptyRightSince = 0;
        return;
    }
    if (![st isEqualToString:@"unselected"] && rightChildren > 0) {
        _emptyRightSince = 0;
        [self hideMirror];
        return;
    }
    // 首次进入 Halo 页时 legacyLoader 远程视图通常需要 200~400ms 加载，未进入 unselected 时等待宽限期，避免提前挂镜像导致双实例闪烁。
    if (![st isEqualToString:@"unselected"] && !_mirrorShown) {
        CFTimeInterval now = CACurrentMediaTime();
        if (_emptyRightSince == 0) {
            _emptyRightSince = now;
            return;
        }
        if ((now - _emptyRightSince) < 0.45) {
            return;
        }
    }

    if (_ssWindowID == kCGNullWindowID) {
        _ssWindowID = PrefHealFindSystemSettingsWindowID(ss.processIdentifier, winRect);
    }
    if (foundScroll) {
        CGFloat l = rightBox.origin.x - winRect.origin.x;
        CGFloat t = rightBox.origin.y - winRect.origin.y;
        CGFloat r = CGRectGetMaxX(winRect) - CGRectGetMaxX(rightBox);
        CGFloat b = CGRectGetMaxY(winRect) - CGRectGetMaxY(rightBox);
        if (l >= 180.0 && l <= 300.0) _insetLeft = l;
        if (t >= 32.0 && t <= 90.0) _insetTop = t;
        if (r >= 0.0 && r <= 40.0) _insetRight = r;
        if (b >= 0.0 && b <= 40.0) _insetBottom = b;
    }

    CGRect liveRect = winRect;
    BOOL onScreen = YES;
    if (_ssWindowID != kCGNullWindowID && PrefHealQueryWindowBounds(_ssWindowID, &liveRect, &onScreen)) {
        if (!onScreen) {
            [self hideMirror];
            return;
        }
    }
    NSRect cocoaRect = [self cocoaRectForWindowBounds:liveRect];
    [self showMirrorAtCocoaRect:cocoaRect];
}

- (void)openCleanly {
    NSString *panePath = HaloPrefPanePath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:panePath]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:"]];
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:panePath]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self syncMirrorStateNow];
    });
}

@end

// ── C ABI 门面 ───────────────────────────────────────────────────────────

void halo_prefpane_healer_start(void) {
    dispatch_block_t work = ^{
        [[HaloPrefPaneHealer shared] start];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void halo_prefpane_healer_stop(void) {
    dispatch_block_t work = ^{
        [[HaloPrefPaneHealer shared] stop];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void halo_prefpane_open_clean(void) {
    dispatch_block_t work = ^{
        [[HaloPrefPaneHealer shared] openCleanly];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}
