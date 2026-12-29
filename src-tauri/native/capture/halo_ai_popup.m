// Halo × Gemini 原生迷你对话（Mini Chat）调度器（halo_ai_popup.m）
//
// 不再自造回答小窗，直接唤醒 /Applications/Gemini.app 原生悬浮「迷你对话」小屏：
// 1. 通过 macOS Accessibility 触发 Gemini 菜单项「文件 → 打开迷你对话」（兼容中英文）；
// 2. 若迷你对话里已有旧对话，点击顶部「发起新对话」并确保处于对话模式（非任务模式）；
// 3. 文本问答：直接写入 AXTextArea 的 kAXValueAttribute（零剪贴板污染），再按下 send_button 提交；
// 4. 截图问答：先将 PNG 通过瞬时剪贴板 ⌘V 附到迷你对话输入框并立刻还原原剪贴板，再填入提示词提交；
// 5. 仅浮现 Gemini 原生迷你小屏，不打开完整大窗口。

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

extern void halo_native_notify(const char *title_utf8, const char *body_utf8);
extern void halo_native_log(const char *msg_utf8);

static NSString *const kGeminiBid     = @"com.google.GeminiMacOS";
static NSString *const kGeminiAppPath = @"/Applications/Gemini.app";
static NSString *const kTransientType = @"org.nspasteboard.TransientType";

// ── AX 工具 ──────────────────────────────────────────────────────────────

static NSString *GMiniAXStr(AXUIElementRef el, CFStringRef attr) {
    if (!el) return @"";
    AXUIElementSetMessagingTimeout(el, 0.5f);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return @"";
    NSString *res = @"";
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)val copy];
    }
    CFRelease(val);
    return res;
}

static BOOL GMiniAXBool(AXUIElementRef el, CFStringRef attr) {
    if (!el) return NO;
    AXUIElementSetMessagingTimeout(el, 0.5f);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return NO;
    BOOL res = NO;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        res = CFBooleanGetValue((CFBooleanRef)val) ? YES : NO;
    } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        res = [(__bridge NSNumber *)val boolValue];
    }
    CFRelease(val);
    return res;
}

static NSArray *GMiniAXChildren(AXUIElementRef el) {
    if (!el) return @[];
    AXUIElementSetMessagingTimeout(el, 0.5f);
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &val) != kAXErrorSuccess || !val) return @[];
    NSArray *res = @[];
    if (CFGetTypeID(val) == CFArrayGetTypeID()) {
        res = [(__bridge NSArray *)val copy];
    }
    CFRelease(val);
    return res;
}

static AXUIElementRef GMiniAXFind(AXUIElementRef el, int depth, int maxDepth, BOOL (^pred)(AXUIElementRef)) {
    if (!el || depth > maxDepth) return NULL;
    if (pred(el)) {
        CFRetain(el);
        return el;
    }
    NSArray *children = GMiniAXChildren(el);
    NSUInteger limit = MIN(children.count, (NSUInteger)80);
    for (NSUInteger i = 0; i < limit; i++) {
        AXUIElementRef hit = GMiniAXFind((__bridge AXUIElementRef)children[i], depth + 1, maxDepth, pred);
        if (hit) return hit;
    }
    return NULL;
}

static BOOL GMiniIsMiniChatWindow(AXUIElementRef w) {
    if (!w) return NO;
    NSString *title = GMiniAXStr(w, kAXTitleAttribute);
    if ([title containsString:@"迷你对话"] || [title.lowercaseString containsString:@"mini chat"]) {
        return YES;
    }
    // 兜底：检查是否存在「打开完整应用」按钮且窗口宽度 <= 560
    CFTypeRef sv = NULL;
    CGSize sz = CGSizeZero;
    if (AXUIElementCopyAttributeValue(w, kAXSizeAttribute, &sv) == kAXErrorSuccess && sv) {
        if (CFGetTypeID(sv) == AXValueGetTypeID()) {
            AXValueGetValue((AXValueRef)sv, kAXValueCGSizeType, &sz);
        }
        CFRelease(sv);
    }
    if (sz.width > 180.0 && sz.width <= 560.0) {
        AXUIElementRef expandBtn = GMiniAXFind(w, 0, 8, ^BOOL(AXUIElementRef el) {
            if (![GMiniAXStr(el, kAXRoleAttribute) isEqualToString:@"AXButton"]) return NO;
            NSString *d = GMiniAXStr(el, kAXDescriptionAttribute);
            return [d isEqualToString:@"打开完整应用"] || [d.lowercaseString isEqualToString:@"open full app"];
        });
        if (expandBtn) {
            CFRelease(expandBtn);
            return YES;
        }
    }
    return NO;
}

static AXUIElementRef GMiniFindMiniChatWindow(AXUIElementRef axApp) {
    if (!axApp) return NULL;
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &val) != kAXErrorSuccess || !val) return NULL;
    AXUIElementRef found = NULL;
    if (CFGetTypeID(val) == CFArrayGetTypeID()) {
        NSArray *wins = (__bridge NSArray *)val;
        for (id obj in wins) {
            AXUIElementRef w = (__bridge AXUIElementRef)obj;
            if (GMiniIsMiniChatWindow(w)) {
                found = w;
                CFRetain(found);
                break;
            }
        }
    }
    CFRelease(val);
    return found;
}

static BOOL GMiniPressMenuItem(AXUIElementRef axApp, NSArray<NSString *> *titles) {
    if (!axApp) return NO;
    CFTypeRef mbVal = NULL;
    if (AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute, &mbVal) != kAXErrorSuccess || !mbVal) return NO;
    AXUIElementRef mb = (AXUIElementRef)mbVal;
    AXUIElementRef item = GMiniAXFind(mb, 0, 5, ^BOOL(AXUIElementRef el) {
        if (![GMiniAXStr(el, kAXRoleAttribute) isEqualToString:@"AXMenuItem"]) return NO;
        NSString *t = GMiniAXStr(el, kAXTitleAttribute);
        return [titles containsObject:t];
    });
    CFRelease(mb);
    if (!item) return NO;
    AXError err = AXUIElementPerformAction(item, kAXPressAction);
    CFRelease(item);
    return (err == kAXErrorSuccess);
}

static void GMiniPostKey(CGKeyCode keyCode, CGEventFlags flags) {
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

static NSArray<NSDictionary<NSString *, NSData *> *> *GMiniSnapshotPasteboard(NSPasteboard *pb) {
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

static void GMiniRestorePasteboard(NSPasteboard *pb, NSArray<NSDictionary<NSString *, NSData *> *> *snap) {
    [pb clearContents];
    if (snap.count == 0) return;
    NSMutableArray<NSPasteboardItem *> *items = [NSMutableArray arrayWithCapacity:snap.count];
    for (NSDictionary<NSString *, NSData *> *dict in snap) {
        NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
        for (NSString *type in dict) {
            [item setData:dict[type] forType:type];
        }
        [item setData:[NSData data] forType:kTransientType];
        [items addObject:item];
    }
    [pb writeObjects:items];
}

// AI 分发必须串行：并发分发会在同一输入框/剪贴板上交错盲发 ⌘V、回车，互相串话甚至误发。
static dispatch_queue_t GMiniDispatchQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.halo.gemini-minichat", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// 盲发按键（⌘V/回车）只会落到当前前台 App；发送前必须确认前台仍是 Gemini，
// 否则用户中途切走时按键会打进别的 App（回车甚至可能在聊天软件里误发消息）。
static BOOL GMiniFrontmostIsPID(pid_t pid) {
    return pid > 0 && [[NSWorkspace sharedWorkspace] frontmostApplication].processIdentifier == pid;
}

// 非 PNG 图片（JPEG/HEIC/WebP 等）先转 PNG 再标 NSPasteboardTypePNG，
// 否则把原始字节错标成 PNG，目标 App 读到的是一张坏图。转不了返回 nil。
static NSData *GMiniEnsurePNGData(NSData *data) {
    if (data.length == 0) return nil;
    static const uint8_t kPNGMagic[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
    if (data.length >= sizeof(kPNGMagic) && memcmp(data.bytes, kPNGMagic, sizeof(kPNGMagic)) == 0) {
        return data;
    }
    NSImage *img = [[NSImage alloc] initWithData:data];
    NSData *tiff = img ? [img TIFFRepresentation] : nil;
    NSBitmapImageRep *rep = tiff ? [NSBitmapImageRep imageRepWithData:tiff] : nil;
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return png.length > 0 ? png : nil;
}

// ── 核心：打开 Gemini 原生迷你对话小屏并投递问题（文本或图片+文本） ─────────

static void GMiniDispatch(NSString *prompt, NSData *optionalPngData) {
    dispatch_async(GMiniDispatchQueue(), ^{
        if (!AXIsProcessTrusted()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                halo_native_notify("Halo AI", "需要「辅助功能」权限才能调用 Gemini 迷你对话。");
            });
            return;
        }

        // 1. 确保 Gemini.app 已启动（先在后台启动，避免闪现完整大窗口）
        NSRunningApplication *app = [NSRunningApplication runningApplicationsWithBundleIdentifier:kGeminiBid].firstObject;
        if (!app) {
            if (![[NSFileManager defaultManager] fileExistsAtPath:kGeminiAppPath]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSPasteboard *pb = [NSPasteboard generalPasteboard];
                    [pb clearContents];
                    if (prompt.length > 0) [pb setString:prompt forType:NSPasteboardTypeString];
                    halo_native_notify("未找到 Gemini.app", "提示词已复制到剪贴板。");
                });
                return;
            }
            NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
            cfg.activates = NO;
            cfg.hides = YES;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [[NSWorkspace sharedWorkspace] openApplicationAtURL:[NSURL fileURLWithPath:kGeminiAppPath]
                                                  configuration:cfg
                                              completionHandler:^(NSRunningApplication * _Nullable launched, NSError * _Nullable err) {
                (void)launched; (void)err;
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
            for (int i = 0; i < 40; i++) {
                app = [NSRunningApplication runningApplicationsWithBundleIdentifier:kGeminiBid].firstObject;
                if (app) break;
                usleep(120000);
            }
        }
        if (!app) {
            dispatch_async(dispatch_get_main_queue(), ^{
                halo_native_notify("Halo AI", "无法启动 Gemini.app。");
            });
            return;
        }

        pid_t geminiPID = app.processIdentifier;
        AXUIElementRef axApp = AXUIElementCreateApplication(geminiPID);
        if (!axApp) {
            // AXUIElementCreateApplication 失败返回 NULL，后续 CFRelease(NULL) 会直接崩溃
            dispatch_async(dispatch_get_main_queue(), ^{
                halo_native_notify("Halo AI", "无法连接 Gemini.app 的辅助功能接口。");
            });
            return;
        }
        // Gemini 卡死时 AX 调用默认要等数秒；分发在串行队列上，一次卡死会堵住后面所有请求
        AXUIElementSetMessagingTimeout(axApp, 1.0f);

        // 2. 触发 Gemini 原生「打开迷你对话」（冷启动时菜单栏可能滞后几百毫秒，持续重试直到菜单就绪）
        AXUIElementRef miniWin = GMiniFindMiniChatWindow(axApp);
        if (!miniWin) {
            BOOL pressed = NO;
            for (int i = 0; i < 45; i++) {
                if (!pressed && (i % 4 == 0)) {
                    pressed = GMiniPressMenuItem(axApp, @[@"打开迷你对话", @"Open Mini Chat", @"Open mini chat"]);
                    if (!pressed) {
                        pressed = GMiniPressMenuItem(axApp, @[@"打开/关闭迷你对话", @"Toggle Mini Chat"]);
                    }
                }
                usleep(120000);
                miniWin = GMiniFindMiniChatWindow(axApp);
                if (miniWin) break;
            }
        }

        if (!miniWin) {
            CFRelease(axApp);
            dispatch_async(dispatch_get_main_queue(), ^{
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                if (prompt.length > 0) [pb setString:prompt forType:NSPasteboardTypeString];
                halo_native_notify("未能打开 Gemini 迷你对话", "提示词已复制到剪贴板，请确认 Gemini 已登录。");
            });
            return;
        }

        // 3. 把迷你对话小屏显露并前置到前台
        dispatch_sync(dispatch_get_main_queue(), ^{
            if (app.isHidden) [app unhide];
            [app activateWithOptions:0];
        });
        AXUIElementPerformAction(miniWin, kAXRaiseAction);
        usleep(140000);

        // 4. 若迷你对话里已有旧对话（标题不含「新对话」），点击小屏顶部的「发起新对话」按钮
        NSString *winTitle = GMiniAXStr(miniWin, kAXTitleAttribute);
        if (![winTitle containsString:@"新对话"] && ![winTitle.lowercaseString containsString:@"new chat"]) {
            AXUIElementRef newBtn = GMiniAXFind(miniWin, 0, 12, ^BOOL(AXUIElementRef el) {
                if (![GMiniAXStr(el, kAXRoleAttribute) isEqualToString:@"AXButton"]) return NO;
                NSString *d = GMiniAXStr(el, kAXDescriptionAttribute);
                return [d isEqualToString:@"发起新对话"] || [d.lowercaseString isEqualToString:@"new chat"];
            });
            if (newBtn) {
                AXUIElementPerformAction(newBtn, kAXPressAction);
                CFRelease(newBtn);
                usleep(260000);
                CFRelease(miniWin);
                miniWin = GMiniFindMiniChatWindow(axApp);
                if (!miniWin) { CFRelease(axApp); return; }
            }
        }

        // 5. 确保处于普通对话模式（而非任务模式）
        AXUIElementRef modeBtn = GMiniAXFind(miniWin, 0, 14, ^BOOL(AXUIElementRef el) {
            return [GMiniAXStr(el, CFSTR("AXIdentifier")) isEqualToString:@"chat-input-mode-assign"];
        });
        if (modeBtn) {
            NSString *help = GMiniAXStr(modeBtn, kAXHelpAttribute);
            if ([help containsString:@"切换到对话"] || [help.lowercaseString containsString:@"switch to chat"]) {
                AXUIElementPerformAction(modeBtn, kAXPressAction);
                usleep(200000);
            }
            CFRelease(modeBtn);
        }

        // 6. 定位迷你对话输入框
        AXUIElementRef ta = NULL;
        for (int i = 0; i < 15; i++) {
            ta = GMiniAXFind(miniWin, 0, 14, ^BOOL(AXUIElementRef el) {
                return [GMiniAXStr(el, kAXRoleAttribute) isEqualToString:@"AXTextArea"];
            });
            if (ta) break;
            usleep(80000);
        }
        if (!ta) {
            CFRelease(miniWin);
            CFRelease(axApp);
            dispatch_async(dispatch_get_main_queue(), ^{
                halo_native_notify("Halo AI", "未找到 Gemini 迷你对话输入框。");
            });
            return;
        }

        AXUIElementSetAttributeValue(ta, kAXFocusedAttribute, kCFBooleanTrue);

        // 7. 如有截图，先用瞬时剪贴板 ⌘V 附上图片，再还原原剪贴板
        if (optionalPngData.length > 0) {
            __block NSArray *savedPb = nil;
            __block BOOL didPasteImage = NO;
            dispatch_sync(dispatch_get_main_queue(), ^{
                // 前台已不是 Gemini 时绝不盲发 ⌘V，避免把截图贴进用户刚切过去的 App
                if (!GMiniFrontmostIsPID(geminiPID)) {
                    halo_native_log("gemini_minichat: frontmost app changed, skip image paste");
                    return;
                }
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                savedPb = GMiniSnapshotPasteboard(pb);
                [pb clearContents];
                NSPasteboardItem *imgItem = [[NSPasteboardItem alloc] init];
                [imgItem setData:optionalPngData forType:NSPasteboardTypePNG];
                [imgItem setData:[NSData data] forType:kTransientType];
                [pb writeObjects:@[imgItem]];
                GMiniPostKey(9 /* V */, kCGEventFlagMaskCommand);
                didPasteImage = YES;
            });
            if (!didPasteImage) {
                CFRelease(ta);
                CFRelease(miniWin);
                CFRelease(axApp);
                dispatch_async(dispatch_get_main_queue(), ^{
                    halo_native_notify("Halo AI", "Gemini 不在前台，已取消发送截图（避免发错窗口）。");
                });
                return;
            }
            usleep(320000);
            dispatch_sync(dispatch_get_main_queue(), ^{
                GMiniRestorePasteboard([NSPasteboard generalPasteboard], savedPb);
            });
        }

        // 8. 直接写入提示词（零剪贴板污染）
        if (prompt.length > 0) {
            AXError setErr = AXUIElementSetAttributeValue(ta, kAXValueAttribute, (__bridge CFTypeRef)prompt);
            if (setErr != kAXErrorSuccess) {
                // 极少数场景回退瞬时粘贴
                __block NSArray *savedPb = nil;
                __block BOOL didPasteText = NO;
                dispatch_sync(dispatch_get_main_queue(), ^{
                    // 同上：前台已变就不盲发 ⌘V，宁可不填也不能贴错 App
                    if (!GMiniFrontmostIsPID(geminiPID)) {
                        halo_native_log("gemini_minichat: frontmost app changed, skip text paste");
                        return;
                    }
                    NSPasteboard *pb = [NSPasteboard generalPasteboard];
                    savedPb = GMiniSnapshotPasteboard(pb);
                    [pb clearContents];
                    NSPasteboardItem *txtItem = [[NSPasteboardItem alloc] init];
                    [txtItem setString:prompt forType:NSPasteboardTypeString];
                    [txtItem setData:[NSData data] forType:kTransientType];
                    [pb writeObjects:@[txtItem]];
                    GMiniPostKey(9 /* V */, kCGEventFlagMaskCommand);
                    didPasteText = YES;
                });
                if (didPasteText) {
                    usleep(180000);
                    dispatch_sync(dispatch_get_main_queue(), ^{
                        GMiniRestorePasteboard([NSPasteboard generalPasteboard], savedPb);
                    });
                }
            }
        }
        CFRelease(ta);
        usleep(160000);

        // 9. 按下 send_button 提交
        BOOL sent = NO;
        for (int i = 0; i < 20; i++) {
            AXUIElementRef curW = GMiniFindMiniChatWindow(axApp);
            if (curW) {
                AXUIElementRef sb = GMiniAXFind(curW, 0, 14, ^BOOL(AXUIElementRef el) {
                    return [GMiniAXStr(el, CFSTR("AXIdentifier")) isEqualToString:@"send_button"];
                });
                if (sb) {
                    if (GMiniAXBool(sb, kAXEnabledAttribute)) {
                        sent = (AXUIElementPerformAction(sb, kAXPressAction) == kAXErrorSuccess);
                    }
                    CFRelease(sb);
                }
                CFRelease(curW);
                if (sent) break;
            }
            usleep(100000);
        }
        if (!sent) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                // 回车是盲发：前台已不是 Gemini 时绝不发送，避免在别的 App 里误触发回车
                if (GMiniFrontmostIsPID(geminiPID)) {
                    GMiniPostKey(36 /* Return */, 0);
                } else {
                    halo_native_log("gemini_minichat: frontmost app changed, skip Return fallback");
                    halo_native_notify("Halo AI", "Gemini 不在前台，问题已填入但未自动发送。");
                }
            });
        }

        CFRelease(miniWin);
        CFRelease(axApp);
        halo_native_log("gemini_minichat: dispatched prompt directly to native Gemini Mini Chat");
    });
}

// ── 苹果原生即时翻译浮层（TranslationUIServices / LTUITranslationViewController） ──

static Class HaloLoadAppleTranslateVCClass(void) {
    static Class vcCls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/TranslationUIServices.framework/TranslationUIServices", RTLD_LAZY | RTLD_LOCAL);
        vcCls = NSClassFromString(@"LTUITranslationViewController");
    });
    return vcCls;
}

static BOOL HaloTextIsMostlyChinese(NSString *text) {
    NSUInteger cjk = 0, latin = 0;
    NSUInteger len = MIN(text.length, (NSUInteger)600);
    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [text characterAtIndex:i];
        if ((ch >= 0x4E00 && ch <= 0x9FFF) || (ch >= 0x3400 && ch <= 0x4DBF)) {
            cjk++;
        } else if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) {
            latin++;
        }
    }
    return (cjk > 0 && cjk * 2 >= latin);
}

@interface HaloAppleTranslateController : NSObject <NSPopoverDelegate>
+ (instancetype)shared;
- (BOOL)showText:(NSString *)text anchorX:(CGFloat)x avoidMinY:(CGFloat)minY avoidMaxY:(CGFloat)maxY;
- (void)close;
@end

@implementation HaloAppleTranslateController {
    NSPanel *_anchorPanel;
    NSPopover *_popover;
    NSViewController *_vc;
    id _globalMonitor;
    id _localMonitor;
}

+ (instancetype)shared {
    static HaloAppleTranslateController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HaloAppleTranslateController alloc] init];
    });
    return inst;
}

- (void)removeMonitors {
    if (_globalMonitor) {
        [NSEvent removeMonitor:_globalMonitor];
        _globalMonitor = nil;
    }
    if (_localMonitor) {
        [NSEvent removeMonitor:_localMonitor];
        _localMonitor = nil;
    }
}

- (void)close {
    [self removeMonitors];
    NSPopover *pop = _popover;
    NSViewController *vc = _vc;
    _popover = nil;
    _vc = nil;
    if (pop) {
        pop.delegate = nil;
        pop.animates = NO;
        if (pop.isShown) {
            [pop close];
        }
    }
    if (vc) {
        @try {
            SEL sel = NSSelectorFromString(@"popoverDidClose:");
            if ([vc respondsToSelector:sel]) {
                // NSPopoverDelegate 的 popoverDidClose: 参数是 NSNotification（object 为 popover），
                // 直接传 NSPopover 本身类型不对，私有 VC 若读 notification.object/userInfo 会误判甚至崩溃
                NSNotification *note = [NSNotification notificationWithName:NSPopoverDidCloseNotification object:pop];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [vc performSelector:sel withObject:note];
#pragma clang diagnostic pop
            }
        } @catch (__unused NSException *ex) {}
    }
    [_anchorPanel orderOut:nil];
}

- (void)popoverDidClose:(NSNotification *)notification {
    if (notification.object && notification.object != _popover) {
        return;
    }
    halo_native_log("apple_translate: popoverDidClose");
    [self removeMonitors];
    NSViewController *vc = _vc;
    _vc = nil;
    _popover = nil;
    if (vc) {
        @try {
            SEL sel = NSSelectorFromString(@"popoverDidClose:");
            if ([vc respondsToSelector:sel]) {
                // 转发原始 NSNotification，参数类型与 NSPopoverDelegate 约定一致
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [vc performSelector:sel withObject:notification];
#pragma clang diagnostic pop
            }
        } @catch (__unused NSException *ex) {}
    }
    [_anchorPanel orderOut:nil];
}

- (BOOL)showText:(NSString *)text anchorX:(CGFloat)x avoidMinY:(CGFloat)minY avoidMaxY:(CGFloat)maxY {
    Class vcCls = HaloLoadAppleTranslateVCClass();
    if (!vcCls || text.length == 0) return NO;

    [self close];

    NSPoint refPt = NSMakePoint(x, (minY + maxY) * 0.5);
    NSScreen *screen = [NSScreen mainScreen] ?: NSScreen.screens.firstObject;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(refPt, s.frame)) { screen = s; break; }
    }
    NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);

    // 精确避开所选文字区间 [minY, maxY]：
    // - 下方空间够（>=345pt）→ 锚在选区下沿下方，气泡向下展开，箭头指回原文底部（不压字）
    // - 否则上方空间够（>=345pt）→ 锚在选区上沿上方，气泡向上展开，箭头指回原文顶部（不压字）
    // - 选区太高上下都不够 → 摆到光标左/右侧，绝不盖住文字
    CGFloat popH = 345.0;
    CGFloat popW = 415.0;
    CGFloat gap = 10.0;
    CGFloat spaceBelow = minY - vis.origin.y;
    CGFloat spaceAbove = NSMaxY(vis) - maxY;

    CGFloat ax = MIN(MAX(round(x), vis.origin.x + 210.0), NSMaxX(vis) - 210.0);
    CGFloat ay = 0;
    NSRectEdge edge = NSRectEdgeMinY;

    if (spaceBelow >= popH) {
        ay = MAX(vis.origin.y + popH, round(minY - gap));
        edge = NSRectEdgeMinY;
    } else if (spaceAbove >= popH) {
        ay = MIN(NSMaxY(vis) - popH, round(maxY + gap));
        edge = NSRectEdgeMaxY;
    } else if (NSMaxX(vis) - x >= popW) {
        ax = MIN(NSMaxX(vis) - popW, round(x + 24.0));
        ay = MIN(MAX(round((minY + maxY) * 0.5), vis.origin.y + 170.0), NSMaxY(vis) - 170.0);
        edge = NSRectEdgeMaxX;
    } else if (x - vis.origin.x >= popW) {
        ax = MAX(vis.origin.x + popW, round(x - 24.0));
        ay = MIN(MAX(round((minY + maxY) * 0.5), vis.origin.y + 170.0), NSMaxY(vis) - 170.0);
        edge = NSRectEdgeMinX;
    } else if (spaceAbove >= spaceBelow) {
        ay = round(maxY + gap);
        edge = NSRectEdgeMaxY;
    } else {
        ay = round(minY - gap);
        edge = NSRectEdgeMinY;
    }

    if (!_anchorPanel) {
        NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(ax - 2, ay - 2, 4, 4)
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        p.opaque = NO;
        p.backgroundColor = [NSColor clearColor];
        p.hasShadow = NO;
        p.hidesOnDeactivate = NO;
        p.releasedWhenClosed = NO;
        p.level = NSFloatingWindowLevel + 6;
        p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        _anchorPanel = p;
    }
    [_anchorPanel setFrame:NSMakeRect(ax - 2, ay - 2, 4, 4) display:NO];
    [_anchorPanel orderFrontRegardless];

    NSViewController *vc = [[vcCls alloc] initWithNibName:nil bundle:nil];
    if (!vc) {
        [_anchorPanel orderOut:nil];
        return NO;
    }

    NSAttributedString *attr = [[NSAttributedString alloc] initWithString:text];
    NSString *targetID = HaloTextIsMostlyChinese(text) ? @"en_US" : @"zh_CN";
    @try {
        [vc setValue:attr forKey:@"text"];
        [vc setValue:[NSLocale localeWithLocaleIdentifier:targetID] forKey:@"targetLocale"];
    } @catch (__unused NSException *ex) {
        [_anchorPanel orderOut:nil];
        return NO;
    }

    NSPopover *pop = [[NSPopover alloc] init];
    pop.contentViewController = vc;
    // 必须用 ApplicationDefined：后台非激活应用里 Transient 会被 AppKit 立刻自动关闭
    pop.behavior = NSPopoverBehaviorApplicationDefined;
    pop.animates = YES;
    pop.delegate = self;

    _vc = vc;
    _popover = pop;

    [pop showRelativeToRect:_anchorPanel.contentView.bounds
                     ofView:_anchorPanel.contentView
              preferredEdge:edge];

    NSWindow *popWin = vc.view.window;
    if (popWin) {
        popWin.level = NSFloatingWindowLevel + 6;
        popWin.hidesOnDeactivate = NO;
        [popWin orderFrontRegardless];
    }

    // 延迟 180ms 安装外部点击/Esc 关闭监听，避免触发「翻译」按钮的那次点击误关气泡
    __weak HaloAppleTranslateController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        HaloAppleTranslateController *strong = weakSelf;
        if (!strong || strong->_popover != pop || !pop.isShown) return;
        [strong removeMonitors];
        strong->_globalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskKeyDown)
                                                                        handler:^(NSEvent *e) {
            HaloAppleTranslateController *s = weakSelf;
            if (!s || !s->_popover || !s->_popover.isShown) return;
            if (e.type == NSEventTypeKeyDown) {
                if (e.keyCode == 53) {
                    dispatch_async(dispatch_get_main_queue(), ^{ [s close]; });
                }
                return;
            }
            NSWindow *pw = s->_vc.view.window;
            NSPoint loc = [NSEvent mouseLocation];
            if (pw && !NSPointInRect(loc, NSInsetRect(pw.frame, -16.0, -16.0))) {
                dispatch_async(dispatch_get_main_queue(), ^{ [s close]; });
            }
        }];
        strong->_localMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown) handler:^NSEvent *(NSEvent *e) {
            HaloAppleTranslateController *s = weakSelf;
            if (!s || !s->_popover || !s->_popover.isShown) return e;
            if (e.type == NSEventTypeKeyDown) {
                if (e.keyCode == 53) {
                    [s close];
                    return nil;
                }
                return e;
            }
            NSWindow *pw = s->_vc.view.window;
            NSPoint loc = [NSEvent mouseLocation];
            if (pw && !NSPointInRect(loc, NSInsetRect(pw.frame, -16.0, -16.0))) {
                [s close];
            }
            return e;
        }];
    });

    NSString *logMsg = [NSString stringWithFormat:@"apple_translate: shown native popover target=%@ win=%@ frame=%@",
        targetID, popWin ? @"YES" : @"NO", popWin ? NSStringFromRect(popWin.frame) : @"nil"];
    halo_native_log(logMsg.UTF8String);
    return YES;
}

@end

// ── C ABI 门面 ───────────────────────────────────────────────────────────

static BOOL HaloIsTempAIShotInPins(NSString *path) {
    if (path.length == 0) return NO;
    NSString *stdPath = [path stringByStandardizingPath];
    if (![stdPath.lastPathComponent hasPrefix:@"ai_shot_"]) return NO;
    NSString *pinsDir = [[NSHomeDirectory() stringByAppendingPathComponent:@".halo/pins"] stringByStandardizingPath];
    NSString *parent = [stdPath stringByDeletingLastPathComponent];
    return [parent isEqualToString:pinsDir];
}

void halo_ai_popup_ask(const char *title_utf8, const char *prompt_utf8, double x, double y) {
    (void)title_utf8; (void)x; (void)y;
    if (!prompt_utf8 || prompt_utf8[0] == '\0') return;
    // C 入口绝不能让 ObjC 异常穿过 FFI 边界（Rust 侧无法展开，会直接 abort）
    @try {
        @autoreleasepool {
            NSString *prompt = [NSString stringWithUTF8String:prompt_utf8];
            if (prompt.length == 0) return; // 非法 UTF-8 时 prompt 为 nil，length 为 0
            GMiniDispatch(prompt, nil);
        }
    } @catch (NSException *ex) {
        halo_native_log([[NSString stringWithFormat:@"halo_ai_popup_ask exception: %@", ex.reason] UTF8String] ?: "halo_ai_popup_ask exception");
    }
}

void halo_ai_popup_ask_image(const char *png_path_utf8, const char *prompt_utf8) {
    if (!png_path_utf8 || png_path_utf8[0] == '\0') return;
    @try {
        @autoreleasepool {
            NSString *path = [NSString stringWithUTF8String:png_path_utf8];
            if (path.length == 0) return; // 非法 UTF-8 时 path 为 nil
            NSString *prompt = (prompt_utf8 && prompt_utf8[0] != '\0')
                ? ([NSString stringWithUTF8String:prompt_utf8] ?: @"请帮我解读这张截图里的内容：")
                : @"请帮我解读这张截图里的内容：";
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @try {
                    NSData *raw = [NSData dataWithContentsOfFile:path];
                    // 仅清理 Halo 自己落在 ~/.halo/pins/ai_shot_*.png 里的截图临时文件，绝不误删用户任意同名文件
                    if (HaloIsTempAIShotInPins(path)) {
                        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
                    }
                    if (raw.length == 0) return;
                    // 入口名虽叫 png_path，实际可能是 JPEG/HEIC；统一转 PNG 再投递，避免错标类型
                    NSData *png = GMiniEnsurePNGData(raw);
                    if (png.length == 0) {
                        halo_native_log("halo_ai_popup_ask_image: image is not decodable, skip");
                        return;
                    }
                    GMiniDispatch(prompt, png);
                } @catch (NSException *ex) {
                    halo_native_log([[NSString stringWithFormat:@"halo_ai_popup_ask_image exception: %@", ex.reason] UTF8String] ?: "halo_ai_popup_ask_image exception");
                }
            });
        }
    } @catch (NSException *ex) {
        halo_native_log([[NSString stringWithFormat:@"halo_ai_popup_ask_image exception: %@", ex.reason] UTF8String] ?: "halo_ai_popup_ask_image exception");
    }
}

bool halo_apple_translate_show_avoiding(const char *text_utf8, double x, double min_y, double max_y) {
    if (!text_utf8 || text_utf8[0] == '\0') return false;
    @autoreleasepool {
        @try {
            NSString *text = [NSString stringWithUTF8String:text_utf8];
            if (text.length == 0) return false; // 非法 UTF-8 时 text 为 nil，不能把 (null) 当原文投递
            __block BOOL ok = NO;
            dispatch_block_t work = ^{
                // 异步执行时外层 @try 已失效，块内也要兜住私有 TranslationUIServices 的异常
                @try {
                    ok = [[HaloAppleTranslateController shared] showText:text anchorX:(CGFloat)x avoidMinY:(CGFloat)min_y avoidMaxY:(CGFloat)max_y];
                } @catch (NSException *ex) {
                    halo_native_log([[NSString stringWithFormat:@"apple_translate exception: %@", ex.reason] UTF8String] ?: "apple_translate exception");
                    ok = NO;
                }
                if (!ok) {
                    NSString *fallback = [NSString stringWithFormat:@"请把下面这段内容翻译成自然流畅的中文（如果原文已是中文，则翻译成地道英文；直接输出译文）：\n\n%@", text];
                    GMiniDispatch(fallback, nil);
                }
            };
            if ([NSThread isMainThread]) {
                work();
                return ok ? true : false;
            }
            dispatch_async(dispatch_get_main_queue(), work);
            return true;
        } @catch (NSException *ex) {
            halo_native_log([[NSString stringWithFormat:@"halo_apple_translate_show_avoiding exception: %@", ex.reason] UTF8String] ?: "halo_apple_translate_show_avoiding exception");
            return false;
        }
    }
}

bool halo_apple_translate_show(const char *text_utf8, double x, double y) {
    return halo_apple_translate_show_avoiding(text_utf8, x, y - 14.0, y + 14.0);
}

bool halo_apple_translate_at_cursor(const char *text_utf8) {
    if (!text_utf8 || text_utf8[0] == '\0') return false;
    @autoreleasepool {
        @try {
            NSString *text = [NSString stringWithUTF8String:text_utf8];
            if (text.length == 0) return false; // 非法 UTF-8 时 text 为 nil，UTF8String 会是 NULL
            dispatch_block_t work = ^{
                NSPoint mouse = [NSEvent mouseLocation];
                halo_apple_translate_show(text.UTF8String, mouse.x, mouse.y);
            };
            if ([NSThread isMainThread]) {
                work();
            } else {
                dispatch_async(dispatch_get_main_queue(), work);
            }
            return true;
        } @catch (NSException *ex) {
            halo_native_log([[NSString stringWithFormat:@"halo_apple_translate_at_cursor exception: %@", ex.reason] UTF8String] ?: "halo_apple_translate_at_cursor exception");
            return false;
        }
    }
}

void halo_apple_translate_close(void) {
    @autoreleasepool {
        dispatch_block_t work = ^{
            @try {
                [[HaloAppleTranslateController shared] close];
            } @catch (NSException *ex) {
                halo_native_log([[NSString stringWithFormat:@"halo_apple_translate_close exception: %@", ex.reason] UTF8String] ?: "halo_apple_translate_close exception");
            }
        };
        @try {
            if ([NSThread isMainThread]) work();
            else dispatch_async(dispatch_get_main_queue(), work);
        } @catch (__unused NSException *ex) {}
    }
}

void halo_ai_popup_close(void) {
    halo_apple_translate_close();
}
