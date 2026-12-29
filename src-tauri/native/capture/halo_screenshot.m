// Halo 微信同款原生截图工具（halo_screenshot.m）
//
// 完整复刻 macOS 微信截图高频交互：
// 1. 瞬时冻屏（macOS 14+ ScreenCaptureKit 内存直截，失败自动降级 screencapture），1:1 Retina 清晰度；
// 2. 悬停自动识别窗口边界 + 绿框 (#2DC160) + 实时尺寸标签，单击选窗 / 拖拽自由框选 / 8 手柄微调；
// 3. 暗色药丸工具条（三组分区）：
//    - 标注：矩形 / 椭圆 / 箭头 / 画笔 / 真像素马赛克 / 行内文字 + 3 档线宽与 6 色子条
//    - 智能：本地 Vision OCR 提字复制 / 一键发给 Siri AI（或 Gemini）
//    - 动作：撤销 (⌘Z) / 保存桌面 (⌘S) / 钉到屏幕（复用 Halo 悬浮贴图）/ 隔空投送 / 取消 (Esc) / 完成复制 (Enter)

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

extern char *halo_ocr_recognize_file(const char *path_utf8);
extern void halo_ocr_free(char *ptr);
extern void halo_native_pin_image_file(const char *path_utf8, uint32_t width, uint32_t height);
extern void halo_native_notify(const char *title_utf8, const char *body_utf8);
extern void halo_native_log(const char *msg_utf8);
extern void halo_selection_bar_set_suppressed(bool suppressed);
extern void halo_notch_shelf_set_suppressed(bool suppressed);
extern void halo_ai_send_image_path(const char *path_utf8, const char *prompt_utf8);
extern void halo_share_to_album_file(const char *path_utf8);
extern bool halo_apple_translate_show(const char *text_utf8, double x, double y);
extern void halo_apple_translate_close(void);

typedef NS_ENUM(NSInteger, HaloShotTool) {
    HaloShotToolNone = 0,
    HaloShotToolRect,
    HaloShotToolEllipse,
    HaloShotToolArrow,
    HaloShotToolPen,
    HaloShotToolMosaic,
    HaloShotToolText,
    HaloShotToolStep,
};

typedef NS_ENUM(NSInteger, HaloResizeHandle) {
    HaloHandleNone = 0,
    HaloHandleMove,
    HaloHandleTL,
    HaloHandleT,
    HaloHandleTR,
    HaloHandleR,
    HaloHandleBR,
    HaloHandleB,
    HaloHandleBL,
    HaloHandleL,
};

// ── 标注对象 ─────────────────────────────────────────────────────────────

@interface HaloAnnotation : NSObject
@property (nonatomic, assign) HaloShotTool tool;
@property (nonatomic, assign) NSRect rect;
@property (nonatomic, assign) NSPoint startPt;
@property (nonatomic, assign) NSPoint endPt;
@property (nonatomic, strong) NSMutableArray<NSValue *> *points;
@property (nonatomic, strong) NSColor *color;
@property (nonatomic, assign) CGFloat lineWidth;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) NSInteger stepNumber;
@end

@implementation HaloAnnotation
- (instancetype)init {
    self = [super init];
    if (self) {
        _points = [NSMutableArray array];
    }
    return self;
}
@end

// ── 微信绿与调色盘 ────────────────────────────────────────────────────────

static NSColor *HaloWeChatGreen(void) {
    return [NSColor colorWithRed:0.18 green:0.76 blue:0.38 alpha:1.0];
}

static NSArray<NSColor *> *HaloPaletteColors(void) {
    static NSArray<NSColor *> *colors = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        colors = @[
            [NSColor colorWithRed:0.96 green:0.24 blue:0.22 alpha:1.0], // 红
            [NSColor colorWithRed:0.99 green:0.78 blue:0.12 alpha:1.0], // 黄
            [NSColor colorWithRed:0.18 green:0.76 blue:0.38 alpha:1.0], // 绿
            [NSColor colorWithRed:0.12 green:0.56 blue:0.99 alpha:1.0], // 蓝
            [NSColor colorWithWhite:0.98 alpha:1.0],                    // 白
            [NSColor colorWithWhite:0.12 alpha:1.0],                    // 黑
        ];
    });
    return colors;
}

static NSRect HaloNormRect(NSPoint a, NSPoint b) {
    return NSMakeRect(MIN(a.x, b.x), MIN(a.y, b.y), fabs(a.x - b.x), fabs(a.y - b.y));
}

// ── 截图画布视图（全屏冻屏 + 选区 + 标注 + 浮动工具条） ───────────────────

@protocol HaloShotCanvasDelegate <NSObject>
- (void)shotCanvasDidCancel;
- (void)shotCanvasDidFinishWithImage:(NSImage *)image pixelSize:(NSSize)pxSize action:(NSString *)action;
- (void)shotCanvasDidStartScrollCaptureWithLocalRect:(NSRect)localRect;
@end

@interface HaloShotCanvasView : NSView <NSTextFieldDelegate>
@property (nonatomic, weak) id<HaloShotCanvasDelegate> delegate;
@property (nonatomic, strong) NSImage *bgImage;
@property (nonatomic, assign) CGFloat backingScale;
@property (nonatomic, strong) NSArray<NSDictionary *> *windowInfos; // {rect: NSValue, title: NSString} 视图坐标系（左下原点）
- (void)updateHoverAtPoint:(NSPoint)pt;
@end

@implementation HaloShotCanvasView {
    BOOL _hasSelection;
    BOOL _isSelecting;
    BOOL _hasDragged;
    NSRect _selection;
    NSRect _hoverWindowRect;
    NSString *_hoverWindowTitle;

    HaloResizeHandle _activeHandle;
    NSPoint _dragOrigin;
    NSRect _origSelection;

    HaloShotTool _activeTool;
    NSInteger _colorIndex;
    NSInteger _sizeIndex; // 0=细, 1=中, 2=粗
    NSMutableArray<HaloAnnotation *> *_annotations;
    HaloAnnotation *_currentAnn;

    NSTextField *_inlineTextField;
    NSPoint _inlineTextAnchor;

    NSRect _toolbarRect;
    NSRect _subbarRect;
    NSArray<NSDictionary *> *_toolbarButtons;
    NSInteger _hoveredBtnIdx;
    NSTrackingArea *_trackArea;

    NSImage *_mosaicCache;
    CGImageRef _bgCGImage;
    NSBitmapImageRep *_bgBitmapRep;
    NSPoint _cursorPt;
    BOOL _hasCursorPt;
}

- (void)dealloc {
    if (_bgCGImage) {
        CGImageRelease(_bgCGImage);
        _bgCGImage = NULL;
    }
}

- (void)ensureBgPixelCache {
    if (_bgCGImage && _bgBitmapRep) return;
    if (!self.bgImage) return;
    NSRect r = NSMakeRect(0, 0, self.bounds.size.width, self.bounds.size.height);
    CGImageRef cg = [self.bgImage CGImageForProposedRect:&r context:nil hints:nil];
    if (cg) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
        if (!rep) return; // 判空：rep 建不出来就不留半成品缓存，避免反复重试
        if (_bgCGImage) CGImageRelease(_bgCGImage);
        _bgCGImage = CGImageRetain(cg);
        _bgBitmapRep = rep;
    }
}

- (BOOL)pixelInfoAtPoint:(NSPoint)pt
                outColor:(NSColor **)outColor
                  outHex:(NSString **)outHex
                   outPx:(NSInteger *)outPx
                   outPy:(NSInteger *)outPy {
    [self ensureBgPixelCache];
    if (!_bgCGImage || !_bgBitmapRep) return NO;
    CGFloat vw = self.bounds.size.width;
    CGFloat vh = self.bounds.size.height;
    if (vw <= 0 || vh <= 0) return NO;

    NSInteger pw = (NSInteger)CGImageGetWidth(_bgCGImage);
    NSInteger ph = (NSInteger)CGImageGetHeight(_bgCGImage);
    if (pw <= 0 || ph <= 0) return NO;

    NSInteger px = (NSInteger)floor(pt.x * ((CGFloat)pw / vw));
    NSInteger py = (NSInteger)floor((vh - pt.y) * ((CGFloat)ph / vh));
    px = MIN(MAX(px, 0), pw - 1);
    py = MIN(MAX(py, 0), ph - 1);

    NSColor *raw = [_bgBitmapRep colorAtX:px y:py];
    if (!raw) return NO;
    // 灰度等非 RGB 色空间直接读 redComponent 会抛异常，统一先转 sRGB 再取值
    NSColor *srgb = [raw colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: [NSColor blackColor];
    int r = MIN(MAX((int)llround(srgb.redComponent * 255.0), 0), 255);
    int g = MIN(MAX((int)llround(srgb.greenComponent * 255.0), 0), 255);
    int b = MIN(MAX((int)llround(srgb.blueComponent * 255.0), 0), 255);

    if (outColor) *outColor = srgb;
    if (outHex) *outHex = [NSString stringWithFormat:@"#%02X%02X%02X", r, g, b];
    if (outPx) *outPx = px;
    if (outPy) *outPy = py;
    return YES;
}

- (BOOL)shouldShowMagnifier {
    if (!_hasCursorPt) return NO;
    if (!_hasSelection) return YES;
    if (_isSelecting) return YES;
    if (_activeHandle != HaloHandleNone && _activeHandle != HaloHandleMove) return YES;
    return NO;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _annotations = [NSMutableArray array];
        _colorIndex = 0; // 默认经典红色标注
        _sizeIndex = 1;  // 默认中等粗细
        _hoveredBtnIdx = -1;
        _backingScale = 2.0;
    }
    return self;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackArea) [self removeTrackingArea:_trackArea];
    _trackArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                              options:NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                owner:self
                                             userInfo:nil];
    [self addTrackingArea:_trackArea];
}

- (BOOL)acceptsFirstResponder { return YES; }

- (CGFloat)currentStrokeWidth {
    static const CGFloat widths[3] = {2.2, 4.0, 7.0};
    return widths[MIN(MAX(_sizeIndex, 0), 2)];
}

- (NSColor *)currentColor {
    NSArray<NSColor *> *pal = HaloPaletteColors();
    return pal[MIN(MAX(_colorIndex, 0), (NSInteger)pal.count - 1)];
}

// ── 生成马赛克缓存图（仅在第一次选马赛克时生成一次，流畅不卡顿） ───────────

- (NSImage *)mosaicImage {
    if (_mosaicCache || !self.bgImage) return _mosaicCache;
    NSSize viewSz = self.bounds.size;
    if (viewSz.width < 2 || viewSz.height < 2) return nil;
    CGFloat scale = MAX(1.0, self.backingScale);

    // 直接按像素建图：旧写法先把全屏图 TIFF 编解码一遍只为判空（结果根本没用），
    // 且 lockFocus 按 point 建图，Retina 下马赛克只有 1x 分辨率。
    // 缩到约 1/11 再最近邻放大回原尺寸 = 干净锐利的真像素马赛克，块大小约 11pt。
    NSInteger tinyPxW = MAX(16, (NSInteger)llround(viewSz.width / 11.0));
    NSInteger tinyPxH = MAX(16, (NSInteger)llround(viewSz.height / 11.0));
    NSSize tinySz = NSMakeSize(viewSz.width / 11.0, viewSz.height / 11.0);
    NSBitmapImageRep *tinyRep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:tinyPxW
                      pixelsHigh:tinyPxH
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (!tinyRep) return nil;
    tinyRep.size = tinySz;
    NSImage *tiny = [[NSImage alloc] initWithSize:tinySz];
    [tiny addRepresentation:tinyRep];

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *tinyCtx = [NSGraphicsContext graphicsContextWithBitmapImageRep:tinyRep];
    if (!tinyCtx) {
        [NSGraphicsContext restoreGraphicsState];
        return nil;
    }
    [NSGraphicsContext setCurrentContext:tinyCtx];
    tinyCtx.imageInterpolation = NSImageInterpolationLow;
    [self.bgImage drawInRect:NSMakeRect(0, 0, tinySz.width, tinySz.height)
                    fromRect:NSZeroRect
                   operation:NSCompositingOperationCopy
                    fraction:1.0];
    [NSGraphicsContext restoreGraphicsState];

    NSInteger pxW = MAX(2, (NSInteger)llround(viewSz.width * scale));
    NSInteger pxH = MAX(2, (NSInteger)llround(viewSz.height * scale));
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:pxW
                      pixelsHigh:pxH
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (!rep) return nil; // 建图失败宁可不画，也不能回退原图把要遮的内容露出来
    rep.size = viewSz;

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    if (!ctx) {
        [NSGraphicsContext restoreGraphicsState];
        return nil;
    }
    [NSGraphicsContext setCurrentContext:ctx];
    ctx.imageInterpolation = NSImageInterpolationNone;
    [tiny drawInRect:NSMakeRect(0, 0, viewSz.width, viewSz.height)
            fromRect:NSZeroRect
           operation:NSCompositingOperationCopy
            fraction:1.0];
    [NSGraphicsContext restoreGraphicsState];

    NSImage *pixelated = [[NSImage alloc] initWithSize:viewSz];
    [pixelated addRepresentation:rep];
    _mosaicCache = pixelated;
    return _mosaicCache;
}

// ── 工具栏几何计算（严格参照微信截图三组布局） ─────────────────────────────

- (void)layoutToolbar {
    if (!_hasSelection || _isSelecting || _selection.size.width < 4 || _selection.size.height < 4) {
        _toolbarRect = NSZeroRect;
        _subbarRect = NSZeroRect;
        _toolbarButtons = @[];
        return;
    }

    NSArray<NSDictionary *> *specs = @[
        // Group 1: 标注
        @{@"id": @"rect",    @"sym": @"square",               @"tip": @"矩形",        @"tool": @(HaloShotToolRect),    @"g": @0},
        @{@"id": @"ellipse", @"sym": @"circle",               @"tip": @"椭圆",        @"tool": @(HaloShotToolEllipse), @"g": @0},
        @{@"id": @"arrow",   @"sym": @"arrow.up.right",       @"tip": @"箭头",        @"tool": @(HaloShotToolArrow),   @"g": @0},
        @{@"id": @"pen",     @"sym": @"pencil.tip",           @"tip": @"画笔",        @"tool": @(HaloShotToolPen),     @"g": @0},
        @{@"id": @"mosaic",  @"sym": @"squareshape.split.3x3",@"tip": @"马赛克",      @"tool": @(HaloShotToolMosaic),  @"g": @0},
        @{@"id": @"text",    @"sym": @"t.square",             @"tip": @"文字",        @"tool": @(HaloShotToolText),    @"g": @0},
        @{@"id": @"step",    @"sym": @"1.circle.fill",        @"tip": @"序号 ①②③",   @"tool": @(HaloShotToolStep),    @"g": @0},
        // Group 2: 智能与长图
        @{@"id": @"scroll",    @"sym": @"arrow.up.and.down.square", @"tip": @"滚动长截图",     @"g": @1},
        @{@"id": @"translate", @"sym": @"character.bubble",         @"tip": @"苹果翻译",       @"g": @1},
        @{@"id": @"ocr",       @"sym": @"text.viewfinder",          @"tip": @"识别文字",       @"g": @1},
        @{@"id": @"ai",        @"sym": @"sparkles",                 @"tip": @"问 Gemini / AI", @"g": @1},
        // Group 3: 动作
        @{@"id": @"undo",    @"sym": @"arrow.uturn.backward", @"tip": @"撤销 (⌘Z)", @"g": @2},
        @{@"id": @"save",    @"sym": @"square.and.arrow.down",@"tip": @"存到桌面",  @"g": @2},
        @{@"id": @"pin",     @"sym": @"pin",                  @"tip": @"钉到屏幕",  @"g": @2},
        @{@"id": @"airdrop", @"sym": @"paperplane",           @"tip": @"隔空投送",  @"g": @2},
        @{@"id": @"album",   @"sym": @"photo.on.rectangle.angled", @"tip": @"发到共享相簿", @"g": @2},
        @{@"id": @"cancel",  @"sym": @"xmark",                @"tip": @"取消 (Esc)",@"g": @2, @"tint": @"red"},
        @{@"id": @"done",    @"sym": @"checkmark",            @"tip": @"完成复制",  @"g": @2, @"tint": @"green"},
    ];

    CGFloat btnW = 32.0;
    CGFloat btnH = 34.0;
    CGFloat padX = 8.0;
    CGFloat divGap = 11.0;
    CGFloat totalW = padX * 2.0 + specs.count * btnW + divGap * 2.0;
    CGFloat barH = 44.0;

    CGFloat x = NSMaxX(_selection) - totalW;
    x = MIN(MAX(x, 12.0), self.bounds.size.width - totalW - 12.0);

    BOOL showSub = (_activeTool != HaloShotToolNone && _activeTool != HaloShotToolMosaic);
    CGFloat neededBelow = barH + 8.0 + (showSub ? 40.0 : 0.0);
    CGFloat y = _selection.origin.y - barH - 8.0;
    if (y < (showSub ? 48.0 : 10.0)) {
        // 底部空间不够 → 优先放到选区上方，再不够则贴选区内部底边
        if (NSMaxY(_selection) + neededBelow < self.bounds.size.height - 10.0) {
            y = NSMaxY(_selection) + 8.0;
        } else {
            y = MAX(10.0, _selection.origin.y + 10.0);
        }
    }
    _toolbarRect = NSMakeRect(round(x), round(y), round(totalW), barH);

    NSMutableArray *btns = [NSMutableArray arrayWithCapacity:specs.count];
    CGFloat cx = _toolbarRect.origin.x + padX;
    NSInteger lastG = 0;
    for (NSDictionary *s in specs) {
        NSInteger g = [s[@"g"] integerValue];
        if (g != lastG) {
            cx += divGap;
            lastG = g;
        }
        NSMutableDictionary *d = [s mutableCopy];
        d[@"frame"] = [NSValue valueWithRect:NSMakeRect(cx, _toolbarRect.origin.y + 5.0, btnW, btnH)];
        [btns addObject:d];
        cx += btnW;
    }
    _toolbarButtons = btns;

    if (showSub) {
        CGFloat subW = 246.0;
        CGFloat subH = 34.0;
        CGFloat subX = _toolbarRect.origin.x;
        CGFloat subY = _toolbarRect.origin.y - subH - 6.0;
        if (subY < 8.0) subY = NSMaxY(_toolbarRect) + 6.0;
        _subbarRect = NSMakeRect(subX, subY, subW, subH);
    } else {
        _subbarRect = NSZeroRect;
    }
}

// ── 选区 8 个调整手柄 ─────────────────────────────────────────────────────

- (HaloResizeHandle)hitTestHandleAt:(NSPoint)pt {
    if (!_hasSelection) return HaloHandleNone;
    CGFloat r = 7.0;
    CGFloat x0 = NSMinX(_selection), xm = NSMidX(_selection), x1 = NSMaxX(_selection);
    CGFloat y0 = NSMinY(_selection), ym = NSMidY(_selection), y1 = NSMaxY(_selection);

    struct { HaloResizeHandle h; CGFloat x; CGFloat y; } pts[8] = {
        {HaloHandleTL, x0, y1}, {HaloHandleT, xm, y1}, {HaloHandleTR, x1, y1},
        {HaloHandleR,  x1, ym}, {HaloHandleBR, x1, y0}, {HaloHandleB, xm, y0},
        {HaloHandleBL, x0, y0}, {HaloHandleL,  x0, ym},
    };
    for (int i = 0; i < 8; i++) {
        if (fabs(pt.x - pts[i].x) <= r && fabs(pt.y - pts[i].y) <= r) {
            return pts[i].h;
        }
    }
    if (_activeTool == HaloShotToolNone && NSPointInRect(pt, _selection)) {
        return HaloHandleMove;
    }
    return HaloHandleNone;
}

// ── 文字行内编辑提交 ─────────────────────────────────────────────────────

- (void)commitInlineText {
    if (!_inlineTextField) return;
    NSString *txt = [_inlineTextField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (txt.length > 0) {
        HaloAnnotation *ann = [[HaloAnnotation alloc] init];
        ann.tool = HaloShotToolText;
        ann.startPt = _inlineTextAnchor;
        ann.color = [self currentColor];
        ann.lineWidth = [self currentStrokeWidth];
        ann.text = txt;
        [_annotations addObject:ann];
    }
    [_inlineTextField removeFromSuperview];
    _inlineTextField = nil;
    [self.window makeFirstResponder:self];
    [self setNeedsDisplay:YES];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    if (commandSelector == @selector(insertNewline:)) {
        [self commitInlineText];
        return YES;
    }
    if (commandSelector == @selector(cancelOperation:)) {
        [_inlineTextField removeFromSuperview];
        _inlineTextField = nil;
        [self.window makeFirstResponder:self];
        return YES;
    }
    return NO;
}

// ── 悬停窗口命中计算（含全屏兜底） ───────────────────────────────────────

- (void)updateHoverAtPoint:(NSPoint)pt {
    _cursorPt = pt;
    _hasCursorPt = YES;
    NSRect hit = NSZeroRect;
    NSString *title = @"";
    for (NSDictionary *info in self.windowInfos) {
        NSRect r = [info[@"rect"] rectValue];
        if (NSPointInRect(pt, r)) {
            hit = NSIntersectionRect(r, self.bounds);
            title = info[@"title"] ?: @"";
            break;
        }
    }
    if (NSIsEmptyRect(hit) || hit.size.width < 20.0 || hit.size.height < 20.0) {
        hit = self.bounds;
        title = @"全屏";
    }
    _hoverWindowRect = hit;
    _hoverWindowTitle = title;
    [self setNeedsDisplay:YES];
}

// ── 鼠标事件流 ────────────────────────────────────────────────────────────

- (void)mouseMoved:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _cursorPt = pt;
    _hasCursorPt = YES;

    if (!_hasSelection) {
        [self updateHoverAtPoint:pt];
        [[NSCursor crosshairCursor] set];
        return;
    }

    NSInteger newHover = -1;
    if (NSPointInRect(pt, _toolbarRect)) {
        for (NSInteger i = 0; i < (NSInteger)_toolbarButtons.count; i++) {
            NSRect f = [_toolbarButtons[i][@"frame"] rectValue];
            if (NSPointInRect(pt, f)) { newHover = i; break; }
        }
        [[NSCursor arrowCursor] set];
    } else if (!NSIsEmptyRect(_subbarRect) && NSPointInRect(pt, _subbarRect)) {
        [[NSCursor arrowCursor] set];
    } else if (_activeTool != HaloShotToolNone && NSPointInRect(pt, _selection)) {
        [[NSCursor crosshairCursor] set];
    } else {
        HaloResizeHandle h = [self hitTestHandleAt:pt];
        if (h == HaloHandleMove) [[NSCursor openHandCursor] set];
        else if (h != HaloHandleNone) [[NSCursor crosshairCursor] set];
        else [[NSCursor arrowCursor] set];
    }

    if (newHover != _hoveredBtnIdx) {
        _hoveredBtnIdx = newHover;
        [self setNeedsDisplay:YES];
    }
}

- (void)rightMouseDown:(NSEvent *)event {
    [self.delegate shotCanvasDidCancel];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];

    if (_inlineTextField && !NSPointInRect(pt, _inlineTextField.frame)) {
        [self commitInlineText];
    }

    // 1. 点击工具栏按钮
    if (_hasSelection && NSPointInRect(pt, _toolbarRect)) {
        for (NSDictionary *btn in _toolbarButtons) {
            NSRect f = [btn[@"frame"] rectValue];
            if (NSPointInRect(pt, f)) {
                [self handleToolbarAction:btn[@"id"]];
                return;
            }
        }
        return;
    }

    // 2. 点击子色板/粗细条
    if (_hasSelection && !NSIsEmptyRect(_subbarRect) && NSPointInRect(pt, _subbarRect)) {
        [self handleSubbarClickAt:pt];
        return;
    }

    // 3. 尚无选区：按下记录起点，保持高亮当前悬停窗口；若拖动 ≥ 10pt 再切自由框选，单击直接锁整窗
    if (!_hasSelection) {
        [self updateHoverAtPoint:pt];
        _isSelecting = YES;
        _hasDragged = NO;
        _dragOrigin = pt;
        _selection = NSMakeRect(pt.x, pt.y, 0, 0);
        return;
    }

    // 4. 双击选区内（无标注工具时）直接完成复制
    if (event.clickCount == 2 && _activeTool == HaloShotToolNone && NSPointInRect(pt, _selection)) {
        [self finishWithAction:@"copy"];
        return;
    }

    // 5. 选区外点击且无标注工具 → 回到选窗 / 重新框选
    if (_activeTool == HaloShotToolNone && [self hitTestHandleAt:pt] == HaloHandleNone) {
        [_annotations removeAllObjects];
        _hasSelection = NO;
        [self updateHoverAtPoint:pt];
        _isSelecting = YES;
        _hasDragged = NO;
        _dragOrigin = pt;
        _selection = NSMakeRect(pt.x, pt.y, 0, 0);
        [self layoutToolbar];
        [self setNeedsDisplay:YES];
        return;
    }

    // 6. 标注模式
    if (_activeTool != HaloShotToolNone && NSPointInRect(pt, _selection)) {
        if (_activeTool == HaloShotToolText) {
            [self beginInlineTextAt:pt];
            return;
        }
        HaloAnnotation *ann = [[HaloAnnotation alloc] init];
        ann.tool = _activeTool;
        ann.startPt = pt;
        ann.endPt = pt;
        ann.rect = NSMakeRect(pt.x, pt.y, 0, 0);
        ann.color = [self currentColor];
        ann.lineWidth = (_activeTool == HaloShotToolMosaic) ? 16.0 : [self currentStrokeWidth];
        if (_activeTool == HaloShotToolStep) {
            NSInteger nextStep = 1;
            for (HaloAnnotation *a in _annotations) {
                if (a.tool == HaloShotToolStep) nextStep++;
            }
            ann.stepNumber = nextStep;
        }
        [ann.points addObject:[NSValue valueWithPoint:pt]];
        _currentAnn = ann;
        [self setNeedsDisplay:YES];
        return;
    }

    // 7. 调整选区手柄或拖拽移动
    _activeHandle = [self hitTestHandleAt:pt];
    _dragOrigin = pt;
    _origSelection = _selection;
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    pt.x = MIN(MAX(pt.x, 0), self.bounds.size.width);
    pt.y = MIN(MAX(pt.y, 0), self.bounds.size.height);
    _cursorPt = pt;
    _hasCursorPt = YES;

    if (_isSelecting) {
        if (!_hasDragged && hypot(pt.x - _dragOrigin.x, pt.y - _dragOrigin.y) < 10.0) {
            [self setNeedsDisplay:YES];
            return;
        }
        _hasDragged = YES;
        _selection = HaloNormRect(_dragOrigin, pt);
        [self setNeedsDisplay:YES];
        return;
    }

    if (_currentAnn) {
        // 限制标注绘制在选区内
        NSPoint clamped = NSMakePoint(
            MIN(MAX(pt.x, NSMinX(_selection)), NSMaxX(_selection)),
            MIN(MAX(pt.y, NSMinY(_selection)), NSMaxY(_selection))
        );
        if (_currentAnn.tool == HaloShotToolStep) {
            _currentAnn.startPt = clamped;
            _currentAnn.endPt = clamped;
            [self setNeedsDisplay:YES];
            return;
        }
        _currentAnn.endPt = clamped;
        _currentAnn.rect = HaloNormRect(_currentAnn.startPt, clamped);
        if (_currentAnn.tool == HaloShotToolPen || _currentAnn.tool == HaloShotToolMosaic) {
            [_currentAnn.points addObject:[NSValue valueWithPoint:clamped]];
        }
        [self setNeedsDisplay:YES];
        return;
    }

    if (_activeHandle != HaloHandleNone) {
        CGFloat dx = pt.x - _dragOrigin.x;
        CGFloat dy = pt.y - _dragOrigin.y;
        NSRect r = _origSelection;
        if (_activeHandle == HaloHandleMove) {
            r.origin.x = MIN(MAX(r.origin.x + dx, 0), self.bounds.size.width - r.size.width);
            r.origin.y = MIN(MAX(r.origin.y + dy, 0), self.bounds.size.height - r.size.height);
        } else {
            CGFloat minX = NSMinX(r), maxX = NSMaxX(r), minY = NSMinY(r), maxY = NSMaxY(r);
            if (_activeHandle == HaloHandleTL || _activeHandle == HaloHandleL || _activeHandle == HaloHandleBL) minX = pt.x;
            if (_activeHandle == HaloHandleTR || _activeHandle == HaloHandleR || _activeHandle == HaloHandleBR) maxX = pt.x;
            if (_activeHandle == HaloHandleBL || _activeHandle == HaloHandleB || _activeHandle == HaloHandleBR) minY = pt.y;
            if (_activeHandle == HaloHandleTL || _activeHandle == HaloHandleT || _activeHandle == HaloHandleTR) maxY = pt.y;
            r = HaloNormRect(NSMakePoint(minX, minY), NSMakePoint(maxX, maxY));
        }
        _selection = r;
        [self layoutToolbar];
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (_isSelecting) {
        _isSelecting = NO;
        if (!_hasDragged || (_selection.size.width < 10.0 && _selection.size.height < 10.0)) {
            // 单击无明显拖动 → 直接锁定当前悬停窗口（微信同款一键截整窗）
            if (!NSIsEmptyRect(_hoverWindowRect) && _hoverWindowRect.size.width >= 20.0) {
                _selection = _hoverWindowRect;
                _hasSelection = YES;
            } else {
                _hasSelection = NO;
            }
        } else {
            _hasSelection = YES;
        }
        _hasDragged = NO;
        [self layoutToolbar];
        [self setNeedsDisplay:YES];
        return;
    }

    if (_currentAnn) {
        BOOL valid = (_currentAnn.tool == HaloShotToolStep)
            ? YES
            : ((_currentAnn.tool == HaloShotToolPen || _currentAnn.tool == HaloShotToolMosaic)
                ? (_currentAnn.points.count >= 2)
                : (_currentAnn.rect.size.width >= 3.0 || _currentAnn.rect.size.height >= 3.0));
        if (valid) {
            [_annotations addObject:_currentAnn];
        }
        _currentAnn = nil;
        [self setNeedsDisplay:YES];
        return;
    }

    _activeHandle = HaloHandleNone;
    [self setNeedsDisplay:YES];
}

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53) { // Esc
        [self.delegate shotCanvasDidCancel];
        return;
    }
    if (event.keyCode == 36 || event.keyCode == 76) { // Enter / Return
        if (_hasSelection) [self finishWithAction:@"copy"];
        return;
    }
    NSEventModifierFlags mods = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
    NSString *ch = event.charactersIgnoringModifiers.lowercaseString;
    if (mods == 0 && [ch isEqualToString:@"c"] && [self shouldShowMagnifier]) {
        NSString *hex = nil;
        if ([self pixelInfoAtPoint:_cursorPt outColor:nil outHex:&hex outPx:nil outPy:nil] && hex.length > 0) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setString:hex forType:NSPasteboardTypeString];
            halo_native_notify("已复制像素色值", hex.UTF8String);
            [self.delegate shotCanvasDidCancel];
            return;
        }
    }
    if ((event.modifierFlags & NSEventModifierFlagCommand) != 0) {
        if ([ch isEqualToString:@"z"]) {
            if (_annotations.count > 0) {
                [_annotations removeLastObject];
                [self setNeedsDisplay:YES];
            }
            return;
        }
        if ([ch isEqualToString:@"c"] && _hasSelection) {
            [self finishWithAction:@"copy"];
            return;
        }
        if ([ch isEqualToString:@"s"] && _hasSelection) {
            [self finishWithAction:@"save"];
            return;
        }
    }
}

- (void)beginInlineTextAt:(NSPoint)pt {
    [self commitInlineText];
    _inlineTextAnchor = pt;
    CGFloat fontSize = 14.0 + _sizeIndex * 4.0;
    CGFloat fieldW = MIN(260.0, MAX(120.0, NSMaxX(_selection) - pt.x - 4.0));
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(pt.x, pt.y - 12.0, fieldW, fontSize + 12.0)];
    tf.font = [NSFont systemFontOfSize:fontSize weight:NSFontWeightMedium];
    tf.textColor = [self currentColor];
    tf.drawsBackground = YES;
    tf.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.35];
    tf.bordered = YES;
    tf.focusRingType = NSFocusRingTypeNone;
    tf.placeholderString = @"输入文字，回车确认";
    tf.delegate = self;
    [self addSubview:tf];
    _inlineTextField = tf;
    [self.window makeFirstResponder:tf];
}

- (void)handleSubbarClickAt:(NSPoint)pt {
    // 左侧 3 个粗细圆点
    for (int i = 0; i < 3; i++) {
        NSRect r = NSMakeRect(_subbarRect.origin.x + 12.0 + i * 24.0, _subbarRect.origin.y + 5.0, 22.0, 24.0);
        if (NSPointInRect(pt, r)) {
            _sizeIndex = i;
            [self setNeedsDisplay:YES];
            return;
        }
    }
    // 右侧 6 个色点
    for (int i = 0; i < 6; i++) {
        NSRect r = NSMakeRect(_subbarRect.origin.x + 96.0 + i * 24.0, _subbarRect.origin.y + 5.0, 22.0, 24.0);
        if (NSPointInRect(pt, r)) {
            _colorIndex = i;
            [self setNeedsDisplay:YES];
            return;
        }
    }
}

- (void)handleToolbarAction:(NSString *)actionId {
    [self commitInlineText];
    if ([actionId isEqualToString:@"rect"]) {
        _activeTool = (_activeTool == HaloShotToolRect) ? HaloShotToolNone : HaloShotToolRect;
    } else if ([actionId isEqualToString:@"ellipse"]) {
        _activeTool = (_activeTool == HaloShotToolEllipse) ? HaloShotToolNone : HaloShotToolEllipse;
    } else if ([actionId isEqualToString:@"arrow"]) {
        _activeTool = (_activeTool == HaloShotToolArrow) ? HaloShotToolNone : HaloShotToolArrow;
    } else if ([actionId isEqualToString:@"pen"]) {
        _activeTool = (_activeTool == HaloShotToolPen) ? HaloShotToolNone : HaloShotToolPen;
    } else if ([actionId isEqualToString:@"mosaic"]) {
        _activeTool = (_activeTool == HaloShotToolMosaic) ? HaloShotToolNone : HaloShotToolMosaic;
        if (_activeTool == HaloShotToolMosaic) [self mosaicImage];
    } else if ([actionId isEqualToString:@"text"]) {
        _activeTool = (_activeTool == HaloShotToolText) ? HaloShotToolNone : HaloShotToolText;
    } else if ([actionId isEqualToString:@"step"]) {
        _activeTool = (_activeTool == HaloShotToolStep) ? HaloShotToolNone : HaloShotToolStep;
    } else if ([actionId isEqualToString:@"scroll"]) {
        if (_hasSelection && _selection.size.width >= 60.0 && _selection.size.height >= 80.0) {
            [self.delegate shotCanvasDidStartScrollCaptureWithLocalRect:_selection];
        } else {
            halo_native_notify("区域太小", "滚动长截图请至少框选 60 × 80 以上的滚动区域");
        }
        return;
    } else if ([actionId isEqualToString:@"undo"]) {
        if (_annotations.count > 0) [_annotations removeLastObject];
    } else if ([actionId isEqualToString:@"cancel"]) {
        [self.delegate shotCanvasDidCancel];
        return;
    } else if ([actionId isEqualToString:@"done"]) {
        [self finishWithAction:@"copy"];
        return;
    } else if ([actionId isEqualToString:@"save"] ||
               [actionId isEqualToString:@"pin"] ||
               [actionId isEqualToString:@"translate"] ||
               [actionId isEqualToString:@"ocr"] ||
               [actionId isEqualToString:@"ai"] ||
               [actionId isEqualToString:@"airdrop"] ||
               [actionId isEqualToString:@"album"]) {
        [self finishWithAction:actionId];
        return;
    }
    [self layoutToolbar];
    [self setNeedsDisplay:YES];
}

// ── 合成裁剪后的 Retina 最终图像 ──────────────────────────────────────────

- (void)finishWithAction:(NSString *)action {
    [self commitInlineText];
    if (!_hasSelection || _selection.size.width < 2 || _selection.size.height < 2) {
        [self.delegate shotCanvasDidCancel];
        return;
    }

    CGFloat scale = MAX(1.0, self.backingScale);
    NSInteger pxW = (NSInteger)llround(_selection.size.width * scale);
    NSInteger pxH = (NSInteger)llround(_selection.size.height * scale);
    if (pxW < 2 || pxH < 2) {
        [self.delegate shotCanvasDidCancel];
        return;
    }

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:pxW
                      pixelsHigh:pxH
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (!rep) { // 判空：addRepresentation:nil 会抛异常
        [self.delegate shotCanvasDidCancel];
        return;
    }
    rep.size = _selection.size;

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    if (!ctx) {
        [NSGraphicsContext restoreGraphicsState];
        [self.delegate shotCanvasDidCancel];
        return;
    }
    [NSGraphicsContext setCurrentContext:ctx];
    ctx.imageInterpolation = NSImageInterpolationHigh;

    NSAffineTransform *tx = [NSAffineTransform transform];
    [tx translateXBy:-_selection.origin.x yBy:-_selection.origin.y];
    [tx concat];

    [self.bgImage drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1.0];
    for (HaloAnnotation *ann in _annotations) {
        [self drawAnnotation:ann];
    }

    [NSGraphicsContext restoreGraphicsState];

    NSImage *result = [[NSImage alloc] initWithSize:_selection.size];
    [result addRepresentation:rep];
    [self.delegate shotCanvasDidFinishWithImage:result pixelSize:NSMakeSize(pxW, pxH) action:action];
}

// ── 绘制单条标注 ──────────────────────────────────────────────────────────

- (void)drawAnnotation:(HaloAnnotation *)ann {
    if (ann.tool == HaloShotToolMosaic) {
        NSImage *mos = [self mosaicImage];
        if (!mos || ann.points.count < 2) return;
        [NSGraphicsContext saveGraphicsState];
        CGMutablePathRef strokePath = CGPathCreateMutable();
        NSPoint p0 = ann.points[0].pointValue;
        CGPathMoveToPoint(strokePath, NULL, p0.x, p0.y);
        for (NSUInteger i = 1; i < ann.points.count; i++) {
            NSPoint p = ann.points[i].pointValue;
            CGPathAddLineToPoint(strokePath, NULL, p.x, p.y);
        }
        // 将折线路径扩展为连续胶囊描边区域，快速涂抹也不会断成圆点漏字
        CGPathRef outline = CGPathCreateCopyByStrokingPath(
            strokePath, NULL, ann.lineWidth, kCGLineCapRound, kCGLineJoinRound, 4.0);
        CGContextRef cg = [NSGraphicsContext currentContext].CGContext;
        if (outline && cg) {
            CGContextAddPath(cg, outline);
            CGContextClip(cg);
            [mos drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        }
        if (outline) CGPathRelease(outline);
        CGPathRelease(strokePath);
        [NSGraphicsContext restoreGraphicsState];
        return;
    }

    [ann.color setStroke];
    [ann.color setFill];

    if (ann.tool == HaloShotToolRect) {
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:ann.rect xRadius:2.0 yRadius:2.0];
        p.lineWidth = ann.lineWidth;
        [p stroke];
    } else if (ann.tool == HaloShotToolEllipse) {
        NSBezierPath *p = [NSBezierPath bezierPathWithOvalInRect:ann.rect];
        p.lineWidth = ann.lineWidth;
        [p stroke];
    } else if (ann.tool == HaloShotToolPen) {
        if (ann.points.count < 2) return;
        NSBezierPath *p = [NSBezierPath bezierPath];
        p.lineWidth = ann.lineWidth;
        p.lineCapStyle = NSLineCapStyleRound;
        p.lineJoinStyle = NSLineJoinStyleRound;
        [p moveToPoint:ann.points[0].pointValue];
        for (NSUInteger i = 1; i < ann.points.count; i++) {
            [p lineToPoint:ann.points[i].pointValue];
        }
        [p stroke];
    } else if (ann.tool == HaloShotToolArrow) {
        NSPoint a = ann.startPt;
        NSPoint b = ann.endPt;
        CGFloat dx = b.x - a.x, dy = b.y - a.y;
        CGFloat len = hypot(dx, dy);
        if (len < 3.0) return;
        CGFloat ux = dx / len, uy = dy / len;
        CGFloat px = -uy, py = ux;
        CGFloat headLen = MIN(len * 0.45, 11.0 + ann.lineWidth * 2.2);
        CGFloat headW = headLen * 0.65;
        CGFloat shaftW = ann.lineWidth * 0.55;

        NSPoint base = NSMakePoint(b.x - ux * headLen, b.y - uy * headLen);
        NSBezierPath *p = [NSBezierPath bezierPath];
        [p moveToPoint:a];
        [p lineToPoint:NSMakePoint(base.x + px * shaftW, base.y + py * shaftW)];
        [p lineToPoint:NSMakePoint(base.x + px * headW, base.y + py * headW)];
        [p lineToPoint:b];
        [p lineToPoint:NSMakePoint(base.x - px * headW, base.y - py * headW)];
        [p lineToPoint:NSMakePoint(base.x - px * shaftW, base.y - py * shaftW)];
        [p closePath];
        [p fill];
    } else if (ann.tool == HaloShotToolText && ann.text.length > 0) {
        CGFloat fontSize = 14.0 + (ann.lineWidth > 5.0 ? 8.0 : (ann.lineWidth > 3.0 ? 4.0 : 0.0));
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.55];
        shadow.shadowBlurRadius = 2.0;
        shadow.shadowOffset = NSMakeSize(0, -1);
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:fontSize weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: ann.color,
            NSShadowAttributeName: shadow,
        };
        [ann.text drawAtPoint:NSMakePoint(ann.startPt.x, ann.startPt.y - fontSize * 0.5) withAttributes:attrs];
    } else if (ann.tool == HaloShotToolStep) {
        CGFloat radius = (ann.lineWidth > 5.0) ? 17.0 : ((ann.lineWidth > 3.0) ? 14.0 : 11.5);
        NSRect circle = NSMakeRect(ann.startPt.x - radius, ann.startPt.y - radius, radius * 2.0, radius * 2.0);
        [NSGraphicsContext saveGraphicsState];
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.45];
        shadow.shadowBlurRadius = 3.5;
        shadow.shadowOffset = NSMakeSize(0, -1.0);
        [shadow set];
        NSBezierPath *bg = [NSBezierPath bezierPathWithOvalInRect:circle];
        [ann.color setFill];
        [bg fill];
        [NSGraphicsContext restoreGraphicsState];

        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(circle, 0.75, 0.75)];
        [[NSColor colorWithWhite:1.0 alpha:0.92] setStroke];
        ring.lineWidth = 1.5;
        [ring stroke];

        // 调色盘含灰度色（白/黑），转 sRGB 失败时也不能拿原色读 redComponent
        NSColor *srgb = [ann.color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: [NSColor blackColor];
        CGFloat lum = srgb.redComponent * 0.299 + srgb.greenComponent * 0.587 + srgb.blueComponent * 0.114;
        NSColor *txtColor = (lum > 0.76) ? [NSColor colorWithWhite:0.1 alpha:1.0] : [NSColor whiteColor];
        NSString *numStr = [NSString stringWithFormat:@"%ld", (long)MAX(1, ann.stepNumber)];
        CGFloat fontSz = (numStr.length >= 2) ? (radius * 0.96) : (radius * 1.18);
        NSDictionary *na = @{
            NSFontAttributeName: [NSFont systemFontOfSize:fontSz weight:NSFontWeightBold],
            NSForegroundColorAttributeName: txtColor,
        };
        NSSize tsz = [numStr sizeWithAttributes:na];
        [numStr drawAtPoint:NSMakePoint(ann.startPt.x - tsz.width * 0.5, ann.startPt.y - tsz.height * 0.5) withAttributes:na];
    }
}

// ── 像素放大镜与 #HEX 取色器 ───────────────────────────────────────────────

- (void)drawMagnifierLoupe {
    NSColor *pixelColor = nil;
    NSString *hex = nil;
    NSInteger px = 0, py = 0;
    if (![self pixelInfoAtPoint:_cursorPt outColor:&pixelColor outHex:&hex outPx:&px outPy:&py]) {
        return;
    }

    const CGFloat cell = 10.0;
    const NSInteger gridN = 11; // 11 × 11 像素，正中第 6 格对准指针
    const CGFloat gridSz = cell * gridN; // 110pt
    const CGFloat pad = 6.0;
    const CGFloat footerH = 40.0;
    const CGFloat boxW = gridSz + pad * 2.0; // 122pt
    const CGFloat boxH = gridSz + pad * 2.0 + footerH; // 162pt

    CGFloat bx = _cursorPt.x + 20.0;
    CGFloat by = _cursorPt.y - boxH - 20.0;
    if (bx + boxW > self.bounds.size.width - 10.0) {
        bx = _cursorPt.x - boxW - 20.0;
    }
    if (by < 10.0) {
        by = _cursorPt.y + 20.0;
    }
    bx = round(MIN(MAX(bx, 8.0), self.bounds.size.width - boxW - 8.0));
    by = round(MIN(MAX(by, 8.0), self.bounds.size.height - boxH - 8.0));

    NSRect boxRect = NSMakeRect(bx, by, boxW, boxH);
    NSRect gridRect = NSMakeRect(bx + pad, by + footerH + pad, gridSz, gridSz);

    // 外壳阴影与暗色毛玻璃底
    [NSGraphicsContext saveGraphicsState];
    NSShadow *sh = [[NSShadow alloc] init];
    sh.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.45];
    sh.shadowBlurRadius = 10.0;
    sh.shadowOffset = NSMakeSize(0, -3.0);
    [sh set];
    NSBezierPath *outer = [NSBezierPath bezierPathWithRoundedRect:boxRect xRadius:10.0 yRadius:10.0];
    [[NSColor colorWithRed:0.10 green:0.10 blue:0.12 alpha:0.93] setFill];
    [outer fill];
    [NSGraphicsContext restoreGraphicsState];

    [[NSColor colorWithWhite:1.0 alpha:0.18] setStroke];
    outer.lineWidth = 1.0;
    [outer stroke];

    // 像素放大区（最近邻锐利绘制，屏幕边缘外自动补黑确保中心像素绝不错位）
    [NSGraphicsContext saveGraphicsState];
    NSBezierPath *gridClip = [NSBezierPath bezierPathWithRoundedRect:gridRect xRadius:6.0 yRadius:6.0];
    [gridClip addClip];
    [[NSColor colorWithWhite:0.06 alpha:1.0] setFill];
    NSRectFill(gridRect);

    NSInteger half = gridN / 2;
    NSInteger pw = (NSInteger)CGImageGetWidth(_bgCGImage);
    NSInteger ph = (NSInteger)CGImageGetHeight(_bgCGImage);
    NSInteger sx0 = MAX(0, px - half);
    NSInteger sy0 = MAX(0, py - half);
    NSInteger sx1 = MIN(pw, px + half + 1);
    NSInteger sy1 = MIN(ph, py + half + 1);
    if (sx1 > sx0 && sy1 > sy0) {
        CGRect cropRect = CGRectMake(sx0, sy0, sx1 - sx0, sy1 - sy0);
        CGImageRef sub = CGImageCreateWithImageInRect(_bgCGImage, cropRect);
        if (sub) {
            CGFloat dx = (sx0 - (px - half)) * cell;
            // CG top-down → NS bottom-up
            CGFloat dy = ((py + half + 1) - sy1) * cell;
            CGRect dst = CGRectMake(gridRect.origin.x + dx, gridRect.origin.y + dy, (sx1 - sx0) * cell, (sy1 - sy0) * cell);
            CGContextRef cg = [NSGraphicsContext currentContext].CGContext;
            CGContextSetInterpolationQuality(cg, kCGInterpolationNone);
            CGContextDrawImage(cg, dst, sub);
            CGImageRelease(sub);
        }
    }

    // 淡灰像素网格线
    [[NSColor colorWithWhite:1.0 alpha:0.08] setStroke];
    NSBezierPath *mesh = [NSBezierPath bezierPath];
    mesh.lineWidth = 0.5;
    for (int i = 1; i < gridN; i++) {
        CGFloat x = gridRect.origin.x + i * cell;
        CGFloat y = gridRect.origin.y + i * cell;
        [mesh moveToPoint:NSMakePoint(x, gridRect.origin.y)];
        [mesh lineToPoint:NSMakePoint(x, NSMaxY(gridRect))];
        [mesh moveToPoint:NSMakePoint(gridRect.origin.x, y)];
        [mesh lineToPoint:NSMakePoint(NSMaxX(gridRect), y)];
    }
    [mesh stroke];

    // 中心绿十字准星 + 中心像素框
    NSColor *green = HaloWeChatGreen();
    CGFloat centerX = gridRect.origin.x + half * cell;
    CGFloat centerY = gridRect.origin.y + half * cell;
    [[green colorWithAlphaComponent:0.42] setFill];
    NSRectFillUsingOperation(NSMakeRect(gridRect.origin.x, centerY + cell * 0.5 - 0.5, half * cell, 1.0), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(centerX + cell, centerY + cell * 0.5 - 0.5, half * cell, 1.0), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(centerX + cell * 0.5 - 0.5, gridRect.origin.y, 1.0, half * cell), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(centerX + cell * 0.5 - 0.5, centerY + cell, 1.0, half * cell), NSCompositingOperationSourceOver);

    NSBezierPath *centerBox = [NSBezierPath bezierPathWithRect:NSMakeRect(centerX + 0.5, centerY + 0.5, cell - 1.0, cell - 1.0)];
    [green setStroke];
    centerBox.lineWidth = 1.4;
    [centerBox stroke];
    [NSGraphicsContext restoreGraphicsState];

    [[NSColor colorWithWhite:1.0 alpha:0.15] setStroke];
    gridClip.lineWidth = 0.8;
    [gridClip stroke];

    // 底部信息条：第一行坐标，第二行色块 + #HEX + 按 C 复制
    NSString *posStr = [NSString stringWithFormat:@"%ld, %ld",
        (long)llround(_cursorPt.x), (long)llround(self.bounds.size.height - _cursorPt.y)];
    NSDictionary *posAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:0.72 alpha:1.0],
    };
    [posStr drawAtPoint:NSMakePoint(bx + pad + 1.0, by + 23.0) withAttributes:posAttrs];

    NSDictionary *tipAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:9.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [green colorWithAlphaComponent:0.92],
    };
    NSString *tipStr = @"按 C 取色";
    NSSize tipSz = [tipStr sizeWithAttributes:tipAttrs];
    [tipStr drawAtPoint:NSMakePoint(bx + boxW - pad - tipSz.width, by + 23.0) withAttributes:tipAttrs];

    NSRect swRect = NSMakeRect(bx + pad + 1.0, by + 8.0, 11.0, 11.0);
    NSBezierPath *sw = [NSBezierPath bezierPathWithRoundedRect:swRect xRadius:2.5 yRadius:2.5];
    [pixelColor setFill];
    [sw fill];
    [[NSColor colorWithWhite:1.0 alpha:0.45] setStroke];
    sw.lineWidth = 0.8;
    [sw stroke];

    NSDictionary *hexAttrs = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };
    [hex drawAtPoint:NSMakePoint(bx + pad + 16.0, by + 6.5) withAttributes:hexAttrs];
}

// ── 主绘制 ────────────────────────────────────────────────────────────────

- (void)drawRect:(NSRect)dirtyRect {
    if (self.bgImage) {
        [self.bgImage drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1.0];
    }

    BOOL isHoverPreview = (!_hasSelection && (!_isSelecting || !_hasDragged));
    NSRect activeRect = isHoverPreview ? _hoverWindowRect : _selection;

    // 1. 选区外暗色遮罩（选区内完全通透清晰）
    NSBezierPath *scrim = [NSBezierPath bezierPathWithRect:self.bounds];
    if (!NSIsEmptyRect(activeRect) && activeRect.size.width > 1 && activeRect.size.height > 1) {
        [scrim appendBezierPathWithRect:activeRect];
        scrim.windingRule = NSWindingRuleEvenOdd;
    }
    [[NSColor colorWithWhite:0.0 alpha:0.42] setFill];
    [scrim fill];

    // 悬停选窗预览态：叠一层极淡绿光边内晕，一眼确认「单击即可截整窗」
    if (isHoverPreview && !NSIsEmptyRect(activeRect) && activeRect.size.width > 1 && activeRect.size.height > 1) {
        [[HaloWeChatGreen() colorWithAlphaComponent:0.07] setFill];
        NSRectFillUsingOperation(activeRect, NSCompositingOperationSourceOver);
    }

    // 2. 选区内绘制全部标注
    if (_hasSelection && activeRect.size.width > 2 && activeRect.size.height > 2) {
        [NSGraphicsContext saveGraphicsState];
        [NSBezierPath clipRect:activeRect];
        for (HaloAnnotation *ann in _annotations) {
            [self drawAnnotation:ann];
        }
        if (_currentAnn) [self drawAnnotation:_currentAnn];
        [NSGraphicsContext restoreGraphicsState];
    }

    // 3. 微信绿选框 + 8 个拖拽手柄 + 顶部尺寸/选窗提示标签
    if (!NSIsEmptyRect(activeRect) && activeRect.size.width > 1 && activeRect.size.height > 1) {
        NSColor *green = HaloWeChatGreen();
        CGFloat inset = isHoverPreview ? 1.5 : 0.5;
        NSBezierPath *border = [NSBezierPath bezierPathWithRect:NSInsetRect(activeRect, inset, inset)];
        [green setStroke];
        border.lineWidth = isHoverPreview ? 3.0 : 2.0;
        [border stroke];

        if (_hasSelection && !_isSelecting) {
            CGFloat hs = 6.0;
            CGFloat x0 = NSMinX(activeRect), xm = NSMidX(activeRect), x1 = NSMaxX(activeRect);
            CGFloat y0 = NSMinY(activeRect), ym = NSMidY(activeRect), y1 = NSMaxY(activeRect);
            NSPoint handles[8] = {
                {x0, y1}, {xm, y1}, {x1, y1},
                {x1, ym}, {x1, y0}, {xm, y0},
                {x0, y0}, {x0, ym},
            };
            [green setFill];
            for (int i = 0; i < 8; i++) {
                NSRectFill(NSMakeRect(handles[i].x - hs * 0.5, handles[i].y - hs * 0.5, hs, hs));
            }
        }

        // 尺寸与选窗提示角标（悬停时明确提示「单击截取整个窗口」）
        NSString *dim = [NSString stringWithFormat:@"%ld × %ld",
            (long)llround(activeRect.size.width), (long)llround(activeRect.size.height)];
        if (isHoverPreview) {
            if (_hoverWindowTitle.length > 0) {
                dim = [NSString stringWithFormat:@"%@ · %@ · 单击截取整个窗口", _hoverWindowTitle, dim];
            } else {
                dim = [NSString stringWithFormat:@"%@ · 单击截取整个窗口", dim];
            }
        }
        NSDictionary *da = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor whiteColor],
        };
        NSSize dsz = [dim sizeWithAttributes:da];
        CGFloat pillW = dsz.width + 16.0;
        CGFloat pillH = 24.0;
        CGFloat pillX = MIN(MAX(activeRect.origin.x + 8.0, 8.0), self.bounds.size.width - pillW - 8.0);
        CGFloat pillY = NSMaxY(activeRect) + 6.0;
        if (pillY + pillH > self.bounds.size.height - 6.0) {
            pillY = NSMaxY(activeRect) - pillH - 10.0;
        }
        NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(pillX, pillY, pillW, pillH) xRadius:6.0 yRadius:6.0];
        [[NSColor colorWithWhite:0.08 alpha:0.86] setFill];
        [pill fill];
        [[green colorWithAlphaComponent:0.55] setStroke];
        pill.lineWidth = isHoverPreview ? 1.0 : 0.0;
        if (isHoverPreview) [pill stroke];
        [dim drawAtPoint:NSMakePoint(pillX + 8.0, pillY + 4.5) withAttributes:da];
    }

    // 4. 浮动暗色药丸工具条
    if (!NSIsEmptyRect(_toolbarRect)) {
        [self drawToolbar];
    }
    if (!NSIsEmptyRect(_subbarRect)) {
        [self drawSubbar];
    }

    // 5. 选窗/拖拽/精调时的实时像素放大镜与 #HEX 取色器
    if ([self shouldShowMagnifier]) {
        [self drawMagnifierLoupe];
    }
}

- (void)drawToolbar {
    NSBezierPath *bar = [NSBezierPath bezierPathWithRoundedRect:_toolbarRect xRadius:13.0 yRadius:13.0];
    [[NSColor colorWithRed:0.12 green:0.12 blue:0.14 alpha:0.94] setFill];
    [bar fill];
    [[NSColor colorWithWhite:1.0 alpha:0.14] setStroke];
    bar.lineWidth = 0.85;
    [bar stroke];

    NSInteger lastG = 0;
    for (NSInteger i = 0; i < (NSInteger)_toolbarButtons.count; i++) {
        NSDictionary *b = _toolbarButtons[i];
        NSRect f = [b[@"frame"] rectValue];
        NSInteger g = [b[@"g"] integerValue];
        if (g != lastG) {
            CGFloat divX = f.origin.x - 6.5;
            [[NSColor colorWithWhite:1.0 alpha:0.14] setStroke];
            NSBezierPath *line = [NSBezierPath bezierPath];
            [line moveToPoint:NSMakePoint(divX, _toolbarRect.origin.y + 10.0)];
            [line lineToPoint:NSMakePoint(divX, NSMaxY(_toolbarRect) - 10.0)];
            line.lineWidth = 1.0;
            [line stroke];
            lastG = g;
        }

        HaloShotTool bTool = b[@"tool"] ? (HaloShotTool)[b[@"tool"] integerValue] : HaloShotToolNone;
        BOOL isActive = (bTool != HaloShotToolNone && bTool == _activeTool);
        BOOL isHover = (i == _hoveredBtnIdx);

        if (isActive || isHover) {
            NSBezierPath *hl = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, 1.0, 1.0) xRadius:8.0 yRadius:8.0];
            [(isActive ? [HaloWeChatGreen() colorWithAlphaComponent:0.24] : [NSColor colorWithWhite:1.0 alpha:0.10]) setFill];
            [hl fill];
        }

        NSString *tintKey = b[@"tint"];
        NSColor *iconColor = [NSColor colorWithWhite:0.92 alpha:1.0];
        if (isActive) iconColor = HaloWeChatGreen();
        else if ([tintKey isEqualToString:@"red"]) iconColor = [NSColor colorWithRed:0.96 green:0.35 blue:0.33 alpha:1.0];
        else if ([tintKey isEqualToString:@"green"]) iconColor = HaloWeChatGreen();
        else if ([b[@"id"] isEqualToString:@"ai"]) iconColor = [NSColor colorWithRed:0.55 green:0.78 blue:1.0 alpha:1.0];

        NSImage *sym = [NSImage imageWithSystemSymbolName:b[@"sym"] accessibilityDescription:b[@"tip"]];
        if (sym) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14.5 weight:NSFontWeightMedium];
            NSImage *c = [sym imageWithSymbolConfiguration:cfg] ?: sym;
            NSImage *tinted = [c copy];
            [tinted lockFocus];
            [iconColor set];
            NSRectFillUsingOperation(NSMakeRect(0, 0, tinted.size.width, tinted.size.height), NSCompositingOperationSourceAtop);
            [tinted unlockFocus];
            CGFloat ix = round(NSMidX(f) - tinted.size.width * 0.5);
            CGFloat iy = round(NSMidY(f) - tinted.size.height * 0.5);
            [tinted drawAtPoint:NSMakePoint(ix, iy) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        }
    }

    // 悬停提示标签
    if (_hoveredBtnIdx >= 0 && _hoveredBtnIdx < (NSInteger)_toolbarButtons.count) {
        NSDictionary *hb = _toolbarButtons[_hoveredBtnIdx];
        NSString *tip = hb[@"tip"];
        NSRect hf = [hb[@"frame"] rectValue];
        NSDictionary *ta = @{
            NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.92],
        };
        NSSize tsz = [tip sizeWithAttributes:ta];
        CGFloat tw = tsz.width + 12.0, th = 20.0;
        CGFloat tx = MIN(MAX(round(NSMidX(hf) - tw * 0.5), 8.0), self.bounds.size.width - tw - 8.0);
        CGFloat ty = NSMaxY(_toolbarRect) + 5.0;
        if (ty + th > self.bounds.size.height - 8.0) {
            ty = _toolbarRect.origin.y - th - 5.0;
        }
        NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx, ty, tw, th) xRadius:5.0 yRadius:5.0];
        [[NSColor colorWithWhite:0.08 alpha:0.88] setFill];
        [tp fill];
        [tip drawAtPoint:NSMakePoint(tx + 6.0, ty + 3.0) withAttributes:ta];
    }
}

- (void)drawSubbar {
    NSBezierPath *bar = [NSBezierPath bezierPathWithRoundedRect:_subbarRect xRadius:10.0 yRadius:10.0];
    [[NSColor colorWithRed:0.12 green:0.12 blue:0.14 alpha:0.94] setFill];
    [bar fill];
    [[NSColor colorWithWhite:1.0 alpha:0.12] setStroke];
    bar.lineWidth = 0.75;
    [bar stroke];

    // 3 档线宽圆点
    static const CGFloat radii[3] = {3.2, 5.0, 7.2};
    for (int i = 0; i < 3; i++) {
        CGFloat cx = _subbarRect.origin.x + 23.0 + i * 24.0;
        CGFloat cy = NSMidY(_subbarRect);
        CGFloat r = radii[i];
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - r, cy - r, r * 2, r * 2)];
        [(i == _sizeIndex ? HaloWeChatGreen() : [NSColor colorWithWhite:0.75 alpha:0.75]) setFill];
        [dot fill];
    }

    // 分隔线
    [[NSColor colorWithWhite:1.0 alpha:0.14] setStroke];
    NSBezierPath *sep = [NSBezierPath bezierPath];
    [sep moveToPoint:NSMakePoint(_subbarRect.origin.x + 88.0, _subbarRect.origin.y + 8.0)];
    [sep lineToPoint:NSMakePoint(_subbarRect.origin.x + 88.0, NSMaxY(_subbarRect) - 8.0)];
    [sep stroke];

    // 6 色色点
    NSArray<NSColor *> *pal = HaloPaletteColors();
    for (int i = 0; i < (int)pal.count; i++) {
        CGFloat cx = _subbarRect.origin.x + 107.0 + i * 24.0;
        CGFloat cy = NSMidY(_subbarRect);
        CGFloat r = 7.0;
        if (i == _colorIndex) {
            NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - r - 2.5, cy - r - 2.5, (r + 2.5) * 2, (r + 2.5) * 2)];
            [[NSColor whiteColor] setStroke];
            ring.lineWidth = 1.5;
            [ring stroke];
        }
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - r, cy - r, r * 2, r * 2)];
        [pal[i] setFill];
        [dot fill];
    }
}

@end

// ── 截图会话面板 ──────────────────────────────────────────────────────────

@interface HaloShotWindow : NSPanel
@end

@implementation HaloShotWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

// ── 滚动长截图：RGBA 纵向重叠拼接与浮框控制器 ────────────────────────────

static NSMutableData *HaloCGImageToRGBA(CGImageRef img, size_t *outW, size_t *outH) {
    if (!img) return nil;
    size_t w = CGImageGetWidth(img);
    size_t h = CGImageGetHeight(img);
    if (w < 4 || h < 4) return nil;
    size_t bpr = w * 4;
    NSMutableData *data = [NSMutableData dataWithLength:bpr * h];
    if (!data) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        data.mutableBytes, w, h, 8, bpr, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(ctx);
    if (outW) *outW = w;
    if (outH) *outH = h;
    return data;
}

static inline int HaloPixelLuma(const uint8_t *p) {
    return ((int)p[0] * 77 + (int)p[1] * 150 + (int)p[2] * 29) >> 8;
}

static double HaloStripMAD(const uint8_t *prevRGBA, size_t prevStartY,
                           const uint8_t *currRGBA, size_t currStartY,
                           size_t w, size_t stripH, size_t x0, size_t x1,
                           size_t stepY, size_t stepX) {
    uint64_t sum = 0;
    uint64_t cnt = 0;
    size_t bpr = w * 4;
    for (size_t r = 0; r < stripH; r += stepY) {
        const uint8_t *rp = prevRGBA + (prevStartY + r) * bpr;
        const uint8_t *rc = currRGBA + (currStartY + r) * bpr;
        for (size_t x = x0; x < x1; x += stepX) {
            int lp = HaloPixelLuma(rp + x * 4);
            int lc = HaloPixelLuma(rc + x * 4);
            int d = lp - lc;
            sum += (uint64_t)(d < 0 ? -d : d);
            cnt++;
        }
    }
    return cnt > 0 ? ((double)sum / (double)cnt) : 255.0;
}

static double HaloStripTexture(const uint8_t *rgba, size_t startY,
                               size_t w, size_t stripH, size_t x0, size_t x1) {
    uint64_t sum = 0;
    uint64_t cnt = 0;
    size_t bpr = w * 4;
    for (size_t r = 0; r + 2 < stripH; r += 2) {
        const uint8_t *rowA = rgba + (startY + r) * bpr;
        const uint8_t *rowB = rgba + (startY + r + 2) * bpr;
        for (size_t x = x0; x + 2 < x1; x += 4) {
            int l0 = HaloPixelLuma(rowA + x * 4);
            int lv = HaloPixelLuma(rowB + x * 4);
            int lh = HaloPixelLuma(rowA + (x + 2) * 4);
            int dv = l0 - lv; if (dv < 0) dv = -dv;
            int dh = l0 - lh; if (dh < 0) dh = -dh;
            sum += (uint64_t)(dv + dh);
            cnt++;
        }
    }
    return cnt > 0 ? ((double)sum / (double)cnt) : 0.0;
}

static NSInteger HaloFindScrollShift(const uint8_t *prevRGBA, const uint8_t *currRGBA,
                                     size_t w, size_t h, size_t *outTplEnd) {
    if (!prevRGBA || !currRGBA || w < 48 || h < 80) return 0;
    size_t x0 = w / 10;
    size_t x1 = w - w / 10;
    if (x1 <= x0 + 24) { x0 = 0; x1 = w; }

    // 1. 快速判同：画面未滚动则直接返回 0
    size_t midY = h / 6;
    size_t midH = (h * 2) / 3;
    double sameMAD = HaloStripMAD(prevRGBA, midY, currRGBA, midY, w, midH, x0, x1, 4, 4);
    if (sameMAD < 1.2) return 0;

    // 2. 在上一帧下半区找一块有纹理的锚点条带（跳过纯白/纯黑留白，避免误拼）
    size_t stripH = MIN((size_t)72, h / 4);
    if (stripH < 24) stripH = 24;
    size_t bottomPad = MIN((size_t)18, h / 14);
    size_t tplEnd = h - bottomPad;
    size_t bestTplEnd = tplEnd;
    double bestTex = 0.0;

    for (size_t probeEnd = tplEnd; probeEnd >= stripH + 28; ) {
        double tex = HaloStripTexture(prevRGBA, probeEnd - stripH, w, stripH, x0, x1);
        if (tex > bestTex) {
            bestTex = tex;
            bestTplEnd = probeEnd;
        }
        if (tex >= 4.2) {
            bestTplEnd = probeEnd;
            break;
        }
        if (probeEnd < stripH + 52) break;
        probeEnd -= 24;
    }
    if (bestTex < 1.2) return 0;

    tplEnd = bestTplEnd;
    size_t tplStart = tplEnd - stripH;

    // 3. 粗搜（步长 2px）：向下滚动意味着上一帧的模板条带在新帧中向上移动
    double madAtZero = HaloStripMAD(prevRGBA, tplStart, currRGBA, tplStart, w, stripH, x0, x1, 2, 2);
    NSInteger bestCandY = -1;
    double bestMAD = 255.0;
    for (NSInteger candY = (NSInteger)tplStart - 6; candY >= 6; candY -= 2) {
        double m = HaloStripMAD(prevRGBA, tplStart, currRGBA, (size_t)candY, w, stripH, x0, x1, 2, 2);
        if (m < bestMAD) {
            bestMAD = m;
            bestCandY = candY;
        }
    }
    if (bestCandY < 0 || bestMAD > 22.0) return 0;

    // 4. 精搜（步长 1px）
    NSInteger fineLo = MAX((NSInteger)4, bestCandY - 2);
    NSInteger fineHi = MIN((NSInteger)tplStart - 4, bestCandY + 2);
    NSInteger fineCandY = bestCandY;
    double fineMAD = 255.0;
    for (NSInteger candY = fineLo; candY <= fineHi; candY++) {
        double m = HaloStripMAD(prevRGBA, tplStart, currRGBA, (size_t)candY, w, stripH, x0, x1, 1, 2);
        if (m < fineMAD) {
            fineMAD = m;
            fineCandY = candY;
        }
    }

    NSInteger shift = (NSInteger)tplStart - fineCandY;
    if (shift < 8) return 0;
    if (fineMAD >= 14.5) return 0;
    if (madAtZero > 1.5 && fineMAD > madAtZero * 0.68) return 0;

    if (outTplEnd) *outTplEnd = tplEnd;
    return shift;
}

@interface HaloScrollFrameView : NSView
@end

@implementation HaloScrollFrameView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor clearColor] setFill];
    NSRectFill(self.bounds);
    NSRect r = NSInsetRect(self.bounds, 1.5, 1.5);
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:3.0 yRadius:3.0];
    [HaloWeChatGreen() setStroke];
    p.lineWidth = 2.5;
    [p stroke];
}
@end

@interface HaloScrollCaptureSession : NSObject
- (void)startOnScreen:(NSScreen *)screen
            localRect:(NSRect)localRect
             onFinish:(void (^)(NSImage *img, NSSize pxSize, NSString *action))onFinish
             onCancel:(void (^)(void))onCancel;
- (void)cancel;
@end

@implementation HaloScrollCaptureSession {
    BOOL _running;
    NSUInteger _gen; // 代际：取消/重开后旧异步回调一律作废，不能污染新会话
    BOOL _capturing;
    BOOL _autoScrolling;
    NSInteger _idleTicks;

    NSScreen *_screen;
    NSRect _localRect;
    NSRect _globalRect;
    CGFloat _scale;

    SCContentFilter *_filter;
    SCStreamConfiguration *_cfg;

    NSMutableData *_stitchData;
    NSData *_prevFrame;
    size_t _w;
    size_t _h;
    size_t _stitchH;

    NSPanel *_frameWin;
    NSPanel *_hudWin;
    NSTextField *_statusLabel;
    NSButton *_autoBtn;

    NSTimer *_captureTimer;
    NSTimer *_scrollTimer;
    id _globalKeyMon;
    id _localKeyMon;

    void (^_onFinish)(NSImage *img, NSSize pxSize, NSString *action);
    void (^_onCancel)(void);
}

- (NSButton *)makeHudButton:(NSString *)title tint:(NSColor *)bgColor action:(SEL)sel frame:(NSRect)frame {
    NSButton *btn = [[NSButton alloc] initWithFrame:frame];
    btn.title = title;
    btn.target = self;
    btn.action = sel;
    btn.bordered = NO;
    btn.wantsLayer = YES;
    btn.layer.cornerRadius = 7.0;
    btn.layer.backgroundColor = bgColor.CGColor;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    btn.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor whiteColor],
        NSParagraphStyleAttributeName: ps,
    }];
    return btn;
}

- (void)updateHudLabel:(NSString *)extra {
    if (!_statusLabel) return;
    long logW = (long)llround(_w > 0 ? (_w / MAX(1.0, _scale)) : _localRect.size.width);
    long logH = (long)llround(_stitchH > 0 ? (_stitchH / MAX(1.0, _scale)) : _localRect.size.height);
    if (extra.length > 0) {
        _statusLabel.stringValue = [NSString stringWithFormat:@"长截图 %ld × %ld · %@", logW, logH, extra];
    } else if (_autoScrolling) {
        _statusLabel.stringValue = [NSString stringWithFormat:@"自动滚动中 %ld × %ld", logW, logH];
    } else {
        _statusLabel.stringValue = [NSString stringWithFormat:@"长截图 %ld × %ld · 向下滚动页面", logW, logH];
    }
}

- (void)startOnScreen:(NSScreen *)screen
            localRect:(NSRect)localRect
             onFinish:(void (^)(NSImage *, NSSize, NSString *))onFinish
             onCancel:(void (^)(void))onCancel {
    _onFinish = [onFinish copy];
    _onCancel = [onCancel copy];
    if (@available(macOS 14, *)) {
        // SCScreenshotManager 仅 macOS 14+，低版本直接走取消回退，绝不卡在 _active
    } else {
        halo_native_notify("滚动长截图需要 macOS 14", "当前系统版本不支持，已退出长截图");
        void (^cb)(void) = _onCancel;
        _onFinish = nil;
        _onCancel = nil;
        if (cb) cb();
        return;
    }
    _gen++;
    NSUInteger gen = _gen;
    _running = YES;
    _capturing = NO;
    _autoScrolling = NO;
    _idleTicks = 0;
    _stitchData = nil;
    _prevFrame = nil;
    _w = 0;
    _h = 0;
    _stitchH = 0;
    _screen = screen;
    _localRect = localRect;
    _scale = MAX(1.0, screen.backingScaleFactor);
    _globalRect = NSMakeRect(
        screen.frame.origin.x + localRect.origin.x,
        screen.frame.origin.y + localRect.origin.y,
        localRect.size.width,
        localRect.size.height
    );

    // 1. 透明穿透绿框（包在截图区域外侧 5pt，内边缘离采集区至少留 2pt 干净间隙，彻底杜绝绿边入图）
    NSRect outerFrame = NSInsetRect(_globalRect, -5.0, -5.0);
    _frameWin = [[NSPanel alloc] initWithContentRect:outerFrame
                                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    _frameWin.level = NSFloatingWindowLevel + 2;
    _frameWin.opaque = NO;
    _frameWin.backgroundColor = [NSColor clearColor];
    _frameWin.hasShadow = NO;
    _frameWin.ignoresMouseEvents = YES;
    _frameWin.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    _frameWin.contentView = [[HaloScrollFrameView alloc] initWithFrame:NSMakeRect(0, 0, outerFrame.size.width, outerFrame.size.height)];
    [_frameWin orderFrontRegardless];

    // 2. 悬浮暗色控制条（自动避开屏幕底边）
    CGFloat hudW = 540.0;
    CGFloat hudH = 44.0;
    CGFloat hx = NSMidX(_globalRect) - hudW * 0.5;
    hx = MIN(MAX(hx, screen.frame.origin.x + 12.0), NSMaxX(screen.frame) - hudW - 12.0);
    CGFloat hy = NSMinY(_globalRect) - hudH - 12.0;
    if (hy < screen.frame.origin.y + 12.0) {
        hy = MIN(NSMaxY(_globalRect) + 12.0, NSMaxY(screen.frame) - hudH - 36.0);
    }

    _hudWin = [[NSPanel alloc] initWithContentRect:NSMakeRect(round(hx), round(hy), hudW, hudH)
                                         styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    _hudWin.level = NSFloatingWindowLevel + 3;
    _hudWin.opaque = NO;
    _hudWin.backgroundColor = [NSColor clearColor];
    _hudWin.hasShadow = YES;
    _hudWin.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;

    NSView *hudContent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, hudW, hudH)];
    hudContent.wantsLayer = YES;
    hudContent.layer.cornerRadius = 12.0;
    hudContent.layer.backgroundColor = [NSColor colorWithRed:0.11 green:0.11 blue:0.13 alpha:0.94].CGColor;
    hudContent.layer.borderWidth = 0.85;
    hudContent.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.16].CGColor;

    _statusLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(12.0, 13.0, 212.0, 18.0)];
    _statusLabel.editable = NO;
    _statusLabel.selectable = NO;
    _statusLabel.bordered = NO;
    _statusLabel.drawsBackground = NO;
    _statusLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
    _statusLabel.textColor = [NSColor colorWithWhite:0.94 alpha:1.0];
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [hudContent addSubview:_statusLabel];
    [self updateHudLabel:@"初始化中…"];

    NSColor *neutralBtn = [NSColor colorWithWhite:1.0 alpha:0.14];
    _autoBtn = [self makeHudButton:@"自动滚" tint:[NSColor colorWithRed:0.14 green:0.48 blue:0.95 alpha:0.88] action:@selector(onToggleAutoScroll:) frame:NSMakeRect(228.0, 8.0, 56.0, 28.0)];
    NSButton *copyBtn = [self makeHudButton:@"完成复制" tint:HaloWeChatGreen() action:@selector(onFinishCopy:) frame:NSMakeRect(290.0, 8.0, 68.0, 28.0)];
    NSButton *saveBtn = [self makeHudButton:@"存桌面" tint:neutralBtn action:@selector(onFinishSave:) frame:NSMakeRect(364.0, 8.0, 54.0, 28.0)];
    NSButton *pinBtn  = [self makeHudButton:@"贴屏" tint:neutralBtn action:@selector(onFinishPin:) frame:NSMakeRect(424.0, 8.0, 48.0, 28.0)];
    NSButton *canBtn  = [self makeHudButton:@"取消" tint:[NSColor colorWithRed:0.88 green:0.25 blue:0.24 alpha:0.86] action:@selector(onCancelBtn:) frame:NSMakeRect(478.0, 8.0, 50.0, 28.0)];
    [hudContent addSubview:_autoBtn];
    [hudContent addSubview:copyBtn];
    [hudContent addSubview:saveBtn];
    [hudContent addSubview:pinBtn];
    [hudContent addSubview:canBtn];

    _hudWin.contentView = hudContent;
    [_hudWin orderFrontRegardless];

    // 3. 全局 & 应用内 Esc / Enter 快捷键监听
    __weak typeof(self) weakSelf = self;
    _globalKeyMon = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^(NSEvent *ev) {
        if (ev.keyCode == 53) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf onCancelBtn:nil]; });
        } else if (ev.keyCode == 36 || ev.keyCode == 76) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf onFinishCopy:nil]; });
        }
    }];
    _localKeyMon = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent * _Nullable(NSEvent *ev) {
        if (ev.keyCode == 53) {
            [weakSelf onCancelBtn:nil];
            return nil;
        }
        if (ev.keyCode == 36 || ev.keyCode == 76) {
            [weakSelf onFinishCopy:nil];
            return nil;
        }
        return ev;
    }];

    // 4. 稍等 80ms 让 WindowServer 彻底撤掉旧冻屏窗口并把新浮框登记进窗口表，再构过滤器开始采样
    NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
    CGDirectDisplayID targetDisplay = num ? (CGDirectDisplayID)num.unsignedIntValue : CGMainDisplayID();
    pid_t myPid = NSProcessInfo.processInfo.processIdentifier;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self->_running || self->_gen != gen) return;
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                   onScreenWindowsOnly:YES
                                                     completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self->_running || self->_gen != gen) return;
                SCDisplay *matched = nil;
                if (content && !error) {
                    for (SCDisplay *d in content.displays) {
                        if (d.displayID == targetDisplay) { matched = d; break; }
                    }
                    if (!matched) matched = content.displays.firstObject;
                }
                if (!matched) {
                    halo_native_notify("滚动长截图初始化失败", "无法访问屏幕采集权限，请检查录屏授权");
                    [self onCancelBtn:nil];
                    return;
                }
                NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
                for (SCWindow *w in content.windows) {
                    if (w.owningApplication && w.owningApplication.processID == myPid) {
                        [excluded addObject:w];
                    }
                }
                self->_filter = [[SCContentFilter alloc] initWithDisplay:matched excludingWindows:excluded];
                self->_cfg = [[SCStreamConfiguration alloc] init];
                // sourceRect 使用显示器局部左上角逻辑坐标
                CGFloat srcTop = screen.frame.size.height - NSMaxY(localRect);
                self->_cfg.sourceRect = CGRectMake(localRect.origin.x, srcTop, localRect.size.width, localRect.size.height);
                self->_cfg.width = (size_t)MAX(16, llround(localRect.size.width * self->_scale));
                self->_cfg.height = (size_t)MAX(16, llround(localRect.size.height * self->_scale));
                self->_cfg.showsCursor = NO;

                [self captureTick];
                self->_captureTimer = [NSTimer scheduledTimerWithTimeInterval:0.16
                                                                       target:self
                                                                     selector:@selector(captureTick)
                                                                     userInfo:nil
                                                                      repeats:YES];
            });
        }];
    });
}

- (void)captureTick {
    if (!_running || _capturing || !_filter || !_cfg) return;
    if (@available(macOS 14, *)) {
    } else {
        return; // 低版本在 startOnScreen 已回退，这里仅作守卫
    }
    _capturing = YES;
    NSUInteger gen = _gen;
    [SCScreenshotManager captureImageWithFilter:_filter
                                  configuration:_cfg
                              completionHandler:^(CGImageRef _Nullable cgImg, NSError * _Nullable err) {
        if (!cgImg || err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_gen == gen) self->_capturing = NO;
            });
            return;
        }
        size_t w = 0, h = 0;
        NSMutableData *rgba = HaloCGImageToRGBA(cgImg, &w, &h);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_gen != gen) return; // 旧会话回调不许动新会话状态
            self->_capturing = NO;
            if (!self->_running || !rgba || w < 16 || h < 16) return;

            if (!self->_stitchData) {
                self->_w = w;
                self->_h = h;
                self->_stitchH = h;
                self->_stitchData = [rgba mutableCopy];
                self->_prevFrame = rgba;
                [self updateHudLabel:nil];
                return;
            }
            if (w != self->_w || h != self->_h) return;

            size_t tplEnd = h;
            NSInteger shift = HaloFindScrollShift(
                (const uint8_t *)self->_prevFrame.bytes,
                (const uint8_t *)rgba.bytes,
                w, h, &tplEnd
            );
            if (shift <= 0) {
                if (self->_autoScrolling) {
                    self->_idleTicks++;
                    if (self->_idleTicks >= 6) {
                        [self setAutoScrolling:NO];
                        [self updateHudLabel:@"已滚到底部"];
                    }
                }
                return;
            }

            self->_idleTicks = 0;
            size_t bpr = w * 4;
            size_t maxStitchH = 16000;
            if (self->_stitchH + (size_t)shift > maxStitchH) {
                [self setAutoScrolling:NO];
                [self updateHudLabel:@"已达最大长度"];
                return;
            }

            // 精确剪接：截断上一帧尾部 bottomPad，再从新帧匹配行之后接上
            size_t tailTrim = (h > tplEnd) ? (h - tplEnd) : 0;
            size_t keepH = (self->_stitchH > tailTrim) ? (self->_stitchH - tailTrim) : 0;
            size_t appendStart = (tplEnd > (size_t)shift) ? (tplEnd - (size_t)shift) : 0;
            if (appendStart >= h) return;
            size_t appendRows = h - appendStart;

            [self->_stitchData setLength:keepH * bpr];
            const uint8_t *srcPtr = (const uint8_t *)rgba.bytes + appendStart * bpr;
            [self->_stitchData appendBytes:srcPtr length:appendRows * bpr];
            self->_stitchH = keepH + appendRows;
            self->_prevFrame = rgba;
            [self updateHudLabel:nil];
        });
    }];
}

- (void)setAutoScrolling:(BOOL)enabled {
    _autoScrolling = enabled;
    _idleTicks = 0;
    if (_scrollTimer) {
        [_scrollTimer invalidate];
        _scrollTimer = nil;
    }
    if (_autoBtn) {
        NSString *t = enabled ? @"暂停" : @"自动滚";
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        _autoBtn.attributedTitle = [[NSAttributedString alloc] initWithString:t attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor whiteColor],
            NSParagraphStyleAttributeName: ps,
        }];
        _autoBtn.layer.backgroundColor = (enabled
            ? [NSColor colorWithRed:0.94 green:0.56 blue:0.12 alpha:0.92]
            : [NSColor colorWithRed:0.14 green:0.48 blue:0.95 alpha:0.88]).CGColor;
    }
    if (enabled) {
        NSScreen *primary = NSScreen.screens.firstObject;
        CGFloat primaryH = primary ? primary.frame.size.height : _screen.frame.size.height;
        CGPoint cgCenter = CGPointMake(NSMidX(_globalRect), primaryH - NSMidY(_globalRect));
        CGWarpMouseCursorPosition(cgCenter);
        _scrollTimer = [NSTimer scheduledTimerWithTimeInterval:0.22
                                                        target:self
                                                      selector:@selector(autoScrollTick)
                                                      userInfo:nil
                                                       repeats:YES];
    }
    [self updateHudLabel:nil];
}

- (void)autoScrollTick {
    if (!_running || !_autoScrolling) return;
    // 用户把鼠标移出绿框（例如想去点暂停/完成）时立即暂停自动滚，绝不跟用户抢鼠标
    NSPoint mouse = [NSEvent mouseLocation];
    if (!NSPointInRect(mouse, _globalRect)) {
        [self setAutoScrolling:NO];
        return;
    }
    CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, -180);
    if (ev) {
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

- (void)onToggleAutoScroll:(id)sender {
    (void)sender;
    [self setAutoScrolling:!_autoScrolling];
}

- (void)cleanupUI {
    _running = NO;
    _gen++; // 作废所有在途异步回调
    _capturing = NO;
    [self setAutoScrolling:NO];
    if (_captureTimer) { [_captureTimer invalidate]; _captureTimer = nil; }
    if (_globalKeyMon) { [NSEvent removeMonitor:_globalKeyMon]; _globalKeyMon = nil; }
    if (_localKeyMon) { [NSEvent removeMonitor:_localKeyMon]; _localKeyMon = nil; }
    if (_frameWin) { [_frameWin orderOut:nil]; _frameWin = nil; }
    if (_hudWin) { [_hudWin orderOut:nil]; _hudWin = nil; }
    _filter = nil;
    _cfg = nil;
    _stitchData = nil;
    _prevFrame = nil;
    _w = 0;
    _h = 0;
    _stitchH = 0;
    _idleTicks = 0;
    _onFinish = nil;
    _onCancel = nil;
}

- (void)finishWithAction:(NSString *)action {
    if (!_running) return;
    NSData *buf = [_stitchData copy];
    size_t w = _w, h = _stitchH;
    CGFloat scale = MAX(1.0, _scale);
    void (^cb)(NSImage *, NSSize, NSString *) = _onFinish;
    void (^cancelCb)(void) = _onCancel;
    [self cleanupUI];

    if (!buf || w < 4 || h < 4 || buf.length < w * h * 4) {
        if (cancelCb) cancelCb();
        return;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)buf);
    if (!cs || !prov) {
        if (prov) CGDataProviderRelease(prov);
        if (cs) CGColorSpaceRelease(cs);
        if (cancelCb) cancelCb();
        return;
    }
    CGImageRef cg = CGImageCreate(
        w, h, 8, 32, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
        prov, NULL, false, kCGRenderingIntentDefault
    );
    CGDataProviderRelease(prov);
    CGColorSpaceRelease(cs);

    if (!cg) {
        if (cancelCb) cancelCb();
        return;
    }
    NSBitmapImageRep *cleanRep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
    CGImageRelease(cg);
    if (!cleanRep) { // 判空：addRepresentation:nil 会抛异常
        if (cancelCb) cancelCb();
        return;
    }
    NSSize logSz = NSMakeSize((CGFloat)w / scale, (CGFloat)h / scale);
    cleanRep.size = logSz;
    NSImage *img = [[NSImage alloc] initWithSize:logSz];
    [img addRepresentation:cleanRep];
    if (cb) cb(img, NSMakeSize(w, h), action);
}

- (void)onFinishCopy:(id)sender { (void)sender; [self finishWithAction:@"copy"]; }
- (void)onFinishSave:(id)sender { (void)sender; [self finishWithAction:@"save"]; }
- (void)onFinishPin:(id)sender  { (void)sender; [self finishWithAction:@"pin"]; }

- (void)onCancelBtn:(id)sender {
    (void)sender;
    if (!_running) return;
    void (^cb)(void) = _onCancel;
    [self cleanupUI];
    if (cb) cb();
}

- (void)cancel {
    if (!_running) return;
    [self cleanupUI];
}

@end

// ── 截图总控单例 ──────────────────────────────────────────────────────────

@interface HaloScreenshotController : NSObject <HaloShotCanvasDelegate, NSSharingServiceDelegate>
+ (instancetype)shared;
- (void)startCapture;
- (void)cancelIfActive;
@end

@implementation HaloScreenshotController {
    BOOL _active;
    NSUInteger _captureGen;
    CFTimeInterval _lastStartTime;
    NSTimer *_captureWatchdog;
    NSScreen *_activeScreen;
    HaloShotWindow *_win;
    HaloShotCanvasView *_canvas;
    HaloScrollCaptureSession *_scrollSession;
    // 每次分享独立登记 {service, path}：单槽位会被第二次分享覆盖，
    // 先完成的回调会误删后一次的临时文件、先一次的又永远删不掉
    NSMutableArray<NSDictionary *> *_pendingShares;
}

+ (instancetype)shared {
    static HaloScreenshotController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HaloScreenshotController alloc] init];
    });
    return inst;
}

- (void)cancelIfActive {
    [_captureWatchdog invalidate];
    _captureWatchdog = nil;
    if (!_active && !_win && !_scrollSession) return;
    _active = NO;
    _captureGen++;
    [_scrollSession cancel];
    _scrollSession = nil;
    [_win orderOut:nil];
    _win = nil;
    _canvas = nil;
    _activeScreen = nil;
    [[NSCursor arrowCursor] set];
    halo_selection_bar_set_suppressed(false);
    halo_notch_shelf_set_suppressed(false);
}

- (NSScreen *)screenAtCursor {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) return s;
    }
    return [NSScreen mainScreen] ?: NSScreen.screens.firstObject;
}

- (CGDirectDisplayID)displayIDForScreen:(NSScreen *)screen {
    NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
    return num ? (CGDirectDisplayID)num.unsignedIntValue : CGMainDisplayID();
}

- (NSArray<NSDictionary *> *)visibleWindowInfosOnScreen:(NSScreen *)screen {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSScreen *primary = NSScreen.screens.firstObject;
    CGFloat primaryH = primary ? primary.frame.size.height : screen.frame.size.height;
    NSRect sf = screen.frame;

    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return out;

    static NSSet<NSString *> *ignoredBundleIDs = nil;
    static NSSet<NSString *> *ignoredOwners = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 跨语言无关：按 Bundle ID 彻底屏蔽程序坞/控制中心/通知中心/墙纸/窗口管理等系统透明全屏层
        ignoredBundleIDs = [NSSet setWithObjects:
            @"com.apple.dock",
            @"com.apple.controlcenter",
            @"com.apple.notificationcenterui",
            @"com.apple.systemuiserver",
            @"com.apple.WindowManager",
            @"com.apple.wallpaper.agent",
            @"com.apple.Spotlight",
            @"com.apple.MenuBarAgent",
            @"com.apple.loginwindow",
            @"com.apple.screencaptureui",
            @"com.apple.TextInputMenuAgent",
            nil];
        // 兜底屏蔽无 Bundle ID 的系统进程及中英文常见宿主名
        ignoredOwners = [NSSet setWithObjects:
            @"Window Server", @"Dock", @"程序坞", @"MenuBarAgent",
            @"ControlCenter", @"控制中心", @"Wallpaper", @"墙纸",
            @"NotificationCenter", @"通知中心", @"SystemUIServer",
            @"WindowManager", @"Spotlight", @"聚焦",
            nil];
    });

    NSArray *arr = (__bridge_transfer NSArray *)list;
    pid_t myPid = NSProcessInfo.processInfo.processIdentifier;
    NSMutableDictionary<NSNumber *, NSString *> *pidBundleCache = [NSMutableDictionary dictionary];

    for (NSDictionary *info in arr) {
        NSNumber *layer = info[(id)kCGWindowLayer];
        // 仅收录普通应用窗口 (0)、悬浮小窗 (3，如 Gemini 迷你对话) 与模态面板 (8)；
        // 严格排除程序坞 (20)、菜单栏 (24) 等系统级全屏覆盖层
        if (!layer || layer.integerValue < 0 || layer.integerValue > 10) continue;

        NSNumber *onScreen = info[(id)kCGWindowIsOnscreen];
        if (onScreen && !onScreen.boolValue) continue;

        NSNumber *pid = info[(id)kCGWindowOwnerPID];
        if (pid && pid.intValue == myPid) continue;

        NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
        if ([ignoredOwners containsObject:owner]) continue;

        NSString *bid = @"";
        if (pid) {
            bid = pidBundleCache[pid];
            if (!bid) {
                NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue];
                bid = app.bundleIdentifier ?: @"";
                pidBundleCache[pid] = bid;
            }
            if (bid.length > 0 && [ignoredBundleIDs containsObject:bid]) continue;
        }

        NSNumber *alpha = info[(id)kCGWindowAlpha];
        if (alpha && alpha.doubleValue < 0.05) continue;

        NSDictionary *bdict = info[(id)kCGWindowBounds];
        CGRect cgR = CGRectZero;
        if (!bdict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &cgR)) continue;
        if (cgR.size.width < 40.0 || cgR.size.height < 40.0) continue;

        // 跳过 Finder 桌面底层画布以及覆盖几乎整屏的透明悬浮辅助层，避免吞掉下方真实小窗
        BOOL coversAlmostFullScreen = (cgR.size.width >= sf.size.width * 0.96 && cgR.size.height >= sf.size.height * 0.96);
        NSString *winName = info[(id)kCGWindowName] ?: @"";
        if (coversAlmostFullScreen) {
            if ([bid isEqualToString:@"com.apple.finder"] && winName.length == 0) continue;
            if (layer.integerValue > 0) continue;
        }

        // CG 左上原点 → Cocoa 全局左下原点 → 当前屏幕局部坐标
        CGFloat cocoaY = primaryH - cgR.origin.y - cgR.size.height;
        NSRect globalR = NSMakeRect(cgR.origin.x, cocoaY, cgR.size.width, cgR.size.height);
        NSRect inter = NSIntersectionRect(globalR, sf);
        if (inter.size.width >= 40.0 && inter.size.height >= 40.0) {
            NSRect localR = NSMakeRect(inter.origin.x - sf.origin.x, inter.origin.y - sf.origin.y, inter.size.width, inter.size.height);
            [out addObject:@{@"rect": [NSValue valueWithRect:localR], @"title": owner}];
        }
    }
    return out;
}

- (void)startCapture {
    CFTimeInterval now = CACurrentMediaTime();
    if (_active) {
        // 400ms 内重复热键抖动绝不误取消，防止连发事件瞬间把截图关掉；
        // 但冻屏未落窗/滚动长截图期间再按热键必须能取消，否则 _win 为 nil 时快捷键被永久拒绝
        if ((now - _lastStartTime) < 0.40) {
            return;
        }
        [self cancelIfActive];
        return;
    }

    BOOL hasPerm = CGPreflightScreenCaptureAccess();
    NSString *startMsg = [NSString stringWithFormat:@"screenshot start: CGPreflightScreenCaptureAccess=%@", hasPerm ? @"YES" : @"NO"];
    halo_native_log(startMsg.UTF8String);

    NSScreen *screen = [self screenAtCursor];
    if (!screen) {
        halo_native_log("screenshot abort: no screen found");
        return;
    }

    _active = YES;
    _lastStartTime = now;
    _captureGen++;
    NSUInteger gen = _captureGen;
    halo_apple_translate_close();
    halo_selection_bar_set_suppressed(true);
    halo_notch_shelf_set_suppressed(true);

    CGDirectDisplayID targetDisplay = [self displayIDForScreen:screen];
    NSArray<NSDictionary *> *winInfos = [self visibleWindowInfosOnScreen:screen];

    // 看门狗：若 ScreenCaptureKit 偶发无回调超过 2.2s，自动降级 screencapture 绝不卡死 _active
    [_captureWatchdog invalidate];
    __weak HaloScreenshotController *weakSelf = self;
    _captureWatchdog = [NSTimer scheduledTimerWithTimeInterval:2.2 repeats:NO block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        HaloScreenshotController *strong = weakSelf;
        if (!strong || !strong->_active || strong->_captureGen != gen || strong->_win != nil) return;
        halo_native_log("ScreenCaptureKit timed out (2.2s), falling back to screencapture");
        [strong fallbackCaptureOnScreen:screen windowInfos:winInfos gen:gen];
    }];

    // 优先使用 macOS 14+ ScreenCaptureKit 内存直截（~30ms 无临时文件），失败自动降级 screencapture
    if (@available(macOS 14, *)) {
    } else {
        [self fallbackCaptureOnScreen:screen windowInfos:winInfos gen:gen];
        return;
    }
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable error) {
        // 回主线程再判代际：旧会话回调不能再发起截图/降级污染新会话
        dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_active || self->_captureGen != gen || self->_win != nil) return;
        if (error) {
            NSString *em = [NSString stringWithFormat:@"SCShareableContent error: domain=%@ code=%ld desc=%@", error.domain, (long)error.code, error.localizedDescription];
            halo_native_log(em.UTF8String);
        }
        SCDisplay *matched = nil;
        if (content && !error) {
            for (SCDisplay *d in content.displays) {
                if (d.displayID == targetDisplay) { matched = d; break; }
            }
            if (!matched) matched = content.displays.firstObject;
        }
        if (matched) {
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:matched excludingWindows:@[]];
            SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
            CGFloat scale = MAX(1.0, screen.backingScaleFactor);
            cfg.width = (size_t)llround(screen.frame.size.width * scale);
            cfg.height = (size_t)llround(screen.frame.size.height * scale);
            cfg.showsCursor = NO;
            [SCScreenshotManager captureImageWithFilter:filter
                                          configuration:cfg
                                      completionHandler:^(CGImageRef _Nullable cgImg, NSError * _Nullable capErr) {
                NSImage *img = (cgImg && !capErr)
                    ? [[NSImage alloc] initWithCGImage:cgImg size:screen.frame.size] : nil;
                NSString *em = img ? nil
                    : [NSString stringWithFormat:@"SCScreenshotManager error: %@", capErr.localizedDescription ?: @"nil image"];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!self->_active || self->_captureGen != gen || self->_win != nil) return;
                    if (img) {
                        [self presentOverlayWithImage:img onScreen:screen windowInfos:winInfos gen:gen];
                    } else {
                        halo_native_log(em.UTF8String);
                        [self fallbackCaptureOnScreen:screen windowInfos:winInfos gen:gen];
                    }
                });
            }];
        } else {
            [self fallbackCaptureOnScreen:screen windowInfos:winInfos gen:gen];
        }
        });
    }];
}

- (void)fallbackCaptureOnScreen:(NSScreen *)screen windowInfos:(NSArray<NSDictionary *> *)winInfos gen:(NSUInteger)gen {
    if (!_active || _captureGen != gen || _win != nil) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSUInteger idx = [[NSScreen screens] indexOfObject:screen];
        NSString *displayArg = [NSString stringWithFormat:@"%lu", (unsigned long)((idx == NSNotFound ? 0 : idx) + 1)];
        NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"halo_shot_%@.png", [[NSUUID UUID] UUIDString]]];

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
        task.arguments = @[@"-x", @"-D", displayArg, @"-t", @"png", tmpPath];
        NSPipe *errPipe = [NSPipe pipe];
        task.standardError = errPipe;
        NSError *err = nil;
        BOOL launched = [task launchAndReturnError:&err];
        // 必须先读管道再等退出：stderr 超过管道缓冲时子进程写阻塞、父进程等退出 = 死锁
        NSData *errData = launched ? [[errPipe fileHandleForReading] readDataToEndOfFile] : [NSData data];
        if (launched) [task waitUntilExit];
        NSString *errStr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] ?: @"";

        NSImage *img = (launched && task.terminationStatus == 0) ? [[NSImage alloc] initWithContentsOfFile:tmpPath] : nil;
        [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_active || self->_captureGen != gen || self->_win != nil) return;
            if (img) {
                img.size = screen.frame.size;
                [self presentOverlayWithImage:img onScreen:screen windowInfos:winInfos gen:gen];
            } else {
                NSString *em = [NSString stringWithFormat:@"screencapture fallback failed: launched=%d rc=%d err=%@ stderr=%@",
                    launched, launched ? task.terminationStatus : -1, err.localizedDescription ?: @"", errStr];
                halo_native_log(em.UTF8String);
                [self cancelIfActive];
                if (!CGPreflightScreenCaptureAccess()) {
                    CGRequestScreenCaptureAccess();
                }
                halo_native_notify("Halo 截图需要录屏权限", "重签后请到「系统设置 → Halo」点「修复录屏权限」，或在录屏列表重勾 Halo。");
            }
        });
    });
}

- (void)presentOverlayWithImage:(NSImage *)image onScreen:(NSScreen *)screen windowInfos:(NSArray<NSDictionary *> *)winInfos gen:(NSUInteger)gen {
    if (!_active || _captureGen != gen || _win != nil) return;
    [_captureWatchdog invalidate];
    _captureWatchdog = nil;

    NSRect frame = screen.frame;
    HaloShotWindow *w = [[HaloShotWindow alloc] initWithContentRect:frame
                                                          styleMask:NSWindowStyleMaskBorderless
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO];
    w.level = NSScreenSaverWindowLevel;
    w.opaque = YES;
    w.backgroundColor = [NSColor blackColor];
    w.hasShadow = NO;
    w.acceptsMouseMovedEvents = YES;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;

    HaloShotCanvasView *cv = [[HaloShotCanvasView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    cv.bgImage = image;
    cv.backingScale = MAX(1.0, screen.backingScaleFactor);
    cv.windowInfos = winInfos;
    cv.delegate = self;

    // 冻屏瞬间立即按当前鼠标位置高亮下方窗口（不用先晃鼠标才有反应）
    NSPoint mouseGlobal = [NSEvent mouseLocation];
    NSPoint mouseLocal = NSMakePoint(mouseGlobal.x - frame.origin.x, mouseGlobal.y - frame.origin.y);
    [cv updateHoverAtPoint:mouseLocal];

    w.contentView = cv;

    _activeScreen = screen;
    _win = w;
    _canvas = cv;

    [NSApp activateIgnoringOtherApps:YES];
    [w makeKeyAndOrderFront:nil];
    [w makeFirstResponder:cv];
    [[NSCursor crosshairCursor] set];
}

// ── 截图输出动作 ──────────────────────────────────────────────────────────

- (NSData *)pngDataFromImage:(NSImage *)image {
    for (NSImageRep *rep in image.representations) {
        if ([rep isKindOfClass:[NSBitmapImageRep class]]) {
            NSData *d = [(NSBitmapImageRep *)rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if (d.length > 0) return d;
        }
    }
    NSData *tiff = [image TIFFRepresentation];
    NSBitmapImageRep *fallback = tiff ? [NSBitmapImageRep imageRepWithData:tiff] : nil;
    if (!fallback) return nil;
    return [fallback representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

- (NSString *)writeTempPng:(NSData *)png subdir:(NSString *)subdir prefix:(NSString *)prefix {
    NSString *dir = [[NSHomeDirectory() stringByAppendingPathComponent:@".halo"] stringByAppendingPathComponent:subdir];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]; // 固定格式文件名不受用户 locale/历法影响
    df.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:6];
    NSString *name = [NSString stringWithFormat:@"%@_%@_%@.png", prefix, [df stringFromDate:[NSDate date]], uid];
    NSString *path = [dir stringByAppendingPathComponent:name];
    return [png writeToFile:path atomically:YES] ? path : nil;
}

- (void)shotCanvasDidCancel {
    [self cancelIfActive];
}

- (void)shotCanvasDidStartScrollCaptureWithLocalRect:(NSRect)localRect {
    NSScreen *screen = _activeScreen ?: [self screenAtCursor];
    [_win orderOut:nil];
    _win = nil;
    _canvas = nil;
    [[NSCursor arrowCursor] set];

    if (!screen) {
        [self cancelIfActive];
        return;
    }

    HaloScrollCaptureSession *session = [[HaloScrollCaptureSession alloc] init];
    _scrollSession = session;
    __weak typeof(self) weakSelf = self;
    __weak HaloScrollCaptureSession *weakSession = session;
    [session startOnScreen:screen
                 localRect:localRect
                  onFinish:^(NSImage *img, NSSize pxSize, NSString *action) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_scrollSession != weakSession) return; // 旧会话回调不许动新会话
        s->_scrollSession = nil;
        [s shotCanvasDidFinishWithImage:img pixelSize:pxSize action:action];
        if ([action isEqualToString:@"copy"]) {
            NSString *body = [NSString stringWithFormat:@"%ld × %ld 像素已写入剪贴板",
                (long)llround(pxSize.width), (long)llround(pxSize.height)];
            halo_native_notify("长截图已复制", body.UTF8String);
        }
    }
                  onCancel:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_scrollSession != weakSession) return;
        s->_scrollSession = nil;
        [s cancelIfActive];
    }];
}

- (void)shotCanvasDidFinishWithImage:(NSImage *)image pixelSize:(NSSize)pxSize action:(NSString *)action {
    NSData *png = [self pngDataFromImage:image];
    [self cancelIfActive];
    if (png.length == 0) return;

    if ([action isEqualToString:@"copy"]) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setData:png forType:NSPasteboardTypePNG];
        return;
    }

    if ([action isEqualToString:@"save"]) {
        NSString *desktop = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]; // 固定格式文件名不受用户 locale/历法影响
        df.dateFormat = @"yyyyMMdd_HHmmss";
        NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:6]; // 同一秒连存两张不互相覆盖
        NSString *path = [desktop stringByAppendingPathComponent:[NSString stringWithFormat:@"Halo截图_%@_%@.png", [df stringFromDate:[NSDate date]], uid]];
        if ([png writeToFile:path atomically:YES]) {
            halo_native_notify("已保存截图到桌面", path.lastPathComponent.UTF8String);
        }
        return;
    }

    if ([action isEqualToString:@"pin"]) {
        NSString *path = [self writeTempPng:png subdir:@"pins" prefix:@"shot"];
        if (path) {
            halo_native_pin_image_file(path.UTF8String, (uint32_t)llround(pxSize.width), (uint32_t)llround(pxSize.height));
        }
        return;
    }

    if ([action isEqualToString:@"translate"]) {
        NSString *path = [self writeTempPng:png subdir:@"tmp-ocr" prefix:@"tr"];
        if (!path) return;
        NSPoint mouse = [NSEvent mouseLocation];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char *raw = halo_ocr_recognize_file(path.UTF8String);
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            NSString *recognized = raw ? [[NSString stringWithUTF8String:raw] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
            if (raw) halo_ocr_free(raw);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (recognized.length > 0) {
                    halo_apple_translate_show(recognized.UTF8String, mouse.x, mouse.y);
                } else {
                    halo_native_notify("未识别到可翻译文字", "所选截图区域内没有清晰文本");
                }
            });
        });
        return;
    }

    if ([action isEqualToString:@"ocr"]) {
        NSString *path = [self writeTempPng:png subdir:@"tmp-ocr" prefix:@"ocr"];
        if (!path) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char *raw = halo_ocr_recognize_file(path.UTF8String);
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            NSString *recognized = raw ? [NSString stringWithUTF8String:raw] : nil;
            if (raw) halo_ocr_free(raw);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (recognized.length > 0) {
                    NSPasteboard *pb = [NSPasteboard generalPasteboard];
                    [pb clearContents];
                    [pb setString:recognized forType:NSPasteboardTypeString];
                    // 按组合字符边界截断，substringToIndex:40 可能切坏代理对/emoji 序列
                    NSString *preview = recognized;
                    if (recognized.length > 40) {
                        NSRange cut = [recognized rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 40)];
                        preview = [[recognized substringWithRange:cut] stringByAppendingString:@"…"];
                    }
                    halo_native_notify("已识别并复制文字", preview.UTF8String);
                } else {
                    halo_native_notify("未识别到文字", "所选区域内没有清晰文本");
                }
            });
        });
        return;
    }

    if ([action isEqualToString:@"ai"]) {
        NSString *path = [self writeTempPng:png subdir:@"pins" prefix:@"ai_shot"];
        if (path) {
            halo_ai_send_image_path(path.UTF8String, "请帮我解读这张截图里的内容：");
        }
        return;
    }

    if ([action isEqualToString:@"album"]) {
        NSString *path = [self writeTempPng:png subdir:@"notch-shelf/_incoming" prefix:@"Halo相簿"];
        if (path) {
            halo_share_to_album_file(path.UTF8String);
        }
        return;
    }

    if ([action isEqualToString:@"airdrop"]) {
        NSString *path = [self writeTempPng:png subdir:@"notch-shelf/_incoming" prefix:@"Halo截图"];
        if (!path) return;
        NSURL *url = [NSURL fileURLWithPath:path];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSApp activateIgnoringOtherApps:YES];
            NSSharingService *service = [NSSharingService sharingServiceNamed:NSSharingServiceNameSendViaAirDrop];
            if (service && [service canPerformWithItems:@[url]]) {
                service.delegate = self;
                if (!self->_pendingShares) self->_pendingShares = [NSMutableArray array];
                [self->_pendingShares addObject:@{@"service": service, @"path": path}];
                [service performWithItems:@[url]];
            } else {
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            }
        });
        return;
    }
}

// 只清理该 service 自己登记的临时文件，不误删其他在途分享的
- (void)cleanupShareFileForService:(NSSharingService *)service {
    for (NSDictionary *entry in [_pendingShares copy]) {
        if (entry[@"service"] == service) {
            [[NSFileManager defaultManager] removeItemAtPath:entry[@"path"] error:nil];
            [_pendingShares removeObject:entry];
        }
    }
}

- (void)sharingService:(NSSharingService *)sharingService didShareItems:(NSArray *)items {
    (void)items;
    [self cleanupShareFileForService:sharingService];
}

- (void)sharingService:(NSSharingService *)sharingService didFailToShareItems:(NSArray *)items error:(NSError *)error {
    (void)items; (void)error;
    [self cleanupShareFileForService:sharingService];
}

@end

// ── C ABI 门面 ───────────────────────────────────────────────────────────

void halo_screenshot_start(void) {
    dispatch_block_t work = ^{
        [[HaloScreenshotController shared] startCapture];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void halo_screenshot_cancel(void) {
    dispatch_block_t work = ^{
        [[HaloScreenshotController shared] cancelIfActive];
    };
    if ([NSThread isMainThread]) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

bool halo_screen_capture_granted(void) {
    return CGPreflightScreenCaptureAccess() ? true : false;
}

bool halo_request_screen_capture(void) {
    return CGRequestScreenCaptureAccess() ? true : false;
}
