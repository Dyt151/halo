#import <AppKit/AppKit.h>
#import <objc/message.h>
#include <math.h>

// 在 macOS 26+ 上给指定 NSWindow 垫一层原生液态玻璃（NSGlassEffectView）。
// 成功返回 1；低版本系统不存在该类或窗口无效时返回 0（由 Rust 回退到 NSVisualEffectView）。
int halo_apply_liquid_glass(void *ns_window_ptr, double radius, int interactive) {
    if (ns_window_ptr == NULL || !isfinite(radius)) {
        return 0;
    }
    if (radius < 0) {
        radius = 0;
    }
    @autoreleasepool {
      @try {
        Class glassCls = NSClassFromString(@"NSGlassEffectView");
        if (glassCls == Nil || ![glassCls isSubclassOfClass:[NSView class]]) {
            return 0;
        }
        NSWindow *window = (__bridge NSWindow *)ns_window_ptr;
        if (![window isKindOfClass:[NSWindow class]]) {
            return 0;
        }
        NSView *contentView = window.contentView;
        if (!contentView) {
            return 0;
        }

        window.opaque = NO;
        window.backgroundColor = [NSColor clearColor];
        window.hasShadow = YES;

        NSView *glass = [[glassCls alloc] initWithFrame:contentView.bounds];
        if (!glass) {
            return 0;
        }
        glass.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        SEL setCornerRadiusSel = NSSelectorFromString(@"setCornerRadius:");
        if ([glass respondsToSelector:setCornerRadiusSel]) {
            ((void (*)(id, SEL, CGFloat))objc_msgSend)(glass, setCornerRadiusSel, (CGFloat)radius);
        }

        // NSGlassEffectViewStyleRegular = 0（自适应桌面明暗，文字对比度稳定）
        SEL setStyleSel = NSSelectorFromString(@"setStyle:");
        if ([glass respondsToSelector:setStyleSel]) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(glass, setStyleSel, (NSInteger)0);
        }

        // macOS 27+ 交互式液态玻璃微响应
        if (interactive != 0) {
            SEL setInteractiveSel = NSSelectorFromString(@"setEffectIsInteractive:");
            if ([glass respondsToSelector:setInteractiveSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(glass, setInteractiveSel, YES);
            }
        }

        contentView.wantsLayer = YES;
        [contentView addSubview:glass positioned:NSWindowBelow relativeTo:nil];
        return 1;
      } @catch (NSException *exception) {
        // 私有类行为随系统版本变化，异常绝不能穿过 C ABI 边界
        return 0;
      }
    }
}
