#import "STEditor.h"
#import "STShared.h"
#import "STFrame.h"
#import "STWatermark.h"
#import "STRecord.h"
#import "STIcons.h"
#import "STFreezeSelect.h"
#import <Photos/Photos.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <stdlib.h>
#include <errno.h>
#include <math.h>

// Editor-only preview cap. The source and final save remain full resolution; only the
// in-memory canvas/undo working copy is reduced to keep SpringBoard memory bounded.
static const size_t kSTEditorPreviewMaxSide = 8192; // 不降采样：编辑呈现与复制/保存同清晰度
// 工具布局：背景块严格正方形带圆弧，图标在块内水平垂直居中，文字在块正下方居中。
// 未选底砖 32×32、图标 22pt；选中底砖 42×42、图标 29pt，底边与未选齐平、向上
// 长高站起（故意效果），选中槽位同步加宽挤开左右邻居、间隙不变。
// 文字行选中前后位置不动，整排基线对齐。
// 工具行高 61pt：选中底砖 y=5..47、未选 y=15..47，文字 y=50..60（块下间距 3pt）。
// 相邻底砖间隙严格等距固定 6pt，不许贴合连体、不许有的宽有的窄：槽位宽=
// 该工具底砖边长+6，选中底砖 32→42 放大 10pt 时其槽位同步加宽 10pt，左右
// 邻居被挤开恰好放大增量，间隙全程（弹簧过冲含）恒为 6pt。总宽随选中增长
// 10pt（12 个工具未选 456/选中 466pt），超出工具栏内宽（≤384pt）由横向滚动容纳，
// 保底砖尺寸与等距间隙优先于一屏放全。按钮不裁切。
// 自定义图标优先（原色，不染色）；无自定义走内置双调 template。
static UIImage *STEditorResolvedIcon(NSString *name, CGFloat size) {
    UIImage *custom = STCustomButtonIcon(name);
    if (custom)
        return [custom imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    return STIconNamedSized(name, size);
}
static const CGFloat kSTToolIconSize = 22.0;
static const CGFloat kSTToolSelectedIconSize = 29.0;
static const CGFloat kSTToolTileSize = 32.0;
static const CGFloat kSTToolSelectedTileSize = 42.0;
static const CGFloat kSTToolTileGap = 6.0; // 相邻底砖固定等距间隙
static const CGFloat kSTToolSlotHeight = 61.0;
static const CGFloat kSTToolCaptionHeight = 10.0;
static const CGFloat kSTToolCaptionGap = 3.0; // 背景块下沿到文字
// 透明底必须保留：带 alpha 的图一律 opaque=NO 且不垫黑，否则区域套壳的透明
// 空白在编辑呈现/复制/保存里会变黑，与套壳直出不一致。无 alpha 才走 opaque 快路径。
static BOOL STEditorImageHasAlpha(UIImage *image) {
    CGImageRef cg = image.CGImage;
    if (!cg) return NO;
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(cg);
    return alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst &&
           alpha != kCGImageAlphaNoneSkipLast;
}
static UIImage *STEditorPreviewImage(UIImage *image) {
    CGImageRef cg = image.CGImage;
    if (!cg) return image;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    size_t longest = MAX(w, h);
    if (!longest || longest <= kSTEditorPreviewMaxSide) return image;
    CGFloat factor = (CGFloat)kSTEditorPreviewMaxSide / (CGFloat)longest;
    CGSize target = CGSizeMake(MAX(1.0, floor((CGFloat)w * factor)), MAX(1.0, floor((CGFloat)h * factor)));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0; format.opaque = !STEditorImageHasAlpha(image);
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
}

// 已编码的 PNG 直接落盘：套壳/裁切在后台只编码一次，临时文件与保存/复制
// 复用同一份数据，不再二次 UIImagePNGRepresentation。
static NSString *STEditorWriteTempPNGData(NSData *data) {
    if (!data.length) return nil;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STEditorFull_%@.png", NSUUID.UUID.UUIDString]];
    return [data writeToFile:path atomically:YES] ? path : nil;
}
static NSString *STEditorWriteTempPNG(UIImage *image) {
    if (!image.CGImage) return nil;
    return STEditorWriteTempPNGData(UIImagePNGRepresentation(image));
}
// 交付时快速编码（保存专用）：后台主动 PNG 编码真机实证 5-11 秒
// 且取消套壳后仍堆积，故套壳后台只算全图、绝不编码；保存时才
// 编码一次。不透明图走 JPEG 最高质量（编码快、视觉无损），
// 带透明（区域套壳透明空白）必须 PNG 保 alpha，走 ImageIO 直出。
static NSData *STEditorFastEncodeImage(UIImage *image) {
    if (!image.CGImage) return nil;
    if (!STEditorImageHasAlpha(image))
        return UIImageJPEGRepresentation(image, 1.0) ?:
            UIImagePNGRepresentation(image);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    if (!dest) return UIImagePNGRepresentation(image);
    CGImageDestinationAddImage(dest, image.CGImage, NULL);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && data.length ? data : UIImagePNGRepresentation(image);
}
// 临时文件扩展名按数据魔数选（JPEG/PNG 混存缓存不串格式）。
static NSString *STEditorWriteTempImageData(NSData *data) {
    if (!data.length) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    BOOL jpeg = data.length > 2 && bytes[0] == 0xFF && bytes[1] == 0xD8;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STEditorFull_%@.%@",
            NSUUID.UUID.UUIDString, jpeg ? @"jpg" : @"png"]];
    return [data writeToFile:path atomically:YES] ? path : nil;
}
static void STEditorRemoveTempFile(NSString *path) {
    if (path.length) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

// ---------------------------------------------------------------- 套壳素材缓存
// 壳图+quad 由 STFrame 多条 LRU 缓存预解码持有（切换素材来回不重复
// 解码），套壳与预热共用。合成仍走 STComposite/STCompositeRegion，与
// applyOnce 完全同一路径（区域居中 aspect-fit / 整屏 cfg 合成不变）。
static NSLock *STEditorShellCacheLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
// 壳图本体由 STFrame 多条 LRU 缓存持有（预解码，切换素材不重复解码）；
// 这里只记上次 prepare 过的指针：readOverlayImage 命中缓存仅 open+fstat+
// 查表，指针不变即已解码图直接用，换素材/同 id 重导入指针变化才重新
// prepare。不再用 identifier+TTL 猜新鲜度（旧版 60 秒过期必重读、
// 同 id 重导入 60 秒内还可能用旧壳）。
static UIImage *gSTEditorPreparedShell;
static BOOL STEditorCachedShell(STActiveFrame *selection, UIImage **outImage, STQuad *outQuad) {
    UIImage *shell = nil;
    STQuad quad;
    if (![selection readOverlayImage:&shell quad:&quad] || !shell.CGImage) return NO;
    NSLock *lock = STEditorShellCacheLock();
    [lock lock];
    if (shell != gSTEditorPreparedShell) {
        UIImage *prepared = shell;
        if ([shell respondsToSelector:@selector(prepareForDisplay)])
            prepared = [shell performSelector:@selector(prepareForDisplay)] ?: shell;
        gSTEditorPreparedShell = prepared;
    }
    shell = gSTEditorPreparedShell;
    [lock unlock];
    if (outImage) *outImage = shell;
    if (outQuad) *outQuad = quad;
    return YES;
}
static void STEditorClearShellCache(void) {
    NSLock *lock = STEditorShellCacheLock();
    [lock lock];
    gSTEditorPreparedShell = nil;
    [lock unlock];
}
static UIImage *STEditorApplyFrame(STActiveFrame *selection, UIImage *image, BOOL region) {
    UIImage *shell = nil;
    STQuad quad;
    if (STEditorCachedShell(selection, &shell, &quad)) {
        STScrollshotLayout layout;
        UIImage *output = STScrollshotLayoutForIdentifier(
                selection.identifier,
                CGSizeMake(CGImageGetWidth(shell.CGImage),
                           CGImageGetHeight(shell.CGImage)), &layout)
            ? STCompositeScrollshot(image, shell, quad, region, layout)
            : (region ? STCompositeRegion(image, shell, quad)
                      : STComposite(image, shell, quad));
        if (output) return output;
    }
    return [selection applyOnce:image region:region]; // 缓存路径失败回退原路径
}

// CFG 解码在 FrameDocument 里（与 STFrame/设置页同一实现），头文件
// 未随 STFrame.h 导出，这里按现有调用点声明：NSData + 壳像素宽高
// -> quad，metadata/reason 可传 NULL。
FOUNDATION_EXPORT BOOL STDecodeConfig(NSData *cfg, double width, double height,
                                     STQuad *outQuad,
                                     NSDictionary **outMetadata,
                                     NSString **outReason);

// 按 identifier 在本进程内直接读素材解析壳图+quad，不写共享目录。
// 背景：STSetSelectedFrame 把 PNG+CFG 打包发布到
// <jbroot>/Library/Application Support/ScreenshotTools/active.stf
// 供截图服务等其他进程读；编辑器跑在 SpringBoard（或前台 App），
// 该目录不在其沙盒可写范围，mkstemp 直接 EPERM(1)，旧逻辑于是
// 选素材必报「无法写入套壳共享目录（1）」并放弃切换。但编辑器
// 合成本来只需要壳图+quad（STComposite），素材文件在素材根
// /var/mobile/ScreenshotTools 下本进程可读——发布只是为了同步
// 全局选择，不该是本次套壳的前置条件。故：先本地解析直接套，
// 发布降为尽力而为的全局同步，失败只记日志、不提示，不挡切换。
static BOOL STEditorResolveFrameShell(NSString *identifier,
                                      UIImage **outShell, STQuad *outQuad,
                                      NSString **outError) {
    if (outShell) *outShell = nil;
    if (!identifier.length) {
        if (outError) *outError = @"请选择一套有效素材。";
        return NO;
    }
    if ([identifier isEqualToString:ST_BUILTIN_ID]) {
        UIImage *shell = nil;
        STQuad quad;
        if (STBuiltinFrameShell(&shell, &quad) && shell.CGImage) {
            if (outShell) *outShell = shell;
            if (outQuad) *outQuad = quad;
            return YES;
        }
        if (outError) *outError = @"内置套壳素材无法读取，请重新选择。";
        return NO;
    }
    // 自有素材：素材根文件夹里的 PNG+CFG，与 STSetSelectedFrame 同源。
    NSURL *folder = STFrameFolder(identifier);
    NSData *png = nil, *cfg = nil;
    if (folder && STReadFrameFolder(folder, &png, &cfg)) {
        // 先吃后台预缓存（mmap 不解 PNG）；没缓存现解一次并落盘，
        // 下次切换直接命中，不用等全扫。
        UIImage *shell = STDecodedCachedShell(identifier, png);
        if (!shell) {
            shell = STReadPNG(png, 0);
            if (shell) STCacheDecodedShell(identifier, png, shell);
        }
        STQuad quad;
        if (shell && STDecodeConfig(cfg, shell.size.width,
                                    shell.size.height, &quad, NULL, NULL)) {
            if (outShell) *outShell = shell;
            if (outQuad) *outQuad = quad;
            return YES;
        }
        if (outError) *outError = @"这套 PNG 或 CFG 不完整或不匹配，未切换。请重新导入。";
        return NO;
    }
    // 长截图素材：manifest 平铺 PNG + screen 矩形即 quad 四角
    // （与 STFrame 内 STReadScrollshotFrame 同口径：manifest size
    // 与 PNG 实际像素不一致时 screen 按比例换算）。
    for (NSDictionary *item in STScrollshotFrameItems()) {
        if (![item[@"id"] isEqualToString:identifier]) continue;
        NSString *pngPath = item[@"pngPath"];
        NSData *data = pngPath.length
            ? STReadFile([NSURL fileURLWithPath:pngPath], ST_PNG_LIMIT) : nil;
        UIImage *shell = data.length
            ? STDecodedCachedShell(identifier, data) : nil;
        if (!shell && data.length) {
            shell = STReadPNG(data, 0);
            if (shell) STCacheDecodedShell(identifier, data, shell);
        }
        NSArray *sizeArr = [item[@"size"] isKindOfClass:NSArray.class]
            ? item[@"size"] : nil;
        NSArray *screen = [item[@"screen"] isKindOfClass:NSArray.class]
            ? item[@"screen"] : nil;
        if (shell && sizeArr.count >= 2 && screen.count >= 4) {
            double mw = [sizeArr[0] doubleValue];
            double mh = [sizeArr[1] doubleValue];
            if (mw > 0 && mh > 0) {
                double sx = shell.size.width / mw;
                double sy = shell.size.height / mh;
                double x0 = [screen[0] doubleValue] * sx;
                double y0 = [screen[1] doubleValue] * sy;
                double x1 = [screen[2] doubleValue] * sx;
                double y1 = [screen[3] doubleValue] * sy;
                STQuad quad = {{{x0, y0}, {x1, y0}, {x1, y1}, {x0, y1}}};
                if (STValidQuad(quad, shell.size.width, shell.size.height)) {
                    if (outShell) *outShell = shell;
                    if (outQuad) *outQuad = quad;
                    return YES;
                }
            }
        }
        if (outError) *outError = @"这套长截图素材不完整，未切换。请重新导入。";
        return NO;
    }
    if (outError) *outError = @"这套素材文件夹里缺少 PNG 或 CFG，未切换。";
    return NO;
}

static UIImage *STEditorApplyShell(UIImage *shell, STQuad quad,
                                   UIImage *image, BOOL region,
                                   NSString *identifier) {
    if (!shell.CGImage || !image.CGImage) return nil;
    STScrollshotLayout layout;
    if (STScrollshotLayoutForIdentifier(identifier,
            CGSizeMake(CGImageGetWidth(shell.CGImage),
                       CGImageGetHeight(shell.CGImage)), &layout))
        return STCompositeScrollshot(image, shell, quad, region, layout);
    return region ? STCompositeRegion(image, shell, quad)
                  : STComposite(image, shell, quad);
}

// ---------------------------------------------------------------- 套壳小图预览
// 全分辨率合成（壳图可达数千像素 + CI 透视 + 水印像素循环）是套壳
// 约 3 秒的主因，预览先出也救不了——预览本身就是全图。改：套壳先
// 用显示尺寸小图合成预览立即上屏解锁，全分辨率合成+PNG 后台补，
// 保存/复制时等全图（不降质）。STComposite 输出尺寸由壳图决定
//（scale 下限 1），只缩截图不够，必须壳图+quad 同比缩小，截图再
// 缩到 quad 框内，输出宽 ≈ maxWidth。
static UIImage *STEditorDownscaleImage(UIImage *image, CGFloat maxWidth,
                                       CGFloat maxHeight) {
    CGImageRef cg = image.CGImage;
    if (!cg) return image;
    CGFloat w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w <= 0 || h <= 0) return image;
    CGFloat factor = 1.0;
    if (maxWidth > 0) factor = MIN(factor, maxWidth / w);
    if (maxHeight > 0) factor = MIN(factor, maxHeight / h);
    if (factor >= 1.0) return image;
    CGSize target = CGSizeMake(MAX(1.0, floor(w * factor)),
                               MAX(1.0, floor(h * factor)));
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = !STEditorImageHasAlpha(image); // 透明底保留，不垫黑
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }] ?: image;
}

static UIImage *STEditorApplyFramePreview(STActiveFrame *selection,
                                          UIImage *shell, STQuad quad,
                                          UIImage *image, BOOL region,
                                          CGFloat maxWidth,
                                          NSString *identifier) {
    if (!shell.CGImage || maxWidth <= 0) {
        UIImage *output = STEditorApplyFrame(selection, image, region);
        return STEditorDownscaleImage(output, maxWidth, 0);
    }
    CGFloat shellW = CGImageGetWidth(shell.CGImage);
    CGFloat shellH = CGImageGetHeight(shell.CGImage);
    // 横屏图套竖屏壳时合成层会把壳转横，预览输出宽由壳高决定；
    // 按壳高限宽，免预览比目标宽大一截、合成更慢。
    BOOL landscapeMismatch = image.size.width > image.size.height * 1.15 &&
                             shellH > shellW * 1.15;
    CGFloat factor = MIN(1.0, maxWidth /
        MAX(1.0, landscapeMismatch ? shellH : shellW));
    UIImage *smallShell = STEditorDownscaleImage(
        shell, MAX(1.0, shellW * factor), MAX(1.0, shellH * factor));
    // 以实际缩小比缩放 quad（floor 取整后与目标宽略有出入）。
    CGFloat actual = smallShell.CGImage
        ? (CGFloat)CGImageGetWidth(smallShell.CGImage) / MAX(1.0, shellW)
        : factor;
    STQuad smallQuad = quad;
    double minX = quad.p[0].x, maxX = quad.p[0].x;
    double minY = quad.p[0].y, maxY = quad.p[0].y;
    for (int i = 0; i < 4; i++) {
        smallQuad.p[i].x = quad.p[i].x * actual;
        smallQuad.p[i].y = quad.p[i].y * actual;
        minX = MIN(minX, quad.p[i].x); maxX = MAX(maxX, quad.p[i].x);
        minY = MIN(minY, quad.p[i].y); maxY = MAX(maxY, quad.p[i].y);
    }
    // 长截图素材预览与全图同口径：layout 按小壳实际缩小比缩放。
    STScrollshotLayout layout;
    BOOL isScrollshot = STScrollshotLayoutForIdentifier(identifier,
        CGSizeMake(shellW, shellH), &layout);
    if (isScrollshot) {
        layout.stripY *= actual; layout.stripH *= actual;
        layout.topCut *= actual; layout.bottomCut *= actual;
    }
    // 壳自适应预览：内容贴满屏幕区宽、壳身延伸，截图只按屏幕区宽
    // 缩（高随比例走），输出宽正好 maxWidth；按 quad 框高封顶会把
    // 截图再缩一截、预览输出比目标宽小一圈上屏发糊。
    BOOL adapted = isScrollshot && !region &&
        STScrollshotAdaptedQuadNormalized(
            image.size,
            CGSizeMake(CGImageGetWidth(smallShell.CGImage),
                       CGImageGetHeight(smallShell.CGImage)),
            smallQuad, layout, NULL);
    // 截图缩到 quad 框内：STComposite 的 scale=max(shotW/qw,shotH/qh)
    // 下限 1，截图大于 quad 会把输出再放大回全尺寸。
    UIImage *smallShot = STEditorDownscaleImage(
        image, MAX(1.0, (maxX - minX) * actual),
        adapted ? 0 : MAX(1.0, (maxY - minY) * actual));
    UIImage *output = isScrollshot
        ? STCompositeScrollshot(smallShot, smallShell, smallQuad,
                                region, layout)
        : (region ? STCompositeRegion(smallShot, smallShell, smallQuad)
                  : STComposite(smallShot, smallShell, smallQuad));
    if (output) return output;
    // selection 可为 nil（本地解析素材、未发布共享目录）：直接用
    // 原壳图+quad 全尺寸合成再缩小，不依赖 active.stf。
    output = selection ? STEditorApplyFrame(selection, image, region)
                       : STEditorApplyShell(shell, quad, image, region,
                                            identifier);
    return STEditorDownscaleImage(output, maxWidth, 0);
}

// 水印加载内部是无锁全局缓存：编辑器侧（预热/套壳）串行化调用，避免并发竞态。
static UIImage *STEditorWatermarkImage(void) {
    NSLock *lock = STEditorShellCacheLock();
    [lock lock];
    UIImage *image = STWatermarkLoadImage();
    [lock unlock];
    return image;
}

void STEditorPrewarm(void) {
    static BOOL warming;
    NSLock *lock = STEditorShellCacheLock();
    [lock lock];
    if (warming) { [lock unlock]; return; } // 合并重复预热
    warming = YES;
    [lock unlock];
    // 图标缓存非线程安全，主线程异步预渲染编辑器工具图标（不阻塞调用方）。
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSString *name in @[@"mkMove", @"mkDoodle", @"mkArrow", @"mkMosaic", @"mkRect",
                                 @"mkHighlight", @"mkText", @"mkMagnifier", @"mkEditCrop",
                                 @"mkUndo", @"mkRedo", @"mkCopy"])
            (void)STIconNamedSized(name, kSTToolIconSize); // 与 refreshToolButtons 实际图标尺寸一致，预热才命中缓存
        // 选中态放大到 29pt 的样式工具图标一并预热，选中瞬间不现渲染大图。
        for (NSString *name in @[@"mkMove", @"mkDoodle", @"mkArrow", @"mkMosaic", @"mkRect",
                                 @"mkHighlight", @"mkText", @"mkMagnifier"])
            (void)STIconNamedSized(name, kSTToolSelectedIconSize);
        (void)STIconNamedSized(@"editorFrame", 15.0);
        (void)STIconNamedSized(@"editorCheck", 15.0);
        (void)STIconNamedSized(@"mkSave", 15.0);
        (void)STIconNamedSized(@"mkCancel", 15.0);
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            STActiveFrame *selection = [STActiveFrame openWithError:NULL];
            if (selection) {
                UIImage *shell = nil;
                STQuad quad;
                (void)STEditorCachedShell(selection, &shell, &quad);
                // 区域套壳素材单独选时一并预热，区域图编辑点
                // 套壳不现解码（未单独选时打开的是全屏那套，
                // 重复调用命中缓存）。
                STActiveFrame *regionSelection =
                    [STActiveFrame openRegionWithError:NULL];
                if (regionSelection)
                    (void)STEditorCachedShell(regionSelection,
                                              &shell, &quad);
            } else {
                // 无已选素材时套壳会回退内置壳，预热它即可；不改动选择文件。
                UIImage *shell = nil;
                STQuad quad;
                if (STBuiltinFrameShell(&shell, &quad) && shell)
                    if ([shell respondsToSelector:@selector(prepareForDisplay)]) (void)[shell performSelector:@selector(prepareForDisplay)];
            }
            // 合成管线预跑小图：CIContext/CIPerspectiveTransform 首次创建与
            // 着色器编译提前在后台完成，点套壳时只剩真图合成。
            {
                UIGraphicsImageRenderer *warmRenderer =
                    [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(64, 64)];
                UIImage *warm = [warmRenderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                    [UIColor.grayColor setFill];
                    UIRectFill(CGRectMake(0, 0, 64, 64));
                }];
                UIImage *warmShell = nil; STQuad warmQuad;
                if (selection && STEditorCachedShell(selection, &warmShell, &warmQuad))
                    (void)STComposite(warm, warmShell, warmQuad);
                else if (STBuiltinFrameShell(&warmShell, &warmQuad) && warmShell)
                    (void)STComposite(warm, warmShell, warmQuad);
            }
            if (STWatermarkShotEnabled() && STWatermarkFrameEnabled() && STWatermarkReady()) {
                UIImage *watermark = STEditorWatermarkImage(); // 内部按路径+mtime 缓存
                if (watermark && [watermark respondsToSelector:@selector(prepareForDisplay)]) (void)[watermark performSelector:@selector(prepareForDisplay)];
            }
            NSLock *doneLock = STEditorShellCacheLock();
            [doneLock lock];
            warming = NO;
            [doneLock unlock];
        }
    });
}

static UIImage *STEditorLoadFullImage(NSString *path, UIImage *fallback) {
    UIImage *image = path.length ? [UIImage imageWithContentsOfFile:path] : nil;
    return image.CGImage ? image : fallback;
}

// ---------------------------------------------------------------- palette & geometry
// Tool identifiers follow StayShot Edit 1.6.1's markup editor:
// arrow / doodle / mosaic / rectangle / highlight, plus undo / copy actions.
typedef NS_ENUM(NSInteger, STTool) {
    STToolArrow = 0,
    STToolDoodle = 1,
    STToolMosaic = 2,
    STToolRectangle = 3,
    STToolHighlight = 4,
    STToolText = 5,
    STToolMagnifier = 6,
    STToolUndo = 7,
    STToolRedo = 8,
    STToolCopy = 9,
    STToolCrop = 10,
    STToolMove = 11 // 移动：单指 360 度自由拖动画布查看，不落笔
};

static inline BOOL STToolIsStyleTool(STTool tool) {
    return tool >= STToolArrow && tool <= STToolMagnifier;
}

// 可选中站起的工具：样式工具 + 移动（移动无样式面板，但选中态/底砖/让位
// 与样式工具完全一致）。
static inline BOOL STToolIsSelectableTool(STTool tool) {
    return STToolIsStyleTool(tool) || tool == STToolMove;
}

// 每工具专属主色：底砖=主色 16% 半透明、字形=主色双调（与设置页同风格），
// 不再统一灰底灰图。选中底砖加深到 34% 并描主色边，图标颜色不变。
static UIColor *STToolAccentColor(NSInteger code) {
    switch (code) {
        case STToolArrow:     return [UIColor colorWithRed:0.77 green:0.0 blue:0.0 alpha:1.0]; // 深红 #C40000，底砖16%半透明呈浅红
        case STToolDoodle:    return UIColor.systemOrangeColor;
        case STToolMosaic:    return UIColor.systemPurpleColor;
        case STToolRectangle: return UIColor.systemBlueColor;
        case STToolHighlight: return [UIColor colorWithRed:0.92 green:0.65 blue:0.0 alpha:1.0];
        case STToolText:      return [UIColor colorWithRed:0.0 green:0.62 blue:0.62 alpha:1.0];
        case STToolMagnifier: return UIColor.systemIndigoColor;
        case STToolCrop:      return UIColor.systemGreenColor;
        case STToolMove:      return [UIColor colorWithRed:0.90 green:0.30 blue:0.55 alpha:1.0]; // 粉色，与其他工具区分
        case STToolCopy:      return [UIColor colorWithRed:0.15 green:0.62 blue:0.95 alpha:1.0];
        case STToolUndo:
        case STToolRedo:      return [UIColor colorWithRed:0.42 green:0.50 blue:0.62 alpha:1.0];
        default:              return UIColor.systemBlueColor;
    }
}

typedef NS_ENUM(NSInteger, STAnnotationKind) {
    STAnnotationKindArrow = 0,
    STAnnotationKindBrush = 1,
    STAnnotationKindShape = 2,
    STAnnotationKindMosaic = 3,
    STAnnotationKindRectangle = 4,
    STAnnotationKindHighlight = 5,
    STAnnotationKindText = 6,
    STAnnotationKindMagnifier = 7
};

typedef NS_ENUM(NSInteger, STShapeKind) {
    STShapeKindLine = 0,
    STShapeKindRectangle = 1,
    STShapeKindEllipse = 2
};

static UIColor *STEditorColorHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0 alpha:alpha];
}

static UIColor *STEditorAccentColor(void) { return STEditorColorHex(0xFA5151, 1.0); }

static CGFloat STEditorBaseLineWidth(STTool tool) {
    switch (tool) {
        case STToolArrow: return 2.8;
        case STToolDoodle: return 3.4;
        case STToolRectangle: return 2.6;
        default: return 3.0;
    }
}

static CGFloat STEditorBaseFontSize(STTool tool) {
    (void)tool;
    return 21.0;
}

static inline CGPoint STPointToCanvas(CGPoint normalized, CGSize size) {
    return CGPointMake(normalized.x * size.width, normalized.y * size.height);
}

static inline CGPoint STPointToNormalized(CGPoint point, CGSize size) {
    if (size.width <= 0 || size.height <= 0) return CGPointZero;
    return CGPointMake(point.x / size.width, point.y / size.height);
}

static CGRect STRectToCanvas(CGRect rect, CGSize size) {
    rect = CGRectStandardize(rect);
    return CGRectMake(rect.origin.x * size.width, rect.origin.y * size.height,
                      rect.size.width * size.width, rect.size.height * size.height);
}

static CGRect STRectToNormalized(CGRect rect, CGSize size) {
    rect = CGRectStandardize(rect);
    if (size.width <= 0 || size.height <= 0) return CGRectZero;
    return CGRectMake(rect.origin.x / size.width, rect.origin.y / size.height,
                      rect.size.width / size.width, rect.size.height / size.height);
}

// 显示缩放钳制：捏合范围 1/6–8，尺寸补偿一律按此口径，异常值回 1。
static inline CGFloat STEditorClampedZoom(CGFloat zoom) {
    if (!isfinite(zoom) || zoom <= 0) return 1.0;
    return MAX(1.0 / 6.0, MIN(8.0, zoom));
}

// 标注尺寸是图像坐标固定值（夕熙定，撤销 #435 的屏幕恒定）：滑杆值
// 就是原图上的真实大小，不除以当前显示缩放——8x 画的箭头在屏幕上
// 就显得粗（所见即所得），缩回全图与滑杆一致，保存渲染同口径。
// 只有把手/热区/裁切框等屏幕 UI 才按缩放反比保持固定屏幕尺寸。
static inline CGFloat STNormalizedWidthForTool(STTool tool, CGFloat thicknessScale, CGSize canvas) {
    CGFloat minSide = MAX(1.0, MIN(canvas.width, canvas.height));
    return STEditorBaseLineWidth(tool) * thicknessScale / minSide;
}


// Average-color sampler used for mosaic cells (StayShot samples the source image per cell).
@interface STEditorImageSampler : NSObject
- (instancetype)initWithImage:(UIImage *)image;
- (UIColor *)averageColorInNormalizedRect:(CGRect)normalizedRect;
@end

@implementation STEditorImageSampler {
    uint8_t *_pixelData;
    size_t _pixelWidth, _pixelHeight, _bytesPerRow;
}

- (instancetype)initWithImage:(UIImage *)image {
    if ((self = [super init])) {
        CGImageRef cg = image.CGImage;
        if (!cg) return self;
        // 降采样：取色只需平均值，不再为整张全尺寸图分配 w*h*4 裸像素缓冲（1290x2796 约 14.4MB）。
        size_t srcW = CGImageGetWidth(cg), srcH = CGImageGetHeight(cg);
        if (!srcW || !srcH) return self;
        const size_t kSTSamplerMaxSide = 512;
        double factor = MIN(1.0, (double)kSTSamplerMaxSide / (double)MAX(srcW, srcH));
        _pixelWidth = MAX((size_t)1, (size_t)lround(srcW * factor));
        _pixelHeight = MAX((size_t)1, (size_t)lround(srcH * factor));
        _bytesPerRow = _pixelWidth * 4;
        if (!_pixelWidth || !_pixelHeight) return self;
        _pixelData = calloc(_pixelHeight, _bytesPerRow);
        if (!_pixelData) { _pixelWidth = _pixelHeight = _bytesPerRow = 0; return self; }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(_pixelData, _pixelWidth, _pixelHeight, 8, _bytesPerRow, cs,
                                                     kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (context) {
            CGContextTranslateCTM(context, 0, _pixelHeight);
            CGContextScaleCTM(context, 1, -1);
            CGContextDrawImage(context, CGRectMake(0, 0, _pixelWidth, _pixelHeight), cg);
            CGContextRelease(context);
        } else {
            free(_pixelData);
            _pixelData = NULL;
            _pixelWidth = _pixelHeight = _bytesPerRow = 0;
        }
    }
    return self;
}

- (void)dealloc {
    if (_pixelData) free(_pixelData);
}

- (UIColor *)averageColorInNormalizedRect:(CGRect)normalizedRect {
    if (!_pixelData || !_pixelWidth || !_pixelHeight) return nil;
    CGRect r = CGRectIntersection(CGRectStandardize(normalizedRect), CGRectMake(0, 0, 1, 1));
    if (CGRectIsEmpty(r)) return nil;
    size_t x0 = (size_t)floor(CGRectGetMinX(r) * _pixelWidth);
    size_t y0 = (size_t)floor(CGRectGetMinY(r) * _pixelHeight);
    size_t x1 = (size_t)ceil(CGRectGetMaxX(r) * _pixelWidth);
    size_t y1 = (size_t)ceil(CGRectGetMaxY(r) * _pixelHeight);
    x0 = MIN(x0, _pixelWidth - 1);
    y0 = MIN(y0, _pixelHeight - 1);
    x1 = MAX(x0 + 1, MIN(x1, _pixelWidth));
    y1 = MAX(y0 + 1, MIN(y1, _pixelHeight));
    size_t step = MAX((size_t)1, (size_t)sqrt((double)((x1 - x0) * (y1 - y0)) / 256.0));
    uint64_t rr = 0, gg = 0, bb = 0, aa = 0, count = 0;
    for (size_t y = y0; y < y1; y += step) {
        for (size_t x = x0; x < x1; x += step) {
            uint8_t *p = _pixelData + y * _bytesPerRow + x * 4;
            rr += p[0]; gg += p[1]; bb += p[2]; aa += p[3];
            count++;
        }
    }
    if (!count) return nil;
    CGFloat a = (CGFloat)aa / (255.0 * count);
    if (a <= 0.001) return UIColor.clearColor;
    CGFloat scale = 1.0 / a;
    return [UIColor colorWithRed:MIN(1.0, (CGFloat)rr / (255.0 * count) * scale)
                           green:MIN(1.0, (CGFloat)gg / (255.0 * count) * scale)
                            blue:MIN(1.0, (CGFloat)bb / (255.0 * count) * scale)
                           alpha:a];
}

@end

// ---------------------------------------------------------------- annotation model
@interface STEditorAnnotation : NSObject <NSCopying>
// 稳定身份：复制/映射/快照全程不变。套壳前快照与画布里同一标注
// 各有一份时，切换合并靠它认出是同一条并去重——旧逻辑只靠
// annotationsCarriedThroughFrame 标记判断整批是否重复，标记与
// 实际标注来源一旦不一致（高亮烘过/恢复快照/取消再套），同一
// 高亮会被合并两份：新壳上一个洞跟随内容、一个洞残留在旧位置，
// 看着像旧高亮区域没清掉。重绘面纱治不了，身份去重才治本。
@property(nonatomic,copy) NSString *identifier;
@property(nonatomic) STAnnotationKind kind;
@property(nonatomic) STShapeKind shapeKind;
@property(nonatomic,strong) UIColor *color;
@property(nonatomic) CGFloat lineWidth; // normalized by min(canvas side)
@property(nonatomic) CGFloat thicknessScale;
@property(nonatomic) CGPoint start; // normalized
@property(nonatomic) CGPoint end;   // normalized
@property(nonatomic) CGRect rect;   // normalized, standardized
@property(nonatomic,strong) NSMutableArray<NSValue *> *points; // normalized CGPoint
@property(nonatomic) NSInteger sequenceNumber;
@property(nonatomic,copy) NSString *text;
@property(nonatomic) CGFloat strength; // highlight darkness alpha / magnifier zoom (B 相对 A 的放大倍数)
@property(nonatomic) BOOL magnifierCircle; // magnifier 圆形样式（A/B 固定正圆不可拉椭圆），默认方形
@property(nonatomic) CGFloat magnifierHandleAngle; // 圆形 B 区单点在圆边上的角度（编辑态，拖动跟手指绕圈；不进保存图）
@property(nonatomic) CGFloat radius; // magnifier: A 区宽度 pt（创建时）；rect=A 区，end=B 区中心（均归一化）
@property(nonatomic) CGFloat cornerRadius; // highlight corner radius, normalized
@property(nonatomic) CGFloat creationZoom; // 旧字段（#435 屏幕恒定口径）：新标注恒 1，尺寸不再随落笔缩放折算
@property(nonatomic) CGFloat creationMinSide; // 落笔时画布短边 pt，绘制绝对下限按渲染/画布比折算
// 脏区/测量缓存（不参与复制保存语义，copy 时一并带上免重算）
@property(nonatomic) CGRect cachedPointBounds; // 归一化点集包围盒
@property(nonatomic) NSUInteger cachedPointCount;
@property(nonatomic,copy) NSString *cachedTextMeasure;
@property(nonatomic) CGFloat cachedTextLineWidth;
@property(nonatomic) CGPoint cachedTextStart;
@property(nonatomic) CGSize cachedTextCanvasSize;
@property(nonatomic) CGRect cachedTextCanvasRect;
@end

@implementation STEditorAnnotation
- (instancetype)init {
    if ((self = [super init])) {
        _identifier = NSUUID.UUID.UUIDString;
        _color = UIColor.systemBlueColor;
        _points = [NSMutableArray array];
        _magnifierHandleAngle = M_PI_4; // 圆形 B 点默认右下 45°
    }
    return self;
}
- (id)copyWithZone:(NSZone *)zone {
    STEditorAnnotation *copy = [[[self class] allocWithZone:zone] init];
    copy.identifier = self.identifier; // 身份随复制走，合并去重认它
    copy.kind = self.kind;
    copy.shapeKind = self.shapeKind;
    copy.color = self.color;
    copy.lineWidth = self.lineWidth;
    copy.thicknessScale = self.thicknessScale;
    copy.start = self.start;
    copy.end = self.end;
    copy.rect = self.rect;
    copy.points = [self.points mutableCopy];
    copy.sequenceNumber = self.sequenceNumber;
    copy.text = self.text;
    copy.strength = self.strength;
    copy.radius = self.radius;
    copy.magnifierCircle = self.magnifierCircle;
    copy.magnifierHandleAngle = self.magnifierHandleAngle;
    copy.cornerRadius = self.cornerRadius;
    copy.creationZoom = self.creationZoom;
    copy.creationMinSide = self.creationMinSide;
    copy.cachedPointBounds = self.cachedPointBounds;
    copy.cachedPointCount = self.cachedPointCount;
    copy.cachedTextMeasure = self.cachedTextMeasure;
    copy.cachedTextLineWidth = self.cachedTextLineWidth;
    copy.cachedTextStart = self.cachedTextStart;
    copy.cachedTextCanvasSize = self.cachedTextCanvasSize;
    copy.cachedTextCanvasRect = self.cachedTextCanvasRect;
    return copy;
}
@end

static NSArray<STEditorAnnotation *> *STCopyAnnotations(NSArray<STEditorAnnotation *> *annotations) {
    NSMutableArray *copy = [NSMutableArray arrayWithCapacity:annotations.count];
    for (STEditorAnnotation *annotation in annotations) [copy addObject:[annotation copy]];
    return [copy copy];
}

// 按稳定身份去重：同一标注在套壳前快照与画布各一份、切换合并时
// 只留一份。保留首次出现的位置（层级不变），内容取最后一份
// （画布上改过的位置/样式是最新）。无身份的旧标注不去重。
static NSArray<STEditorAnnotation *> *STEditorDedupeAnnotations(
        NSArray<STEditorAnnotation *> *annotations) {
    if (annotations.count < 2) return annotations ?: @[];
    NSMutableArray<STEditorAnnotation *> *result =
        [NSMutableArray arrayWithCapacity:annotations.count];
    NSMutableDictionary<NSString *, NSNumber *> *indexByID =
        [NSMutableDictionary dictionary];
    for (STEditorAnnotation *annotation in annotations) {
        NSString *identifier = annotation.identifier;
        NSNumber *existing = identifier.length
            ? indexByID[identifier] : nil;
        if (existing) {
            result[existing.unsignedIntegerValue] = annotation;
        } else {
            if (identifier.length)
                indexByID[identifier] = @(result.count);
            [result addObject:annotation];
        }
    }
    return [result copy];
}

// 绘制里写死的绝对下限（线宽 1、箭头头 4、字号 10、马赛克格 2、
// 放大镜边框等，单位是图像 pt，与滑杆同口径）只按渲染/画布比
// 折算：显示画布上恒为 1（放大看就跟着变粗，所见即所得），
// 全分辨率渲染上按像素/画布比等比放大（呈现与保存一致）。
// 不再除以落笔缩放（#435 口径已撤销）；creationMinSide 缺失的
// 旧标注恒为 1。
static inline CGFloat STAnnotationFloorScale(STEditorAnnotation *annotation, CGSize size) {
    if (!annotation || annotation.creationMinSide <= 0) return 1.0;
    return MIN(size.width, size.height) / annotation.creationMinSide;
}
static inline CGFloat STCanvasLineWidthForAnnotation(STEditorAnnotation *annotation, CGSize size) {
    return MAX(1.0 * STAnnotationFloorScale(annotation, size),
               annotation.lineWidth * MIN(size.width, size.height));
}

static BOOL STAnnotationIsEditable(STEditorAnnotation *annotation) {
    return annotation.kind == STAnnotationKindArrow ||
           annotation.kind == STAnnotationKindRectangle ||
           annotation.kind == STAnnotationKindHighlight ||
           annotation.kind == STAnnotationKindMosaic ||
           annotation.kind == STAnnotationKindMagnifier ||
           annotation.kind == STAnnotationKindText;
}

static CGFloat STHighlightAlphaForAnnotations(NSArray<STEditorAnnotation *> *annotations) {
    CGFloat alpha = 0.0;
    for (STEditorAnnotation *annotation in annotations) {
        if (annotation.kind == STAnnotationKindHighlight) alpha = MAX(alpha, annotation.strength);
    }
    return alpha > 0.01 ? alpha : 0.55;
}

static BOOL STEditorHomography(const CGPoint src[4], const CGPoint dst[4],
                               double coeff[8]) {
    double a[8][9] = {{0}};
    for (int i = 0; i < 4; i++) {
        double x = src[i].x, y = src[i].y, X = dst[i].x, Y = dst[i].y;
        double *r0 = a[2 * i], *r1 = a[2 * i + 1];
        r0[0] = x; r0[1] = y; r0[2] = 1; r0[6] = -X * x; r0[7] = -X * y; r0[8] = X;
        r1[3] = x; r1[4] = y; r1[5] = 1; r1[6] = -Y * x; r1[7] = -Y * y; r1[8] = Y;
    }
    for (int col = 0; col < 8; col++) {
        int pivot = col;
        for (int row = col + 1; row < 8; row++)
            if (fabs(a[row][col]) > fabs(a[pivot][col])) pivot = row;
        if (fabs(a[pivot][col]) < 1e-12) return NO;
        if (pivot != col)
            for (int k = col; k < 9; k++) {
                double t = a[col][k]; a[col][k] = a[pivot][k]; a[pivot][k] = t;
            }
        for (int row = 0; row < 8; row++) {
            if (row == col) continue;
            double f = a[row][col] / a[col][col];
            if (f == 0) continue;
            for (int k = col; k < 9; k++) a[row][k] -= f * a[col][k];
        }
    }
    for (int i = 0; i < 8; i++) coeff[i] = a[i][8] / a[i][i];
    return YES;
}

// 高亮面纱跟套壳几何走：cfg 素材按 quad 透视四边形、长截图素材
// 按 manifest screen（自适应后为自适应 quad）裁剪，灰层只落在
// 原图内容区内、跟着斜壳斜，绝不整幅矩形压到壳/背景上。
// contentRect 是原图在 aspect-fit 单位方画布中的占比，内容区 =
// 单位方->quad 透视变换作用在 contentRect 四角上的四边形；
// 整屏套壳 contentRect 为单位方，内容区即 quad 本身。
static UIBezierPath *STHighlightVeilGeometryPath(
        NSArray<NSNumber *> *quadNormalized, CGRect contentRect,
        CGSize size) {
    if (quadNormalized.count < 8 || size.width <= 0 || size.height <= 0)
        return nil;
    CGRect content = CGRectStandardize(contentRect);
    if (content.size.width <= 0.001 || content.size.height <= 0.001)
        content = CGRectMake(0, 0, 1, 1);
    CGPoint src[4] = {{0, 0}, {1, 0}, {1, 1}, {0, 1}}, dst[4];
    for (int i = 0; i < 4; i++) {
        double x = quadNormalized[2 * i].doubleValue;
        double y = quadNormalized[2 * i + 1].doubleValue;
        if (!isfinite(x) || !isfinite(y)) return nil;
        dst[i] = CGPointMake(x, y);
    }
    double coeff[8];
    if (!STEditorHomography(src, dst, coeff)) return nil;
    CGPoint corners[4] = {
        content.origin,
        CGPointMake(CGRectGetMaxX(content), CGRectGetMinY(content)),
        CGPointMake(CGRectGetMaxX(content), CGRectGetMaxY(content)),
        CGPointMake(CGRectGetMinX(content), CGRectGetMaxY(content))};
    UIBezierPath *path = [UIBezierPath bezierPath];
    for (int i = 0; i < 4; i++) {
        double fx = corners[i].x, fy = corners[i].y;
        double d = coeff[6] * fx + coeff[7] * fy + 1.0;
        if (fabs(d) < 1e-12) return nil;
        CGPoint pt = CGPointMake(
            (coeff[0] * fx + coeff[1] * fy + coeff[2]) / d * size.width,
            (coeff[3] * fx + coeff[4] * fy + coeff[5]) / d * size.height);
        if (i == 0) [path moveToPoint:pt]; else [path addLineToPoint:pt];
    }
    [path closePath];
    return path;
}
// 有套壳几何时把当前裁剪收进内容区四边形；无几何（没套壳）不动。
static void STClipToHighlightVeilGeometry(
        CGContextRef ctx, NSArray<NSNumber *> *quadNormalized,
        CGRect contentRect, CGSize size) {
    UIBezierPath *path = STHighlightVeilGeometryPath(
        quadNormalized, contentRect, size);
    if (!path) return;
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
}

// 打码是图像内容层（叠图特效），跟底图一样受高亮面纱压暗：洞外
// 盖同浓度黑、洞内不盖。画布在面纱叠图层之上画标注，这里在打码
// 画完后补盖一层等效面纱（逐洞 EOClip 排除，多洞重叠取并集仍
// 透亮），不另加图层、不整图重绘。箭头/文字/方框/涂鸦是批注层，
// 仍在面纱之上不压暗；放大镜整件（B 区放大图+边框+引线）也不受
// 高亮影响，B 区保持亮、不补盖。保存渲染同口径，呈现与复制/保存
// 一致。
static void STDrawHighlightVeilOverImageRect(CGContextRef ctx, CGRect rect,
                                             NSArray<STEditorAnnotation *> *highlights,
                                             CGSize size, CGRect clipRect,
                                             NSArray<NSNumber *> *quadNormalized,
                                             CGRect contentRect) {
    if (!ctx || !highlights.count || CGRectIsEmpty(rect)) return;
    CGRect target = CGRectIntersection(rect, clipRect);
    if (CGRectIsEmpty(target)) return;
    CGFloat minSide = MIN(size.width, size.height);
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, target);
    STClipToHighlightVeilGeometry(ctx, quadNormalized, contentRect, size);
    for (STEditorAnnotation *highlight in highlights) {
        CGRect hole = CGRectIntersection(STRectToCanvas(highlight.rect, size),
                                         CGRectMake(0, 0, size.width, size.height));
        if (CGRectIsEmpty(hole) || !CGRectIntersectsRect(hole, target)) continue;
        CGFloat radius = MIN(highlight.cornerRadius * minSide,
                             MIN(hole.size.width, hole.size.height) / 2.0);
        CGContextAddRect(ctx, CGRectMake(0, 0, size.width, size.height));
        if (radius > 0.5 * STAnnotationFloorScale(highlight, size)) {
            UIBezierPath *holePath = [UIBezierPath bezierPathWithRoundedRect:hole
                                                                cornerRadius:radius];
            CGContextAddPath(ctx, holePath.CGPath);
        } else {
            CGContextAddRect(ctx, hole);
        }
        CGContextEOClip(ctx); // 保留洞外、排除洞内；逐洞叠加即多洞并集
    }
    // SourceAtop：只压已有像素、alpha 原样保留。普通叠加会在透明
    // 区留下一层半透明黑（透明背景变灰），atop 则透明处仍透明。
    CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0 alpha:STHighlightAlphaForAnnotations(highlights)].CGColor);
    CGContextFillRect(ctx, target);
    CGContextRestoreGState(ctx);
}

// 套壳后底图是带壳合成图 C = 壳 S（预乘）+ (1-壳alpha)·原图。
// 高亮只压原图、不压壳本体（含半透明壳面/岛/边框），洞外目标是
// S + (1-壳alpha)(1-面纱浓度)·原图 = (1-浓度)·C + 浓度·S。
// 普通黑面纱只能得到 (1-浓度)·C，壳跟着灰；按壳 alpha 调浓度
// （浓度·(1-壳alpha)）半透明壳 over 暗原图仍灰，都不 exact。
// 改画「壳色调图」：RGB 取壳预乘色 S、开口内 alpha 恒满，以面纱浓度
// 用 SourceAtop 绘制：RGB 正好 (1-浓度)·C+浓度·S（透明开口处
// S=0 即普通黑面纱、半透明壳面只压其下原图那份），且 atop 保留
// 底图 alpha。quad 只是屏幕区四边形，圆角外/斜边外仍在 quad
// 内的壳身与背景必须靠壳 alpha 排除：不透明像素 alpha 清零，
// 面纱绝不落到壳身/背景上（旧版恒满 alpha，色调一旦与底图
// 差半像素就把背景角压出矩形灰块）。呈现层是独立
// 图层、atop 不到下面的底图，故呈现时面纱层自己画底图再 atop
// （见 STHighlightVeilView），与保存渲染同一公式。
// canvasSize 是底图画布尺寸（壳图拉满整幅，与 STComposite 把壳
// drawInRect:canvas 同对齐），band 是要生成的横带（呈现层整幅
// 缓存一张、保存渲染分带生成免全图中间位图）。
static UIImage *STHighlightShellTintImage(UIImage *shell, CGSize canvasSize,
                                          CGRect band) {
    if (!shell.CGImage || canvasSize.width < 1.0 || canvasSize.height < 1.0 ||
        band.size.width < 1.0 || band.size.height < 1.0)
        return nil;
    size_t w = (size_t)llround(band.size.width);
    size_t h = (size_t)llround(band.size.height);
    if (!w || !h) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, w, h, 8, w * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) return nil;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    // 裸 bitmap context 用 CGContextDrawImage 整幅绘制本就与原图
    // 同向（与 STCreateEraseMask 同口径）；旧版多翻一次 CTM，
    // 色调图上下颠倒：上边框取到下边框/透明角的 S=0，面纱把
    // 壳身与背景角压灰，Duo 左半壳身也被上下错位的色调盖住。
    // 壳图方向非 Up 时先烘正（PNG 解码/旋转/裁切产物恒 Up，
    // 这里只兜底，不走常路）。
    UIImage *upShell = shell;
    if (shell.imageOrientation != UIImageOrientationUp) {
        UIGraphicsImageRendererFormat *fmt =
            [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 1; fmt.opaque = NO;
        fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
            initWithSize:shell.size format:fmt];
        upShell = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *rctx) {
                (void)rctx;
                [shell drawInRect:CGRectMake(0, 0, shell.size.width,
                                             shell.size.height)];
            }] ?: shell;
    }
    // Quartz 原点左下：band 顶边距画布顶 band.origin.y，整图顶边
    // 须高出窗口顶 band.origin.y，故 rect origin.y =
    // band高 + band.origin.y - 画布高（整幅 band 时为 0）。
    CGContextDrawImage(ctx, CGRectMake(-band.origin.x,
                                       band.size.height + band.origin.y -
                                           canvasSize.height,
                                       canvasSize.width, canvasSize.height),
                       upShell.CGImage);
    uint8_t *px = CGBitmapContextGetData(ctx);
    if (!px) { CGContextRelease(ctx); return nil; }
    // 开口/半透明壳面（alpha<250）alpha 恒满、预乘 RGB（壳色 S）
    // 原样保留，公式 exact；不透明壳身/背景/岛/边框整像素清零，
    // quad 角探出屏幕区也压不到壳与背景。边缘抗锯齿 alpha<250
    // 仍走公式，与底图边缘同过渡，不留白/灰细线。
    for (size_t i = 0; i < w * h; i++) {
        if (px[i * 4 + 3] >= 250) {
            px[i * 4] = px[i * 4 + 1] = px[i * 4 + 2] = px[i * 4 + 3] = 0;
        } else {
            px[i * 4 + 3] = 255;
        }
    }
    CGImageRef cg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!cg) return nil;
    UIImage *tint = [UIImage imageWithCGImage:cg scale:1.0
                                  orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return tint;
}

// 保存/复制渲染：壳色调图分横带以面纱浓度盖满底图（随后洞内
// Clear+重绘底图，与呈现层逐洞排除同结果）。一带都没画成才返回
// NO 让调用方退回黑面纱；画了一部分后失败也继续其余带，绝不
// 再叠黑面纱双重压暗。
static BOOL STDrawHighlightShellTint(CGContextRef ctx, UIImage *shell,
                                     CGSize size, CGFloat veilAlpha) {
    if (!ctx || !shell.CGImage || size.width < 1.0 || size.height < 1.0)
        return NO;
    BOOL drewAny = NO;
    const CGFloat bandH = 512.0;
    for (CGFloat y = 0.0; y < size.height; y += bandH) {
        CGRect band = CGRectMake(0.0, y, size.width,
                                 MIN(bandH, size.height - y));
        UIImage *tint = STHighlightShellTintImage(shell, size, band);
        if (!tint) continue;
        UIGraphicsPushContext(ctx);
        // SourceAtop 保底图 alpha：透明区不留半透明黑。
        [tint drawInRect:band blendMode:kCGBlendModeSourceAtop alpha:veilAlpha];
        UIGraphicsPopContext();
        drewAny = YES;
    }
    return drewAny;
}

// ---------------------------------------------------------------- shape recognition
// Returns -1 when the stroke should remain freehand; 0/1/2 for line/rect/ellipse.
static NSInteger STRecognizeShape(NSArray<NSValue *> *normalizedPoints, CGSize size, CGFloat zoom,
                                  CGPoint *outStart, CGPoint *outEnd, CGRect *outRect) {
    // 识别阈值是屏幕 pt：放大后画布 pt 反比缩小，小图形也能识别。
    CGFloat u = 1.0 / STEditorClampedZoom(zoom);
    if (normalizedPoints.count < 3 || size.width <= 0 || size.height <= 0) return -1;
    CGPoint first = STPointToCanvas(normalizedPoints.firstObject.CGPointValue, size);
    CGPoint last = STPointToCanvas(normalizedPoints.lastObject.CGPointValue, size);
    CGFloat minX = first.x, maxX = first.x, minY = first.y, maxY = first.y;
    for (NSValue *value in normalizedPoints) {
        CGPoint p = STPointToCanvas(value.CGPointValue, size);
        minX = MIN(minX, p.x); maxX = MAX(maxX, p.x);
        minY = MIN(minY, p.y); maxY = MAX(maxY, p.y);
    }
    CGFloat boxW = maxX - minX, boxH = maxY - minY;
    CGFloat chord = hypot(last.x - first.x, last.y - first.y);

    // Straight line: all points close to the chord.
    if (chord >= 22.0 * u) {
        CGFloat dx = last.x - first.x, dy = last.y - first.y;
        CGFloat maxDev = 0.0, totalDev = 0.0;
        for (NSValue *value in normalizedPoints) {
            CGPoint p = value.CGPointValue;
            p = STPointToCanvas(p, size);
            CGFloat dev = fabs(dy * p.x - dx * p.y + last.x * first.y - last.y * first.x) / MAX(chord, 1e-6);
            maxDev = MAX(maxDev, dev);
            totalDev += dev;
        }
        CGFloat maxLimit = MAX(7.0 * u, chord * 0.085);
        CGFloat avgLimit = MAX(4.5 * u, chord * 0.035);
        if (maxDev < maxLimit && totalDev / normalizedPoints.count < avgLimit) {
            *outStart = normalizedPoints.firstObject.CGPointValue;
            *outEnd = normalizedPoints.lastObject.CGPointValue;
            return STShapeKindLine;
        }
    }

    // Closed loops only.
    CGFloat diagonal = hypot(boxW, boxH);
    if (chord > MAX(26.0 * u, diagonal * 0.30)) return -1;
    if (boxW < 22.0 * u || boxH < 22.0 * u) return -1;

    CGFloat avgRect = 0.0, avgEllipse = 0.0;
    CGFloat cx = (minX + maxX) / 2.0, cy = (minY + maxY) / 2.0;
    CGFloat rx = MAX(1.0, boxW / 2.0), ry = MAX(1.0, boxH / 2.0);
    for (NSValue *value in normalizedPoints) {
        CGPoint p = STPointToCanvas(value.CGPointValue, size);
        CGFloat dxOut = MAX(MAX(minX - p.x, 0.0), p.x - maxX);
        CGFloat dyOut = MAX(MAX(minY - p.y, 0.0), p.y - maxY);
        CGFloat dRect;
        if (dxOut > 0.0 || dyOut > 0.0) {
            dRect = hypot(dxOut, dyOut);
        } else {
            dRect = MIN(MIN(p.x - minX, maxX - p.x), MIN(p.y - minY, maxY - p.y));
        }
        avgRect += dRect;
        CGFloat normalizedRadius = hypot((p.x - cx) / rx, (p.y - cy) / ry);
        avgEllipse += fabs(normalizedRadius - 1.0) * MIN(rx, ry);
    }
    avgRect /= normalizedPoints.count;
    avgEllipse /= normalizedPoints.count;
    CGFloat limit = MAX(9.0 * u, MIN(boxW, boxH) * 0.17);
    BOOL rectOK = avgRect < limit;
    BOOL ellipseOK = avgEllipse < limit;
    if (!rectOK && !ellipseOK) return -1;
    *outRect = STRectToNormalized(CGRectMake(minX, minY, boxW, boxH), size);
    if (ellipseOK && (!rectOK || avgEllipse * 1.05 < avgRect)) return STShapeKindEllipse;
    return STShapeKindRectangle;
}

// ---------------------------------------------------------------- shared drawing
static void STDrawArrowNumber(CGContextRef ctx, STEditorAnnotation *annotation, CGSize size) {
    if (annotation.sequenceNumber <= 0) return;
    CGFloat minSide = MIN(size.width, size.height);
    CGPoint s = STPointToCanvas(annotation.start, size);
    CGFloat w = STCanvasLineWidthForAnnotation(annotation, size);
    // 编号徽标是标注的一部分：图像坐标大小，放大看跟着变大。
    CGFloat radius = MAX(w * 2.6, minSide * 0.023);
    CGPoint center = CGPointMake(MIN(MAX(s.x, radius + 1.0), size.width - radius - 1.0),
                                 MIN(MAX(s.y, radius + 1.0), size.height - radius - 1.0));
    CGRect circle = CGRectMake(center.x - radius, center.y - radius, radius * 2.0, radius * 2.0);
    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, annotation.color.CGColor);
    CGContextFillEllipseInRect(ctx, circle);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.92].CGColor);
    CGContextSetLineWidth(ctx, MAX(1.0 * STAnnotationFloorScale(annotation, size), radius * 0.14));
    CGContextStrokeEllipseInRect(ctx, CGRectInset(circle, radius * 0.07, radius * 0.07));
    CGContextRestoreGState(ctx);

    NSString *text = [NSString stringWithFormat:@"%ld", (long)annotation.sequenceNumber];
    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:radius * 1.28 weight:UIFontWeightBold];
    NSDictionary<NSAttributedStringKey, id> *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: UIColor.whiteColor
    };
    CGSize textSize = [text sizeWithAttributes:attrs];
    [text drawInRect:CGRectMake(center.x - textSize.width / 2.0,
                                center.y - textSize.height / 2.0,
                                textSize.width, textSize.height)
      withAttributes:attrs];
}

// 放大镜标注式：rect = A 区（归一化），end = B 区中心（归一化），
// strength = 放大倍数，B 尺寸 = A 尺寸 × 倍数（超画布时等比封顶）。
static CGSize STMagnifierBSize(CGRect aCanvas, CGFloat zoom, CGSize size, CGFloat floorScale, BOOL circle) {
    CGFloat z = MAX(1.2, MIN(4.0, zoom > 0 ? zoom : 2.0));
    // 圆形 B 区固定正圆：边长取 A 区长边×倍数，永不椭圆。
    CGSize b = circle
        ? CGSizeMake(MAX(aCanvas.size.width, aCanvas.size.height) * z,
                     MAX(aCanvas.size.width, aCanvas.size.height) * z)
        : CGSizeMake(aCanvas.size.width * z, aCanvas.size.height * z);
    CGFloat cap = MIN(1.0, MIN(size.width * 0.92 / MAX(1.0, b.width),
                               size.height * 0.92 / MAX(1.0, b.height)));
    // B 区最小尺寸是图像 pt（floorScale 只折渲染/画布比）：与 A 区
    // 同口径，放大看 B 区跟着变大，不做屏幕恒定。
    if (circle) {
        CGFloat side = MAX(24.0 * floorScale, b.width * cap);
        return CGSizeMake(side, side);
    }
    return CGSizeMake(MAX(24.0 * floorScale, b.width * cap),
                      MAX(18.0 * floorScale, b.height * cap));
}
static CGPoint STMagnifierClampedBCenter(CGPoint center, CGSize bSize, CGSize size) {
    CGFloat hx = MIN(bSize.width / 2.0, size.width / 2.0);
    CGFloat hy = MIN(bSize.height / 2.0, size.height / 2.0);
    return CGPointMake(MIN(MAX(hx, center.x), MAX(hx, size.width - hx)),
                       MIN(MAX(hy, center.y), MAX(hy, size.height - hy)));
}
static CGPoint STMagnifierDefaultBCenter(CGRect aCanvas, CGSize bSize, CGSize size, CGFloat floorScale) {
    CGFloat cx = CGRectGetMidX(aCanvas);
    CGFloat gap = 18.0 * floorScale; // A/B 间距图像 pt
    CGFloat aboveY = CGRectGetMinY(aCanvas) - gap - bSize.height / 2.0;
    CGFloat cy = aboveY >= bSize.height / 2.0 + 4.0 * floorScale
        ? aboveY
        : CGRectGetMaxY(aCanvas) + gap + bSize.height / 2.0;
    return STMagnifierClampedBCenter(CGPointMake(cx, cy), bSize, size);
}
static CGRect STMagnifierBRect(STEditorAnnotation *annotation, CGSize size) {
    CGRect a = STRectToCanvas(annotation.rect, size);
    CGFloat fs = STAnnotationFloorScale(annotation, size);
    CGSize bSize = STMagnifierBSize(a, annotation.strength, size, fs, annotation.magnifierCircle);
    CGPoint center = (annotation.end.x == 0 && annotation.end.y == 0)
        ? STMagnifierDefaultBCenter(a, bSize, size, fs)
        : STMagnifierClampedBCenter(STPointToCanvas(annotation.end, size), bSize, size);
    return CGRectMake(center.x - bSize.width / 2.0, center.y - bSize.height / 2.0,
                      bSize.width, bSize.height);
}

static void STDrawAnnotation(CGContextRef ctx, STEditorAnnotation *annotation, CGSize size, STEditorImageSampler *sampler, UIImage *baseImage, CGRect clipRect, NSArray<STEditorAnnotation *> *highlights, NSArray<NSNumber *> *quadNormalized, CGRect contentRect) {
    if (!ctx || !annotation || size.width <= 0 || size.height <= 0) return;
    if (annotation.kind == STAnnotationKindHighlight) return; // veil handled by caller
    CGContextSaveGState(ctx);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    if (annotation.kind == STAnnotationKindArrow) {
        CGPoint s = STPointToCanvas(annotation.start, size);
        CGPoint e = STPointToCanvas(annotation.end, size);
        CGContextRestoreGState(ctx);
        CGFloat fs = STAnnotationFloorScale(annotation, size);
        CGFloat length = hypot(e.x - s.x, e.y - s.y);
        if (length < 1.0 * fs) return;
        CGFloat w = STCanvasLineWidthForAnnotation(annotation, size);
        CGFloat tailHalf = MAX(0.7 * fs, w * 0.28);
        CGFloat neckHalf = MAX(1.3 * fs, w * 0.92);
        CGFloat headHalf = MAX(4.0 * fs, w * 2.30);
        CGFloat headLen = MIN(length * 0.62, MAX(9.0 * fs, headHalf * 1.55));
        CGFloat ux = (e.x - s.x) / length, uy = (e.y - s.y) / length;
        CGPoint base = CGPointMake(e.x - ux * headLen, e.y - uy * headLen);
        CGPoint perp = CGPointMake(-uy, ux);

        // Tapered shaft (thin tail -> thicker neck) with a solid triangular head.
        CGContextSaveGState(ctx);
        CGContextSetFillColorWithColor(ctx, annotation.color.CGColor);
        CGContextSetStrokeColorWithColor(ctx, annotation.color.CGColor);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextSetLineWidth(ctx, MAX(1.0 * fs, w * 0.30));
        CGContextMoveToPoint(ctx, s.x + perp.x * tailHalf, s.y + perp.y * tailHalf);
        CGContextAddLineToPoint(ctx, base.x + perp.x * neckHalf, base.y + perp.y * neckHalf);
        CGContextAddLineToPoint(ctx, base.x + perp.x * headHalf, base.y + perp.y * headHalf);
        CGContextAddLineToPoint(ctx, e.x, e.y);
        CGContextAddLineToPoint(ctx, base.x - perp.x * headHalf, base.y - perp.y * headHalf);
        CGContextAddLineToPoint(ctx, base.x - perp.x * neckHalf, base.y - perp.y * neckHalf);
        CGContextAddLineToPoint(ctx, s.x - perp.x * tailHalf, s.y - perp.y * tailHalf);
        CGContextClosePath(ctx);
        CGContextDrawPath(ctx, kCGPathFillStroke);
        CGContextRestoreGState(ctx);
        STDrawArrowNumber(ctx, annotation, size);
        return;
    }

    if (annotation.kind == STAnnotationKindBrush) {
        CGFloat w = STCanvasLineWidthForAnnotation(annotation, size);
        CGContextSetStrokeColorWithColor(ctx, annotation.color.CGColor);
        CGContextSetFillColorWithColor(ctx, annotation.color.CGColor);
        CGContextSetLineWidth(ctx, w);
        if (annotation.points.count == 1) {
            CGPoint p = STPointToCanvas(annotation.points.firstObject.CGPointValue, size);
            CGContextFillEllipseInRect(ctx, CGRectMake(p.x - w / 2.0, p.y - w / 2.0, w, w));
        } else if (annotation.points.count > 1) {
            // 脏区裁剪：只建与脏区相交的连续段（长笔画每帧不再整条建路径；
            // 连续段内连接/半透明叠加与整条描边一致，段界落在脏区外）。
            CGRect clip = CGRectInset(clipRect, -w, -w);
            BOOL inRun = NO;
            CGPoint prev = STPointToCanvas(annotation.points.firstObject.CGPointValue, size);
            for (NSUInteger i = 1; i < annotation.points.count; i++) {
                CGPoint p = STPointToCanvas(annotation.points[i].CGPointValue, size);
                CGRect seg = CGRectMake(MIN(prev.x, p.x), MIN(prev.y, p.y),
                                        fabs(p.x - prev.x), fabs(p.y - prev.y));
                if (CGRectIntersectsRect(seg, clip)) {
                    if (!inRun) { CGContextMoveToPoint(ctx, prev.x, prev.y); inRun = YES; }
                    CGContextAddLineToPoint(ctx, p.x, p.y);
                } else if (inRun) {
                    CGContextStrokePath(ctx);
                    inRun = NO;
                }
                prev = p;
            }
            if (inRun) CGContextStrokePath(ctx);
        }
        CGContextRestoreGState(ctx);
        return;
    }

    if (annotation.kind == STAnnotationKindShape) {
        CGFloat w = STCanvasLineWidthForAnnotation(annotation, size);
        CGContextSetStrokeColorWithColor(ctx, annotation.color.CGColor);
        CGContextSetLineWidth(ctx, w);
        if (annotation.shapeKind == STShapeKindLine) {
            CGPoint s = STPointToCanvas(annotation.start, size);
            CGPoint e = STPointToCanvas(annotation.end, size);
            CGContextMoveToPoint(ctx, s.x, s.y);
            CGContextAddLineToPoint(ctx, e.x, e.y);
            CGContextStrokePath(ctx);
        } else {
            CGRect rect = STRectToCanvas(annotation.rect, size);
            rect = CGRectInset(rect, w / 2.0, w / 2.0);
            if (rect.size.width <= 0 || rect.size.height <= 0) { CGContextRestoreGState(ctx); return; }
            if (annotation.shapeKind == STShapeKindEllipse) {
                CGContextStrokeEllipseInRect(ctx, rect);
            } else {
                CGContextStrokeRect(ctx, rect);
            }
        }
        CGContextRestoreGState(ctx);
        return;
    }

    if (annotation.kind == STAnnotationKindRectangle) {
        CGFloat w = STCanvasLineWidthForAnnotation(annotation, size);
        CGRect rect = STRectToCanvas(annotation.rect, size);
        rect = CGRectInset(rect, w / 2.0, w / 2.0);
        if (rect.size.width > 0 && rect.size.height > 0) {
            CGContextSetStrokeColorWithColor(ctx, annotation.color.CGColor);
            CGContextSetLineWidth(ctx, w);
            CGFloat minSide = MIN(size.width, size.height);
            // 圆角只按用户圆角设置（默认 10，滑杆 0-36），无自动变圆：
            // 仅几何上限钳到短边一半；圆角为 0 时直角+斜接，不被
            // 全局 Round lineJoin 把粗线框角磨圆。
            CGFloat radius = MIN(MAX(0.0, annotation.cornerRadius * minSide),
                                 MIN(rect.size.width, rect.size.height) / 2.0);
            CGFloat roundThreshold = 0.5 * STAnnotationFloorScale(annotation, size);
            CGContextSetLineJoin(ctx, radius > roundThreshold ? kCGLineJoinRound
                                                   : kCGLineJoinMiter);
            UIBezierPath *path = radius > roundThreshold
                ? [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius]
                : [UIBezierPath bezierPathWithRect:rect];
            CGContextAddPath(ctx, path.CGPath);
            CGContextStrokePath(ctx);
        }
        CGContextRestoreGState(ctx);
        return;
    }

    if (annotation.kind == STAnnotationKindMosaic) {
        CGRect rectCanvas = CGRectIntersection(STRectToCanvas(annotation.rect, size), CGRectMake(0, 0, size.width, size.height));
        CGFloat mosaicFloor = STAnnotationFloorScale(annotation, size);
        if (rectCanvas.size.width < mosaicFloor || rectCanvas.size.height < mosaicFloor) { CGContextRestoreGState(ctx); return; }
        CGFloat cell = MAX(2.0 * STAnnotationFloorScale(annotation, size), annotation.lineWidth * MIN(size.width, size.height));
        NSInteger cols = MAX(1, (NSInteger)ceil(rectCanvas.size.width / cell));
        NSInteger rows = MAX(1, (NSInteger)ceil(rectCanvas.size.height / cell));
        for (NSInteger r = 0; r < rows; r++) {
            for (NSInteger c = 0; c < cols; c++) {
                CGRect cellRect = CGRectIntersection(CGRectMake(CGRectGetMinX(rectCanvas) + c * cell,
                                                                CGRectGetMinY(rectCanvas) + r * cell,
                                                                cell, cell), rectCanvas);
                if (cellRect.size.width < 0.5 || cellRect.size.height < 0.5) continue;
                if (!CGRectIntersectsRect(cellRect, clipRect)) continue; // 脏区外格子不采样不填
                CGRect normalized = STRectToNormalized(cellRect, size);
                UIColor *color = [sampler averageColorInNormalizedRect:normalized] ?: [UIColor colorWithWhite:0.5 alpha:1];
                CGContextSetFillColorWithColor(ctx, color.CGColor);
                CGContextFillRect(ctx, CGRectIntegral(cellRect));
            }
        }
        // 打码跟底图同层受高亮压暗（洞外暗、洞内亮），不再亮亮地浮在面纱上。
        // 格子按 integral 填，补盖范围同样取整免右/下留 1px 亮边。
        STDrawHighlightVeilOverImageRect(ctx,
            CGRectIntersection(CGRectIntegral(rectCanvas),
                               CGRectMake(0, 0, size.width, size.height)),
            highlights, size, clipRect, quadNormalized, contentRect);
        CGContextRestoreGState(ctx);
        return;
    }

    if (annotation.kind == STAnnotationKindText) {
        NSString *text = annotation.text;
        if (!text.length) { CGContextRestoreGState(ctx); return; }
        CGFloat minSide = MIN(size.width, size.height);
        CGFloat fs = STAnnotationFloorScale(annotation, size);
        CGFloat fontSize = MAX(10.0 * fs, annotation.lineWidth * minSide);
        UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
        NSShadow *shadow = [NSShadow new];
        shadow.shadowBlurRadius = MAX(2.0 * fs, fontSize * 0.09);
        shadow.shadowOffset = CGSizeMake(0, MAX(1.0 * fs, fontSize * 0.04));
        shadow.shadowColor = [UIColor colorWithWhite:0 alpha:0.42];
        NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
        paragraph.alignment = NSTextAlignmentCenter;
        paragraph.lineBreakMode = NSLineBreakByWordWrapping;
        NSDictionary<NSAttributedStringKey, id> *drawAttrs = @{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: annotation.color ?: UIColor.whiteColor,
            NSShadowAttributeName: shadow,
            NSParagraphStyleAttributeName: paragraph
        };
        // start 是文字中心；长文字按画布宽度自动换行。不再把 rect 钳进画布，
        // 否则中心拖到边缘时文字视觉上卡住（与 canvasRectForTextAnnotation 一致）。
        CGFloat maxTextWidth = MAX(40.0 * fs, size.width - 16.0 * fs);
        CGRect measured = [text boundingRectWithSize:CGSizeMake(maxTextWidth, CGFLOAT_MAX)
                                             options:NSStringDrawingUsesLineFragmentOrigin
                                          attributes:drawAttrs context:nil];
        CGPoint center = STPointToCanvas(annotation.start, size);
        CGRect textRect = CGRectMake(center.x - measured.size.width / 2.0,
                                     center.y - measured.size.height / 2.0,
                                     measured.size.width, measured.size.height);
        [text drawInRect:textRect withAttributes:drawAttrs];
        CGContextRestoreGState(ctx);
        return;
    }

    if (annotation.kind == STAnnotationKindMagnifier) {
        // 放大镜标注式：rect = A 区（选择区），end = B 区中心（放大显示区），
        // strength = 放大倍数。A 框 + 引线 + B 区放大图。
        CGRect aRect = STRectToCanvas(CGRectStandardize(annotation.rect), size);
        if (aRect.size.width < 2.0 * STAnnotationFloorScale(annotation, size) ||
            aRect.size.height < 2.0 * STAnnotationFloorScale(annotation, size)) {
            CGContextRestoreGState(ctx);
            return;
        }
        CGRect bRect = STMagnifierBRect(annotation, size);
        UIColor *accent = (annotation.color && CGColorGetAlpha(annotation.color.CGColor) > 0.02)
            ? annotation.color : STEditorAccentColor();

        CGFloat fs = STAnnotationFloorScale(annotation, size);
        BOOL circle = annotation.magnifierCircle;
        // 方形恢复以前样子：A/B 边框 + 四角引线（边框在 B 图后画）。
        // 圆形只要一条红色引线：A 点中心连到 B 圆上一点，不要
        // 红色圆圈/边框（旧版从 A 圆边起笔，引线与中心点断一截）。
        CGContextSaveGState(ctx);
        if (circle) {
            CGPoint ac = CGPointMake(CGRectGetMidX(aRect), CGRectGetMidY(aRect));
            CGPoint bc = CGPointMake(CGRectGetMidX(bRect), CGRectGetMidY(bRect));
            CGFloat dx = bc.x - ac.x, dy = bc.y - ac.y;
            CGFloat dist = hypot(dx, dy);
            CGFloat ux = dist > 0.001 ? dx / dist : 0;
            CGFloat uy = dist > 0.001 ? dy / dist : -1;
            CGFloat br = MIN(bRect.size.width, bRect.size.height) / 2.0;
            CGPoint from = ac; // 引线连到 A 点中心，不停在 A 圆边
            CGPoint to = CGPointMake(bc.x - ux * br, bc.y - uy * br);
            CGContextSetStrokeColorWithColor(ctx, UIColor.systemRedColor.CGColor);
            CGContextSetLineWidth(ctx, 1.2 * fs);
            CGContextMoveToPoint(ctx, from.x, from.y);
            CGContextAddLineToPoint(ctx, to.x, to.y);
            CGContextStrokePath(ctx);
        } else {
            CGContextSetStrokeColorWithColor(ctx, [accent colorWithAlphaComponent:0.85].CGColor);
            CGContextSetLineWidth(ctx, 1.2 * fs);
            CGPoint aCorners[4] = {
                CGPointMake(CGRectGetMinX(aRect), CGRectGetMinY(aRect)),
                CGPointMake(CGRectGetMaxX(aRect), CGRectGetMinY(aRect)),
                CGPointMake(CGRectGetMaxX(aRect), CGRectGetMaxY(aRect)),
                CGPointMake(CGRectGetMinX(aRect), CGRectGetMaxY(aRect))
            };
            CGPoint bCorners[4] = {
                CGPointMake(CGRectGetMinX(bRect), CGRectGetMinY(bRect)),
                CGPointMake(CGRectGetMaxX(bRect), CGRectGetMinY(bRect)),
                CGPointMake(CGRectGetMaxX(bRect), CGRectGetMaxY(bRect)),
                CGPointMake(CGRectGetMinX(bRect), CGRectGetMaxY(bRect))
            };
            for (NSInteger i = 0; i < 4; i++) {
                CGContextMoveToPoint(ctx, aCorners[i].x, aCorners[i].y);
                CGContextAddLineToPoint(ctx, bCorners[i].x, bCorners[i].y);
            }
            CGContextStrokePath(ctx);
        }
        CGContextRestoreGState(ctx);

        // B 区：A 区内容放大显示（阴影 + 裁剪 + 边框）。
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 3.0 * fs), 8.0 * fs,
                                    [UIColor colorWithWhite:0 alpha:0.35].CGColor);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.08 alpha:1].CGColor);
        if (circle) CGContextFillEllipseInRect(ctx, bRect);
        else CGContextFillRect(ctx, bRect);
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        if (circle) {
            CGContextAddEllipseInRect(ctx, bRect);
            CGContextClip(ctx);
        } else CGContextClipToRect(ctx, bRect);
        if (baseImage && baseImage.CGImage && baseImage.size.width > 0 && baseImage.size.height > 0 &&
            aRect.size.width > 0.5 && aRect.size.height > 0.5) {
            // B 区内容直接取未压暗的底图 A 区放大：整图按 A->B
            // 映射变换绘制，不经 CGImage 裁切（裁切按像素坐标取，
            // 底图带 orientation/scale 时取到的不是 A 区，B 区会
            // 显示错位/暗区像被高亮压灰）。画布在本层之上、面纱
            // 在下，B 区恒亮，不补盖面纱。
            CGFloat kx = bRect.size.width / aRect.size.width;
            CGFloat ky = bRect.size.height / aRect.size.height;
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextTranslateCTM(ctx,
                CGRectGetMinX(bRect) - CGRectGetMinX(aRect) * kx,
                CGRectGetMinY(bRect) - CGRectGetMinY(aRect) * ky);
            CGContextScaleCTM(ctx, kx, ky);
            [baseImage drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }
        CGContextRestoreGState(ctx);

        // 放大镜不受高亮影响：B 区放大图保持亮，不补盖面纱
        // （边框/引线本来就在面纱之上）。打码仍补盖，见上。

        if (!circle) {
            // 方形恢复以前样子：B 框 1.6、A 框 1.4，accent 色。
            CGContextSaveGState(ctx);
            CGContextSetStrokeColorWithColor(ctx, accent.CGColor);
            CGContextSetLineWidth(ctx, 1.6 * fs);
            CGContextStrokeRect(ctx, CGRectInset(bRect, 0.8 * fs, 0.8 * fs));
            CGContextSetLineWidth(ctx, 1.4 * fs);
            CGContextStrokeRect(ctx, CGRectInset(aRect, 0.7 * fs, 0.7 * fs));
            CGContextRestoreGState(ctx);
        }
        // 圆形无边框/无红圈，只留上面一条红色引线。

        CGContextRestoreGState(ctx);
        return;
    }

    CGContextRestoreGState(ctx);
}

// ---------------------------------------------------------------- canvas
@class STCanvasView;
@protocol STCanvasViewDelegate <NSObject>
- (void)canvasWillChange:(STCanvasView *)canvas;
- (void)canvasDidChange:(STCanvasView *)canvas;
- (void)canvas:(STCanvasView *)canvas requestTextAtNormalizedPoint:(CGPoint)point;
- (void)canvas:(STCanvasView *)canvas didSelectAnnotation:(STEditorAnnotation *)annotation;
- (void)canvas:(STCanvasView *)canvas didLiveEditAnnotation:(STEditorAnnotation *)annotation;
@end

// 高亮面纱叠图层：夹在底图与标注画布之间单独一层（底图→面纱→
// 标注/手柄，与旧版画布内绘制顺序一致，标注仍在面纱之上不被压暗）。
// 面纱是固定灰度+挖洞，内容只随洞几何/浓度/圆角变；缩放/平移只
// 跟画布同 center/transform 走 GPU，不重绘。失效由画布转发
// （setNeedsDisplay/InRect 同步失效面纱同区），不另设同步点防漏。
@interface STHighlightVeilView : UIView
@property(nonatomic,weak) STCanvasView *canvas;
@property(nonatomic,readonly) BOOL showingVeil; // 当前 backing 里有面纱（删光高亮时靠它清残留）
// 当前底图含套壳时的壳图（与底图同画布对齐，已按合成方向旋转；
// 裁切后为同比例裁过的壳图）。非空时面纱改画壳色调图，壳本体
// 不压暗、只压壳内原图；nil（没套壳）走普通黑面纱，行为不变。
@property(nonatomic,strong) UIImage *shellImage;
// 当前底图（与画布 baseImage 同步）。含壳时面纱只画壳色调图
// 叠加层（洞外、浓度 alpha），底图 alpha 由 layer mask 按底图
// alpha 裁剪：截图不透明处与 SourceAtop 公式逐像素一致，壳外
// 透明区 mask 为 0 不留半透明黑，半透明壳面下是原图时底图
// alpha 恒满亦一致。backing 里不再存底图，换壳时 imageView
// 立即显示新底图，面纱只需按旧洞/新洞/新壳屏幕区失效，不必
// 整层重绘、旧洞也不会留在 backing 里。无壳且底图带 alpha
// 时仍接管底图 atop（半透明原图逐像素保真），藏起 imageView。
@property(nonatomic,strong) UIImage *baseImage;
// 套壳屏幕区几何（quad 归一化四角 + aspect-fit 内容矩形）：
// cfg 跟 cfg quad 透视走、长截图素材跟 manifest screen/自适应
// quad 走，面纱只压内容区内原图。nil = 没套壳，整幅面纱不变。
@property(nonatomic,copy) NSArray<NSNumber *> *quadNormalized;
@property(nonatomic) CGRect contentRect;
@property(nonatomic,weak) UIView *imageViewToHide; // 面纱接管底图时藏起，防半透明区双重合成
@property(nonatomic) CGFloat baseShadowOpacity;    // 接管底图时同步 imageView 阴影（冻结为 0）
// 标注增删/底图/壳图变化后同步接管状态；接管开关翻转时整层
// 重绘（脏区条带只够增量，接管首帧必须整幅画底图）。
- (void)syncBaseVisibility;
- (void)invalidateVeilFully; // 模式翻转/裁切/撤销整层失效
// 换壳定向失效：旧洞（旧归一化坐标）+ 新洞（已随标注映射到
// 新壳）+ 新旧壳屏幕区包围盒，只重绘这些区域；旧洞区域被新
// 面纱覆盖，不残留。接管模式/此前无面纱/旧壳为空时 backing
// 内容不可增量复用，自动整层失效兜底。
- (void)invalidateVeilFromOldHoleRects:(NSArray<NSValue *> *)oldHoles
                          toNewHoleRects:(NSArray<NSValue *> *)newHoles
                         oldQuadNormalized:(NSArray<NSNumber *> *)oldQuad
                         newQuadNormalized:(NSArray<NSNumber *> *)newQuad
                               hadOldShell:(BOOL)hadOldShell;
@end

@interface STCanvasView : UIView
@property(nonatomic,weak) id<STCanvasViewDelegate> delegate;
@property(nonatomic,weak) STHighlightVeilView *veilView;
@property(nonatomic) BOOL suppressNextVeilForward; // 换壳定向失效时吞掉一次整层转发
@property(nonatomic,strong) NSMutableArray<STEditorAnnotation *> *annotations;
@property(nonatomic) STTool tool;
@property(nonatomic,strong) UIColor *strokeColor;
@property(nonatomic) CGFloat thicknessScale;
@property(nonatomic) BOOL arrowNumberingEnabled;
@property(nonatomic,strong) STEditorImageSampler *sampler;
@property(nonatomic,strong) UIImage *baseImage;
@property(nonatomic,copy) NSArray<NSNumber *> *frameQuadNormalized; // 打码补盖面纱跟套壳几何走（与面纱层同口径）
@property(nonatomic) CGRect frameContentRect;
@property(nonatomic) CGFloat highlightAlpha;
@property(nonatomic) CGFloat highlightCornerRadius;
@property(nonatomic) CGFloat rectCornerRadius;
@property(nonatomic) CGFloat mosaicCellSize;
@property(nonatomic) CGFloat magnifierRadius;
@property(nonatomic) CGFloat magnifierZoom;
@property(nonatomic) BOOL magnifierCircle;
@property(nonatomic) NSInteger selectedIndex;
@property(nonatomic) CGFloat displayZoomScale; // 画布缩放倍数，手柄按此反比保持固定屏幕尺寸
// 缩放只更新倍率（热区判定用），不整画布重绘：旧版每帧 setNeedsDisplay，
// 高亮面纱跟着整图重填+挖洞，选中高亮捏合缩放就卡。手柄半径偏差
// 超过 25% 才失效手柄区重画，捏合结束 force 精确恢复屏幕尺寸。
- (void)updateDisplayZoomScale:(CGFloat)scale forceHandleRedraw:(BOOL)force;
- (void)commitExternalAnnotation:(STEditorAnnotation *)annotation;
- (CGRect)canvasRectForTextAnnotation:(STEditorAnnotation *)annotation;
- (void)clampMagnifierDisplayForAnnotation:(STEditorAnnotation *)annotation;
- (STEditorAnnotation *)selectedAnnotation;
- (STEditorAnnotation *)activeHighlightAnnotation; // 正在拉的高亮（面纱层读）
// 脏区失效（控制器改样式/颜色/工具时只重绘受影响标注，不整幅）
- (CGRect)dirtyRectForAnnotation:(STEditorAnnotation *)annotation;
- (void)invalidateRect:(CGRect)rect;
- (void)invalidateAnnotation:(STEditorAnnotation *)annotation;
@end

@implementation STCanvasView {
    STEditorAnnotation *_active;
    BOOL _hasActive;
    BOOL _draggingExisting;
    NSInteger _editIndex;
    NSInteger _editHandle;
    NSInteger _editMagnifierPart; // 0 = A 区，1 = B 区
    BOOL _editChanged;
    CGPoint _gestureStartCanvas;
    CGPoint _editOriginalStart, _editOriginalEnd;
    CGRect _editOriginalRect;
    CGFloat _editOriginalLineWidth;
    CGFloat _editOriginalStrength;
    CGFloat _editOriginalRadius; // magnifier A 区宽度，取消手势时与 rect/end/strength 一并还原
    CGRect _editOriginalCanvasRect;
    CGFloat _handleDrawnZoomScale; // 手柄上次实际绘制时的缩放倍率（半径已烘进 backing）
    BOOL _textTapPending;
    CGPoint _textTapStartCanvas;
    CGPoint _textTapNormalized;
    // 涂鸦自动修正（苹果备忘录式）：手指按住且停顿满设定时间才修正，
    // 松手不修正。generation 让旧的停顿计时在移动/松手/取消后自动作废。
    NSUInteger _doodleHoldGeneration;
    CGPoint _doodleHoldAnchorCanvas; // 上次显著移动位置（画布 pt）
    BOOL _doodleShapeLocked; // 本笔已修正锁定，继续移动只调终点
    CGPoint _doodleLockedFixedNormalized; // 直线起点 / 方框·椭圆对角（不动）
    CGPoint _doodleLockedMovingNormalized; // 锁定瞬间终点 / 移动角原位
    CGPoint _doodleLockedFingerNormalized; // 锁定瞬间手指位置（保留抓取偏移）
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _annotations = [NSMutableArray array];
        _selectedIndex = -1;
        _displayZoomScale = 1.0;
        _handleDrawnZoomScale = 1.0;
        _tool = STToolArrow;
        _strokeColor = STEditorAccentColor();
        _thicknessScale = 1.0;
        _highlightAlpha = 0.55;
        _highlightCornerRadius = 12.0;
        _rectCornerRadius = 10.0;
        _mosaicCellSize = 16.0;
        _magnifierRadius = 52.0;
        _magnifierZoom = 2.2;
        _editIndex = -1;
        _editHandle = -1;
        self.multipleTouchEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        // 底图在 imageView 独立图层缓存，本画布只画标注；脏区重绘时
        // drawRect 只收到失效区，底图与区外标注都不重绘（长图关键）。
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}

- (STEditorAnnotation *)activeHighlightAnnotation {
    return (_hasActive && _active.kind == STAnnotationKindHighlight)
        ? _active : nil;
}

// 画布失效同步转发面纱层同区：洞几何/浓度/增删/撤销等所有改动
// 都经画布失效，面纱跟着失效就不会漏同步。无高亮且面纱 backing
// 本来透明时不转发，普通标注绘制不白白重填面纱层；高亮刚删光
// 时 showingVeil 为真，转发一次把残留面纱清掉。
- (BOOL)veilNeedsForward {
    if (!self.veilView) return NO;
    if (self.veilView.showingVeil || [self activeHighlightAnnotation])
        return YES;
    for (STEditorAnnotation *annotation in self.annotations)
        if (annotation.kind == STAnnotationKindHighlight) return YES;
    return NO;
}
- (void)setNeedsDisplay {
    [super setNeedsDisplay];
    // 接管状态先同步（高亮增删可能翻转面纱是否自己画底图），
    // 再转发脏区；删光高亮且面纱 backing 本就透明时也要同步，
    // 否则 imageView 被藏着回不来、底图消失。换壳提交时面纱已
    // 按旧洞/新洞/新壳定向失效，吞掉这一次整层转发，免定向
    // 失效被整层重绘覆盖（旧洞残留靠定向覆盖，不靠整层）。
    [self.veilView syncBaseVisibility];
    if (self.suppressNextVeilForward) {
        self.suppressNextVeilForward = NO;
        return;
    }
    if ([self veilNeedsForward]) [self.veilView setNeedsDisplay];
}
- (void)setNeedsDisplayInRect:(CGRect)rect {
    [super setNeedsDisplayInRect:rect];
    [self.veilView syncBaseVisibility];
    if ([self veilNeedsForward])
        [self.veilView setNeedsDisplayInRect:rect];
}

// 标注在画布上的脏区（含线宽/箭头编号/文字阴影/手柄余量）。
// 高亮面纱虽覆盖全图，但拖动时只有洞的新旧并集在变，洞外
// 面纱不变：脏区只给洞+余量（旧版恒全脏，每帧整画布重绘
// 就是高亮卡的原因，放大镜脏区小所以不卡）。面纱首次出现/
// 消失/浓度变化的全脏由 beginActive/cancel 单独处理。
- (CGRect)dirtyRectForAnnotation:(STEditorAnnotation *)annotation {
    CGSize size = self.bounds.size;
    if (!annotation || size.width <= 0 || size.height <= 0) return self.bounds;
    CGFloat minSide = MIN(size.width, size.height);
    CGFloat fs = STAnnotationFloorScale(annotation, size);
    CGFloat pad = MAX(28.0 * fs, STCanvasLineWidthForAnnotation(annotation, size) * 3.0);
    CGRect r = CGRectZero;
    switch (annotation.kind) {
        case STAnnotationKindArrow: {
            CGPoint a = STPointToCanvas(annotation.start, size);
            CGPoint b = STPointToCanvas(annotation.end, size);
            r = CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
            if (annotation.sequenceNumber > 0)
                pad = MAX(pad, MAX(STCanvasLineWidthForAnnotation(annotation, size) * 2.6,
                                   minSide * 0.023) * 2.0 + 4.0 * fs);
            break;
        }
        case STAnnotationKindShape: {
            // 修正图形按当前几何算脏区，不按原笔画点集：锁定后拖终点
            // 扩大/缩小图形时，新旧范围都要失效重绘。
            if (annotation.shapeKind == STShapeKindLine) {
                CGPoint a = STPointToCanvas(annotation.start, size);
                CGPoint b = STPointToCanvas(annotation.end, size);
                r = CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y),
                               fabs(b.x - a.x), fabs(b.y - a.y));
            } else {
                r = STRectToCanvas(CGRectStandardize(annotation.rect), size);
            }
            break;
        }
        case STAnnotationKindBrush: {
            if (annotation.points.count) {
                // 点集包围盒增量缓存：笔画只追加点，每帧只扩新点，
                // 不整条重扫（长笔画脏区判定 O(新点)）。
                if (annotation.cachedPointCount > annotation.points.count ||
                    annotation.cachedPointCount == 0) {
                    annotation.cachedPointCount = 0;
                    annotation.cachedPointBounds = CGRectNull;
                }
                CGRect bounds = annotation.cachedPointBounds;
                for (NSUInteger i = annotation.cachedPointCount;
                     i < annotation.points.count; i++) {
                    CGPoint p = annotation.points[i].CGPointValue;
                    CGRect pointRect = CGRectMake(p.x, p.y, 0, 0);
                    bounds = CGRectIsNull(bounds) ? pointRect
                                                  : CGRectUnion(bounds, pointRect);
                }
                annotation.cachedPointBounds = bounds;
                annotation.cachedPointCount = annotation.points.count;
                r = STRectToCanvas(bounds, size);
            } else {
                r = STRectToCanvas(annotation.rect, size);
            }
            break;
        }
        case STAnnotationKindText:
            r = [self canvasRectForTextAnnotation:annotation];
            pad = MAX(pad, MAX(10.0 * fs, annotation.lineWidth * minSide) * 0.25);
            break;
        case STAnnotationKindMagnifier:
            r = CGRectUnion(STRectToCanvas(CGRectStandardize(annotation.rect), size),
                            STMagnifierBRect(annotation, size));
            pad = MAX(pad, 20.0 * fs); // B 区阴影
            break;
        default:
            r = STRectToCanvas(CGRectStandardize(annotation.rect), size);
            break;
    }
    if (CGRectIsEmpty(r) && r.size.width <= 0 && r.size.height <= 0) return self.bounds;
    return CGRectIntersection(CGRectInset(r, -pad, -pad), self.bounds);
}
- (void)invalidateRect:(CGRect)rect {
    if (CGRectIsEmpty(rect)) return;
    if (CGRectContainsRect(rect, self.bounds)) [self setNeedsDisplay];
    else [self setNeedsDisplayInRect:rect];
}
- (void)invalidateAnnotation:(STEditorAnnotation *)annotation {
    [self invalidateRect:[self dirtyRectForAnnotation:annotation]];
}
- (void)invalidateFromRect:(CGRect)oldRect toAnnotation:(STEditorAnnotation *)annotation {
    [self invalidateRect:CGRectUnion(oldRect, [self dirtyRectForAnnotation:annotation])];
}
// 高亮拖动只脏新旧洞的差集条带：洞内部面纱/底图不变，
// 旧版脏新旧洞并集，洞拖得越大每帧重绘面积越大，就是
// 高亮卡。差集拆成至多 8 条矩形（旧减新 + 新减旧），
// 每条外扩圆角余量。面纱浓度变化的全脏仍走 begin/cancel。
- (void)invalidateHighlightHoleFrom:(CGRect)oldHole
                                 to:(CGRect)newHole
                                pad:(CGFloat)pad {
    CGRect holes[2] = {oldHole, newHole};
    for (int i = 0; i < 2; i++) {
        CGRect a = holes[i];
        CGRect b = holes[1 - i];
        if (CGRectIsEmpty(a)) continue;
        CGRect strips[4];
        int n = 0;
        if (CGRectIsEmpty(b) || !CGRectIntersectsRect(a, b)) {
            strips[n++] = a;
        } else {
            if (CGRectGetMinX(b) > CGRectGetMinX(a))
                strips[n++] = CGRectMake(CGRectGetMinX(a),
                    CGRectGetMinY(a),
                    CGRectGetMinX(b) - CGRectGetMinX(a),
                    CGRectGetHeight(a));
            if (CGRectGetMaxX(b) < CGRectGetMaxX(a))
                strips[n++] = CGRectMake(CGRectGetMaxX(b),
                    CGRectGetMinY(a),
                    CGRectGetMaxX(a) - CGRectGetMaxX(b),
                    CGRectGetHeight(a));
            CGFloat midX = MAX(CGRectGetMinX(a), CGRectGetMinX(b));
            CGFloat midW = MIN(CGRectGetMaxX(a), CGRectGetMaxX(b)) - midX;
            if (midW > 0 && CGRectGetMinY(b) > CGRectGetMinY(a))
                strips[n++] = CGRectMake(midX, CGRectGetMinY(a),
                    midW, CGRectGetMinY(b) - CGRectGetMinY(a));
            if (midW > 0 && CGRectGetMaxY(b) < CGRectGetMaxY(a))
                strips[n++] = CGRectMake(midX, CGRectGetMaxY(b),
                    midW, CGRectGetMaxY(a) - CGRectGetMaxY(b));
        }
        for (int s = 0; s < n; s++)
            [self invalidateRect:CGRectIntersection(
                CGRectInset(strips[s], -pad, -pad), self.bounds)];
    }
}
- (CGRect)highlightHoleForAnnotation:(STEditorAnnotation *)annotation {
    if (!annotation) return CGRectZero;
    return CGRectIntersection(
        STRectToCanvas(CGRectStandardize(annotation.rect),
                       self.bounds.size), self.bounds);
}
- (CGFloat)highlightPadForAnnotation:(STEditorAnnotation *)annotation {
    CGFloat minSide = MIN(self.bounds.size.width,
                          self.bounds.size.height);
    return annotation.cornerRadius * minSide + 2.0;
}

- (BOOL)isDrawingTool:(STTool)tool {
    return STToolIsStyleTool(tool);
}

- (void)commitExternalAnnotation:(STEditorAnnotation *)annotation {
    if (!annotation) return;
    [self.delegate canvasWillChange:self];
    [self.annotations addObject:annotation];
    if (STAnnotationIsEditable(annotation)) self.selectedIndex = (NSInteger)self.annotations.count - 1;
    [self.delegate canvasDidChange:self];
    [self invalidateAnnotation:annotation];
}

- (CGPoint)clampedCanvasPoint:(CGPoint)p {
    return CGPointMake(MIN(MAX(0.0, p.x), CGRectGetWidth(self.bounds)),
                       MIN(MAX(0.0, p.y), CGRectGetHeight(self.bounds)));
}

- (CGPoint)normalizedPointForCanvasPoint:(CGPoint)p {
    return STPointToNormalized([self clampedCanvasPoint:p], self.bounds.size);
}

#pragma mark hit testing

- (STEditorAnnotation *)selectedAnnotation {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.annotations.count) return nil;
    return self.annotations[(NSUInteger)self.selectedIndex];
}

- (CGRect)canvasRectForTextAnnotation:(STEditorAnnotation *)annotation {
    CGSize size = self.bounds.size;
    if (!annotation.text.length || size.width <= 0 || size.height <= 0) return CGRectZero;
    // 测量缓存：脏区判定每帧调用，未变不重测文字。
    if ([annotation.cachedTextMeasure isEqualToString:annotation.text] &&
        annotation.cachedTextLineWidth == annotation.lineWidth &&
        CGPointEqualToPoint(annotation.cachedTextStart, annotation.start) &&
        CGSizeEqualToSize(annotation.cachedTextCanvasSize, size))
        return annotation.cachedTextCanvasRect;
    CGFloat minSide = MIN(size.width, size.height);
    CGFloat fs = STAnnotationFloorScale(annotation, size);
    CGFloat fontSize = MAX(10.0 * fs, annotation.lineWidth * minSide);
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByWordWrapping;
    NSDictionary<NSAttributedStringKey, id> *attrs = @{
        NSFontAttributeName: font,
        NSParagraphStyleAttributeName: paragraph
    };
    // 与绘制一致：start 是中心、按画布宽换行测量、不钳 rect 进画布。
    CGFloat maxTextWidth = MAX(40.0 * fs, size.width - 16.0 * fs);
    CGRect measured = [annotation.text boundingRectWithSize:CGSizeMake(maxTextWidth, CGFLOAT_MAX)
                                                     options:NSStringDrawingUsesLineFragmentOrigin
                                                  attributes:attrs context:nil];
    CGPoint center = STPointToCanvas(annotation.start, size);
    CGRect result = CGRectMake(center.x - measured.size.width / 2.0,
                      center.y - measured.size.height / 2.0,
                      MAX(1.0, measured.size.width), MAX(1.0, measured.size.height));
    annotation.cachedTextMeasure = annotation.text;
    annotation.cachedTextLineWidth = annotation.lineWidth;
    annotation.cachedTextStart = annotation.start;
    annotation.cachedTextCanvasSize = size;
    annotation.cachedTextCanvasRect = result;
    return result;
}

- (NSArray<NSValue *> *)handlesForAnnotation:(STEditorAnnotation *)annotation {
    CGSize size = self.bounds.size;
    if (annotation.kind == STAnnotationKindText) {
        // 单个把手在文字右下角：拖动实时放大/缩小字号
        CGRect r = [self canvasRectForTextAnnotation:annotation];
        if (CGRectIsEmpty(r)) return @[];
        return @[[NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))]];
    }
    if (annotation.kind == STAnnotationKindArrow) {
        return @[[NSValue valueWithCGPoint:STPointToCanvas(annotation.start, size)],
                 [NSValue valueWithCGPoint:STPointToCanvas(annotation.end, size)]];
    }
    if (annotation.kind == STAnnotationKindMagnifier) {
        // 方形：0-3 = A 区四角（TL/TR/BR/BL，拖动调 A 大小），
        // 4-7 = B 区四角（同序，拖动调倍数放大缩小 B 内容）。
        // 圆形只要一个点：贴在 B 区正圆边上，默认右下 45°，拖动时
        // 角度跟手指绕 B 中心走（点始终在手指方向的圆边上），
        // 径向距离调倍数；A 区直径走 A 区滑杆，A/B 主体照常拖动
        // 移位，不再围四个点。单点在数组里是第 0 个，
        // handleAtPoint 映射回 B 区把手号 4。
        CGRect a = STRectToCanvas(CGRectStandardize(annotation.rect), size);
        CGRect b = STMagnifierBRect(annotation, size);
        if (annotation.magnifierCircle) {
            CGPoint bc = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
            CGFloat br = b.size.width / 2.0;
            CGFloat angle = annotation.magnifierHandleAngle;
            return @[[NSValue valueWithCGPoint:CGPointMake(
                bc.x + br * cos(angle), bc.y + br * sin(angle))]];
        }
        return @[[NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(a), CGRectGetMinY(a))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(a), CGRectGetMinY(a))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(a), CGRectGetMaxY(a))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(a), CGRectGetMaxY(a))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(b), CGRectGetMinY(b))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(b), CGRectGetMinY(b))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(b), CGRectGetMaxY(b))],
                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(b), CGRectGetMaxY(b))]];
    }
    CGRect r = STRectToCanvas(annotation.rect, size);
    return @[[NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMinY(r))],
             [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r))],
             [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))],
             [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r))]];
}

- (void)updateDisplayZoomScale:(CGFloat)scale forceHandleRedraw:(BOOL)force {
    _displayZoomScale = scale;
    // 画布内容（面纱/标注）不随缩放变，transform 由 GPU 缩放现成
    // backing 即可；唯一随倍率变的是手柄半径。没选中/绘制中手柄
    // 没画，直接记倍率，恢复绘制时自然按新倍率画。
    STEditorAnnotation *selected = _hasActive ? nil : [self selectedAnnotation];
    if (!selected) { _handleDrawnZoomScale = scale; return; }
    CGFloat drawn = _handleDrawnZoomScale > 0 ? _handleDrawnZoomScale : scale;
    if (fabs(scale - drawn) < 0.001) return;
    CGFloat ratio = scale / drawn;
    // 捏合中手柄屏幕尺寸偏差 25% 内不重绘：失效区会被系统并成
    // 手柄包围盒，选中大高亮洞时等于整洞重填面纱，每帧做就卡。
    if (!force && ratio > 0.8 && ratio < 1.25) return;
    _handleDrawnZoomScale = scale;
    CGFloat radius = MAX(5.5 / MAX(0.01, drawn),
                         5.5 / MAX(0.01, scale)) + 2.0;
    NSMutableArray<NSValue *> *points =
        [[self handlesForAnnotation:selected] mutableCopy];
    if (selected.kind == STAnnotationKindMagnifier &&
        selected.magnifierCircle) {
        // A 区中心圆点标识与手柄同为屏幕恒定尺寸，缩放修正一并失效。
        CGRect a = STRectToCanvas(CGRectStandardize(selected.rect),
                                  self.bounds.size);
        [points addObject:[NSValue valueWithCGPoint:
            CGPointMake(CGRectGetMidX(a), CGRectGetMidY(a))]];
    }
    for (NSValue *value in points) {
        CGPoint p = value.CGPointValue;
        // 手柄只在画布层，失效直达 super 不转发面纱：缩放中手柄
        // 尺寸修正不连带面纱重绘闪烁，面纱只走 transform。
        [super setNeedsDisplayInRect:CGRectIntersection(
            CGRectMake(p.x - radius, p.y - radius,
                       radius * 2.0, radius * 2.0), self.bounds)];
    }
}

- (NSInteger)handleAtPoint:(CGPoint)point forAnnotation:(STEditorAnnotation *)annotation {
    NSArray<NSValue *> *handles = [self handlesForAnnotation:annotation];
    if (annotation.kind == STAnnotationKindMagnifier) {
        // 放大镜角把手只认角附近一小圈，且按屏幕 pt 恒定：画布被 transform
        // 放大后坐标是画布 pt，旧 20pt 热区在 8x 缩放下等于屏幕 160pt，
        // 拖 A 主体老被角吞掉。主体核心区优先：落在 A/B 核心内且不在角的
        // 极近处，一律按主体拖动；多角接近时取最近的角，不取列表顺序。
        CGFloat zoom = MAX(0.01, self.displayZoomScale); // 缩小到 1/6 时热区仍按屏幕 pt 恒定
        // 圆形只有一个点：热区放大到屏幕 18pt，手指压在点边上
        // 也能抓住调倍数（旧 11pt 太小，稍偏就变成拖 B 主体，
        // 表现为放大缩小不跟手）；方形四角保持 11pt 防吞主体。
        CGFloat handleRadius = (annotation.magnifierCircle ? 18.0 : 11.0) / zoom;
        CGFloat exactRadius = 6.0 / zoom;
        CGFloat coreInset = 9.0 / zoom;
        NSInteger nearest = -1;
        CGFloat nearestDistance = CGFLOAT_MAX;
        for (NSUInteger i = 0; i < handles.count; i++) {
            CGPoint h = handles[i].CGPointValue;
            CGFloat distance = hypot(point.x - h.x, point.y - h.y);
            if (distance < nearestDistance) {
                nearestDistance = distance;
                nearest = (NSInteger)i;
            }
        }
        if (nearest < 0 || nearestDistance > handleRadius) return -1;
        // 圆形单点在圆边上，手指落在点内侧（B 核心区）也算抓点，
        // 不走主体优先，否则贴边抓点老被 B 主体拖动吞掉。
        if (!annotation.magnifierCircle && nearestDistance > exactRadius) {
            CGSize size = self.bounds.size;
            CGRect a = STRectToCanvas(CGRectStandardize(annotation.rect), size);
            CGRect b = STMagnifierBRect(annotation, size);
            BOOL inCoreA = a.size.width > coreInset * 2.0 && a.size.height > coreInset * 2.0 &&
                CGRectContainsPoint(CGRectInset(a, coreInset, coreInset), point);
            BOOL inCoreB = b.size.width > coreInset * 2.0 && b.size.height > coreInset * 2.0 &&
                CGRectContainsPoint(CGRectInset(b, coreInset, coreInset), point);
            if (inCoreA || inCoreB) return -1; // 主体优先，交给 body 拖动
        }
        // 圆形只有一个点（数组第 0 个），映射回 B 区把手号，
        // applyHandleDrag 按拖 B 角调倍数、主体归属记 B 区。
        if (annotation.magnifierCircle) return 4;
        return nearest;
    }
    // 把手热区屏幕 20pt 恒定（与放大镜同口径）：放大后不吞主体拖动。
    CGFloat handleRadius = 20.0 / STEditorClampedZoom(self.displayZoomScale);
    for (NSUInteger i = 0; i < handles.count; i++) {
        CGPoint h = handles[i].CGPointValue;
        if (hypot(point.x - h.x, point.y - h.y) <= handleRadius) return (NSInteger)i;
    }
    return -1;
}

- (void)clampMagnifierDisplayForAnnotation:(STEditorAnnotation *)annotation {
    CGSize size = self.bounds.size;
    if (annotation.kind != STAnnotationKindMagnifier || size.width <= 0 || size.height <= 0) return;
    CGRect a = CGRectStandardize(annotation.rect);
    if (annotation.magnifierCircle) {
        // 圆形 A 区固定正圆：任何路径（滑杆/切换/旧椭圆）进来
        // 都钳成正方形。只钳中心在画布内，整圆可探出画布——
        // 旧版整圆钳回画布，A 点拉到顶边还差一个半径上不去。
        CGRect ac = STRectToCanvas(a, size);
        CGFloat side = MIN(MAX(ac.size.width, ac.size.height),
                           MIN(size.width, size.height));
        CGPoint c = CGPointMake(
            MIN(MAX(0.0, CGRectGetMidX(ac)), size.width),
            MIN(MAX(0.0, CGRectGetMidY(ac)), size.height));
        ac = CGRectMake(c.x - side / 2.0, c.y - side / 2.0,
                        side, side);
        a = STRectToNormalized(ac, size);
        annotation.radius = side;
    } else {
        a.origin.x = MIN(MAX(0.0, a.origin.x),
                         MAX(0.0, 1.0 - a.size.width));
        a.origin.y = MIN(MAX(0.0, a.origin.y),
                         MAX(0.0, 1.0 - a.size.height));
    }
    annotation.rect = a;
    CGRect bRect = STMagnifierBRect(annotation, size);
    CGPoint center = CGPointMake(CGRectGetMidX(bRect), CGRectGetMidY(bRect));
    annotation.end = STPointToNormalized(center, size);
}

- (BOOL)point:(CGPoint)point insideBodyOfAnnotation:(STEditorAnnotation *)annotation {
    CGSize size = self.bounds.size;
    if (annotation.kind == STAnnotationKindArrow) {
        CGPoint s = STPointToCanvas(annotation.start, size);
        CGPoint e = STPointToCanvas(annotation.end, size);
        CGFloat w = STCanvasLineWidthForAnnotation(annotation, size);
        CGFloat dx = e.x - s.x, dy = e.y - s.y;
        CGFloat len2 = dx * dx + dy * dy;
        CGFloat t = len2 > 1e-6 ? ((point.x - s.x) * dx + (point.y - s.y) * dy) / len2 : 0.0;
        t = MAX(0.0, MIN(1.0, t));
        CGPoint closest = CGPointMake(s.x + dx * t, s.y + dy * t);
        CGFloat u = 1.0 / STEditorClampedZoom(self.displayZoomScale);
        return hypot(point.x - closest.x, point.y - closest.y) <= MAX(16.0 * u, w * 1.6 + 8.0 * u);
    }
    if (annotation.kind == STAnnotationKindRectangle || annotation.kind == STAnnotationKindHighlight || annotation.kind == STAnnotationKindMosaic) {
        CGRect r = STRectToCanvas(annotation.rect, size);
        if (CGRectGetWidth(r) <= 0 || CGRectGetHeight(r) <= 0) return NO;
        if (annotation.kind == STAnnotationKindHighlight) return CGRectContainsPoint(r, point);
        CGFloat expand = 12.0 / STEditorClampedZoom(self.displayZoomScale);
        CGRect expanded = CGRectInset(r, -expand, -expand);
        return CGRectContainsPoint(expanded, point);
    }
    if (annotation.kind == STAnnotationKindMagnifier) {
        // 主体热区放大（A 外扩屏幕 16pt、B 外扩 12pt，按缩放反比恒定），
        // 与缩小后的角热区配合，拖主体不再靠抢角。
        CGFloat zoom = MAX(0.01, self.displayZoomScale); // 缩小到 1/6 时热区仍按屏幕 pt 恒定
        CGFloat aExpand = 16.0 / zoom, bExpand = 12.0 / zoom;
        CGRect a = CGRectInset(STRectToCanvas(CGRectStandardize(annotation.rect), size),
                               -aExpand, -aExpand);
        CGRect b = CGRectInset(STMagnifierBRect(annotation, size), -bExpand, -bExpand);
        return CGRectContainsPoint(a, point) || CGRectContainsPoint(b, point);
    }
    if (annotation.kind == STAnnotationKindText) {
        CGRect r = [self canvasRectForTextAnnotation:annotation];
        CGFloat expand = 8.0 / STEditorClampedZoom(self.displayZoomScale);
        return !CGRectIsEmpty(r) && CGRectContainsPoint(CGRectInset(r, -expand, -expand), point);
    }
    return NO;
}

// 放大镜主体归属：A/B 重叠时 A 优先。旧判定先看 B，A 落进 B 区后
// 拖 A 实际在移 B，表现为 A 拖不动/拖动怪。先认 A 实体、再 B 实体，
// 都不在实体内才看外扩热区（同样 A 先）。
- (NSInteger)magnifierPartAtPoint:(CGPoint)point forAnnotation:(STEditorAnnotation *)annotation {
    CGSize size = self.bounds.size;
    CGRect a = STRectToCanvas(CGRectStandardize(annotation.rect), size);
    CGRect b = STMagnifierBRect(annotation, size);
    if (annotation.magnifierCircle) {
        // 圆形样式按椭圆方程命中，角上空白不抢拖动。
        CGFloat ax = (point.x - CGRectGetMidX(a)) / MAX(1.0, a.size.width / 2.0);
        CGFloat ay = (point.y - CGRectGetMidY(a)) / MAX(1.0, a.size.height / 2.0);
        if (ax * ax + ay * ay <= 1.0) return 0;
        CGFloat bx = (point.x - CGRectGetMidX(b)) / MAX(1.0, b.size.width / 2.0);
        CGFloat by = (point.y - CGRectGetMidY(b)) / MAX(1.0, b.size.height / 2.0);
        if (bx * bx + by * by <= 1.0) return 1;
    } else {
        if (CGRectContainsPoint(a, point)) return 0;
        if (CGRectContainsPoint(b, point)) return 1;
    }
    CGFloat zoom = MAX(0.01, self.displayZoomScale); // 缩小到 1/6 时热区仍按屏幕 pt 恒定
    CGFloat aExpand = 16.0 / zoom, bExpand = 12.0 / zoom;
    if (CGRectContainsPoint(CGRectInset(a, -aExpand, -aExpand), point)) return 0;
    if (CGRectContainsPoint(CGRectInset(b, -bExpand, -bExpand), point)) return 1;
    return 0;
}

#pragma mark doodle auto-correct (hold to snap, Apple Notes style)

// 作废未触发的停顿计时（移动/松手/取消/新笔画时调用）。
- (void)cancelDoodleHoldTimer {
    _doodleHoldGeneration++;
}

// 手指仍按下且静止满设定时间后尝试修正当前涂鸦笔画。设定 0 秒按
// 最短停顿 0.1 秒处理，避免落笔瞬间就锁定、根本画不成笔画。
- (void)scheduleDoodleHoldTimer {
    [self cancelDoodleHoldTimer];
    if (!STDoodleAutoCorrectEnabled() || !_hasActive || !_active ||
        _active.kind != STAnnotationKindBrush || _doodleShapeLocked) return;
    CGFloat delay = MAX(0.1, STDoodleAutoCorrectDelay());
    NSUInteger generation = _doodleHoldGeneration;
    STEditorAnnotation *stroke = _active;
    __weak STCanvasView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(delay * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        STCanvasView *canvas = weakSelf;
        if (!canvas || generation != canvas->_doodleHoldGeneration ||
            !canvas->_hasActive || canvas->_active != stroke ||
            stroke.kind != STAnnotationKindBrush ||
            canvas->_doodleShapeLocked) return;
        [canvas trySnapActiveDoodleStroke];
    });
}

// 停顿到时：识别成功就地把当前笔画转成标准图形并锁定（手指还没松，
// 继续移动只调终点）；识别失败保持自由笔画，等下次移动后再停顿重试。
- (void)trySnapActiveDoodleStroke {
    if (!_hasActive || !_active || _active.kind != STAnnotationKindBrush) return;
    STEditorAnnotation *stroke = _active;
    CGPoint startN = stroke.start, endN = stroke.end;
    CGRect rectN = CGRectZero;
    NSInteger recognized = STRecognizeShape(stroke.points, self.bounds.size,
                                            self.displayZoomScale,
                                            &startN, &endN, &rectN);
    if (recognized < 0) return;
    CGRect oldRect = [self dirtyRectForAnnotation:stroke];
    stroke.kind = STAnnotationKindShape;
    stroke.shapeKind = (STShapeKind)recognized;
    _doodleShapeLocked = YES;
    _doodleLockedFingerNormalized =
        [self normalizedPointForCanvasPoint:_doodleHoldAnchorCanvas];
    if (recognized == STShapeKindLine) {
        stroke.start = startN;
        stroke.end = endN;
        stroke.rect = CGRectZero;
        _doodleLockedFixedNormalized = startN;
        _doodleLockedMovingNormalized = endN;
    } else {
        stroke.rect = CGRectStandardize(rectN);
        // 移动角 = 离手指最近的角，对角固定；保留抓取偏移，
        // 继续移动时图形不跳、只随手指位移调这个角。
        CGRect r = stroke.rect;
        CGPoint corners[4] = {
            CGPointMake(CGRectGetMinX(r), CGRectGetMinY(r)),
            CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r)),
            CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r)),
            CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r))
        };
        NSInteger nearest = 0;
        CGFloat nearestDistance = CGFLOAT_MAX;
        for (NSInteger i = 0; i < 4; i++) {
            CGFloat d = hypot(corners[i].x - _doodleLockedFingerNormalized.x,
                              corners[i].y - _doodleLockedFingerNormalized.y);
            if (d < nearestDistance) { nearestDistance = d; nearest = i; }
        }
        _doodleLockedMovingNormalized = corners[nearest];
        _doodleLockedFixedNormalized = corners[(nearest + 2) % 4];
        stroke.start = _doodleLockedFixedNormalized;
        stroke.end = _doodleLockedMovingNormalized;
    }
    stroke.cachedPointCount = 0;
    [self invalidateRect:CGRectUnion(oldRect,
        [self dirtyRectForAnnotation:stroke])];
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
}

#pragma mark touch handling

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    UITouch *touch = touches.anyObject;
    if (!touch) return;
    CGPoint p = [self clampedCanvasPoint:[touch locationInView:self]];
    _gestureStartCanvas = p;
    _draggingExisting = NO;
    _editIndex = -1;
    _editHandle = -1;
    _editMagnifierPart = 0;
    _editChanged = NO;
    _hasActive = NO;
    _active = nil;
    [self cancelDoodleHoldTimer];
    _doodleShapeLocked = NO;

    // 1. Handles of the currently selected annotation always win.
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.annotations.count) {
        STEditorAnnotation *selected = self.annotations[(NSUInteger)self.selectedIndex];
        NSInteger handle = [self handleAtPoint:p forAnnotation:selected];
        if (handle >= 0) {
            if (selected.kind == STAnnotationKindMagnifier)
                _editMagnifierPart = handle >= 4 ? 1 : 0;
            [self beginEditingIndex:self.selectedIndex handle:handle];
            return;
        }
    }

    // 2. Topmost editable annotation (handle first, then body).
    NSInteger hitIndex = -1, hitHandle = -1;
    for (NSInteger i = (NSInteger)self.annotations.count - 1; i >= 0; i--) {
        STEditorAnnotation *annotation = self.annotations[(NSUInteger)i];
        if (!STAnnotationIsEditable(annotation)) continue;
        NSInteger handle = [self handleAtPoint:p forAnnotation:annotation];
        if (handle >= 0) { hitIndex = i; hitHandle = handle; break; }
        if ([self point:p insideBodyOfAnnotation:annotation]) { hitIndex = i; hitHandle = -1; break; }
    }
    if (hitIndex >= 0) {
        STEditorAnnotation *hit = self.annotations[(NSUInteger)hitIndex];
        if (hit.kind == STAnnotationKindMagnifier) {
            if (hitHandle >= 0) _editMagnifierPart = hitHandle >= 4 ? 1 : 0;
            else _editMagnifierPart = [self magnifierPartAtPoint:p forAnnotation:hit];
        }
        STEditorAnnotation *previouslySelected = [self selectedAnnotation];
        self.selectedIndex = hitIndex;
        if (previouslySelected && previouslySelected != hit)
            [self invalidateAnnotation:previouslySelected]; // 旧手柄消失，只脏旧标注区
        UISelectionFeedbackGenerator *feedback = [[UISelectionFeedbackGenerator alloc] init];
        [feedback selectionChanged];
        [self.delegate canvas:self didSelectAnnotation:self.annotations[(NSUInteger)hitIndex]];
        [self beginEditingIndex:hitIndex handle:hitHandle];
        return;
    }

    // 3. Empty space: deselect and possibly start a new annotation.
    STEditorAnnotation *deselected = [self selectedAnnotation];
    self.selectedIndex = -1;
    if (![self isDrawingTool:self.tool]) { [self invalidateAnnotation:deselected]; return; }
    if (self.tool == STToolText) {
        _textTapPending = YES;
        _textTapStartCanvas = p;
        _textTapNormalized = [self normalizedPointForCanvasPoint:p];
        [self invalidateAnnotation:deselected];
        return;
    }
    [self invalidateAnnotation:deselected];
    [self beginActiveAtCanvasPoint:p];
}

- (void)beginEditingIndex:(NSInteger)index handle:(NSInteger)handle {
    if (index < 0 || index >= (NSInteger)self.annotations.count) return;
    STEditorAnnotation *annotation = self.annotations[(NSUInteger)index];
    _draggingExisting = YES;
    _editIndex = index;
    _editHandle = handle;
    _editChanged = NO;
    _editOriginalStart = annotation.start;
    _editOriginalEnd = annotation.end;
    _editOriginalRect = CGRectStandardize(annotation.rect);
    _editOriginalLineWidth = annotation.lineWidth;
    _editOriginalStrength = annotation.strength;
    _editOriginalRadius = annotation.radius;
    _editOriginalCanvasRect = annotation.kind == STAnnotationKindText
        ? [self canvasRectForTextAnnotation:annotation]
        : STRectToCanvas(annotation.rect, self.bounds.size);
    [self invalidateAnnotation:annotation]; // 选中手柄出现
}

- (void)beginActiveAtCanvasPoint:(CGPoint)p {
    STEditorAnnotation *annotation = [[STEditorAnnotation alloc] init];
    annotation.color = self.strokeColor ?: STEditorAccentColor();
    // 尺寸图像坐标固定：滑杆值原样写进图像坐标，不除以显示缩放
    // （见 STNormalizedWidthForTool）；creationMinSide 供绘制下限
    // 按渲染/画布比折算，creationZoom 旧字段恒 1。
    CGFloat minSide = MAX(1.0, MIN(self.bounds.size.width, self.bounds.size.height));
    annotation.creationZoom = 1.0;
    annotation.creationMinSide = minSide;
    if (self.tool == STToolMagnifier) {
        // 倍数隔离：只存标注自身 strength（+radius/rect/end），不读不写
        // 共享 thicknessScale/lineWidth，避免污染其他工具粗细。
        annotation.thicknessScale = 1.0;
        annotation.lineWidth = 0.0;
    } else {
        annotation.thicknessScale = self.thicknessScale;
        annotation.lineWidth = STNormalizedWidthForTool(self.tool, self.thicknessScale, self.bounds.size);
    }
    if (self.tool == STToolMosaic) {
        // 颗粒滑杆是图像 pt；thicknessScale 记落笔颗粒值，选中后
        // 滑杆同步/等比编辑以它为准（旧标注为 1，走 lineWidth 反推）。
        annotation.thicknessScale = MAX(4.0, self.mosaicCellSize);
        annotation.lineWidth = MAX(4.0, self.mosaicCellSize) / minSide;
    } else if (self.tool == STToolHighlight) {
        annotation.strength = MAX(0.15, MIN(0.85, self.highlightAlpha));
        annotation.cornerRadius = MAX(0.0, self.highlightCornerRadius) / minSide;
    } else if (self.tool == STToolRectangle) {
        annotation.cornerRadius = MAX(0.0, self.rectCornerRadius) / minSide;
    } else if (self.tool == STToolMagnifier) {
        annotation.magnifierCircle = self.magnifierCircle;
        annotation.radius = MAX(40.0, self.magnifierRadius); // A 区宽度图像 pt（滑杆即原图大小）
        annotation.strength = MAX(1.2, MIN(4.0, self.magnifierZoom));
        if (CGColorGetAlpha(annotation.color.CGColor) < 0.02)
            annotation.color = STEditorAccentColor();
    }
    CGPoint normalized = [self normalizedPointForCanvasPoint:p];
    annotation.start = normalized;
    annotation.end = normalized;
    annotation.rect = CGRectZero;
    switch (self.tool) {
        case STToolArrow: annotation.kind = STAnnotationKindArrow; break;
        case STToolDoodle: annotation.kind = STAnnotationKindBrush; break;
        case STToolMosaic: annotation.kind = STAnnotationKindMosaic; break;
        case STToolRectangle: annotation.kind = STAnnotationKindRectangle; break;
        case STToolHighlight: annotation.kind = STAnnotationKindHighlight; break;
        case STToolMagnifier: annotation.kind = STAnnotationKindMagnifier; break;
        default: return;
    }
    if (self.tool == STToolDoodle) {
        [annotation.points addObject:[NSValue valueWithCGPoint:normalized]];
    }
    _active = annotation;
    _hasActive = YES;
    _doodleShapeLocked = NO;
    _doodleHoldAnchorCanvas = p;
    if (annotation.kind == STAnnotationKindBrush) [self scheduleDoodleHoldTimer];
    if (annotation.kind == STAnnotationKindHighlight &&
        annotation.strength > STHighlightAlphaForAnnotations(self.annotations))
        [self setNeedsDisplay]; // 面纱首次出现/变浓：全图压暗一次
    else
        [self invalidateAnnotation:annotation];
}

- (void)updateActiveToCanvasPoint:(CGPoint)p {
    if (!_hasActive || !_active) return;
    STEditorAnnotation *annotation = _active;
    CGPoint normalized = [self normalizedPointForCanvasPoint:p];
    if (annotation.kind == STAnnotationKindArrow) {
        annotation.end = normalized;
    } else if (annotation.kind == STAnnotationKindMagnifier) {
        // 拖选 A 区；B 区默认落在 A 上方（不够则下方），松手后可再拖 B 移位。
        // 圆形 A 区固定正圆：边长取拖动长边、起点为角，不拉椭圆。
        if (annotation.magnifierCircle) {
            CGSize size = self.bounds.size;
            CGPoint startC = STPointToCanvas(annotation.start, size);
            CGFloat side = MAX(fabs(p.x - startC.x), fabs(p.y - startC.y));
            side = MIN(side, MIN(size.width, size.height));
            CGFloat x0 = p.x >= startC.x ? startC.x : startC.x - side;
            CGFloat y0 = p.y >= startC.y ? startC.y : startC.y - side;
            // 只钳中心在画布内，整圆可探出（与拖 A 点同口径，
            // 往上拉创建 A 点也能到顶边，不被整圆钳回）。
            CGFloat cx = MIN(MAX(0.0, x0 + side / 2.0), size.width);
            CGFloat cy = MIN(MAX(0.0, y0 + side / 2.0), size.height);
            annotation.rect = STRectToNormalized(
                CGRectMake(cx - side / 2.0, cy - side / 2.0,
                           side, side), size);
        } else {
            annotation.rect = CGRectStandardize(CGRectMake(
                MIN(annotation.start.x, normalized.x), MIN(annotation.start.y, normalized.y),
                fabs(normalized.x - annotation.start.x), fabs(normalized.y - annotation.start.y)));
        }
        CGRect aCanvas = STRectToCanvas(annotation.rect, self.bounds.size);
        CGFloat fs = STAnnotationFloorScale(annotation, self.bounds.size);
        CGSize bSize = STMagnifierBSize(aCanvas, annotation.strength, self.bounds.size, fs, annotation.magnifierCircle);
        CGPoint bCenter = STMagnifierDefaultBCenter(aCanvas, bSize, self.bounds.size, fs);
        annotation.end = STPointToNormalized(bCenter, self.bounds.size);
    } else if (annotation.kind == STAnnotationKindRectangle || annotation.kind == STAnnotationKindHighlight || annotation.kind == STAnnotationKindMosaic) {
        annotation.end = normalized;
        annotation.rect = CGRectStandardize(STRectToNormalized(
            CGRectMake(MIN(annotation.start.x, normalized.x), MIN(annotation.start.y, normalized.y),
                       fabs(normalized.x - annotation.start.x), fabs(normalized.y - annotation.start.y)),
            CGSizeMake(1, 1)));
    } else if (annotation.kind == STAnnotationKindShape) {
        // 已修正锁定：不恢复自由笔画，手指位移只调终点（直线终点 /
        // 方框·椭圆移动角），起点/对角固定，抓取偏移保留不跳。
        CGPoint moving = CGPointMake(
            MIN(MAX(0.0, _doodleLockedMovingNormalized.x +
                    (normalized.x - _doodleLockedFingerNormalized.x)), 1.0),
            MIN(MAX(0.0, _doodleLockedMovingNormalized.y +
                    (normalized.y - _doodleLockedFingerNormalized.y)), 1.0));
        annotation.end = moving;
        if (annotation.shapeKind == STShapeKindLine) {
            annotation.start = _doodleLockedFixedNormalized;
        } else {
            annotation.start = _doodleLockedFixedNormalized;
            annotation.rect = CGRectStandardize(CGRectMake(
                MIN(_doodleLockedFixedNormalized.x, moving.x),
                MIN(_doodleLockedFixedNormalized.y, moving.y),
                fabs(moving.x - _doodleLockedFixedNormalized.x),
                fabs(moving.y - _doodleLockedFixedNormalized.y)));
        }
    } else if (annotation.kind == STAnnotationKindBrush) {
        CGPoint last = annotation.points.lastObject.CGPointValue;
        if (hypot(normalized.x - last.x, normalized.y - last.y) * MIN(self.bounds.size.width, self.bounds.size.height) >=
            1.2 / STEditorClampedZoom(self.displayZoomScale)) { // 采样间距屏幕恒定，放大描线不折线化
            [annotation.points addObject:[NSValue valueWithCGPoint:normalized]];
        }
    }
}

- (void)applyHandleDragToPoint:(CGPoint)p {
    if (_editIndex < 0 || _editIndex >= (NSInteger)self.annotations.count) return;
    STEditorAnnotation *annotation = self.annotations[(NSUInteger)_editIndex];
    CGSize size = self.bounds.size;
    CGPoint normalized = [self normalizedPointForCanvasPoint:p];

    if (annotation.kind == STAnnotationKindMagnifier) {
        CGRect original = CGRectStandardize(_editOriginalRect); // A 区归一化
        CGFloat dx = (p.x - _gestureStartCanvas.x) / MAX(1.0, size.width);
        CGFloat dy = (p.y - _gestureStartCanvas.y) / MAX(1.0, size.height);
        if (_editHandle >= 4) {
            // 拖 B 角：按手指到 B 中心的距离相对手势起点的比例调倍数，
            // 保留抓取偏移（旧实现把 B 角瞬间吸到手指位置，倍数跳变）。
            // 倍数只写标注 strength，不碰共享 thicknessScale/lineWidth。
            CGFloat fs = STAnnotationFloorScale(annotation, size);
            CGSize originalBSize = STMagnifierBSize(STRectToCanvas(original, size),
                                                    _editOriginalStrength, size, fs, annotation.magnifierCircle);
            CGPoint bCenter = (_editOriginalEnd.x == 0 && _editOriginalEnd.y == 0)
                ? STMagnifierDefaultBCenter(STRectToCanvas(original, size), originalBSize, size, fs)
                : STPointToCanvas(_editOriginalEnd, size);
            CGFloat startDistance = hypot(_gestureStartCanvas.x - bCenter.x,
                                          _gestureStartCanvas.y - bCenter.y);
            CGFloat currentDistance = hypot(p.x - bCenter.x, p.y - bCenter.y);
            CGFloat baseZoom = _editOriginalStrength > 0 ? _editOriginalStrength : annotation.strength;
            if (annotation.magnifierCircle) {
                // 圆形单点跟手：角度跟手指绕 B 中心走，点贴在手指
                // 方向的圆边上；倍数按手指到 B 中心的径向距离直算
                // （扣掉抓取时手指与圆边的径向偏移，点不跳），
                // 不再按比例缩放——旧比例法抓偏一点偏移就跟着放大，
                // 手指绕圈点还钉死右下，看着就不跟手。
                if (currentDistance > 1.0)
                    annotation.magnifierHandleAngle =
                        atan2(p.y - bCenter.y, p.x - bCenter.x);
                CGFloat originalRadius = MAX(1.0, originalBSize.width / 2.0);
                CGFloat grabOffset = startDistance - originalRadius;
                CGFloat targetRadius = MAX(1.0, currentDistance - grabOffset);
                // 以手势起点实际半径为基准换算倍数：B 被画布封顶/
                // 托底时起点不跳，未封顶时圆边径向位置与手指等距。
                if (baseZoom > 0)
                    annotation.strength = MAX(1.2, MIN(4.0,
                        baseZoom * targetRadius / originalRadius));
            } else if (startDistance > 1.0 && baseZoom > 0) {
                annotation.strength = MAX(1.2, MIN(4.0, baseZoom * currentDistance / startDistance));
            }
            [self clampMagnifierDisplayForAnnotation:annotation];
        } else if (_editHandle >= 0) {
            // 拖 A 角：调整 A 区（对角固定），B 内容实时更新、倍数不变
            CGPoint fixed = CGPointZero;
            switch (_editHandle) {
                case 0: fixed = CGPointMake(CGRectGetMaxX(original), CGRectGetMaxY(original)); break;
                case 1: fixed = CGPointMake(CGRectGetMinX(original), CGRectGetMaxY(original)); break;
                case 2: fixed = CGPointMake(CGRectGetMinX(original), CGRectGetMinY(original)); break;
                default: fixed = CGPointMake(CGRectGetMaxX(original), CGRectGetMinY(original)); break;
            }
            // 移动角 = 原角 + 手势位移，保留抓取偏移，不吸到手指位置。
            CGPoint corner = CGPointZero;
            switch (_editHandle) {
                case 0: corner = CGPointMake(CGRectGetMinX(original), CGRectGetMinY(original)); break;
                case 1: corner = CGPointMake(CGRectGetMaxX(original), CGRectGetMinY(original)); break;
                case 2: corner = CGPointMake(CGRectGetMaxX(original), CGRectGetMaxY(original)); break;
                default: corner = CGPointMake(CGRectGetMinX(original), CGRectGetMaxY(original)); break;
            }
            CGPoint target = CGPointMake(MIN(MAX(0.0, corner.x + dx), 1.0),
                                         MIN(MAX(0.0, corner.y + dy), 1.0));
            CGFloat u = 1.0 / STEditorClampedZoom(self.displayZoomScale);
            if (annotation.magnifierCircle) {
                // 拖 A 角只调正圆直径：对角固定、边长取长边，
                // 不超画布、最小 24 屏幕 pt。
                CGPoint fixedC = STPointToCanvas(fixed, size);
                CGPoint targetC = STPointToCanvas(target, size);
                CGFloat side = MAX(fabs(targetC.x - fixedC.x),
                                   fabs(targetC.y - fixedC.y));
                CGFloat maxSideX = targetC.x >= fixedC.x
                    ? size.width - fixedC.x : fixedC.x;
                CGFloat maxSideY = targetC.y >= fixedC.y
                    ? size.height - fixedC.y : fixedC.y;
                side = MIN(MAX(24.0 * u, side),
                           MIN(maxSideX, maxSideY));
                if (side < 1.0) side = MIN(24.0 * u,
                                            MIN(size.width, size.height));
                CGFloat x0 = targetC.x >= fixedC.x ? fixedC.x
                                                   : fixedC.x - side;
                CGFloat y0 = targetC.y >= fixedC.y ? fixedC.y
                                                   : fixedC.y - side;
                x0 = MIN(MAX(0.0, x0), MAX(0.0, size.width - side));
                y0 = MIN(MAX(0.0, y0), MAX(0.0, size.height - side));
                annotation.rect = STRectToNormalized(
                    CGRectMake(x0, y0, side, side), size);
                annotation.radius = side;
                [self clampMagnifierDisplayForAnnotation:annotation];
                return;
            }
            CGFloat minW = 24.0 * u / MAX(1.0, size.width), minH = 18.0 * u / MAX(1.0, size.height);
            CGFloat x0 = MIN(fixed.x, target.x), x1 = MAX(fixed.x, target.x);
            CGFloat y0 = MIN(fixed.y, target.y), y1 = MAX(fixed.y, target.y);
            if (x1 - x0 < minW) { if (target.x < fixed.x) x0 = x1 - minW; else x1 = x0 + minW; }
            if (y1 - y0 < minH) { if (target.y < fixed.y) y0 = y1 - minH; else y1 = y0 + minH; }
            annotation.rect = CGRectMake(MAX(0.0, x0), MAX(0.0, y0),
                                         MIN(1.0, x1) - MAX(0.0, x0),
                                         MIN(1.0, y1) - MAX(0.0, y0));
            annotation.radius = annotation.rect.size.width * size.width;
            [self clampMagnifierDisplayForAnnotation:annotation];
        } else if (_editMagnifierPart == 1) {
            // 拖 B 主体：B 移位，A 不动
            CGPoint center = CGPointMake(_editOriginalEnd.x + dx, _editOriginalEnd.y + dy);
            annotation.end = center;
            [self clampMagnifierDisplayForAnnotation:annotation];
        } else {
            // 拖 A 主体：A 移位，B 不动、内容实时更新。圆形只钳
            // 中心在画布内（整圆可探出，A 点能拉到顶边/边角）；
            // 方形 A 框整框钳在画布内不变。
            if (annotation.magnifierCircle) {
                CGFloat cx = CGRectGetMidX(original);
                CGFloat cy = CGRectGetMidY(original);
                dx = MIN(MAX(dx, -cx), 1.0 - cx);
                dy = MIN(MAX(dy, -cy), 1.0 - cy);
            } else {
                dx = MIN(MAX(dx, -original.origin.x),
                         1.0 - CGRectGetMaxX(original));
                dy = MIN(MAX(dy, -original.origin.y),
                         1.0 - CGRectGetMaxY(original));
            }
            annotation.rect = CGRectOffset(original, dx, dy);
        }
        return;
    }

    if (annotation.kind == STAnnotationKindArrow) {
        if (_editHandle == 0) {
            annotation.start = normalized;
        } else if (_editHandle == 1) {
            annotation.end = normalized;
        } else {
            CGFloat dx = (p.x - _gestureStartCanvas.x) / MAX(1.0, size.width);
            CGFloat dy = (p.y - _gestureStartCanvas.y) / MAX(1.0, size.height);
            CGFloat minX = MIN(_editOriginalStart.x, _editOriginalEnd.x);
            CGFloat maxX = MAX(_editOriginalStart.x, _editOriginalEnd.x);
            CGFloat minY = MIN(_editOriginalStart.y, _editOriginalEnd.y);
            CGFloat maxY = MAX(_editOriginalStart.y, _editOriginalEnd.y);
            dx = MIN(MAX(dx, -minX), 1.0 - maxX);
            dy = MIN(MAX(dy, -minY), 1.0 - maxY);
            annotation.start = CGPointMake(_editOriginalStart.x + dx, _editOriginalStart.y + dy);
            annotation.end = CGPointMake(_editOriginalEnd.x + dx, _editOriginalEnd.y + dy);
        }
        return;
    }

    if (annotation.kind == STAnnotationKindText) {
        CGFloat minSide = MAX(1.0, MIN(size.width, size.height));
        if (_editHandle == 0) {
            // 拖右下角把手缩放字号：以手势起始字号/文字框为基准（旧实现每帧
            // 用当前框重算 factor 并累乘，字号指数爆炸、与滑杆脱节）。
            CGRect orig = _editOriginalCanvasRect;
            if (CGRectIsEmpty(orig)) return;
            CGPoint center = CGPointMake(CGRectGetMidX(orig), CGRectGetMidY(orig));
            CGFloat u = 1.0 / STEditorClampedZoom(self.displayZoomScale);
            CGFloat wRatio = (p.x - center.x) / MAX(8.0 * u, orig.size.width / 2.0);
            CGFloat hRatio = (p.y - center.y) / MAX(8.0 * u, orig.size.height / 2.0);
            CGFloat factor = MAX(0.12, MAX(wRatio, hRatio));
            // 字号是图像 pt：上下限与滑杆同口径（10pt–基准×10），
            // 不随当前/落笔缩放折算；thicknessScale 记字号倍数。
            CGFloat origFont = MAX(10.0, _editOriginalLineWidth * minSide);
            CGFloat maxFont = STEditorBaseFontSize(STToolText) * 10.0; // 与滑杆上限 10.0 一致
            CGFloat newFont = MAX(10.0, MIN(maxFont, origFont * factor));
            annotation.lineWidth = newFont / minSide;
            annotation.thicknessScale = newFont / MAX(1.0, STEditorBaseFontSize(STToolText));
            return;
        }
        // 拖文字主体：中心自由跟手，只钳中心在画布内（可达全图含边缘；
        // 旧实现按错误 origin 的 rect 钳制，大字时区间反转导致卡位）。
        CGFloat dx = (p.x - _gestureStartCanvas.x) / MAX(1.0, size.width);
        CGFloat dy = (p.y - _gestureStartCanvas.y) / MAX(1.0, size.height);
        annotation.start = CGPointMake(MIN(MAX(0.0, _editOriginalStart.x + dx), 1.0),
                                       MIN(MAX(0.0, _editOriginalStart.y + dy), 1.0));
        annotation.end = annotation.start;
        return;
    }

    if (annotation.kind == STAnnotationKindRectangle || annotation.kind == STAnnotationKindHighlight || annotation.kind == STAnnotationKindMosaic) {
        CGRect original = CGRectStandardize(_editOriginalRect);
        if (_editHandle < 0) {
            CGFloat dx = (p.x - _gestureStartCanvas.x) / MAX(1.0, size.width);
            CGFloat dy = (p.y - _gestureStartCanvas.y) / MAX(1.0, size.height);
            dx = MIN(MAX(dx, -original.origin.x), 1.0 - CGRectGetMaxX(original));
            dy = MIN(MAX(dy, -original.origin.y), 1.0 - CGRectGetMaxY(original));
            annotation.rect = CGRectOffset(original, dx, dy);
            return;
        }
        CGPoint fixed = CGPointZero;
        switch (_editHandle) {
            case 0: fixed = CGPointMake(CGRectGetMaxX(original), CGRectGetMaxY(original)); break; // moving TL
            case 1: fixed = CGPointMake(CGRectGetMinX(original), CGRectGetMaxY(original)); break; // moving TR
            case 2: fixed = CGPointMake(CGRectGetMinX(original), CGRectGetMinY(original)); break; // moving BR
            default: fixed = CGPointMake(CGRectGetMaxX(original), CGRectGetMinY(original)); break; // moving BL
        }
        CGRect r = CGRectStandardize(CGRectMake(MIN(fixed.x, normalized.x), MIN(fixed.y, normalized.y),
                                                 fabs(normalized.x - fixed.x), fabs(normalized.y - fixed.y)));
        annotation.rect = r;
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    UITouch *touch = touches.anyObject;
    if (!touch) return;
    CGPoint p = [self clampedCanvasPoint:[touch locationInView:self]];

    if (_draggingExisting) {
        if (_editIndex < 0 || _editIndex >= (NSInteger)self.annotations.count) {
            // 手势中标注集被撤销/恢复替换：放弃本次编辑，不越界/不误改新标注。
            _draggingExisting = NO;
            _editChanged = NO;
            _editIndex = -1;
            _editHandle = -1;
            _editMagnifierPart = 0;
            return;
        }
        if (!_editChanged) {
            CGFloat dx = p.x - _gestureStartCanvas.x, dy = p.y - _gestureStartCanvas.y;
            if (hypot(dx, dy) < 1.0) return;
            _editChanged = YES;
            [self.delegate canvasWillChange:self];
        }
        STEditorAnnotation *editing = self.annotations[(NSUInteger)_editIndex];
        CGRect oldRect = [self dirtyRectForAnnotation:editing];
        CGRect oldHole = editing.kind == STAnnotationKindHighlight
            ? [self highlightHoleForAnnotation:editing] : CGRectZero;
        [self applyHandleDragToPoint:p];
        // 实时同步滑杆（字号/放大镜大小倍数随手势立即跟随）
        [self.delegate canvas:self didLiveEditAnnotation:editing];
        if (editing.kind == STAnnotationKindHighlight)
            [self invalidateHighlightHoleFrom:oldHole
                to:[self highlightHoleForAnnotation:editing]
                pad:[self highlightPadForAnnotation:editing]];
        else
            [self invalidateFromRect:oldRect toAnnotation:editing];
        return;
    }

    if (_hasActive) {
        if (_active.kind == STAnnotationKindBrush && _active.points.count) {
            // 涂鸦只脏新线段，不随笔画变长整条失效。
            CGPoint prev = STPointToCanvas(_active.points.lastObject.CGPointValue, self.bounds.size);
            [self updateActiveToCanvasPoint:p];
            // 显著移动（屏幕约 2pt，按画布缩放反比恒定）重置停顿计时：
            // 一直在画就不修正，停住满设定时间才修正。微抖不重置。
            CGFloat holdThreshold = 2.0 / MAX(0.01, self.displayZoomScale);
            if (hypot(p.x - _doodleHoldAnchorCanvas.x,
                      p.y - _doodleHoldAnchorCanvas.y) >= holdThreshold) {
                _doodleHoldAnchorCanvas = p;
                [self scheduleDoodleHoldTimer];
            }
            CGFloat pad = MAX(16.0 / STEditorClampedZoom(self.displayZoomScale),
                              STCanvasLineWidthForAnnotation(_active, self.bounds.size) * 2.0);
            CGRect seg = CGRectMake(MIN(prev.x, p.x), MIN(prev.y, p.y),
                                    fabs(p.x - prev.x), fabs(p.y - prev.y));
            [self invalidateRect:CGRectIntersection(CGRectInset(seg, -pad, -pad), self.bounds)];
        } else if (_active.kind == STAnnotationKindHighlight) {
            CGRect oldHole = [self highlightHoleForAnnotation:_active];
            [self updateActiveToCanvasPoint:p];
            [self invalidateHighlightHoleFrom:oldHole
                to:[self highlightHoleForAnnotation:_active]
                pad:[self highlightPadForAnnotation:_active]];
        } else {
            CGRect oldRect = [self dirtyRectForAnnotation:_active];
            [self updateActiveToCanvasPoint:p];
            [self invalidateFromRect:oldRect toAnnotation:_active];
        }
    }
}

- (STEditorAnnotation *)finalizeActiveAnnotation {
    STEditorAnnotation *annotation = _active;
    if (!annotation) return nil;
    CGSize size = self.bounds.size;
    CGFloat u = 1.0 / STEditorClampedZoom(self.displayZoomScale);
    if (annotation.kind == STAnnotationKindMagnifier) {
        CGRect aCanvas = STRectToCanvas(annotation.rect, size);
        BOOL defaultedA = NO;
        if (aCanvas.size.width < 24.0 * u || aCanvas.size.height < 18.0 * u) {
            defaultedA = YES;
            // 点按/拖太小：生成默认 A 区（宽=滑杆图像大小）居中于落点。
            // 判拖太小的阈值仍是屏幕 pt（手势 UI），默认尺寸不除缩放。
            CGFloat aw = MAX(40.0, MIN(size.width * 0.8, self.magnifierRadius));
            if (annotation.magnifierCircle)
                aw = MIN(aw, MIN(size.width, size.height) * 0.8);
            CGFloat ah = annotation.magnifierCircle ? aw : aw * 0.72;
            CGPoint c = STPointToCanvas(annotation.start, size);
            // 圆形默认 A 中心就是落点（可贴顶边，整圆探出画布）；
            // 方形整框钳回画布不变。
            CGRect r = annotation.magnifierCircle
                ? CGRectMake(c.x - aw / 2.0, c.y - ah / 2.0, aw, ah)
                : CGRectMake(MIN(MAX(0.0, c.x - aw / 2.0),
                                 MAX(0.0, size.width - aw)),
                             MIN(MAX(0.0, c.y - ah / 2.0),
                                 MAX(0.0, size.height - ah)),
                             aw, ah);
            annotation.rect = STRectToNormalized(r, size);
            aCanvas = r;
        }
        annotation.radius = aCanvas.size.width;
        CGFloat fs = STAnnotationFloorScale(annotation, size);
        CGSize bSize = STMagnifierBSize(aCanvas, annotation.strength, size, fs, annotation.magnifierCircle);
        CGPoint bCenter = (defaultedA || (annotation.end.x == 0 && annotation.end.y == 0))
            ? STMagnifierDefaultBCenter(aCanvas, bSize, size, fs)
            : STMagnifierClampedBCenter(STPointToCanvas(annotation.end, size), bSize, size);
        annotation.end = STPointToNormalized(bCenter, size);
        return annotation;
    }
    CGPoint s = STPointToCanvas(annotation.start, size);
    CGPoint e = STPointToCanvas(annotation.end, size);
    CGFloat minSide = MIN(size.width, size.height);

    if (annotation.kind == STAnnotationKindArrow) {
        if (hypot(e.x - s.x, e.y - s.y) < 10.0 * u) return nil; // 最小长度屏幕恒定，放大画小箭头不被吞
        if (self.arrowNumberingEnabled) {
            NSInteger maxSequence = 0;
            for (STEditorAnnotation *existing in self.annotations) {
                if (existing.kind == STAnnotationKindArrow && existing.sequenceNumber > maxSequence) {
                    maxSequence = existing.sequenceNumber;
                }
            }
            annotation.sequenceNumber = maxSequence + 1;
        } else {
            annotation.sequenceNumber = 0;
        }
        return annotation;
    }

    if (annotation.kind == STAnnotationKindRectangle || annotation.kind == STAnnotationKindHighlight || annotation.kind == STAnnotationKindMosaic) {
        CGRect r = STRectToCanvas(annotation.rect, size);
        if (CGRectGetWidth(r) < 9.0 * u || CGRectGetHeight(r) < 9.0 * u) return nil;
        return annotation;
    }

    if (annotation.kind == STAnnotationKindShape) {
        // 按住停顿时已修正锁定的图形：松手直接落图。锁定后把终点拖到
        // 几乎与起点/对角重合的退化图形不落图，免留看不见的撤销步。
        if (annotation.shapeKind == STShapeKindLine) {
            if (hypot(e.x - s.x, e.y - s.y) < 2.0 * u) return nil;
        } else {
            CGRect r = STRectToCanvas(annotation.rect, size);
            if (CGRectGetWidth(r) < 2.0 * u || CGRectGetHeight(r) < 2.0 * u) return nil;
        }
        return annotation;
    }

    if (annotation.kind == STAnnotationKindBrush) {
        if (annotation.points.count == 0) return nil;
        // 苹果备忘录式：修正只发生在手指按住停顿时（见
        // scheduleDoodleHoldTimer / trySnapActiveDoodleStroke），
        // 松手一律保留自由笔画原样落图，不再事后修正。
        // StayShot keeps single tap dots as well as strokes.
        if (annotation.points.count == 1 || minSide > 0) return annotation;
    }
    return nil;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    UITouch *touch = touches.anyObject;
    CGPoint p = touch ? [self clampedCanvasPoint:[touch locationInView:self]] : _gestureStartCanvas;

    if (_textTapPending) {
        _textTapPending = NO;
        if (self.tool == STToolText && hypot(p.x - _textTapStartCanvas.x, p.y - _textTapStartCanvas.y) <
            16.0 / STEditorClampedZoom(self.displayZoomScale)) {
            [self.delegate canvas:self requestTextAtNormalizedPoint:_textTapNormalized];
        }
        return;
    }

    if (_draggingExisting) {
        STEditorAnnotation *editing = (_editIndex >= 0 &&
            _editIndex < (NSInteger)self.annotations.count)
            ? self.annotations[(NSUInteger)_editIndex] : nil;
        CGRect oldRect = [self dirtyRectForAnnotation:editing];
        if (_editChanged && editing) {
            [self applyHandleDragToPoint:p];
            [self.delegate canvas:self didLiveEditAnnotation:editing];
            [self.delegate canvasDidChange:self];
        }
        _draggingExisting = NO;
        _editChanged = NO;
        _editIndex = -1;
        _editHandle = -1;
        _editMagnifierPart = 0;
        _editOriginalRadius = 0;
        [self invalidateFromRect:oldRect toAnnotation:editing];
        return;
    }

    if (_hasActive) {
        // 松手先作废停顿计时：没停够就松手，保留原笔迹，绝不事后修正。
        [self cancelDoodleHoldTimer];
        CGRect oldRect = [self dirtyRectForAnnotation:_active];
        [self updateActiveToCanvasPoint:p];
        STEditorAnnotation *finished = [self finalizeActiveAnnotation];
        _active = nil;
        _hasActive = NO;
        _doodleShapeLocked = NO;
        if (finished) {
            [self.delegate canvasWillChange:self];
            [self.annotations addObject:finished];
            if (STAnnotationIsEditable(finished)) self.selectedIndex = (NSInteger)self.annotations.count - 1;
            [self.delegate canvasDidChange:self];
        }
        // 形状识别/放大镜默认区可能改变几何，新旧脏区并集失效。
        [self invalidateRect:CGRectUnion(oldRect,
            finished ? [self dirtyRectForAnnotation:finished] : oldRect)];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    CGRect cancelRect = _hasActive ? [self dirtyRectForAnnotation:_active]
        : ((_editIndex >= 0 && _editIndex < (NSInteger)self.annotations.count)
            ? [self dirtyRectForAnnotation:self.annotations[(NSUInteger)_editIndex]]
            : CGRectZero);
    if (_draggingExisting && _editChanged && _editIndex >= 0 &&
        _editIndex < (NSInteger)self.annotations.count) {
        STEditorAnnotation *annotation = self.annotations[(NSUInteger)_editIndex];
        if (annotation.kind == STAnnotationKindMagnifier) {
            // 系统打断手势（来电/第二指捏合等）：放大镜还原到手势前，
            // 不留半拖的 rect/end/倍数，并同步滑杆回原值。
            annotation.rect = _editOriginalRect;
            annotation.end = _editOriginalEnd;
            annotation.strength = _editOriginalStrength;
            annotation.radius = _editOriginalRadius;
            [self.delegate canvas:self didLiveEditAnnotation:annotation];
        }
        [self.delegate canvasDidChange:self];
    }
    [self cancelDoodleHoldTimer];
    _doodleShapeLocked = NO;
    _hasActive = NO;
    _draggingExisting = NO;
    _editChanged = NO;
    _editIndex = -1;
    _editHandle = -1;
    _editMagnifierPart = 0;
    _editOriginalRadius = 0;
    _textTapPending = NO;
    // 取消的是唯一/最浓高亮时面纱整片消失，须全脏；其余只脏洞区。
    BOOL veilGone = _active && _active.kind == STAnnotationKindHighlight &&
        _active.strength > STHighlightAlphaForAnnotations(self.annotations);
    _active = nil;
    [self invalidateRect:(veilGone || CGRectIsEmpty(cancelRect))
        ? self.bounds : cancelRect];
}

#pragma mark drawing

- (void)drawHandleAtPoint:(CGPoint)p radius:(CGFloat)radius {
    CGRect rect = CGRectMake(p.x - radius, p.y - radius, radius * 2.0, radius * 2.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:rect];
    // 实体红外圈 + 中心小白点；放大镜角热区见 handleAtPoint（屏幕 11pt，
    // 主体优先），其他工具保持 20 画布 pt。
    [STEditorAccentColor() setFill];
    [path fill];
    CGFloat core = radius * 0.42;
    [[UIColor whiteColor] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(p.x - core, p.y - core, core * 2.0, core * 2.0)] fill];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGSize size = self.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;

    NSArray<STEditorAnnotation *> *annotations = [self.annotations copy];

    // 高亮面纱不在画布里画：单独叠图层 STHighlightVeilView 在底图
    // 与本画布之间，固定灰度贴着，缩放/平移只走 transform。打码
    // 在画布上补盖等效面纱（见 STDrawHighlightVeilOverImageRect），
    // 放大镜不受高亮影响不补盖；正在拉的高亮也算，拖洞时打码
    // 明暗与面纱层同步。
    NSMutableArray<STEditorAnnotation *> *highlights = [NSMutableArray array];
    for (STEditorAnnotation *annotation in annotations)
        if (annotation.kind == STAnnotationKindHighlight)
            [highlights addObject:annotation];
    STEditorAnnotation *activeHighlight = [self activeHighlightAnnotation];
    if (activeHighlight) [highlights addObject:activeHighlight];
    // 放大镜最后画：B 区放大图恒亮，不被后加的打码补盖面纱或
    // 其他标注盖住（按落笔顺序画时，放大镜之后加的打码会连
    // B 区一起压暗，看着像放大镜受高亮影响）。保存渲染同序。
    for (NSInteger pass = 0; pass < 2; pass++) {
        for (STEditorAnnotation *annotation in annotations) {
            if (annotation.kind == STAnnotationKindHighlight)
                continue; // 面纱在叠图层，不再算脏区/走绘制
            if ((annotation.kind == STAnnotationKindMagnifier) != (pass == 1))
                continue;
            if (!CGRectIntersectsRect([self dirtyRectForAnnotation:annotation], rect)) continue;
            STDrawAnnotation(ctx, annotation, size, self.sampler, self.baseImage, rect, highlights, self.frameQuadNormalized, self.frameContentRect);
        }
        if (_hasActive && _active.kind != STAnnotationKindHighlight &&
            ((_active.kind == STAnnotationKindMagnifier) == (pass == 1)) &&
            CGRectIntersectsRect([self dirtyRectForAnnotation:_active], rect)) {
            STDrawAnnotation(ctx, _active, size, self.sampler, self.baseImage, rect, highlights, self.frameQuadNormalized, self.frameContentRect);
        }
    }

    // 圆形放大镜 A 区无边框，编辑态在 A 区中心画圆点标识，
    // 不然看不出 A 拉到哪里、中心在哪。只画在画布层（选中/
    // 正在拉的），保存渲染走 STDrawAnnotation 不带标识。
    CGFloat handleRadius = 5.5 / MAX(0.01, self.displayZoomScale); // 缩小状态手柄屏幕尺寸不变
    STEditorAnnotation *circleMag = nil;
    if (_hasActive && _active.kind == STAnnotationKindMagnifier &&
        _active.magnifierCircle) {
        circleMag = _active;
    } else if (self.selectedIndex >= 0 &&
               self.selectedIndex < (NSInteger)annotations.count) {
        STEditorAnnotation *selected = annotations[(NSUInteger)self.selectedIndex];
        if (selected.kind == STAnnotationKindMagnifier &&
            selected.magnifierCircle) circleMag = selected;
    }
    if (circleMag) {
        CGRect a = STRectToCanvas(CGRectStandardize(circleMag.rect), size);
        if (a.size.width > 1.0 && a.size.height > 1.0)
            [self drawHandleAtPoint:CGPointMake(CGRectGetMidX(a),
                                                CGRectGetMidY(a))
                             radius:handleRadius];
    }

    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)annotations.count && !_hasActive) {
        STEditorAnnotation *selected = annotations[(NSUInteger)self.selectedIndex];
        NSArray<NSValue *> *handles = [self handlesForAnnotation:selected];
        // 手柄固定屏幕尺寸（直径约 11pt），不随图片缩放放大；
        // 画布被 transform 缩放，半径按倍数反比。热区 20pt 不变。
        for (NSValue *value in handles) [self drawHandleAtPoint:value.CGPointValue radius:handleRadius];
    }
}

@end

@implementation STHighlightVeilView {
    BOOL _showingVeil;
    BOOL _baseTakeover;       // 当前是否自己画底图（imageView 已藏）
    UIImage *_tintImage;      // 壳色调图缓存（浓度绘制时乘，不随浓度重建）
    UIImage *_tintShell;      // 缓存对应的壳图（指针比对，换壳重建）
    CGSize _tintPixelSize;    // 缓存对应的像素尺寸（bounds/倍率变重建）
    CGSize _lastBoundsSize;   // bounds 变化时旧 backing 被拉伸，须整层重绘
}
- (BOOL)showingVeil { return _showingVeil; }
// 换壳/换底图整层失效：清色调缓存+阴影形状+整幅重绘。旧版只在
// showingVeil 时重绘、且脏区条带重绘时半透明新底图 source-over
// 盖在旧 backing 上，旧壳轮廓/面纱形状透过半透明区残留（换斜壳
// 后拖新高亮最明显）。整幅失效后 drawRect 先 ClearRect 再画新
// 底图，旧像素一点不留。
- (void)invalidateVeilFully {
    _tintImage = nil;
    _tintShell = nil;
    _tintPixelSize = CGSizeZero;
    self.layer.shadowPath = nil;
    [self setNeedsDisplay];
}
// 壳/底图 setter 只清色调缓存+同步模式/mask，不整层失效：
// 失效范围由调用方决定（换壳定向旧洞/新洞/新壳，撤销/裁切
// 整层）。旧版 setter 各整层失效一次，定向失效无从落地。
- (void)setShellImage:(UIImage *)shellImage {
    if (_shellImage == shellImage) return;
    _shellImage = shellImage;
    _tintImage = nil;
    _tintShell = nil;
    _tintPixelSize = CGSizeZero;
    self.layer.shadowPath = nil;
    [self syncBaseVisibility];
}
- (void)setBaseImage:(UIImage *)baseImage {
    if (_baseImage == baseImage) return;
    _baseImage = baseImage;
    [self syncBaseVisibility];
}
- (BOOL)hasHighlight {
    if ([self.canvas activeHighlightAnnotation]) return YES;
    for (STEditorAnnotation *annotation in self.canvas.annotations)
        if (annotation.kind == STAnnotationKindHighlight) return YES;
    return NO;
}
// 接管条件：有高亮、无壳、底图带 alpha（半透明原图 atop 才
// 逐像素保真）。含壳时走色调叠加+底图 alpha mask：截图不透明
// 处与 atop 公式一致，壳外透明区 mask 0 不留灰，backing 不存
// 底图，换壳定向失效才成立。不透明无壳走黑面纱叠加。
- (BOOL)needsBaseTakeover {
    if (![self hasHighlight] || !self.baseImage.CGImage) return NO;
    return !self.shellImage.CGImage &&
           STEditorImageHasAlpha(self.baseImage);
}
// 含壳叠加时 mask = 底图 alpha：面纱只落在底图有像素处。
- (void)syncAlphaMask {
    BOOL masked = [self hasHighlight] && self.shellImage.CGImage &&
        self.baseImage.CGImage && !_baseTakeover;
    if (!masked) {
        if (self.layer.mask) self.layer.mask = nil;
        return;
    }
    CALayer *mask = self.layer.mask;
    if (!mask) {
        mask = [CALayer layer];
        mask.contentsGravity = kCAGravityResize;
        self.layer.mask = mask;
    }
    if (!CGRectEqualToRect(mask.frame, self.bounds)) mask.frame = self.bounds;
    if (mask.contents != (__bridge id)self.baseImage.CGImage)
        mask.contents = (__bridge id)self.baseImage.CGImage;
}
- (void)syncBaseVisibility {
    BOOL takeover = [self needsBaseTakeover];
    if (takeover == _baseTakeover) {
        // 状态未翻转也要保证 imageView 显隐与接管一致（视图
        // 重建/恢复快照后 imageViewToHide 可能刚接上）。
        if (self.imageViewToHide.hidden != takeover)
            self.imageViewToHide.hidden = takeover;
        [self syncAlphaMask];
        return;
    }
    _baseTakeover = takeover;
    self.imageViewToHide.hidden = takeover;
    // 接管时阴影改挂面纱层（alpha 形状与底图一致）；不接管时
    // 面纱透明无阴影，阴影归 imageView。clipsToBounds 必须关，
    // 否则阴影被 bounds 裁掉；drawRect 本就只画 bounds 内。
    self.layer.shadowOpacity = takeover ? self.baseShadowOpacity : 0.0f;
    [self syncAlphaMask];
    // 翻转首帧整幅重绘：接管要整幅画底图+面纱，退出要整幅清
    // 掉 backing 里的底图残留，脏区条带都不够。
    [self setNeedsDisplay];
}
// 换壳定向失效：只重绘旧洞+新洞+新旧屏幕区包围盒（外扩壳边
// 余量）。旧洞区域被新面纱覆盖清掉，新洞透亮，其余 backing
// 色调与新壳同口径（壳外透明/同背景时不变）。接管模式、此前
// 无面纱、旧壳为空（黑面纱转色调）时增量不可复用，整层兜底。
- (void)invalidateVeilFromOldHoleRects:(NSArray<NSValue *> *)oldHoles
                          toNewHoleRects:(NSArray<NSValue *> *)newHoles
                         oldQuadNormalized:(NSArray<NSNumber *> *)oldQuad
                         newQuadNormalized:(NSArray<NSNumber *> *)newQuad
                               hadOldShell:(BOOL)hadOldShell {
    _tintImage = nil;
    _tintShell = nil;
    _tintPixelSize = CGSizeZero;
    self.layer.shadowPath = nil;
    [self syncBaseVisibility];
    // 无旧 quad = 高亮先于套壳、旧面纱铺满整幅原图，定向区外
    // （如 Duo 左半壳身）会残留旧面纱；无新 quad 同理。整层兜底。
    if (_baseTakeover || !_showingVeil || !hadOldShell ||
        !newHoles.count || oldQuad.count < 8 || newQuad.count < 8 ||
        !self.shellImage.CGImage || CGRectIsEmpty(self.bounds)) {
        [self setNeedsDisplay];
        return;
    }
    // 壳背景不透明（素材自带背景图）时色调铺满整幅，换素材
    // 背景色调处处可能变，定向区域外会留旧背景色调——整层
    // 兜底。壳外透明的素材色调只在壳身/屏幕区，定向成立。
    STEditorImageSampler *shellSampler =
        [[STEditorImageSampler alloc] initWithImage:self.shellImage];
    CGRect corners[4] = {CGRectMake(0, 0, 0.08, 0.08),
                         CGRectMake(0.92, 0, 0.08, 0.08),
                         CGRectMake(0, 0.92, 0.08, 0.08),
                         CGRectMake(0.92, 0.92, 0.08, 0.08)};
    for (int i = 0; i < 4; i++) {
        UIColor *corner =
            [shellSampler averageColorInNormalizedRect:corners[i]];
        CGFloat alpha = 0;
        [corner getRed:NULL green:NULL blue:NULL alpha:&alpha];
        if (alpha > 0.05) {
            [self setNeedsDisplay];
            return;
        }
    }
    CGSize size = self.bounds.size;
    CGFloat pad = MAX(24.0, MIN(size.width, size.height) * 0.06);
    NSMutableArray<NSValue *> *rects = [NSMutableArray array];
    for (NSArray<NSValue *> *holes in @[oldHoles ?: @[], newHoles ?: @[]])
        for (NSValue *value in holes) {
            CGRect hole = STRectToCanvas(
                CGRectStandardize(value.CGRectValue), size);
            if (!CGRectIsEmpty(hole))
                [rects addObject:[NSValue valueWithCGRect:
                    CGRectInset(hole, -pad, -pad)]];
        }
    for (NSArray<NSNumber *> *quad in @[oldQuad ?: @[], newQuad ?: @[]]) {
        if (quad.count < 8) continue;
        CGFloat minX = 1, maxX = 0, minY = 1, maxY = 0;
        for (int i = 0; i < 4; i++) {
            minX = MIN(minX, quad[2 * i].doubleValue);
            maxX = MAX(maxX, quad[2 * i].doubleValue);
            minY = MIN(minY, quad[2 * i + 1].doubleValue);
            maxY = MAX(maxY, quad[2 * i + 1].doubleValue);
        }
        CGRect screen = CGRectMake(minX * size.width, minY * size.height,
                                   (maxX - minX) * size.width,
                                   (maxY - minY) * size.height);
        // 外扩屏幕区 18% 覆盖壳边/侧键色调变化带。
        [rects addObject:[NSValue valueWithCGRect:CGRectInset(
            screen, -screen.size.width * 0.18 - pad,
            -screen.size.height * 0.18 - pad)]];
    }
    if (!rects.count) {
        [self setNeedsDisplay];
        return;
    }
    for (NSValue *value in rects) {
        CGRect rect = CGRectIntersection(value.CGRectValue, self.bounds);
        if (!CGRectIsEmpty(rect)) [self setNeedsDisplayInRect:rect];
    }
}
// 壳色调图按 backing 像素尺寸缓存一张：长边封顶 2048、且不超
// 壳图本身像素（底图预览本就限宽，色调图再大只是白占内存；
// 绘制时 CG 缩放到 bounds，洞边 AA 由裁剪给，不靠色调图分辨率）。
- (UIImage *)shellTintImageForBoundsSize:(CGSize)size {
    UIImage *shell = self.shellImage;
    if (!shell.CGImage || size.width <= 0 || size.height <= 0) return nil;
    // 色调图尺寸只由 bounds/壳图决定，不随缩放倍率变：松手升级
    // backing 时复用同一张蒙版缓存，不重建不闪。
    CGFloat longest = MAX(size.width, size.height);
    CGFloat factor = MIN(3.0, 2048.0 / longest);
    factor = MIN(factor, MIN((CGFloat)CGImageGetWidth(shell.CGImage) / size.width,
                             (CGFloat)CGImageGetHeight(shell.CGImage) / size.height));
    if (factor <= 0) return nil;
    CGSize pixelSize = CGSizeMake(MAX(1.0, llround(size.width * factor)),
                                  MAX(1.0, llround(size.height * factor)));
    if (_tintImage && _tintShell == shell &&
        CGSizeEqualToSize(_tintPixelSize, pixelSize))
        return _tintImage;
    UIImage *tint = STHighlightShellTintImage(
        shell, pixelSize, CGRectMake(0, 0, pixelSize.width, pixelSize.height));
    if (tint) {
        _tintImage = tint;
        _tintShell = shell;
        _tintPixelSize = pixelSize;
    }
    return tint;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.userInteractionEnabled = NO; // 触摸全归画布，叠图只呈现
        self.clipsToBounds = NO; // 接管底图时阴影要溢出 bounds
        self.layer.masksToBounds = NO;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.0f;
        self.layer.shadowRadius = 18;
        self.layer.shadowOffset = CGSizeMake(0, 7);
        // ScaleToFill：换壳 bounds 尺寸变化时 backing 按归一化
        // 坐标拉伸（洞位置随之对齐新 bounds），定向失效只重绘
        // 旧洞/新洞/屏幕区；Redraw 会在 bounds 变化时整层重绘，
        // 定向失效被覆盖。旋转等大尺寸变化画布整层转发兜底。
        self.contentMode = UIViewContentModeScaleToFill;
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.layer.mask) self.layer.mask.frame = self.bounds;
    // bounds 尺寸/比例变了（换壳、旋转）：ScaleToFill 会把旧
    // backing 拉伸到新画布，定向失效区外残留旧面纱（Duo 左半
    // 壳身灰块即此）。有面纱时整层重绘，只在尺寸真变时付一次。
    if (!CGSizeEqualToSize(_lastBoundsSize, self.bounds.size)) {
        BOOL hadSize = _lastBoundsSize.width > 0 && _lastBoundsSize.height > 0;
        _lastBoundsSize = self.bounds.size;
        if (hadSize && _showingVeil) [self setNeedsDisplay];
    }
}
// 洞外裁剪（逐洞 EOClip 排除，多洞重叠取并集），调用方已
// SaveGState 并先 ClipToRect 脏区。裁剪 AA 即洞边过渡。
- (void)clipOutsideHoles:(NSArray<STEditorAnnotation *> *)highlights
                    size:(CGSize)size {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat minSide = MIN(size.width, size.height);
    for (STEditorAnnotation *highlight in highlights) {
        CGRect hole = CGRectIntersection(
            STRectToCanvas(highlight.rect, size), self.bounds);
        if (CGRectIsEmpty(hole)) continue;
        CGFloat radius = MIN(highlight.cornerRadius * minSide,
                             MIN(hole.size.width, hole.size.height) / 2.0);
        CGContextAddRect(ctx, self.bounds);
        if (radius > 0.5 * STAnnotationFloorScale(highlight, size)) {
            UIBezierPath *holePath =
                [UIBezierPath bezierPathWithRoundedRect:hole
                                           cornerRadius:radius];
            CGContextAddPath(ctx, holePath.CGPath);
        } else {
            CGContextAddRect(ctx, hole);
        }
        CGContextEOClip(ctx); // 保留洞外、排除洞内
    }
}
// 面纱只填脏区：拖洞时画布转发差集条带失效，这里只重画条带；
// 缩放/平移不进本方法（transform 缩放 backing）。接管模式下
// 条带里先重画底图再 atop 面纱，与保存渲染同公式：壳本体不
// 灰、只压壳内原图、透明区仍透明。非接管（不透明无壳）旧
// 路径：黑面纱叠加+洞 Clear，洞内透出底图。
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGSize size = self.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;
    NSMutableArray<STEditorAnnotation *> *highlights = [NSMutableArray array];
    for (STEditorAnnotation *annotation in self.canvas.annotations) {
        if (annotation.kind == STAnnotationKindHighlight)
            [highlights addObject:annotation];
    }
    STEditorAnnotation *active = [self.canvas activeHighlightAnnotation];
    if (active) [highlights addObject:active];
    _showingVeil = highlights.count > 0;
    [self syncBaseVisibility]; // 兜底：任何漏同步的增删在此纠正
    // 先清脏区旧像素：接管模式新底图半透明区 source-over 盖旧
    // backing 会透出旧壳/旧面纱残影，清掉再画才只剩新壳形状。
    CGContextClearRect(ctx, rect);
    if (!highlights.count) return;
    CGFloat veil = STHighlightAlphaForAnnotations(highlights);
    if (_baseTakeover) {
        // 先画底图（上下文已裁到脏区，只栅格化脏区），再洞外
        // atop 壳色调图/黑面纱。色调图生成失败退黑 atop：壳会
        // 跟着压暗，但 alpha 保住、透明区不变灰，不双重压暗。
        [self.baseImage drawInRect:self.bounds];
        CGContextSaveGState(ctx);
        CGContextClipToRect(ctx, rect); // 只动脏区，区外不叠画
        STClipToHighlightVeilGeometry(ctx, self.quadNormalized,
                                      self.contentRect, size);
        [self clipOutsideHoles:highlights size:size];
        UIImage *tint = [self shellTintImageForBoundsSize:size];
        if (tint) {
            [tint drawInRect:self.bounds
                   blendMode:kCGBlendModeSourceAtop alpha:veil];
        } else {
            CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:0 alpha:veil].CGColor);
            CGContextFillRect(ctx, self.bounds);
        }
        CGContextRestoreGState(ctx);
        return;
    }
    // 含壳叠加：脏区已 Clear，只画洞外壳色调图（alpha=浓度），
    // 底图在 imageView、alpha 由 mask 裁剪，与 atop 公式一致
    // （见 needsBaseTakeover）。色调图生成失败退黑面纱叠加。
    UIImage *overlayTint = [self shellTintImageForBoundsSize:size];
    if (overlayTint) {
        CGContextSaveGState(ctx);
        CGContextClipToRect(ctx, rect);
        STClipToHighlightVeilGeometry(ctx, self.quadNormalized,
                                      self.contentRect, size);
        [self clipOutsideHoles:highlights size:size];
        [overlayTint drawInRect:self.bounds
                      blendMode:kCGBlendModeNormal alpha:veil];
        CGContextRestoreGState(ctx);
        return;
    }
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, rect);
    STClipToHighlightVeilGeometry(ctx, self.quadNormalized,
                                  self.contentRect, size);
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0 alpha:veil].CGColor);
    CGContextFillRect(ctx, rect);
    CGContextSetBlendMode(ctx, kCGBlendModeClear);
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0 alpha:1].CGColor);
    CGFloat minSide = MIN(size.width, size.height);
    for (STEditorAnnotation *highlight in highlights) {
        CGRect hole = CGRectIntersection(
            STRectToCanvas(highlight.rect, size), self.bounds);
        if (CGRectIsEmpty(hole) ||
            !CGRectIntersectsRect(CGRectInset(hole, -2, -2), rect))
            continue;
        CGFloat radius = MIN(highlight.cornerRadius * minSide,
                             MIN(hole.size.width, hole.size.height) / 2.0);
        UIBezierPath *holePath =
            radius > 0.5 * STAnnotationFloorScale(highlight, size)
                ? [UIBezierPath bezierPathWithRoundedRect:hole
                                            cornerRadius:radius]
                : [UIBezierPath bezierPathWithRect:hole];
        CGContextAddPath(ctx, holePath.CGPath);
        CGContextFillPath(ctx);
    }
    CGContextRestoreGState(ctx);
}
@end

// ---------------------------------------------------------------- renderer
// shellImage 非空 = image 是带壳合成图（或其裁切图），壳图与 image
// 同画布对齐：高亮面纱改画壳色调图，只压壳内原图、壳本体不灰，
// 与呈现层 STHighlightVeilView 同口径。nil 走普通黑面纱。
static UIImage *STEditorRenderImage(UIImage *image, NSArray<STEditorAnnotation *> *annotations,
                                    UIImage *shellImage,
                                    NSArray<NSNumber *> *quadNormalized,
                                    CGRect contentRect) {
    if (!image || !image.CGImage || image.size.width <= 0 || image.size.height <= 0) return nil;
    if (annotations.count == 0) return image;
    CGSize size = image.size;
    CGRect full = CGRectMake(0, 0, size.width, size.height);
    NSMutableArray<STEditorAnnotation *> *highlights = [NSMutableArray array];
    BOOL needsSampler = NO;
    for (STEditorAnnotation *annotation in annotations) {
        if (annotation.kind == STAnnotationKindHighlight) [highlights addObject:annotation];
        if (annotation.kind == STAnnotationKindMosaic) needsSampler = YES;
    }
    STEditorImageSampler *renderSampler = needsSampler ? [[STEditorImageSampler alloc] initWithImage:image] : nil;
    CGFloat highlightAlpha = STHighlightAlphaForAnnotations(highlights);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = !STEditorImageHasAlpha(image); // 透明底保留，不垫黑
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
        CGContextRef ctx = rendererContext.CGContext;
        [image drawInRect:full];
        if (highlights.count) {
            CGFloat minSide = MIN(size.width, size.height);
            CGContextSaveGState(ctx);
            STClipToHighlightVeilGeometry(ctx, quadNormalized,
                                          contentRect, size);
            // 洞外裁剪后 SourceAtop 压面纱，与呈现层接管模式同
            // 公式：套壳画壳色调图（壳不灰、只压壳内原图），无壳
            // 或色调图生成失败画黑 atop；atop 保底图 alpha，壳外
            // /区域空白透明区仍透明，不留半透明黑。洞内不压，
            // 不再 Clear 挖洞重绘底图。
            for (STEditorAnnotation *highlight in highlights) {
                CGRect hole = CGRectIntersection(STRectToCanvas(highlight.rect, size), full);
                if (CGRectIsEmpty(hole)) continue;
                CGFloat radius = MIN(highlight.cornerRadius * minSide, MIN(hole.size.width, hole.size.height) / 2.0);
                CGContextAddRect(ctx, full);
                if (radius > 0.5 * STAnnotationFloorScale(highlight, size)) {
                    UIBezierPath *holePath = [UIBezierPath bezierPathWithRoundedRect:hole cornerRadius:radius];
                    CGContextAddPath(ctx, holePath.CGPath);
                } else {
                    CGContextAddRect(ctx, hole);
                }
                CGContextEOClip(ctx); // 保留洞外、排除洞内；多洞并集
            }
            if (!STDrawHighlightShellTint(ctx, shellImage, size, highlightAlpha)) {
                CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
                CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0 alpha:highlightAlpha].CGColor);
                CGContextFillRect(ctx, full);
            }
            CGContextRestoreGState(ctx);
        }
        // 放大镜最后画，与画布呈现同序：B 区恒亮，不被打码补盖
        // 面纱或其他标注盖住。
        for (NSInteger pass = 0; pass < 2; pass++) {
            for (STEditorAnnotation *annotation in annotations) {
                if ((annotation.kind == STAnnotationKindMagnifier) != (pass == 1))
                    continue;
                // 打码补盖面纱与画布呈现一致，不双重压暗底图；
                // 放大镜不受高亮影响，B 区不补盖、保持亮。
                STDrawAnnotation(ctx, annotation, size, renderSampler, image, full, highlights, quadNormalized, contentRect);
            }
        }
    }];
}

// ---------------------------------------------------------------- editor state
// 套壳全分辨率后台任务：预览小图先上屏，全图在此单飞计算。
// 保存/复制调用 fullImageForDelivery 等待全图（不降质）；取消套壳
// 只置 cancelled 让后台尽早放弃，本身不等。取消后重做回到套壳态
// 再保存时，delivery 会清掉 cancelled 重新计算，不会交付小图。
@class STEditorFrameFullJob;
typedef UIImage *(^STEditorFrameComputeBlock)(STEditorFrameFullJob *job);
@interface STEditorFrameFullJob : NSObject
@property(nonatomic) BOOL cancelled;
@property(nonatomic) BOOL backgroundClaimed;
- (instancetype)initWithCompute:(STEditorFrameComputeBlock)compute;
- (UIImage *)fullImage;            // 后台：cancelled 时放弃返回 nil
- (UIImage *)fullImageForDelivery; // 保存/复制：必等全图，必要时重算
- (UIImage *)peekFullImage;        // 非阻塞：未就绪返回 nil
@end
@implementation STEditorFrameFullJob {
    STEditorFrameComputeBlock _compute;
    NSLock *_lock;
    UIImage *_fullImage;
    BOOL _computed;
    BOOL _ready;
}
- (instancetype)initWithCompute:(STEditorFrameComputeBlock)compute {
    if ((self = [super init])) {
        _compute = [compute copy];
        _lock = [NSLock new];
    }
    return self;
}
- (UIImage *)computeLocked {
    UIImage *output = _compute ? _compute(self) : nil;
    _fullImage = output;
    _computed = YES;
    _ready = output != nil;
    return output;
}
- (UIImage *)fullImage {
    [_lock lock];
    UIImage *output = _computed ? _fullImage
        : (self.cancelled ? nil : [self computeLocked]);
    [_lock unlock];
    return output;
}
- (UIImage *)fullImageForDelivery {
    [_lock lock];
    self.cancelled = NO;
    UIImage *output = (_computed && _fullImage) ? _fullImage
                                                : [self computeLocked];
    [_lock unlock];
    return output;
}
- (UIImage *)peekFullImage {
    if (!_ready) return nil;
    [_lock lock];
    UIImage *output = _fullImage;
    [_lock unlock];
    return output;
}
@end


// ---------------------------------------------------------------- 套壳切换标注映射
// 套壳时标注烘进原图再透视贴合屏幕区，画布随即清空；套壳后新画的
// 标注活在套壳图归一化坐标里。切换素材时把这批标注按旧壳 quad
// 逆映射回套壳前原图坐标，与套壳前标注合并后烘进新壳：标注跟随
// 原图内容走，不随旧壳的屏幕区位置/缩放错位或消失。映射 =
// 逆透视（quad 四角 -> 单位方）+ 区域套壳 aspect-fit 内容矩形的
// 逆变换。矩形类标注取四角逆映射的包围盒（透视下矩形变四边形，
// 包围盒是轴对齐标注模型能表达的最接近形）；点集逐点映射。
// 线宽/字号/圆角按屏幕区缩放比折算回原图归一化口径。

// 记录一次套壳的屏幕区几何：quad 四角归一化到套壳输出图（与合成
// 内部一致，先按横竖屏不一致旋转壳图+quad），contentRect 是原图
// 内容在 aspect-fit 画布中的归一化矩形（整屏套壳恒为单位方）。
// 归一化口径与预览小图/全分辨率输出尺寸无关，下次切换直接可用。
static BOOL STEditorFrameGeometry(UIImage *shell, STQuad quad,
                                  CGSize sourceSize, BOOL region,
                                  NSArray<NSNumber *> **outQuad,
                                  CGRect *outContentRect) {
    if (!shell.CGImage || sourceSize.width <= 0 || sourceSize.height <= 0)
        return NO;
    UIImage *effShell = shell;
    STQuad effQuad = quad;
    STRotateShellForAspect(sourceSize.width / MAX(1.0, sourceSize.height),
                           &effShell, &effQuad,
                           UIDevice.currentDevice.orientation ==
                               UIDeviceOrientationLandscapeRight);
    CGFloat w = CGImageGetWidth(effShell.CGImage);
    CGFloat h = CGImageGetHeight(effShell.CGImage);
    if (w <= 0 || h <= 0) return NO;
    NSMutableArray<NSNumber *> *nums = [NSMutableArray arrayWithCapacity:8];
    double minX = effQuad.p[0].x, maxX = effQuad.p[0].x;
    double minY = effQuad.p[0].y, maxY = effQuad.p[0].y;
    for (int i = 0; i < 4; i++) {
        [nums addObject:@(effQuad.p[i].x / w)];
        [nums addObject:@(effQuad.p[i].y / h)];
        minX = MIN(minX, effQuad.p[i].x); maxX = MAX(maxX, effQuad.p[i].x);
        minY = MIN(minY, effQuad.p[i].y); maxY = MAX(maxY, effQuad.p[i].y);
    }
    CGRect content = CGRectMake(0, 0, 1, 1);
    double qw = maxX - minX, qh = maxY - minY;
    // 长截图素材全屏壳自适应不走这里（套壳入口先按自适应几何
    // 记录）；这里只剩区域套壳 aspect-fit 内容矩形与整屏原壳。
    if (region && qw > 0 && qh > 0) {
        // 与 STCompositeRegion 同口径：比例差 >1% 才 aspect-fit 居中，
        // 否则原图直接贴合 quad（内容占满）。
        double quadAspect = qw / qh;
        double shotAspect = sourceSize.width / sourceSize.height;
        if (fabs(shotAspect - quadAspect) / quadAspect > 0.01) {
            double wFrac = MIN(1.0, shotAspect / quadAspect);
            double hFrac = MIN(1.0, quadAspect / shotAspect);
            content = CGRectMake((1.0 - wFrac) / 2.0, (1.0 - hFrac) / 2.0,
                                 wFrac, hFrac);
        }
    }
    if (outQuad) *outQuad = [nums copy];
    if (outContentRect) *outContentRect = content;
    return YES;
}

// 把套壳图坐标的标注（调用方传入的副本，本函数直接改）逆映射到
// 原图坐标。几何不可用/退化返回 nil，调用方按零副作用失败处理，
// 绝不拿错位标注凑合。落在屏幕区外的点不钳制：跟随原图内容时
// 本就无处安放，烘进新壳时自然裁掉，跨界标注保留界内部分。
static NSArray<STEditorAnnotation *> *STEditorMapAnnotationsToSource(
        NSArray<STEditorAnnotation *> *annotations,
        NSArray<NSNumber *> *quadNormalized, CGRect contentRect,
        CGSize framedSize, CGSize sourceSize) {
    if (!annotations.count) return @[];
    if (quadNormalized.count < 8 || contentRect.size.width <= 0 ||
        contentRect.size.height <= 0 || framedSize.width <= 0 ||
        framedSize.height <= 0 || sourceSize.width <= 0 ||
        sourceSize.height <= 0)
        return nil;
    CGPoint src[4], dst[4] = {{0, 0}, {1, 0}, {1, 1}, {0, 1}};
    double minX = 1, maxX = 0, minY = 1, maxY = 0;
    for (int i = 0; i < 4; i++) {
        src[i] = CGPointMake(quadNormalized[2 * i].doubleValue,
                             quadNormalized[2 * i + 1].doubleValue);
        minX = MIN(minX, src[i].x); maxX = MAX(maxX, src[i].x);
        minY = MIN(minY, src[i].y); maxY = MAX(maxY, src[i].y);
    }
    double coeffBuf[8];
    if (!STEditorHomography(src, dst, coeffBuf)) return nil;
    double c0=coeffBuf[0],c1=coeffBuf[1],c2=coeffBuf[2],c3=coeffBuf[3],c4=coeffBuf[4],c5=coeffBuf[5],c6=coeffBuf[6],c7=coeffBuf[7];
    // 原图 1px 在套壳图上占多少 px（横/竖，含 aspect-fit 内容占比），
    // 线宽等归一化量按此折算，标注粗细跟随内容缩放不突变。
    double kx = (maxX - minX) * framedSize.width *
                contentRect.size.width / sourceSize.width;
    double ky = (maxY - minY) * framedSize.height *
                contentRect.size.height / sourceSize.height;
    double k = (kx > 0 && ky > 0) ? sqrt(kx * ky) : 1.0;
    CGFloat lineFactor = (CGFloat)(MIN(framedSize.width, framedSize.height) /
                                   (MIN(sourceSize.width, sourceSize.height) * k));
    if (!(lineFactor > 0) || !isfinite(lineFactor)) lineFactor = 1.0;
    CGPoint (^mapPoint)(CGPoint) = ^CGPoint(CGPoint p) {
        double d = c6 * p.x + c7 * p.y + 1.0;
        if (fabs(d) < 1e-12) return p;
        double fx = (c0 * p.x + c1 * p.y + c2) / d;
        double fy = (c3 * p.x + c4 * p.y + c5) / d;
        return CGPointMake((fx - contentRect.origin.x) / contentRect.size.width,
                           (fy - contentRect.origin.y) / contentRect.size.height);
    };
    for (STEditorAnnotation *annotation in annotations) {
        annotation.start = mapPoint(annotation.start);
        annotation.end = mapPoint(annotation.end);
        if (annotation.rect.size.width > 0 && annotation.rect.size.height > 0) {
            CGRect r = CGRectStandardize(annotation.rect);
            CGPoint corners[4] = {
                mapPoint(r.origin),
                mapPoint(CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r))),
                mapPoint(CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))),
                mapPoint(CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r)))};
            CGFloat x0 = corners[0].x, x1 = corners[0].x;
            CGFloat y0 = corners[0].y, y1 = corners[0].y;
            for (int i = 1; i < 4; i++) {
                x0 = MIN(x0, corners[i].x); x1 = MAX(x1, corners[i].x);
                y0 = MIN(y0, corners[i].y); y1 = MAX(y1, corners[i].y);
            }
            annotation.rect = CGRectMake(x0, y0, x1 - x0, y1 - y0);
        }
        if (annotation.points.count) {
            NSMutableArray<NSValue *> *points =
                [NSMutableArray arrayWithCapacity:annotation.points.count];
            for (NSValue *value in annotation.points)
                [points addObject:[NSValue valueWithCGPoint:
                    mapPoint(value.CGPointValue)]];
            annotation.points = points;
        }
        annotation.lineWidth *= lineFactor;
        annotation.cornerRadius *= lineFactor;
        if (annotation.kind == STAnnotationKindMagnifier)
            annotation.radius = annotation.rect.size.width * sourceSize.width;
        if (annotation.creationMinSide > 0)
            annotation.creationMinSide /= lineFactor;
        annotation.cachedPointCount = 0;
        annotation.cachedPointBounds = CGRectNull;
        annotation.cachedTextMeasure = nil;
        annotation.cachedTextCanvasSize = CGSizeZero;
        annotation.cachedTextCanvasRect = CGRectZero;
    }
    return annotations;
}


// 正映射：原图坐标标注 -> 套壳图坐标（MapToSource 的逆运算）。
// 有高亮时套壳不烘标注：整批标注正映射后继续活在画布上，高亮
// 面纱永远只有一层（烘进底图再拉高亮会叠第二层变更暗，洞并集
// 也亮不回来）。其余标注一并活着，层级与没套壳时一致：箭头/
// 文字/方框在面纱之上不暗、打码受面纱、放大镜 B 区恒亮；若只
// 留高亮活着、其余烘进底图，面纱会把烘好的标注一起压暗。
// 矩形取四角正映射包围盒（与逆映射同口径），点集逐点透视。
static NSArray<STEditorAnnotation *> *STEditorMapAnnotationsToFramed(
        NSArray<STEditorAnnotation *> *annotations,
        NSArray<NSNumber *> *quadNormalized, CGRect contentRect,
        CGSize framedSize, CGSize sourceSize) {
    if (!annotations.count) return @[];
    if (quadNormalized.count < 8 || contentRect.size.width <= 0 ||
        contentRect.size.height <= 0 || framedSize.width <= 0 ||
        framedSize.height <= 0 || sourceSize.width <= 0 ||
        sourceSize.height <= 0)
        return nil;
    CGPoint src[4] = {{0, 0}, {1, 0}, {1, 1}, {0, 1}}, dst[4];
    double minX = 1, maxX = 0, minY = 1, maxY = 0;
    for (int i = 0; i < 4; i++) {
        dst[i] = CGPointMake(quadNormalized[2 * i].doubleValue,
                             quadNormalized[2 * i + 1].doubleValue);
        minX = MIN(minX, dst[i].x); maxX = MAX(maxX, dst[i].x);
        minY = MIN(minY, dst[i].y); maxY = MAX(maxY, dst[i].y);
    }
    double coeffBuf[8];
    if (!STEditorHomography(src, dst, coeffBuf)) return nil;
    double c0=coeffBuf[0],c1=coeffBuf[1],c2=coeffBuf[2],c3=coeffBuf[3],c4=coeffBuf[4],c5=coeffBuf[5],c6=coeffBuf[6],c7=coeffBuf[7];
    // 与逆映射同一 lineFactor：正映射线宽/圆角除以它、creationMinSide
    // 乘以它，往返切换不漂移。
    double kx = (maxX - minX) * framedSize.width *
                contentRect.size.width / sourceSize.width;
    double ky = (maxY - minY) * framedSize.height *
                contentRect.size.height / sourceSize.height;
    double k = (kx > 0 && ky > 0) ? sqrt(kx * ky) : 1.0;
    CGFloat lineFactor = (CGFloat)(MIN(framedSize.width, framedSize.height) /
                                   (MIN(sourceSize.width, sourceSize.height) * k));
    if (!(lineFactor > 0) || !isfinite(lineFactor)) lineFactor = 1.0;
    CGPoint (^mapPoint)(CGPoint) = ^CGPoint(CGPoint pt) {
        double fx = contentRect.origin.x + pt.x * contentRect.size.width;
        double fy = contentRect.origin.y + pt.y * contentRect.size.height;
        double d = c6 * fx + c7 * fy + 1.0;
        if (fabs(d) < 1e-12) return pt;
        return CGPointMake((c0 * fx + c1 * fy + c2) / d,
                           (c3 * fx + c4 * fy + c5) / d);
    };
    for (STEditorAnnotation *annotation in annotations) {
        annotation.start = mapPoint(annotation.start);
        annotation.end = mapPoint(annotation.end);
        if (annotation.rect.size.width > 0 && annotation.rect.size.height > 0) {
            CGRect r = CGRectStandardize(annotation.rect);
            CGPoint corners[4] = {
                mapPoint(r.origin),
                mapPoint(CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r))),
                mapPoint(CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))),
                mapPoint(CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r)))};
            CGFloat x0 = corners[0].x, x1 = corners[0].x;
            CGFloat y0 = corners[0].y, y1 = corners[0].y;
            for (int i = 1; i < 4; i++) {
                x0 = MIN(x0, corners[i].x); x1 = MAX(x1, corners[i].x);
                y0 = MIN(y0, corners[i].y); y1 = MAX(y1, corners[i].y);
            }
            annotation.rect = CGRectMake(x0, y0, x1 - x0, y1 - y0);
        }
        if (annotation.points.count) {
            NSMutableArray<NSValue *> *points =
                [NSMutableArray arrayWithCapacity:annotation.points.count];
            for (NSValue *value in annotation.points)
                [points addObject:[NSValue valueWithCGPoint:
                    mapPoint(value.CGPointValue)]];
            annotation.points = points;
        }
        annotation.lineWidth /= lineFactor;
        annotation.cornerRadius /= lineFactor;
        if (annotation.kind == STAnnotationKindMagnifier)
            annotation.radius = annotation.rect.size.width * framedSize.width;
        if (annotation.creationMinSide > 0)
            annotation.creationMinSide *= lineFactor;
        annotation.cachedPointCount = 0;
        annotation.cachedPointBounds = CGRectNull;
        annotation.cachedTextMeasure = nil;
        annotation.cachedTextCanvasSize = CGSizeZero;
        annotation.cachedTextCanvasRect = CGRectZero;
    }
    return annotations;
}

@interface STEditorSnapshot : NSObject
@property(nonatomic,strong) UIImage *image;
@property(nonatomic,copy) NSString *fullResolutionBaseImagePath;
@property(nonatomic) BOOL baseImageIsSourcePreview;
@property(nonatomic,copy) NSArray<STEditorAnnotation *> *annotations;
@property(nonatomic) BOOL framed;
@property(nonatomic) BOOL sourceIsRegion;  // 撤销/重做后套壳仍走对的区域/整屏路径
@property(nonatomic) BOOL watermarkBaked;  // 水印已烘进底图，再套壳不重复叠水印
@property(nonatomic) BOOL annotationsCarriedThroughFrame; // 套壳时标注未烘进底图、活在画布上（有高亮时）：切换/取消时画布标注逆映射即全集，不再与套壳前标注合并（会重复）
@property(nonatomic,strong) STEditorSnapshot *preFrameSnapshot;
@property(nonatomic,strong) STEditorImageSampler *sampler; // 取消套壳/撤销直接复用，不在主线程重建
@property(nonatomic,strong) UIImage *framedFullImage;      // 撤销/重做回套壳态仍有全图
@property(nonatomic,strong) STEditorFrameFullJob *frameJob;
@property(nonatomic,copy) NSArray<NSNumber *> *frameQuadNormalized; // 套壳屏幕区四角（输出图归一化），切换时逆映射标注
@property(nonatomic) CGRect frameContentRect;                      // 原图内容在 aspect-fit 画布中的归一化矩形
@property(nonatomic,copy) NSString *framedIdentifier;              // 当前套壳素材 id，撤销/重做后同素材判断认它
@property(nonatomic,strong) UIImage *framedShellImage;             // 底图含壳时的壳图（同画布对齐），高亮面纱只压壳内原图用；裁切后为同比例裁过的壳图
// 样式全集：滑杆/取色改选中标注后撤销，滑杆值与颜色一并回到改前。
@property(nonatomic,copy) NSArray<UIColor *> *toolColors;
@property(nonatomic,copy) NSArray<NSNumber *> *thicknessValues;
@property(nonatomic) CGFloat highlightStrength;
@property(nonatomic) CGFloat highlightCornerRadius;
@property(nonatomic) CGFloat rectCornerRadius;
@property(nonatomic) CGFloat mosaicStrength;
@property(nonatomic) CGFloat magnifierSize;
@property(nonatomic) CGFloat magnifierZoom;
@property(nonatomic) BOOL magnifierCircle;
@property(nonatomic) BOOL arrowNumberingEnabled;
@end
@implementation STEditorSnapshot
@end

static UIImage *STEditorNormalize(UIImage *image) {
    if (!image.CGImage) return nil;
    CGFloat w = CGImageGetWidth(image.CGImage), h = CGImageGetHeight(image.CGImage);
    if (w <= 0 || h <= 0) return nil;
    // 已是 scale=1 正方向像素图：原样保留（透明与像素都不动，也省一次全图重绘）。
    if (image.scale == 1.0 && image.imageOrientation == UIImageOrientationUp) return image;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = !STEditorImageHasAlpha(image); // 透明底保留，不垫黑
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:CGRectMake(0, 0, w, h)];
    }];
}

// Source-backed image view: keep an ordinary Core Animation image layer and scale
// it as a layer during gestures, avoiding per-frame CGImage crop/copy allocations.
@interface STZoomImageView : UIImageView
// 已预解码图的同步换图：套壳提交时与清标注/布局同一轮落位，
// 不走异步 prepare，避免一帧旧图无标注（闪烁）。
- (void)setImageImmediately:(UIImage *)image;
@end
@implementation STZoomImageView {
    UIImage *_pendingImage;
}
- (void)setImage:(UIImage *)image {
    // layout 每轮重复赋同一底图：同指针直接跳过，不重置图层内容。
    if (image == super.image || image == _pendingImage) return;
    _pendingImage = image;
    if (!image) { [super setImage:nil]; return; }
    // 底图后台预解码后上屏，首帧/换图（套壳/裁切/撤销）不卡主线程解码；
    // 完成时若已换图则丢弃。已解码图 completion 立即回。
    if ([image respondsToSelector:@selector(prepareForDisplayWithCompletionHandler:)]) {
        __weak STZoomImageView *weakSelf = self;
        [image prepareForDisplayWithCompletionHandler:^(UIImage *prepared) {
            dispatch_async(dispatch_get_main_queue(), ^{
                STZoomImageView *strong = weakSelf;
                if (!strong || strong->_pendingImage != image) return;
                [super setImage:prepared ?: image];
            });
        }];
    } else {
        [super setImage:image];
    }
}
- (void)setImageImmediately:(UIImage *)image {
    _pendingImage = image;
    [super setImage:image];
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self=[super initWithFrame:frame])) {
        self.contentMode=UIViewContentModeScaleToFill;
        self.backgroundColor=UIColor.clearColor;
        self.opaque=NO;
        self.userInteractionEnabled=NO;
        self.layer.drawsAsynchronously=YES;
        self.layer.minificationFilter=kCAFilterTrilinear;
        self.layer.magnificationFilter=kCAFilterLinear;
    }
    return self;
}
@end

@interface STToolButton : UIButton
@property(nonatomic,strong) UIImageView *iconView;
@property(nonatomic,strong) UILabel *captionLabel;
@property(nonatomic,strong) UIView *selectionBackground;
@property(nonatomic) BOOL toolSelected;      // 选中态：正方形背景块+图标放大站起（槽位加宽由工具栏布局负责）
- (void)playPressFeedback;
@end
@implementation STToolButton
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        // 正方形圆弧背景块常驻（每工具主色半透明底砖+同色双调图标居中，文字在
        // 块下方）；选中时底砖加深描边并与图标一起放大站起、槽位加宽挤开邻居。
        _selectionBackground = [[UIView alloc] init];
        _selectionBackground.backgroundColor = UIColor.clearColor; // setIcon 按工具主色上色
        _selectionBackground.userInteractionEnabled = NO;
        _selectionBackground.layer.cornerCurve = kCACornerCurveContinuous; // 半径随边长在 layoutSubviews 定
        [self addSubview:_selectionBackground];
        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.userInteractionEnabled = NO;
        [self addSubview:_iconView];
        _captionLabel = [[UILabel alloc] init];
        _captionLabel.textAlignment = NSTextAlignmentCenter;
        _captionLabel.font = [UIFont systemFontOfSize:8.0 weight:UIFontWeightSemibold];
        _captionLabel.adjustsFontSizeToFitWidth = YES;
        _captionLabel.minimumScaleFactor = 0.62;
        _captionLabel.userInteractionEnabled = NO;
        [self addSubview:_captionLabel];
        // 不裁切：选中 42pt 底砖居中时略宽于槽间，溢出部分落在与邻居的间隙里。
        self.clipsToBounds = NO;
    }
    return self;
}
// 按钮尺寸只由工具栏槽位 frame 决定（选中槽位加宽挤开邻居、间隙恒定），
// 禁止 UIButton 按 title/image 的 intrinsic 尺寸参与布局，否则宽度会失控。
- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, UIViewNoIntrinsicMetric);
}
- (void)playPressFeedback {
    // 按压反馈只缩小再回到原尺寸：临界阻尼（damping 1.0）不过冲，transform 永不超过 1.0。
    // 只清 transform 动画不清全部：站起/让位的 frame 弹簧在同一 layer 上，
    // removeAllAnimations 会把选中动画打断成瞬间跳变。
    [self.layer removeAnimationForKey:@"transform"];
    [UIView animateWithDuration:0.08 delay:0.0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.22 delay:0.0 usingSpringWithDamping:1.0 initialSpringVelocity:0.0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    // 背景块严格正方形：未选 32×32、选中 42×42，底边齐平（距槽位下沿
    // 文字高+间距+1），选中向上长高站起；图标在块内水平垂直居中；
    // 文字在块正下方居中，选中前后位置不动，整排基线对齐。
    // h=61 时：未选块 y=15..47、选中块 y=5..47、文字 y=50..60。
    CGFloat tileSize = self.toolSelected ? kSTToolSelectedTileSize : kSTToolTileSize;
    CGFloat iconSize = self.toolSelected ? kSTToolSelectedIconSize : kSTToolIconSize;
    CGFloat captionTop = h - 1.0 - kSTToolCaptionHeight;
    CGFloat tileBottom = captionTop - kSTToolCaptionGap;
    CGFloat tileTop = tileBottom - tileSize;
    CGFloat tileX = (w - tileSize) / 2.0;
    self.selectionBackground.frame = CGRectMake(tileX, tileTop, tileSize, tileSize);
    self.selectionBackground.layer.cornerRadius = tileSize * 0.30;
    self.iconView.frame = CGRectMake(tileX + (tileSize - iconSize) / 2.0,
                                     tileTop + (tileSize - iconSize) / 2.0,
                                     iconSize, iconSize);
    self.captionLabel.frame = CGRectMake(0, captionTop, w, kSTToolCaptionHeight);
}
- (void)setIcon:(UIImage *)icon title:(NSString *)title color:(UIColor *)color selected:(BOOL)selected enabled:(BOOL)enabled {
    // 选中加深背景块 + 背景块与图标一起放大站起；图标/文字颜色选中前后不变。
    // 槽位加宽/邻居让位由工具栏布局在同一弹簧动画里改 frame，本方法只记状态。
    _toolSelected = selected;
    self.selected = selected;
    UIColor *fg = UIColor.labelColor; // 工具条是系统原生背景，标题语义色深浅自动
    // 底砖=工具主色半透明（未选 16%、选中 34%+主色描边），字形主色双调；
    // 深浅模式同一套半透明主色都搭。标题保持中性色可读。
    self.selectionBackground.backgroundColor = [color colorWithAlphaComponent:selected ? 0.34 : 0.16];
    self.selectionBackground.layer.borderWidth = selected ? 1.5 : 0.0;
    self.selectionBackground.layer.borderColor = [color colorWithAlphaComponent:0.65].CGColor;
    self.iconView.image = icon;
    self.iconView.tintColor = color;
    self.captionLabel.text = title;
    self.captionLabel.textColor = fg;
    self.backgroundColor = UIColor.clearColor;
    self.enabled = enabled;
    self.alpha = enabled ? 1.0 : 0.32;
    // 选中切换要重排图标几何；工具栏在弹簧动画块内 layoutIfNeeded 使其平滑过渡，
    // 无动画路径（首帧/尺寸变化）则下一次布局直接落位。不动 transform，
    // 按压反馈动画由 playPressFeedback 独占并最终回到 identity。
    [self setNeedsLayout];
}
@end

// ---------------------------------------------------------------- crop overlay
@class STCropOverlayView;
@protocol STCropOverlayViewDelegate <NSObject>
- (void)cropOverlayDidChange:(STCropOverlayView *)overlay;
// 框内单指拖动（苹果相册式：框不动、图片在框下滑动）：delta 为
// 本视图坐标增量，代理据此平移底图，框的屏幕位置保持不变。
- (void)cropOverlayDidPanImageBy:(CGPoint)delta;
@end

// 裁切选择框：四角/四边拖拽缩放、框内拖动平移、九宫格参考线。
// 框挂在舞台（stageView）内与底图/画布同 center 同 transform，裁切中
// 双指捏合缩放、双指拖动平移图片时框跟图一起走，归一化裁切范围不变；
// 线宽/把手/热区按 displayZoomScale 反比补偿，屏幕尺寸恒定。
@interface STCropOverlayView : UIView
@property(nonatomic,weak) id<STCropOverlayViewDelegate> delegate;
@property(nonatomic) CGRect cropRect;      // 自身 bounds 坐标
@property(nonatomic) CGFloat aspectRatio;  // 宽/高；0 = 自由
@property(nonatomic) CGFloat displayZoomScale; // 画布缩放倍数，线宽/把手按此反比保持固定屏幕尺寸
@property(nonatomic) BOOL adjusting; // 拖框/捏合/移图中：九宫格只在调整时显示（苹果相册式）
- (void)updateDisplayZoomScale:(CGFloat)scale force:(BOOL)force; // 捏合中偏差25%内不整框重绘，松手force精确线宽
- (void)setAspectRatioPreservingCenter:(CGFloat)ratio;
- (CGRect)normalizedCropRect;
@end

@implementation STCropOverlayView {
    NSInteger _dragHandle;   // 0 无，1..4 四角（左上/右上/右下/左下），5..8 四边（上/右/下/左），9 框内移图
    CGPoint _touchStart;
    CGPoint _touchStartSuper; // 起手点在舞台坐标：框内移图时本视图随底图平移，
                              // 再用本视图坐标算位移会把平移量算回去（反馈回路：
                              // 图只跟一半、框漂移、灰区与框内图错位重影）
    CGPoint _touchLast;
    CGRect _startRect;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.contentMode = UIViewContentModeRedraw;
        // 必须收多指：裁切中双指捏合/双指平移靠舞台上的手势识别器，
        // 关多指第二根手指进不来，捏合永远不触发（原 bug）。
        self.multipleTouchEnabled = YES;
        _displayZoomScale = 1.0;
    }
    return self;
}

- (void)invalidateCropArea {
    // 九宫格/边框只在裁切框附近：只脏框区+把手余量，不整幅重绘灰区
    CGRect c = CGRectIsEmpty(_cropRect) ? self.bounds : _cropRect;
    CGFloat pad = 24.0 * [self screenUnit];
    [self setNeedsDisplayInRect:CGRectIntersection(CGRectInset(c, -pad, -pad), self.bounds)];
}
- (void)setAdjusting:(BOOL)adjusting {
    if (_adjusting == adjusting) return;
    _adjusting = adjusting;
    [self invalidateCropArea];
}

- (void)updateDisplayZoomScale:(CGFloat)scale force:(BOOL)force {
    CGFloat clamped = MAX(0.05, scale > 0 ? scale : 1.0);
    if (fabs(_displayZoomScale - clamped) < 0.001) return;
    CGFloat ratio = clamped / MAX(0.05, _displayZoomScale);
    _displayZoomScale = clamped;
    // 捏合/动画中线宽偏差25%内只走transform，不每帧整框重绘；
    // 松手/动画结束force一次恢复屏幕恒定线宽（与画布手柄同口径）
    if (!force && ratio > 0.8 && ratio < 1.25) return;
    [self invalidateCropArea];
}
- (void)setDisplayZoomScale:(CGFloat)scale {
    [self updateDisplayZoomScale:scale force:NO];
}

// 1 屏幕 pt 在本视图坐标里多长：线宽/把手/热区乘它即屏幕恒定。
- (CGFloat)screenUnit {
    return 1.0 / MAX(0.05, _displayZoomScale > 0 ? _displayZoomScale : 1.0);
}

- (CGFloat)minCropSide {
    CGRect b = self.bounds;
    // 放大后最小边按屏幕 48pt 反比缩小，才能精细裁小区域；
    // 缩小查看时不放大最小边，避免已选小框被钳制撑大。
    CGFloat zoom = MAX(1.0, _displayZoomScale > 0 ? _displayZoomScale : 1.0);
    return MAX(1.0, MIN(48.0 / zoom, MIN(b.size.width, b.size.height) * 0.5));
}

- (CGRect)clampRectToBounds:(CGRect)rect {
    CGRect b = self.bounds;
    if (CGRectIsEmpty(b)) return rect;
    rect = CGRectStandardize(rect);
    CGFloat minS = [self minCropSide];
    rect.size.width = MIN(MAX(rect.size.width, minS), b.size.width);
    rect.size.height = MIN(MAX(rect.size.height, minS), b.size.height);
    if (rect.origin.x < 0) rect.origin.x = 0;
    if (rect.origin.y < 0) rect.origin.y = 0;
    if (CGRectGetMaxX(rect) > CGRectGetMaxX(b)) rect.origin.x = CGRectGetMaxX(b) - rect.size.width;
    if (CGRectGetMaxY(rect) > CGRectGetMaxY(b)) rect.origin.y = CGRectGetMaxY(b) - rect.size.height;
    return rect;
}

- (void)setCropRect:(CGRect)rect {
    if (CGRectIsEmpty(self.bounds)) { _cropRect = rect; [self setNeedsDisplay]; return; }
    CGRect oldRect = _cropRect;
    _cropRect = [self clampRectToBounds:rect];
    if (CGRectEqualToRect(oldRect, _cropRect)) return; // 贴边钳制后没动不重绘
    // 只脏新旧框并集+把手余量：框外灰区其余部分不变
    CGFloat pad = 24.0 * [self screenUnit];
    CGRect dirty = CGRectIsEmpty(oldRect) ? _cropRect : CGRectUnion(oldRect, _cropRect);
    [self setNeedsDisplayInRect:CGRectIntersection(CGRectInset(dirty, -pad, -pad), self.bounds)];
}

- (CGRect)normalizedCropRect {
    CGRect b = self.bounds;
    if (CGRectIsEmpty(b)) return CGRectMake(0, 0, 1, 1);
    CGRect c = CGRectStandardize(CGRectIntersection(_cropRect, b));
    if (CGRectIsEmpty(c)) return CGRectMake(0, 0, 1, 1);
    return CGRectMake(c.origin.x / b.size.width, c.origin.y / b.size.height,
                      c.size.width / b.size.width, c.size.height / b.size.height);
}

- (void)setAspectRatioPreservingCenter:(CGFloat)ratio {
    _aspectRatio = MAX(0.0, ratio);
    if (_aspectRatio > 0.0001 && !CGRectIsEmpty(self.bounds)) {
        CGRect b = self.bounds;
        CGRect r = _cropRect;
        if (CGRectIsEmpty(r)) r = b;
        CGFloat cx = CGRectGetMidX(r), cy = CGRectGetMidY(r);
        CGFloat w = r.size.width, h = MAX(1.0, r.size.height);
        CGFloat nw, nh;
        if (w / h > _aspectRatio) { nh = h; nw = h * _aspectRatio; }
        else { nw = w; nh = w / _aspectRatio; }
        CGFloat maxW = b.size.width, maxH = b.size.height;
        if (nw > maxW) { nw = maxW; nh = nw / _aspectRatio; }
        if (nh > maxH) { nh = maxH; nw = nh * _aspectRatio; }
        CGFloat minS = [self minCropSide];
        CGFloat minW = MAX(minS, minS * _aspectRatio);
        if (nw < minW) { nw = MIN(minW, maxW); nh = nw / _aspectRatio; }
        cx = MIN(MAX(cx, nw / 2.0), maxW - nw / 2.0);
        cy = MIN(MAX(cy, nh / 2.0), maxH - nh / 2.0);
        _cropRect = CGRectMake(cx - nw / 2.0, cy - nh / 2.0, nw, nh);
    }
    [self setNeedsDisplay]; // 比例切换框大幅跳位，整框重绘一次（内容变化）
    [self.delegate cropOverlayDidChange:self];
}

#pragma mark drawing
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    // 先清旧像素：框移动/改比例时旧灰区 source-over 叠在 backing 上，
    // 旧框位置留一层灰影与新框错位（与面纱层同坑）。
    CGContextClearRect(ctx, rect);
    CGRect b = self.bounds;
    CGRect c = CGRectIsEmpty(_cropRect) ? b : _cropRect;
    CGFloat u = [self screenUnit]; // 1 屏幕 pt 的本地长度，线宽恒定不随缩放粗细
    // 框外压暗
    UIBezierPath *mask = [UIBezierPath bezierPathWithRect:b];
    [mask appendPath:[UIBezierPath bezierPathWithRect:c]];
    mask.usesEvenOddFillRule = YES;
    [[UIColor colorWithWhite:0 alpha:0.45] setFill];
    [mask fill];
    // 苹果相册式细线：边框 1pt 白线、九宫格 0.5pt 半透白线（只在
    // 调整时显示）、四角 L 把手 3pt、四边小胶囊；不再黑白双粗描边。
    // 白图上靠一层淡黑影衬边，不加粗线本身。
    if (_adjusting || _dragHandle != 0) {
        UIBezierPath *grid = [UIBezierPath bezierPath];
        for (NSInteger i = 1; i < 3; i++) {
            CGFloat x = c.origin.x + c.size.width * (CGFloat)i / 3.0;
            [grid moveToPoint:CGPointMake(x, c.origin.y)];
            [grid addLineToPoint:CGPointMake(x, CGRectGetMaxY(c))];
            CGFloat y = c.origin.y + c.size.height * (CGFloat)i / 3.0;
            [grid moveToPoint:CGPointMake(c.origin.x, y)];
            [grid addLineToPoint:CGPointMake(CGRectGetMaxX(c), y)];
        }
        grid.lineWidth = 0.5 * u;
        [[UIColor colorWithWhite:1 alpha:0.55] setStroke];
        [grid stroke];
    }
    UIBezierPath *border = [UIBezierPath bezierPathWithRect:c];
    border.lineWidth = 2.0 * u;
    [[UIColor colorWithWhite:0 alpha:0.28] setStroke];
    [border stroke];
    border.lineWidth = 1.0 * u;
    [[UIColor whiteColor] setStroke];
    [border stroke];
    CGFloat len = MIN(20.0 * u, MIN(c.size.width, c.size.height) * 0.3);
    UIBezierPath *corners = [UIBezierPath bezierPath];
    corners.lineCapStyle = kCGLineCapSquare;
    CGPoint tl = CGPointMake(c.origin.x, c.origin.y);
    CGPoint tr = CGPointMake(CGRectGetMaxX(c), c.origin.y);
    CGPoint br = CGPointMake(CGRectGetMaxX(c), CGRectGetMaxY(c));
    CGPoint bl = CGPointMake(c.origin.x, CGRectGetMaxY(c));
    [corners moveToPoint:CGPointMake(tl.x, tl.y + len)]; [corners addLineToPoint:tl]; [corners addLineToPoint:CGPointMake(tl.x + len, tl.y)];
    [corners moveToPoint:CGPointMake(tr.x - len, tr.y)]; [corners addLineToPoint:tr]; [corners addLineToPoint:CGPointMake(tr.x, tr.y + len)];
    [corners moveToPoint:CGPointMake(br.x, br.y - len)]; [corners addLineToPoint:br]; [corners addLineToPoint:CGPointMake(br.x - len, br.y)];
    [corners moveToPoint:CGPointMake(bl.x + len, bl.y)]; [corners addLineToPoint:bl]; [corners addLineToPoint:CGPointMake(bl.x, bl.y - len)];
    corners.lineWidth = 4.0 * u;
    [[UIColor colorWithWhite:0 alpha:0.28] setStroke];
    [corners stroke];
    corners.lineWidth = 3.0 * u;
    [[UIColor whiteColor] setStroke];
    [corners stroke];
    if (_aspectRatio <= 0.0001) {
        CGFloat pill = MIN(24.0 * u, MIN(c.size.width, c.size.height) * 0.22);
        CGFloat thick = 3.0 * u;
        CGFloat midX = CGRectGetMidX(c), midY = CGRectGetMidY(c);
        NSArray<NSValue *> *pills = @[
            [NSValue valueWithCGRect:CGRectMake(midX - pill / 2.0, c.origin.y - thick / 2.0, pill, thick)],
            [NSValue valueWithCGRect:CGRectMake(CGRectGetMaxX(c) - thick / 2.0, midY - pill / 2.0, thick, pill)],
            [NSValue valueWithCGRect:CGRectMake(midX - pill / 2.0, CGRectGetMaxY(c) - thick / 2.0, pill, thick)],
            [NSValue valueWithCGRect:CGRectMake(c.origin.x - thick / 2.0, midY - pill / 2.0, thick, pill)]
        ];
        for (NSValue *value in pills) {
            CGRect r = value.CGRectValue;
            [[UIColor whiteColor] setFill];
            [[UIBezierPath bezierPathWithRoundedRect:r
                                        cornerRadius:MIN(r.size.width, r.size.height) / 2.0] fill];
        }
    }
}

#pragma mark touch handling
- (NSInteger)handleAtPoint:(CGPoint)p {
    CGRect c = CGRectIsEmpty(_cropRect) ? self.bounds : _cropRect;
    CGFloat tol = 28.0 * [self screenUnit]; // 热区屏幕恒定，放大后不误抓远处角
    CGPoint corners[4] = {
        CGPointMake(c.origin.x, c.origin.y),
        CGPointMake(CGRectGetMaxX(c), c.origin.y),
        CGPointMake(CGRectGetMaxX(c), CGRectGetMaxY(c)),
        CGPointMake(c.origin.x, CGRectGetMaxY(c))
    };
    for (NSInteger i = 0; i < 4; i++) {
        if (hypot(p.x - corners[i].x, p.y - corners[i].y) <= tol) return i + 1;
    }
    if (_aspectRatio <= 0.0001) {
        CGFloat span = 24.0 * [self screenUnit];
        if (fabs(p.y - c.origin.y) <= span && p.x >= c.origin.x && p.x <= CGRectGetMaxX(c)) return 5;
        if (fabs(p.x - CGRectGetMaxX(c)) <= span && p.y >= c.origin.y && p.y <= CGRectGetMaxY(c)) return 6;
        if (fabs(p.y - CGRectGetMaxY(c)) <= span && p.x >= c.origin.x && p.x <= CGRectGetMaxX(c)) return 7;
        if (fabs(p.x - c.origin.x) <= span && p.y >= c.origin.y && p.y <= CGRectGetMaxY(c)) return 8;
    }
    if (CGRectContainsPoint(CGRectInset(c, 4.0 * [self screenUnit], 4.0 * [self screenUnit]), p)) return 9;
    return 0;
}

- (CGRect)adjustedRectForHandle:(NSInteger)handle delta:(CGPoint)d {
    CGRect b = self.bounds, r = _startRect;
    CGFloat W = b.size.width, H = b.size.height;
    CGFloat minS = [self minCropSide];
    if (handle == 9) {
        // 框内拖动 = 图片在框下滑动（苹果相册式）：裁切区在图上
        // 反向移动，框的屏幕位置由代理平移底图保持不变。
        CGFloat nx = MIN(MAX(r.origin.x - d.x, 0.0), MAX(0.0, W - r.size.width));
        CGFloat ny = MIN(MAX(r.origin.y - d.y, 0.0), MAX(0.0, H - r.size.height));
        return CGRectMake(nx, ny, r.size.width, r.size.height);
    }
    CGFloat ratio = _aspectRatio;
    if (ratio <= 0.0001) {
        CGFloat x0 = r.origin.x, y0 = r.origin.y, x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r);
        if (handle == 1 || handle == 4 || handle == 8) x0 = MIN(MAX(x0 + d.x, 0.0), x1 - minS);
        if (handle == 2 || handle == 3 || handle == 6) x1 = MAX(MIN(x1 + d.x, W), x0 + minS);
        if (handle == 1 || handle == 2 || handle == 5) y0 = MIN(MAX(y0 + d.y, 0.0), y1 - minS);
        if (handle == 3 || handle == 4 || handle == 7) y1 = MAX(MIN(y1 + d.y, H), y0 + minS);
        return CGRectMake(x0, y0, x1 - x0, y1 - y0);
    }
    // 固定比例：只处理四角（对角为锚点）；其余情况保持原矩形。
    if (handle >= 1 && handle <= 4) {
        CGPoint anchor, corner;
        CGFloat dirX, dirY;
        switch (handle) {
            case 1: anchor = CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r)); corner = CGPointMake(r.origin.x, r.origin.y); dirX = -1; dirY = -1; break;
            case 2: anchor = CGPointMake(r.origin.x, CGRectGetMaxY(r)); corner = CGPointMake(CGRectGetMaxX(r), r.origin.y); dirX = 1; dirY = -1; break;
            case 3: anchor = CGPointMake(r.origin.x, r.origin.y); corner = CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r)); dirX = 1; dirY = 1; break;
            default: anchor = CGPointMake(CGRectGetMaxX(r), r.origin.y); corner = CGPointMake(r.origin.x, CGRectGetMaxY(r)); dirX = -1; dirY = 1; break;
        }
        CGPoint p = CGPointMake(corner.x + d.x, corner.y + d.y);
        CGFloat w = fabs(p.x - anchor.x), h = fabs(p.y - anchor.y);
        CGFloat ww = MAX(w, h * ratio);
        CGFloat maxW = (dirX > 0 ? W - anchor.x : anchor.x);
        CGFloat maxH = (dirY > 0 ? H - anchor.y : anchor.y);
        CGFloat limitW = MIN(maxW, maxH * ratio);
        CGFloat minW = MAX(minS, minS * ratio);
        ww = MIN(MAX(ww, minW), MAX(minW, limitW));
        CGFloat hh = ww / ratio;
        CGFloat x = dirX > 0 ? anchor.x : anchor.x - ww;
        CGFloat y = dirY > 0 ? anchor.y : anchor.y - hh;
        return CGRectMake(x, y, ww, hh);
    }
    return r;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (event.allTouches.count > 1) { _dragHandle = 0; return; } // 双指交给捏合/平移，不拖框
    UITouch *touch = touches.anyObject;
    CGPoint p = [touch locationInView:self];
    _dragHandle = [self handleAtPoint:p];
    _touchStart = p;
    _touchStartSuper = [touch locationInView:self.superview];
    _touchLast = p;
    if (_dragHandle != 0) [self invalidateCropArea]; // 九宫格随调整出现，只脏框区
    _startRect = CGRectIsEmpty(_cropRect) ? self.bounds : _cropRect;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (event.allTouches.count > 1) { _dragHandle = 0; return; }
    if (_dragHandle == 0) return;
    UITouch *touch = touches.anyObject;
    CGPoint p = [touch locationInView:self];
    // 位移按舞台坐标算再除缩放换回图坐标：框内移图时本视图被代理
    // 平移，用本视图坐标会把已平移量抵消，图跟手一半就停、框漂移。
    CGPoint pSuper = [touch locationInView:self.superview];
    CGFloat z = MAX(0.05, _displayZoomScale);
    CGPoint d = CGPointMake((pSuper.x - _touchStartSuper.x) / z,
                            (pSuper.y - _touchStartSuper.y) / z);
    CGRect r = [self adjustedRectForHandle:_dragHandle delta:d];
    if (CGRectGetWidth(r) < 1.0 || CGRectGetHeight(r) < 1.0) return;
    if (_dragHandle == 9) {
        // 裁切区实际移动了多少，底图就反向平移多少，框在屏幕上
        // 纹丝不动、图片跟手指走（贴边钳制时同步停）。
        CGRect before = _cropRect;
        _cropRect = [self clampRectToBounds:r];
        CGPoint moved = CGPointMake(before.origin.x - _cropRect.origin.x,
                                    before.origin.y - _cropRect.origin.y);
        if (fabs(moved.x) > 0.001 || fabs(moved.y) > 0.001)
            [self.delegate cropOverlayDidPanImageBy:moved];
    } else {
        _cropRect = [self clampRectToBounds:r];
    }
    _touchLast = p;
    // 只脏新旧框并集（移图时框屏幕不动但灰区随图走，仍需此区）
    {
        CGFloat pad = 24.0 * [self screenUnit];
        CGRect dirty = CGRectUnion(_startRect, _cropRect);
        [self setNeedsDisplayInRect:CGRectIntersection(CGRectInset(dirty, -pad, -pad), self.bounds)];
    }
    [self.delegate cropOverlayDidChange:self];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragHandle = 0;
    [self invalidateCropArea]; // 调整结束九宫格消失，只脏框区
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragHandle = 0;
    [self invalidateCropArea];
}
@end


// ---------------------------------------------------------------- frame picker
// 长按编辑界面「套壳」弹出：两排文件夹入口（第一排套壳素材、第二排
// 长截图套壳素材），点进任一排列出该类素材，点选即切换套壳素材
// （选定同时落为当前套壳，与设置页选用同一口径）。自有素材与长截图
// 素材不混列（夕熙定）。
@interface STEditorFramePickerController : UITableViewController
@property(nonatomic) NSInteger mode; // 0 两排入口 / 1 套壳素材 / 2 长截图套壳素材
@property(nonatomic,copy) void (^onPick)(NSString *identifier);
@property(nonatomic,copy) NSString *selectionOverride; // 编辑器本地已选（全局发布失败时 active.stf 仍是旧素材）
@property(nonatomic,strong) NSArray<NSDictionary *> *items;
@property(nonatomic,copy) NSString *selection;
@property(nonatomic) NSInteger ownCount;
@property(nonatomic) NSInteger longCount;
@property(nonatomic,strong) UIView *framePreviewOverlay;      // 长按素材大图预览层（挂 window，在选择页之上）
@property(nonatomic,strong) UIImageView *framePreviewImageView;
@property(nonatomic,strong) UILabel *framePreviewNameLabel;
@property(nonatomic) NSInteger framePreviewGeneration;        // 作废迟到解码/抑制标记的代次
@property(nonatomic) BOOL framePreviewSuppressSelection;      // 长按预览松手不误触发短按切换
@end

@implementation STEditorFramePickerController

+ (NSArray<NSDictionary *> *)ownFrameItems {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    [items addObject:@{@"id": ST_BUILTIN_ID, @"name": @"内置极窄边框"}];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = STFrameFolder(nil);
    NSArray<NSURL *> *urls = root ? [fm contentsOfDirectoryAtURL:root
        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
        options:NSDirectoryEnumerationSkipsHiddenFiles error:nil] : nil;
    NSMutableArray<NSDictionary *> *own = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSNumber *isDir = nil;
        if (![url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] ||
            !isDir.boolValue) continue;
        BOOL hasPNG = NO, hasCFG = NO;
        for (NSString *name in [fm contentsOfDirectoryAtPath:url.path error:nil]) {
            NSString *ext = name.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"png"]) hasPNG = YES;
            else if ([ext isEqualToString:@"cfg"]) hasCFG = YES;
        }
        if (!hasPNG || !hasCFG) continue;
        NSString *name = url.lastPathComponent;
        [own addObject:@{@"id": STFrameIdentifierForFolderName(name),
                         @"name": name}];
    }
    [own sortUsingDescriptors:@[[NSSortDescriptor
        sortDescriptorWithKey:@"name" ascending:YES]]];
    [items addObjectsFromArray:own];
    return items;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = 64;
    self.selection = self.selectionOverride.length
        ? self.selectionOverride : STSelectedFrame();
    if (self.mode == 0) {
        self.title = @"切换套壳素材";
        self.ownCount = (NSInteger)[[self class] ownFrameItems].count;
        self.longCount = (NSInteger)STScrollshotFrameItems().count;
        STDiagLog([NSString stringWithFormat:
            @"editor frame picker load own=%ld long=%ld",
            (long)self.ownCount, (long)self.longCount]);
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithTitle:@"取消" style:UIBarButtonItemStylePlain
            target:self action:@selector(cancelPressed)];
    } else if (self.mode == 1) {
        self.title = @"套壳素材";
        self.items = [[self class] ownFrameItems];
    } else {
        self.title = @"长截图套壳素材";
        self.items = STScrollshotFrameItems();
    }
    if (self.mode != 0) {
        // 长按素材行放大预览（0.45 秒，与编辑长按套壳同一口径）；
        // cancelsTouchesInView 吞掉松手点选，短按切换行为不变。
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(framePreviewLongPress:)];
        longPress.minimumPressDuration = 0.45;
        longPress.cancelsTouchesInView = YES;
        [self.tableView addGestureRecognizer:longPress];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // 预览层挂在 window 上，选择页消失前必须摘掉，不能留孤儿层。
    if (self.framePreviewOverlay) [self hideFramePreviewAnimated:NO];
}

- (void)dealloc {
    [_framePreviewOverlay removeFromSuperview];
}

- (void)cancelPressed {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section {
    if (self.mode == 0) return 2;
    return self.items.count ? (NSInteger)self.items.count : 1;
}

- (UIImage *)thumbnailForItem:(NSDictionary *)item {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 48;
    });
    NSString *uid = item[@"id"];
    NSString *key = [NSString stringWithFormat:@"%ld|%@", (long)self.mode,
                     uid ?: @""];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;
    UIImage *thumb = nil;
    if (self.mode == 2) {
        thumb = STScrollshotFrameThumbnail(item);
    } else if ([uid isEqualToString:ST_BUILTIN_ID]) {
        UIImage *shell = nil;
        STQuad quad;
        if (STBuiltinFrameShell(&shell, &quad)) thumb = shell;
    } else {
        NSURL *folder = STFrameFolder(uid);
        NSData *png = nil, *cfg = nil;
        if (folder && STReadFrameFolder(folder, &png, &cfg))
            thumb = STReadPNG(png, 256);
    }
    if (thumb) [cache setObject:thumb forKey:key];
    return thumb;
}

- (UITableViewCell *)tableView:(UITableView *)table
         cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    if (self.mode == 0) {
        BOOL own = path.row == 0;
        c.text = own ? @"套壳素材" : @"长截图套壳素材";
        c.secondaryText = [NSString stringWithFormat:@"%ld 套",
            (long)(own ? self.ownCount : self.longCount)];
        c.image = [UIImage systemImageNamed:@"folder.fill"];
        c.imageProperties.tintColor = own ? UIColor.systemIndigoColor
                                          : UIColor.systemTealColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (!self.items.count) {
        c.text = self.mode == 1 ? @"暂无套壳素材" : @"未找到长截图素材";
        c.secondaryText = self.mode == 1
            ? @"到设置「套壳选择」导入后这里可选"
            : [NSString stringWithFormat:@"把素材包解压到 %@",
               STScrollshotMockupFolder()];
        c.image = [UIImage systemImageNamed:@"folder"];
        c.imageProperties.tintColor = UIColor.tertiaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        NSDictionary *item = self.items[(NSUInteger)path.row];
        BOOL on = [self.selection isEqual:item[@"id"]];
        c.text = item[@"name"];
        c.secondaryText = on ? @"当前正在使用 · 长按放大预览"
                             : @"点击切换 · 长按放大预览";
        UIImage *thumb = [self thumbnailForItem:item];
        if (thumb) {
            c.image = thumb;
            c.imageProperties.maximumSize = CGSizeMake(44, 44);
            c.imageProperties.reservedLayoutSize = CGSizeMake(44, 44);
            c.imageProperties.cornerRadius = 0; // 机壳原样，不圆角裁切
        } else {
            c.image = [UIImage systemImageNamed:on ? @"checkmark.circle.fill"
                                                  : @"circle"];
            c.imageProperties.tintColor = on ? UIColor.systemBlueColor
                                             : UIColor.tertiaryLabelColor;
        }
        c.textProperties.color = on ? UIColor.systemBlueColor
                                    : UIColor.labelColor;
        cell.accessoryType = on ? UITableViewCellAccessoryCheckmark
                                : UITableViewCellAccessoryNone;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)tableView:(UITableView *)table
    didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    // 长按预览的松手点选吞掉：只关预览，不切换素材。
    if (self.framePreviewSuppressSelection) {
        self.framePreviewSuppressSelection = NO;
        return;
    }
    if (self.mode == 0) {
        STEditorFramePickerController *child =
            [[STEditorFramePickerController alloc]
                initWithStyle:UITableViewStyleInsetGrouped];
        child.mode = path.row == 0 ? 1 : 2;
        child.onPick = self.onPick;
        child.selectionOverride = self.selectionOverride;
        [self.navigationController pushViewController:child animated:YES];
        return;
    }
    if (!self.items.count) return;
    NSString *uid = self.items[(NSUInteger)path.row][@"id"];
    void (^pick)(NSString *) = self.onPick;
    [self dismissViewControllerAnimated:YES completion:^{
        if (pick) pick(uid);
    }];
}

// 长按素材放大预览：只看壳样子，不切换、不改当前套壳；松手（或点
// 预览任意处）关闭，回到列表原位置（不重载、不滚动列表）。
- (void)framePreviewLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        if (self.mode == 0 || !self.items.count) return;
        NSIndexPath *path = [self.tableView
            indexPathForRowAtPoint:[gesture locationInView:self.tableView]];
        if (!path || path.row >= (NSInteger)self.items.count) return;
        [[self.tableView cellForRowAtIndexPath:path]
            setHighlighted:NO animated:NO];
        [self.tableView deselectRowAtIndexPath:path animated:NO];
        [self showFramePreviewForItem:self.items[(NSUInteger)path.row]];
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        [self hideFramePreviewAnimated:YES];
    }
}

- (void)framePreviewTapped {
    [self hideFramePreviewAnimated:YES];
}

- (void)showFramePreviewForItem:(NSDictionary *)item {
    NSString *uid = item[@"id"];
    if (self.framePreviewOverlay || !uid.length) return;
    NSInteger generation = ++self.framePreviewGeneration;
    self.framePreviewSuppressSelection = YES;
    // 挂 window：盖在选择页（page sheet）之上，关预览不关选择页；
    // window 不可用时退到导航控制器视图，仍在列表之上。
    UIView *host = self.view.window ?: self.navigationController.view;
    if (!host) host = self.view;
    UIView *overlay = [[UIView alloc] initWithFrame:host.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                               UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    overlay.alpha = 0;
    UIImageView *imageView = [UIImageView new];
    // 原图完整显示：透明底、原轮廓，aspect-fit 整机壳完整可见、
    // 四边留边距，不铺满不裁切；不圆角裁剪、不垫灰底砖。
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.backgroundColor = UIColor.clearColor;
    imageView.clipsToBounds = NO;
    imageView.translatesAutoresizingMaskIntoConstraints = NO;
    [imageView setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                               forAxis:UILayoutConstraintAxisHorizontal];
    [imageView setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                               forAxis:UILayoutConstraintAxisVertical];
    [imageView setContentHuggingPriority:UILayoutPriorityDefaultLow
                                 forAxis:UILayoutConstraintAxisHorizontal];
    [imageView setContentHuggingPriority:UILayoutPriorityDefaultLow
                                 forAxis:UILayoutConstraintAxisVertical];
    [overlay addSubview:imageView];
    UILabel *nameLabel = [UILabel new];
    nameLabel.text = item[@"name"];
    nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    nameLabel.textColor = UIColor.whiteColor;
    nameLabel.textAlignment = NSTextAlignmentCenter;
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    nameLabel.shadowColor = [UIColor colorWithWhite:0 alpha:0.6];
    nameLabel.shadowOffset = CGSizeMake(0, 1);
    nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:nameLabel];
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(framePreviewTapped)]];
    [host addSubview:overlay];
    UILayoutGuide *safe = overlay.safeAreaLayoutGuide;
    // 四边钉边距（左右各 24、上下各留出名称区）而非只给上限：
    // 只给 lessThanOrEqual 时 imageView 尺寸靠 intrinsic 猜，
    // 大图会顶满甚至溢出裁切。框定死后 aspect-fit 保证整个
    // 机壳完整落在边距内，窄长/横向素材都不裁。
    [NSLayoutConstraint activateConstraints:@[
        [imageView.leadingAnchor
            constraintEqualToAnchor:overlay.leadingAnchor constant:24],
        [imageView.trailingAnchor
            constraintEqualToAnchor:overlay.trailingAnchor constant:-24],
        [imageView.topAnchor
            constraintEqualToAnchor:safe.topAnchor constant:24],
        [imageView.bottomAnchor
            constraintEqualToAnchor:safe.bottomAnchor constant:-64],
        [nameLabel.centerXAnchor
            constraintEqualToAnchor:overlay.centerXAnchor],
        [nameLabel.bottomAnchor
            constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [nameLabel.widthAnchor
            constraintLessThanOrEqualToAnchor:overlay.widthAnchor
                                     constant:-48],
    ]];
    self.framePreviewOverlay = overlay;
    self.framePreviewImageView = imageView;
    self.framePreviewNameLabel = nameLabel;
    imageView.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.18 animations:^{
        overlay.alpha = 1;
        imageView.transform = CGAffineTransformIdentity;
    }];
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    STDiagLog([NSString stringWithFormat:
        @"editor frame preview show mode=%ld id=%@",
        (long)self.mode, uid]);
    // 原图/预缓存解码图后台读（与切换套壳同一解析路径：自有素材、
    // 长截图素材、内置壳都覆盖），不拿 44pt 缩略图硬拉；松手已关
    // 时迟到结果按 generation 作废，不回填、不切换。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(
                       DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        UIImage *shell = nil;
        STQuad quad;
        NSString *error = nil;
        BOOL ok = STEditorResolveFrameShell(uid, &shell, &quad, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            STEditorFramePickerController *strong = weakSelf;
            if (!strong ||
                strong.framePreviewGeneration != generation ||
                !strong.framePreviewOverlay) return;
            if (ok && shell.CGImage) {
                strong.framePreviewImageView.image = shell;
            } else {
                // 读不到原图就关预览，不拿小缩略图糊弄大图。
                STDiagLog([NSString stringWithFormat:
                    @"editor frame preview load failed id=%@ err=%@",
                    uid, error ?: @""]);
                [strong hideFramePreviewAnimated:YES];
            }
        });
    });
}

- (void)hideFramePreviewAnimated:(BOOL)animated {
    UIView *overlay = self.framePreviewOverlay;
    self.framePreviewOverlay = nil;
    self.framePreviewImageView = nil;
    self.framePreviewNameLabel = nil;
    NSInteger generation = ++self.framePreviewGeneration;
    // 松手点选若迟到一拍仍要吞掉；0.35 秒后清标记，不误吞下一次
    // 真短按（与长按套壳 frameLongPressFired 同一口径）。期间又长按
    // 新素材时 generation 已变，旧清理不碰新标记。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakSelf &&
            weakSelf.framePreviewGeneration == generation)
            weakSelf.framePreviewSuppressSelection = NO;
    });
    if (!overlay) return;
    if (!animated) {
        [overlay removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.15 animations:^{
        overlay.alpha = 0;
    } completion:^(__unused BOOL finished) {
        [overlay removeFromSuperview];
    }];
}
@end

@interface STEditorViewController () <STCanvasViewDelegate, UIGestureRecognizerDelegate, UIColorPickerViewControllerDelegate, STCropOverlayViewDelegate, UITextViewDelegate>
@property(nonatomic,strong) UIImage *originalSourceImage;
@property(nonatomic,strong) UIImage *baseImage;
@property(nonatomic,strong) STEditorImageSampler *sampler;
@property(nonatomic,strong) NSMutableArray<STEditorSnapshot *> *undoStack;
@property(nonatomic,strong) NSMutableArray<STEditorSnapshot *> *redoStack;
@property(nonatomic,strong) STEditorSnapshot *preFrameSnapshot;
@property(nonatomic,copy) NSString *fullResolutionBaseImagePath; // 当前 baseImage 的全分辨率临时源
@property(nonatomic,strong) UIImage *framedFullImage; // 套壳全分辨率成品（后台就绪后回填）
@property(nonatomic,strong) STEditorFrameFullJob *frameJob; // 套壳全图后台任务（预览先行）
@property(nonatomic,copy) NSString *originalSourceImagePath; // 原截图全分辨率临时源（删除原图匹配使用）
@property(nonatomic,strong) NSMutableSet<NSString *> *temporaryImagePaths; // 关闭编辑器时统一清理，撤销/重做仍可读取
@property(nonatomic) BOOL baseImageIsSourcePreview; // baseImage 是 originalSourceImage 的低清工作预览
@property(nonatomic,copy) void (^completion)(void);
@property(nonatomic) BOOL freezeMode;   // 冻结模式：冻结当前画面铺满整屏 + 立即显示编辑工具条（不进入带边框的编辑页）
@property(nonatomic,strong) UIButton *cancelButton, *saveButton, *frameButton;
@property(nonatomic,strong) STZoomImageView *imageView;
@property(nonatomic,strong) STHighlightVeilView *veilView; // 高亮面纱叠图层（底图与画布之间）
@property(nonatomic,strong) STCanvasView *canvas;
@property(nonatomic,strong) UIView *stageClip;
@property(nonatomic,strong) UIView *stageView;
@property(nonatomic,strong) UILabel *zoomBadge;
@property(nonatomic) CGFloat zoomScale;
@property(nonatomic,strong) UIPanGestureRecognizer *movePanGesture; // 移动工具单指自由拖动
@property(nonatomic,strong) CADisplayLink *moveInertiaLink; // 移动松手惯性滑动
@property(nonatomic) CGPoint moveInertiaVelocity; // pt/s
@property(nonatomic) CFTimeInterval moveInertiaLastTime;
@property(nonatomic) CGPoint zoomOffset;
@property(nonatomic) CGFloat pinchStartScale;
@property(nonatomic) BOOL pinchZoomActive; // 图片捏合进行中：backing 倍率升级延到松手，捏合中只走 transform
@property(nonatomic) BOOL zoomAnimationActive; // 动画缩放中同理，只变换，结束才升级重绘
@property(nonatomic,strong) STEditorAnnotation *pinchTextAnnotation;
@property(nonatomic) CGFloat pinchStartFont;
@property(nonatomic) CGSize lastImageSize;
@property(nonatomic) CGFloat highlightStrength;
@property(nonatomic) CGFloat highlightCornerRadius;
@property(nonatomic) CGFloat rectCornerRadius;
@property(nonatomic) CGFloat mosaicStrength;
@property(nonatomic) CGFloat magnifierSize;
@property(nonatomic) CGFloat magnifierZoom;
@property(nonatomic) BOOL magnifierCircle;
@property(nonatomic,strong) NSMutableArray<UIColor *> *toolColors;
@property(nonatomic,strong) NSMutableDictionary<NSString *, UISlider *> *styleSliders;
@property(nonatomic,strong) NSMutableDictionary<NSString *, UILabel *> *styleValueLabels;
@property(nonatomic,strong) UIButton *colorButton;
@property(nonatomic) NSInteger pickingTool;
@property(nonatomic,strong) UIView *toolBar;
@property(nonatomic,strong) UIScrollView *toolScroll;
@property(nonatomic,strong) NSMutableArray<UIButton *> *toolButtons;
@property(nonatomic,strong) NSArray<NSValue *> *appliedToolFrames; // 已落位的工具槽位 frame（选中加宽/邻居让位后的目标值）
@property(nonatomic,strong) UIView *stylePanel;
@property(nonatomic) BOOL didAnimateIn;
@property(nonatomic,strong) UIButton *sequenceButton;
@property(nonatomic,strong) NSTimer *magnifierLongPressTimer; // 长按放大镜工具键切换圆形/方形
@property(nonatomic) BOOL magnifierLongPressFired;
@property(nonatomic) CFAbsoluteTime magnifierLongPressFiredAt;
@property(nonatomic) CGFloat stylePanelWidth;
@property(nonatomic) STTool currentTool;
@property(nonatomic) BOOL arrowNumberingEnabled;
@property(nonatomic) BOOL framed;
@property(nonatomic) BOOL finished;
// 裁切
@property(nonatomic,strong) STCropOverlayView *cropOverlay;
@property(nonatomic,strong) UIView *cropBar;
@property(nonatomic,strong) UIScrollView *cropRatioScroll;
@property(nonatomic,strong) NSArray<NSNumber *> *cropRatioRatios;
@property(nonatomic,strong) NSMutableArray<UIButton *> *cropRatioButtons;
@property(nonatomic,strong) UIButton *cropCancelButton, *cropApplyButton;
@property(nonatomic,strong) UILabel *cropSizeLabel;
@property(nonatomic) NSInteger cropRatioIndex;
@property(nonatomic) CGFloat cropAspectRatio;
@property(nonatomic) BOOL cropping;
@property(nonatomic) BOOL sourceIsRegion;    // 选区图进入编辑：套壳走区域套壳，与拉框直点一致
@property(nonatomic,copy) NSString *localFrameIdentifier; // 长按选定但全局发布失败的素材：本次编辑内以它为准，点按套壳/选择页勾选都认它
@property(nonatomic,copy) NSString *localRegionFrameIdentifier; // 同上，区域图编辑专用，与全屏本地选定分开不串
@property(nonatomic,copy) NSArray<NSNumber *> *frameQuadNormalized; // 当前套壳屏幕区四角（输出图归一化）
@property(nonatomic) CGRect frameContentRect;                      // 原图内容在 aspect-fit 画布中的归一化矩形
@property(nonatomic,copy) NSString *framedIdentifier;              // 当前套壳素材 id
@property(nonatomic,strong) UIImage *framedShellImage;              // 底图含壳时的壳图（同画布对齐），高亮面纱只压壳内原图用；裁切后为同比例裁过的壳图
@property(nonatomic) BOOL framingInFlight;   // 套壳后台合成中，防重入
@property(nonatomic) BOOL savingInFlight;    // 保存全程，防取消/复制/套壳并发
@property(nonatomic) BOOL deliveringInFlight; // 复制交付中，防连点双交付
@property(nonatomic) BOOL watermarkBaked;    // 水印已烘进当前底图（裁切保留，再套壳跳过）
@property(nonatomic) BOOL annotationsCarriedThroughFrame; // 当前套壳底图未烘标注（有高亮时整批活在画布），切换/取消套壳按画布全集逆映射
@property(nonatomic) BOOL styleUndoPushed;   // 本轮滑杆连调已入撤销栈（只入一次）
@property(nonatomic,strong) NSTimer *frameLongPressTimer; // 长按套壳计时（TouchDown 起表）
@property(nonatomic) BOOL frameLongPressFired; // 长按已弹选择页，松手点按须吞掉
@property(nonatomic) CFAbsoluteTime frameLongPressFiredAt;
@property(nonatomic) NSInteger styleUndoGeneration; // 滑杆停顿判定，过期回调不误清
@property(nonatomic) BOOL colorUndoPushed;   // 本次取色已入撤销栈（只入一次）
// 预编码复用：stateVersion 每次内容变更递增，渲染图/PNG 缓存按版本命中，
// 套壳/裁切后台编码一次后，紧接着的保存/复制不再重渲染重编码。
@property(nonatomic) NSUInteger stateVersion;
@property(nonatomic,strong) UIImage *renderedImageCache;
@property(nonatomic) NSUInteger renderedImageVersion;
@property(nonatomic,strong) NSData *renderedPNGCache;
@property(nonatomic) NSUInteger renderedPNGVersion;
@property(nonatomic,strong) UITextView *inlineTextView;   // 编辑界面内文字输入框
@property(nonatomic,strong) UIView *inlineTextBackdrop;   // 点空白处确认落字
@property(nonatomic) CGPoint inlineTextPoint;              // 归一化落字位置
- (void)runFrameFullJob:(STEditorFrameFullJob *)job version:(NSUInteger)version;
- (void)commitTextAnnotation:(NSString *)text atNormalizedPoint:(CGPoint)point;
- (void)finishInlineText:(BOOL)commit;
@end

@implementation STEditorViewController {
    CGFloat _thicknessValues[7];
}

- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        UIImage *normalizedSource = STEditorNormalize(image);
        _temporaryImagePaths = [NSMutableSet set];
        _originalSourceImagePath = STEditorWriteTempPNG(normalizedSource);
        if (_originalSourceImagePath.length) [_temporaryImagePaths addObject:_originalSourceImagePath];
        _originalSourceImage = STEditorPreviewImage(normalizedSource);
        _baseImage = _originalSourceImage;
        _baseImageIsSourcePreview = (_baseImage != normalizedSource);
        _sampler = [[STEditorImageSampler alloc] initWithImage:_baseImage];
        _undoStack = [NSMutableArray array];
        _redoStack = [NSMutableArray array];
        _completion = [completion copy];
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        self.modalInPresentation = YES;
        _currentTool = STToolArrow;
        for (NSInteger i = 0; i < 7; i++) _thicknessValues[i] = 1.0;
        _toolColors = [NSMutableArray array];
        for (NSInteger i = 0; i < 7; i++) [_toolColors addObject:UIColor.systemRedColor];
        _toolColors[STToolMagnifier] = STEditorAccentColor(); // A/B 框与引线颜色
        _styleSliders = [NSMutableDictionary dictionary];
        _styleValueLabels = [NSMutableDictionary dictionary];
        _arrowNumberingEnabled = NO;
        _zoomScale = 1.0;
        _zoomOffset = CGPointZero;
        _pinchStartScale = 1.0;
        _highlightStrength = 0.55;
        _highlightCornerRadius = 12.0;
        _rectCornerRadius = 10.0;
        _mosaicStrength = 16.0;
        _magnifierSize = 90.0; // A 区宽度 pt（圆形=直径）
        _magnifierZoom = 2.0;
        _magnifierCircle = STMagnifierCircleEnabled(); // 编辑功能设置口径
        _pickingTool = -1;
        _toolButtons = [NSMutableArray array];
    }
    return self;
}

- (NSArray<NSArray<NSString *> *> *)toolItems {
    // {标题, 图标名, STTool 代码}；显示顺序读设置「编辑工具」自定义排序
    // （默认移动在涂鸦左边、涂鸦在箭头左边），每次进编辑器现读生效。
    NSDictionary<NSNumber *, NSArray<NSString *> *> *byCode = @{
        @11: @[@"移动", @"mkMove", @"11"],
        @1:  @[@"涂鸦", @"mkDoodle", @"1"],
        @0:  @[@"箭头", @"mkArrow", @"0"],
        @2:  @[@"打码", @"mkMosaic", @"2"],
        @3:  @[@"方框", @"mkRect", @"3"],
        @4:  @[@"高亮", @"mkHighlight", @"4"],
        @5:  @[@"文字", @"mkText", @"5"],
        @6:  @[@"放大镜", @"mkMagnifier", @"6"],
        @10: @[@"裁切", @"mkEditCrop", @"10"],
        @7:  @[@"撤销", @"mkUndo", @"7"],
        @8:  @[@"重做", @"mkRedo", @"8"],
        @9:  @[@"复制", @"mkCopy", @"9"]
    };
    NSMutableArray<NSArray<NSString *> *> *items = [NSMutableArray array];
    for (NSNumber *code in STEditorToolOrder()) {
        NSArray<NSString *> *item = byCode[code];
        if (!item) continue;
        // 设置「编辑工具」页长按改名，工具栏同步显示新名。
        NSString *custom = STEditorToolCustomName(code.integerValue);
        if (custom)
            item = @[custom, item[1], item[2]];
        [items addObject:item];
    }
    return items;
}

- (UIColor *)currentStrokeColor {
    if (!STToolIsStyleTool(self.currentTool)) return UIColor.systemRedColor;
    NSInteger tool = (NSInteger)self.currentTool;
    if (tool < 0 || tool >= (NSInteger)self.toolColors.count) return UIColor.systemRedColor;
    return self.toolColors[(NSUInteger)tool];
}

- (CGFloat)currentThicknessScale {
    // 放大镜没有粗细：倍数存 magnifierZoom/标注 strength，永不读
    // _thicknessValues[STToolMagnifier] 槽位。
    if (self.currentTool == STToolMagnifier) return 1.0;
    if (!STToolIsStyleTool(self.currentTool)) return 1.0;
    NSInteger tool = (NSInteger)self.currentTool;
    if (tool < 0 || tool >= 7) return 1.0;
    return _thicknessValues[tool];
}

#pragma mark busy guard

// 统一忙碌守卫：套壳/保存/复制任一异步进行中，锁定画布与全部出口
// （取消/保存/套壳/工具栏含滑杆取色/裁切条），回调判 finished 后再解锁。
// 否则期间新标注会被套壳回调清掉、保存会存旧图、取消会让临时文件与
// 删原图询问丢失甚至误删。入口方法另有 editorBusy 判断兜底连点。
- (BOOL)editorBusy {
    return self.framingInFlight || self.savingInFlight || self.deliveringInFlight;
}
- (void)stopMoveInertia {
    [self.moveInertiaLink invalidate];
    self.moveInertiaLink = nil;
    self.moveInertiaVelocity = CGPointZero;
}
- (void)refreshBusyState {
    BOOL busy = [self editorBusy];
    // 切工具/裁切/忙碌立即停惯性，避免画布在新状态下继续漂移。
    if (busy || self.cropping || self.currentTool != STToolMove)
        [self stopMoveInertia];
    // 移动模式：画布关闭触摸，单指任意方向拖动由 movePanGesture 接管，
    // 不落笔、不触发标注拖动；切回其他工具恢复画布触摸。
    self.canvas.userInteractionEnabled = !busy && self.currentTool != STToolMove;
    self.movePanGesture.enabled = !busy && !self.cropping &&
                                  self.currentTool == STToolMove;
    self.toolBar.userInteractionEnabled = !busy;
    self.cropBar.userInteractionEnabled = !busy;
    if (self.cropOverlay) self.cropOverlay.userInteractionEnabled = !busy;
    self.cancelButton.enabled = !busy;
    self.saveButton.enabled = !busy;
    self.cancelButton.alpha = busy ? 0.45 : 1.0;
    self.saveButton.alpha = busy ? 0.45 : 1.0;
    [self refreshFrameButton];
    [self refreshToolButtons];
}
- (void)noteStateChanged {
    self.stateVersion++;
    // 旧版本缓存立即释放全分辨率图/PNG，版本不符本就不会命中。
    self.renderedImageCache = nil;
    self.renderedPNGCache = nil;
}

- (void)haptic:(UIImpactFeedbackStyle)style {
    if (@available(iOS 10.0, *)) {
        UIImpactFeedbackGenerator *generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        [generator impactOccurred];
    }
}

- (void)bounceButton:(UIButton *)button {
    if (!button) return;
    [UIView animateWithDuration:0.08 animations:^{
        button.transform = CGAffineTransformMakeScale(0.90, 0.90);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.52 initialSpringVelocity:0.9
                            options:UIViewAnimationOptionAllowUserInteraction animations:^{
            button.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}

// 失败/需确认提示走系统弹窗；成功提示走自动消失小胶囊
// （showSuccessToast），不用点确定（夕熙定）。
- (void)showToast:(NSString *)message {
    if (!message.length || !STNoticeAllowedForText(message)) return;
    __block UIViewController *presenter = self;
    while (presenter.presentedViewController)
        presenter = presenter.presentedViewController;
    void (^present)(void) = ^{
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:message.length <= 24 ? message : @"截图工具"
                             message:message.length <= 24 ? nil : message
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定"
                                                  style:UIAlertActionStyleDefault
                                                handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
    };
    if ([presenter isKindOfClass:UIAlertController.class] &&
        ((UIAlertController *)presenter).actions.count == 1 &&
        presenter.presentingViewController) {
        presenter = presenter.presentingViewController;
        [presenter dismissViewControllerAnimated:NO completion:present];
    } else {
        present();
    }
}

// 成功小提示：编辑器内胶囊只显示、自动消失，不用点确定
// （夕熙定）。挂编辑器视图底部，不吃触摸、不抢焦点。
- (void)showSuccessToast:(NSString *)message {
    if (!message.length || !STNoticeAllowedForText(message)) return;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = message;
    label.font = [UIFont systemFontOfSize:14
                                   weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.backgroundColor = UIColor.secondarySystemBackgroundColor;
    label.layer.cornerRadius = 18;
    label.layer.cornerCurve = kCACornerCurveContinuous;
    label.clipsToBounds = YES;
    label.numberOfLines = 2;
    label.userInteractionEnabled = NO;
    CGSize max = CGSizeMake(self.view.bounds.size.width - 64, 72);
    CGSize fit = [label sizeThatFits:max];
    CGFloat w = MIN(max.width + 32, fit.width + 32);
    CGFloat h = MAX(36, fit.height + 16);
    label.bounds = CGRectMake(0, 0, w, h);
    label.center = CGPointMake(self.view.bounds.size.width / 2,
        self.view.bounds.size.height -
            self.view.safeAreaInsets.bottom - 96);
    label.autoresizingMask =
        UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin;
    label.alpha = 0;
    [self.view addSubview:label];
    [UIView animateWithDuration:0.2 animations:^{
        label.alpha = 1;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.25 animations:^{
            label.alpha = 0;
        } completion:^(__unused BOOL finished) {
            [label removeFromSuperview];
        }];
    });
}

- (void)applyCanvasStyle {
    self.canvas.tool = self.currentTool;
    if (STToolIsStyleTool(self.currentTool))
        self.canvas.strokeColor = [self currentStrokeColor];
    // 放大镜/移动工具下不覆写共享 thicknessScale，切回其他工具时再按其槽位恢复。
    if (STToolIsStyleTool(self.currentTool) && self.currentTool != STToolMagnifier)
        self.canvas.thicknessScale = [self currentThicknessScale];
    self.canvas.arrowNumberingEnabled = self.arrowNumberingEnabled;
    self.canvas.highlightAlpha = self.highlightStrength;
    self.canvas.highlightCornerRadius = self.highlightCornerRadius;
    self.canvas.rectCornerRadius = self.rectCornerRadius;
    self.canvas.mosaicCellSize = self.mosaicStrength;
    self.canvas.magnifierRadius = self.magnifierSize;
    self.canvas.magnifierZoom = self.magnifierZoom;
    self.canvas.magnifierCircle = self.magnifierCircle;
}

- (void)applyPillStyleToButton:(UIButton *)button title:(NSString *)title primary:(BOOL)primary {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.title = title;
    UIImage *pillIcon = STEditorResolvedIcon(primary ? @"mkSave" : @"mkCancel", 15.0);
    if (pillIcon) { style.image = pillIcon; style.imagePadding = 4; }
    style.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
    style.imagePlacement = NSDirectionalRectEdgeLeading;
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.baseForegroundColor = primary ? UIColor.whiteColor : UIColor.systemRedColor;
    style.baseBackgroundColor = primary ? UIColor.systemBlueColor
                                        : UIColor.secondarySystemBackgroundColor;
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        return d;
    };
    button.configuration = style;
    button.titleLabel.numberOfLines = 1;
    button.titleLabel.lineBreakMode = NSLineBreakByClipping;
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.8;
}
- (UIButton *)pillButton:(NSString *)title primary:(BOOL)primary {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [self applyPillStyleToButton:button title:title primary:primary];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // 系统原生背景：纯语义色底（无照片虚化层/毛玻璃，省 GPU），
    // 深浅模式自动切换；冻结/选区/全图编辑共用同一原生底。
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.clipsToBounds = YES;

    // Clipped stage that hosts the zoomable/pan-able image + canvas.
    self.stageClip = [[UIView alloc] initWithFrame:CGRectZero];
    self.stageClip.backgroundColor = UIColor.clearColor;
    self.stageClip.clipsToBounds = YES;
    [self.view addSubview:self.stageClip];
    self.stageView = [[UIView alloc] initWithFrame:CGRectZero];
    self.stageView.backgroundColor = UIColor.clearColor;
    [self.stageClip addSubview:self.stageView];

    self.imageView = [[STZoomImageView alloc] initWithImage:self.baseImage];
    self.imageView.contentMode = UIViewContentModeScaleToFill;
    self.imageView.backgroundColor = UIColor.clearColor;
    self.imageView.layer.cornerRadius = 0;
    self.imageView.layer.cornerCurve = kCACornerCurveContinuous;
    self.imageView.layer.shadowColor = UIColor.blackColor.CGColor;
    self.imageView.layer.shadowOpacity = 0.22;
    self.imageView.layer.shadowRadius = 18;
    self.imageView.layer.shadowOffset = CGSizeMake(0, 7);
    self.imageView.clipsToBounds = NO;
    self.imageView.layer.borderWidth = 0;
    self.imageView.layer.borderColor = UIColor.separatorColor.CGColor;
    [self.stageView addSubview:self.imageView];

    // 面纱叠图层先入舞台、画布后入：底图→面纱→标注/手柄。
    self.veilView = [[STHighlightVeilView alloc] initWithFrame:CGRectZero];
    [self.stageView addSubview:self.veilView];
    self.canvas = [[STCanvasView alloc] initWithFrame:CGRectZero];
    self.canvas.delegate = self;
    self.canvas.sampler = self.sampler;
    self.canvas.baseImage = self.baseImage;
    self.canvas.layer.cornerRadius = 0;
    self.canvas.clipsToBounds = YES;
    self.canvas.veilView = self.veilView;
    self.veilView.canvas = self.canvas;
    self.veilView.imageViewToHide = self.imageView;
    self.veilView.baseImage = self.baseImage;
    self.veilView.shellImage = self.framedShellImage; // 恢复快照先于建视图时也不丢
    self.veilView.quadNormalized = self.frameQuadNormalized;
    self.veilView.contentRect = self.frameContentRect;
    self.canvas.frameQuadNormalized = self.frameQuadNormalized;
    self.canvas.frameContentRect = self.frameContentRect;
    [self.veilView setNeedsDisplay]; // 首帧面纱（setter 不再整层失效）
    [self.stageView addSubview:self.canvas];
    self.zoomBadge = [[UILabel alloc] init];
    self.zoomBadge.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightBold];
    self.zoomBadge.textColor = UIColor.labelColor;
    self.zoomBadge.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.zoomBadge.textAlignment = NSTextAlignmentCenter;
    self.zoomBadge.layer.cornerRadius = 11;
    self.zoomBadge.clipsToBounds = YES;
    self.zoomBadge.hidden = YES;
    self.zoomBadge.userInteractionEnabled = NO;
    [self.stageClip addSubview:self.zoomBadge];

    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(handlePinch:)];
    pinch.delegate = self;
    [self.stageClip addGestureRecognizer:pinch];
    UIPanGestureRecognizer *twoFingerPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleTwoFingerPan:)];
    twoFingerPan.minimumNumberOfTouches = 2;
    twoFingerPan.maximumNumberOfTouches = 2;
    twoFingerPan.delegate = self;
    [self.stageClip addGestureRecognizer:twoFingerPan];
    // 移动工具：单指 360 度自由拖动画布（上下左右任意方向），仅移动
    // 模式启用（refreshBusyState 按当前工具开关），其他工具不抢触摸。
    self.movePanGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleMovePan:)];
    self.movePanGesture.minimumNumberOfTouches = 1;
    self.movePanGesture.maximumNumberOfTouches = 1;
    // 立即响应严格跟手：不延迟触摸投递，识别后取消视图触摸防画布抢事件。
    self.movePanGesture.delaysTouchesBegan = NO;
    self.movePanGesture.delaysTouchesEnded = NO;
    self.movePanGesture.cancelsTouchesInView = YES;
    self.movePanGesture.delegate = self;
    self.movePanGesture.enabled = NO;
    [self.stageClip addGestureRecognizer:self.movePanGesture];

    // Compact merged dock: style row on top, tools row below.
    // 系统原生次级背景（无毛玻璃模糊），深浅模式自动切换。
    self.toolBar = [[UIView alloc] initWithFrame:CGRectZero];
    self.toolBar.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.toolBar.layer.cornerRadius = 26;
    self.toolBar.layer.cornerCurve = kCACornerCurveContinuous;
    self.toolBar.layer.borderWidth = 0; // 无背景边框线
    self.toolBar.clipsToBounds = YES;
    self.toolBar.layer.shadowColor = UIColor.blackColor.CGColor;
    self.toolBar.layer.shadowOpacity = 0.16;
    self.toolBar.layer.shadowRadius = 18;
    self.toolBar.layer.shadowOffset = CGSizeMake(0, 8);
    [self.view addSubview:self.toolBar];

    self.stylePanel = [[UIView alloc] initWithFrame:CGRectZero];
    self.stylePanel.backgroundColor = UIColor.clearColor;
    [self.toolBar addSubview:self.stylePanel];

    self.toolScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    self.toolScroll.showsHorizontalScrollIndicator = NO;
    self.toolScroll.alwaysBounceHorizontal = YES;
    [self.toolBar addSubview:self.toolScroll];

    NSArray<NSArray<NSString *> *> *items = [self toolItems];
    for (NSUInteger i = 0; i < items.count; i++) {
        STToolButton *button = [STToolButton buttonWithType:UIButtonTypeCustom];
        button.tag = [items[i][2] integerValue];
        button.accessibilityLabel = items[i][0];
        [button addTarget:self action:@selector(toolButtonPressed:) forControlEvents:UIControlEventTouchUpInside];
        if (button.tag == STToolMagnifier) {
            // 长按放大镜切换圆形/方形（同套壳键自计时，挂手势
            // 与按钮触摸跟踪冲突真机没效果）；单点只切工具。
            [button addTarget:self action:@selector(magnifierButtonTouchDown)
             forControlEvents:UIControlEventTouchDown];
            [button addTarget:self action:@selector(magnifierButtonTouchEnded)
             forControlEvents:UIControlEventTouchUpOutside |
                              UIControlEventTouchCancel |
                              UIControlEventTouchDragExit];
        }
        [self.toolScroll addSubview:button];
        [self.toolButtons addObject:button];
    }

    self.cancelButton = [self pillButton:@"取消" primary:NO];
    [self.cancelButton addTarget:self action:@selector(cancelPressed) forControlEvents:UIControlEventTouchUpInside];
    self.saveButton = [self pillButton:@"保存" primary:YES];
    [self.saveButton addTarget:self action:@selector(savePressed) forControlEvents:UIControlEventTouchUpInside];
    self.frameButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.frameButton addTarget:self action:@selector(framePressed) forControlEvents:UIControlEventTouchUpInside];
    // 长按套壳切换素材：两排文件夹（套壳素材/长截图套壳素材）点进
    // 选素材；点按仍是套壳/取消套壳。#433 挂在 UIButton 上的
    // UILongPressGestureRecognizer 真机长按没效果（疑与按钮自身
    // 触摸跟踪冲突、且松手点按无抑制），改走 UIControl 事件自计时：
    // TouchDown 起 0.45 秒表，滑出/松手/取消停表，到时弹选择页
    // 并置标记吞掉随后松手的 TouchUpInside，不误触发套壳/取消。
    [self.frameButton addTarget:self action:@selector(frameButtonTouchDown)
               forControlEvents:UIControlEventTouchDown];
    [self.frameButton addTarget:self action:@selector(frameButtonTouchEnded)
               forControlEvents:UIControlEventTouchUpOutside |
                                UIControlEventTouchCancel |
                                UIControlEventTouchDragExit];
    [self.view addSubview:self.cancelButton];
    [self.view addSubview:self.frameButton];
    [self.view addSubview:self.saveButton];
    for (UIButton *button in @[self.cancelButton, self.frameButton, self.saveButton]) {
        button.layer.shadowColor = UIColor.blackColor.CGColor;
        button.layer.shadowOpacity = 0.10;
        button.layer.shadowRadius = 8;
        button.layer.shadowOffset = CGSizeMake(0, 3);
    }

    // 裁切控制条（默认隐藏，点工具栏「裁切」后显示）：上排比例，下排 取消 / 尺寸 / 完成。
    self.cropBar = [[UIView alloc] initWithFrame:CGRectZero];
    self.cropBar.backgroundColor = self.toolBar.backgroundColor;
    self.cropBar.layer.cornerRadius = 26;
    self.cropBar.layer.cornerCurve = kCACornerCurveContinuous;
    self.cropBar.layer.borderWidth = 0;
    self.cropBar.clipsToBounds = YES;
    self.cropBar.layer.shadowColor = UIColor.blackColor.CGColor;
    self.cropBar.layer.shadowOpacity = 0.16;
    self.cropBar.layer.shadowRadius = 18;
    self.cropBar.layer.shadowOffset = CGSizeMake(0, 8);
    self.cropBar.hidden = YES;
    self.cropRatioScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    self.cropRatioScroll.showsHorizontalScrollIndicator = NO;
    self.cropRatioScroll.alwaysBounceHorizontal = YES;
    [self.cropBar addSubview:self.cropRatioScroll];
    self.cropRatioRatios = @[@0.0, @1.0, @(4.0 / 3.0), @(3.0 / 4.0), @(16.0 / 9.0), @(9.0 / 16.0)];
    NSArray<NSString *> *ratioTitles = @[@"自由", @"1:1", @"4:3", @"3:4", @"16:9", @"9:16"];
    self.cropRatioButtons = [NSMutableArray array];
    for (NSUInteger i = 0; i < ratioTitles.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = (NSInteger)i;
        button.layer.cornerRadius = 15.0;
        button.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        [button setTitle:ratioTitles[i] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(cropRatioPressed:) forControlEvents:UIControlEventTouchUpInside];
        [self.cropRatioScroll addSubview:button];
        [self.cropRatioButtons addObject:button];
    }
    self.cropCancelButton = [self pillButton:@"取消" primary:NO];
    [self.cropCancelButton addTarget:self action:@selector(cropCancelPressed) forControlEvents:UIControlEventTouchUpInside];
    self.cropApplyButton = [self pillButton:@"完成" primary:YES];
    [self.cropApplyButton addTarget:self action:@selector(cropApplyPressed) forControlEvents:UIControlEventTouchUpInside];
    self.cropSizeLabel = [[UILabel alloc] init];
    self.cropSizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.cropSizeLabel.textColor = UIColor.secondaryLabelColor;
    self.cropSizeLabel.textAlignment = NSTextAlignmentCenter;
    self.cropSizeLabel.adjustsFontSizeToFitWidth = YES;
    self.cropSizeLabel.minimumScaleFactor = 0.7;
    [self.cropBar addSubview:self.cropCancelButton];
    [self.cropBar addSubview:self.cropApplyButton];
    [self.cropBar addSubview:self.cropSizeLabel];
    [self.view addSubview:self.cropBar];

    // 全图/冻结编辑同样用系统原生背景卡片，工具按键在任意画面上都清晰。

    [self applyCanvasStyle];
    [self rebuildStylePanel];
    [self refreshToolButtons];
    [self refreshFrameButton];
    [self applyEditorAppearance];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat safeTop = self.view.safeAreaInsets.top;
    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat topY = safeTop + 2;
    CGFloat topH = 36;
    self.cancelButton.frame = CGRectMake(10, topY, 78, topH);
    self.saveButton.frame = CGRectMake(bounds.size.width - 10 - 78, topY, 78, topH);
    CGFloat frameW = 92;
    self.frameButton.frame = CGRectMake((bounds.size.width - frameW) / 2.0, topY, frameW, topH);

    // 工具栏高 96pt：样式行 34pt + 工具行 61pt（正方形背景块 32/42 + 块下文字）。
    CGFloat toolH = 96;
    CGFloat toolW = MIN(bounds.size.width - 12, 392);
    CGFloat toolY = bounds.size.height - safeBottom - 4 - toolH;
    self.toolBar.frame = CGRectMake((bounds.size.width - toolW) / 2.0, toolY, toolW, toolH);
    CGFloat styleH = 34;
    self.stylePanel.frame = CGRectMake(0, 0, toolW, styleH);
    CGFloat toolsTop = styleH - 1;
    CGFloat toolsH = toolH - toolsTop - 2;
    // 滚动区铺满工具栏全宽：裁切只发生在工具栏圆角边缘，工具滑到背景
    // 边缘才被割，不在内缩的滚动区边界提前被切。首尾留白在槽位布局里留。
    self.toolScroll.frame = CGRectMake(0, toolsTop, toolW, toolsH);
    // 槽位 frame 由选中态决定（选中加宽挤开邻居、间隙恒定）；目标未变时
    // apply 内部直接返回，不打断正在跑的站起弹簧；尺寸真变了才瞬间重排。
    [self applyToolButtonLayoutAnimated:NO];

    BOOL freeze = self.freezeMode;
    // 全图编辑也避让顶部按键与底部工具栏，图片不压住按键。
    CGFloat imageTop = topY + topH + 6;
    CGFloat imageBottom = CGRectGetMinY(self.toolBar.frame) - 8;
    CGFloat clipH = MAX(0.0, imageBottom - imageTop);
    self.stageClip.frame = CGRectMake(0, imageTop, bounds.size.width, clipH);
    CGFloat availW = bounds.size.width - 12;
    CGFloat availH = clipH;
    CGSize img = self.baseImage.size;
    if (img.width > 0 && img.height > 0 && availW > 0 && availH > 0) {
        if (!CGSizeEqualToSize(self.lastImageSize, img)) {
            self.lastImageSize = img;
            self.zoomScale = 1.0;
            self.zoomOffset = CGPointZero;
        }
        CGFloat scale = MIN(availW / img.width, availH / img.height);
        CGFloat dw = MAX(1.0, img.width * scale), dh = MAX(1.0, img.height * scale);
        self.stageView.transform = CGAffineTransformIdentity;
        self.stageView.bounds = CGRectMake(0, 0, bounds.size.width, clipH);
        self.stageView.center = CGPointMake(CGRectGetMidX(self.stageClip.bounds), CGRectGetMidY(self.stageClip.bounds));
        if (self.imageView.image != self.baseImage) self.imageView.image = self.baseImage; // 布局频繁触发，同图不重设防图层失效
        // 底图/画布带 zoom transform 时绝不能写 frame：UIKit 按
        // transform 反算 bounds，8x 下 bounds 被缩成 1/8，zoomScale
        // 没变画面却瞬间回 1x（切工具 rebuildStylePanel 调
        // setNeedsLayout 触发本布局，就是主人报的切工具缩回全图；
        // 删 resetZoom 治不了这个）。只写 bounds，center/transform
        // 由 applyZoomTransform 同步，任何布局（切工具/滑杆面板/
        // 取色/键盘/外观）都不动缩放。
        if (!CGSizeEqualToSize(self.imageView.bounds.size, CGSizeMake(dw, dh)))
            self.imageView.bounds = CGRectMake(0, 0, dw, dh);
        self.imageView.layer.cornerRadius = 0.0; // 不圆角切角，与复制/保存一致
        self.imageView.layer.shadowOpacity = freeze ? 0.0 : 0.22;
        self.veilView.baseShadowOpacity = freeze ? 0.0 : 0.22;
        if (self.imageView.hidden) // 面纱接管底图时阴影挂面纱层
            self.veilView.layer.shadowOpacity = freeze ? 0.0f : 0.22f;
        self.imageView.layer.masksToBounds = YES;
        if (!CGSizeEqualToSize(self.canvas.bounds.size, CGSizeMake(dw, dh)))
            self.canvas.bounds = CGRectMake(0, 0, dw, dh);
        if (!CGSizeEqualToSize(self.veilView.bounds.size, CGSizeMake(dw, dh)))
            self.veilView.bounds = CGRectMake(0, 0, dw, dh);
        self.canvas.layer.cornerRadius = 0.0;
        [self clampZoomOffset];
        [self applyZoomTransform];
    }

    [self.view bringSubviewToFront:self.toolBar];
    [self.view bringSubviewToFront:self.cancelButton];
    [self.view bringSubviewToFront:self.frameButton];
    [self.view bringSubviewToFront:self.saveButton];
    // 裁切条与普通工具栏同位。裁切框挂在舞台内与底图同 transform，
    // 位置/尺寸由 applyZoomTransform 同步（上面布局里已调用），
    // 这里不再按视图坐标摆框，否则捏合缩放会被布局打回原位。
    self.cropBar.frame = self.toolBar.frame;
    [self layoutCropBar];
    if (self.cropBar && !self.cropBar.hidden)
        [self.view bringSubviewToFront:self.cropBar];
}

#pragma mark zoom & pan

- (void)clampZoomOffset {
    // 裁切中不钳：框固定、图在框下移动，裁切区钳边已限定图能走多远；
    // 通用钳制（图必须盖满舞台）会截断平移，框被迫漂移且布局每轮
    // 把偏移钳回去，灰区与框内图对不齐。退出裁切时再钳回。
    if (self.cropping) return;
    CGSize sourceSize = self.imageView.bounds.size;
    CGSize scaled = CGSizeMake(sourceSize.width * self.zoomScale, sourceSize.height * self.zoomScale);
    CGSize clip = self.stageClip.bounds.size;
    CGFloat maxX = MAX(0.0, (scaled.width - clip.width) / 2.0);
    CGFloat maxY = MAX(0.0, (scaled.height - clip.height) / 2.0);
    self.zoomOffset = CGPointMake(MIN(MAX(self.zoomOffset.x, -maxX), maxX),
                                  MIN(MAX(self.zoomOffset.y, -maxY), maxY));
}

- (void)applyZoomTransform {
    CGPoint clipCenter = CGPointMake(CGRectGetMidX(self.stageClip.bounds), CGRectGetMidY(self.stageClip.bounds));
    self.stageView.center = clipCenter;
    self.stageView.transform = CGAffineTransformIdentity;
    self.imageView.center = CGPointMake(CGRectGetMidX(self.stageView.bounds)+self.zoomOffset.x,
                                        CGRectGetMidY(self.stageView.bounds)+self.zoomOffset.y);
    self.imageView.transform = CGAffineTransformMakeScale(self.zoomScale,self.zoomScale);
    self.canvas.center = self.imageView.center;
    self.canvas.transform = CGAffineTransformMakeScale(self.zoomScale,self.zoomScale);
    // 面纱叠图与画布同位同缩放：固定灰度贴着底图走 transform，
    // 缩放/平移不重绘面纱。
    self.veilView.center = self.imageView.center;
    self.veilView.transform = self.canvas.transform;
    // 裁切框与底图/画布完全同位同缩放：捏合放大、双指平移时框跟图走，
    // 归一化裁切范围不变；布局改了图片显示尺寸时按归一化范围等比恢复。
    if (self.cropOverlay) {
        CGSize imageSize = self.imageView.bounds.size;
        if (imageSize.width > 0 && imageSize.height > 0 &&
            !CGSizeEqualToSize(self.cropOverlay.bounds.size, imageSize)) {
            CGRect norm = [self.cropOverlay normalizedCropRect];
            self.cropOverlay.bounds = CGRectMake(0, 0, imageSize.width, imageSize.height);
            self.cropOverlay.cropRect = CGRectMake(norm.origin.x * imageSize.width,
                                                   norm.origin.y * imageSize.height,
                                                   norm.size.width * imageSize.width,
                                                   norm.size.height * imageSize.height);
        }
        self.cropOverlay.center = self.imageView.center;
        self.cropOverlay.transform = self.imageView.transform;
        [self.cropOverlay updateDisplayZoomScale:self.zoomScale force:!self.pinchZoomActive && !self.zoomAnimationActive];
    }
    // 缩放本身不重绘画布：面纱/标注内容不变，transform 缩放现成
    // backing。旧版倍率一变就整画布 setNeedsDisplay，选中高亮时
    // 面纱每帧整图重填+挖洞，就是捏合缩放卡的原因。只按需失效
    // 手柄区（捏合中偏差 25% 内不画，松手精确恢复）。
    [self.canvas updateDisplayZoomScale:self.zoomScale
                    forceHandleRedraw:!self.pinchZoomActive && !self.zoomAnimationActive];
    // 标注矢量重绘清晰度：画布 backing 按屏幕倍率×缩放倍率栅格化，
    // 放大时箭头/方框/文字不被 transform 拉糊。倍率量化到 0.5 档，
    // 且捏合中不升级：跨档要重分配整块 backing 并整图重绘（含
    // 面纱），捏合中跨档就是一下卡顿；松手在 handlePinch 结束时
    // 再走一遍本方法补升级，捏合中短暂按旧倍率拉伸。backing
    // 长边封顶 6144 防内存爆。
    if (!self.pinchZoomActive && !self.zoomAnimationActive) {
        CGFloat screenScale = UIScreen.mainScreen.scale;
        CGFloat quantizedZoom = ceil(self.zoomScale * 2.0) / 2.0;
        CGFloat desired = screenScale * quantizedZoom;
        CGFloat longest = MAX(self.canvas.bounds.size.width,
                              self.canvas.bounds.size.height);
        if (longest > 1.0) desired = MIN(desired, 6144.0 / longest);
        desired = MAX(screenScale, desired);
        // 只升不降：缩小后保留高倍backing（已封顶），避免降档整幅重绘
        if (desired > self.canvas.contentScaleFactor + 0.01) {
            self.canvas.contentScaleFactor = desired;
            [self.canvas setNeedsDisplay];
        }
        // 面纱洞边同档升级，放大后洞边不被 transform 拉糊；
        // 只在松手补升级（捏合中本块不走），且有面纱才重绘。
        if (desired > self.veilView.contentScaleFactor + 0.01) {
            self.veilView.contentScaleFactor = desired;
            if (self.veilView.showingVeil)
                [self.veilView setNeedsDisplay];
        }
        if (fabs(self.imageView.contentScaleFactor - desired) > 0.01)
            self.imageView.contentScaleFactor = desired;
        // 裁切框线同理：放大时黑白双线不被 transform 拉糊/变淡。
        if (self.cropOverlay &&
            desired > self.cropOverlay.contentScaleFactor + 0.01) {
            self.cropOverlay.contentScaleFactor = desired;
            [self.cropOverlay setNeedsDisplay];
        }
    }
    BOOL zoomed = self.zoomScale > 1.02 || self.zoomScale < 0.98;
    if (self.zoomBadge.hidden == zoomed) self.zoomBadge.hidden = !zoomed;
    if (zoomed) {
        // 平移/惯性每帧进本方法：倍率文字没变不重测不重排
        NSString *badgeText = self.zoomScale < 0.995
            ? [NSString stringWithFormat:@"%.2f×", self.zoomScale]
            : [NSString stringWithFormat:@"%.1f×", self.zoomScale];
        if (![self.zoomBadge.text isEqualToString:badgeText]) {
            self.zoomBadge.text = badgeText;
            CGSize textSize = [badgeText sizeWithAttributes:@{NSFontAttributeName: self.zoomBadge.font}];
            CGFloat width = MAX(44.0, textSize.width + 16.0);
            self.zoomBadge.frame = CGRectMake(CGRectGetMaxX(self.stageClip.bounds) - width - 10.0, 10.0, width, 22.0);
        }
    }
}

- (void)resetZoomAnimated:(BOOL)animated {
    [self stopMoveInertia];
    if (animated) {
        self.zoomAnimationActive = YES;
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4
                            options:UIViewAnimationOptionAllowUserInteraction animations:^{
            self.zoomScale = 1.0;
            self.zoomOffset = CGPointZero;
            [self applyZoomTransform];
        } completion:^(BOOL finished) {
            weakSelf.zoomAnimationActive = NO;
            [weakSelf applyZoomTransform]; // 动画结束才升级 backing 重绘一次
        }];
    } else {
        self.zoomScale = 1.0;
        self.zoomOffset = CGPointZero;
        [self applyZoomTransform];
    }
}

- (void)handlePinch:(UIPinchGestureRecognizer *)gesture {
    if ([self editorBusy]) {
        // 忙碌中锁定画布：捏合改字号/缩放都不进；但结束态要清
        // pinchZoomActive，否则 backing 倍率升级被永久延后。
        if (gesture.state == UIGestureRecognizerStateEnded ||
            gesture.state == UIGestureRecognizerStateCancelled ||
            gesture.state == UIGestureRecognizerStateFailed)
            self.pinchZoomActive = NO;
        return;
    }
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self stopMoveInertia]; // 捏合接管立即停惯性
        if (self.cropping) self.cropOverlay.adjusting = YES;
        self.pinchTextAnnotation = nil;
        // 捏合落在选中文字上 = 缩放字号（滑杆实时跟随）；否则缩放图片。
        STEditorAnnotation *selected = [self.canvas selectedAnnotation];
        if (!self.cropping && selected && selected.kind == STAnnotationKindText) {
            CGPoint p = [gesture locationInView:self.canvas];
            CGFloat inset = 28.0 / STEditorClampedZoom(self.zoomScale);
            CGRect r = CGRectInset([self.canvas canvasRectForTextAnnotation:selected], -inset, -inset);
            if (!CGRectIsEmpty(r) && CGRectContainsPoint(r, p)) {
                CGFloat minSide = MAX(1.0, MIN(self.canvas.bounds.size.width,
                                               self.canvas.bounds.size.height));
                self.pinchTextAnnotation = selected;
                self.pinchStartFont = MAX(10.0, selected.lineWidth * minSide);
                [self pushUndoState];
                return;
            }
        }
        self.pinchStartScale = self.zoomScale;
        self.pinchZoomActive = YES;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        if (self.pinchTextAnnotation) {
            CGRect oldTextRect = [self.canvas dirtyRectForAnnotation:self.pinchTextAnnotation];
            CGFloat minSide = MAX(1.0, MIN(self.canvas.bounds.size.width,
                                           self.canvas.bounds.size.height));
            CGFloat maxFont = STEditorBaseFontSize(STToolText) * 10.0;
            CGFloat newFont = MAX(10.0,
                                  MIN(maxFont, self.pinchStartFont * gesture.scale));
            self.pinchTextAnnotation.lineWidth = newFont / minSide;
            self.pinchTextAnnotation.thicknessScale =
                newFont / MAX(1.0, STEditorBaseFontSize(STToolText));
            [self canvas:self.canvas didLiveEditAnnotation:self.pinchTextAnnotation];
            [self.canvas invalidateRect:CGRectUnion(oldTextRect,
                [self.canvas dirtyRectForAnnotation:self.pinchTextAnnotation])];
            return;
        }
        CGFloat rawScale = self.pinchStartScale * gesture.scale;
        // 裁切中捏合下限 1.0（苹果相册式：图已 fit 时再缩没有意义，
        // 裁切区也扩不过全图）；普通编辑可缩小到 fit 的 1/6 查看。
        CGFloat minScale = self.cropping ? 1.0 : 1.0 / 6.0;
        CGFloat newScale = isfinite(rawScale) ? MAX(minScale, MIN(8.0, rawScale)) : self.zoomScale;
        CGFloat oldScale = MAX(0.001, self.zoomScale);
        CGPoint focal = [gesture locationInView:self.stageClip];
        CGPoint clipCenter = CGPointMake(CGRectGetMidX(self.stageClip.bounds), CGRectGetMidY(self.stageClip.bounds));
        CGFloat fx = focal.x - clipCenter.x, fy = focal.y - clipCenter.y;
        CGFloat ratio = newScale / oldScale;
        self.zoomOffset = CGPointMake(fx - (fx - self.zoomOffset.x) * ratio,
                                      fy - (fy - self.zoomOffset.y) * ratio);
        self.zoomScale = newScale;
        if (self.cropping && self.cropOverlay && fabs(ratio - 1.0) > 0.0001) {
            // 苹果相册式裁切：放大图片就裁那么大。框的屏幕尺寸保持
            // 不变，裁切区在图上按捏合倍率反比缩放、锚定捏合中心；
            // 缩小则裁切区反向扩大（钳到全图为止）。
            STCropOverlayView *overlay = self.cropOverlay;
            CGPoint anchor = [gesture locationInView:overlay];
            CGRect c = overlay.cropRect;
            CGFloat nw = c.size.width / ratio, nh = c.size.height / ratio;
            CGFloat nx = anchor.x - (anchor.x - c.origin.x) / ratio;
            CGFloat ny = anchor.y - (anchor.y - c.origin.y) / ratio;
            overlay.cropRect = CGRectMake(nx, ny, nw, nh); // setter 内钳边/最小边
            [self updateCropSizeLabel];
        }
        [self clampZoomOffset];
        [self applyZoomTransform];
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        self.pinchTextAnnotation = nil;
        if (self.cropping) self.cropOverlay.adjusting = NO;
        if (self.pinchZoomActive) {
            self.pinchZoomActive = NO;
            // 松手补齐捏合中延后的：backing 倍率升级到当前缩放档
            // （标注/面纱边缘恢复锐利）+ 手柄精确恢复屏幕尺寸。
            [self applyZoomTransform];
        }
    }
}

// 移动工具单指拖动：任意方向（360 度）平移画布，位移直接叠加到
// zoomOffset，边缘钳制与双指拖动共用 clampZoomOffset（内容小于舞台时
// 居中不漂移，放大后可上下左右滑到边缘为止）。
- (void)moveInertiaTick:(CADisplayLink *)link {
    if ([self editorBusy] || self.cropping || self.currentTool != STToolMove) {
        [self stopMoveInertia];
        return;
    }
    CFTimeInterval now = link.timestamp;
    CFTimeInterval dt = self.moveInertiaLastTime > 0 ? now - self.moveInertiaLastTime : 1.0 / 60.0;
    self.moveInertiaLastTime = now;
    dt = MIN(MAX(dt, 0.001), 0.05);
    CGPoint before = self.zoomOffset;
    self.zoomOffset = CGPointMake(self.zoomOffset.x + self.moveInertiaVelocity.x * dt,
                                  self.zoomOffset.y + self.moveInertiaVelocity.y * dt);
    [self clampZoomOffset];
    // 碰边停：被钳制的轴速度清零，另一轴继续滑（贴边滑动不卡死）。
    if (fabs(self.zoomOffset.x - before.x) < fabs(self.moveInertiaVelocity.x * dt) - 0.01)
        self.moveInertiaVelocity = CGPointMake(0, self.moveInertiaVelocity.y);
    if (fabs(self.zoomOffset.y - before.y) < fabs(self.moveInertiaVelocity.y * dt) - 0.01)
        self.moveInertiaVelocity = CGPointMake(self.moveInertiaVelocity.x, 0);
    // 指数衰减：每 1/60s 乘 0.92（约 UIScrollView normal 减速手感），
    // 按真实 dt 换算，60/120Hz 屏幕衰减速度一致。
    CGFloat decay = pow(0.92, dt * 60.0);
    self.moveInertiaVelocity = CGPointMake(self.moveInertiaVelocity.x * decay,
                                           self.moveInertiaVelocity.y * decay);
    [self applyZoomTransform];
    if (hypot(self.moveInertiaVelocity.x, self.moveInertiaVelocity.y) < 20.0)
        [self stopMoveInertia];
}

- (void)handleMovePan:(UIPanGestureRecognizer *)gesture {
    if ([self editorBusy] || self.cropping || self.currentTool != STToolMove) {
        [self stopMoveInertia];
        return;
    }
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self stopMoveInertia]; // 新拖动接管，旧惯性立即停
    }
    if (gesture.numberOfTouches > 1) {
        [gesture setTranslation:CGPointZero inView:self.stageClip];
        return; // 第二指落下交给捏合/双指拖动，不跳位
    }
    // 严格 1:1 跟手：增量位移直接叠加，无方向锁定、无平滑滞后。
    CGPoint translation = [gesture translationInView:self.stageClip];
    self.zoomOffset = CGPointMake(self.zoomOffset.x + translation.x,
                                  self.zoomOffset.y + translation.y);
    [gesture setTranslation:CGPointZero inView:self.stageClip];
    [self clampZoomOffset];
    [self applyZoomTransform];
    if (gesture.state == UIGestureRecognizerStateEnded) {
        CGPoint velocity = [gesture velocityInView:self.stageClip];
        // 慢速松手不滑；快速甩动才惯性，速度封顶防飞出失控。
        if (hypot(velocity.x, velocity.y) > 80.0) {
            CGFloat cap = 3000.0;
            velocity.x = MIN(MAX(velocity.x, -cap), cap);
            velocity.y = MIN(MAX(velocity.y, -cap), cap);
            self.moveInertiaVelocity = velocity;
            self.moveInertiaLastTime = 0;
            [self.moveInertiaLink invalidate];
            self.moveInertiaLink = [CADisplayLink displayLinkWithTarget:self
                                                               selector:@selector(moveInertiaTick:)];
            [self.moveInertiaLink addToRunLoop:NSRunLoop.mainRunLoop
                                       forMode:NSRunLoopCommonModes];
        }
    } else if (gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        [self stopMoveInertia];
    }
}

- (void)handleTwoFingerPan:(UIPanGestureRecognizer *)gesture {
    // 裁切中双指平移图片（放大后看边角）；长图缩小查看时高度仍超舞台
    // 也要能平移，故裁切中不卡 zoom>1，边缘由 clampZoomOffset 钳制。
    if ([self editorBusy] || (!self.cropping && self.zoomScale <= 1.001)) return;
    if (gesture.state == UIGestureRecognizerStateBegan && self.cropping)
        self.cropOverlay.adjusting = YES;
    if ((gesture.state == UIGestureRecognizerStateEnded ||
         gesture.state == UIGestureRecognizerStateCancelled ||
         gesture.state == UIGestureRecognizerStateFailed) && self.cropping)
        self.cropOverlay.adjusting = NO;
    CGPoint translation = [gesture translationInView:self.stageClip];
    [gesture setTranslation:CGPointZero inView:self.stageClip];
    if (self.cropping && self.cropOverlay) {
        // 苹果相册式：框在屏幕上不动，图片在框下滑动。裁切区先按
        // 屏幕位移/缩放反向移动（钳边），底图只跟实际移动量走，
        // 贴边时图与框同步停，不出现框漂移。
        STCropOverlayView *overlay = self.cropOverlay;
        CGRect c = overlay.cropRect;
        CGFloat z = MAX(0.05, self.zoomScale);
        overlay.cropRect = CGRectMake(c.origin.x - translation.x / z,
                                      c.origin.y - translation.y / z,
                                      c.size.width, c.size.height);
        CGRect applied = overlay.cropRect;
        self.zoomOffset = CGPointMake(
            self.zoomOffset.x + (c.origin.x - applied.origin.x) * z,
            self.zoomOffset.y + (c.origin.y - applied.origin.y) * z);
        [self updateCropSizeLabel];
    } else {
        self.zoomOffset = CGPointMake(self.zoomOffset.x + translation.x, self.zoomOffset.y + translation.y);
    }
    [self clampZoomOffset];
    [self applyZoomTransform];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

#pragma mark toolbar UI

// 工具槽位 frame：槽位宽 = 该工具底砖边长 + 固定间隙 kSTToolTileGap，
// 底砖在槽位内水平居中，故任意相邻底砖间隙恒为 kSTToolTileGap（等距固定）。
// 选中底砖 32→42 放大 10pt、槽位同步加宽 10pt，左右邻居被挤开恰好放大
// 增量、间隙不变；总宽随选中增长 10pt，超出内宽由横向滚动容纳，内容放得
// 下时整排居中。槽位首尾相接平铺，邻居是真实让位不是被覆盖。
// 纵向：全部槽位占满工具行高 61pt，站起感只在按钮内的正方形背景块上
// （选中块底边齐平、向上长高），文字行整排对齐不动。
- (NSArray<NSValue *> *)toolButtonFrames {
    NSUInteger count = self.toolButtons.count;
    CGFloat innerW = self.toolScroll.bounds.size.width;
    CGFloat toolsH = self.toolScroll.bounds.size.height;
    if (!count || innerW <= 0.0 || toolsH <= 0.0) return @[];
    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:count];
    CGFloat totalW = 0.0;
    for (NSUInteger i = 0; i < count; i++) {
        NSInteger code = self.toolButtons[i].tag;
        BOOL selected = STToolIsSelectableTool((STTool)code) &&
                        code == (NSInteger)self.currentTool;
        CGFloat tile = selected ? kSTToolSelectedTileSize : kSTToolTileSize;
        CGFloat width = tile + kSTToolTileGap;
        [widths addObject:@(width)];
        totalW += width;
    }
    NSMutableArray<NSValue *> *frames = [NSMutableArray arrayWithCapacity:count];
    CGFloat x = MAX(18.0, (innerW - totalW) / 2.0); // 首尾留18pt，滑到头首/末工具完整露出不被圆角遮住
    for (NSUInteger i = 0; i < count; i++) {
        CGFloat width = widths[i].doubleValue;
        // 全部槽位同高占满工具行；toolsH 异常偏小时钳制不越界。
        CGFloat slotH = MIN(kSTToolSlotHeight, toolsH);
        [frames addObject:[NSValue valueWithCGRect:CGRectMake(x, toolsH - slotH, width, slotH)]];
        x += width;
    }
    return frames;
}

// 把槽位 frame 落到按钮上。animated 且已有旧布局、窗口在屏时用弹簧过渡：
// 全部按钮 frame 与按钮内图标/标题/背景几何在同一动画块内改到目标值，
// 同一弹簧曲线下槽位全程首尾相接、底砖间隙恒为固定值（过冲时选中更宽更高、
// 邻居被挤得更远，间隙仍不变）；
// 槽位宽度与背景块/图标同曲线过渡，文字 y 全程不动不跳。
// 目标 frame 与已落位相同直接返回，频繁的 refresh/layout 不打断动画。
- (void)applyToolButtonLayoutAnimated:(BOOL)animated {
    NSArray<NSValue *> *frames = [self toolButtonFrames];
    if (!frames.count || frames.count != self.toolButtons.count) return;
    if (self.appliedToolFrames.count == frames.count) {
        BOOL same = YES;
        for (NSUInteger i = 0; i < frames.count; i++) {
            if (!CGRectEqualToRect(frames[i].CGRectValue,
                                   self.appliedToolFrames[i].CGRectValue)) {
                same = NO;
                break;
            }
        }
        if (same) return;
    }
    BOOL canAnimate = animated && self.appliedToolFrames.count == frames.count &&
                      self.view.window != nil;
    self.appliedToolFrames = frames;
    self.toolScroll.contentSize =
        CGSizeMake(CGRectGetMaxX(frames.lastObject.CGRectValue) + 18.0,
                   self.toolScroll.bounds.size.height);
    void (^applyFrames)(void) = ^{
        for (NSUInteger i = 0; i < frames.count; i++) {
            UIButton *button = self.toolButtons[i];
            button.frame = frames[i].CGRectValue;
            if ([button isKindOfClass:STToolButton.class]) {
                [button setNeedsLayout];
                [button layoutIfNeeded]; // 背景块/图标放大站起与槽位同曲线过渡
            }
        }
    };
    if (canAnimate) {
        [UIView animateWithDuration:0.42 delay:0.0 usingSpringWithDamping:0.72
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionAllowUserInteraction |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:applyFrames completion:nil];
        // 窄屏内容可滚动时确保站起的选中槽位完整可见；内容放得下或已可见
        // 则不动滚动位置，避免选中首个工具时被内缩目标拽出回弹。
        if (self.toolScroll.contentSize.width > self.toolScroll.bounds.size.width + 0.5) {
            for (NSUInteger i = 0; i < self.toolButtons.count; i++) {
                NSInteger code = self.toolButtons[i].tag;
                if (STToolIsSelectableTool((STTool)code) && code == (NSInteger)self.currentTool) {
                    CGRect visible = CGRectMake(self.toolScroll.contentOffset.x, 0.0,
                                                self.toolScroll.bounds.size.width,
                                                self.toolScroll.bounds.size.height);
                    if (!CGRectContainsRect(visible, frames[i].CGRectValue))
                        [self.toolScroll scrollRectToVisible:CGRectInset(frames[i].CGRectValue, -2.0, 0.0)
                                                    animated:YES];
                    break;
                }
            }
        }
    } else {
        // 瞬间重排（首帧/旋转改尺寸）：先摘掉旧 frame 动画，否则旧弹簧会
        // 继续覆盖呈现值、结束时再跳到新值。transform 按压反馈不在此列。
        for (UIButton *button in self.toolButtons) {
            [button.layer removeAnimationForKey:@"position"];
            [button.layer removeAnimationForKey:@"bounds"];
            if ([button isKindOfClass:STToolButton.class]) {
                STToolButton *toolButton = (STToolButton *)button;
                [toolButton.iconView.layer removeAnimationForKey:@"position"];
                [toolButton.iconView.layer removeAnimationForKey:@"bounds"];
                [toolButton.captionLabel.layer removeAnimationForKey:@"position"];
                [toolButton.captionLabel.layer removeAnimationForKey:@"bounds"];
                [toolButton.selectionBackground.layer removeAnimationForKey:@"position"];
                [toolButton.selectionBackground.layer removeAnimationForKey:@"bounds"];
            }
        }
        applyFrames();
    }
}

- (void)refreshToolButtons {
    NSArray<NSArray<NSString *> *> *items = [self toolItems];
    for (NSUInteger i = 0; i < self.toolButtons.count && i < items.count; i++) {
        UIButton *button = self.toolButtons[i];
        STToolButton *toolButton = [button isKindOfClass:STToolButton.class] ? (STToolButton *)button : nil;
        NSInteger code = button.tag;
        BOOL selectable = STToolIsSelectableTool((STTool)code);
        BOOL selected = selectable && (code == (NSInteger)self.currentTool);
        BOOL enabled = ![self editorBusy];
        if (code == STToolUndo) enabled = enabled && self.undoStack.count > 0;
        else if (code == STToolRedo) enabled = enabled && self.redoStack.count > 0;
        // 选中图标按 29pt 渲染保证放大后清晰，未选中 22pt；切换时 frame 同步弹簧过渡。
        UIImage *icon = STEditorResolvedIcon(items[i][1],
                                         selected ? kSTToolSelectedIconSize : kSTToolIconSize)
                        ?: [UIImage systemImageNamed:@"circle"];
        if (toolButton) {
            [toolButton setIcon:icon title:items[i][0] color:STToolAccentColor(code) selected:selected enabled:enabled];
        } else {
            UIButtonConfiguration *style = [UIButtonConfiguration plainButtonConfiguration];
            style.image = icon;
            style.title = items[i][0];
            style.imagePlacement = NSDirectionalRectEdgeTop;
            style.baseForegroundColor = STToolAccentColor(code);
            button.configuration = style;
            button.backgroundColor = [STToolAccentColor(code) colorWithAlphaComponent:selected ? 0.34 : 0.16];
            button.enabled = enabled;
            button.alpha = enabled ? 1.0 : 0.32;
        }
    }
    // 选中变化时站起/让位弹簧过渡；选中未变的刷新（忙碌/撤销等）目标 frame
    // 相同，apply 内部直接返回，不重启动画。
    [self applyToolButtonLayoutAnimated:YES];
}

- (void)refreshFrameButton {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.image = STEditorResolvedIcon(self.framed ? @"editorCheck" : @"editorFrame", 15.0) ?: [UIImage systemImageNamed:self.framed ? @"checkmark" : @"iphone"];
    style.title = self.framingInFlight ? @"套壳中" : (self.savingInFlight ? @"保存中" : (self.framed ? @"已套壳" : @"套壳"));
    style.imagePadding = 4;
    style.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.baseForegroundColor = self.framed ? UIColor.whiteColor : UIColor.systemIndigoColor;
    style.baseBackgroundColor = self.framed ? UIColor.systemGreenColor
                                            : UIColor.secondarySystemBackgroundColor;
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        return d;
    };
    self.frameButton.configuration = style;
    self.frameButton.enabled = ![self editorBusy];
    self.frameButton.alpha = [self editorBusy] && !self.framingInFlight && !self.savingInFlight ? 0.45 : 1.0;
}

- (void)addStyleSliderKey:(NSString *)key label:(NSString *)label min:(CGFloat)min max:(CGFloat)max value:(CGFloat)value sliderWidth:(CGFloat)sliderWidth x:(CGFloat *)xPtr {
    CGFloat x = *xPtr;
    UIFont *labelFont = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    CGFloat labelWidth = ceil([label sizeWithAttributes:@{NSFontAttributeName: labelFont}].width);
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(x, 8, labelWidth, 20)];
    title.font = labelFont;
    title.textColor = UIColor.secondaryLabelColor;
    title.text = label;
    title.userInteractionEnabled = NO;
    [self.stylePanel addSubview:title];
    x += labelWidth + 4.0;
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(x, 1, sliderWidth, 34)];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    slider.minimumTrackTintColor = UIColor.systemBlueColor;
    slider.maximumTrackTintColor = UIColor.secondarySystemFillColor;
    slider.accessibilityIdentifier = key;
    slider.accessibilityLabel = label;
    [slider addTarget:self action:@selector(styleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [self.stylePanel addSubview:slider];
    self.styleSliders[key] = slider;
    x += sliderWidth + 2.0;
    UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(x, 8, 30, 20)];
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightBold];
    valueLabel.textColor = UIColor.labelColor;
    valueLabel.textAlignment = NSTextAlignmentLeft;
    valueLabel.userInteractionEnabled = NO;
    [self.stylePanel addSubview:valueLabel];
    self.styleValueLabels[key] = valueLabel;
    x += 30.0;
    *xPtr = x;
}

- (void)rebuildStylePanel {
    for (UIView *view in [self.stylePanel.subviews copy]) [view removeFromSuperview];
    [self.styleSliders removeAllObjects];
    [self.styleValueLabels removeAllObjects];
    self.sequenceButton = nil;
    self.colorButton = nil;
    if (!STToolIsStyleTool(self.currentTool)) {
        self.stylePanel.hidden = YES;
        return;
    }
    self.stylePanel.hidden = NO;
    NSInteger toolIndex = (NSInteger)self.currentTool;
    BOOL usesColor = (self.currentTool == STToolArrow || self.currentTool == STToolDoodle ||
                      self.currentTool == STToolRectangle || self.currentTool == STToolText ||
                      self.currentTool == STToolMagnifier);
    NSArray<NSString *> *keys = @[];
    NSArray<NSString *> *titles = @[];
    NSArray<NSNumber *> *mins = @[@0], *maxs = @[@1], *vals = @[@1];
    if (self.currentTool == STToolRectangle) {
        keys = @[@"thickness", @"rectRadius"];
        titles = @[@"粗细", @"圆角"];
        mins = @[@0.5, @0.0];
        maxs = @[@6.0, @36.0];
        vals = @[@(_thicknessValues[toolIndex]), @(self.rectCornerRadius)];
    } else if (self.currentTool == STToolArrow || self.currentTool == STToolDoodle) {
        keys = @[@"thickness"];
        titles = @[@"粗细"];
        // 箭头粗细上限 3 倍，涂鸦保持 2 倍。
        mins = @[@0.5];
        maxs = @[@(self.currentTool == STToolArrow ? 3.0 : 2.0)];
        vals = @[@(_thicknessValues[toolIndex])];
    } else if (self.currentTool == STToolText) {
        keys = @[@"font"];
        titles = @[@"字号"];
        mins = @[@0.5]; maxs = @[@10.0]; vals = @[@(_thicknessValues[STToolText])];
    } else if (self.currentTool == STToolHighlight) {
        keys = @[@"hlDepth", @"hlRadius"];
        titles = @[@"深浅", @"圆角"];
        mins = @[@0.15, @0.0]; maxs = @[@0.85, @36.0];
        vals = @[@(self.highlightStrength), @(self.highlightCornerRadius)];
    } else if (self.currentTool == STToolMosaic) {
        keys = @[@"mosaic"];
        titles = @[@"颗粒"];
        mins = @[@6.0]; maxs = @[@32.0]; vals = @[@(self.mosaicStrength)];
    } else if (self.currentTool == STToolMagnifier) {
        keys = @[@"magSize", @"magZoom"];
        titles = @[@"A区", @"倍数"];
        mins = @[@40.0, @1.2]; maxs = @[@220.0, @4.0];
        vals = @[@(self.magnifierSize), @(self.magnifierZoom)];
    }

    CGFloat screenWidth = MAX(self.view.bounds.size.width, UIScreen.mainScreen.bounds.size.width);
    CGFloat dockW = MIN(screenWidth - 12.0, 392.0);
    CGFloat avail = dockW - 24.0;
    if (usesColor) avail -= 32.0;
    if (self.currentTool == STToolArrow) avail -= 34.0;
    UIFont *measureFont = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    CGFloat overhead = 0.0;
    for (NSString *title in titles) {
        overhead += ceil([title sizeWithAttributes:@{NSFontAttributeName: measureFont}].width) + 4.0 + 2.0 + 30.0;
    }
    if (titles.count > 1) overhead += 8.0 * (titles.count - 1);
    CGFloat sliderWidth = titles.count ? floor((avail - overhead) / titles.count) : 80.0;
    sliderWidth = MAX(72.0, MIN(sliderWidth, 280.0));

    CGFloat x = 12.0;
    const CGFloat centerY = 18.0;
    if (usesColor) {
        UIButton *colorButton = [UIButton buttonWithType:UIButtonTypeCustom];
        colorButton.frame = CGRectMake(x, centerY - 13.0, 26.0, 26.0);
        colorButton.layer.cornerRadius = 13.0;
        colorButton.layer.borderWidth = 2.0;
        colorButton.layer.borderColor = UIColor.separatorColor.CGColor;
        UIColor *current = [self currentStrokeColor];
        if (CGColorGetAlpha(current.CGColor) < 0.02) {
            colorButton.backgroundColor = UIColor.secondarySystemFillColor;
        } else {
            colorButton.backgroundColor = current;
        }
        colorButton.accessibilityLabel = @"颜色";
        [colorButton addTarget:self action:@selector(colorPickerTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.stylePanel addSubview:colorButton];
        self.colorButton = colorButton;
        x += 32.0;
    }
    for (NSUInteger i = 0; i < keys.count; i++) {
        if (i > 0) x += 8.0;
        [self addStyleSliderKey:keys[i] label:titles[i] min:mins[i].doubleValue max:maxs[i].doubleValue
                           value:vals[i].doubleValue sliderWidth:sliderWidth x:&x];
    }
    if (self.currentTool == STToolArrow) {
        x += 4.0;
        UIButton *sequence = [UIButton buttonWithType:UIButtonTypeCustom];
        sequence.frame = CGRectMake(x, centerY - 14.0, 28.0, 28.0);
        sequence.layer.cornerRadius = 8.0;
        [sequence setTitle:@"#" forState:UIControlStateNormal];
        [sequence setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        sequence.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        sequence.accessibilityLabel = @"箭头编号";
        [sequence addTarget:self action:@selector(sequenceButtonPressed:) forControlEvents:UIControlEventTouchUpInside];
        [self.stylePanel addSubview:sequence];
        self.sequenceButton = sequence;
        x += 28.0;
    }
    self.stylePanelWidth = x + 12.0;
    if (self.stylePanelWidth > 0 && dockW > self.stylePanelWidth) {
        CGFloat shift = (dockW - self.stylePanelWidth) / 2.0;
        for (UIView *sub in self.stylePanel.subviews) sub.frame = CGRectOffset(sub.frame, shift, 0);
    }
    [self refreshStylePanelSelection];
    [self.view setNeedsLayout];
}

- (void)formatSliderValueKey:(NSString *)key {
    UILabel *label = self.styleValueLabels[key];
    if (!label) return;
    if ([key isEqualToString:@"thickness"] || [key isEqualToString:@"font"]) {
        NSInteger tool = [key isEqualToString:@"font"] ? STToolText : (NSInteger)self.currentTool;
        CGFloat thicknessValue = (tool >= 0 && tool < 7 && tool != STToolMagnifier)
            ? _thicknessValues[tool] : 1.0;
        label.text = [NSString stringWithFormat:@"%.1f", thicknessValue];
    } else if ([key isEqualToString:@"hlDepth"]) {
        label.text = [NSString stringWithFormat:@"%ld%%", (long)llround(self.highlightStrength * 100.0)];
    } else if ([key isEqualToString:@"hlRadius"]) {
        label.text = [NSString stringWithFormat:@"%ld", (long)llround(self.highlightCornerRadius)];
    } else if ([key isEqualToString:@"rectRadius"]) {
        label.text = [NSString stringWithFormat:@"%ld", (long)llround(self.rectCornerRadius)];
    } else if ([key isEqualToString:@"mosaic"]) {
        label.text = [NSString stringWithFormat:@"%ld", (long)llround(self.mosaicStrength)];
    } else if ([key isEqualToString:@"magSize"]) {
        label.text = [NSString stringWithFormat:@"%ld", (long)llround(self.magnifierSize)];
    } else if ([key isEqualToString:@"magZoom"]) {
        label.text = [NSString stringWithFormat:@"%.1f×", self.magnifierZoom];
    }
}

- (void)syncStyleSliderValues {
    for (NSString *key in self.styleSliders) {
        UISlider *slider = self.styleSliders[key];
        if ([key isEqualToString:@"thickness"] && self.currentTool != STToolMagnifier &&
            (NSInteger)self.currentTool >= 0 && (NSInteger)self.currentTool < 7)
            slider.value = _thicknessValues[(NSInteger)self.currentTool];
        else if ([key isEqualToString:@"font"]) slider.value = _thicknessValues[STToolText];
        else if ([key isEqualToString:@"hlDepth"]) slider.value = self.highlightStrength;
        else if ([key isEqualToString:@"hlRadius"]) slider.value = self.highlightCornerRadius;
        else if ([key isEqualToString:@"rectRadius"]) slider.value = self.rectCornerRadius;
        else if ([key isEqualToString:@"mosaic"]) slider.value = self.mosaicStrength;
        else if ([key isEqualToString:@"magSize"]) slider.value = self.magnifierSize;
        else if ([key isEqualToString:@"magZoom"]) slider.value = self.magnifierZoom;
        [self formatSliderValueKey:key];
    }
}

- (void)refreshStylePanelSelection {
    if (!STToolIsStyleTool(self.currentTool)) return;
    if (self.colorButton) {
        UIColor *current = [self currentStrokeColor];
        if (CGColorGetAlpha(current.CGColor) < 0.02) {
            self.colorButton.backgroundColor = UIColor.secondarySystemFillColor;
        } else {
            self.colorButton.backgroundColor = current;
        }
        self.colorButton.layer.borderColor = UIColor.separatorColor.CGColor;
    }
    if (self.sequenceButton) {
        BOOL on = self.arrowNumberingEnabled;
        self.sequenceButton.backgroundColor = on ? UIColor.systemBlueColor : UIColor.secondarySystemFillColor;
        [self.sequenceButton setTitleColor:(on ? UIColor.whiteColor : UIColor.labelColor) forState:UIControlStateNormal];
    }
    [self syncStyleSliderValues];
}

// 滑杆是否会改到当前选中标注（与 styleSliderChanged 的分支一一对应）。
- (BOOL)styleKey:(NSString *)key affectsAnnotation:(STEditorAnnotation *)annotation {
    if (!annotation) return NO;
    if ([key isEqualToString:@"thickness"])
        return annotation.kind == STAnnotationKindArrow || annotation.kind == STAnnotationKindRectangle;
    if ([key isEqualToString:@"font"]) return annotation.kind == STAnnotationKindText;
    if ([key isEqualToString:@"hlDepth"] || [key isEqualToString:@"hlRadius"])
        return annotation.kind == STAnnotationKindHighlight;
    if ([key isEqualToString:@"rectRadius"]) return annotation.kind == STAnnotationKindRectangle;
    if ([key isEqualToString:@"mosaic"]) return annotation.kind == STAnnotationKindMosaic;
    if ([key isEqualToString:@"magSize"] || [key isEqualToString:@"magZoom"])
        return annotation.kind == STAnnotationKindMagnifier;
    return NO;
}

- (void)styleSliderChanged:(UISlider *)slider {
    if ([self editorBusy]) return;
    NSString *key = slider.accessibilityIdentifier;
    if (!key.length) return;
    NSInteger toolIndex = (NSInteger)self.currentTool;
    CGFloat minSide = MAX(1.0, MIN(self.canvas.bounds.size.width, self.canvas.bounds.size.height));
    STEditorAnnotation *selected = nil;
    NSInteger sel = self.canvas.selectedIndex;
    if (sel >= 0 && sel < (NSInteger)self.canvas.annotations.count) selected = self.canvas.annotations[(NSUInteger)sel];
    // 改选中标注前先入撤销栈：连调只入一次，停顿 0.8 秒后下一轮再入。
    if ([self styleKey:key affectsAnnotation:selected]) {
        if (!self.styleUndoPushed) {
            [self pushUndoState];
            self.styleUndoPushed = YES;
        }
        NSInteger generation = ++self.styleUndoGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STEditorViewController *strong = weakSelf;
            if (strong && strong.styleUndoGeneration == generation)
                strong.styleUndoPushed = NO;
        });
    }
    BOOL redraw = NO;
    CGRect oldSelectedRect = selected ? [self.canvas dirtyRectForAnnotation:selected] : CGRectZero;
    if ([key isEqualToString:@"thickness"]) {
        // 只有带粗细滑杆的工具能写粗细槽位；面板重建后残留的旧滑杆在
        // 放大镜等工具下触发也不得污染 _thicknessValues。
        if (self.currentTool == STToolArrow || self.currentTool == STToolDoodle ||
            self.currentTool == STToolRectangle)
            _thicknessValues[toolIndex] = slider.value;
        if (selected && (selected.kind == STAnnotationKindArrow || selected.kind == STAnnotationKindRectangle)) {
            if (selected.thicknessScale > 0) {
                selected.lineWidth *= slider.value / selected.thicknessScale;
            } else {
                STTool baseTool = selected.kind == STAnnotationKindArrow ? STToolArrow : STToolRectangle;
                selected.lineWidth = STEditorBaseLineWidth(baseTool) * slider.value / minSide;
            }
            selected.thicknessScale = slider.value;
            redraw = YES;
        }
    } else if ([key isEqualToString:@"font"]) {
        _thicknessValues[STToolText] = slider.value;
        if (selected && selected.kind == STAnnotationKindText) {
            if (selected.thicknessScale > 0) {
                selected.lineWidth *= slider.value / selected.thicknessScale;
            } else {
                selected.lineWidth = STEditorBaseFontSize(STToolText) * slider.value / minSide;
            }
            selected.thicknessScale = slider.value;
            redraw = YES;
        }
    } else if ([key isEqualToString:@"hlDepth"]) {
        self.highlightStrength = slider.value;
        if (selected && selected.kind == STAnnotationKindHighlight) {
            selected.strength = slider.value;
            redraw = YES;
        }
    } else if ([key isEqualToString:@"hlRadius"]) {
        CGFloat oldRadius = self.highlightCornerRadius;
        self.highlightCornerRadius = slider.value;
        if (selected && selected.kind == STAnnotationKindHighlight) {
            // 圆角滑杆是图像 pt：等比缩放不跳变；旧值 0 时绝对设定。
            if (oldRadius > 0) selected.cornerRadius *= slider.value / oldRadius;
            else selected.cornerRadius = slider.value / minSide;
            redraw = YES;
        }
    } else if ([key isEqualToString:@"rectRadius"]) {
        CGFloat oldRadius = self.rectCornerRadius;
        self.rectCornerRadius = slider.value;
        self.canvas.rectCornerRadius = slider.value;
        if (selected && selected.kind == STAnnotationKindRectangle) {
            if (oldRadius > 0) selected.cornerRadius *= slider.value / oldRadius;
            else selected.cornerRadius = slider.value / minSide;
            redraw = YES;
        }
    } else if ([key isEqualToString:@"mosaic"]) {
        self.mosaicStrength = slider.value;
        if (selected && selected.kind == STAnnotationKindMosaic) {
            CGFloat oldCell = selected.thicknessScale > 1.0
                ? selected.thicknessScale : selected.lineWidth * minSide;
            if (oldCell > 0) selected.lineWidth *= slider.value / oldCell;
            else selected.lineWidth = slider.value / minSide;
            selected.thicknessScale = slider.value;
            redraw = YES;
        }
    } else if ([key isEqualToString:@"magSize"] && self.currentTool == STToolMagnifier) {
        self.magnifierSize = MAX(40.0, MIN(220.0, slider.value));
        if (selected && selected.kind == STAnnotationKindMagnifier) {
            // A 区围绕中心等比缩放至目标宽度（滑杆为图像 pt，
            // 即画布目标宽，不除当前缩放），B 随倍数同步
            CGSize canvasSize = self.canvas.bounds.size;
            CGRect a = STRectToCanvas(selected.rect, canvasSize);
            if (a.size.width > 0.01) {
                CGFloat targetWidth = self.magnifierSize;
                CGFloat ratio = targetWidth / a.size.width;
                // 圆形滑杆调直径：A 区保持正方形（正圆）。
                CGSize ns = selected.magnifierCircle
                    ? CGSizeMake(targetWidth, targetWidth)
                    : CGSizeMake(targetWidth, a.size.height * ratio);
                CGPoint c = CGPointMake(CGRectGetMidX(a), CGRectGetMidY(a));
                // 圆形围绕中心缩放、中心不动（贴顶边调大小不被
                // 整圆钳回画布顶下去）；方形整框钳回不变。
                CGRect nr;
                if (selected.magnifierCircle) {
                    CGFloat side = MIN(ns.width,
                        MIN(canvasSize.width, canvasSize.height));
                    nr = CGRectMake(c.x - side / 2.0,
                                    c.y - side / 2.0, side, side);
                } else {
                    nr = CGRectMake(
                        MIN(MAX(0.0, c.x - ns.width / 2.0),
                            MAX(0.0, canvasSize.width - ns.width)),
                        MIN(MAX(0.0, c.y - ns.height / 2.0),
                            MAX(0.0, canvasSize.height - ns.height)),
                        MIN(ns.width, canvasSize.width),
                        MIN(ns.height, canvasSize.height));
                }
                selected.rect = STRectToNormalized(nr, canvasSize);
                selected.radius = nr.size.width;
                [self.canvas clampMagnifierDisplayForAnnotation:selected];
            }
            redraw = YES;
        }
    } else if ([key isEqualToString:@"magZoom"] && self.currentTool == STToolMagnifier) {
        // 倍数只写 magnifierZoom + 选中标注 strength，与粗细完全隔离。
        self.magnifierZoom = MAX(1.2, MIN(4.0, slider.value));
        if (selected && selected.kind == STAnnotationKindMagnifier) {
            selected.strength = self.magnifierZoom;
            [self.canvas clampMagnifierDisplayForAnnotation:selected];
            redraw = YES;
        }
    }
    [self formatSliderValueKey:key];
    [self applyCanvasStyle];
    if (redraw) {
        [self noteStateChanged];
        // 高亮浓度改的是整幅面纱+打码补盖，整幅重绘一次是内容变化；
        // 其余滑杆只脏选中标注新旧并集，拖滑杆不整画布重绘
        if ([key isEqualToString:@"hlDepth"])
            [self.canvas setNeedsDisplay];
        else if (selected)
            [self.canvas invalidateRect:CGRectUnion(oldSelectedRect,
                [self.canvas dirtyRectForAnnotation:selected])];
    }
}

- (void)colorPickerTapped:(UIButton *)sender {
    if ([self editorBusy]) return;
    self.colorUndoPushed = NO;
    self.pickingTool = (NSInteger)self.currentTool;
    [self haptic:UIImpactFeedbackStyleLight];
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.selectedColor = [self currentStrokeColor];
    picker.supportsAlpha = (self.currentTool == STToolMagnifier);
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)applyPickedColor:(UIColor *)color {
    if (!color || [self editorBusy]) return;
    NSInteger tool = self.pickingTool >= 0 ? self.pickingTool : (NSInteger)self.currentTool;
    if (tool < 0 || tool >= 7 || tool >= (NSInteger)self.toolColors.count) return;
    STEditorAnnotation *annotation = nil;
    NSInteger sel = self.canvas.selectedIndex;
    if (sel >= 0 && sel < (NSInteger)self.canvas.annotations.count) {
        STEditorAnnotation *candidate = self.canvas.annotations[(NSUInteger)sel];
        if (candidate.kind == STAnnotationKindArrow || candidate.kind == STAnnotationKindRectangle ||
            candidate.kind == STAnnotationKindMagnifier || candidate.kind == STAnnotationKindText)
            annotation = candidate;
    }
    // 改选中标注（及工具色）前入撤销栈：取色器连续回调只入一次，
    // 快照里标注色与工具色都是改前值，撤销一并还原。
    if (annotation && !self.colorUndoPushed) {
        [self pushUndoState];
        self.colorUndoPushed = YES;
    }
    self.toolColors[(NSUInteger)tool] = color;
    if ((NSInteger)self.currentTool == tool) {
        self.canvas.strokeColor = color;
        [self refreshStylePanelSelection];
    }
    if (annotation) {
        annotation.color = color;
        [self noteStateChanged];
        [self.canvas invalidateAnnotation:annotation]; // 只脏该标注，取色连续回调不整幅
    }
}

- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)controller {
    [self applyPickedColor:controller.selectedColor];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)controller {
    [self applyPickedColor:controller.selectedColor];
    self.colorUndoPushed = NO;
    self.pickingTool = -1;
}

- (void)sequenceButtonPressed:(UIButton *)sender {
    if ([self editorBusy]) return;
    self.arrowNumberingEnabled = !self.arrowNumberingEnabled;
    [self haptic:UIImpactFeedbackStyleLight];
    [self bounceButton:sender];
    [self applyCanvasStyle];
    [self refreshStylePanelSelection];
}

- (void)applyMagnifierCircle:(BOOL)circle {
    if ([self editorBusy] || self.finished) return;
    // 选中放大镜标注时一并改它（入撤销栈）；无选中只定新标注样式。
    // 快照含 magnifierCircle，入栈必须在改值之前，撤销才回旧形状。
    STEditorAnnotation *selected = nil;
    NSInteger sel = self.canvas.selectedIndex;
    if (sel >= 0 && sel < (NSInteger)self.canvas.annotations.count)
        selected = self.canvas.annotations[(NSUInteger)sel];
    BOOL annotationChanges = selected &&
        selected.kind == STAnnotationKindMagnifier &&
        (selected.magnifierCircle != circle || circle);
    CGRect oldRect = annotationChanges
        ? [self.canvas dirtyRectForAnnotation:selected] : CGRectZero;
    if (annotationChanges) [self pushUndoState];
    self.magnifierCircle = circle;
    STSetMagnifierCircleEnabled(circle); // 与编辑功能设置同步
    if (annotationChanges) {
        selected.magnifierCircle = circle;
        if (circle) {
            // 切圆形立刻钳正圆（中心不变），不留椭圆。
            [self.canvas clampMagnifierDisplayForAnnotation:selected];
            self.magnifierSize = MAX(40.0, MIN(220.0,
                selected.rect.size.width * self.canvas.bounds.size.width));
        }
        [self.canvas invalidateRect:CGRectUnion(oldRect,
            [self.canvas dirtyRectForAnnotation:selected])];
        [self noteStateChanged];
    }
    [self applyCanvasStyle];
    [self refreshStylePanelSelection];
}

- (void)selectEditorTool:(STTool)tool sender:(UIButton *)sender {
    if (!STToolIsSelectableTool(tool)) return;
    if (self.currentTool == tool) {
        STToolButton *toolButton = [sender isKindOfClass:STToolButton.class]
            ? (STToolButton *)sender : nil;
        [toolButton playPressFeedback];
        // 重点当前工具保持当前缩放（夕熙定）：放大后重点/切工具
        // 都不回 1.0x。内容没变，不重绘画布。
        return;
    }
    self.currentTool = tool;
    // 切换工具保持当前缩放不回 1.0x（夕熙定）。
    STEditorAnnotation *deselectedByTool = [self.canvas selectedAnnotation];
    self.canvas.selectedIndex = -1;
    [self haptic:UIImpactFeedbackStyleLight];
    // 不叠加按压缩小反馈：refreshToolButtons 的站起/让位弹簧就是选中反馈，
    // 两者叠加会互相抵消放大感。点已选中工具时仍走 playPressFeedback。
    [self applyCanvasStyle];
    [self rebuildStylePanel]; // 移动工具无样式面板，rebuild 内自动隐藏
    [self refreshToolButtons];
    [self refreshBusyState]; // 同步画布触摸与单指移动手势开关
    // 切工具画布内容不变，只有旧选中手柄消失：只脏旧标注区
    if (deselectedByTool) [self.canvas invalidateAnnotation:deselectedByTool];
}

// 放大镜形状切换：编辑功能设置里选，或编辑界面长按放大镜
// 工具键切换（单点只切工具，不弹窗）。切换同步写回设置偏好；
// 选中放大镜标注时一并改它（入撤销栈），切圆形钳正圆。
- (void)magnifierButtonTouchDown {
    [self.magnifierLongPressTimer invalidate];
    self.magnifierLongPressTimer = nil;
    if ([self editorBusy] || self.finished || self.cropping) return;
    self.magnifierLongPressTimer = [NSTimer
        scheduledTimerWithTimeInterval:0.45 target:self
        selector:@selector(magnifierLongPressTimerFired)
        userInfo:nil repeats:NO];
}

- (void)magnifierButtonTouchEnded {
    [self.magnifierLongPressTimer invalidate];
    self.magnifierLongPressTimer = nil;
    if (!self.magnifierLongPressFired) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        weakSelf.magnifierLongPressFired = NO;
    });
}

- (void)magnifierLongPressTimerFired {
    self.magnifierLongPressTimer = nil;
    if ([self editorBusy] || self.finished || self.cropping) return;
    self.magnifierLongPressFired = YES;
    self.magnifierLongPressFiredAt = CFAbsoluteTimeGetCurrent();
    [self haptic:UIImpactFeedbackStyleMedium];
    if (self.currentTool != STToolMagnifier) {
        for (UIButton *button in self.toolButtons) {
            if (button.tag == STToolMagnifier) {
                [self selectEditorTool:STToolMagnifier sender:button];
                break;
            }
        }
    }
    [self applyMagnifierCircle:!self.magnifierCircle];
    [self showSuccessToast:self.magnifierCircle
        ? @"放大镜：圆形（正圆）" : @"放大镜：方形"];
}

- (void)toolButtonPressed:(UIButton *)sender {
    if ([self editorBusy]) return; // 含复制/裁切/撤销/重做入口，忙碌中全锁
    NSInteger tag = sender.tag;
    if (tag == STToolUndo) { [self undoPressed]; return; }
    if (tag == STToolRedo) { [self redoPressed]; return; }
    if (tag == STToolCopy) { [self copyPressed]; return; }
    if (tag == STToolCrop) { [self cropPressed]; return; }
    if (!STToolIsSelectableTool((STTool)tag)) return;
    if (tag == STToolMagnifier) {
        [self.magnifierLongPressTimer invalidate];
        self.magnifierLongPressTimer = nil;
        if (self.magnifierLongPressFired) {
            // 长按已切换形状：松手点按吞掉，不重复切工具/形状。
            BOOL suppress = CFAbsoluteTimeGetCurrent() -
                self.magnifierLongPressFiredAt < 1.0;
            self.magnifierLongPressFired = NO;
            if (suppress) return;
        }
    }
    [self selectEditorTool:(STTool)tag sender:sender];
}

#pragma mark state & undo

- (STEditorSnapshot *)makeSnapshot {
    STEditorSnapshot *snapshot = [STEditorSnapshot new];
    snapshot.image = self.baseImage;
    snapshot.fullResolutionBaseImagePath = self.fullResolutionBaseImagePath;
    snapshot.baseImageIsSourcePreview = self.baseImageIsSourcePreview;
    snapshot.annotations = STCopyAnnotations(self.canvas.annotations);
    snapshot.framed = self.framed;
    snapshot.sourceIsRegion = self.sourceIsRegion;
    snapshot.watermarkBaked = self.watermarkBaked;
    snapshot.annotationsCarriedThroughFrame = self.annotationsCarriedThroughFrame;
    snapshot.preFrameSnapshot = self.preFrameSnapshot;
    snapshot.sampler = self.sampler;
    snapshot.framedFullImage = self.framedFullImage;
    snapshot.frameJob = self.frameJob;
    snapshot.frameQuadNormalized = self.frameQuadNormalized;
    snapshot.frameContentRect = self.frameContentRect;
    snapshot.framedIdentifier = self.framedIdentifier;
    snapshot.framedShellImage = self.framedShellImage;
    snapshot.toolColors = [self.toolColors copy];
    NSMutableArray<NSNumber *> *thickness = [NSMutableArray arrayWithCapacity:7];
    for (NSInteger i = 0; i < 7; i++)
        [thickness addObject:@(i == STToolMagnifier ? 1.0 : _thicknessValues[i])];
    snapshot.thicknessValues = thickness;
    snapshot.highlightStrength = self.highlightStrength;
    snapshot.highlightCornerRadius = self.highlightCornerRadius;
    snapshot.rectCornerRadius = self.rectCornerRadius;
    snapshot.mosaicStrength = self.mosaicStrength;
    snapshot.magnifierSize = self.magnifierSize;
    snapshot.magnifierZoom = self.magnifierZoom;
    snapshot.magnifierCircle = self.magnifierCircle;
    snapshot.arrowNumberingEnabled = self.arrowNumberingEnabled;
    return snapshot;
}


// 快照浅拷贝（标注深拷贝）：切换套壳成功时以套壳前快照为底、
// 换上合并后的标注全集作新的套壳前快照，原快照不被改动，
// 撤销回旧壳时仍是切换前的原样。
- (STEditorSnapshot *)copyOfSnapshot:(STEditorSnapshot *)source {
    STEditorSnapshot *snapshot = [STEditorSnapshot new];
    snapshot.image = source.image;
    snapshot.fullResolutionBaseImagePath = source.fullResolutionBaseImagePath;
    snapshot.baseImageIsSourcePreview = source.baseImageIsSourcePreview;
    snapshot.annotations = STCopyAnnotations(source.annotations);
    snapshot.framed = source.framed;
    snapshot.sourceIsRegion = source.sourceIsRegion;
    snapshot.watermarkBaked = source.watermarkBaked;
    snapshot.annotationsCarriedThroughFrame = source.annotationsCarriedThroughFrame;
    snapshot.preFrameSnapshot = source.preFrameSnapshot;
    snapshot.sampler = source.sampler;
    snapshot.framedFullImage = source.framedFullImage;
    snapshot.frameJob = source.frameJob;
    snapshot.frameQuadNormalized = source.frameQuadNormalized;
    snapshot.frameContentRect = source.frameContentRect;
    snapshot.framedIdentifier = source.framedIdentifier;
    snapshot.framedShellImage = source.framedShellImage;
    snapshot.toolColors = [source.toolColors copy];
    snapshot.thicknessValues = [source.thicknessValues copy];
    snapshot.highlightStrength = source.highlightStrength;
    snapshot.highlightCornerRadius = source.highlightCornerRadius;
    snapshot.rectCornerRadius = source.rectCornerRadius;
    snapshot.mosaicStrength = source.mosaicStrength;
    snapshot.magnifierSize = source.magnifierSize;
    snapshot.magnifierZoom = source.magnifierZoom;
    snapshot.magnifierCircle = source.magnifierCircle;
    snapshot.arrowNumberingEnabled = source.arrowNumberingEnabled;
    return snapshot;
}

// 套壳前原图落盘保障：快照底图没有磁盘源（非原图预览、无全图
// 路径，如裁切/编辑后的底图只在内存）时把当前图写临时文件，
// 内存告警只丢内存图、切换/取消时按路径读回，永不因回收弹
// 「无法切换」。返回是否已有可读回的磁盘源。
- (BOOL)spillSnapshotImageToDisk:(STEditorSnapshot *)snapshot {
    if (!snapshot) return NO;
    if (snapshot.fullResolutionBaseImagePath.length) return YES;
    if (snapshot.baseImageIsSourcePreview &&
        self.originalSourceImagePath.length) return YES;
    if (!snapshot.image.CGImage) return NO;
    NSString *path = STEditorWriteTempPNG(snapshot.image);
    if (!path.length) return NO;
    snapshot.fullResolutionBaseImagePath = path;
    [self.temporaryImagePaths addObject:path];
    return YES;
}

// 快照内存图被内存告警丢弃后按落盘路径读回（预览尺寸口径与
// 落盘前一致，标注归一化坐标不漂移）；取样器一并重建。
- (BOOL)ensureSnapshotImageLoaded:(STEditorSnapshot *)snapshot {
    if (!snapshot) return NO;
    if (!snapshot.image.CGImage) {
        NSString *path = snapshot.fullResolutionBaseImagePath.length
            ? snapshot.fullResolutionBaseImagePath
            : (snapshot.baseImageIsSourcePreview
                ? self.originalSourceImagePath : nil);
        UIImage *full = STEditorLoadFullImage(path,
            snapshot.baseImageIsSourcePreview
                ? self.originalSourceImage : nil);
        if (!full.CGImage) return NO;
        snapshot.image = STEditorPreviewImage(full);
    }
    if (!snapshot.sampler)
        snapshot.sampler = [[STEditorImageSampler alloc]
            initWithImage:snapshot.image];
    return snapshot.image.CGImage != nil;
}

- (void)restoreSnapshot:(STEditorSnapshot *)snapshot {
    if (!snapshot) return;
    if (![self ensureSnapshotImageLoaded:snapshot]) return;
    // 取消套壳走这里：纯切回缓存图。样式与当前一致时跳过样式面板
    // 重建（整排滑杆/取色视图重建是主线程可见开销），只切图+标注。
    BOOL styleChanged = snapshot.toolColors.count &&
        ![snapshot.toolColors isEqualToArray:self.toolColors ?: @[]];
    if (!styleChanged) {
        for (NSInteger i = 0; i < 7 && i < (NSInteger)snapshot.thicknessValues.count; i++) {
            CGFloat value = i == STToolMagnifier
                ? 1.0 : snapshot.thicknessValues[(NSUInteger)i].doubleValue;
            if (fabs(value - _thicknessValues[i]) > 0.001) { styleChanged = YES; break; }
        }
    }
    if (!styleChanged)
        styleChanged = fabs(snapshot.highlightStrength - self.highlightStrength) > 0.001 ||
            fabs(snapshot.highlightCornerRadius - self.highlightCornerRadius) > 0.001 ||
            fabs(snapshot.rectCornerRadius - self.rectCornerRadius) > 0.001 ||
            fabs(snapshot.mosaicStrength - self.mosaicStrength) > 0.001 ||
            fabs(snapshot.magnifierSize - self.magnifierSize) > 0.001 ||
            fabs(snapshot.magnifierZoom - self.magnifierZoom) > 0.001 ||
            snapshot.magnifierCircle != self.magnifierCircle ||
            snapshot.arrowNumberingEnabled != self.arrowNumberingEnabled;
    self.baseImage = snapshot.image;
    self.fullResolutionBaseImagePath = snapshot.fullResolutionBaseImagePath;
    self.frameJob = snapshot.frameJob;
    self.framedFullImage = snapshot.framedFullImage
        ?: [snapshot.frameJob peekFullImage];
    self.baseImageIsSourcePreview = snapshot.baseImageIsSourcePreview;
    self.framed = snapshot.framed;
    self.sourceIsRegion = snapshot.sourceIsRegion;
    self.watermarkBaked = snapshot.watermarkBaked;
    self.annotationsCarriedThroughFrame = snapshot.annotationsCarriedThroughFrame;
    self.preFrameSnapshot = snapshot.preFrameSnapshot;
    self.frameQuadNormalized = snapshot.frameQuadNormalized;
    self.frameContentRect = snapshot.frameContentRect;
    self.framedIdentifier = snapshot.framedIdentifier;
    self.framedShellImage = snapshot.framedShellImage;
    self.veilView.shellImage = snapshot.framedShellImage; // 面纱口径跟底图走
    self.veilView.quadNormalized = snapshot.frameQuadNormalized;
    self.veilView.contentRect = snapshot.frameContentRect;
    self.canvas.frameQuadNormalized = snapshot.frameQuadNormalized;
    self.canvas.frameContentRect = snapshot.frameContentRect;
    if (snapshot.toolColors.count) self.toolColors = [snapshot.toolColors mutableCopy];
    for (NSInteger i = 0; i < 7 && i < (NSInteger)snapshot.thicknessValues.count; i++)
        _thicknessValues[i] = i == STToolMagnifier
            ? 1.0 : snapshot.thicknessValues[(NSUInteger)i].doubleValue;
    _thicknessValues[STToolMagnifier] = 1.0;
    self.highlightStrength = snapshot.highlightStrength;
    self.highlightCornerRadius = snapshot.highlightCornerRadius;
    self.rectCornerRadius = snapshot.rectCornerRadius;
    self.mosaicStrength = snapshot.mosaicStrength;
    self.magnifierSize = snapshot.magnifierSize;
    self.magnifierZoom = snapshot.magnifierZoom;
    self.magnifierCircle = snapshot.magnifierCircle;
    self.arrowNumberingEnabled = snapshot.arrowNumberingEnabled;
    self.styleUndoPushed = NO;
    self.styleUndoGeneration++; // 恢复前的滑杆停顿回调不得清掉恢复后的新一轮
    self.colorUndoPushed = NO;
    [self noteStateChanged];
    self.sampler = snapshot.sampler ?: [[STEditorImageSampler alloc] initWithImage:self.baseImage];
    self.canvas.sampler = self.sampler;
    self.canvas.baseImage = self.baseImage;
    [self.canvas.annotations setArray:
        STEditorDedupeAnnotations(STCopyAnnotations(snapshot.annotations))];
    self.canvas.selectedIndex = -1;
    self.imageView.image = self.baseImage;
    self.veilView.baseImage = self.baseImage; // 标注已换，同步接管状态
    [self applyCanvasStyle];
    if (styleChanged) [self rebuildStylePanel]; // 滑杆/颜色/编号开关与恢复的样式一致
    [self.view setNeedsLayout];
    [self.veilView invalidateVeilFully]; // 撤销/取消套壳回旧态同样清残影
    [self.canvas setNeedsDisplay];
    [self refreshFrameButton];
    [self refreshToolButtons];
    // 重做/撤销回套壳态：清 cancelled（取消套壳时置的），全图
    // 未就绪则重启后台全图（单飞认领，已在跑不重复；保存/复制
    // delivery 仍可等全图兜底）。
    if (self.framed && self.frameJob) {
        self.frameJob.cancelled = NO;
        if (!self.framedFullImage)
            [self runFrameFullJob:self.frameJob version:self.stateVersion];
    }
}

- (void)canvas:(STCanvasView *)canvas didSelectAnnotation:(STEditorAnnotation *)annotation {
    if (!annotation || !STToolIsStyleTool(self.currentTool)) return;
    // 换选标注即结束上一轮滑杆撤销分组：0.8 秒内改放大镜倍数再改另一
    // 标注粗细时，后者必须自己入撤销栈，不能被前一轮吞掉。
    self.styleUndoPushed = NO;
    self.styleUndoGeneration++;
    CGFloat minSide = MAX(1.0, MIN(canvas.bounds.size.width, canvas.bounds.size.height));
    // 滑杆同步显示图像坐标值：thicknessScale 记落笔倍数/颗粒，
    // 圆角/A 区宽按画布 pt 反推，均与当前缩放无关，一碰不跳变。
    STTool target = self.currentTool;
    if (annotation.kind == STAnnotationKindArrow) {
        target = STToolArrow;
        CGFloat value = annotation.thicknessScale > 0 ? annotation.thicknessScale
            : annotation.lineWidth * minSide / MAX(0.1, STEditorBaseLineWidth(STToolArrow));
        _thicknessValues[STToolArrow] = MAX(0.5, MIN(3.0, value));
    } else if (annotation.kind == STAnnotationKindRectangle) {
        target = STToolRectangle;
        CGFloat value = annotation.thicknessScale > 0 ? annotation.thicknessScale
            : annotation.lineWidth * minSide / MAX(0.1, STEditorBaseLineWidth(STToolRectangle));
        _thicknessValues[STToolRectangle] = MAX(0.5, MIN(6.0, value));
        self.rectCornerRadius = MAX(0.0, MIN(36.0,
            annotation.cornerRadius * minSide));
    } else if (annotation.kind == STAnnotationKindHighlight) {
        target = STToolHighlight;
        self.highlightStrength = MAX(0.15, MIN(0.85, annotation.strength > 0 ? annotation.strength : 0.55));
        self.highlightCornerRadius = MAX(0.0,
            annotation.cornerRadius * minSide);
    } else if (annotation.kind == STAnnotationKindMosaic) {
        target = STToolMosaic;
        CGFloat cell = annotation.thicknessScale > 1.0 ? annotation.thicknessScale
            : annotation.lineWidth * minSide;
        self.mosaicStrength = MAX(6.0, MIN(32.0, cell));
    } else if (annotation.kind == STAnnotationKindMagnifier) {
        target = STToolMagnifier;
        // A 区滑杆是图像宽度：归一化宽 × 画布宽，不乘当前缩放
        self.magnifierSize = MAX(40.0, MIN(220.0,
            annotation.rect.size.width * canvas.bounds.size.width));
        self.magnifierZoom = MAX(1.2, MIN(4.0, annotation.strength > 0 ? annotation.strength : 2.0));
        self.magnifierCircle = annotation.magnifierCircle;
        if (annotation.color) self.toolColors[STToolMagnifier] = annotation.color;
    } else if (annotation.kind == STAnnotationKindText) {
        target = STToolText;
        CGFloat value = annotation.thicknessScale > 0 ? annotation.thicknessScale
            : annotation.lineWidth * minSide / MAX(0.1, STEditorBaseFontSize(STToolText));
        _thicknessValues[STToolText] = MAX(0.5, MIN(10.0, value));
        if (annotation.color) self.toolColors[STToolText] = annotation.color;
    } else {
        return;
    }
    if (target != self.currentTool) {
        self.currentTool = target;
        [self applyCanvasStyle];
        [self rebuildStylePanel];
        [self refreshToolButtons];
    } else {
        [self applyCanvasStyle];
        [self refreshStylePanelSelection];
    }
    // 选中手柄/旧手柄消失已由画布 touchesBegan 脏区失效，
    // 这里只同步样式面板，不整幅重绘
}

// 撤销/重做步数上限 200：标注类快照只复制标注数组、底图是同一
// 对象引用共享，不占新图内存，200 步能一路撤到底。真正吃内存的是
// 裁切/套壳换出的不同全尺寸图，另按不同图对象数封顶（超了丢最旧
// 快照），SpringBoard 内存有界；内存告警仍只留最近 1 步。
static const NSInteger kSTEditorUndoLimit = 200;
static const NSInteger kSTEditorUndoHeavyImageLimit = 6;

// 裁剪永不丢第一步：第一步是进编辑器时的无特效初始态，丢了
// 就再也撤不到底（旧逻辑超限从最旧开始删，套壳/裁切几次后
// 初始态先被删掉）。超限改删第二步起的中间步，保住初始态与
// 最近步骤；中间步标注快照不占图内存，删掉只是少几步粒度。
- (void)trimUndoStack:(NSMutableArray<STEditorSnapshot *> *)stack {
    while (stack.count > kSTEditorUndoLimit)
        [stack removeObjectAtIndex:1];
    while (stack.count > 2) {
        NSMutableSet<NSValue *> *heavy = [NSMutableSet set];
        for (STEditorSnapshot *snapshot in stack) {
            STEditorSnapshot *node = snapshot;
            for (NSInteger depth = 0; node && depth < 10; depth++) {
                if (node.image) [heavy addObject:[NSValue valueWithPointer:(__bridge void *)node.image]];
                if (node.framedFullImage)
                    [heavy addObject:[NSValue valueWithPointer:(__bridge void *)node.framedFullImage]];
                if (node.frameJob)
                    [heavy addObject:[NSValue valueWithPointer:(__bridge void *)node.frameJob]];
                node = node.preFrameSnapshot;
            }
        }
        if ((NSInteger)heavy.count <= kSTEditorUndoHeavyImageLimit) break;
        [stack removeObjectAtIndex:1]; // 保第一步（初始态）与最近一步
    }
}

// 两快照是否画面等价（底图/套壳态/标注/样式全同）：重复入栈
// 会让一次撤销看起来没反应（撤到一模一样的画面），入栈与
// 撤销/重做都跳过等价步，保证每按一次撤销都真退一步、且能
// 一路撤到无特效初始态。
- (BOOL)snapshot:(STEditorSnapshot *)a equalsSnapshot:(STEditorSnapshot *)b {
    if (!a || !b) return NO;
    if (a.image != b.image || a.framed != b.framed ||
        a.annotationsCarriedThroughFrame != b.annotationsCarriedThroughFrame ||
        a.framedShellImage != b.framedShellImage ||
        !((a.framedIdentifier == b.framedIdentifier) ||
          [a.framedIdentifier isEqualToString:b.framedIdentifier ?: @""]))
        return NO;
    if (a.annotations.count != b.annotations.count) return NO;
    for (NSUInteger i = 0; i < a.annotations.count; i++) {
        STEditorAnnotation *x = a.annotations[i], *y = b.annotations[i];
        if (x.kind != y.kind || x.shapeKind != y.shapeKind ||
            !((x.identifier == y.identifier) ||
              [x.identifier isEqualToString:y.identifier ?: @""]) ||
            x.sequenceNumber != y.sequenceNumber ||
            !CGPointEqualToPoint(x.start, y.start) ||
            !CGPointEqualToPoint(x.end, y.end) ||
            !CGRectEqualToRect(CGRectStandardize(x.rect),
                               CGRectStandardize(y.rect)) ||
            fabs(x.lineWidth - y.lineWidth) > 1e-9 ||
            fabs(x.strength - y.strength) > 1e-9 ||
            fabs(x.radius - y.radius) > 1e-9 ||
            fabs(x.cornerRadius - y.cornerRadius) > 1e-9 ||
            !((x.text == y.text) || [x.text isEqualToString:y.text ?: @""]) ||
            !((x.color == y.color) || [x.color isEqual:y.color]) ||
            ![x.points isEqualToArray:y.points])
            return NO;
    }
    return [a.toolColors isEqualToArray:b.toolColors ?: @[]] &&
           [a.thicknessValues isEqualToArray:b.thicknessValues ?: @[]] &&
           fabs(a.highlightStrength - b.highlightStrength) < 1e-9 &&
           fabs(a.highlightCornerRadius - b.highlightCornerRadius) < 1e-9 &&
           fabs(a.rectCornerRadius - b.rectCornerRadius) < 1e-9 &&
           fabs(a.mosaicStrength - b.mosaicStrength) < 1e-9 &&
           fabs(a.magnifierSize - b.magnifierSize) < 1e-9 &&
           fabs(a.magnifierZoom - b.magnifierZoom) < 1e-9 &&
           a.magnifierCircle == b.magnifierCircle &&
           a.arrowNumberingEnabled == b.arrowNumberingEnabled;
}

- (void)pushUndoState {
    STEditorSnapshot *snapshot = [self makeSnapshot];
    // 与栈顶等价不重复入栈（滑杆分组重置/捏合开始等无变化
    // 入栈点），免撤销按一次画面不动像撤不到底。
    if (![self snapshot:snapshot equalsSnapshot:self.undoStack.lastObject]) {
        [self.undoStack addObject:snapshot];
        [self trimUndoStack:self.undoStack];
    }
    [self.redoStack removeAllObjects];
    [self refreshToolButtons];
}

- (void)undoPressed {
    if ([self editorBusy] || !self.undoStack.count) return;
    STEditorSnapshot *current = [self makeSnapshot];
    // 跳过与当前画面等价的步（历史重复入栈残留），一次撤销
    // 必退到真正不同的画面；栈底初始态与当前不同则必达。
    STEditorSnapshot *snapshot = nil;
    while (self.undoStack.count) {
        snapshot = self.undoStack.lastObject;
        [self.undoStack removeLastObject];
        if (![self snapshot:snapshot equalsSnapshot:current]) break;
        snapshot = nil;
    }
    if (!snapshot) { [self refreshToolButtons]; return; }
    [self haptic:UIImpactFeedbackStyleLight];
    [self.redoStack addObject:current];
    [self trimUndoStack:self.redoStack];
    [self restoreSnapshot:snapshot];
    self.canvas.alpha = 0.55;
    [UIView animateWithDuration:0.18 animations:^{ self.canvas.alpha = 1.0; }];
}

- (void)redoPressed {
    if ([self editorBusy] || !self.redoStack.count) return;
    STEditorSnapshot *current = [self makeSnapshot];
    STEditorSnapshot *snapshot = nil;
    while (self.redoStack.count) {
        snapshot = self.redoStack.lastObject;
        [self.redoStack removeLastObject];
        if (![self snapshot:snapshot equalsSnapshot:current]) break;
        snapshot = nil;
    }
    if (!snapshot) { [self refreshToolButtons]; return; }
    [self haptic:UIImpactFeedbackStyleLight];
    [self.undoStack addObject:current];
    [self trimUndoStack:self.undoStack];
    [self restoreSnapshot:snapshot];
    self.canvas.alpha = 0.55;
    [UIView animateWithDuration:0.18 animations:^{ self.canvas.alpha = 1.0; }];
}

- (void)canvas:(STCanvasView *)canvas didLiveEditAnnotation:(STEditorAnnotation *)annotation {
    // 手势改字号/放大镜时滑杆与数值实时跟随（不重建面板，只同步值）。
    if (!annotation) return;
    [self noteStateChanged];
    CGFloat minSide = MAX(1.0, MIN(canvas.bounds.size.width, canvas.bounds.size.height));
    if (annotation.kind == STAnnotationKindText) {
        CGFloat value = annotation.thicknessScale > 0 ? annotation.thicknessScale
            : annotation.lineWidth * minSide / MAX(0.1, STEditorBaseFontSize(STToolText));
        _thicknessValues[STToolText] = MAX(0.5, MIN(10.0, value));
    } else if (annotation.kind == STAnnotationKindMagnifier) {
        self.magnifierSize = MAX(40.0, MIN(220.0,
            annotation.rect.size.width * canvas.bounds.size.width));
        self.magnifierZoom = MAX(1.2, MIN(4.0,
            annotation.strength > 0 ? annotation.strength : 2.0));
    } else {
        return;
    }
    [self syncStyleSliderValues];
}

- (void)canvasWillChange:(STCanvasView *)canvas {
    [self pushUndoState];
}

- (void)canvasDidChange:(STCanvasView *)canvas {
    [self noteStateChanged];
    [self refreshToolButtons];
}

- (void)canvas:(STCanvasView *)canvas requestTextAtNormalizedPoint:(CGPoint)point {
    // 编辑界面内直接输入：文本框就出现在图片上、同一编辑窗口内弹系统键盘，
    // 输入实时预览；点「完成」/空白处确认落字，「取消」放弃。
    // 不再退出编辑界面去别的进程输入（旧跨进程路径已停用）。
    if (self.inlineTextView || [self editorBusy]) return; // 已在输入中/忙碌锁定，不重复开
    self.inlineTextPoint = point;

    // 编辑窗口挂前台活跃 scene（STShowEditorInternal 已选）并成为 key window，
    // 键盘焦点归编辑窗口；配合强制 Active 状态，SpringBoard 内也能弹键盘。
    UIWindow *editorWindow = self.view.window;
    [editorWindow makeKeyAndVisible];
    STSetForcedActiveState(YES);

    UIView *backdrop = [[UIView alloc] initWithFrame:self.view.bounds];
    backdrop.backgroundColor = UIColor.clearColor; // 不压暗画面
    backdrop.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [backdrop addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(inlineTextBackdropTapped)]];
    [self.view addSubview:backdrop];
    self.inlineTextBackdrop = backdrop;

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.delegate = self;
    textView.backgroundColor = UIColor.secondarySystemBackgroundColor;
    textView.layer.cornerRadius = 10;
    textView.layer.cornerCurve = kCACornerCurveContinuous;
    textView.textAlignment = NSTextAlignmentCenter;
    textView.font = [UIFont systemFontOfSize:
        STEditorBaseFontSize(STToolText) * [self currentThicknessScale]
        weight:UIFontWeightSemibold];
    textView.textColor = [self currentStrokeColor];
    textView.tintColor = UIColor.systemBlueColor;
    textView.returnKeyType = UIReturnKeyDone;
    textView.scrollEnabled = NO;
    textView.textContainerInset = UIEdgeInsetsMake(8, 10, 8, 10);

    UIToolbar *accessory = [[UIToolbar alloc]
        initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 44)];
    UIBarButtonItem *cancel = [[UIBarButtonItem alloc]
        initWithTitle:@"取消" style:UIBarButtonItemStylePlain
               target:self action:@selector(inlineTextCancelTapped)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc]
        initWithTitle:@"完成" style:UIBarButtonItemStyleDone
               target:self action:@selector(inlineTextDoneTapped)];
    accessory.items = @[cancel, flex, done];
    textView.inputAccessoryView = accessory;

    [self.view addSubview:textView];
    self.inlineTextView = textView;
    [self layoutInlineTextView];
    [textView becomeFirstResponder];
    // 键盘动画期间窗口/scene 状态可能变化，稍后再确认一次焦点。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STEditorViewController *strong = weakSelf;
        if (strong.inlineTextView && !strong.inlineTextView.isFirstResponder) {
            [strong.view.window makeKeyAndVisible];
            [strong.inlineTextView becomeFirstResponder];
            STDiagLog(@"inline text refocus");
        }
    });
}

- (void)layoutInlineTextView {
    UITextView *textView = self.inlineTextView;
    if (!textView) return;
    CGFloat width = MIN(320.0, self.view.bounds.size.width - 32.0);
    CGSize fit = [textView sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    CGFloat height = MAX(48.0, MIN(160.0, fit.height));
    // 落字点（归一化）换算到编辑视图坐标，文本框以该点为中心。
    CGPoint canvasPoint = CGPointMake(self.inlineTextPoint.x * self.canvas.bounds.size.width,
                                      self.inlineTextPoint.y * self.canvas.bounds.size.height);
    CGPoint center = [self.canvas convertPoint:canvasPoint toView:self.view];
    // 键盘占下半屏：落点太靠下时把输入框上移，保证输入可见
    // （落字位置仍是原落点，确认后文字回到落点，可再拖动）。
    CGFloat maxCenterY = self.view.bounds.size.height * 0.42;
    center.y = MIN(center.y, maxCenterY);
    center.x = MAX(width / 2 + 8,
                   MIN(self.view.bounds.size.width - width / 2 - 8, center.x));
    center.y = MAX(height / 2 + 60, center.y);
    textView.frame = CGRectMake(center.x - width / 2, center.y - height / 2,
                                width, height);
}

- (void)textViewDidChange:(UITextView *)textView {
    [self layoutInlineTextView]; // 输入实时预览，框随内容长高
}

- (BOOL)textView:(UITextView *)textView
    shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) { // 回车 = 完成
        [self finishInlineText:YES];
        return NO;
    }
    return YES;
}

- (void)inlineTextBackdropTapped { [self finishInlineText:YES]; }
- (void)inlineTextDoneTapped { [self finishInlineText:YES]; }
- (void)inlineTextCancelTapped { [self finishInlineText:NO]; }

- (void)finishInlineText:(BOOL)commit {
    UITextView *textView = self.inlineTextView;
    if (!textView) return;
    NSString *text = [textView.text
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
    CGPoint point = self.inlineTextPoint;
    self.inlineTextView = nil;
    [textView resignFirstResponder];
    [textView removeFromSuperview];
    [self.inlineTextBackdrop removeFromSuperview];
    self.inlineTextBackdrop = nil;
    STSetForcedActiveState(NO);
    if (commit && text.length) {
        [self commitTextAnnotation:text atNormalizedPoint:point];
    }
}

- (void)commitTextAnnotation:(NSString *)text atNormalizedPoint:(CGPoint)point {
    if (!text.length || !self.canvas) return;
    STEditorAnnotation *annotation = [[STEditorAnnotation alloc] init];
    annotation.kind = STAnnotationKindText;
    annotation.text = text;
    annotation.color = [self currentStrokeColor];
    annotation.thicknessScale = [self currentThicknessScale];
    CGFloat minSide = MAX(1.0, MIN(self.canvas.bounds.size.width, self.canvas.bounds.size.height));
    annotation.creationZoom = 1.0; // 旧字段：字号图像坐标固定，不随缩放折算
    annotation.creationMinSide = minSide;
    annotation.lineWidth = STEditorBaseFontSize(STToolText) *
        [self currentThicknessScale] / minSide;
    CGPoint clamped = CGPointMake(MIN(MAX(0.02, point.x), 0.98), MIN(MAX(0.02, point.y), 0.98));
    annotation.start = clamped;
    annotation.end = clamped;
    [self.canvas commitExternalAnnotation:annotation];
    [self haptic:UIImpactFeedbackStyleMedium];
}

#pragma mark rendering / actions

// 纯输入渲染：主线程捕获状态、后台执行，保存/复制/套壳共用，不碰 VC 状态。
static UIImage *STEditorRenderFromInputs(NSString *fullPath, NSString *origPath,
                                         BOOL sourcePreview, BOOL framed,
                                         UIImage *baseImage, UIImage *origImage,
                                         NSArray<STEditorAnnotation *> *annotations,
                                         UIImage *shellImage,
                                         NSArray<NSNumber *> *quadNormalized,
                                         CGRect contentRect) {
    UIImage *fullBase = fullPath.length
        ? STEditorLoadFullImage(fullPath, baseImage)
        : ((sourcePreview && !framed)
           ? STEditorLoadFullImage(origPath, origImage)
           : baseImage);
    if (!fullBase.CGImage) fullBase = baseImage;
    // 未套壳、未裁切时保留输入截图原始像素；套壳预览则从磁盘临时 PNG 读回原分辨率再合成。
    // shellImage 与底图同画布对齐（套壳合成图/其裁切图），高亮只压壳内原图。
    return STEditorRenderImage(fullBase, annotations, shellImage, quadNormalized, contentRect) ?: fullBase;
}

- (UIImage *)renderedImage {
    if (self.renderedImageCache && self.renderedImageVersion == self.stateVersion)
        return self.renderedImageCache;
    UIImage *image = STEditorRenderFromInputs(self.fullResolutionBaseImagePath,
                                              self.originalSourceImagePath,
                                              self.baseImageIsSourcePreview, self.framed,
                                              (self.framed && self.framedFullImage) ? self.framedFullImage : self.baseImage,
                                              self.originalSourceImage,
                                              [self.canvas.annotations copy],
                                              self.framedShellImage,
                                              self.frameQuadNormalized,
                                              self.frameContentRect);
    if (image) {
        self.renderedImageCache = image;
        self.renderedImageVersion = self.stateVersion;
    }
    return image;
}
// 当前版本已缓存的渲染图/PNG（无则 nil，后台补算后回填）。
- (UIImage *)cachedRenderedImage {
    return (self.renderedImageCache && self.renderedImageVersion == self.stateVersion)
        ? self.renderedImageCache : nil;
}
- (NSData *)cachedRenderedPNG {
    return (self.renderedPNGCache && self.renderedPNGVersion == self.stateVersion)
        ? self.renderedPNGCache : nil;
}
- (void)storeRenderedCacheImage:(UIImage *)image png:(NSData *)png version:(NSUInteger)version {
    if (version != self.stateVersion) return; // 期间内容已变，旧结果不入缓存
    if (image) {
        self.renderedImageCache = image;
        self.renderedImageVersion = version;
    }
    if (png) {
        self.renderedPNGCache = png;
        self.renderedPNGVersion = version;
    }
}

- (void)copyPressed {
    if ([self editorBusy] || self.finished) return; // 连点只交付一次
    self.deliveringInFlight = YES;
    [self refreshBusyState];
    NSUInteger version = self.stateVersion;
    UIImage *cached = [self cachedRenderedImage];
    NSString *fullPathIn = self.fullResolutionBaseImagePath;
    NSString *origPathIn = self.originalSourceImagePath;
    BOOL sourcePreview = self.baseImageIsSourcePreview;
    BOOL framed = self.framed;
    UIImage *baseIn = (self.framed && self.framedFullImage) ? self.framedFullImage : self.baseImage;
    UIImage *origIn = self.originalSourceImage;
    UIImage *shellIn = self.framedShellImage; // 高亮只压壳内原图，壳本体不灰
    NSArray<NSNumber *> *quadIn = self.frameQuadNormalized; // 面纱跟套壳几何走
    CGRect contentRectIn = self.frameContentRect;
    STEditorFrameFullJob *frameJob = self.framed ? self.frameJob : nil;
    NSArray<STEditorAnnotation *> *annotations = STCopyAnnotations(self.canvas.annotations);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            // 套壳全图未就绪时等全图再交付，绝不交付小图预览。
            UIImage *baseForRender = baseIn;
            if (!cached && frameJob) {
                CFAbsoluteTime waitStart = CFAbsoluteTimeGetCurrent();
                UIImage *full = [frameJob fullImageForDelivery];
                if (full) baseForRender = full;
                STDiagLog([NSString stringWithFormat:
                    @"editor copy wait full %.0fms ok=%d",
                    (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0,
                    (int)(full != nil)]);
            }
            UIImage *image = cached ?: STEditorRenderFromInputs(fullPathIn, origPathIn,
                                                                sourcePreview, framed,
                                                                baseForRender, origIn, annotations,
                                                                shellIn, quadIn, contentRectIn);
            dispatch_async(dispatch_get_main_queue(), ^{
                STEditorViewController *strong = weakSelf;
                if (!strong) return;
                strong.deliveringInFlight = NO;
                if (strong.finished) return; // 已退出：不交付、不重复关界面
                if (!image) {
                    [strong refreshBusyState];
                    [strong showToast:@"复制失败，请重试"];
                    return;
                }
                [strong storeRenderedCacheImage:image png:nil version:version];
                UIPasteboard.generalPasteboard.image = image;
                [STFreezeSelectController recordHistoryImage:image kind:@"copy"];
                [strong haptic:UIImpactFeedbackStyleMedium];
                // 与保存一致：复制后退出编辑界面；成功只显示
                // 自动消失小提示（常驻窗胶囊），不用点确定。
                [strong finishEditor];
                [STFreezeSelectController showSuccessToast:@"已复制"];
            });
        }
    });
}

- (void)cancelPressed {
    if ([self editorBusy]) return; // 套壳/保存/复制中不取消，避免回调落空与临时文件泄漏
    [self finishEditor];
}

- (void)frameButtonTouchDown {
    [self.frameLongPressTimer invalidate];
    self.frameLongPressTimer = nil;
    if ([self editorBusy] || self.finished || self.cropping) return;
    self.frameLongPressTimer = [NSTimer
        scheduledTimerWithTimeInterval:0.45 target:self
        selector:@selector(frameLongPressTimerFired) userInfo:nil repeats:NO];
}

- (void)frameButtonTouchEnded {
    // 滑出/松手在外/系统取消：停表；长按已触发时短等松手点按来
    // 消费标记，无点按则清掉，免误吞下一次点按套壳。
    [self.frameLongPressTimer invalidate];
    self.frameLongPressTimer = nil;
    if (!self.frameLongPressFired) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        weakSelf.frameLongPressFired = NO;
    });
}

- (void)frameLongPressTimerFired {
    self.frameLongPressTimer = nil;
    if ([self editorBusy] || self.finished || self.cropping) return;
    self.frameLongPressFired = YES;
    self.frameLongPressFiredAt = CFAbsoluteTimeGetCurrent();
    [self haptic:UIImpactFeedbackStyleMedium];
    STDiagLog(@"editor frame longpress fired");
    STEditorFramePickerController *picker =
        [[STEditorFramePickerController alloc]
            initWithStyle:UITableViewStyleInsetGrouped];
    picker.mode = 0;
    picker.selectionOverride = (self.framed && self.framedIdentifier.length)
        ? self.framedIdentifier
        : (self.sourceIsRegion
            ? (self.localRegionFrameIdentifier.length
                ? self.localRegionFrameIdentifier
                : (STSelectedRegionFrame() ?: STSelectedFrame()))
            : self.localFrameIdentifier);
    __weak typeof(self) weakSelf = self;
    picker.onPick = ^(NSString *identifier) {
        [weakSelf switchFrameToIdentifier:identifier];
    };
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    // 从最上层呈现：编辑器是自有高层窗口的根 VC，已有弹窗时
    // 叠在弹窗上而不是被它盖住/呈现失败。
    UIViewController *presenter = self;
    while (presenter.presentedViewController)
        presenter = presenter.presentedViewController;
    [presenter presentViewController:nav animated:YES completion:^{
        STDiagLog([NSString stringWithFormat:
            @"editor frame picker presented=%d",
            (int)(weakSelf.presentedViewController != nil)]);
    }];
}

// 长按选定素材后切换：原子切换。已套壳时绝不先恢复套壳前原图上屏
// （旧逻辑先 pushUndo+restore 原图再异步套新壳：闪一下原图、套壳后
// 新画的标注不在旧快照里被丢、合成失败又停在原图像撤销了一步且
// 重做栈已被 pushUndo 清掉）。新逻辑：旧壳画面与标注原样保持到
// 新壳预览合成成功，成功才在主线程一次性提交（只入一步撤销，
// 撤销回旧壳原样）；解析/合成失败只弹提示，底图、标注、撤销/重做
// 栈、全局选择全不动。套壳后标注在后台按旧壳 quad 逆映射回原图
// 坐标，与套壳前标注合并烘进新壳，标注跟随原图内容不丢不偏。
// 选的正是当前素材且已套壳则不动。
- (void)switchFrameToIdentifier:(NSString *)identifier {
    if (!identifier.length || [self editorBusy] || self.finished) return;
    NSString *effective = (self.framed && self.framedIdentifier.length)
        ? self.framedIdentifier
        : (self.sourceIsRegion
            ? (self.localRegionFrameIdentifier.length
                ? self.localRegionFrameIdentifier
                : (STSelectedRegionFrame() ?: STSelectedFrame()))
            : (self.localFrameIdentifier.length
                ? self.localFrameIdentifier : STSelectedFrame()));
    if (self.framed && [effective isEqualToString:identifier]) return;
    if (!self.framed) {
        [self applyFrameWithIdentifier:identifier switchSource:nil];
        return;
    }
    if (!self.preFrameSnapshot ||
        ![self ensureSnapshotImageLoaded:self.preFrameSnapshot]) {
        // 套壳前原图已落盘、内存告警只丢内存图并在此读回；走到
        // 这里只剩落盘文件真丢了的极端情况，才明说失败。
        [self showAlertTitle:@"无法切换套壳"
                     message:@"套壳前原图暂时无法读取，已取消切换。当前编辑未受影响，可先保存或复制。"];
        return;
    }
    if (self.canvas.annotations.count && self.frameQuadNormalized.count < 8) {
        [self showAlertTitle:@"无法切换套壳"
                     message:@"当前套壳的屏幕区位置未知，切换会让已有标注错位，已取消切换。当前编辑未受影响。"];
        return;
    }
    [self applyFrameWithIdentifier:identifier
                      switchSource:self.preFrameSnapshot];
}

- (void)framePressed {
    [self.frameLongPressTimer invalidate];
    self.frameLongPressTimer = nil;
    if (self.frameLongPressFired) {
        // 长按已弹选择页：这次松手点按吞掉，不套壳/不取消套壳。
        // 选择页已关且触发已久的残留标记不吞正常点按。
        BOOL suppress = self.presentedViewController != nil ||
            CFAbsoluteTimeGetCurrent() - self.frameLongPressFiredAt < 1.0;
        self.frameLongPressFired = NO;
        if (suppress) return;
    }
    if ([self editorBusy] || self.finished) return;
    if (self.framed) {
        // 取消套壳：切回套壳前缓存图，不等后台全图/编码；只置
        // cancelled 让后台尽早放弃（重做回来保存时 delivery 会
        // 重算）。套壳后新画的标注活在套壳图坐标里，必须按旧壳
        // quad 逆映射回原图坐标、与套壳前标注合并后一起恢复
        // （与切换素材同一逻辑）；直接恢复套壳前快照会把这批
        // 标注整批丢掉。映射不了就明说并停在当前画面，绝不
        // 静默丢标注。
        CFAbsoluteTime cancelStart = CFAbsoluteTimeGetCurrent();
        if (!self.preFrameSnapshot ||
            ![self ensureSnapshotImageLoaded:self.preFrameSnapshot]) {
            if (self.canvas.annotations.count) {
                // 内存告警已释放套壳前原图：没有干净原图可映射，
                // 让主人选：停在当前画面保标注，或放弃标注取消。
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:@"无法保留标注取消套壳"
                    message:@"套壳前原图暂时无法读取，套壳后画的标注无法映射回原图。继续取消将丢弃这些标注。"
                    preferredStyle:UIAlertControllerStyleAlert];
                __weak typeof(self) weakSelf = self;
                [alert addAction:[UIAlertAction actionWithTitle:@"保留标注"
                    style:UIAlertActionStyleCancel handler:nil]];
                [alert addAction:[UIAlertAction actionWithTitle:@"丢弃标注取消套壳"
                    style:UIAlertActionStyleDestructive
                    handler:^(__unused UIAlertAction *action) {
                        STEditorViewController *strong = weakSelf;
                        if (!strong || [strong editorBusy] || !strong.framed)
                            return;
                        strong.frameJob.cancelled = YES;
                        [strong undoPressed];
                    }]];
                [self presentViewController:alert animated:YES completion:nil];
                return;
            }
            self.frameJob.cancelled = YES;
            [self undoPressed];
            return;
        }
        STEditorSnapshot *snapshot = self.preFrameSnapshot;
        if (self.canvas.annotations.count) {
            if (self.frameQuadNormalized.count < 8) {
                [self showAlertTitle:@"无法取消套壳"
                             message:@"当前套壳的屏幕区位置未知，取消会让已有标注错位或丢失，已取消操作。当前编辑未受影响，可先保存或复制。"];
                return;
            }
            NSArray<STEditorAnnotation *> *mapped =
                STEditorMapAnnotationsToSource(
                    STCopyAnnotations(self.canvas.annotations),
                    self.frameQuadNormalized, self.frameContentRect,
                    self.baseImage.size, snapshot.image.size);
            if (!mapped) {
                [self showAlertTitle:@"无法取消套壳"
                             message:@"已有标注无法映射回原图，已取消操作。当前编辑未受影响，可先保存或复制。"];
                return;
            }
            // 合并快照：原图/样式/更早的套壳前快照全保留，标注
            // = 套壳前标注 + 逆映射回来的套壳后标注。标注未烘进
            // 底图整批活在画布时（有高亮套壳），画布逆映射即全集
            // （含套壳后增删改），再合并套壳前标注会重复/复活已删。
            STEditorSnapshot *merged = [self copyOfSnapshot:snapshot];
            // 身份去重兜底：标记判断与标注来源不一致时，同一高亮
            // 在快照与画布各一份也不会合并出两个洞。
            merged.annotations = STEditorDedupeAnnotations(
                self.annotationsCarriedThroughFrame
                ? mapped
                : [STCopyAnnotations(snapshot.annotations)
                    arrayByAddingObjectsFromArray:mapped]);
            merged.annotationsCarriedThroughFrame = NO;
            snapshot = merged;
        }
        self.frameJob.cancelled = YES;
        [self pushUndoState]; // 撤销可回套壳态（含套壳后标注原样）
        self.preFrameSnapshot = nil;
        [self restoreSnapshot:snapshot];
        STDiagLog([NSString stringWithFormat:
            @"editor unframe %.0fms",
            (CFAbsoluteTimeGetCurrent() - cancelStart) * 1000.0]);
        return;
    }
    [self applyFrameWithIdentifier:nil switchSource:nil];
}

// identifier 非空 = 长按切换选定的素材；nil = 点按套壳，用当前
// 选定素材（编辑器本地选定优先于全局 active.stf）。switchSource
// 非空 = 已套壳切换素材：合成输入取套壳前原图快照，标注 = 套壳前
// 标注 + 套壳后标注逆映射回原图坐标的合并全集；当前画面在合成
// 期间原样保持（只锁交互），预览成功才一次性提交、只入一步撤销。
// 选定素材先在
// 本进程解析壳图+quad 直接合成，发布到共享目录只是尽力同步全局
// 选择：SpringBoard 沙盒写不了 jbroot 共享目录（EPERM 1）时也不
// 挡本次切换，本地选定记在 localFrameIdentifier 供后续点按复用。
// 发布延到预览合成成功之后：解析/合成失败时全局选择也不被改动，
// 失败零副作用。
- (void)applyFrameWithIdentifier:(NSString *)identifier
                    switchSource:(STEditorSnapshot *)switchSource {
    if ([self editorBusy] || self.finished) return;
    if (self.framed && !switchSource) return;
    BOOL switching = switchSource != nil;
    // 与拉框直点套壳同一路径：选区图走区域套壳（居中 aspect-fit、
    // 不拉伸、无背景填充、透明空白），整屏图走 cfg+png 原合成。
    // 小图预览先行：显示尺寸（宽 ≤ 屏幕宽 2 倍）合成预览立即上屏
    // 解锁，每个壳素材切换都走此路；全分辨率合成后台补（只算图、
    // 不编码），保存/复制时等全图不降质、交付时才快速编码。
    // 预览期间 busy 锁定防标注被清，画面本身不换、不清标注。
    BOOL region = switching ? switchSource.sourceIsRegion : self.sourceIsRegion;
    // 区域图编辑认区域套壳素材、全屏图认全屏素材，两套分开
    // （夕熙定）；本地选定也分开记，裁切变区域图不串全屏那套。
    NSString *effectiveIdentifier = identifier.length
        ? identifier
        : (region ? self.localRegionFrameIdentifier
                  : self.localFrameIdentifier);
    BOOL alreadyBaked = switching ? switchSource.watermarkBaked
                                  : self.watermarkBaked;
    BOOL watermarkWanted = !alreadyBaked && STWatermarkShotEnabled() &&
        STWatermarkFrameEnabled() && STWatermarkReady();
    BOOL watermarkAfter = STWatermarkModeValue() == STWatermarkModeAfterFrame;
    __block NSString *fullPathIn = switching
        ? switchSource.fullResolutionBaseImagePath
        : self.fullResolutionBaseImagePath;
    NSString *origPathIn = self.originalSourceImagePath;
    BOOL sourcePreview = switching ? switchSource.baseImageIsSourcePreview
                                   : self.baseImageIsSourcePreview;
    UIImage *previewBaseIn = switching ? switchSource.image : self.baseImage;
    UIImage *baseIn = previewBaseIn;
    UIImage *origIn = self.originalSourceImage;
    if (!previewBaseIn.CGImage) return; // 无源图不进忙碌态、不动任何状态
    NSArray<STEditorAnnotation *> *currentAnnotations =
        STCopyAnnotations(self.canvas.annotations);
    NSArray<STEditorAnnotation *> *sourceAnnotations = switching
        ? STCopyAnnotations(switchSource.annotations) : nil;
    NSArray<NSNumber *> *oldQuad = switching ? self.frameQuadNormalized : nil;
    NSArray<NSNumber *> *strongQuadIn = self.frameQuadNormalized;
    CGRect strongContentRectIn = self.frameContentRect;
    // 旧高亮洞（当前画布归一化坐标）：提交后定向失效旧洞区域，
    // 新面纱覆盖清掉，不整层重绘也不残留旧洞白块。
    NSMutableArray<NSValue *> *oldHoleRects = [NSMutableArray array];
    for (STEditorAnnotation *annotation in currentAnnotations)
        if (annotation.kind == STAnnotationKindHighlight)
            [oldHoleRects addObject:
                [NSValue valueWithCGRect:annotation.rect]];
    BOOL hadOldShell = self.framedShellImage.CGImage != nil;
    CGRect oldContentRect = switching ? self.frameContentRect
                                      : CGRectMake(0, 0, 1, 1);
    CGSize framedSize = self.baseImage.size;
    CGSize sourceSize = previewBaseIn.size;
    BOOL carriedBefore = switching && self.annotationsCarriedThroughFrame;
    // 源图本身含壳（套壳后裁切再套壳）时，烘标注的高亮面纱也要
    // 只压壳内原图；普通原图为 nil，走黑面纱不变。
    UIImage *sourceShell = switching ? switchSource.framedShellImage
                                     : self.framedShellImage;
    CGFloat previewMaxWidth = MAX(320.0, self.view.bounds.size.width * 2.0);
    STEditorSnapshot *before = switching ? nil : [self makeSnapshot];
    self.framingInFlight = YES;
    [self refreshBusyState];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            // 套壳前原图落盘（后台编码不卡主线程）：底图无磁盘源时
            // 写临时文件，之后内存告警丢内存图也能读回切换/取消。
            __block NSString *spilledPath = nil;
            if (!fullPathIn.length && !sourcePreview &&
                previewBaseIn.CGImage) {
                spilledPath = STEditorWriteTempPNG(previewBaseIn);
                if (spilledPath.length) fullPathIn = spilledPath;
            }
            // 切换时先合并标注：套壳后标注逆映射回原图坐标。映射
            // 失败即零副作用放弃（不解析素材、不发布全局、不动状态）。
            NSArray<STEditorAnnotation *> *annotations = currentAnnotations;
            if (switching) {
                NSArray<STEditorAnnotation *> *mapped =
                    STEditorMapAnnotationsToSource(currentAnnotations, oldQuad,
                                                  oldContentRect, framedSize,
                                                  sourceSize);
                if (!mapped) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        STEditorViewController *strong = weakSelf;
                        if (!strong) return;
                        strong.framingInFlight = NO;
                        [strong refreshBusyState];
                        if (!strong.finished)
                            [strong showAlertTitle:@"无法切换套壳"
                                message:@"已有标注无法映射到新素材，已取消切换。当前编辑未受影响。"];
                    });
                    return;
                }
                // 标注未烘进旧壳底图时画布逆映射即全集，不再合并
                // 套壳前标注（重复/复活已删）；烘过时画布只有套壳
                // 后标注，必须与套壳前合并。
                annotations = carriedBefore ? mapped
                    : [sourceAnnotations arrayByAddingObjectsFromArray:mapped];
            }
            // 身份去重：同一标注快照/画布各一份只留最新一份，
            // 高亮洞随标注映射到新壳只有一个，不残留旧洞。
            annotations = STEditorDedupeAnnotations(annotations);
            NSError *frameError = nil;
            STActiveFrame *selection = nil;
            UIImage *shell = nil;
            STQuad quad = {0};
            BOOL haveShell = NO;
            BOOL publishFailed = NO;
            BOOL publishAfterPreview = NO;
            NSString *resolvedIdentifier = effectiveIdentifier;
            if (effectiveIdentifier.length) {
                // 本地解析优先：素材读不到才真失败（弹窗说明素材
                // 问题）；共享目录写不进不再冒充素材失败。
                NSString *resolveError = nil;
                if (!STEditorResolveFrameShell(effectiveIdentifier,
                                               &shell, &quad,
                                               &resolveError)) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        STEditorViewController *strong = weakSelf;
                        if (!strong) return;
                        strong.framingInFlight = NO;
                        [strong refreshBusyState];
                        if (!strong.finished)
                            [strong showAlertTitle:@"套壳失败"
                                message:resolveError
                                    ?: @"当前套壳素材无法读取，请重新选择。"];
                    });
                    return;
                }
                haveShell = shell.CGImage != nil;
                // 尽力同步全局选择（其他进程下次套壳用新素材）；
                // 已是全局选定就不重复发布。发布在预览成功后做，
                // 失败只记日志，本地选定兜底，本次及本次编辑内
                // 后续套壳照常。
                publishAfterPreview = region
                    ? ![STSelectedRegionFrame()
                        isEqualToString:effectiveIdentifier]
                    : ![STSelectedFrame()
                        isEqualToString:effectiveIdentifier];
            } else {
                selection = region
                    ? [STActiveFrame openRegionWithError:&frameError]
                    : [STActiveFrame openWithError:&frameError];
                if (!selection && frameError.code == ENOENT) {
                    // 无全局选定：先本地直接用内置壳合成，落内置为
                    // 全局延到预览成功后，合成失败不改全局选择。
                    NSString *resolveError = nil;
                    haveShell = STEditorResolveFrameShell(
                        ST_BUILTIN_ID, &shell, &quad, &resolveError);
                    if (haveShell) {
                        resolvedIdentifier = ST_BUILTIN_ID;
                        publishAfterPreview = YES;
                    }
                }
                if (selection) {
                    resolvedIdentifier = selection.identifier;
                    if (!haveShell)
                        haveShell = STEditorCachedShell(selection, &shell, &quad);
                }
            }
            CFAbsoluteTime tShell = CFAbsoluteTimeGetCurrent();
            // 有高亮时不烘标注进套壳底图（面纱烘死后再拉高亮叠
            // 第二层）：先拿到屏幕区几何，整批标注正映射后活在
            // 画布上，底图保持亮、面纱只一层。几何拿不到（壳图
            // 解析不到）才退回旧烘焙路，不挡套壳本身。
            BOOL hasHighlight = NO;
            for (STEditorAnnotation *annotation in annotations)
                if (annotation.kind == STAnnotationKindHighlight)
                    hasHighlight = YES;
            if (hasHighlight && selection && !haveShell)
                haveShell = STEditorCachedShell(selection, &shell, &quad);
            NSArray<NSNumber *> *newQuad = nil;
            CGRect newContentRect = CGRectMake(0, 0, 1, 1);
            UIImage *veilShell = nil; // 高亮面纱用壳图（与合成图同方向对齐）
            if (haveShell) {
                // 长截图素材全屏比例差大时壳自适应原图（延伸段
                // 拉伸、内容贴满屏幕区）：几何按自适应输出口径记
                // （内容矩形单位方），面纱壳图也换自适应后的壳身，
                // 标注映射/高亮色调才与成品对齐，不按旧壳比例错位。
                BOOL adapted = NO;
                if (!region && resolvedIdentifier.length) {
                    STScrollshotLayout ssLayout;
                    CGSize shellPixelSize = CGSizeMake(
                        CGImageGetWidth(shell.CGImage),
                        CGImageGetHeight(shell.CGImage));
                    if (STScrollshotLayoutForIdentifier(resolvedIdentifier,
                            shellPixelSize, &ssLayout) &&
                        STScrollshotAdaptedQuadNormalized(
                            sourceSize, shellPixelSize, quad, ssLayout,
                            &newQuad)) {
                        adapted = YES;
                        newContentRect = CGRectMake(0, 0, 1, 1);
                        veilShell = STScrollshotAdaptedShellImage(
                            sourceSize, shell, quad, ssLayout) ?: shell;
                    }
                }
                if (!adapted) {
                    STEditorFrameGeometry(shell, quad, sourceSize,
                                          region,
                                          &newQuad, &newContentRect);
                    // 合成层横竖不一致时会把壳转横，面纱壳图按同一
                    // 判定/方向转，色调图才与底图壳本体对齐。
                    veilShell = shell;
                    STQuad veilQuad = quad;
                    STRotateShellForAspect(
                        sourceSize.width / MAX(1.0, sourceSize.height),
                        &veilShell, &veilQuad,
                        UIDevice.currentDevice.orientation ==
                            UIDeviceOrientationLandscapeRight);
                }
            }
            BOOL carryAnnotations = hasHighlight && newQuad.count >= 8;
            NSArray<STEditorAnnotation *> *bakeAnnotations =
                carryAnnotations ? @[] : annotations;
            UIImage *preview = nil;
            STEditorImageSampler *sampler = nil;
            BOOL bakedNow = alreadyBaked;
            if (selection || haveShell) {
                UIImage *smallInput = STEditorDownscaleImage(
                    previewBaseIn, previewMaxWidth, 0);
                UIImage *current = STEditorRenderImage(smallInput, bakeAnnotations, sourceShell,
                        switching ? oldQuad : strongQuadIn, switching ? oldContentRect : strongContentRectIn)
                    ?: smallInput;
                UIImage *watermarkImage = watermarkWanted
                    ? STEditorWatermarkImage() : nil;
                if (watermarkImage && !watermarkAfter) {
                    UIImage *marked = STWatermarkApplyToImage(current, watermarkImage);
                    if (marked) { current = marked; bakedNow = YES; }
                }
                preview = haveShell
                    ? STEditorApplyFramePreview(selection, shell, quad,
                                                current, region, previewMaxWidth,
                                                resolvedIdentifier)
                    : STEditorDownscaleImage(
                        STEditorApplyFrame(selection, current, region),
                        previewMaxWidth, 0);
                if (preview && watermarkImage && watermarkAfter) {
                    UIImage *marked = STWatermarkApplyToImage(preview, watermarkImage);
                    if (marked) { preview = marked; bakedNow = YES; }
                }
                if (preview) {
                    if ([preview respondsToSelector:@selector(prepareForDisplay)])
                        preview = [preview performSelector:@selector(prepareForDisplay)] ?: preview;
                    sampler = [[STEditorImageSampler alloc] initWithImage:preview];
                }
            }
            // 全局发布只在预览成功后做：失败路径零副作用。活标注
            // 正映射也在发布前：映射失败整单放弃，底图/标注/撤销
            // 栈/全局选择全不动，绝不提交一幅丢了标注的亮底图。
            NSArray<STEditorAnnotation *> *carriedAnnotations = nil;
            BOOL carryMapFailed = NO;
            if (preview && carryAnnotations) {
                carriedAnnotations = STEditorMapAnnotationsToFramed(
                    STCopyAnnotations(annotations), newQuad, newContentRect,
                    preview.size, sourceSize);
                if (!carriedAnnotations) carryMapFailed = YES;
            }
            if (preview && !carryMapFailed) {
                if (publishAfterPreview && resolvedIdentifier.length &&
                    !(region
                        ? STSetSelectedRegionFrame(resolvedIdentifier,
                                                   &frameError)
                        : STSetSelectedFrame(resolvedIdentifier,
                                             &frameError))) {
                    publishFailed = YES;
                    STDiagLog([NSString stringWithFormat:
                        @"editor frame publish failed id=%@ err=%ld %@; "
                        @"applying locally", resolvedIdentifier,
                        (long)frameError.code,
                        frameError.localizedDescription ?: @""]);
                }
            }
            CFAbsoluteTime tPreview = CFAbsoluteTimeGetCurrent();
            STDiagLog([NSString stringWithFormat:
                @"editor frame preview shell=%.0fms composite=%.0fms size=%.0fx%.0f carry=%d",
                (tShell - t0) * 1000.0, (tPreview - tShell) * 1000.0,
                preview.CGImage ? (CGFloat)CGImageGetWidth(preview.CGImage) : 0,
                preview.CGImage ? (CGFloat)CGImageGetHeight(preview.CGImage) : 0,
                (int)carryAnnotations]);
            dispatch_async(dispatch_get_main_queue(), ^{
                STEditorViewController *strong = weakSelf;
                if (!strong) return;
                strong.framingInFlight = NO;
                if (strong.finished) {
                    [strong refreshBusyState];
                    return;
                }
                if (!preview || carryMapFailed) {
                    // 失败零副作用：底图、标注、撤销/重做栈、套壳前
                    // 快照、全局选择全未动，只解锁+提示。
                    [strong refreshBusyState];
                    [strong showAlertTitle:@"套壳失败"
                        message:carryMapFailed
                            ? @"已有标注无法映射到套壳素材，已取消套壳。当前编辑未受影响。"
                            : @"当前套壳素材无法合成，请重新选择。"];
                    return;
                }
                // 一次性提交：只入一步撤销（切换/套壳前画面原样，
                // 含旧壳、标注与套壳前快照），不吞之前的编辑步，
                // 也不留「原图中间态」让撤销多走一步。
                [strong pushUndoState];
                [strong haptic:UIImpactFeedbackStyleMedium];
                if (effectiveIdentifier.length) {
                    // 发布成功：全局已是这套，本地记录清掉；失败：
                    // 本次编辑内认本地选定，静默不提示同步失败
                    // （主人定版：套壳不要同步提示）。
                    if (region)
                        strong.localRegionFrameIdentifier = publishFailed
                            ? effectiveIdentifier : nil;
                    else
                        strong.localFrameIdentifier = publishFailed
                            ? effectiveIdentifier : nil;
                    if (!publishFailed)
                        STPost(ST_CHANGED);
                } else if (publishFailed && resolvedIdentifier.length) {
                    if (region)
                        strong.localRegionFrameIdentifier =
                            resolvedIdentifier;
                    else
                        strong.localFrameIdentifier = resolvedIdentifier;
                }
                strong.frameJob.cancelled = YES; // 旧壳全图任务作废
                if (switching) {
                    // 新的套壳前快照 = 原快照 + 合并标注全集：取消
                    // 套壳回到原图时全部标注都在，再切换也不丢。
                    STEditorSnapshot *newPre =
                        [strong copyOfSnapshot:switchSource];
                    newPre.annotations = annotations;
                    newPre.annotationsCarriedThroughFrame = NO;
                    newPre.frameQuadNormalized = nil;
                    newPre.frameContentRect = CGRectMake(0, 0, 1, 1);
                    newPre.framedIdentifier = nil;
                    strong.preFrameSnapshot = newPre;
                } else {
                    strong.preFrameSnapshot = before;
                }
                if (spilledPath.length) {
                    [strong.temporaryImagePaths addObject:spilledPath];
                    if (!strong.preFrameSnapshot
                            .fullResolutionBaseImagePath.length)
                        strong.preFrameSnapshot
                            .fullResolutionBaseImagePath = spilledPath;
                }
                strong.fullResolutionBaseImagePath = nil; // 全图只在内存，不再后台落盘
                strong.framedFullImage = nil;             // 全图就绪后回填
                strong.baseImage = preview;
                strong.baseImageIsSourcePreview = NO;
                strong.sampler = sampler;
                strong.canvas.sampler = sampler;
                strong.canvas.baseImage = preview;
                // 有高亮时整批标注活在画布（底图未烘、面纱一层）；
                // 无高亮旧路标注已烘进底图，画布清空。
                [strong.canvas.annotations setArray:
                    carriedAnnotations ?: @[]];
                strong.annotationsCarriedThroughFrame = carryAnnotations;
                strong.canvas.selectedIndex = -1;
                // 同步换图 + 同轮布局：清标注与新底图同一帧落位，
                // 不露一帧旧图无标注、也不先露原图。
                [strong.imageView setImageImmediately:preview];
                strong.framed = YES;
                strong.framedIdentifier = resolvedIdentifier;
                strong.frameQuadNormalized = newQuad;
                strong.frameContentRect = newContentRect;
                strong.framedShellImage = veilShell;
                strong.veilView.shellImage = veilShell; // 面纱只压壳内原图
                strong.veilView.quadNormalized = newQuad;
                strong.veilView.contentRect = newContentRect;
                strong.canvas.frameQuadNormalized = newQuad;
                strong.canvas.frameContentRect = newContentRect;
                strong.veilView.baseImage = preview; // 面纱接管口径跟新底图/标注走
                strong.watermarkBaked = bakedNow;
                [strong noteStateChanged];
                NSUInteger framedVersion = strong.stateVersion;
                // 全分辨率任务：输入在套壳时刻捕获，后台 utility
                // 计算；取消套壳置 cancelled 后各阶段尽早放弃。
                STEditorFrameFullJob *job = [[STEditorFrameFullJob alloc]
                    initWithCompute:^UIImage *(STEditorFrameFullJob *job) {
                        if (job.cancelled) return nil;
                        UIImage *fullInput = fullPathIn.length
                            ? STEditorLoadFullImage(fullPathIn, baseIn)
                            : ((sourcePreview)
                               ? STEditorLoadFullImage(origPathIn, origIn)
                               : baseIn);
                        if (!fullInput.CGImage) fullInput = baseIn;
                        UIImage *current = STEditorRenderImage(fullInput, bakeAnnotations, sourceShell,
                                switching ? oldQuad : strongQuadIn, switching ? oldContentRect : strongContentRectIn)
                            ?: fullInput;
                        if (job.cancelled) return nil;
                        UIImage *watermarkImage = watermarkWanted
                            ? STEditorWatermarkImage() : nil;
                        if (watermarkImage && !watermarkAfter) {
                            UIImage *marked = STWatermarkApplyToImage(current, watermarkImage);
                            if (marked) current = marked;
                        }
                        if (job.cancelled) return nil;
                        UIImage *output = haveShell
                            ? (STEditorApplyShell(shell, quad, current, region,
                                                  resolvedIdentifier)
                               ?: (selection
                                   ? STEditorApplyFrame(selection, current, region)
                                   : nil))
                            : STEditorApplyFrame(selection, current, region);
                        if (output && watermarkImage && watermarkAfter) {
                            UIImage *marked = STWatermarkApplyToImage(output, watermarkImage);
                            if (marked) output = marked;
                        }
                        return output;
                    }];
                strong.frameJob = job;
                [strong.view setNeedsLayout];
                [strong.view layoutIfNeeded];
                // 布局定版后定向失效面纱：新洞已随标注映射到新壳，
                // 只重绘旧洞+新洞+新旧屏幕区，旧洞被新面纱覆盖
                // 不残留，不整层重绘。画布整层失效的转发吞掉一次，
                // 免定向失效被覆盖。无高亮时面纱本透明，定向方法
                // 内部整层兜底清残影。
                NSMutableArray<NSValue *> *newHoleRects =
                    [NSMutableArray array];
                for (STEditorAnnotation *annotation in
                         carriedAnnotations ?: @[])
                    if (annotation.kind == STAnnotationKindHighlight)
                        [newHoleRects addObject:
                            [NSValue valueWithCGRect:annotation.rect]];
                strong.canvas.suppressNextVeilForward = YES;
                [strong.canvas setNeedsDisplay];
                [strong.veilView
                    invalidateVeilFromOldHoleRects:oldHoleRects
                                      toNewHoleRects:newHoleRects
                                     oldQuadNormalized:oldQuad
                                     newQuadNormalized:newQuad
                                           hadOldShell:hadOldShell];
                [strong refreshBusyState];
                [strong runFrameFullJob:job version:framedVersion];
            });
        }
    });
}

// 后台只算全分辨率成品图，绝不 PNG 编码/落盘（真机实证编码
// 5-11 秒且取消后堆积多任务）；编码只在保存交付时快速做一次。
// 串行队列：连点换壳/反复取消时旧任务排队后见 cancelled 直接
// 跳过，不再多任务并发抢 CPU。完成回填 framedFullImage/渲染
// 缓存（图，不含编码数据）；期间取消/换壳则丢弃不污染状态。
static dispatch_queue_t STEditorFrameFullQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create(
            "com.netskao.screenshottools.framefull",
            DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(queue,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    });
    return queue;
}
- (void)runFrameFullJob:(STEditorFrameFullJob *)job version:(NSUInteger)version {
    if (!job) return;
    @synchronized (job) {
        if (job.backgroundClaimed) return;
        job.backgroundClaimed = YES;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(STEditorFrameFullQueue(), ^{
        @autoreleasepool {
            if (job.cancelled) {
                // 排队期间已取消套壳：真正放弃，不算图不编码；
                // 放回认领，重做回套壳态可重新启动。
                @synchronized (job) { job.backgroundClaimed = NO; }
                STDiagLog(@"editor frame full skipped cancelled");
                return;
            }
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            UIImage *output = [job fullImage];
            STDiagLog([NSString stringWithFormat:
                @"editor frame full=%.0fms cancelled=%d ok=%d",
                (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                (int)job.cancelled, (int)(output != nil)]);
            if (!output) {
                // 计算被取消/失败：放回认领供重做时重启。
                @synchronized (job) { job.backgroundClaimed = NO; }
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                STEditorViewController *editor = weakSelf;
                if (!editor || editor.finished || !editor.framed ||
                    editor.frameJob != job || job.cancelled) return;
                editor.framedFullImage = output;
                // 期间已加标注则版本已变，缓存不入（保存时以
                // framedFullImage 为底图重渲染，不降质）。有高亮
                // 套壳时标注整批活在画布、output 是未烘标注的亮
                // 底图，同版本也不能入渲染缓存，否则保存/复制会
                // 直接交付无高亮无标注的图。
                if (!editor.canvas.annotations.count)
                    [editor storeRenderedCacheImage:output png:nil
                                            version:version];
            });
        }
    });
}

#pragma mark crop

- (void)layoutCropBar {
    if (!self.cropBar || CGRectIsEmpty(self.cropBar.bounds)) return;
    CGRect b = self.cropBar.bounds;
    // 裁切条与工具栏同高（96pt）：两行（30+6+34）整体垂直居中，
    // 不再顶对齐留 22pt 空底。h=96 时比例行 y=13、操作行 y=49。
    CGFloat groupTop = MAX(4.0, floor((b.size.height - 70.0) / 2.0));
    self.cropRatioScroll.frame = CGRectMake(6.0, groupTop, MAX(0.0, b.size.width - 12.0), 30.0);
    CGFloat x = 0.0;
    for (UIButton *button in self.cropRatioButtons) {
        CGSize fit = [button sizeThatFits:CGSizeMake(240.0, 30.0)];
        CGFloat w = MAX(46.0, ceil(fit.width) + 8.0);
        button.frame = CGRectMake(x, 0.0, w, 30.0);
        x += w + 6.0;
    }
    self.cropRatioScroll.contentSize = CGSizeMake(x, 30.0);
    CGFloat rowY = groupTop + 36.0, rowH = 34.0;
    self.cropCancelButton.frame = CGRectMake(12.0, rowY, 66.0, rowH);
    self.cropApplyButton.frame = CGRectMake(b.size.width - 12.0 - 66.0, rowY, 66.0, rowH);
    self.cropSizeLabel.frame = CGRectMake(84.0, rowY, MAX(0.0, b.size.width - 168.0), rowH);
}

- (void)refreshCropRatioButtons {
    for (NSUInteger i = 0; i < self.cropRatioButtons.count; i++) {
        UIButton *button = self.cropRatioButtons[i];
        BOOL selected = ((NSInteger)i == self.cropRatioIndex);
        button.backgroundColor = selected ? UIColor.systemBlueColor : UIColor.secondarySystemFillColor;
        [button setTitleColor:(selected ? UIColor.whiteColor : UIColor.labelColor) forState:UIControlStateNormal];
    }
}

- (void)updateCropSizeLabel {
    if (!self.cropOverlay || !self.baseImage) return;
    CGRect norm = [self.cropOverlay normalizedCropRect];
    CGImageRef cg = self.baseImage.CGImage;
    size_t pw = cg ? CGImageGetWidth(cg) : (size_t)llround(self.baseImage.size.width);
    size_t ph = cg ? CGImageGetHeight(cg) : (size_t)llround(self.baseImage.size.height);
    if (!pw || !ph) return;
    long w = MAX(1L, (long)llround(norm.size.width * (CGFloat)pw));
    long h = MAX(1L, (long)llround(norm.size.height * (CGFloat)ph));
    self.cropSizeLabel.text = [NSString stringWithFormat:@"%ld × %ld", w, h];
}

- (void)cropOverlayDidChange:(STCropOverlayView *)overlay {
    [self updateCropSizeLabel];
}

- (void)cropOverlayDidPanImageBy:(CGPoint)delta {
    // delta 是裁切区在图上反向移动的量（overlay 坐标）；底图同向
    // 平移 delta×缩放（屏幕 pt），框的屏幕位置保持不变。
    CGFloat z = MAX(0.05, self.zoomScale);
    self.zoomOffset = CGPointMake(self.zoomOffset.x + delta.x * z,
                                  self.zoomOffset.y + delta.y * z);
    [self clampZoomOffset];
    [self applyZoomTransform];
}

- (void)cropRatioPressed:(UIButton *)sender {
    if ([self editorBusy]) return;
    NSInteger index = sender.tag;
    if (index < 0 || index >= (NSInteger)self.cropRatioRatios.count) return;
    self.cropRatioIndex = index;
    CGFloat ratio = self.cropRatioRatios[(NSUInteger)index].doubleValue;
    self.cropAspectRatio = ratio;
    [self haptic:UIImpactFeedbackStyleLight];
    [self bounceButton:sender];
    [self refreshCropRatioButtons];
    [self.cropOverlay setAspectRatioPreservingCenter:ratio];
    // 切换比例后框居中舞台、图在框下平移对齐（苹果相册式）：只保
    // 图坐标中心时，放大平移过的画面里新框可能半截在屏外/跳位。
    if (self.cropOverlay) {
        CGRect c = self.cropOverlay.cropRect;
        CGSize b = self.cropOverlay.bounds.size;
        CGFloat z = MAX(0.05, self.zoomScale);
        self.zoomOffset = CGPointMake(
            -(CGRectGetMidX(c) - b.width / 2.0) * z,
            -(CGRectGetMidY(c) - b.height / 2.0) * z);
        [self applyZoomTransform];
        [self updateCropSizeLabel];
    }
}

- (void)cropPressed {
    if ([self editorBusy] || self.cropping || !self.baseImage) return;
    [self haptic:UIImpactFeedbackStyleLight];
    [self resetZoomAnimated:NO];
    [self.view layoutIfNeeded];
    self.cropping = YES;
    [self refreshBusyState]; // 裁切中禁用移动手势，裁切框拖动不被抢
    self.cropRatioIndex = 0;
    self.cropAspectRatio = 0.0;
    STEditorAnnotation *deselectedByCrop = [self.canvas selectedAnnotation];
    self.canvas.selectedIndex = -1;
    if (deselectedByCrop) [self.canvas invalidateAnnotation:deselectedByCrop]; // 只清手柄
    // 框挂舞台内（stageClip 子树）：捏合/双指平移手势在 stageClip 上，
    // 框若挂 self.view 盖住舞台，手指落在框上舞台收不到捏合（原 bug：
    // 裁切中不能放大缩小）。入框前已 resetZoom，canvas.frame 即图片矩形。
    STCropOverlayView *overlay = [[STCropOverlayView alloc] initWithFrame:self.canvas.frame];
    overlay.delegate = self;
    overlay.aspectRatio = 0.0;
    overlay.cropRect = overlay.bounds;
    overlay.alpha = 0.0;
    self.cropOverlay = overlay;
    [self.stageView addSubview:overlay];
    [self applyZoomTransform]; // 与底图同 center/transform/线宽补偿对齐
    [self refreshCropRatioButtons];
    [self updateCropSizeLabel];
    self.toolBar.hidden = YES;
    self.toolBar.alpha = 1.0;
    for (UIButton *button in @[self.cancelButton, self.frameButton, self.saveButton]) button.hidden = YES;
    self.cropBar.hidden = NO;
    self.cropBar.alpha = 0.0;
    [self layoutCropBar];
    [self.view bringSubviewToFront:self.cropBar];
    [UIView animateWithDuration:0.2 animations:^{
        overlay.alpha = 1.0;
        self.cropBar.alpha = 1.0;
    }];
}

- (void)exitCropModeAnimated:(BOOL)animated {
    if (!self.cropping) return;
    self.cropping = NO;
    [self refreshBusyState]; // 恢复移动模式的画布/手势开关状态
    STCropOverlayView *overlay = self.cropOverlay;
    self.cropOverlay = nil;
    self.toolBar.hidden = NO;
    self.toolBar.alpha = 1.0;
    for (UIButton *button in @[self.cancelButton, self.frameButton, self.saveButton]) button.hidden = NO;
    self.cropBar.hidden = YES;
    self.cropBar.alpha = 1.0;
    [self refreshToolButtons];
    [self refreshFrameButton];
    [self clampZoomOffset]; // 裁切中放行的偏移钳回通用范围
    [self applyZoomTransform];
    if (animated && overlay) {
        [UIView animateWithDuration:0.16 animations:^{ overlay.alpha = 0.0; } completion:^(BOOL finished) {
            [overlay removeFromSuperview];
        }];
    } else {
        [overlay removeFromSuperview];
    }
}

- (void)cropCancelPressed {
    [self haptic:UIImpactFeedbackStyleLight];
    [self exitCropModeAnimated:YES];
}

- (void)cropApplyPressed {
    if ([self editorBusy] || !self.cropping || !self.cropOverlay) return;
    CGRect norm = [self.cropOverlay normalizedCropRect];
    if (norm.origin.x < 0.002 && norm.origin.y < 0.002 &&
        CGRectGetMaxX(norm) > 0.998 && CGRectGetMaxY(norm) > 0.998) {
        [self showToast:@"未调整裁切范围"];
        [self exitCropModeAnimated:YES];
        return;
    }
    if (self.framed && self.frameJob && !self.framedFullImage &&
        ![self.frameJob peekFullImage]) {
        [self showToast:@"套壳全图生成中，请稍候再裁切"];
        return;
    }
    UIImage *flat = [self renderedImage];
    CGImageRef cg = flat.CGImage;
    if (!cg) { [self showToast:@"裁切失败"]; return; }
    size_t pw = CGImageGetWidth(cg), ph = CGImageGetHeight(cg);
    CGRect px = CGRectMake(norm.origin.x * (CGFloat)pw, norm.origin.y * (CGFloat)ph,
                           norm.size.width * (CGFloat)pw, norm.size.height * (CGFloat)ph);
    px = CGRectIntegral(CGRectIntersection(px, CGRectMake(0, 0, pw, ph)));
    if (!isfinite(px.size.width) || !isfinite(px.size.height) || px.size.width < 1.0 || px.size.height < 1.0) {
        [self showToast:@"裁切失败"];
        return;
    }
    CGImageRef cropped = CGImageCreateWithImageInRect(cg, px);
    if (!cropped) { [self showToast:@"裁切失败"]; return; }
    UIImage *result = [UIImage imageWithCGImage:cropped scale:flat.scale orientation:UIImageOrientationUp];
    CGImageRelease(cropped);
    if (!result) { [self showToast:@"裁切失败"]; return; }
    // 底图含壳时壳图同比例裁：裁后底图仍含壳，高亮面纱继续只压
    // 壳内原图、壳本体不灰（framed 已关，靠 framedShellImage 认）。
    UIImage *croppedShell = nil;
    CGImageRef shellCG = self.framedShellImage.CGImage;
    if (shellCG) {
        CGFloat sw = (CGFloat)CGImageGetWidth(shellCG);
        CGFloat sh = (CGFloat)CGImageGetHeight(shellCG);
        CGRect shellPx = CGRectIntegral(CGRectIntersection(
            CGRectMake(norm.origin.x * sw, norm.origin.y * sh,
                       norm.size.width * sw, norm.size.height * sh),
            CGRectMake(0, 0, sw, sh)));
        if (shellPx.size.width >= 1.0 && shellPx.size.height >= 1.0) {
            CGImageRef shellCropped =
                CGImageCreateWithImageInRect(shellCG, shellPx);
            if (shellCropped) {
                croppedShell = [UIImage imageWithCGImage:shellCropped
                                                    scale:1.0
                                              orientation:UIImageOrientationUp];
                CGImageRelease(shellCropped);
            }
        }
    }
    [self pushUndoState];
    [self haptic:UIImpactFeedbackStyleMedium];
    if (!self.framed) self.sourceIsRegion = YES; // 裁切后是区域图，套壳走区域套壳不拉伸
    // watermarkBaked 保留不清：套壳后裁切再套壳不重复叠水印（撤销快照亦含此标记）。
    NSData *resultPNG = UIImagePNGRepresentation(result); // 编码一次，落盘与保存/复制共用
    NSString *fullPath = STEditorWriteTempPNGData(resultPNG);
    self.fullResolutionBaseImagePath = fullPath;
    if (fullPath.length) [self.temporaryImagePaths addObject:fullPath];
    self.baseImage = fullPath.length ? STEditorPreviewImage(result) : result;
    self.baseImageIsSourcePreview = NO;
    self.framed = NO;
    self.annotationsCarriedThroughFrame = NO; // 裁切图已烘全部标注
    self.frameJob.cancelled = YES;
    self.frameJob = nil;
    self.framedFullImage = nil;
    self.framedShellImage = croppedShell;
    self.veilView.shellImage = croppedShell;
    // 裁切后 quad 同步换算到裁切图归一化坐标：再拉高亮面纱仍
    // 跟裁后屏幕区斜边走，不退回整幅矩形。无壳裁切 quad 为 nil。
    if (croppedShell && self.frameQuadNormalized.count >= 8 &&
        norm.size.width > 0.001 && norm.size.height > 0.001) {
        NSMutableArray<NSNumber *> *croppedQuad =
            [NSMutableArray arrayWithCapacity:8];
        for (int i = 0; i < 4; i++) {
            [croppedQuad addObject:@((self.frameQuadNormalized[2 * i].doubleValue -
                                      norm.origin.x) / norm.size.width)];
            [croppedQuad addObject:@((self.frameQuadNormalized[2 * i + 1].doubleValue -
                                      norm.origin.y) / norm.size.height)];
        }
        self.frameQuadNormalized = croppedQuad;
    } else if (!croppedShell) {
        self.frameQuadNormalized = nil;
        self.frameContentRect = CGRectMake(0, 0, 1, 1);
    }
    self.veilView.quadNormalized = self.frameQuadNormalized;
    self.veilView.contentRect = self.frameContentRect;
    self.canvas.frameQuadNormalized = self.frameQuadNormalized;
    self.canvas.frameContentRect = self.frameContentRect;
    [self.veilView setNeedsDisplay]; // 清旧面纱残留（标注已烘进裁切图）
    self.preFrameSnapshot = nil;
    [self noteStateChanged];
    [self storeRenderedCacheImage:result png:resultPNG version:self.stateVersion];
    self.sampler = [[STEditorImageSampler alloc] initWithImage:self.baseImage];
    self.canvas.sampler = self.sampler;
    self.canvas.baseImage = self.baseImage;
    [self.canvas.annotations removeAllObjects];
    self.canvas.selectedIndex = -1;
    self.imageView.image = self.baseImage;
    self.veilView.baseImage = self.baseImage; // 标注已烘进裁切图，退出接管
    [self exitCropModeAnimated:NO];
    [self.view setNeedsLayout];
    [self.veilView invalidateVeilFully]; // 撤销/取消套壳回旧态同样清残影
    [self.canvas setNeedsDisplay];
    [self refreshFrameButton];
    [self refreshToolButtons];
}

- (void)applyEditorAppearance {
    // 背景全是语义色、深浅自动；这里只刷新 layer.borderColor 的
    // CGColor 快照与按键配置（语义色本身无需手动切换）。
    self.toolBar.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.cropBar.backgroundColor = UIColor.secondarySystemBackgroundColor;
    [self applyPillStyleToButton:self.cancelButton title:@"取消" primary:NO];
    [self applyPillStyleToButton:self.saveButton title:@"保存" primary:YES];
    [self applyPillStyleToButton:self.cropCancelButton title:@"取消" primary:NO];
    [self applyPillStyleToButton:self.cropApplyButton title:@"完成" primary:YES];
    [self layoutCropBar];
    if (self.stylePanel) [self rebuildStylePanel];
    [self refreshBusyState]; // 含套壳/工具按钮刷新，忙碌锁不被外观刷新解开
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection && previousTraitCollection.userInterfaceStyle == self.traitCollection.userInterfaceStyle) return;
    if (self.isViewLoaded) [self applyEditorAppearance];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.didAnimateIn) return;
    self.didAnimateIn = YES;
    [self.view layoutIfNeeded];
    self.stageClip.alpha = 1.0;
    self.zoomScale = 1.0; // 图片初始完整呈现，不做缩放/淡入
    [self applyZoomTransform];
    self.toolBar.transform = CGAffineTransformMakeTranslation(0, 24);
    self.toolBar.alpha = 0.0;
    self.stylePanel.transform = CGAffineTransformMakeTranslation(0, 16);
    self.stylePanel.alpha = 0.0;
    [UIView animateWithDuration:0.52 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.35
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.stageClip.alpha = 1.0;
        self.zoomScale = 1.0;
        [self applyZoomTransform];
        self.toolBar.transform = CGAffineTransformIdentity;
        self.toolBar.alpha = 1.0;
        self.stylePanel.transform = CGAffineTransformIdentity;
        self.stylePanel.alpha = 1.0;
    } completion:nil];
}

#pragma mark - Save

- (void)savePressed {
    if ([self editorBusy] || self.finished) return;
    // 保存全程 busy 锁定：期间不能取消/复制/套壳/改标注。
    // 成功路径收尾 finishEditor，失败路径在此解锁。
    self.savingInFlight = YES;
    [self refreshBusyState];
    NSUInteger version = self.stateVersion;
    UIImage *cachedImage = [self cachedRenderedImage];
    NSData *cachedPNG = [self cachedRenderedPNG];
    NSString *fullPathIn = self.fullResolutionBaseImagePath;
    NSString *origPathIn = self.originalSourceImagePath;
    BOOL sourcePreview = self.baseImageIsSourcePreview;
    BOOL framed = self.framed;
    UIImage *baseIn = (self.framed && self.framedFullImage) ? self.framedFullImage : self.baseImage;
    UIImage *origIn = self.originalSourceImage;
    UIImage *shellIn = self.framedShellImage; // 高亮只压壳内原图，壳本体不灰
    NSArray<NSNumber *> *quadIn = self.frameQuadNormalized; // 面纱跟套壳几何走
    CGRect contentRectIn = self.frameContentRect;
    STEditorFrameFullJob *frameJob = self.framed ? self.frameJob : nil;
    NSArray<STEditorAnnotation *> *annotations = STCopyAnnotations(self.canvas.annotations);
    __weak typeof(self) weakSelf = self;
    void (^unlockWithAlert)(NSString *, NSString *) = ^(NSString *title, NSString *message) {
        STEditorViewController *strong = weakSelf;
        if (!strong) return;
        strong.savingInFlight = NO;
        [strong refreshBusyState];
        if (!strong.finished) [strong showAlertTitle:title message:message];
    };
    void (^renderAndSave)(void) = ^{
        // 渲染+PNG 编码+写临时文件全部后台；套壳/裁切刚编码过的直接复用缓存。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                // 套壳全图未就绪时等全图再保存，绝不保存小图预览。
                UIImage *baseForRender = baseIn;
                if (!cachedImage && frameJob) {
                    CFAbsoluteTime waitStart = CFAbsoluteTimeGetCurrent();
                    UIImage *full = [frameJob fullImageForDelivery];
                    if (full) baseForRender = full;
                    STDiagLog([NSString stringWithFormat:
                        @"editor save wait full %.0fms ok=%d",
                        (CFAbsoluteTimeGetCurrent() - waitStart) * 1000.0,
                        (int)(full != nil)]);
                }
                UIImage *img = cachedImage ?: STEditorRenderFromInputs(fullPathIn, origPathIn,
                                                                       sourcePreview, framed,
                                                                       baseForRender, origIn, annotations,
                                                                       shellIn, quadIn, contentRectIn);
                // 编码只在交付时做一次：不透明 JPEG 最高质量、
                // 透明 PNG（STEditorFastEncodeImage），不再等
                // 后台主动 PNG 编码。
                CFAbsoluteTime encodeStart = CFAbsoluteTimeGetCurrent();
                NSData *png = cachedPNG ?: (img ? STEditorFastEncodeImage(img) : nil);
                STDiagLog([NSString stringWithFormat:
                    @"editor save encode %.0fms bytes=%lu alpha=%d cached=%d",
                    (CFAbsoluteTimeGetCurrent() - encodeStart) * 1000.0,
                    (unsigned long)png.length,
                    (int)STEditorImageHasAlpha(img), (int)(cachedPNG != nil)]);
                if (!img && png.length) img = [UIImage imageWithData:png];
                NSString *path = STEditorWriteTempImageData(png);
                dispatch_async(dispatch_get_main_queue(), ^{
                    STEditorViewController *strong = weakSelf;
                    if (!strong) { STEditorRemoveTempFile(path); return; }
                    if (strong.finished) {
                        STEditorRemoveTempFile(path);
                        strong.savingInFlight = NO;
                        return;
                    }
                    if (!png.length || !path.length) {
                        unlockWithAlert(@"保存失败", @"无法生成图片文件。");
                        return;
                    }
                    [strong storeRenderedCacheImage:img png:png version:version];
                    NSURL *fileURL = [NSURL fileURLWithPath:path];
                    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                        [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:fileURL];
                    } completionHandler:^(BOOL success, NSError *error) {
                        [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            STEditorViewController *editor = weakSelf;
                            if (!editor) return;
                            if (editor.finished) { editor.savingInFlight = NO; return; }
                            if (!success) {
                                unlockWithAlert(@"保存失败", @"写入相册失败，请重试。");
                                return;
                            }
                            // 编辑保存记入历史「保存」类（套壳后保存同样走这里）。
                            [STFreezeSelectController recordHistoryImage:img kind:@"save"];
                            [STFreezeSelectController
                                showSuccessToast:@"已保存到相册"];
                            [editor finishEditor];
                        });
                    }];
                });
            }
        });
    };
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        renderAndSave();
    } else if (status == PHAuthorizationStatusNotDetermined &&
               [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                STEditorViewController *strong = weakSelf;
                if (!strong) return;
                if (strong.finished) { strong.savingInFlight = NO; return; }
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) renderAndSave();
                else unlockWithAlert(@"无法保存", @"没有照片写入权限。");
            });
        }];
    } else {
        unlockWithAlert(@"无法保存", @"没有照片写入权限。");
    }
}

- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    if (self.finished || !STNoticeEnabled(@"failure")) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.finished) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    self.renderedImageCache = nil;
    self.renderedPNGCache = nil;
    STEditorClearShellCache();
    // 内存告警：保留第一步（无特效初始态，底图与原图共享不
    // 额外占图）与最近 1 步、丢中间步/重做栈，尽快把全尺寸
    // 中间图还回去；撤到底的能力不丢。套壳前快照不丢：先确保
    // 原图落盘，再只丢内存图/取样器，切换/取消时读回，不弹
    // 「原图被回收无法切换」。
    while (self.undoStack.count > 2) [self.undoStack removeObjectAtIndex:1];
    [self.redoStack removeAllObjects];
    if (self.preFrameSnapshot &&
        [self spillSnapshotImageToDisk:self.preFrameSnapshot]) {
        self.preFrameSnapshot.image = nil;
        self.preFrameSnapshot.sampler = nil;
        self.preFrameSnapshot.framedFullImage = nil;
    }
    self.framedFullImage = nil; // 全图可由 frameJob 重算/交付时等
}

- (void)releaseHeavyState {
    self.frameJob.cancelled = YES;
    self.frameJob = nil;
    self.framedFullImage = nil;
    self.renderedImageCache = nil;
    self.renderedPNGCache = nil;
    [self.undoStack removeAllObjects];
    [self.redoStack removeAllObjects];
    self.preFrameSnapshot = nil;
    for (NSString *path in self.temporaryImagePaths) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    [self.temporaryImagePaths removeAllObjects];
    self.fullResolutionBaseImagePath = nil;
    self.originalSourceImagePath = nil;
    self.originalSourceImage = nil;
    self.baseImage = nil;
    self.sampler = nil;
    self.canvas.sampler = nil;
}

- (void)finishEditor {
    if (self.finished) return;
    [self finishInlineText:NO]; // 输入中关闭编辑器：先收键盘/清输入框
    self.finished = YES;
    __weak typeof(self) weakSelf = self;
    void (^done)(void) = ^{
        [weakSelf releaseHeavyState];   // 编辑器关闭：释放撤销栈/快照/取色缓冲
        STEditorViewController *strong = weakSelf;
        if (strong.completion) {
            void (^callback)(void) = strong.completion;
            strong.completion = nil;
            callback();
        }
    };
    if (self.presentingViewController) [self dismissViewControllerAnimated:YES completion:done];
    else done();
}

@end

#pragma mark - SpringBoard editor window

// 编辑器窗口需要能成为 key window，否则弹窗里的输入框即使 becomeFirstResponder 也呼不出键盘。
@interface STEditorWindow : UIWindow
@end
@implementation STEditorWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

static UIWindow *gEditorWindow;
static STEditorViewController *gEditorVC;
static __weak UIWindow *gEditorPreviousKeyWindow;

static void STEditorIncludeInSnapshot(UIView *view) {
    static NSString *const key = @"disableUpdateMask";
    SEL selector = NSSelectorFromString(key);
    if (view.layer && [view.layer respondsToSelector:selector]) {
        @try { [view.layer setValue:@0 forKey:key]; } @catch (__unused NSException *e) {}
    }
    for (UIView *sub in view.subviews) STEditorIncludeInSnapshot(sub);
}

static UIWindowScene *STEditorScene(void) {
    UIWindowScene *active = nil, *other = nil;
    // 先看现有窗口的 windowScene（SpringBoard 的 connectedScenes 不一定包含它的窗口场景）。
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        UIWindowScene *s = w.windowScene;
        if (!s || s.screen != UIScreen.mainScreen) continue;
        NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
        if ([cls containsString:@"Screenshot"]) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) { active = s; break; }
        if (!other && s.activationState != UISceneActivationStateBackground && s.activationState != UISceneActivationStateUnattached) other = s;
    }
    if (!active) for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *s = (UIWindowScene *)candidate;
        if (s.screen != UIScreen.mainScreen) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) { active = s; break; }
        if (!other && s.activationState != UISceneActivationStateBackground && s.activationState != UISceneActivationStateUnattached) other = s;
    }
    return active ?: other;
}

static void STShowEditorInternal(UIImage *image, UIWindowScene *scene, BOOL region) {
    if (!image) return;
    // 重入保护：编辑器已打开时忽略新的打开请求，避免重复创建编辑器窗口叠加全尺寸图片。
    if (gEditorWindow && !gEditorWindow.hidden && gEditorVC) return;
    STEditorPrewarm(); // 后台解码套壳素材/水印，用户点套壳时直接命中缓存
    if (!scene) scene = STEditorScene();
    gEditorPreviousKeyWindow = scene ? scene.keyWindow : nil;
    gEditorWindow = scene ? [[STEditorWindow alloc] initWithWindowScene:scene] : [[STEditorWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    gEditorWindow.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    gEditorWindow.windowLevel = UIWindowLevelAlert + 13000; // 高于贴图窗12000，贴图不压编辑器
    gEditorWindow.backgroundColor = UIColor.systemBackgroundColor;
    gEditorVC = [[STEditorViewController alloc] initWithImage:image completion:^{
        UIWindow *closing = gEditorWindow;
        [UIView animateWithDuration:0.18 animations:^{ closing.alpha = 0; } completion:^(BOOL finished) {
            closing.hidden = YES;
            if (gEditorPreviousKeyWindow && !gEditorPreviousKeyWindow.hidden) [gEditorPreviousKeyWindow makeKeyWindow];
            gEditorPreviousKeyWindow = nil;
            if (gEditorWindow == closing) { gEditorWindow = nil; gEditorVC = nil; }
            STPost(ST_EDIT_CLOSED);
        }];
    }];
    gEditorVC.sourceIsRegion = region;
    // 只有整屏图才冻结铺满；选区裁图必须完整显示在顶栏与工具条之间，
    // 否则会被工具条遮挡/放大，与复制/保存看到的图不一致。
    CGSize screenSize = UIScreen.mainScreen.bounds.size;
    CGFloat imageAspect = image.size.height > 0 ? image.size.width / image.size.height : 0;
    CGFloat screenAspect = screenSize.height > 0 ? screenSize.width / screenSize.height : 0;
    BOOL fullScreenImage = imageAspect > 0 && screenAspect > 0 &&
        fabs(imageAspect - screenAspect) / screenAspect < 0.01 &&
        image.size.width >= screenSize.width * 0.9;
    gEditorVC.freezeMode = fullScreenImage;
    gEditorWindow.rootViewController = gEditorVC;
    gEditorWindow.alpha = 0;
    // 编辑窗口成为 key window：触摸与键盘焦点都归编辑器，
    // 添加文字时在编辑界面内直接弹系统键盘（不再跨进程输入）。
    // 关闭时 completion 里把 key 交还给之前的窗口。
    [gEditorWindow makeKeyAndVisible];
    STEditorIncludeInSnapshot(gEditorWindow);
    [UIView animateWithDuration:0.2 animations:^{ gEditorWindow.alpha = 1; }];
}

void STShowEditorInWindowWithScene(UIImage *image, UIWindowScene *scene) {
    STShowEditorInternal(image, scene, NO);
}

void STShowEditorInWindow(UIImage *image) {
    STShowEditorInternal(image, nil, NO);
}

void STShowEditorInWindowCaptured(UIImage *image) {
    STShowEditorInternal(image, nil, NO);
}

void STShowEditorInWindowCapturedRegion(UIImage *image, BOOL region) {
    STShowEditorInternal(image, nil, region);
}
