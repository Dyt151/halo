// Halo 顶部分屏岛（仿 Wins Floating Split / Snap Island）
//
// 严格遵循零干扰原则：
// 1. 仅使用只读旁路 `NSEvent addGlobalMonitorForEventsMatchingMask:`，绝不拦截、修改或延迟任何鼠标事件；
// 2. 只有当被按下前台窗口的 AX Position 真实随鼠标移动时才认定为「拖窗」，选中文本/拖文件/拖滚动条一律忽略；
// 3. 分屏岛与预览框均设置 `ignoresMouseEvents = YES`，绝不抢焦点、不打断拖拽；
// 4. 松手后按 Position → Size → Position 二次写回，兼容 Chrome / Electron / 访达等带最小尺寸约束的窗口。

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <QuartzCore/QuartzCore.h>
#include <stdbool.h>
#include <stdint.h>

extern void halo_notch_shelf_set_suppressed(bool suppressed);
extern void halo_selection_bar_set_suppressed(bool suppressed);

typedef struct {
    CGFloat nx;      // 归一化目标区 x (0..1)
    CGFloat ny;      // 归一化目标区 y (0..1, 0 = 顶部)
    CGFloat nw;      // 归一化目标区宽 (0..1)
    CGFloat nh;      // 归一化目标区高 (0..1)
    CGRect  slotBox; // 在分屏岛内容视图里的命中矩形（Cocoa 左下原点）
    NSString *__unsafe_unretained label;
} HaloSnapZone;

static const CGFloat kIslandWidth        = 444.0;
static const CGFloat kIslandHeight       = 72.0;
static const CGFloat kIslandTopMargin    = 6.0;
static const CGFloat kNotchTriggerSlackY = 2.0;  // 光标贴到或进入刘海底边才触发
static const CGFloat kNotchTriggerSlackX = 6.0;  // 紧贴物理刘海左右边缘（仅留 6pt 容错）
static const CGFloat kFallbackNotchWidth = 180.0; // 无刘海外接屏时的顶部中央触发宽度
static const CGFloat kDismissBelowTop    = 140.0;
static const NSInteger kZoneCount        = 12;

/// 给 AX 元素设消息超时：目标 App 卡死时 AX 调用默认可阻塞数秒，会拖住主线程事件流
static void HaloAXSetMessagingTimeout(AXUIElementRef element) {
    if (element != NULL) {
        AXUIElementSetMessagingTimeout(element, 0.5f);
    }
}

/// 屏幕稳定标识：NSScreen 实例在显示器重配置后可能被重建，不能用指针判同一块屏
static NSNumber *HaloScreenNumber(NSScreen *screen) {
    id number = screen.deviceDescription[@"NSScreenNumber"];
    return [number isKindOfClass:[NSNumber class]] ? number : nil;
}

static BOOL HaloIsSameScreen(NSScreen *a, NSScreen *b) {
    if (a == b) return YES;
    NSNumber *na = HaloScreenNumber(a);
    NSNumber *nb = HaloScreenNumber(b);
    return na != nil && nb != nil && [na isEqualToNumber:nb];
}

// ── 分屏岛内容视图（自绘 5 张迷你布局卡片 + 12 个独立高亮分块） ──────────────────

@interface HaloSnapIslandView : NSView
@property (nonatomic, assign) NSInteger hoveredIndex;
- (NSInteger)hitTestZoneAtPointInView:(NSPoint)pt;
- (HaloSnapZone)zoneAtIndex:(NSInteger)index;
@end

@implementation HaloSnapIslandView {
    HaloSnapZone _zones[12];
    CGRect _cardFrames[5];
    NSString *_cardTitles[5];
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 18.0;
        self.layer.masksToBounds = YES;
        _hoveredIndex = -1;
        [self buildLayoutGeometry];
    }
    return self;
}

- (void)buildLayoutGeometry {
    // 5 张布局卡横向紧凑排布，从刘海正下方滑出
    const CGFloat padX = 12.0;
    const CGFloat cardW = 78.0;
    const CGFloat cardH = 42.0;
    const CGFloat cardGap = 7.5;
    const CGFloat cardY = 20.0;
    const CGFloat inner = 3.5;
    const CGFloat split = 2.5;

    _cardTitles[0] = @"全屏";
    _cardTitles[1] = @"左右二分";
    _cardTitles[2] = @"主副 2:1";
    _cardTitles[3] = @"三等分";
    _cardTitles[4] = @"四分屏";

    for (int i = 0; i < 5; i++) {
        _cardFrames[i] = CGRectMake(padX + i * (cardW + cardGap), cardY, cardW, cardH);
    }

    int idx = 0;
    // Card 0: 全屏
    {
        CGRect c = CGRectInset(_cardFrames[0], inner, inner);
        _zones[idx++] = (HaloSnapZone){0.0, 0.0, 1.0, 1.0, c, @"全屏"};
    }
    // Card 1: 左右二分
    {
        CGRect c = CGRectInset(_cardFrames[1], inner, inner);
        CGFloat halfW = (c.size.width - split) * 0.5;
        _zones[idx++] = (HaloSnapZone){0.0, 0.0, 0.5, 1.0, CGRectMake(c.origin.x, c.origin.y, halfW, c.size.height), @"左半屏"};
        _zones[idx++] = (HaloSnapZone){0.5, 0.0, 0.5, 1.0, CGRectMake(c.origin.x + halfW + split, c.origin.y, halfW, c.size.height), @"右半屏"};
    }
    // Card 2: 黄金 2:1
    {
        CGRect c = CGRectInset(_cardFrames[2], inner, inner);
        CGFloat w2 = (c.size.width - split) * (2.0 / 3.0);
        CGFloat w1 = c.size.width - split - w2;
        _zones[idx++] = (HaloSnapZone){0.0, 0.0, 2.0 / 3.0, 1.0, CGRectMake(c.origin.x, c.origin.y, w2, c.size.height), @"左 2/3"};
        _zones[idx++] = (HaloSnapZone){2.0 / 3.0, 0.0, 1.0 / 3.0, 1.0, CGRectMake(c.origin.x + w2 + split, c.origin.y, w1, c.size.height), @"右 1/3"};
    }
    // Card 3: 三等分
    {
        CGRect c = CGRectInset(_cardFrames[3], inner, inner);
        CGFloat w = (c.size.width - split * 2.0) / 3.0;
        _zones[idx++] = (HaloSnapZone){0.0, 0.0, 1.0 / 3.0, 1.0, CGRectMake(c.origin.x, c.origin.y, w, c.size.height), @"左 1/3"};
        _zones[idx++] = (HaloSnapZone){1.0 / 3.0, 0.0, 1.0 / 3.0, 1.0, CGRectMake(c.origin.x + w + split, c.origin.y, w, c.size.height), @"中 1/3"};
        _zones[idx++] = (HaloSnapZone){2.0 / 3.0, 0.0, 1.0 / 3.0, 1.0, CGRectMake(c.origin.x + (w + split) * 2.0, c.origin.y, w, c.size.height), @"右 1/3"};
    }
    // Card 4: 四角四分屏（注意 Cocoa Y 轴向上：上半部分 y 更大）
    {
        CGRect c = CGRectInset(_cardFrames[4], inner, inner);
        CGFloat halfW = (c.size.width - split) * 0.5;
        CGFloat halfH = (c.size.height - split) * 0.5;
        CGFloat topY = c.origin.y + halfH + split;
        CGFloat botY = c.origin.y;
        _zones[idx++] = (HaloSnapZone){0.0, 0.0, 0.5, 0.5, CGRectMake(c.origin.x, topY, halfW, halfH), @"左上"};
        _zones[idx++] = (HaloSnapZone){0.5, 0.0, 0.5, 0.5, CGRectMake(c.origin.x + halfW + split, topY, halfW, halfH), @"右上"};
        _zones[idx++] = (HaloSnapZone){0.0, 0.5, 0.5, 0.5, CGRectMake(c.origin.x, botY, halfW, halfH), @"左下"};
        _zones[idx++] = (HaloSnapZone){0.5, 0.5, 0.5, 0.5, CGRectMake(c.origin.x + halfW + split, botY, halfW, halfH), @"右下"};
    }
}

- (NSInteger)hitTestZoneAtPointInView:(NSPoint)pt {
    for (NSInteger i = 0; i < kZoneCount; i++) {
        // 稍微放宽 2pt 命中边缘，拖动手感更容错
        if (CGRectContainsPoint(CGRectInset(_zones[i].slotBox, -2.0, -2.0), pt)) {
            return i;
        }
    }
    return -1;
}

- (HaloSnapZone)zoneAtIndex:(NSInteger)index {
    if (index < 0 || index >= kZoneCount) return _zones[0];
    return _zones[index];
}

- (void)setHoveredIndex:(NSInteger)hoveredIndex {
    if (_hoveredIndex != hoveredIndex) {
        _hoveredIndex = hoveredIndex;
        [self setNeedsDisplay:YES];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];

    BOOL isDark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]] isEqualToString:NSAppearanceNameDarkAqua];

    NSColor *accent = [NSColor controlAccentColor];
    NSColor *cardBg = isDark ? [NSColor colorWithWhite:1.0 alpha:0.08] : [NSColor colorWithWhite:0.0 alpha:0.05];
    NSColor *cardBorder = isDark ? [NSColor colorWithWhite:1.0 alpha:0.14] : [NSColor colorWithWhite:0.0 alpha:0.10];
    NSColor *slotIdle = isDark ? [NSColor colorWithWhite:1.0 alpha:0.14] : [NSColor colorWithWhite:0.0 alpha:0.10];
    NSColor *slotHover = [accent colorWithAlphaComponent:0.85];
    NSColor *labelColor = isDark ? [NSColor colorWithWhite:1.0 alpha:0.62] : [NSColor colorWithWhite:0.0 alpha:0.62];

    // 1. 绘制 5 张卡片底框与底部文字
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:10.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: labelColor,
    };
    for (int i = 0; i < 5; i++) {
        NSBezierPath *card = [NSBezierPath bezierPathWithRoundedRect:_cardFrames[i] xRadius:9.0 yRadius:9.0];
        [cardBg setFill];
        [card fill];
        [cardBorder setStroke];
        card.lineWidth = 0.75;
        [card stroke];

        NSString *title = _cardTitles[i];
        NSSize sz = [title sizeWithAttributes:attrs];
        CGFloat tx = CGRectGetMidX(_cardFrames[i]) - sz.width * 0.5;
        CGFloat ty = 5.0;
        [title drawAtPoint:NSMakePoint(tx, ty) withAttributes:attrs];
    }

    // 2. 绘制 12 个迷你分屏块
    for (NSInteger i = 0; i < kZoneCount; i++) {
        BOOL active = (i == _hoveredIndex);
        NSBezierPath *slot = [NSBezierPath bezierPathWithRoundedRect:_zones[i].slotBox xRadius:5.0 yRadius:5.0];
        [(active ? slotHover : slotIdle) setFill];
        [slot fill];
        if (active) {
            [[NSColor colorWithWhite:1.0 alpha:0.55] setStroke];
            slot.lineWidth = 1.0;
            [slot stroke];
        }
    }
}

@end

// ── 预览高亮浮层 ──────────────────────────────────────────────────────────

@interface HaloSnapPreviewView : NSView
@end

@implementation HaloSnapPreviewView
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    NSColor *accent = [NSColor controlAccentColor];
    NSRect box = NSInsetRect(self.bounds, 2.0, 2.0);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:box xRadius:14.0 yRadius:14.0];
    [[accent colorWithAlphaComponent:0.18] setFill];
    [path fill];
    [[accent colorWithAlphaComponent:0.78] setStroke];
    path.lineWidth = 2.0;
    [path stroke];
}
@end

// ── 核心控制器（单例，全部操作在主线程执行） ─────────────────────────────────

@interface HaloSnapController : NSObject
+ (instancetype)shared;
- (void)setEnabled:(BOOL)enabled gap:(uint32_t)gap;
- (void)stop;
@end

@implementation HaloSnapController {
    BOOL _enabled;
    CGFloat _gap;
    id _monitor;

    // 拖拽状态
    BOOL _mouseDown;
    BOOL _confirmedWindowDrag;
    NSPoint _downMouseLoc;
    AXUIElementRef _draggedWindow;
    pid_t _draggedPID;
    CGWindowID _draggedWinID;
    CGPoint _origWinPos;
    BOOL _hasOrigWinPos;
    CGSize _origWinSize;
    BOOL _hasOrigWinSize;
    CFTimeInterval _lastDragCheck;
    // 记录分屏前每个窗口（按 CGWindowID）的原始尺寸，拖离分屏区时自动丝滑还原（仿 Wins）
    NSMutableDictionary<NSNumber *, NSValue *> *_preSnapSizes;

    // UI 浮层
    NSPanel *_islandPanel;
    HaloSnapIslandView *_islandView;
    BOOL _islandVisible;
    NSScreen *_activeScreen;

    NSPanel *_previewPanel;
    BOOL _previewVisible;
    NSInteger _activeZoneIndex;
    NSTimer *_suppressionWatchdog;
}

+ (instancetype)shared {
    static HaloSnapController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HaloSnapController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _gap = 8.0;
        _activeZoneIndex = -1;
        _preSnapSizes = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)setEnabled:(BOOL)enabled gap:(uint32_t)gap {
    _gap = (CGFloat)(gap > 24 ? 24 : gap);
    if (_enabled == enabled) return;
    _enabled = enabled;
    if (enabled) {
        [self ensurePanels];
        [self startMonitor];
    } else {
        [self stopMonitor];
        [self resetDragStateAndHide];
    }
}

- (void)stop {
    _enabled = NO;
    [self stopMonitor];
    [self resetDragStateAndHide];
}

- (void)ensurePanels {
    if (!_islandPanel) {
        NSRect rect = NSMakeRect(0, 0, kIslandWidth, kIslandHeight);
        NSPanel *p = [[NSPanel alloc] initWithContentRect:rect
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        p.level = NSStatusWindowLevel;
        p.opaque = NO;
        p.backgroundColor = [NSColor clearColor];
        p.hasShadow = YES;
        p.ignoresMouseEvents = YES;
        p.hidesOnDeactivate = NO;
        p.releasedWhenClosed = NO;
        p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;

        NSView *container = [[NSView alloc] initWithFrame:rect];
        container.wantsLayer = YES;
        container.layer.cornerRadius = 18.0;
        container.layer.masksToBounds = YES;

        // macOS 26+ 尝试原生液态玻璃，低版本自动退回系统 HUD 毛玻璃
        Class glassClass = NSClassFromString(@"NSGlassEffectView");
        NSView *bgView = nil;
        if (glassClass) {
            NSView *glass = [[glassClass alloc] initWithFrame:rect];
            if ([glass respondsToSelector:@selector(setCornerRadius:)]) {
                @try {
                    [glass setValue:@(18.0) forKey:@"cornerRadius"];
                } @catch (__unused NSException *e) {}
            }
            bgView = glass;
        }
        if (!bgView) {
            NSVisualEffectView *vfx = [[NSVisualEffectView alloc] initWithFrame:rect];
            vfx.material = NSVisualEffectMaterialHUDWindow;
            vfx.blendingMode = NSVisualEffectBlendingModeBehindWindow;
            vfx.state = NSVisualEffectStateActive;
            vfx.wantsLayer = YES;
            vfx.layer.cornerRadius = 18.0;
            vfx.layer.masksToBounds = YES;
            bgView = vfx;
        }
        bgView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [container addSubview:bgView];

        HaloSnapIslandView *iv = [[HaloSnapIslandView alloc] initWithFrame:rect];
        iv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [container addSubview:iv];

        p.contentView = container;
        _islandPanel = p;
        _islandView = iv;
    }

    if (!_previewPanel) {
        NSRect rect = NSMakeRect(0, 0, 200, 200);
        NSPanel *p = [[NSPanel alloc] initWithContentRect:rect
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        p.level = NSFloatingWindowLevel + 1;
        p.opaque = NO;
        p.backgroundColor = [NSColor clearColor];
        p.hasShadow = NO;
        p.ignoresMouseEvents = YES;
        p.hidesOnDeactivate = NO;
        p.releasedWhenClosed = NO;
        p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        p.contentView = [[HaloSnapPreviewView alloc] initWithFrame:rect];
        _previewPanel = p;
    }
}

- (void)startMonitor {
    if (_monitor) return;
    __weak HaloSnapController *weakSelf = self;
    NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp;
    _monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *event) {
        HaloSnapController *strong = weakSelf;
        if (!strong || !strong->_enabled) return;
        switch (event.type) {
            case NSEventTypeLeftMouseDown:
                [strong handleMouseDown];
                break;
            case NSEventTypeLeftMouseDragged:
                [strong handleMouseDragged];
                break;
            case NSEventTypeLeftMouseUp:
                [strong handleMouseUp];
                break;
            default:
                break;
        }
    }];
}

- (void)stopMonitor {
    if (_monitor) {
        [NSEvent removeMonitor:_monitor];
        _monitor = nil;
    }
}

- (void)releaseDraggedWindow {
    if (_draggedWindow) {
        CFRelease(_draggedWindow);
        _draggedWindow = NULL;
    }
    _draggedPID = 0;
    _draggedWinID = 0;
    _hasOrigWinPos = NO;
    _hasOrigWinSize = NO;
}

- (void)resetDragStateAndHide {
    [_suppressionWatchdog invalidate];
    _suppressionWatchdog = nil;
    if (_confirmedWindowDrag) {
        halo_notch_shelf_set_suppressed(false);
        halo_selection_bar_set_suppressed(false);
    }
    _mouseDown = NO;
    _confirmedWindowDrag = NO;
    _activeZoneIndex = -1;
    _activeScreen = nil;
    [self releaseDraggedWindow];
    [self hideOverlays];
}

// ── AX 工具 ──────────────────────────────────────────────────────────────

- (BOOL)readWindow:(AXUIElementRef)win position:(CGPoint *)outPos {
    if (!win || !outPos) return NO;
    HaloAXSetMessagingTimeout(win);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, &val) != kAXErrorSuccess || !val) {
        return NO;
    }
    BOOL ok = (CFGetTypeID(val) == AXValueGetTypeID()) && AXValueGetValue((AXValueRef)val, kAXValueCGPointType, outPos);
    CFRelease(val);
    return ok;
}

- (BOOL)readWindow:(AXUIElementRef)win size:(CGSize *)outSize {
    if (!win || !outSize) return NO;
    HaloAXSetMessagingTimeout(win);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, &val) != kAXErrorSuccess || !val) {
        return NO;
    }
    BOOL ok = (CFGetTypeID(val) == AXValueGetTypeID()) && AXValueGetValue((AXValueRef)val, kAXValueCGSizeType, outSize);
    CFRelease(val);
    return ok;
}

- (CGWindowID)windowIDForPID:(pid_t)pid pos:(CGPoint)pos size:(CGSize)size {
    if (pid <= 0) return 0;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return 0;
    NSArray *arr = (__bridge_transfer NSArray *)list;
    CGWindowID bestID = 0;
    CGFloat bestScore = 1e9;
    for (NSDictionary *info in arr) {
        NSNumber *layer = info[(id)kCGWindowLayer];
        if (!layer || layer.integerValue != 0) continue;
        NSNumber *opid = info[(id)kCGWindowOwnerPID];
        if (!opid || opid.intValue != pid) continue;
        NSDictionary *bd = info[(id)kCGWindowBounds];
        CGRect r = CGRectZero;
        if (!bd || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &r)) continue;
        CGFloat score = fabs(r.origin.x - pos.x) + fabs(r.origin.y - pos.y) +
                        fabs(r.size.width - size.width) + fabs(r.size.height - size.height);
        if (score < bestScore && score < 80.0) {
            NSNumber *wid = info[(id)kCGWindowNumber];
            if (wid) {
                bestScore = score;
                bestID = wid.unsignedIntValue;
            }
        }
    }
    return bestID;
}

/// 在当前屏幕上查找贴合左/右边缘的分屏搭档窗口（edge: 0=左贴边, 1=右贴边），用于处理最小宽度超过半屏的窗口（如系统设置第三方面板 900pt）自动避让不重叠。
- (BOOL)findFlushPartnerOnScreen:(NSScreen *)screen
                            edge:(NSInteger)edge
                    excludingPID:(pid_t)excludePid
                         outRect:(CGRect *)outRect
                          outPID:(pid_t *)outPid {
    if (!screen || !outRect) return NO;
    CGFloat primaryH = [self primaryScreenHeight];
    NSRect vis = screen.visibleFrame;
    CGFloat visMinX = vis.origin.x;
    CGFloat visMaxX = NSMaxX(vis);
    CGFloat visMinY = primaryH - NSMaxY(vis);
    CGFloat visH = vis.size.height;

    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return NO;
    NSArray *arr = (__bridge_transfer NSArray *)list;
    pid_t myPid = NSProcessInfo.processInfo.processIdentifier;

    for (NSDictionary *info in arr) {
        NSNumber *layer = info[(id)kCGWindowLayer];
        if (!layer || layer.integerValue != 0) continue;
        NSNumber *pid = info[(id)kCGWindowOwnerPID];
        if (!pid || pid.intValue == myPid || pid.intValue == excludePid) continue;
        NSNumber *onScreen = info[(id)kCGWindowIsOnscreen];
        if (onScreen && !onScreen.boolValue) continue;

        NSDictionary *bd = info[(id)kCGWindowBounds];
        CGRect r = CGRectZero;
        if (!bd || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bd, &r)) continue;
        // 必须在同一块屏且高度占满分屏工作区（>=72%），排除小弹窗或全屏独占窗
        if (r.size.height < visH * 0.72) continue;
        if (r.size.width >= vis.size.width * 0.90) continue;
        if (fabs(r.origin.y - visMinY) > 60.0) continue;

        BOOL flush = (edge == 0)
            ? (fabs(r.origin.x - visMinX) <= 28.0)
            : (fabs(CGRectGetMaxX(r) - visMaxX) <= 28.0);
        if (!flush) continue;

        *outRect = r;
        if (outPid) *outPid = pid.intValue;
        return YES;
    }
    return NO;
}

- (AXUIElementRef)findAXWindowForPID:(pid_t)pid matchingRect:(CGRect)targetRect {
    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return NULL;
    HaloAXSetMessagingTimeout(appEl);
    CFTypeRef val = NULL;
    AXUIElementRef best = NULL;
    CGFloat bestScore = 1e9;
    if (AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFArrayGetTypeID()) {
            NSArray *wins = (__bridge NSArray *)val;
            for (id obj in wins) {
                AXUIElementRef w = (__bridge AXUIElementRef)obj;
                CGPoint p = CGPointZero;
                CGSize s = CGSizeZero;
                if (![self readWindow:w position:&p] || ![self readWindow:w size:&s]) continue;
                CGFloat score = fabs(p.x - targetRect.origin.x) + fabs(p.y - targetRect.origin.y) +
                                fabs(s.width - targetRect.size.width) + fabs(s.height - targetRect.size.height);
                if (score < bestScore && score < 80.0) {
                    if (best) CFRelease(best);
                    best = w;
                    CFRetain(best);
                    bestScore = score;
                }
            }
        }
        CFRelease(val);
    }
    CFRelease(appEl);
    return best;
}

- (BOOL)isWindowMovableAndResizable:(AXUIElementRef)win {
    if (!win) return NO;
    HaloAXSetMessagingTimeout(win);
    Boolean posSettable = false;
    Boolean sizeSettable = false;
    if (AXUIElementIsAttributeSettable(win, kAXPositionAttribute, &posSettable) != kAXErrorSuccess || !posSettable) {
        return NO;
    }
    if (AXUIElementIsAttributeSettable(win, kAXSizeAttribute, &sizeSettable) != kAXErrorSuccess || !sizeSettable) {
        return NO;
    }
    return YES;
}

- (BOOL)shouldIgnoreFrontmostApp:(NSRunningApplication *)app {
    if (!app) return YES;
    if (app.processIdentifier == NSProcessInfo.processInfo.processIdentifier) return YES;
    NSString *bid = app.bundleIdentifier ?: @"";
    if ([bid isEqualToString:@"com.apple.dock"] ||
        [bid isEqualToString:@"com.apple.systemuiserver"] ||
        [bid isEqualToString:@"com.apple.Spotlight"] ||
        [bid isEqualToString:@"com.apple.notificationcenterui"]) {
        return YES;
    }
    return NO;
}

- (NSScreen *)screenContainingPoint:(NSPoint)pt {
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(pt, s.frame)) return s;
    }
    return [NSScreen mainScreen] ?: NSScreen.screens.firstObject;
}

- (CGFloat)primaryScreenHeight {
    NSScreen *primary = NSScreen.screens.firstObject;
    return primary ? primary.frame.size.height : 900.0;
}

// ── 鼠标事件流（只读，不阻塞） ────────────────────────────────────────────

- (void)handleMouseDown {
    [self resetDragStateAndHide];
    if (!AXIsProcessTrusted()) return;

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if ([self shouldIgnoreFrontmostApp:front]) return;

    _mouseDown = YES;
    _downMouseLoc = [NSEvent mouseLocation];
    _lastDragCheck = 0;

    AXUIElementRef appRef = AXUIElementCreateApplication(front.processIdentifier);
    if (!appRef) return;
    HaloAXSetMessagingTimeout(appRef);

    CFTypeRef winVal = NULL;
    AXError err = AXUIElementCopyAttributeValue(appRef, kAXFocusedWindowAttribute, &winVal);
    CFRelease(appRef);
    if (err != kAXErrorSuccess || !winVal) return;

    AXUIElementRef winRef = (AXUIElementRef)winVal;
    CGPoint pos = CGPointZero;
    CGSize sz = CGSizeZero;
    if ([self isWindowMovableAndResizable:winRef] && [self readWindow:winRef position:&pos]) {
        _draggedWindow = winRef; // 持有所有权，在 releaseDraggedWindow 释放
        _draggedPID = front.processIdentifier;
        _origWinPos = pos;
        _hasOrigWinPos = YES;
        if ([self readWindow:winRef size:&sz]) {
            _origWinSize = sz;
            _hasOrigWinSize = YES;
            _draggedWinID = [self windowIDForPID:_draggedPID pos:pos size:sz];
        }
    } else {
        CFRelease(winRef);
    }
}

- (void)handleMouseDragged {
    if (!_mouseDown || !_draggedWindow || !_hasOrigWinPos) return;

    CFTimeInterval now = CACurrentMediaTime();
    if (now - _lastDragCheck < 0.016) return; // 60Hz 节流
    _lastDragCheck = now;

    NSPoint mouse = [NSEvent mouseLocation];

    if (!_confirmedWindowDrag) {
        CGFloat dx = fabs(mouse.x - _downMouseLoc.x);
        CGFloat dy = fabs(mouse.y - _downMouseLoc.y);
        if (dx < 8.0 && dy < 8.0) return;

        CGPoint curPos = CGPointZero;
        if (![self readWindow:_draggedWindow position:&curPos]) {
            return;
        }
        // 核心过滤：窗口坐标本身必须随鼠标移动，排除划选文字 / 拖拽文件 / 拖滑块
        if (fabs(curPos.x - _origWinPos.x) < 5.0 && fabs(curPos.y - _origWinPos.y) < 5.0) {
            return;
        }
        _confirmedWindowDrag = YES;
        halo_notch_shelf_set_suppressed(true);
        halo_selection_bar_set_suppressed(true);
        // 看门狗兜底：全局监听漏掉 mouseUp（或拖拽被系统取消）时，
        // 只要左键已松开就复位，避免刘海/选词条被永久抑制
        [_suppressionWatchdog invalidate];
        __weak HaloSnapController *weakSelf = self;
        _suppressionWatchdog = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
            HaloSnapController *strong = weakSelf;
            if (!strong || !strong->_confirmedWindowDrag) {
                [timer invalidate];
                return;
            }
            if (([NSEvent pressedMouseButtons] & 1) == 0) {
                [strong resetDragStateAndHide];
            }
        }];

        // 拖离分屏自动还原原尺寸：把之前分屏前记下的宽高还原回来，并按光标在标题栏的相对比例重锚横坐标，手感跟手不跳窗
        if (_draggedWinID != 0 && _hasOrigWinSize) {
            NSNumber *key = @(_draggedWinID);
            NSValue *savedVal = _preSnapSizes[key];
            if (savedVal) {
                NSSize restored = savedVal.sizeValue;
                [_preSnapSizes removeObjectForKey:key];
                BOOL sizeChanged = (fabs(_origWinSize.width - restored.width) > 16.0 ||
                                    fabs(_origWinSize.height - restored.height) > 16.0);
                if (sizeChanged && restored.width >= 200.0 && restored.height >= 160.0) {
                    CGFloat ratio = (_downMouseLoc.x - _origWinPos.x) / MAX(1.0, _origWinSize.width);
                    ratio = MIN(MAX(ratio, 0.12), 0.88);
                    NSScreen *curScreen = [self screenContainingPoint:mouse];
                    NSRect visS = curScreen ? curScreen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
                    CGFloat newX = round(mouse.x - restored.width * ratio);
                    CGFloat maxX = MAX(visS.origin.x, NSMaxX(visS) - restored.width);
                    newX = MIN(MAX(newX, visS.origin.x), maxX);
                    CGPoint restorePos = CGPointMake(newX, curPos.y);
                    CGSize restoreSz = CGSizeMake(restored.width, restored.height);
                    AXValueRef szVal = AXValueCreate(kAXValueCGSizeType, &restoreSz);
                    AXValueRef posVal = AXValueCreate(kAXValueCGPointType, &restorePos);
                    if (szVal) {
                        AXUIElementSetAttributeValue(_draggedWindow, kAXSizeAttribute, szVal);
                        CFRelease(szVal);
                    }
                    if (posVal) {
                        AXUIElementSetAttributeValue(_draggedWindow, kAXPositionAttribute, posVal);
                        CFRelease(posVal);
                    }
                    // 更新 _origWinSize，若用户此次顺手拖进另一个分屏格，再次保存的仍是最初尺寸
                    _origWinSize = restoreSz;
                }
            }
        }
    }

    NSScreen *screen = [self screenContainingPoint:mouse];
    if (!screen) return;

    NSRect vis = screen.visibleFrame;
    CGFloat distFromTop = NSMaxY(vis) - mouse.y;

    if (!_islandVisible) {
        // 严格限定到刘海实体矩形（无刘海外接屏取顶部正中 200pt 窄带），避免拖到左上/右上误触
        CGFloat notchMinX = NSMidX(screen.frame) - kFallbackNotchWidth * 0.5;
        CGFloat notchMaxX = NSMidX(screen.frame) + kFallbackNotchWidth * 0.5;
        if ([screen respondsToSelector:@selector(auxiliaryTopLeftArea)] &&
            [screen respondsToSelector:@selector(auxiliaryTopRightArea)]) {
            NSValue *lv = [screen valueForKey:@"auxiliaryTopLeftArea"];
            NSValue *rv = [screen valueForKey:@"auxiliaryTopRightArea"];
            if ([lv isKindOfClass:[NSValue class]] && [rv isKindOfClass:[NSValue class]]) {
                NSRect auxLeft = lv.rectValue;
                NSRect auxRight = rv.rectValue;
                if (!NSIsEmptyRect(auxLeft) && !NSIsEmptyRect(auxRight) && NSMinX(auxRight) > NSMaxX(auxLeft)) {
                    notchMinX = NSMaxX(auxLeft);
                    notchMaxX = NSMinX(auxRight);
                }
            }
        }
        BOOL inNotchX = (mouse.x >= notchMinX - kNotchTriggerSlackX) && (mouse.x <= notchMaxX + kNotchTriggerSlackX);
        BOOL inNotchY = (distFromTop <= kNotchTriggerSlackY) && (mouse.y <= NSMaxY(screen.frame) + 2.0);
        if (inNotchX && inNotchY) {
            [self showIslandOnScreen:screen];
        }
        return;
    }

    // 如果换了显示器，或把窗口向下拉离顶部分屏岛，收起取消
    // 用 NSScreenNumber 判同一块屏（实例指针在显示器重配置后会变），并刷新为最新实例
    if (!HaloIsSameScreen(screen, _activeScreen) || distFromTop > kDismissBelowTop) {
        [self hideOverlays];
        return;
    }
    _activeScreen = screen;

    // 命中检测分屏岛内的 12 个区域
    NSRect islandFrame = _islandPanel.frame;
    NSPoint localPt = NSMakePoint(mouse.x - islandFrame.origin.x, mouse.y - islandFrame.origin.y);
    NSInteger zoneIdx = [_islandView hitTestZoneAtPointInView:localPt];

    if (zoneIdx != _activeZoneIndex) {
        _activeZoneIndex = zoneIdx;
        _islandView.hoveredIndex = zoneIdx;
        if (zoneIdx >= 0) {
            NSRect targetCocoa = [self targetCocoaRectForZoneIndex:zoneIdx onScreen:_activeScreen];
            [self showPreviewAtCocoaRect:targetCocoa];
        } else {
            [self hidePreview];
        }
    }
}

- (void)handleMouseUp {
    if (_confirmedWindowDrag && _islandVisible && _activeZoneIndex >= 0 && _draggedWindow && _activeScreen) {
        NSInteger zoneIdx = _activeZoneIndex;
        NSScreen *screen = _activeScreen;
        pid_t draggedPid = _draggedPID;
        if (_draggedWinID != 0 && _hasOrigWinSize && _origWinSize.width >= 200.0 && _origWinSize.height >= 160.0) {
            NSNumber *key = @(_draggedWinID);
            if (!_preSnapSizes[key]) {
                if (_preSnapSizes.count >= 32) {
                    [_preSnapSizes removeAllObjects];
                }
                _preSnapSizes[key] = [NSValue valueWithSize:NSMakeSize(_origWinSize.width, _origWinSize.height)];
            }
        }
        NSRect targetCocoa = [self targetCocoaRectForZoneIndex:zoneIdx onScreen:screen];
        AXUIElementRef winToSnap = _draggedWindow;
        CFRetain(winToSnap);
        CGFloat primaryH = [self primaryScreenHeight];

        [self resetDragStateAndHide];

        // 放到下一个 RunLoop 迭代执行，等原 App 完成自身 mouseUp 收尾，落位更精准
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyCocoaRect:targetCocoa
                      toAXWindow:winToSnap
                       zoneIndex:zoneIdx
                        onScreen:screen
                      draggedPID:draggedPid
             primaryScreenHeight:primaryH];
            CFRelease(winToSnap);
        });
        return;
    }
    [self resetDragStateAndHide];
}

// ── 目标矩形计算与 AX 落位（含宽最小窗口自适应防遮挡） ────────────────────────

- (NSRect)targetCocoaRectForZoneIndex:(NSInteger)zoneIdx onScreen:(NSScreen *)screen {
    HaloSnapZone z = [_islandView zoneAtIndex:zoneIdx];
    NSRect vis = screen.visibleFrame;
    CGFloat g = _gap;

    // 先在 Cocoa 坐标系（Y 向上）下算出目标矩形（ny=0 代表顶边）
    CGFloat x = vis.origin.x + z.nx * vis.size.width;
    CGFloat w = z.nw * vis.size.width;
    CGFloat h = z.nh * vis.size.height;
    CGFloat y = NSMaxY(vis) - (z.ny + z.nh) * vis.size.height;

    // 四周与相邻分屏间留均匀细缝（半缝 + 外边距 = 视觉一致的 g）
    CGFloat leftPad   = (z.nx <= 0.001) ? g : g * 0.5;
    CGFloat rightPad  = (z.nx + z.nw >= 0.999) ? g : g * 0.5;
    CGFloat topPad    = (z.ny <= 0.001) ? g : g * 0.5;
    CGFloat bottomPad = (z.ny + z.nh >= 0.999) ? g : g * 0.5;

    CGFloat finalX = round(x + leftPad);
    CGFloat finalY = round(y + bottomPad);
    CGFloat finalW = round(MAX(200.0, w - leftPad - rightPad));
    CGFloat finalH = round(MAX(160.0, h - topPad - bottomPad));

    // 智能防遮挡：若对侧已有贴边分屏窗口因自身最小宽度超过半屏（如系统设置第三方页 900pt），
    // 当前窗口拖入另一半屏时自动紧贴对侧实际边界填满剩余空间，零重叠。
    if (zoneIdx == 2) { // 右半屏：检查左贴边搭档是否超过中线
        CGRect partnerR = CGRectZero;
        if ([self findFlushPartnerOnScreen:screen edge:0 excludingPID:_draggedPID outRect:&partnerR outPID:NULL]) {
            CGFloat partnerRight = CGRectGetMaxX(partnerR);
            CGFloat availRight = NSMaxX(vis) - rightPad - (partnerRight + g);
            if (partnerRight > finalX + 4.0 && availRight >= 360.0) {
                finalX = round(partnerRight + g);
                finalW = round(availRight);
            }
        }
    } else if (zoneIdx == 1) { // 左半屏：检查右贴边搭档是否超过中线
        CGRect partnerR = CGRectZero;
        if ([self findFlushPartnerOnScreen:screen edge:1 excludingPID:_draggedPID outRect:&partnerR outPID:NULL]) {
            CGFloat partnerLeft = partnerR.origin.x;
            CGFloat availLeft = (partnerLeft - g) - (vis.origin.x + leftPad);
            if (partnerLeft < finalX + finalW - 4.0 && availLeft >= 360.0) {
                finalX = round(vis.origin.x + leftPad);
                finalW = round(availLeft);
            }
        }
    }

    return NSMakeRect(finalX, finalY, finalW, finalH);
}

- (void)applyRawCocoaRect:(NSRect)cocoaRect toAXWindow:(AXUIElementRef)win primaryScreenHeight:(CGFloat)primaryH visBounds:(NSRect)vis {
    if (!win) return;
    HaloAXSetMessagingTimeout(win);
    CGPoint axPos = CGPointMake(cocoaRect.origin.x, primaryH - NSMaxY(cocoaRect));
    CGSize  axSize = CGSizeMake(cocoaRect.size.width, cocoaRect.size.height);

    AXValueRef posVal = AXValueCreate(kAXValueCGPointType, &axPos);
    AXValueRef sizeVal = AXValueCreate(kAXValueCGSizeType, &axSize);
    if (posVal && sizeVal) {
        AXUIElementSetAttributeValue(win, kAXPositionAttribute, posVal);
        AXUIElementSetAttributeValue(win, kAXSizeAttribute, sizeVal);
        AXUIElementSetAttributeValue(win, kAXPositionAttribute, posVal);
    }
    if (posVal) CFRelease(posVal);
    if (sizeVal) CFRelease(sizeVal);

    // 读回实际生效尺寸：若 App 存在最小宽度限制导致右/底边越出屏幕工作区，自动拉回贴齐屏边
    CGPoint actualPos = CGPointZero;
    CGSize actualSize = CGSizeZero;
    if ([self readWindow:win position:&actualPos] && [self readWindow:win size:&actualSize]) {
        CGFloat visMinX = vis.origin.x;
        CGFloat visMaxX = NSMaxX(vis);
        CGFloat visMinY = primaryH - NSMaxY(vis);
        CGFloat visMaxY = primaryH - vis.origin.y;
        CGPoint clamped = actualPos;
        BOOL needFix = NO;
        if (clamped.x + actualSize.width > visMaxX + 1.0) {
            clamped.x = round(MAX(visMinX, visMaxX - actualSize.width));
            needFix = YES;
        }
        if (clamped.y + actualSize.height > visMaxY + 1.0) {
            clamped.y = round(MAX(visMinY, visMaxY - actualSize.height));
            needFix = YES;
        }
        if (needFix) {
            AXValueRef fixVal = AXValueCreate(kAXValueCGPointType, &clamped);
            if (fixVal) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute, fixVal);
                CFRelease(fixVal);
            }
        }
    }
}

- (void)applyCocoaRect:(NSRect)cocoaRect
            toAXWindow:(AXUIElementRef)win
             zoneIndex:(NSInteger)zoneIdx
              onScreen:(NSScreen *)screen
            draggedPID:(pid_t)draggedPid
   primaryScreenHeight:(CGFloat)primaryH {
    NSRect vis = screen.visibleFrame;
    [self applyRawCocoaRect:cocoaRect toAXWindow:win primaryScreenHeight:primaryH visBounds:vis];

    // 若本窗口因系统最小宽度限制比目标半屏更宽（例如 System Settings 第三方页锁死 900pt），
    // 自动把对侧贴边分屏搭档顺滑让位到剩余宽度，避免互相遮挡。
    if (zoneIdx != 1 && zoneIdx != 2) return;

    CGPoint actualPos = CGPointZero;
    CGSize actualSize = CGSizeZero;
    if (![self readWindow:win position:&actualPos] || ![self readWindow:win size:&actualSize]) return;

    CGFloat g = _gap;
    if (zoneIdx == 1 && actualSize.width > cocoaRect.size.width + 6.0) {
        // 本窗口在左半屏被撑宽 → 寻找右侧贴边搭档并让位到 [actualMaxX + g, visMaxX - g]
        CGRect partnerR = CGRectZero;
        pid_t partnerPid = 0;
        if ([self findFlushPartnerOnScreen:screen edge:1 excludingPID:draggedPid outRect:&partnerR outPID:&partnerPid]) {
            CGFloat newX = round(actualPos.x + actualSize.width + g);
            CGFloat newW = round(NSMaxX(vis) - g - newX);
            if (newW >= 360.0) {
                AXUIElementRef partnerWin = [self findAXWindowForPID:partnerPid matchingRect:partnerR];
                if (partnerWin) {
                    NSRect partnerCocoa = NSMakeRect(newX, round(vis.origin.y + g), newW, round(vis.size.height - g * 2.0));
                    [self applyRawCocoaRect:partnerCocoa toAXWindow:partnerWin primaryScreenHeight:primaryH visBounds:vis];
                    CFRelease(partnerWin);
                }
            }
        }
    } else if (zoneIdx == 2 && actualPos.x < cocoaRect.origin.x - 6.0) {
        // 本窗口在右半屏被左推 → 寻找左侧贴边搭档并让位到 [visMinX + g, actualPos.x - g]
        CGRect partnerR = CGRectZero;
        pid_t partnerPid = 0;
        if ([self findFlushPartnerOnScreen:screen edge:0 excludingPID:draggedPid outRect:&partnerR outPID:&partnerPid]) {
            CGFloat newX = round(vis.origin.x + g);
            CGFloat newW = round(actualPos.x - g - newX);
            if (newW >= 360.0) {
                AXUIElementRef partnerWin = [self findAXWindowForPID:partnerPid matchingRect:partnerR];
                if (partnerWin) {
                    NSRect partnerCocoa = NSMakeRect(newX, round(vis.origin.y + g), newW, round(vis.size.height - g * 2.0));
                    [self applyRawCocoaRect:partnerCocoa toAXWindow:partnerWin primaryScreenHeight:primaryH visBounds:vis];
                    CFRelease(partnerWin);
                }
            }
        }
    }
}

// ── 动画显隐 ──────────────────────────────────────────────────────────────

- (void)showIslandOnScreen:(NSScreen *)screen {
    [self ensurePanels];
    _activeScreen = screen;
    _islandVisible = YES;
    _activeZoneIndex = -1;
    _islandView.hoveredIndex = -1;

    NSRect vis = screen.visibleFrame;
    CGFloat finalX = round(vis.origin.x + (vis.size.width - kIslandWidth) * 0.5);
    CGFloat finalY = round(NSMaxY(vis) - kIslandHeight - kIslandTopMargin);

    NSRect startFrame = NSMakeRect(finalX, finalY + 18.0, kIslandWidth, kIslandHeight);
    NSRect endFrame   = NSMakeRect(finalX, finalY, kIslandWidth, kIslandHeight);

    _islandPanel.alphaValue = 0.0;
    [_islandPanel setFrame:startFrame display:NO];
    [_islandPanel orderFrontRegardless];

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.16;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [_islandPanel.animator setFrame:endFrame display:YES];
        [_islandPanel.animator setAlphaValue:1.0];
    } completionHandler:nil];
}

- (void)showPreviewAtCocoaRect:(NSRect)rect {
    [self ensurePanels];
    if (!_previewVisible) {
        _previewVisible = YES;
        _previewPanel.alphaValue = 0.0;
        [_previewPanel setFrame:NSInsetRect(rect, 12.0, 12.0) display:NO];
        [_previewPanel orderFrontRegardless];
    }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.13;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [_previewPanel.animator setFrame:rect display:YES];
        [_previewPanel.animator setAlphaValue:1.0];
    } completionHandler:nil];
}

- (void)hidePreview {
    if (!_previewVisible) return;
    _previewVisible = NO;
    [_previewPanel orderOut:nil];
}

- (void)hideOverlays {
    [self hidePreview];
    if (_islandVisible) {
        _islandVisible = NO;
        _activeZoneIndex = -1;
        _islandView.hoveredIndex = -1;
        [_islandPanel orderOut:nil];
    }
}

- (void)yieldAdjacentPartnerForWindowPID:(pid_t)ownerPid cgRect:(CGRect)winCG {
    if (!_enabled || !AXIsProcessTrusted()) return;
    CGFloat primaryH = [self primaryScreenHeight];
    NSPoint centerCocoa = NSMakePoint(CGRectGetMidX(winCG), primaryH - CGRectGetMidY(winCG));
    NSScreen *screen = [self screenContainingPoint:centerCocoa];
    if (!screen) return;

    NSRect vis = screen.visibleFrame;
    CGFloat visMinX = vis.origin.x;
    CGFloat visMaxX = NSMaxX(vis);
    CGFloat visMinY = primaryH - NSMaxY(vis);
    CGFloat visH = vis.size.height;

    // 仅当该窗口本身处于贴边分屏态（高度 >= 72% 且超过屏幕中线）时才协调对侧搭档，绝不误动普通浮窗
    if (winCG.size.height < visH * 0.72 || winCG.size.width >= vis.size.width * 0.85) return;
    if (fabs(winCG.origin.y - visMinY) > 60.0) return;

    CGFloat g = _gap;
    CGFloat midX = visMinX + vis.size.width * 0.5;
    if (fabs(winCG.origin.x - visMinX) <= 28.0 && CGRectGetMaxX(winCG) > midX + 20.0) {
        // 左侧宽窗越过中线 → 让右侧贴边分屏搭档顺滑退到 [winMaxX + g, visMaxX - g]
        CGRect partnerR = CGRectZero;
        pid_t partnerPid = 0;
        if ([self findFlushPartnerOnScreen:screen edge:1 excludingPID:ownerPid outRect:&partnerR outPID:&partnerPid]) {
            if (partnerR.origin.x < CGRectGetMaxX(winCG) - 4.0) {
                CGFloat newX = round(CGRectGetMaxX(winCG) + g);
                CGFloat newW = round(visMaxX - g - newX);
                if (newW >= 360.0) {
                    AXUIElementRef partnerWin = [self findAXWindowForPID:partnerPid matchingRect:partnerR];
                    if (partnerWin) {
                        NSRect partnerCocoa = NSMakeRect(newX, round(vis.origin.y + g), newW, round(vis.size.height - g * 2.0));
                        [self applyRawCocoaRect:partnerCocoa toAXWindow:partnerWin primaryScreenHeight:primaryH visBounds:vis];
                        CFRelease(partnerWin);
                    }
                }
            }
        }
    } else if (fabs(CGRectGetMaxX(winCG) - visMaxX) <= 28.0 && winCG.origin.x < midX - 20.0) {
        // 右侧宽窗越过中线 → 让左侧贴边分屏搭档顺滑退到 [visMinX + g, winMinX - g]
        CGRect partnerR = CGRectZero;
        pid_t partnerPid = 0;
        if ([self findFlushPartnerOnScreen:screen edge:0 excludingPID:ownerPid outRect:&partnerR outPID:&partnerPid]) {
            if (CGRectGetMaxX(partnerR) > winCG.origin.x + 4.0) {
                CGFloat newX = round(visMinX + g);
                CGFloat newW = round(winCG.origin.x - g - newX);
                if (newW >= 360.0) {
                    AXUIElementRef partnerWin = [self findAXWindowForPID:partnerPid matchingRect:partnerR];
                    if (partnerWin) {
                        NSRect partnerCocoa = NSMakeRect(newX, round(vis.origin.y + g), newW, round(vis.size.height - g * 2.0));
                        [self applyRawCocoaRect:partnerCocoa toAXWindow:partnerWin primaryScreenHeight:primaryH visBounds:vis];
                        CFRelease(partnerWin);
                    }
                }
            }
        }
    }
}

@end

// ── C ABI 门面 ───────────────────────────────────────────────────────────

void halo_snap_yield_adjacent_for_wide_window(int32_t owner_pid, double x, double y, double w, double h) {
    CGRect r = CGRectMake((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);
    dispatch_block_t work = ^{
        [[HaloSnapController shared] yieldAdjacentPartnerForWindowPID:(pid_t)owner_pid cgRect:r];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void halo_snap_island_set_enabled(bool enabled, uint32_t gap) {
    dispatch_block_t work = ^{
        [[HaloSnapController shared] setEnabled:enabled ? YES : NO gap:gap];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_snap_island_stop(void) {
    dispatch_block_t work = ^{
        [[HaloSnapController shared] stop];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}
