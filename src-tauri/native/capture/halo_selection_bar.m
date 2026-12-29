// Halo 划词 AI 浮条 + Siri AI / Gemini 无缝联动（halo_selection_bar.m）
//
// 交互仿 ima 划词浮条，但零需打开第三方重客户端，直接对接 macOS 原生 Siri AI（com.apple.campo）或 Gemini：
// 1. 只读旁路监听全局鼠标拖选/双击选词，绝不阻塞或延迟正常鼠标交互；
// 2. 优先走 Accessibility 读取选中文字（0 毫秒、不碰剪贴板）；Chromium/Electron 读不到时才做一次性静默 ⌘C 探测并立刻还原原剪贴板（带 org.nspasteboard.TransientType，绝不污染 Halo 剪贴板历史）；
// 3. 弹出紧贴光标的暗色药丸浮条：AI解读 | 翻译 | 总结 | 贴屏 | 复制；
// 4. 点击 AI 动作后：唤醒 Siri AI（或 Gemini），新建对话，精准定位输入框粘贴提示词并发送；若 Siri AI 当前不可用则自动保留提示词并弹窗提示。

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <QuartzCore/QuartzCore.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

extern void halo_native_pin_text(const char *text_utf8);
extern void halo_native_notify(const char *title_utf8, const char *body_utf8);
extern void halo_clipboard_suppress_ms(uint64_t ms);
extern void halo_ai_popup_ask(const char *title_utf8, const char *prompt_utf8, double x, double y);
extern void halo_ai_popup_ask_image(const char *png_path_utf8, const char *prompt_utf8);
extern bool halo_apple_translate_show(const char *text_utf8, double x, double y);
extern bool halo_apple_translate_show_avoiding(const char *text_utf8, double x, double min_y, double max_y);

static NSString *const kSiriAIBundleID = @"com.apple.campo";
static NSString *const kSiriAIAppPath  = @"/System/Applications/Siri AI.app";
static NSString *const kGeminiBundleID = @"com.google.GeminiMacOS";
static NSString *const kGeminiAppPath  = @"/Applications/Gemini.app";
static NSString *const kTransientType  = @"org.nspasteboard.TransientType";

// ── 剪贴板快照/还原 + 按键注入工具 ────────────────────────────────────────

static NSArray<NSDictionary<NSString *, NSData *> *> *HaloSnapshotPasteboard(NSPasteboard *pb) {
    NSMutableArray *snap = [NSMutableArray array];
    for (NSPasteboardItem *item in pb.pasteboardItems) {
        NSMutableDictionary<NSString *, NSData *> *dict = [NSMutableDictionary dictionary];
        for (NSPasteboardType type in item.types) {
            if ([type isEqualToString:kTransientType]) continue;
            NSData *d = [item dataForType:type];
            if (d) dict[type] = d;
        }
        if (dict.count > 0) [snap addObject:dict];
    }
    return snap;
}

static void HaloRestorePasteboard(NSPasteboard *pb, NSArray<NSDictionary<NSString *, NSData *> *> *snap) {
    [pb clearContents];
    if (snap.count == 0) return;
    NSMutableArray<NSPasteboardItem *> *items = [NSMutableArray arrayWithCapacity:snap.count];
    for (NSDictionary<NSString *, NSData *> *dict in snap) {
        NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
        for (NSString *type in dict) {
            [item setData:dict[type] forType:type];
        }
        // 标记为自动还原，避免 Halo 剪贴板监控误把旧内容再顶到第一条
        [item setData:[NSData data] forType:kTransientType];
        [items addObject:item];
    }
    [pb writeObjects:items];
}

static void HaloPostKey(CGKeyCode keyCode, CGEventFlags flags) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGEventRef down = CGEventCreateKeyboardEvent(src, keyCode, true);
    CGEventRef up = CGEventCreateKeyboardEvent(src, keyCode, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    if (src) CFRelease(src);
}

// AX 调用是同步 IPC，目标 App 卡死时默认要等数秒；划词监听在主线程跑，
// 不设超时会让浮条（乃至整个 Halo 界面）跟着目标 App 一起僵住。
static void HaloAXApplyTimeout(AXUIElementRef el) {
    if (el) AXUIElementSetMessagingTimeout(el, 0.5f);
}

// 盲发按键（⌘N/⌘V/回车/⌘C）只会落到当前前台 App，发送前必须确认前台未变。
static BOOL HaloFrontmostIsPID(pid_t pid) {
    return pid > 0 && [[NSWorkspace sharedWorkspace] frontmostApplication].processIdentifier == pid;
}

static NSString *HaloAXStringAttr(AXUIElementRef el, CFStringRef attr) {
    if (!el) return nil;
    HaloAXApplyTimeout(el);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return nil;
    NSString *res = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)val copy];
    }
    CFRelease(val);
    return res;
}

static AXUIElementRef HaloFindAXElement(AXUIElementRef root, BOOL (^pred)(AXUIElementRef), int depth) {
    if (!root || depth > 16) return NULL;
    HaloAXApplyTimeout(root);
    if (pred(root)) {
        CFRetain(root);
        return root;
    }
    CFTypeRef chVal = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &chVal) != kAXErrorSuccess || !chVal) {
        return NULL;
    }
    AXUIElementRef found = NULL;
    if (CFGetTypeID(chVal) == CFArrayGetTypeID()) {
        NSArray *arr = (__bridge NSArray *)chVal;
        NSUInteger limit = MIN(arr.count, (NSUInteger)60);
        for (NSUInteger i = 0; i < limit; i++) {
            AXUIElementRef child = (__bridge AXUIElementRef)arr[i];
            found = HaloFindAXElement(child, pred, depth + 1);
            if (found) break;
        }
    }
    CFRelease(chVal);
    return found;
}

// ── Siri AI / Gemini 统一投递通道 ─────────────────────────────────────────

static NSString *gAITarget = @"gemini"; // "gemini" (纯后台小窗) | "siri"

static void HaloDispatchToAI(NSString *prompt, NSData *optionalPngData) {
    BOOL useGemini = [gAITarget isEqualToString:@"gemini"];
    NSString *bundleId = useGemini ? kGeminiBundleID : kSiriAIBundleID;
    NSString *appPath  = useGemini ? kGeminiAppPath  : kSiriAIAppPath;
    NSString *displayName = useGemini ? @"Gemini" : @"Siri AI";

    NSRunningApplication *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleId].firstObject;
    if (running) {
        [running activateWithOptions:0];
    } else if ([[NSFileManager defaultManager] fileExistsAtPath:appPath]) {
        NSURL *appURL = [NSURL fileURLWithPath:appPath];
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:appURL configuration:cfg completionHandler:nil];
    } else {
        // 目标 App 不存在 → 拷贝提示词并告知
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        if (prompt.length > 0) [pb setString:prompt forType:NSPasteboardTypeString];
        NSString *msg = [NSString stringWithFormat:@"未找到 %@，内容已复制到剪贴板。", displayName];
        halo_native_notify("Halo AI 划词", msg.UTF8String);
        return;
    }

    // 留出 320ms 给目标 App 激活窗口
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSRunningApplication *app = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleId].firstObject;
        if (!app) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            if (prompt.length > 0) [pb setString:prompt forType:NSPasteboardTypeString];
            halo_native_notify("Halo AI 划词", "目标 AI 应用未就绪，内容已复制到剪贴板。");
            return;
        }

        pid_t targetPID = app.processIdentifier;
        AXUIElementRef appEl = AXUIElementCreateApplication(targetPID);
        HaloAXApplyTimeout(appEl);
        AXUIElementRef winEl = NULL;
        if (appEl) {
            CFTypeRef w = NULL;
            if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &w) == kAXErrorSuccess && w) {
                winEl = (AXUIElementRef)w;
            }
        }

        // 1. 尝试点「新对话」按钮（Siri AI 实测 id=newChatButton），找不到再发 ⌘N
        BOOL clickedNew = NO;
        if (!useGemini && winEl) {
            AXUIElementRef newBtn = HaloFindAXElement(winEl, ^BOOL(AXUIElementRef el) {
                NSString *ident = HaloAXStringAttr(el, CFSTR("AXIdentifier"));
                return [ident isEqualToString:@"newChatButton"];
            }, 0);
            if (newBtn) {
                AXUIElementPerformAction(newBtn, kAXPressAction);
                CFRelease(newBtn);
                clickedNew = YES;
            }
        }
        if (!clickedNew && HaloFrontmostIsPID(targetPID)) {
            // ⌘N 是盲发：前台不是目标 App 时跳过（可能只是激活慢，第二阶段再确认是否中止），
            // 绝不能把 ⌘N 打进用户刚切过去的 App 里新建窗口/文档
            HaloPostKey(45 /* N */, kCGEventFlagMaskCommand);
        }
        if (winEl) CFRelease(winEl);

        // 2. 等待新对话输入框就绪（400ms），寻找可编辑输入框并粘贴 + 回车发送
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.42 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            // 等待期间用户切走的话，后面的 ⌘V/回车会打进别的 App，必须再次确认前台
            if (!HaloFrontmostIsPID(targetPID)) {
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                if (prompt.length > 0) [pb setString:prompt forType:NSPasteboardTypeString];
                halo_native_notify("Halo AI 划词", "目标 AI 应用不在前台，内容已复制到剪贴板。");
                if (appEl) CFRelease(appEl);
                return;
            }
            AXUIElementRef freshWin = NULL;
            if (appEl) {
                CFTypeRef w = NULL;
                if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &w) == kAXErrorSuccess && w) {
                    freshWin = (AXUIElementRef)w;
                }
            }

            // 检测 Siri AI 当前是否处于「不可用」提示状态
            BOOL siriUnavailable = NO;
            if (!useGemini && freshWin) {
                AXUIElementRef unavail = HaloFindAXElement(freshWin, ^BOOL(AXUIElementRef el) {
                    NSString *role = HaloAXStringAttr(el, kAXRoleAttribute);
                    if (![role isEqualToString:@"AXStaticText"]) return NO;
                    NSString *val = HaloAXStringAttr(el, kAXValueAttribute);
                    return (val && ([val containsString:@"不可用"] || [val.lowercaseString containsString:@"not available"]));
                }, 0);
                if (unavail) {
                    siriUnavailable = YES;
                    CFRelease(unavail);
                }
            }

            if (siriUnavailable) {
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                if (optionalPngData.length > 0) {
                    [pb setData:optionalPngData forType:NSPasteboardTypePNG];
                } else if (prompt.length > 0) {
                    [pb setString:prompt forType:NSPasteboardTypeString];
                }
                halo_native_notify("Siri AI 当前不可用", "内容已复制到剪贴板；可在「系统设置 → Halo」切换划词目标为 Gemini。");
                if (freshWin) CFRelease(freshWin);
                if (appEl) CFRelease(appEl);
                return;
            }

            // 找到输入框并主动聚焦（兼容 Siri AI / Gemini 原生或 WebView 输入框）
            if (freshWin) {
                AXUIElementRef inputEl = HaloFindAXElement(freshWin, ^BOOL(AXUIElementRef el) {
                    NSString *role = HaloAXStringAttr(el, kAXRoleAttribute);
                    if ([role isEqualToString:@"AXTextArea"] || [role isEqualToString:@"AXTextField"]) {
                        NSString *sub = HaloAXStringAttr(el, kAXSubroleAttribute);
                        if ([sub isEqualToString:@"AXSearchField"]) return NO;
                        return YES;
                    }
                    return NO;
                }, 0);
                if (inputEl) {
                    AXUIElementSetAttributeValue(inputEl, kAXFocusedAttribute, kCFBooleanTrue);
                    CFRelease(inputEl);
                }
                CFRelease(freshWin);
            }
            if (appEl) CFRelease(appEl);

            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            NSArray *saved = HaloSnapshotPasteboard(pb);

            if (optionalPngData.length > 0) {
                // 先贴图片，再贴提示词
                [pb clearContents];
                NSPasteboardItem *imgItem = [[NSPasteboardItem alloc] init];
                [imgItem setData:optionalPngData forType:NSPasteboardTypePNG];
                [imgItem setData:[NSData data] forType:kTransientType];
                [pb writeObjects:@[imgItem]];
                HaloPostKey(9 /* V */, kCGEventFlagMaskCommand);

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!HaloFrontmostIsPID(targetPID)) {
                        // 前台已变：还原原剪贴板并中止，绝不把提示词/回车打进别的 App
                        HaloRestorePasteboard(pb, saved);
                        halo_native_notify("Halo AI 划词", "目标 AI 应用不在前台，已取消发送。");
                        return;
                    }
                    if (prompt.length > 0) {
                        [pb clearContents];
                        NSPasteboardItem *txtItem = [[NSPasteboardItem alloc] init];
                        [txtItem setString:prompt forType:NSPasteboardTypeString];
                        [txtItem setData:[NSData data] forType:kTransientType];
                        [pb writeObjects:@[txtItem]];
                        HaloPostKey(9 /* V */, kCGEventFlagMaskCommand);
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (HaloFrontmostIsPID(targetPID)) {
                            HaloPostKey(36 /* Return */, 0);
                        } else {
                            halo_native_notify("Halo AI 划词", "目标 AI 应用不在前台，已取消发送。");
                        }
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            HaloRestorePasteboard(pb, saved);
                        });
                    });
                });
            } else if (prompt.length > 0) {
                [pb clearContents];
                NSPasteboardItem *txtItem = [[NSPasteboardItem alloc] init];
                [txtItem setString:prompt forType:NSPasteboardTypeString];
                [txtItem setData:[NSData data] forType:kTransientType];
                [pb writeObjects:@[txtItem]];
                HaloPostKey(9 /* V */, kCGEventFlagMaskCommand);

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    // 回车是盲发：前台已变就不发送，避免在别的 App 里误触发回车
                    if (HaloFrontmostIsPID(targetPID)) {
                        HaloPostKey(36 /* Return */, 0);
                    } else {
                        halo_native_notify("Halo AI 划词", "目标 AI 应用不在前台，已取消发送。");
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        HaloRestorePasteboard(pb, saved);
                    });
                });
            }
        });
    });
}

// ── 划词浮条视图（仿 ima 暗色药丸条） ─────────────────────────────────────

@protocol HaloSelectionBarViewDelegate <NSObject>
- (void)selectionBarDidClickAction:(NSString *)actionId;
@end

@interface HaloSelectionBarView : NSView
@property (nonatomic, weak) id<HaloSelectionBarViewDelegate> delegate;
- (CGFloat)requiredWidth;
@end

@implementation HaloSelectionBarView {
    NSArray<NSDictionary *> *_items;
    NSMutableArray<NSValue *> *_itemRects;
    NSInteger _hoveredIdx;
    NSTrackingArea *_track;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _hoveredIdx = -1;
        _items = @[
            @{@"id": @"explain",   @"sym": @"sparkles",          @"label": @"AI解读", @"accent": @YES},
            @{@"id": @"translate", @"sym": @"character.bubble",  @"label": @"翻译"},
            @{@"id": @"summarize", @"sym": @"text.alignleft",    @"label": @"总结"},
            @{@"id": @"pin",       @"sym": @"pin",               @"label": @""},
            @{@"id": @"copy",      @"sym": @"doc.on.doc",        @"label": @"复制"},
        ];
        [self recomputeRects];
    }
    return self;
}

- (void)recomputeRects {
    _itemRects = [NSMutableArray arrayWithCapacity:_items.count];
    NSDictionary *attrs = @{ NSFontAttributeName: [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium] };
    CGFloat x = 6.0;
    for (NSDictionary *it in _items) {
        NSString *lbl = it[@"label"];
        CGFloat w = (lbl.length > 0)
            ? ([lbl sizeWithAttributes:attrs].width + 32.0)
            : 28.0;
        [_itemRects addObject:[NSValue valueWithRect:NSMakeRect(x, 4.0, round(w), 26.0)]];
        x += round(w) + 2.0;
    }
}

- (CGFloat)requiredWidth {
    if (_itemRects.count == 0) return 260.0;
    return NSMaxX(_itemRects.lastObject.rectValue) + 6.0;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                                            owner:self
                                         userInfo:nil];
    [self addTrackingArea:_track];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

- (void)mouseMoved:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger idx = -1;
    for (NSInteger i = 0; i < (NSInteger)_itemRects.count; i++) {
        if (NSPointInRect(pt, _itemRects[i].rectValue)) { idx = i; break; }
    }
    if (idx != _hoveredIdx) {
        _hoveredIdx = idx;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *)event {
    _hoveredIdx = -1;
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    for (NSInteger i = 0; i < (NSInteger)_itemRects.count; i++) {
        if (NSPointInRect(pt, _itemRects[i].rectValue)) {
            [self.delegate selectionBarDidClickAction:_items[i][@"id"]];
            return;
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:10.0 yRadius:10.0];
    [[NSColor colorWithRed:0.15 green:0.15 blue:0.17 alpha:0.95] setFill];
    [bg fill];
    [[NSColor colorWithWhite:1.0 alpha:0.14] setStroke];
    bg.lineWidth = 0.85;
    [bg stroke];

    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:0.94 alpha:1.0],
    };

    for (NSInteger i = 0; i < (NSInteger)_items.count; i++) {
        NSDictionary *it = _items[i];
        NSRect f = _itemRects[i].rectValue;

        if (i == _hoveredIdx) {
            NSBezierPath *hl = [NSBezierPath bezierPathWithRoundedRect:f xRadius:6.5 yRadius:6.5];
            [[NSColor colorWithWhite:1.0 alpha:0.12] setFill];
            [hl fill];
        }

        // 在「贴屏」前加一条细竖线区分 AI 组与快捷工具组
        if (i == 3) {
            [[NSColor colorWithWhite:1.0 alpha:0.14] setStroke];
            NSBezierPath *sep = [NSBezierPath bezierPath];
            [sep moveToPoint:NSMakePoint(f.origin.x - 1.0, 9.0)];
            [sep lineToPoint:NSMakePoint(f.origin.x - 1.0, self.bounds.size.height - 9.0)];
            [sep stroke];
        }

        NSString *lbl = it[@"label"];
        BOOL isAccent = [it[@"accent"] boolValue];
        NSColor *iconColor = isAccent ? [NSColor colorWithRed:0.52 green:0.78 blue:1.0 alpha:1.0] : [NSColor colorWithWhite:0.86 alpha:1.0];

        NSImage *sym = [NSImage imageWithSystemSymbolName:it[@"sym"] accessibilityDescription:lbl];
        CGFloat iconW = 0;
        if (sym) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12.0 weight:NSFontWeightMedium];
            NSImage *c = [sym imageWithSymbolConfiguration:cfg] ?: sym;
            NSImage *tinted = [c copy];
            [tinted lockFocus];
            [iconColor set];
            NSRectFillUsingOperation(NSMakeRect(0, 0, tinted.size.width, tinted.size.height), NSCompositingOperationSourceAtop);
            [tinted unlockFocus];
            iconW = tinted.size.width;
            CGFloat ix = (lbl.length > 0) ? (f.origin.x + 7.0) : round(NSMidX(f) - iconW * 0.5);
            CGFloat iy = round(NSMidY(f) - tinted.size.height * 0.5);
            [tinted drawAtPoint:NSMakePoint(ix, iy) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        }

        if (lbl.length > 0) {
            NSSize tsz = [lbl sizeWithAttributes:attrs];
            CGFloat tx = f.origin.x + 7.0 + iconW + 4.5;
            CGFloat ty = round(NSMidY(f) - tsz.height * 0.5);
            [lbl drawAtPoint:NSMakePoint(tx, ty) withAttributes:attrs];
        }
    }
}

@end

// ── 划词浮条主控 ──────────────────────────────────────────────────────────

@interface HaloSelectionBarController : NSObject <HaloSelectionBarViewDelegate>
+ (instancetype)shared;
- (void)setEnabled:(BOOL)enabled target:(NSString *)target;
- (void)setSuppressed:(BOOL)suppressed;
- (void)stop;
@end

@implementation HaloSelectionBarController {
    BOOL _enabled;
    NSInteger _suppressCount; // 抑制引用计数：截图/分屏拖拽各自成对增减，互不误解
    BOOL _visible;

    id _monitor;
    NSPoint _downPt;
    BOOL _dragging;
    BOOL _windowMoved;
    AXUIElementRef _downWin;
    CGPoint _downWinPos;
    BOOL _hasDownWinPos;

    NSString *_selectedText;
    CGFloat _selAnchorX;
    CGFloat _selMinY;
    CGFloat _selMaxY;
    NSPanel *_panel;
    HaloSelectionBarView *_barView;
}

+ (instancetype)shared {
    static HaloSelectionBarController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HaloSelectionBarController alloc] init];
    });
    return inst;
}

- (void)setEnabled:(BOOL)enabled target:(NSString *)target {
    if (target.length > 0) gAITarget = [target copy];
    if (_enabled == enabled) return;
    _enabled = enabled;
    if (enabled) {
        [self ensurePanel];
        [self startMonitor];
    } else {
        [self stopMonitor];
        [self resetDragState];
        [self hideBar];
    }
}

- (BOOL)isSuppressed {
    return _suppressCount > 0;
}

- (void)setSuppressed:(BOOL)suppressed {
    if (suppressed) {
        _suppressCount++;
        // 抑制期间鼠标抬起事件会被监听吞掉，先把拖选状态复位，
        // 否则 _dragging/_downWin 会永久卡住，解除抑制后一次普通抬起就误触发划词
        [self resetDragState];
        [self hideBar];
    } else if (_suppressCount > 0) {
        _suppressCount--;
    }
}

- (void)stop {
    _enabled = NO;
    _suppressCount = 0; // 停用即清零，避免计数残留导致重新启用后浮条永远不出现
    [self stopMonitor];
    [self resetDragState];
    [self hideBar];
}

// 拖选状态统一复位：鼠标抬起、取消（右键/Esc）、抑制、停用时都要走这里
- (void)resetDragState {
    _dragging = NO;
    _windowMoved = NO;
    [self releaseDownWin];
}

- (void)ensurePanel {
    if (_panel) return;
    HaloSelectionBarView *v = [[HaloSelectionBarView alloc] initWithFrame:NSMakeRect(0, 0, 290, 34)];
    v.delegate = self;
    CGFloat w = [v requiredWidth];
    v.frame = NSMakeRect(0, 0, w, 34.0);

    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, w, 34.0)
                                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    p.level = NSFloatingWindowLevel + 4;
    p.opaque = NO;
    p.backgroundColor = [NSColor clearColor];
    p.hasShadow = YES;
    p.hidesOnDeactivate = NO;
    p.releasedWhenClosed = NO;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    p.contentView = v;

    _panel = p;
    _barView = v;
}

- (void)startMonitor {
    if (_monitor) return;
    __weak HaloSelectionBarController *weakSelf = self;
    NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp
        | NSEventMaskRightMouseDown | NSEventMaskScrollWheel | NSEventMaskKeyDown;
    _monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *event) {
        HaloSelectionBarController *strong = weakSelf;
        if (!strong || !strong->_enabled) return;
        if ([strong isSuppressed]) {
            // 抑制期间不响应划词，但鼠标抬起仍要复位拖选状态，防止状态卡死带到解除抑制之后
            if (event.type == NSEventTypeLeftMouseUp) [strong resetDragState];
            return;
        }
        switch (event.type) {
            case NSEventTypeLeftMouseDown:
                [strong handleMouseDown:event];
                break;
            case NSEventTypeLeftMouseDragged:
                [strong handleMouseDragged];
                break;
            case NSEventTypeLeftMouseUp:
                [strong handleMouseUp:event];
                break;
            case NSEventTypeRightMouseDown:
                // 右键视为取消本次拖选，复位状态避免后续抬起误触发
                [strong resetDragState];
                if (strong->_visible) [strong hideBar];
                break;
            case NSEventTypeKeyDown:
                if (event.keyCode == 53 /* Esc */) [strong resetDragState];
                if (strong->_visible) [strong hideBar];
                break;
            case NSEventTypeScrollWheel:
                if (strong->_visible) [strong hideBar];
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

- (void)releaseDownWin {
    if (_downWin) {
        CFRelease(_downWin);
        _downWin = NULL;
    }
    _hasDownWinPos = NO;
}

- (BOOL)shouldIgnoreFrontApp:(NSRunningApplication *)app {
    if (!app) return YES;
    if (app.processIdentifier == NSProcessInfo.processInfo.processIdentifier) return YES;
    NSString *bid = app.bundleIdentifier ?: @"";
    if ([bid isEqualToString:kSiriAIBundleID] ||
        [bid isEqualToString:@"com.apple.finder"] ||
        [bid isEqualToString:@"com.apple.dock"] ||
        [bid isEqualToString:@"com.apple.systemuiserver"] ||
        [bid isEqualToString:@"com.apple.Spotlight"] ||
        [bid isEqualToString:@"com.apple.systempreferences"]) {
        return YES;
    }
    return NO;
}

- (void)handleMouseDown:(NSEvent *)event {
    NSPoint loc = [NSEvent mouseLocation];
    // 点击落在浮条自身范围内时，交给浮条自己处理，不要提前隐藏
    if (_visible && NSPointInRect(loc, _panel.frame)) {
        return;
    }
    if (_visible) [self hideBar];

    _downPt = loc;
    _dragging = NO;
    _windowMoved = NO;
    [self releaseDownWin];

    if (!AXIsProcessTrusted()) return;
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if ([self shouldIgnoreFrontApp:front]) return;

    AXUIElementRef appRef = AXUIElementCreateApplication(front.processIdentifier);
    if (!appRef) return;
    HaloAXApplyTimeout(appRef);
    CFTypeRef w = NULL;
    if (AXUIElementCopyAttributeValue(appRef, kAXFocusedWindowAttribute, &w) == kAXErrorSuccess && w) {
        _downWin = (AXUIElementRef)w;
        HaloAXApplyTimeout(_downWin);
        CFTypeRef pv = NULL;
        if (AXUIElementCopyAttributeValue(_downWin, kAXPositionAttribute, &pv) == kAXErrorSuccess && pv) {
            if (CFGetTypeID(pv) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)pv, kAXValueCGPointType, &_downWinPos)) {
                _hasDownWinPos = YES;
            }
            CFRelease(pv);
        }
    }
    CFRelease(appRef);
}

- (void)handleMouseDragged {
    NSPoint cur = [NSEvent mouseLocation];
    if (hypot(cur.x - _downPt.x, cur.y - _downPt.y) >= 10.0) {
        _dragging = YES;
    }
    if (!_windowMoved && _downWin && _hasDownWinPos) {
        CFTypeRef pv = NULL;
        if (AXUIElementCopyAttributeValue(_downWin, kAXPositionAttribute, &pv) == kAXErrorSuccess && pv) {
            CGPoint p = CGPointZero;
            if (CFGetTypeID(pv) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)pv, kAXValueCGPointType, &p)) {
                if (fabs(p.x - _downWinPos.x) >= 4.0 || fabs(p.y - _downWinPos.y) >= 4.0) {
                    _windowMoved = YES;
                }
            }
            CFRelease(pv);
        }
    }
}

- (void)handleMouseUp:(NSEvent *)event {
    NSPoint upPt = [NSEvent mouseLocation];
    BOOL wasDrag = _dragging;
    BOOL wasWinMove = _windowMoved;
    NSInteger clicks = event.clickCount;
    [self resetDragState]; // 抬起即复位，残留的 _dragging 会让下一次普通点击误判为拖选

    if (wasWinMove || (!wasDrag && clicks < 2)) return;
    if (!AXIsProcessTrusted()) return;
    if (_visible && NSPointInRect(upPt, _panel.frame)) return;

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if ([self shouldIgnoreFrontApp:front]) return;

    NSPoint downPt = _downPt;
    _selAnchorX = wasDrag ? ((downPt.x + upPt.x) * 0.5) : upPt.x;
    _selMinY = (wasDrag ? MIN(downPt.y, upPt.y) : upPt.y) - 12.0;
    _selMaxY = (wasDrag ? MAX(downPt.y, upPt.y) : upPt.y) + 14.0;

    pid_t pid = front.processIdentifier;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self->_enabled || [self isSuppressed]) return;
        [self detectSelectedTextForPID:pid allowClipboardFallback:wasDrag atPoint:upPt];
    });
}

- (NSString *)readAXSelectedTextForPID:(pid_t)pid isSecure:(BOOL *)outSecure focusedRole:(NSString *__autoreleasing *)outRole {
    if (outSecure) *outSecure = NO;
    if (outRole) *outRole = nil;
    AXUIElementRef appRef = AXUIElementCreateApplication(pid);
    if (!appRef) return nil;
    HaloAXApplyTimeout(appRef);

    CFTypeRef focused = NULL;
    AXError err = AXUIElementCopyAttributeValue(appRef, kAXFocusedUIElementAttribute, &focused);
    CFRelease(appRef);
    if (err != kAXErrorSuccess || !focused) return nil;

    AXUIElementRef el = (AXUIElementRef)focused;
    HaloAXApplyTimeout(el);
    if (outRole) {
        *outRole = HaloAXStringAttr(el, kAXRoleAttribute);
    }
    NSString *sub = HaloAXStringAttr(el, kAXSubroleAttribute);
    if ([sub isEqualToString:@"AXSecureTextField"]) {
        if (outSecure) *outSecure = YES;
        CFRelease(el);
        return nil;
    }

    NSString *sel = HaloAXStringAttr(el, kAXSelectedTextAttribute);
    CFRelease(el);
    return sel;
}

- (BOOL)shouldSkipClipboardFallbackForPID:(pid_t)pid focusedRole:(NSString *)role {
    // 明确是非文本交互控件（滑块/滚动条/按钮/图片/分割线等）时不发盲 ⌘C
    static NSSet<NSString *> *nonTextRoles = nil;
    static NSSet<NSString *> *noBlindCopyApps = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        nonTextRoles = [NSSet setWithObjects:
            @"AXScrollBar", @"AXSlider", @"AXButton", @"AXImage",
            @"AXSplitter", @"AXCheckBox", @"AXRadioButton", @"AXPopUpButton",
            @"AXMenuItem", @"AXTabGroup", @"AXToolbar", @"AXColorWell",
            nil];
        // 终端 / 视频剪辑 / 3D 建模软件里无选区发 ⌘C 可能产生意外行为，仅走零侵入 AX 读选区；
        // 密码管理器里盲 ⌘C 可能把密码拷进剪贴板并被浮条展示，同样只走 AX
        noBlindCopyApps = [NSSet setWithObjects:
            @"com.apple.Terminal", @"com.googlecode.iterm2",
            @"net.kovidgoyal.kitty", @"com.mitchellh.ghostty",
            @"dev.warp.Warp-Stable", @"org.alacritty",
            @"com.github.wez.wezterm", @"co.zeit.hyper",
            @"com.lemon.lvpro", @"org.blenderfoundation.blender",
            @"com.apple.Passwords", @"com.apple.keychainaccess",
            @"com.1password.1password", @"com.agilebits.onepassword7",
            @"com.bitwarden.desktop", @"org.keepassxc.keepassxc",
            @"com.lastpass.LastPass",
            nil];
    });
    if (role.length > 0 && [nonTextRoles containsObject:role]) return YES;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bid = app.bundleIdentifier ?: @"";
    if (bid.length > 0 && [noBlindCopyApps containsObject:bid]) return YES;
    // 同类 App 的 bundle ID 变体很多（渠道版/改名版），再用子串兜底；
    // 误判的代价只是不盲复制、改走 AX 读选区，不会误伤正常划词
    NSString *bidLower = bid.lowercaseString;
    static NSArray<NSString *> *noBlindCopyHints = nil;
    static dispatch_once_t hintOnce;
    dispatch_once(&hintOnce, ^{
        noBlindCopyHints = @[@"1password", @"bitwarden", @"keepass", @"lastpass",
                             @"dashlane", @"enpass", @"nordpass", @"protonpass", @"authy",
                             @"terminal", @"iterm", @"kitty", @"ghostty",
                             @"warp", @"alacritty", @"wezterm"];
    });
    for (NSString *hint in noBlindCopyHints) {
        if ([bidLower containsString:hint]) return YES;
    }
    return NO;
}

- (void)detectSelectedTextForPID:(pid_t)pid allowClipboardFallback:(BOOL)allowFallback atPoint:(NSPoint)pt {
    // 抬起后延迟 60ms 才检测，用户可能已切走；前台不是选区所在 App 就放弃，避免浮条串到别的 App
    if (!HaloFrontmostIsPID(pid)) return;
    BOOL isSecure = NO;
    NSString *focusedRole = nil;
    NSString *text = [self readAXSelectedTextForPID:pid isSecure:&isSecure focusedRole:&focusedRole];
    if (isSecure) return;

    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length >= 2) {
        [self showBarWithText:trimmed nearPoint:pt];
        return;
    }

    // Chromium / Electron 兜底：仅在真实拖选文字、焦点非控件/终端且未按修饰键时，静默 ⌘C 探测并立刻还原原剪贴板
    if (!allowFallback) return;
    if ([self shouldSkipClipboardFallbackForPID:pid focusedRole:focusedRole]) return;
    if (([NSEvent modifierFlags] & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) != 0) return;
    // 盲 ⌘C 只会落到前台 App：发之前再确认一次目标 PID 未变，防把别的 App 的内容拷出来
    if (!HaloFrontmostIsPID(pid)) return;

    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger beforeCount = pb.changeCount;
    NSArray *saved = HaloSnapshotPasteboard(pb);

    // 在静默 ⌘C 与还原原剪贴板的 220ms 窗口内抑制 Rust 剪贴板监控，防止误录未主动复制的选中文字
    halo_clipboard_suppress_ms(220);
    HaloPostKey(8 /* C */, kCGEventFlagMaskCommand);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.075 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (pb.changeCount == beforeCount) return;
        NSString *copied = [pb stringForType:NSPasteboardTypeString];
        HaloRestorePasteboard(pb, saved);

        NSString *clean = [copied stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (clean.length >= 2 && clean.length <= 20000) {
            [self showBarWithText:clean nearPoint:pt];
        }
    });
}

- (void)showBarWithText:(NSString *)text nearPoint:(NSPoint)pt {
    if (!_enabled || [self isSuppressed]) return;
    [self ensurePanel];
    _selectedText = [text copy];

    NSScreen *screen = [NSScreen mainScreen] ?: NSScreen.screens.firstObject;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(pt, s.frame)) { screen = s; break; }
    }
    NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    CGFloat w = [_barView requiredWidth];
    CGFloat h = 34.0;

    CGFloat x = round(pt.x - w * 0.5);
    x = MIN(MAX(x, vis.origin.x + 8.0), NSMaxX(vis) - w - 8.0);
    CGFloat y = round(pt.y + 14.0);
    if (y + h > NSMaxY(vis) - 6.0) {
        y = round(pt.y - h - 18.0);
    }

    _visible = YES;
    _panel.alphaValue = 0.0;
    [_panel setFrame:NSMakeRect(x, y - 5.0, w, h) display:NO];
    [_panel orderFrontRegardless];

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.13;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [_panel.animator setFrame:NSMakeRect(x, y, w, h) display:YES];
        [_panel.animator setAlphaValue:1.0];
    } completionHandler:nil];
}

- (void)hideBar {
    if (!_visible) return;
    _visible = NO;
    [_panel orderOut:nil];
}

- (void)selectionBarDidClickAction:(NSString *)actionId {
    NSString *text = [_selectedText copy];
    NSPoint anchor = NSMakePoint(NSMidX(_panel.frame), NSMaxY(_panel.frame));
    [self hideBar];
    if (text.length == 0) return;

    if ([actionId isEqualToString:@"copy"]) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:text forType:NSPasteboardTypeString];
        return;
    }

    if ([actionId isEqualToString:@"pin"]) {
        halo_native_pin_text(text.UTF8String);
        return;
    }

    // 翻译直接调用苹果系统原生 TranslationUIServices 气泡，严格避开所选文字区间 [_selMinY, _selMaxY] 不压字
    if ([actionId isEqualToString:@"translate"]) {
        halo_apple_translate_show_avoiding(text.UTF8String, _selAnchorX, _selMinY, _selMaxY);
        return;
    }

    NSString *title = @"Gemini";
    NSString *prompt = text;
    if ([actionId isEqualToString:@"explain"]) {
        title = @"Gemini · AI解读";
        prompt = [NSString stringWithFormat:@"请用简洁清晰的中文解读下面这段内容（直接给结论，不要客套）：\n\n%@", text];
    } else if ([actionId isEqualToString:@"summarize"]) {
        title = @"Gemini · 总结";
        prompt = [NSString stringWithFormat:@"请用 3-5 条简明要点总结下面这段内容的核心信息：\n\n%@", text];
    }

    // Gemini 模式默认走纯后台零弹窗 + 原生悬浮小窗回答，绝不打开/切去 Gemini.app
    if ([gAITarget isEqualToString:@"gemini"]) {
        halo_ai_popup_ask(title.UTF8String, prompt.UTF8String, anchor.x, anchor.y);
        return;
    }

    HaloDispatchToAI(prompt, nil);
}

@end

// ── C ABI 门面 ───────────────────────────────────────────────────────────

static BOOL HaloSelIsTempAIShotInPins(NSString *path) {
    if (path.length == 0) return NO;
    NSString *stdPath = [path stringByStandardizingPath];
    if (![stdPath.lastPathComponent hasPrefix:@"ai_shot_"]) return NO;
    NSString *pinsDir = [[NSHomeDirectory() stringByAppendingPathComponent:@".halo/pins"] stringByStandardizingPath];
    return [[stdPath stringByDeletingLastPathComponent] isEqualToString:pinsDir];
}

void halo_selection_bar_set_enabled(bool enabled, const char *target_utf8) {
    @autoreleasepool {
        NSString *target = (target_utf8 && target_utf8[0] != '\0')
            ? [NSString stringWithUTF8String:target_utf8]
            : nil;
        dispatch_block_t work = ^{
            NSString *resolved = (target.length > 0) ? target : (gAITarget ?: @"gemini");
            [[HaloSelectionBarController shared] setEnabled:enabled ? YES : NO target:resolved];
        };
        if ([NSThread isMainThread]) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_selection_bar_set_suppressed(bool suppressed) {
    @autoreleasepool {
        dispatch_block_t work = ^{
            [[HaloSelectionBarController shared] setSuppressed:suppressed ? YES : NO];
        };
        if ([NSThread isMainThread]) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_selection_bar_stop(void) {
    @autoreleasepool {
        dispatch_block_t work = ^{
            [[HaloSelectionBarController shared] stop];
        };
        if ([NSThread isMainThread]) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_ai_send_image_path(const char *path_utf8, const char *prompt_utf8) {
    if (!path_utf8 || path_utf8[0] == '\0') return;
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (path.length == 0) return;
        NSString *prompt = (prompt_utf8 && prompt_utf8[0] != '\0')
            ? ([NSString stringWithUTF8String:prompt_utf8] ?: @"请帮我解读这张截图里的内容：")
            : @"请帮我解读这张截图里的内容：";
        dispatch_block_t work = ^{
            // Gemini 模式：直接唤出 Gemini 原生迷你对话小屏并附上原图（支持真实看图，不强转文字）
            if ([gAITarget isEqualToString:@"gemini"]) {
                halo_ai_popup_ask_image(path.UTF8String, prompt.UTF8String);
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSData *raw = [NSData dataWithContentsOfFile:path];
                if (HaloSelIsTempAIShotInPins(path)) {
                    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
                }
                if (raw.length == 0) return;
                // 统一转为 PNG 字节，避免把 JPEG/HEIC/WebP 原始字节错标成 NSPasteboardTypePNG；
                // 转换失败且原始字节本身不是 PNG 时宁可只发提示词，也不贴一张坏图
                NSData *png = nil;
                NSImage *img = [[NSImage alloc] initWithData:raw];
                if (img) {
                    NSData *tiff = [img TIFFRepresentation];
                    NSBitmapImageRep *rep = tiff ? [NSBitmapImageRep imageRepWithData:tiff] : nil;
                    NSData *encoded = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                    if (encoded.length > 0) png = encoded;
                }
                if (!png) {
                    static const uint8_t kPNGMagic[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
                    if (raw.length >= sizeof(kPNGMagic) && memcmp(raw.bytes, kPNGMagic, sizeof(kPNGMagic)) == 0) {
                        png = raw;
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    HaloDispatchToAI(prompt, png);
                });
            });
        };
        if ([NSThread isMainThread]) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    }
}
