// Halo 刘海文件暂存架 + 隔空投送（Notch Shelf & AirDrop）
//
// 交互灵感来自开源 MIT 项目 Lakr233/NotchDrop，原生 AppKit 实现，零外部依赖、零鼠标干扰：
// 1. 仅在物理刘海黑区（auxiliaryTopLeftArea / auxiliaryTopRightArea 之间）放置透明拖放热区，
//    绝不遮挡菜单栏左右两翼的原生点击；无刘海外接屏仅取顶部中央 6pt 窄边且只响应拖拽。
// 2. 拖文件/文件夹/图片到刘海 → 展开暗色灵动岛：左侧「隔空投送」直接调系统 AirDrop，
//    右侧「临时暂存架」支持多文件暂存（~/.halo/notch-shelf，默认保留 24 小时）与拖出到任意 App。
// 3. 点击物理刘海可随时展开/收起暂存架；拖窗分屏期间自动静默让位，两者互不冲突。

#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#include <stdbool.h>
#include <stdint.h>

extern void halo_native_pin_image_file(const char *path_utf8, uint32_t width, uint32_t height);
extern char *halo_ocr_recognize_file(const char *path_utf8);
extern void halo_ocr_free(char *ptr);
extern void halo_ai_send_image_path(const char *path_utf8, const char *prompt_utf8);
extern bool halo_apple_translate_show(const char *text_utf8, double x, double y);
extern void halo_native_notify(const char *title_utf8, const char *body_utf8);

static const CGFloat kShelfWidth        = 528.0;
static const CGFloat kShelfBodyHeight   = 104.0;
static const CGFloat kDefaultNotchW     = 180.0;
static const CGFloat kDefaultNotchH     = 32.0;
static const NSTimeInterval kKeepSecs   = 24.0 * 3600.0;

// ── 工具：物理刘海几何 ────────────────────────────────────────────────────

typedef struct {
    NSRect  notchRect;        // Cocoa 屏幕坐标
    BOOL    hasHardwareNotch;
} HaloNotchGeometry;

static HaloNotchGeometry HaloComputeNotchGeometry(NSScreen *screen) {
    HaloNotchGeometry g;
    g.hasHardwareNotch = NO;
    if (!screen) {
        g.notchRect = NSZeroRect;
        return g;
    }

    NSRect sf = screen.frame;
    if ([screen respondsToSelector:@selector(auxiliaryTopLeftArea)] &&
        [screen respondsToSelector:@selector(auxiliaryTopRightArea)]) {
        NSValue *lv = [screen valueForKey:@"auxiliaryTopLeftArea"];
        NSValue *rv = [screen valueForKey:@"auxiliaryTopRightArea"];
        if ([lv isKindOfClass:[NSValue class]] && [rv isKindOfClass:[NSValue class]]) {
            NSRect auxLeft = lv.rectValue;
            NSRect auxRight = rv.rectValue;
            if (!NSIsEmptyRect(auxLeft) && !NSIsEmptyRect(auxRight) && NSMinX(auxRight) > NSMaxX(auxLeft)) {
                CGFloat x = NSMaxX(auxLeft);
                CGFloat w = NSMinX(auxRight) - x;
                CGFloat y = auxLeft.origin.y;
                CGFloat h = auxLeft.size.height;
                g.notchRect = NSMakeRect(x, y, w, h);
                g.hasHardwareNotch = YES;
                return g;
            }
        }
    }

    // 无刘海外接屏：顶部中央 6pt 窄条（仅接拖放，不拦菜单栏点击）
    CGFloat w = kDefaultNotchW;
    CGFloat h = 6.0;
    g.notchRect = NSMakeRect(round(NSMidX(sf) - w * 0.5), NSMaxY(sf) - h, w, h);
    g.hasHardwareNotch = NO;
    return g;
}

static NSScreen *HaloPreferredNotchScreen(void) {
    // 优先选带物理刘海的内置屏，其次光标所在屏，再退回主屏
    for (NSScreen *s in [NSScreen screens]) {
        HaloNotchGeometry g = HaloComputeNotchGeometry(s);
        if (g.hasHardwareNotch) return s;
    }
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) return s;
    }
    return [NSScreen mainScreen] ?: NSScreen.screens.firstObject;
}

static NSString *HaloShelfRootDir(void) {
    return [[NSHomeDirectory() stringByAppendingPathComponent:@".halo/notch-shelf"] stringByStandardizingPath];
}

static NSString *HaloShelfIncomingDir(void) {
    return [[HaloShelfRootDir() stringByAppendingPathComponent:@"_incoming"] stringByStandardizingPath];
}

/// 严格校验 `itemDir` 是 `~/.halo/notch-shelf/<uuid>` 的直接子目录（且不是 `_incoming`），
/// 防止 `index.json` 损坏或被篡改时递归删除外部用户目录。
static BOOL HaloIsSafeShelfItemDir(NSString *itemDir) {
    if (itemDir.length == 0) return NO;
    NSString *stdDir = [itemDir stringByStandardizingPath];
    NSString *root = HaloShelfRootDir();
    NSString *parent = [stdDir stringByDeletingLastPathComponent];
    if (![parent isEqualToString:root]) return NO;
    NSString *name = stdDir.lastPathComponent;
    if (name.length == 0 || [name isEqualToString:@"."] || [name isEqualToString:@".."] || [name isEqualToString:@"_incoming"]) {
        return NO;
    }
    return YES;
}

static BOOL HaloIsPathStrictlyUnderDir(NSString *path, NSString *dir) {
    if (path.length == 0 || dir.length == 0) return NO;
    NSString *stdPath = [path stringByStandardizingPath];
    NSString *stdDir = [dir stringByStandardizingPath];
    NSString *prefix = [stdDir hasSuffix:@"/"] ? stdDir : [stdDir stringByAppendingString:@"/"];
    return [stdPath hasPrefix:prefix];
}

static NSString *HaloShelfIndexPath(void) {
    return [HaloShelfRootDir() stringByAppendingPathComponent:@"index.json"];
}

static NSString *HaloRecentMediaBridgePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".halo/recent-media.json"];
}

static BOOL HaloPathIsImage(NSString *path) {
    if (path.length == 0) return NO;
    NSString *ext = path.pathExtension.lowercaseString;
    static NSSet *imgExts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        imgExts = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"webp", @"gif", @"heic", @"tiff", @"bmp", nil];
    });
    return [imgExts containsObject:ext];
}

// ── 数据模型：暂存项 / 最近剪贴联动项 ─────────────────────────────────────

@interface HaloShelfItem : NSObject
@property (nonatomic, copy) NSString *itemId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) NSTimeInterval addedAt;
@property (nonatomic, strong) NSImage *thumbnail;
@property (nonatomic, assign) BOOL isClipboardRecent;
@property (nonatomic, assign) BOOL isImage;
@property (nonatomic, assign) uint32_t pixelWidth;
@property (nonatomic, assign) uint32_t pixelHeight;
@end

@implementation HaloShelfItem
- (NSURL *)fileURL {
    return [NSURL fileURLWithPath:self.path];
}
@end

static NSImage *HaloGenerateThumbnail(NSString *path) {
    if (path.length == 0) return nil;
    // lockFocus / NSWorkspace iconForFile 不是线程安全的，后台队列调用时切回主线程生成
    if (![NSThread isMainThread]) {
        __block NSImage *result = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = HaloGenerateThumbnail(path);
        });
        return result;
    }
    @autoreleasepool {
        if (HaloPathIsImage(path)) {
            NSURL *url = [NSURL fileURLWithPath:path];
            NSDictionary *srcOpts = @{ (__bridge id)kCGImageSourceShouldCache: @NO };
            CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
            if (src) {
                // 使用 ImageIO 直接解码 96px 缩略图，避免把 3K 截图整张解进内存（峰值内存下降 99%）
                NSDictionary *thumbOpts = @{
                    (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                    (__bridge id)kCGImageSourceShouldCacheImmediately: @NO,
                    (__bridge id)kCGImageSourceShouldCache: @NO,
                    (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @96,
                };
                CGImageRef cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)thumbOpts);
                CFRelease(src);
                if (cgThumb) {
                    CGFloat iw = (CGFloat)CGImageGetWidth(cgThumb);
                    CGFloat ih = (CGFloat)CGImageGetHeight(cgThumb);
                    NSImage *img = [[NSImage alloc] initWithCGImage:cgThumb size:NSMakeSize(iw, ih)];
                    CGImageRelease(cgThumb);
                    if (iw > 0 && ih > 0) {
                        CGFloat target = 42.0;
                        NSImage *thumb = [[NSImage alloc] initWithSize:NSMakeSize(target, target)];
                        [thumb lockFocus];
                        [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationHigh];
                        NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, 0, target, target) xRadius:7.0 yRadius:7.0];
                        [clip addClip];
                        CGFloat scale = MAX(target / iw, target / ih);
                        CGFloat dw = iw * scale;
                        CGFloat dh = ih * scale;
                        [img drawInRect:NSMakeRect((target - dw) * 0.5, (target - dh) * 0.5, dw, dh)
                               fromRect:NSZeroRect
                              operation:NSCompositingOperationSourceOver
                               fraction:1.0];
                        [thumb unlockFocus];
                        return thumb;
                    }
                }
            }
        }
        // iconForFile 可能返回共享缓存图，copy 后再改尺寸，避免污染全局图标
        NSImage *icon = [[[NSWorkspace sharedWorkspace] iconForFile:path] copy];
        icon.size = NSMakeSize(42.0, 42.0);
        return icon;
    }
}

static NSArray<NSURL *> *HaloExtractFileURLsFromPasteboard(NSPasteboard *pb) {
    if (!pb) return @[];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];

    // 1. 标准文件 URL（Finder / 桌面 / 多数 App 拖拽）
    NSDictionary *opts = @{ NSPasteboardURLReadingFileURLsOnlyKey: @YES };
    NSArray *read = [pb readObjectsForClasses:@[[NSURL class]] options:opts];
    for (id obj in read) {
        if ([obj isKindOfClass:[NSURL class]]) {
            NSURL *u = (NSURL *)obj;
            if (u.isFileURL && u.path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:u.path]) {
                [urls addObject:u];
            }
        }
    }
    if (urls.count > 0) return urls;

    // 2. 拖拽的是内存图片（如网页图片/截图预览）→ 落盘成临时 PNG 再交给暂存/AirDrop
    NSData *imgData = [pb dataForType:NSPasteboardTypePNG];
    if (!imgData) {
        NSData *tiff = [pb dataForType:NSPasteboardTypeTIFF];
        if (tiff) {
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
            imgData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
    }
    if (imgData.length > 0) {
        NSString *stagingDir = [HaloShelfRootDir() stringByAppendingPathComponent:@"_incoming"];
        [[NSFileManager defaultManager] createDirectoryAtPath:stagingDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HHmmss";
        NSString *name = [NSString stringWithFormat:@"图片_%@_%@.png",
                          [df stringFromDate:[NSDate date]], [[NSUUID UUID] UUIDString]];
        NSString *dest = [stagingDir stringByAppendingPathComponent:name];
        if ([imgData writeToFile:dest atomically:YES]) {
            [urls addObject:[NSURL fileURLWithPath:dest]];
        }
    }
    return urls;
}

// ── 前向声明控制器 ────────────────────────────────────────────────────────

@class HaloNotchShelfController;

@protocol HaloNotchShelfHostDelegate <NSObject>
- (void)shelfDidReceiveDragEnterOnHotspot;
- (void)shelfDidExitHotspotDrag;
- (void)shelfDidToggleByClick;
- (void)shelfDidDropURLsToTray:(NSArray<NSURL *> *)urls;
- (void)shelfDidDropURLsToAirDrop:(NSArray<NSURL *> *)urls;
- (void)shelfDidClickAirDrop;
- (void)shelfDidClickClearAll;
- (void)shelfDidClickClose;
- (void)shelfDidRemoveItemId:(NSString *)itemId;
- (void)shelfDidAirDropItem:(HaloShelfItem *)item;
- (void)shelfDidShareToAlbumItem:(HaloShelfItem *)item;
- (void)shelfDidPinItem:(HaloShelfItem *)item;
- (void)shelfDidOcrItem:(HaloShelfItem *)item;
- (void)shelfDidTranslateItem:(HaloShelfItem *)item;
- (void)shelfDidAskGeminiItem:(HaloShelfItem *)item;
- (void)shelfDidSelectTab:(NSInteger)tabIndex;
- (void)shelfDidClickContinuityCameraFromView:(NSView *)anchorView;
- (void)shelfDidReceiveContinuityFile:(NSString *)path isImage:(BOOL)isImage;
- (void)shelfDidBeginDraggingOut;
- (void)shelfDidEndDraggingOut;
- (void)shelfDidKeepAliveDrag;
@end

// ── 1. 物理刘海热区视图（全透明但接收拖拽与点击） ─────────────────────────

@interface HaloNotchHotspotView : NSView <NSDraggingDestination>
@property (nonatomic, weak) id<HaloNotchShelfHostDelegate> delegate;
@property (nonatomic, assign) BOOL clickEnabled;
@end

@implementation HaloNotchHotspotView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self registerForDraggedTypes:@[
            NSPasteboardTypeFileURL,
            NSPasteboardTypePNG,
            NSPasteboardTypeTIFF,
        ]];
    }
    return self;
}

- (void)drawRect:(NSRect)dirtyRect {
    // 0.002 透明黑保证 AppKit 路由拖拽命中，视觉上完全隐身于硬件刘海中
    [[NSColor colorWithWhite:0.0 alpha:0.002] setFill];
    NSRectFill(dirtyRect);
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    if (self.clickEnabled) {
        [self.delegate shelfDidToggleByClick];
    }
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    [self.delegate shelfDidReceiveDragEnterOnHotspot];
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    [self.delegate shelfDidKeepAliveDrag];
    return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    [self.delegate shelfDidExitHotspotDrag];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSArray<NSURL *> *urls = HaloExtractFileURLsFromPasteboard([sender draggingPasteboard]);
    if (urls.count == 0) return NO;
    [self.delegate shelfDidDropURLsToTray:urls];
    return YES;
}

@end

// ── 2. 左侧「隔空投送」拖放卡片 ──────────────────────────────────────────

@interface HaloAirDropCardView : NSView <NSDraggingDestination>
@property (nonatomic, weak) id<HaloNotchShelfHostDelegate> delegate;
@property (nonatomic, assign) BOOL targeted;
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) NSInteger stagedCount;
@property (nonatomic, assign) NSInteger activeTab; // 0=暂存架, 1=最近剪贴
@end

@implementation HaloAirDropCardView {
    NSTrackingArea *_track;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self registerForDraggedTypes:@[
            NSPasteboardTypeFileURL,
            NSPasteboardTypePNG,
            NSPasteboardTypeTIFF,
        ]];
    }
    return self;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                                            owner:self
                                         userInfo:nil];
    [self addTrackingArea:_track];
}

- (void)mouseEntered:(NSEvent *)event {
    _hovered = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseExited:(NSEvent *)event {
    _hovered = NO;
    [self setNeedsDisplay:YES];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    [self.delegate shelfDidClickAirDrop];
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    _targeted = YES;
    [self.delegate shelfDidKeepAliveDrag];
    [self setNeedsDisplay:YES];
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    [self.delegate shelfDidKeepAliveDrag];
    return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    _targeted = NO;
    [self setNeedsDisplay:YES];
    [self.delegate shelfDidExitHotspotDrag];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    _targeted = NO;
    [self setNeedsDisplay:YES];
    NSArray<NSURL *> *urls = HaloExtractFileURLsFromPasteboard([sender draggingPasteboard]);
    if (urls.count == 0) return NO;
    [self.delegate shelfDidDropURLsToAirDrop:urls];
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect box = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:box xRadius:13.0 yRadius:13.0];

    NSColor *bg = _targeted
        ? [NSColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:0.42]
        : (_hovered
            ? [NSColor colorWithRed:0.08 green:0.46 blue:0.96 alpha:0.24]
            : [NSColor colorWithRed:0.07 green:0.38 blue:0.86 alpha:0.15]);
    NSColor *border = _targeted
        ? [NSColor colorWithRed:0.28 green:0.68 blue:1.0 alpha:0.95]
        : [NSColor colorWithRed:0.35 green:0.68 blue:1.0 alpha:0.32];

    [bg setFill];
    [path fill];
    [border setStroke];
    path.lineWidth = _targeted ? 1.5 : 0.85;
    [path stroke];

    // SF Symbol 图标（隔空投送/纸飞机）
    NSImage *sym = [NSImage imageWithSystemSymbolName:@"paperplane.fill" accessibilityDescription:@"隔空投送"];
    if (sym) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:20.0 weight:NSFontWeightMedium];
        NSImage *configured = [sym imageWithSymbolConfiguration:cfg] ?: sym;
        NSImage *tinted = [configured copy];
        [tinted lockFocus];
        [(_targeted ? [NSColor whiteColor] : [NSColor colorWithRed:0.45 green:0.78 blue:1.0 alpha:1.0]) set];
        NSRectFillUsingOperation(NSMakeRect(0, 0, tinted.size.width, tinted.size.height), NSCompositingOperationSourceAtop);
        [tinted unlockFocus];
        CGFloat ix = round((self.bounds.size.width - tinted.size.width) * 0.5);
        CGFloat iy = round(self.bounds.size.height * 0.5 + 4.0);
        [tinted drawAtPoint:NSMakePoint(ix, iy) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    }

    NSString *title = @"隔空投送";
    NSDictionary *titleAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.94],
    };
    NSSize tsz = [title sizeWithAttributes:titleAttrs];
    [title drawAtPoint:NSMakePoint(round((self.bounds.size.width - tsz.width) * 0.5), 24.0) withAttributes:titleAttrs];

    NSString *sub = _targeted
        ? @"松手立即发送"
        : (_activeTab == 1
            ? (_stagedCount > 0 ? @"点击发最近图" : @"拖入或点选")
            : (_stagedCount > 0 ? @"点击发暂存" : @"拖入或点选"));
    NSDictionary *subAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.55],
    };
    NSSize ssz = [sub sizeWithAttributes:subAttrs];
    [sub drawAtPoint:NSMakePoint(round((self.bounds.size.width - ssz.width) * 0.5), 10.0) withAttributes:subAttrs];
}

@end

// ── 3. 单个已暂存文件卡片（支持拖出到任意 App + 双击打开 + 悬停删 + 右键） ─

@interface HaloShelfItemView : NSView <NSDraggingSource>
@property (nonatomic, strong) HaloShelfItem *item;
@property (nonatomic, weak) id<HaloNotchShelfHostDelegate> delegate;
@end

@implementation HaloShelfItemView {
    NSTrackingArea *_track;
    BOOL _hovered;
    BOOL _closeHovered;
    NSPoint _downPt;
    BOOL _didDrag;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways
                                            owner:self
                                         userInfo:nil];
    [self addTrackingArea:_track];
}

- (NSRect)closeBadgeRect {
    return NSMakeRect(self.bounds.size.width - 17.0, self.bounds.size.height - 17.0, 15.0, 15.0);
}

- (void)mouseEntered:(NSEvent *)event {
    _hovered = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    BOOL ch = NSPointInRect(p, [self closeBadgeRect]);
    if (ch != _closeHovered) {
        _closeHovered = ch;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *)event {
    _hovered = NO;
    _closeHovered = NO;
    [self setNeedsDisplay:YES];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    _downPt = [self convertPoint:event.locationInWindow fromView:nil];
    _didDrag = NO;

    if (!self.item.isClipboardRecent && NSPointInRect(_downPt, [self closeBadgeRect])) {
        [self.delegate shelfDidRemoveItemId:self.item.itemId];
        return;
    }
    if (event.clickCount == 2 && self.item.path.length > 0) {
        if (self.item.isImage) {
            [self.delegate shelfDidPinItem:self.item];
        } else {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.item.path]];
            [self.delegate shelfDidClickClose];
        }
        return;
    }
}

- (void)mouseDragged:(NSEvent *)event {
    if (_didDrag || !self.item || self.item.path.length == 0) return;
    NSPoint cur = [self convertPoint:event.locationInWindow fromView:nil];
    if (hypot(cur.x - _downPt.x, cur.y - _downPt.y) < 4.0) return;
    if (![[NSFileManager defaultManager] fileExistsAtPath:self.item.path]) return;

    _didDrag = YES;
    NSURL *url = [NSURL fileURLWithPath:self.item.path];
    NSDraggingItem *dragItem = [[NSDraggingItem alloc] initWithPasteboardWriter:url];
    NSImage *dragImg = self.item.thumbnail ?: [[NSWorkspace sharedWorkspace] iconForFile:self.item.path];
    [dragItem setDraggingFrame:NSMakeRect(12.0, 22.0, 42.0, 42.0) contents:dragImg];

    [self.delegate shelfDidBeginDraggingOut];
    [self beginDraggingSessionWithItems:@[dragItem] event:event source:self];
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return (context == NSDraggingContextOutsideApplication) ? (NSDragOperationCopy | NSDragOperationLink) : NSDragOperationCopy;
}

- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)screenPoint operation:(NSDragOperation)operation {
    [self.delegate shelfDidEndDraggingOut];
}

- (void)rightMouseDown:(NSEvent *)event {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *airdrop = [[NSMenuItem alloc] initWithTitle:@"隔空投送" action:@selector(ctxAirDrop:) keyEquivalent:@""];
    airdrop.target = self;
    [menu addItem:airdrop];

    if (self.item.isImage) {
        NSMenuItem *albumItem = [[NSMenuItem alloc] initWithTitle:@"发送到共享相簿" action:@selector(ctxShareAlbum:) keyEquivalent:@""];
        albumItem.target = self;
        [menu addItem:albumItem];

        NSMenuItem *pinItem = [[NSMenuItem alloc] initWithTitle:@"钉到屏幕" action:@selector(ctxPin:) keyEquivalent:@""];
        pinItem.target = self;
        [menu addItem:pinItem];

        NSMenuItem *ocrItem = [[NSMenuItem alloc] initWithTitle:@"识别文字 (OCR)" action:@selector(ctxOcr:) keyEquivalent:@""];
        ocrItem.target = self;
        [menu addItem:ocrItem];

        NSMenuItem *trItem = [[NSMenuItem alloc] initWithTitle:@"苹果翻译图中文字" action:@selector(ctxTranslate:) keyEquivalent:@""];
        trItem.target = self;
        [menu addItem:trItem];

        NSMenuItem *aiItem = [[NSMenuItem alloc] initWithTitle:@"问 Gemini / AI" action:@selector(ctxAskGemini:) keyEquivalent:@""];
        aiItem.target = self;
        [menu addItem:aiItem];

        [menu addItem:[NSMenuItem separatorItem]];
    }

    NSMenuItem *reveal = [[NSMenuItem alloc] initWithTitle:@"在访达中显示" action:@selector(ctxReveal:) keyEquivalent:@""];
    reveal.target = self;
    [menu addItem:reveal];

    NSMenuItem *copyPath = [[NSMenuItem alloc] initWithTitle:@"复制路径" action:@selector(ctxCopyPath:) keyEquivalent:@""];
    copyPath.target = self;
    [menu addItem:copyPath];

    if (!self.item.isClipboardRecent) {
        [menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *remove = [[NSMenuItem alloc] initWithTitle:@"移除" action:@selector(ctxRemove:) keyEquivalent:@""];
        remove.target = self;
        [menu addItem:remove];
    }

    [NSMenu popUpContextMenu:menu withEvent:event forView:self];
}

- (void)ctxAirDrop:(id)sender {
    (void)sender;
    if (self.item) [self.delegate shelfDidAirDropItem:self.item];
}

- (void)ctxShareAlbum:(id)sender {
    (void)sender;
    if (self.item) [self.delegate shelfDidShareToAlbumItem:self.item];
}

- (void)ctxPin:(id)sender {
    (void)sender;
    if (self.item) [self.delegate shelfDidPinItem:self.item];
}

- (void)ctxOcr:(id)sender {
    (void)sender;
    if (self.item) [self.delegate shelfDidOcrItem:self.item];
}

- (void)ctxTranslate:(id)sender {
    (void)sender;
    if (self.item) [self.delegate shelfDidTranslateItem:self.item];
}

- (void)ctxAskGemini:(id)sender {
    (void)sender;
    if (self.item) [self.delegate shelfDidAskGeminiItem:self.item];
}

- (void)ctxReveal:(id)sender {
    if (self.item.path.length > 0) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:self.item.path]]];
        [self.delegate shelfDidClickClose];
    }
}

- (void)ctxCopyPath:(id)sender {
    if (self.item.path.length > 0) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:self.item.path forType:NSPasteboardTypeString];
    }
}

- (void)ctxRemove:(id)sender {
    if (self.item) [self.delegate shelfDidRemoveItemId:self.item.itemId];
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect box = NSInsetRect(self.bounds, 1.0, 1.0);
    if (_hovered) {
        NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:box xRadius:10.0 yRadius:10.0];
        [[NSColor colorWithWhite:1.0 alpha:0.10] setFill];
        [bg fill];
    }

    NSImage *thumb = self.item.thumbnail;
    if (thumb) {
        CGFloat sz = 42.0;
        CGFloat ix = round((self.bounds.size.width - sz) * 0.5);
        CGFloat iy = self.bounds.size.height - sz - 8.0;
        [thumb drawInRect:NSMakeRect(ix, iy, sz, sz) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    }

    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:10.0 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.86],
        NSParagraphStyleAttributeName: ps,
    };
    NSRect labelRect = NSMakeRect(3.0, 5.0, self.bounds.size.width - 6.0, 15.0);
    [self.item.name drawInRect:labelRect withAttributes:attrs];

    if (_hovered && !self.item.isClipboardRecent) {
        NSRect cr = [self closeBadgeRect];
        NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:cr];
        [(_closeHovered ? [NSColor colorWithRed:0.95 green:0.26 blue:0.24 alpha:0.95] : [NSColor colorWithWhite:0.25 alpha:0.92]) setFill];
        [circle fill];
        NSDictionary *xAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:9.5 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: [NSColor whiteColor],
        };
        NSString *xStr = @"×";
        NSSize xsz = [xStr sizeWithAttributes:xAttrs];
        [xStr drawAtPoint:NSMakePoint(NSMidX(cr) - xsz.width * 0.5, NSMidY(cr) - xsz.height * 0.5 + 0.5) withAttributes:xAttrs];
    }
}

@end

// ── 4. 右侧「暂存架」区域（接文件拖入 + 横向卡片流） ──────────────────────

@interface HaloTrayDropAreaView : NSView <NSDraggingDestination>
@property (nonatomic, weak) id<HaloNotchShelfHostDelegate> delegate;
@property (nonatomic, assign) BOOL targeted;
@property (nonatomic, assign) NSInteger activeTab; // 0=暂存架, 1=最近剪贴
- (void)reloadItems:(NSArray<HaloShelfItem *> *)items;
@end

@implementation HaloTrayDropAreaView {
    NSScrollView *_scroll;
    NSView *_docView;
    NSInteger _count;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self registerForDraggedTypes:@[
            NSPasteboardTypeFileURL,
            NSPasteboardTypePNG,
            NSPasteboardTypeTIFF,
        ]];

        _scroll = [[NSScrollView alloc] initWithFrame:NSInsetRect(self.bounds, 6.0, 4.0)];
        _scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _scroll.drawsBackground = NO;
        _scroll.hasHorizontalScroller = NO;
        _scroll.hasVerticalScroller = NO;
        _scroll.borderType = NSNoBorder;
        _scroll.hidden = YES;

        _docView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, _scroll.bounds.size.width, _scroll.bounds.size.height)];
        _scroll.documentView = _docView;
        [self addSubview:_scroll];
    }
    return self;
}

- (void)reloadItems:(NSArray<HaloShelfItem *> *)items {
    _count = (NSInteger)items.count;
    for (NSView *sub in [_docView.subviews copy]) {
        [sub removeFromSuperview];
    }

    if (_count == 0) {
        _scroll.hidden = YES;
        [self setNeedsDisplay:YES];
        return;
    }

    _scroll.hidden = NO;
    CGFloat itemW = 68.0;
    CGFloat itemH = 74.0;
    CGFloat gap = 4.0;
    CGFloat y = round((_scroll.bounds.size.height - itemH) * 0.5);
    CGFloat x = 2.0;

    for (HaloShelfItem *it in items) {
        HaloShelfItemView *v = [[HaloShelfItemView alloc] initWithFrame:NSMakeRect(x, y, itemW, itemH)];
        v.item = it;
        v.delegate = self.delegate;
        v.toolTip = it.isImage
            ? [NSString stringWithFormat:@"%@\n拖出到任意应用 · 双击钉到屏幕 · 右键提字/翻译/问 AI", it.name]
            : [NSString stringWithFormat:@"%@\n拖出到任意应用 · 双击打开 · 右键更多", it.name];
        [_docView addSubview:v];
        x += itemW + gap;
    }

    CGFloat contentW = MAX(_scroll.bounds.size.width, x + 2.0);
    _docView.frame = NSMakeRect(0, 0, contentW, _scroll.bounds.size.height);
    [self setNeedsDisplay:YES];
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return NSDragOperationNone;
    _targeted = YES;
    [self.delegate shelfDidKeepAliveDrag];
    [self setNeedsDisplay:YES];
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return NSDragOperationNone;
    [self.delegate shelfDidKeepAliveDrag];
    return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return;
    _targeted = NO;
    [self setNeedsDisplay:YES];
    [self.delegate shelfDidExitHotspotDrag];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return NO;
    _targeted = NO;
    [self setNeedsDisplay:YES];
    NSArray<NSURL *> *urls = HaloExtractFileURLsFromPasteboard([sender draggingPasteboard]);
    if (urls.count == 0) return NO;
    [self.delegate shelfDidDropURLsToTray:urls];
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect box = NSInsetRect(self.bounds, 1.0, 1.0);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:box xRadius:13.0 yRadius:13.0];

    NSColor *bg = _targeted
        ? [NSColor colorWithRed:0.12 green:0.52 blue:1.0 alpha:0.16]
        : [NSColor colorWithWhite:1.0 alpha:0.05];
    [bg setFill];
    [path fill];

    if (_count == 0 || _targeted) {
        NSColor *stroke = _targeted
            ? [NSColor colorWithRed:0.32 green:0.70 blue:1.0 alpha:0.92]
            : [NSColor colorWithWhite:1.0 alpha:0.20];
        [stroke setStroke];
        path.lineWidth = _targeted ? 1.5 : 1.0;
        if (!_targeted) {
            CGFloat dash[2] = {5.0, 4.0};
            [path setLineDash:dash count:2 phase:0.0];
        }
        [path stroke];
    } else {
        [[NSColor colorWithWhite:1.0 alpha:0.10] setStroke];
        path.lineWidth = 0.75;
        [path stroke];
    }

    if (_count == 0) {
        NSImage *sym = [NSImage imageWithSystemSymbolName:@"tray.and.arrow.down.fill" accessibilityDescription:@"暂存架"];
        if (sym) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:18.0 weight:NSFontWeightMedium];
            NSImage *configured = [sym imageWithSymbolConfiguration:cfg] ?: sym;
            NSImage *tinted = [configured copy];
            [tinted lockFocus];
            [[NSColor colorWithWhite:1.0 alpha:(_targeted ? 0.95 : 0.65)] set];
            NSRectFillUsingOperation(NSMakeRect(0, 0, tinted.size.width, tinted.size.height), NSCompositingOperationSourceAtop);
            [tinted unlockFocus];
            CGFloat ix = round((self.bounds.size.width - tinted.size.width) * 0.5);
            [tinted drawAtPoint:NSMakePoint(ix, 50.0) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        }

        NSString *t = _targeted
            ? @"松手存入刘海暂存架"
            : (_activeTab == 1 ? @"最近暂无截图或文件剪贴" : @"拖文件到这里暂存");
        NSDictionary *ta = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.86],
        };
        NSSize tsz = [t sizeWithAttributes:ta];
        [t drawAtPoint:NSMakePoint(round((self.bounds.size.width - tsz.width) * 0.5), 27.0) withAttributes:ta];

        NSString *s = (_activeTab == 1)
            ? @"截图或复制图片/文件后自动打通，不占双份空间"
            : @"拖出到任意应用 · 自动保留 24 小时";
        NSDictionary *sa = @{
            NSFontAttributeName: [NSFont systemFontOfSize:10.0 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.46],
        };
        NSSize ssz = [s sizeWithAttributes:sa];
        [s drawAtPoint:NSMakePoint(round((self.bounds.size.width - ssz.width) * 0.5), 11.0) withAttributes:sa];
    }
}

@end

// ── 5. 刘海主壳视图（顶边与硬件刘海无缝融合 + 两侧工具栏 + AirDrop + 暂存架） ─

@interface HaloNotchShellView : NSView <NSDraggingDestination, NSServicesMenuRequestor>
@property (nonatomic, weak) id<HaloNotchShelfHostDelegate> delegate;
@property (nonatomic, strong, readonly) HaloAirDropCardView *airDropCard;
@property (nonatomic, strong, readonly) HaloTrayDropAreaView *trayArea;
- (void)configureWithNotchHeight:(CGFloat)notchH
                       activeTab:(NSInteger)activeTab
                     stagedCount:(NSUInteger)stagedCount
                     recentCount:(NSUInteger)recentCount
                           items:(NSArray<HaloShelfItem *> *)items;
@end

@implementation HaloNotchShellView {
    CGFloat _notchH;
    NSButton *_tabStagedBtn;
    NSButton *_tabRecentBtn;
    NSButton *_cameraBtn;
    NSButton *_clearBtn;
    NSButton *_closeBtn;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _notchH = kDefaultNotchH;
        self.wantsLayer = YES;
        [self registerForDraggedTypes:@[
            NSPasteboardTypeFileURL,
            NSPasteboardTypePNG,
            NSPasteboardTypeTIFF,
        ]];

        _tabStagedBtn = [self makeTabButton:@"暂存" action:@selector(onTabStaged:)];
        [self addSubview:_tabStagedBtn];

        _tabRecentBtn = [self makeTabButton:@"最近剪贴" action:@selector(onTabRecent:)];
        [self addSubview:_tabRecentBtn];

        _cameraBtn = [self makeContinuityButton];
        [self addSubview:_cameraBtn];

        _clearBtn = [self makeHeaderButton:@"清空" action:@selector(onClear:)];
        [self addSubview:_clearBtn];

        _closeBtn = [self makeHeaderButton:@"收起" action:@selector(onClose:)];
        [self addSubview:_closeBtn];

        _airDropCard = [[HaloAirDropCardView alloc] initWithFrame:NSZeroRect];
        [self addSubview:_airDropCard];

        _trayArea = [[HaloTrayDropAreaView alloc] initWithFrame:NSZeroRect];
        [self addSubview:_trayArea];
    }
    return self;
}

- (NSButton *)makeContinuityButton {
    NSButton *b = [[NSButton alloc] initWithFrame:NSZeroRect];
    b.bordered = NO;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 6.0;
    b.layer.backgroundColor = [NSColor colorWithRed:0.20 green:0.56 blue:1.0 alpha:0.22].CGColor;
    b.target = self;
    b.action = @selector(onContinuityCamera:);
    b.toolTip = @"用附近的 iPhone 拍照、扫描文档或添加速绘（连续互通相机）";

    NSMutableAttributedString *label = [[NSMutableAttributedString alloc] init];
    NSImage *cam = [NSImage imageWithSystemSymbolName:@"camera.fill" accessibilityDescription:@"iPhone拍"];
    if (cam) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:9.5 weight:NSFontWeightSemibold];
        NSImage *sized = [cam imageWithSymbolConfiguration:cfg] ?: cam;
        NSImage *tinted = [sized copy];
        [tinted lockFocus];
        [[NSColor colorWithRed:0.52 green:0.80 blue:1.0 alpha:0.96] set];
        NSRectFillUsingOperation(NSMakeRect(0, 0, tinted.size.width, tinted.size.height), NSCompositingOperationSourceAtop);
        [tinted unlockFocus];
        NSTextAttachment *att = [[NSTextAttachment alloc] init];
        att.image = tinted;
        att.bounds = CGRectMake(0, -1.5, tinted.size.width, tinted.size.height);
        [label appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
        [label appendAttributedString:[[NSAttributedString alloc] initWithString:@" "]];
    }
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    [label appendAttributedString:[[NSAttributedString alloc] initWithString:@"iPhone拍" attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:10.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithRed:0.78 green:0.91 blue:1.0 alpha:0.96],
        NSParagraphStyleAttributeName: ps,
    }]];
    [label addAttribute:NSParagraphStyleAttributeName value:ps range:NSMakeRange(0, label.length)];
    b.attributedTitle = label;
    return b;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (id)validRequestorForSendType:(NSPasteboardType)sendType returnType:(NSPasteboardType)returnType {
    if (sendType == nil && returnType != nil) {
        if ([returnType isEqualToString:NSPasteboardTypePDF] ||
            [returnType isEqualToString:NSPasteboardTypePNG] ||
            [returnType isEqualToString:NSPasteboardTypeTIFF] ||
            [returnType isEqualToString:@"public.jpeg"] ||
            [returnType isEqualToString:@"public.heic"] ||
            [returnType isEqualToString:@"public.image"] ||
            [returnType isEqualToString:@"com.apple.drawing"] ||
            [returnType isEqualToString:@"com.apple.DocumentCamera.scan-archive"] ||
            [[NSImage imageTypes] containsObject:returnType]) {
            return self;
        }
    }
    return [super validRequestorForSendType:sendType returnType:returnType];
}

- (BOOL)readSelectionFromPasteboard:(NSPasteboard *)pboard {
    if (!pboard) return NO;
    NSString *stagingDir = [HaloShelfRootDir() stringByAppendingPathComponent:@"_incoming"];
    [[NSFileManager defaultManager] createDirectoryAtPath:stagingDir withIntermediateDirectories:YES attributes:nil error:nil];

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HHmmss";
    NSString *stamp = [df stringFromDate:[NSDate date]];

    // 1. 优先识别 iPhone「扫描文稿」回传的 PDF
    NSData *pdfData = [pboard dataForType:NSPasteboardTypePDF];
    if (pdfData.length > 0) {
        NSString *dest = [stagingDir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"iPhone扫描_%@_%@.pdf", stamp, [[NSUUID UUID] UUIDString]]];
        if ([pdfData writeToFile:dest atomically:YES]) {
            [self.delegate shelfDidReceiveContinuityFile:dest isImage:NO];
            return YES;
        }
    }

    // 2. iPhone「拍照 / 添加速绘」回传的图像（统一转 PNG 存入暂存架并入剪贴板）
    NSData *pngData = [pboard dataForType:NSPasteboardTypePNG];
    if (pngData.length == 0 && [NSImage canInitWithPasteboard:pboard]) {
        NSImage *img = [[NSImage alloc] initWithPasteboard:pboard];
        NSData *tiff = [img TIFFRepresentation];
        if (tiff.length > 0) {
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
            pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
    }
    if (pngData.length > 0) {
        NSString *dest = [stagingDir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"iPhone拍照_%@_%@.png", stamp, [[NSUUID UUID] UUIDString]]];
        if ([pngData writeToFile:dest atomically:YES]) {
            [self.delegate shelfDidReceiveContinuityFile:dest isImage:YES];
            return YES;
        }
    }
    return NO;
}

- (NSButton *)makeTabButton:(NSString *)title action:(SEL)sel {
    NSButton *b = [[NSButton alloc] initWithFrame:NSZeroRect];
    b.title = title;
    b.bordered = NO;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 6.0;
    b.target = self;
    b.action = sel;
    return b;
}

- (void)styleTabButton:(NSButton *)btn title:(NSString *)title selected:(BOOL)selected {
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    btn.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:(selected ? NSFontWeightSemibold : NSFontWeightMedium)],
        NSForegroundColorAttributeName: selected ? [NSColor whiteColor] : [NSColor colorWithWhite:1.0 alpha:0.55],
        NSParagraphStyleAttributeName: ps,
    }];
    btn.layer.backgroundColor = selected
        ? [NSColor colorWithWhite:1.0 alpha:0.16].CGColor
        : [NSColor clearColor].CGColor;
}

- (NSButton *)makeHeaderButton:(NSString *)title action:(SEL)sel {
    NSButton *b = [[NSButton alloc] initWithFrame:NSZeroRect];
    b.title = title;
    b.bordered = NO;
    b.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    b.contentTintColor = [NSColor colorWithWhite:1.0 alpha:0.65];
    b.target = self;
    b.action = sel;
    return b;
}

- (void)setDelegate:(id<HaloNotchShelfHostDelegate>)delegate {
    _delegate = delegate;
    _airDropCard.delegate = delegate;
    _trayArea.delegate = delegate;
}

- (void)configureWithNotchHeight:(CGFloat)notchH
                       activeTab:(NSInteger)activeTab
                     stagedCount:(NSUInteger)stagedCount
                     recentCount:(NSUInteger)recentCount
                           items:(NSArray<HaloShelfItem *> *)items {
    _notchH = MAX(26.0, notchH);
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;

    // 顶栏左翼（紧避物理刘海）：双 Tab 切换「暂存 | 最近剪贴」
    CGFloat headerY = h - _notchH + round((_notchH - 20.0) * 0.5);
    NSString *stagedTitle = stagedCount > 0
        ? [NSString stringWithFormat:@"暂存 %lu", (unsigned long)stagedCount]
        : @"暂存";
    NSString *recentTitle = recentCount > 0
        ? [NSString stringWithFormat:@"最近剪贴 %lu", (unsigned long)recentCount]
        : @"最近剪贴";
    [self styleTabButton:_tabStagedBtn title:stagedTitle selected:(activeTab == 0)];
    [self styleTabButton:_tabRecentBtn title:recentTitle selected:(activeTab == 1)];
    _tabStagedBtn.frame = NSMakeRect(12.0, headerY, 54.0, 20.0);
    _tabRecentBtn.frame = NSMakeRect(70.0, headerY, 76.0, 20.0);

    _closeBtn.frame = NSMakeRect(w - 42.0, headerY, 30.0, 20.0);
    _clearBtn.hidden = (activeTab != 0 || stagedCount == 0);
    _clearBtn.frame = NSMakeRect(w - 78.0, headerY, 32.0, 20.0);
    CGFloat camRight = _clearBtn.hidden ? (w - 48.0) : (w - 84.0);
    _cameraBtn.frame = NSMakeRect(camRight - 72.0, headerY, 72.0, 20.0);

    // 主体区：左 112pt 隔空投送 + 10pt 间距 + 右侧卡片流
    CGFloat padX = 12.0;
    CGFloat padB = 12.0;
    CGFloat bodyH = h - _notchH - padB - 2.0;
    CGFloat airW = 112.0;
    CGFloat gap = 10.0;
    CGFloat trayW = w - padX * 2.0 - airW - gap;

    _airDropCard.frame = NSMakeRect(padX, padB, airW, bodyH);
    _airDropCard.activeTab = activeTab;
    _airDropCard.stagedCount = (NSInteger)items.count;
    [_airDropCard setNeedsDisplay:YES];

    _trayArea.frame = NSMakeRect(padX + airW + gap, padB, trayW, bodyH);
    _trayArea.activeTab = activeTab;
    [_trayArea reloadItems:items];
    [self setNeedsDisplay:YES];
}

- (void)onTabStaged:(id)sender { (void)sender; [self.delegate shelfDidSelectTab:0]; }
- (void)onTabRecent:(id)sender { (void)sender; [self.delegate shelfDidSelectTab:1]; }
- (void)onContinuityCamera:(id)sender { (void)sender; [self.delegate shelfDidClickContinuityCameraFromView:_cameraBtn]; }
- (void)onClear:(id)sender { (void)sender; [self.delegate shelfDidClickClearAll]; }
- (void)onClose:(id)sender { (void)sender; [self.delegate shelfDidClickClose]; }

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (p.y >= self.bounds.size.height - _notchH && p.x >= 160.0 && p.x <= self.bounds.size.width - 165.0) {
        [self.delegate shelfDidClickClose];
    }
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return NSDragOperationNone;
    [self.delegate shelfDidKeepAliveDrag];
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return NSDragOperationNone;
    [self.delegate shelfDidKeepAliveDrag];
    return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return;
    [self.delegate shelfDidExitHotspotDrag];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource != nil) return NO;
    NSArray<NSURL *> *urls = HaloExtractFileURLsFromPasteboard([sender draggingPasteboard]);
    if (urls.count == 0) return NO;
    [self.delegate shelfDidDropURLsToTray:urls];
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    // 顶部直角平齐屏幕顶边（无缝衔接物理刘海），底部 22pt 圆角
    CGFloat r = 22.0;
    NSRect b = self.bounds;
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(0, NSMaxY(b))];
    [p lineToPoint:NSMakePoint(0, r)];
    [p appendBezierPathWithArcWithCenter:NSMakePoint(r, r) radius:r startAngle:180.0 endAngle:270.0];
    [p lineToPoint:NSMakePoint(NSMaxX(b) - r, 0)];
    [p appendBezierPathWithArcWithCenter:NSMakePoint(NSMaxX(b) - r, r) radius:r startAngle:270.0 endAngle:360.0];
    [p lineToPoint:NSMakePoint(NSMaxX(b), NSMaxY(b))];
    [p closePath];

    [[NSColor colorWithRed:0.04 green:0.04 blue:0.05 alpha:0.96] setFill];
    [p fill];

    [[NSColor colorWithWhite:1.0 alpha:0.12] setStroke];
    p.lineWidth = 1.0;
    [p stroke];
}

@end

// ── 6. 支持作为键窗接收 Esc / 拖放的非激活 NSPanel ────────────────────────

@interface HaloShelfPanel : NSPanel
@property (nonatomic, copy) dispatch_block_t onEscape;
@end

@implementation HaloShelfPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)cancelOperation:(id)sender {
    if (self.onEscape) self.onEscape();
}
@end

// ── 7. 主控制器 ──────────────────────────────────────────────────────────

@interface HaloNotchShelfController : NSObject <HaloNotchShelfHostDelegate, NSSharingServiceDelegate>
+ (instancetype)shared;
- (void)setEnabled:(BOOL)enabled;
- (void)setSuppressed:(BOOL)suppressed;
- (void)stop;
@end

@implementation HaloNotchShelfController {
    BOOL _enabled;
    NSInteger _suppressCount;
    BOOL _shelfOpen;
    BOOL _openedByDrag;
    BOOL _draggingOut;
    BOOL _continuityActive;

    NSPanel *_hotspotPanel;
    HaloNotchHotspotView *_hotspotView;

    HaloShelfPanel *_shelfPanel;
    HaloNotchShellView *_shellView;

    NSMutableArray<HaloShelfItem *> *_items;
    NSMutableArray<HaloShelfItem *> *_recentItems;
    NSMutableDictionary<NSString *, NSImage *> *_thumbCache;
    NSInteger _activeTab; // 0=暂存, 1=最近剪贴
    id _outsideClickMonitor;
    id _escMonitor;
    NSTimer *_dragCloseTimer;
    NSTimer *_cleanupTimer;
    NSSharingService *_activeShareService;
    NSSharingService *_activeAlbumService;
    NSString *_activeAlbumCleanupPath;
}

+ (instancetype)shared {
    static HaloNotchShelfController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[HaloNotchShelfController alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _items = [NSMutableArray array];
        _recentItems = [NSMutableArray array];
        _thumbCache = [NSMutableDictionary dictionary];
        _activeTab = 0;
        [self loadPersistedItems];
        // 注册可接收的连续互通相机/服务返回类型（照片 + 扫描 PDF）
        [NSApp registerServicesMenuSendTypes:@[]
                                 returnTypes:@[
                                     NSPasteboardTypePNG,
                                     NSPasteboardTypeTIFF,
                                     NSPasteboardTypePDF,
                                     @"public.jpeg",
                                     @"public.heic",
                                 ]];
        // 最近剪贴缩略图改为首次展开刘海时按需加载，冷启动零解码开销
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onScreenChanged:)
                                                     name:NSApplicationDidChangeScreenParametersNotification
                                                   object:nil];
    }
    return self;
}

- (void)onScreenChanged:(NSNotification *)note {
    if (!_enabled) return;
    [self repositionHotspot];
    _hotspotPanel.ignoresMouseEvents = (_suppressCount > 0);
    if (_shelfOpen) [self closeShelfAnimated:NO];
}

/// 按 _enabled/_suppressCount 两标志统一推导热区面板状态，避免「抑制中启用、解除抑制后
/// 面板从未 orderFront」之类的状态不一致；重复调用幂等。
- (void)applyEnabledSuppressedState {
    if (!_enabled) {
        [_hotspotPanel orderOut:nil];
        return;
    }
    [self ensurePanels];
    [self repositionHotspot];
    _hotspotPanel.ignoresMouseEvents = (_suppressCount > 0);
    [_hotspotPanel orderFrontRegardless];
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    if (enabled) {
        [self applyEnabledSuppressedState];
        [self startCleanupTimer];
    } else {
        [self stopCleanupTimer];
        [self closeShelfAnimated:NO];
        [self applyEnabledSuppressedState];
    }
}

- (void)setSuppressed:(BOOL)suppressed {
    if (suppressed) {
        _suppressCount++;
    } else if (_suppressCount > 0) {
        _suppressCount--;
    }
    if (_suppressCount > 0 && _shelfOpen) [self closeShelfAnimated:NO];
    [self applyEnabledSuppressedState];
}

- (void)stop {
    _enabled = NO;
    _suppressCount = 0;
    _hotspotPanel.ignoresMouseEvents = NO;
    [self stopCleanupTimer];
    [self removeDismissMonitors];
    [_dragCloseTimer invalidate];
    _dragCloseTimer = nil;
    [_shelfPanel orderOut:nil];
    [_hotspotPanel orderOut:nil];
}

// ── 面板构建与定位 ────────────────────────────────────────────────────────

- (void)ensurePanels {
    if (!_hotspotPanel) {
        NSPanel *hp = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 180, 32)
                                                 styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
        hp.level = NSStatusWindowLevel + 2;
        hp.opaque = NO;
        hp.backgroundColor = [NSColor clearColor];
        hp.hasShadow = NO;
        hp.hidesOnDeactivate = NO;
        hp.releasedWhenClosed = NO;
        hp.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
            | NSWindowCollectionBehaviorFullScreenAuxiliary
            | NSWindowCollectionBehaviorStationary
            | NSWindowCollectionBehaviorIgnoresCycle;

        HaloNotchHotspotView *hv = [[HaloNotchHotspotView alloc] initWithFrame:NSMakeRect(0, 0, 180, 32)];
        hv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        hv.delegate = self;
        hp.contentView = hv;

        _hotspotPanel = hp;
        _hotspotView = hv;
    }

    if (!_shelfPanel) {
        NSRect initRect = NSMakeRect(0, 0, kShelfWidth, kDefaultNotchH + kShelfBodyHeight);
        HaloShelfPanel *sp = [[HaloShelfPanel alloc] initWithContentRect:initRect
                                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                                 backing:NSBackingStoreBuffered
                                                                   defer:NO];
        sp.level = NSStatusWindowLevel + 3;
        sp.opaque = NO;
        sp.backgroundColor = [NSColor clearColor];
        sp.hasShadow = YES;
        sp.hidesOnDeactivate = NO;
        sp.releasedWhenClosed = NO;
        sp.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
            | NSWindowCollectionBehaviorFullScreenAuxiliary
            | NSWindowCollectionBehaviorStationary
            | NSWindowCollectionBehaviorIgnoresCycle;

        __weak HaloNotchShelfController *weakSelf = self;
        sp.onEscape = ^{
            [weakSelf closeShelfAnimated:YES];
        };

        HaloNotchShellView *sv = [[HaloNotchShellView alloc] initWithFrame:initRect];
        sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        sv.delegate = self;
        sp.contentView = sv;

        _shelfPanel = sp;
        _shellView = sv;
    }
}

- (void)repositionHotspot {
    if (!_hotspotPanel) return;
    NSScreen *screen = HaloPreferredNotchScreen();
    HaloNotchGeometry g = HaloComputeNotchGeometry(screen);
    if (NSIsEmptyRect(g.notchRect)) return;
    [_hotspotPanel setFrame:g.notchRect display:YES];
    _hotspotView.clickEnabled = g.hasHardwareNotch;
}

- (NSArray<HaloShelfItem *> *)visibleItems {
    return (_activeTab == 1) ? _recentItems : _items;
}

- (void)refreshShellViewWithNotchHeight:(CGFloat)notchH {
    [_shellView configureWithNotchHeight:notchH
                               activeTab:_activeTab
                             stagedCount:_items.count
                             recentCount:_recentItems.count
                                   items:[self visibleItems]];
}

- (NSImage *)cachedThumbnailForPath:(NSString *)path {
    if (path.length == 0) return nil;
    NSImage *cached = _thumbCache[path];
    if (cached) return cached;
    NSImage *thumb = HaloGenerateThumbnail(path);
    if (thumb) {
        if (_thumbCache.count >= 24) [_thumbCache removeAllObjects];
        _thumbCache[path] = thumb;
    }
    return thumb;
}

- (void)loadRecentClipboardItems {
    [_recentItems removeAllObjects];
    NSData *data = [NSData dataWithContentsOfFile:HaloRecentMediaBridgePath()];
    if (!data) return;
    NSArray *arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![arr isKindOfClass:[NSArray class]]) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (id obj in arr) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSString *path = d[@"path"];
        if (![path isKindOfClass:[NSString class]] || path.length == 0) continue;
        if (![fm fileExistsAtPath:path]) continue;
        HaloShelfItem *it = [[HaloShelfItem alloc] init];
        it.itemId = [d[@"id"] isKindOfClass:[NSString class]] ? d[@"id"] : path;
        it.name = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : path.lastPathComponent;
        it.path = path;
        it.addedAt = [d[@"added_at"] doubleValue];
        it.isClipboardRecent = YES;
        NSString *kind = [d[@"kind"] isKindOfClass:[NSString class]] ? d[@"kind"] : @"";
        it.isImage = [kind isEqualToString:@"image"] || HaloPathIsImage(path);
        it.pixelWidth = (uint32_t)[d[@"width"] unsignedIntValue];
        it.pixelHeight = (uint32_t)[d[@"height"] unsignedIntValue];
        it.thumbnail = [self cachedThumbnailForPath:path];
        [_recentItems addObject:it];
    }
}

- (void)openShelfByDrag:(BOOL)byDrag {
    if (!_enabled || _suppressCount > 0) return;
    [self ensurePanels];
    [_dragCloseTimer invalidate];
    _dragCloseTimer = nil;

    [self loadRecentClipboardItems];
    if (byDrag) {
        _activeTab = 0;
    } else if (!_shelfOpen && _items.count == 0 && _recentItems.count > 0) {
        // 暂存架空且剪贴板有最近图片/文件时，单击刘海自动切到「最近剪贴」，开盖即拖即发
        _activeTab = 1;
    }

    NSScreen *screen = HaloPreferredNotchScreen();
    if (!screen) return;
    HaloNotchGeometry g = HaloComputeNotchGeometry(screen);

    CGFloat notchH = g.hasHardwareNotch ? g.notchRect.size.height : kDefaultNotchH;
    CGFloat totalH = notchH + kShelfBodyHeight;
    CGFloat x = round(NSMidX(g.notchRect) - kShelfWidth * 0.5);
    CGFloat finalY = round(NSMaxY(screen.frame) - totalH);

    // 防止超出屏幕左右边缘
    CGFloat minX = screen.frame.origin.x + 8.0;
    CGFloat maxX = NSMaxX(screen.frame) - kShelfWidth - 8.0;
    x = MIN(MAX(x, minX), maxX);

    NSRect finalFrame = NSMakeRect(x, finalY, kShelfWidth, totalH);
    _openedByDrag = byDrag;

    if (!_shelfOpen) {
        _shelfOpen = YES;
        NSRect startFrame = NSMakeRect(x, finalY + 24.0, kShelfWidth, totalH);
        [_shelfPanel setFrame:startFrame display:NO];
        [self refreshShellViewWithNotchHeight:notchH];
        _shelfPanel.alphaValue = 0.0;
        [_shelfPanel orderFrontRegardless];

        [[NSHapticFeedbackManager defaultPerformer] performFeedbackPattern:NSHapticFeedbackPatternLevelChange
                                                           performanceTime:NSHapticFeedbackPerformanceTimeNow];

        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.17;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [_shelfPanel.animator setFrame:finalFrame display:YES];
            [_shelfPanel.animator setAlphaValue:1.0];
        } completionHandler:nil];

        [self installDismissMonitors];
    } else {
        [self refreshShellViewWithNotchHeight:notchH];
    }
}

- (void)closeShelfAnimated:(BOOL)animated {
    [_dragCloseTimer invalidate];
    _dragCloseTimer = nil;
    [self removeDismissMonitors];

    if (!_shelfOpen) return;
    _shelfOpen = NO;
    _openedByDrag = NO;

    if (!animated) {
        [_shelfPanel orderOut:nil];
        return;
    }

    NSRect cur = _shelfPanel.frame;
    NSRect end = NSMakeRect(cur.origin.x, cur.origin.y + 18.0, cur.size.width, cur.size.height);
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.13;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        [_shelfPanel.animator setFrame:end display:YES];
        [_shelfPanel.animator setAlphaValue:0.0];
    } completionHandler:^{
        if (!self->_shelfOpen) {
            [self->_shelfPanel orderOut:nil];
        }
    }];
}

- (void)installDismissMonitors {
    [self removeDismissMonitors];
    __weak HaloNotchShelfController *weakSelf = self;
    _outsideClickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskKeyDown)
                                                                  handler:^(NSEvent *e) {
        HaloNotchShelfController *strong = weakSelf;
        if (!strong || !strong->_shelfOpen || strong->_draggingOut || strong->_continuityActive) return;
        if (strong->_shelfPanel.attachedSheet != nil || [NSApp modalWindow] != nil) return;
        if (e.type == NSEventTypeKeyDown) {
            if (e.keyCode == 53) {
                dispatch_async(dispatch_get_main_queue(), ^{ [strong closeShelfAnimated:YES]; });
            }
            return;
        }
        NSPoint loc = [NSEvent mouseLocation];
        BOOL inShelf = NSPointInRect(loc, strong->_shelfPanel.frame);
        BOOL inHotspot = NSPointInRect(loc, strong->_hotspotPanel.frame);
        if (!inShelf && !inHotspot) {
            [strong closeShelfAnimated:YES];
        }
    }];
    _escMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown) handler:^NSEvent *(NSEvent *e) {
        HaloNotchShelfController *strong = weakSelf;
        if (!strong || !strong->_shelfOpen) return e;
        if (e.type == NSEventTypeKeyDown) {
            if (e.keyCode == 53) {
                [strong closeShelfAnimated:YES];
                return nil;
            }
            return e;
        }
        if (strong->_draggingOut || strong->_continuityActive) return e;
        if (strong->_shelfPanel.attachedSheet != nil || [NSApp modalWindow] != nil) return e;
        NSPoint loc = [NSEvent mouseLocation];
        BOOL inShelf = NSPointInRect(loc, strong->_shelfPanel.frame);
        BOOL inHotspot = NSPointInRect(loc, strong->_hotspotPanel.frame);
        if (!inShelf && !inHotspot) {
            [strong closeShelfAnimated:YES];
        }
        return e;
    }];
}

- (void)removeDismissMonitors {
    if (_outsideClickMonitor) {
        [NSEvent removeMonitor:_outsideClickMonitor];
        _outsideClickMonitor = nil;
    }
    if (_escMonitor) {
        [NSEvent removeMonitor:_escMonitor];
        _escMonitor = nil;
    }
}

// ── 持久化与 24h 自动清理 ────────────────────────────────────────────────

- (void)startCleanupTimer {
    [self stopCleanupTimer];
    __weak HaloNotchShelfController *weakSelf = self;
    _cleanupTimer = [NSTimer scheduledTimerWithTimeInterval:1800.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        [weakSelf pruneExpiredItems];
    }];
}

- (void)stopCleanupTimer {
    [_cleanupTimer invalidate];
    _cleanupTimer = nil;
}

- (void)loadPersistedItems {
    [_items removeAllObjects];
    NSData *data = [NSData dataWithContentsOfFile:HaloShelfIndexPath()];
    if (!data) return;
    NSArray *arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![arr isKindOfClass:[NSArray class]]) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL dirty = NO;

    for (id obj in arr) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSString *itemId = d[@"id"];
        NSString *name = d[@"name"];
        NSString *path = d[@"path"];
        NSTimeInterval addedAt = [d[@"added_at"] doubleValue];
        if (![itemId isKindOfClass:[NSString class]] || ![path isKindOfClass:[NSString class]]) continue;
        NSString *itemDir = [path stringByDeletingLastPathComponent];
        if (!HaloIsSafeShelfItemDir(itemDir)) {
            dirty = YES;
            continue;
        }
        if (![fm fileExistsAtPath:path] || (now - addedAt) > kKeepSecs) {
            [fm removeItemAtPath:itemDir error:nil];
            dirty = YES;
            continue;
        }
        HaloShelfItem *it = [[HaloShelfItem alloc] init];
        it.itemId = itemId;
        it.name = [name isKindOfClass:[NSString class]] ? name : path.lastPathComponent;
        it.path = path;
        it.addedAt = addedAt;
        it.isImage = HaloPathIsImage(path);
        it.thumbnail = HaloGenerateThumbnail(path);
        [_items addObject:it];
    }

    if (dirty) [self savePersistedItems];
}

- (void)savePersistedItems {
    NSString *root = HaloShelfRootDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:_items.count];
    for (HaloShelfItem *it in _items) {
        [arr addObject:@{
            @"id": it.itemId ?: @"",
            @"name": it.name ?: @"",
            @"path": it.path ?: @"",
            @"added_at": @(it.addedAt),
        }];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:arr options:NSJSONWritingPrettyPrinted error:nil];
    if (json) {
        [json writeToFile:HaloShelfIndexPath() atomically:YES];
    }
}

- (void)pruneExpiredItems {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];

    [_items enumerateObjectsUsingBlock:^(HaloShelfItem *it, NSUInteger idx, BOOL *stop) {
        (void)stop;
        if (![fm fileExistsAtPath:it.path] || (now - it.addedAt) > kKeepSecs) {
            NSString *itemDir = [it.path stringByDeletingLastPathComponent];
            if (HaloIsSafeShelfItemDir(itemDir)) {
                [fm removeItemAtPath:itemDir error:nil];
            }
            [toRemove addIndex:idx];
        }
    }];

    if (toRemove.count > 0) {
        [_items removeObjectsAtIndexes:toRemove];
        [self savePersistedItems];
        if (_shelfOpen) {
            NSScreen *screen = HaloPreferredNotchScreen();
            HaloNotchGeometry g = HaloComputeNotchGeometry(screen);
            [self refreshShellViewWithNotchHeight:(g.hasHardwareNotch ? g.notchRect.size.height : kDefaultNotchH)];
        }
    }

    // 顺手清理 _incoming 中超过 1 小时的孤立临时图（如 AirDrop 取消残留）
    NSString *incomingDir = HaloShelfIncomingDir();
    NSArray<NSString *> *incFiles = [fm contentsOfDirectoryAtPath:incomingDir error:nil];
    for (NSString *fname in incFiles) {
        NSString *fp = [incomingDir stringByAppendingPathComponent:fname];
        NSDictionary *attrs = [fm attributesOfItemAtPath:fp error:nil];
        NSDate *mod = attrs[NSFileModificationDate];
        if (mod && (now - [mod timeIntervalSince1970]) > 3600.0) {
            [fm removeItemAtPath:fp error:nil];
        }
    }
}

- (void)stageURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return;
    NSString *root = HaloShelfRootDir();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableArray<HaloShelfItem *> *added = [NSMutableArray array];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

        NSString *incomingDir = HaloShelfIncomingDir();
        for (NSURL *src in urls) {
            if (!src.isFileURL || src.path.length == 0) continue;
            BOOL fromIncoming = HaloIsPathStrictlyUnderDir(src.path, incomingDir);
            // 避免把已经在暂存架里的文件重复再存一份（内存图落地 _incoming 除外）
            if (HaloIsPathStrictlyUnderDir(src.path, root) && !fromIncoming) continue;

            NSString *uid = [[NSUUID UUID] UUIDString];
            NSString *itemDir = [root stringByAppendingPathComponent:uid];
            if (![fm createDirectoryAtPath:itemDir withIntermediateDirectories:YES attributes:nil error:nil]) {
                continue;
            }
            NSString *name = src.lastPathComponent ?: @"文件";
            NSString *destPath = [itemDir stringByAppendingPathComponent:name];
            NSError *err = nil;
            BOOL ok = fromIncoming
                ? [fm moveItemAtPath:src.path toPath:destPath error:&err]
                : [fm copyItemAtPath:src.path toPath:destPath error:&err];
            if (ok) {
                HaloShelfItem *it = [[HaloShelfItem alloc] init];
                it.itemId = uid;
                it.name = name;
                it.path = destPath;
                it.addedAt = now;
                it.isImage = HaloPathIsImage(destPath);
                it.thumbnail = HaloGenerateThumbnail(destPath);
                [added addObject:it];
            } else {
                [fm removeItemAtPath:itemDir error:nil];
            }
        }

        if (added.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            for (HaloShelfItem *it in [added reverseObjectEnumerator]) {
                [self->_items insertObject:it atIndex:0];
            }
            [self savePersistedItems];
            self->_activeTab = 0;
            [self openShelfByDrag:NO];
        });
    });
}

- (void)stageFileQuietlyAtPath:(NSString *)srcPath moveFile:(BOOL)moveFile {
    if (srcPath.length == 0) return;
    NSString *root = HaloShelfRootDir();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:srcPath]) return;
        NSString *uid = [[NSUUID UUID] UUIDString];
        NSString *itemDir = [root stringByAppendingPathComponent:uid];
        if (![fm createDirectoryAtPath:itemDir withIntermediateDirectories:YES attributes:nil error:nil]) {
            return;
        }
        NSString *name = srcPath.lastPathComponent ?: @"文件";
        NSString *destPath = [itemDir stringByAppendingPathComponent:name];
        NSError *err = nil;
        BOOL ok = moveFile
            ? [fm moveItemAtPath:srcPath toPath:destPath error:&err]
            : [fm copyItemAtPath:srcPath toPath:destPath error:&err];
        if (!ok) {
            [fm removeItemAtPath:itemDir error:nil];
            return;
        }
        HaloShelfItem *it = [[HaloShelfItem alloc] init];
        it.itemId = uid;
        it.name = name;
        it.path = destPath;
        it.addedAt = [[NSDate date] timeIntervalSince1970];
        it.isImage = HaloPathIsImage(destPath);
        it.thumbnail = HaloGenerateThumbnail(destPath);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_items insertObject:it atIndex:0];
            [self savePersistedItems];
            if (self->_shelfOpen) {
                NSScreen *screen = HaloPreferredNotchScreen();
                HaloNotchGeometry g = HaloComputeNotchGeometry(screen);
                [self refreshShellViewWithNotchHeight:(g.hasHardwareNotch ? g.notchRect.size.height : kDefaultNotchH)];
            }
        });
    });
}

- (void)sendViaAirDrop:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return;
    [self closeShelfAnimated:YES];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        NSSharingService *service = [NSSharingService sharingServiceNamed:NSSharingServiceNameSendViaAirDrop];
        if (service && [service canPerformWithItems:urls]) {
            service.delegate = self;
            self->_activeShareService = service;
            [service performWithItems:urls];
        } else {
            // 降级弹出系统分享菜单
            NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:urls];
            NSView *anchor = self->_hotspotPanel.contentView;
            if (anchor) {
                [picker showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSRectEdgeMinY];
            }
        }
    });
}

- (void)sharingService:(NSSharingService *)sharingService didShareItems:(NSArray *)items {
    if (sharingService == _activeAlbumService) {
        if (_activeAlbumCleanupPath.length > 0) {
            [[NSFileManager defaultManager] removeItemAtPath:_activeAlbumCleanupPath error:nil];
            _activeAlbumCleanupPath = nil;
        }
        _activeAlbumService = nil;
        halo_native_notify("已导入 Mac 照片并同步最新截图",
                           "在 Mac「照片」拖进共享相簿，或在 iPhone 点「最新截图发共享相簿」一键入簿");
    } else {
        _activeShareService = nil;
    }
}

- (void)sharingService:(NSSharingService *)sharingService didFailToShareItems:(NSArray *)items error:(NSError *)error {
    if (sharingService == _activeAlbumService) {
        if (_activeAlbumCleanupPath.length > 0) {
            [[NSFileManager defaultManager] removeItemAtPath:_activeAlbumCleanupPath error:nil];
            _activeAlbumCleanupPath = nil;
        }
        _activeAlbumService = nil;
        NSString *msg = error.localizedDescription ?: @"已同步到 iCloud 最新截图，可在 iPhone 快捷指令发布";
        halo_native_notify("未能导入 Mac 照片", msg.UTF8String);
    } else {
        _activeShareService = nil;
    }
}

/// 更新 `iCloud 云盘/Halo/最近图片/最新截图.png`（非 PNG 自动转码为真 PNG），确保 iPhone 点「最新截图发共享相簿」时格式与内容完全一致。
- (void)syncLatestImageForSharedAlbumAtPath:(NSString *)srcPath {
    NSString *cloudDir = [NSHomeDirectory() stringByAppendingPathComponent:
                          @"Library/Mobile Documents/com~apple~CloudDocs/Halo/最近图片"];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:cloudDir isDirectory:&isDir] || !isDir) return;

    NSData *pngData = nil;
    if ([srcPath.pathExtension.lowercaseString isEqualToString:@"png"]) {
        pngData = [NSData dataWithContentsOfFile:srcPath];
    } else {
        NSImage *img = [[NSImage alloc] initWithContentsOfFile:srcPath];
        NSData *tiff = [img TIFFRepresentation];
        if (tiff.length > 0) {
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
            pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
    }
    if (pngData.length == 0) return;

    // 临时名带 UUID，避免并发同步互相覆盖同一临时文件
    NSString *tmpPath = [cloudDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@".latest_album_%@.tmp", [[NSUUID UUID] UUIDString]]];
    NSString *dstPath = [cloudDir stringByAppendingPathComponent:@"最新截图.png"];
    if ([pngData writeToFile:tmpPath atomically:YES]) {
        [fm removeItemAtPath:dstPath error:nil];
        [fm moveItemAtPath:tmpPath toPath:dstPath error:nil];
    }
}

- (void)sendToSharedAlbumAtPath:(NSString *)srcPath deleteAfter:(BOOL)deleteAfter {
    if (srcPath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:srcPath]) return;
    NSString *pathCopy = [srcPath copy];
    [self closeShelfAnimated:YES];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self syncLatestImageForSharedAlbumAtPath:pathCopy];

        // 优先走用户已装好的 Mac 快捷指令（「发到共享相簿」/「Halo发到共享相簿」/「Halo共享相簿」）
        NSTask *listTask = [[NSTask alloc] init];
        listTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/shortcuts"];
        listTask.arguments = @[@"list"];
        NSPipe *pipe = [NSPipe pipe];
        listTask.standardOutput = pipe;
        // stderr 无人读取时管道填满会阻塞子进程，直接丢弃
        listTask.standardError = [NSFileHandle fileHandleWithNullDevice];
        NSString *matchedShortcut = nil;
        if ([listTask launchAndReturnError:nil]) {
            // 必须先读到 EOF 再 waitUntilExit：输出超过管道缓冲时先 wait 会死锁
            NSData *outData = [[pipe fileHandleForReading] readDataToEndOfFile];
            [listTask waitUntilExit];
            NSString *outStr = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] ?: @"";
            NSArray<NSString *> *lines = [outStr componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            NSArray<NSString *> *candidates = @[@"发到共享相簿", @"Halo发到共享相簿", @"Halo共享相簿"];
            for (NSString *cand in candidates) {
                if ([lines containsObject:cand]) {
                    matchedShortcut = cand;
                    break;
                }
            }
        }

        if (matchedShortcut.length > 0) {
            NSTask *runTask = [[NSTask alloc] init];
            runTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/shortcuts"];
            runTask.arguments = @[@"run", matchedShortcut, @"-i", pathCopy];
            if ([runTask launchAndReturnError:nil]) {
                [runTask waitUntilExit];
                if (runTask.terminationStatus == 0) {
                    if (deleteAfter) {
                        [[NSFileManager defaultManager] removeItemAtPath:pathCopy error:nil];
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        halo_native_notify("已发送到共享相簿", matchedShortcut.UTF8String);
                    });
                    return;
                }
            }
        }

        // 回退到 macOS 原生「添加到照片」（com.apple.share.System.add-to-iphoto）+ iCloud 最新截图已就绪
        dispatch_async(dispatch_get_main_queue(), ^{
            NSURL *url = [NSURL fileURLWithPath:pathCopy];
            NSSharingService *svc = [NSSharingService sharingServiceNamed:@"com.apple.share.System.add-to-iphoto"];
            if (svc && [svc canPerformWithItems:@[url]]) {
                svc.delegate = self;
                self->_activeAlbumService = svc;
                self->_activeAlbumCleanupPath = deleteAfter ? pathCopy : nil;
                [svc performWithItems:@[url]];
            } else {
                [NSApp activateIgnoringOtherApps:YES];
                NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:@[url]];
                NSView *anchor = self->_hotspotPanel.contentView;
                if (anchor) {
                    [picker showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSRectEdgeMinY];
                }
            }
        });
    });
}

// ── Host Delegate ────────────────────────────────────────────────────────

- (void)shelfDidReceiveDragEnterOnHotspot {
    [self openShelfByDrag:YES];
}

- (void)shelfDidKeepAliveDrag {
    [_dragCloseTimer invalidate];
    _dragCloseTimer = nil;
}

- (void)shelfDidExitHotspotDrag {
    if (!_shelfOpen || !_openedByDrag) return;
    [_dragCloseTimer invalidate];
    __weak HaloNotchShelfController *weakSelf = self;
    _dragCloseTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 repeats:NO block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        HaloNotchShelfController *strong = weakSelf;
        if (!strong || !strong->_shelfOpen || !strong->_openedByDrag) return;
        NSPoint loc = [NSEvent mouseLocation];
        BOOL inShelf = NSPointInRect(loc, NSInsetRect(strong->_shelfPanel.frame, -16.0, -16.0));
        BOOL inHotspot = NSPointInRect(loc, NSInsetRect(strong->_hotspotPanel.frame, -12.0, -12.0));
        if (!inShelf && !inHotspot) {
            [strong closeShelfAnimated:YES];
        }
    }];
}

- (void)shelfDidToggleByClick {
    if (_shelfOpen) {
        [self closeShelfAnimated:YES];
    } else {
        [self pruneExpiredItems];
        [self openShelfByDrag:NO];
    }
}

- (void)shelfDidDropURLsToTray:(NSArray<NSURL *> *)urls {
    _openedByDrag = NO;
    [self stageURLs:urls];
}

- (void)shelfDidDropURLsToAirDrop:(NSArray<NSURL *> *)urls {
    [self sendViaAirDrop:urls];
}

- (void)shelfDidClickAirDrop {
    NSArray<HaloShelfItem *> *pool = (_activeTab == 1) ? _recentItems : _items;
    if (pool.count > 0) {
        NSMutableArray<NSURL *> *urls = [NSMutableArray array];
        // 最近剪贴页默认发送最新一条（避免一次把历史 8 张图全发出去）；暂存页发送全部暂存文件
        NSArray<HaloShelfItem *> *targets = (_activeTab == 1) ? @[pool.firstObject] : pool;
        for (HaloShelfItem *it in targets) {
            if (it.path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:it.path]) {
                [urls addObject:[NSURL fileURLWithPath:it.path]];
            }
        }
        if (urls.count > 0) {
            [self sendViaAirDrop:urls];
            return;
        }
    }

    [self closeShelfAnimated:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.allowsMultipleSelection = YES;
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = YES;
        panel.prompt = @"隔空投送";
        [panel beginWithCompletionHandler:^(NSModalResponse result) {
            if (result == NSModalResponseOK && panel.URLs.count > 0) {
                [self sendViaAirDrop:panel.URLs];
            }
        }];
    });
}

- (void)shelfDidClickClearAll {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (HaloShelfItem *it in _items) {
        if (it.path.length > 0) {
            NSString *itemDir = [it.path stringByDeletingLastPathComponent];
            if (HaloIsSafeShelfItemDir(itemDir)) {
                [fm removeItemAtPath:itemDir error:nil];
            }
        }
    }
    [_items removeAllObjects];
    [self savePersistedItems];
    NSScreen *screen = HaloPreferredNotchScreen();
    HaloNotchGeometry g = HaloComputeNotchGeometry(screen);
    [self refreshShellViewWithNotchHeight:(g.hasHardwareNotch ? g.notchRect.size.height : kDefaultNotchH)];
}

- (void)shelfDidSelectTab:(NSInteger)tabIndex {
    _activeTab = (tabIndex == 1) ? 1 : 0;
    if (_activeTab == 1) {
        [self loadRecentClipboardItems];
    }
    NSScreen *screen = HaloPreferredNotchScreen();
    HaloNotchGeometry g = HaloComputeNotchGeometry(screen);
    [self refreshShellViewWithNotchHeight:(g.hasHardwareNotch ? g.notchRect.size.height : kDefaultNotchH)];
}

- (void)shelfDidPinItem:(HaloShelfItem *)item {
    if (!item || item.path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:item.path]) return;
    [self closeShelfAnimated:YES];
    uint32_t w = item.pixelWidth;
    uint32_t h = item.pixelHeight;
    if (w == 0 || h == 0) {
        NSImage *img = [[NSImage alloc] initWithContentsOfFile:item.path];
        if (img && img.representations.count > 0) {
            NSImageRep *rep = img.representations.firstObject;
            w = (uint32_t)MAX(1, rep.pixelsWide > 0 ? rep.pixelsWide : llround(img.size.width));
            h = (uint32_t)MAX(1, rep.pixelsHigh > 0 ? rep.pixelsHigh : llround(img.size.height));
        }
    }
    halo_native_pin_image_file(item.path.UTF8String, w, h);
}

- (void)shelfDidOcrItem:(HaloShelfItem *)item {
    if (!item || item.path.length == 0) return;
    NSString *path = [item.path copy];
    [self closeShelfAnimated:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = halo_ocr_recognize_file(path.UTF8String);
        NSString *recognized = raw ? [NSString stringWithUTF8String:raw] : nil;
        if (raw) halo_ocr_free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (recognized.length > 0) {
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                [pb setString:recognized forType:NSPasteboardTypeString];
                NSString *preview = recognized;
                if (recognized.length > 40) {
                    NSRange range = [recognized rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 40)];
                    preview = [[recognized substringWithRange:range] stringByAppendingString:@"…"];
                }
                halo_native_notify("已识别并复制文字", preview.UTF8String ?: "");
            } else {
                halo_native_notify("未识别到文字", "所选图片内没有清晰文本");
            }
        });
    });
}

- (void)shelfDidTranslateItem:(HaloShelfItem *)item {
    if (!item || item.path.length == 0) return;
    NSString *path = [item.path copy];
    NSPoint mouse = [NSEvent mouseLocation];
    [self closeShelfAnimated:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char *raw = halo_ocr_recognize_file(path.UTF8String);
        NSString *recognized = raw ? [[NSString stringWithUTF8String:raw] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
        if (raw) halo_ocr_free(raw);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (recognized.length > 0) {
                halo_apple_translate_show(recognized.UTF8String, mouse.x, mouse.y);
            } else {
                halo_native_notify("未识别到可翻译文字", "所选图片内没有清晰文本");
            }
        });
    });
}

- (void)shelfDidAskGeminiItem:(HaloShelfItem *)item {
    if (!item || item.path.length == 0) return;
    NSString *path = [item.path copy];
    [self closeShelfAnimated:YES];
    halo_ai_send_image_path(path.UTF8String, "请帮我解读这张图片里的内容：");
}

- (void)shelfDidClickClose {
    [self closeShelfAnimated:YES];
}

- (void)shelfDidRemoveItemId:(NSString *)itemId {
    if (itemId.length == 0) return;
    NSUInteger idx = [_items indexOfObjectPassingTest:^BOOL(HaloShelfItem *obj, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        return [obj.itemId isEqualToString:itemId];
    }];
    if (idx == NSNotFound) return;

    HaloShelfItem *it = _items[idx];
    if (it.path.length > 0) {
        NSString *itemDir = [it.path stringByDeletingLastPathComponent];
        if (HaloIsSafeShelfItemDir(itemDir)) {
            [[NSFileManager defaultManager] removeItemAtPath:itemDir error:nil];
        }
    }
    [_items removeObjectAtIndex:idx];
    [self savePersistedItems];

    NSScreen *screen = HaloPreferredNotchScreen();
    HaloNotchGeometry g = HaloComputeNotchGeometry(screen);
    [self refreshShellViewWithNotchHeight:(g.hasHardwareNotch ? g.notchRect.size.height : kDefaultNotchH)];
}

- (void)shelfDidAirDropItem:(HaloShelfItem *)item {
    if (item.path.length == 0) return;
    [self sendViaAirDrop:@[[NSURL fileURLWithPath:item.path]]];
}

- (void)shelfDidShareToAlbumItem:(HaloShelfItem *)item {
    if (item.path.length == 0) return;
    [self sendToSharedAlbumAtPath:item.path deleteAfter:NO];
}

- (void)onPickLocalFilesToStage:(id)sender {
    (void)sender;
    _continuityActive = NO;
    [self closeShelfAnimated:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.allowsMultipleSelection = YES;
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = YES;
        panel.prompt = @"放入暂存";
        [panel beginWithCompletionHandler:^(NSModalResponse result) {
            if (result == NSModalResponseOK && panel.URLs.count > 0) {
                [self stageURLs:panel.URLs];
            }
        }];
    });
}

- (void)shelfDidClickContinuityCameraFromView:(NSView *)anchorView {
    if (!anchorView || !_shelfPanel || !_shellView) return;
    _continuityActive = YES;
    [NSApp activateIgnoringOtherApps:YES];
    [_shelfPanel makeKeyAndOrderFront:nil];
    [_shelfPanel makeFirstResponder:_shellView];

    NSRect btnInWin = [anchorView convertRect:anchorView.bounds toView:nil];
    NSPoint winPt = NSMakePoint(NSMinX(btnInWin), MAX(2.0, NSMinY(btnInWin) - 4.0));

    // 等待 80ms 让 Accessory 应用完成 WindowServer 激活并退出按钮点击追踪，
    // 再通过 `popUpContextMenu:withEvent:forView:` 弹出上下文菜单，确保 AppKit 稳定注入
    // 「从 iPhone 或 iPad 导入 → 拍照 / 扫描文稿 / 添加速绘」。
    __weak HaloNotchShelfController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        HaloNotchShelfController *strong = weakSelf;
        if (!strong || !strong->_shelfOpen || !strong->_shelfPanel || !strong->_shellView) {
            if (strong) strong->_continuityActive = NO;
            return;
        }
        [strong->_shelfPanel makeKeyAndOrderFront:nil];
        [strong->_shelfPanel makeFirstResponder:strong->_shellView];

        NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
        menu.autoenablesItems = YES;
        menu.allowsContextMenuPlugIns = YES;
        NSMenuItem *localPick = [[NSMenuItem alloc] initWithTitle:@"从本机选择文件放入暂存…"
                                                           action:@selector(onPickLocalFilesToStage:)
                                                    keyEquivalent:@""];
        localPick.target = strong;
        [menu addItem:localPick];

        NSEvent *ctxEvent = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
                                               location:winPt
                                          modifierFlags:0
                                              timestamp:NSProcessInfo.processInfo.systemUptime
                                           windowNumber:strong->_shelfPanel.windowNumber
                                                context:nil
                                            eventNumber:1
                                             clickCount:1
                                               pressure:1.0];
        [NSMenu popUpContextMenu:menu withEvent:ctxEvent forView:strong->_shellView];

        // 留出窗口让系统连续互通相机提示弹窗挂载（挂载后由 attachedSheet/modalWindow 守卫保持不收起）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            strong->_continuityActive = NO;
        });
    });
}

- (void)shelfDidReceiveContinuityFile:(NSString *)path isImage:(BOOL)isImage {
    _continuityActive = NO;
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return;

    if (isImage) {
        NSData *png = [NSData dataWithContentsOfFile:path];
        if (png.length > 0) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setData:png forType:NSPasteboardTypePNG];
        }
        halo_native_notify("已收到 iPhone 拍照", "已存入刘海暂存架与剪贴板，可直接 ⌘V 或拖出");
    } else {
        halo_native_notify("已收到 iPhone 扫描文档", "PDF 已存入刘海暂存架，拖出即可发给任意应用");
    }
    [self stageURLs:@[[NSURL fileURLWithPath:path]]];
}

- (void)shelfDidBeginDraggingOut {
    _draggingOut = YES;
}

- (void)shelfDidEndDraggingOut {
    _draggingOut = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self closeShelfAnimated:YES];
    });
}

@end

// ── C ABI 门面 ───────────────────────────────────────────────────────────

void halo_notch_shelf_set_enabled(bool enabled) {
    dispatch_block_t work = ^{
        [[HaloNotchShelfController shared] setEnabled:enabled ? YES : NO];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_notch_shelf_set_suppressed(bool suppressed) {
    dispatch_block_t work = ^{
        [[HaloNotchShelfController shared] setSuppressed:suppressed ? YES : NO];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_notch_shelf_stop(void) {
    dispatch_block_t work = ^{
        [[HaloNotchShelfController shared] stop];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

void halo_airdrop_file(const char *path_utf8) {
    if (!path_utf8 || path_utf8[0] == '\0') return;
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (path.length == 0) return;
        dispatch_block_t work = ^{
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
            [[HaloNotchShelfController shared] sendViaAirDrop:@[[NSURL fileURLWithPath:path]]];
        };
        if ([NSThread isMainThread]) {
            work();
        } else {
            dispatch_async(dispatch_get_main_queue(), work);
        }
    }
}

void halo_share_to_album_file(const char *path_utf8) {
    if (!path_utf8 || path_utf8[0] == '\0') return;
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (path.length == 0) return;
        dispatch_block_t work = ^{
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
            BOOL isTempIncoming = HaloIsPathStrictlyUnderDir(path, HaloShelfIncomingDir());
            [[HaloNotchShelfController shared] sendToSharedAlbumAtPath:path deleteAfter:isTempIncoming];
        };
        if ([NSThread isMainThread]) {
            work();
        } else {
            dispatch_async(dispatch_get_main_queue(), work);
        }
    }
}

void halo_notch_shelf_stage_file(const char *path_utf8, bool move_file) {
    if (!path_utf8 || path_utf8[0] == '\0') return;
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (path.length == 0) return;
        dispatch_block_t work = ^{
            [[HaloNotchShelfController shared] stageFileQuietlyAtPath:path moveFile:(move_file ? YES : NO)];
        };
        if ([NSThread isMainThread]) {
            work();
        } else {
            dispatch_async(dispatch_get_main_queue(), work);
        }
    }
}
