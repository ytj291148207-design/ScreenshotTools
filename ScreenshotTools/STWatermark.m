#import "STWatermark.h"
#import "STShared.h"
#import <Accelerate/Accelerate.h>
#import <ImageIO/ImageIO.h>

#pragma mark - 素材加载

// 缓存键 = 路径 + mtime + size；锁内单飞加载，并发首调只解码一次。
static UIImage *gSTWatermarkCachedImage = nil;
static NSString *gSTWatermarkCachedPath = nil;
static NSDate *gSTWatermarkCachedDate = nil;
static unsigned long long gSTWatermarkCachedSize = 0;

static NSLock *STWatermarkCacheLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSString *STWatermarkResolvedPath(void) {
    NSString *primary = STWatermarkPath();
    if (primary.length && [[NSFileManager defaultManager] fileExistsAtPath:primary]) return primary;
    for (NSString *dir in STWatermarkFallbackDirs()) {
        NSString *candidate = [dir stringByAppendingPathComponent:@"watermark.png"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) return candidate;
    }
    return primary;
}

BOOL STWatermarkReady(void) {
    // 是否启用由各功能的开关决定（STWatermarkShotEnabled / FrameEnabled ...），这里只看素材是否存在。
    NSString *path = STWatermarkResolvedPath();
    return path.length && [[NSFileManager defaultManager] fileExistsAtPath:path];
}

UIImage *STWatermarkLoadImage(void) {
    NSString *path = STWatermarkResolvedPath();
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSDate *modified = attrs[NSFileModificationDate];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    NSLock *lock = STWatermarkCacheLock();
    [lock lock];
    if (gSTWatermarkCachedImage && [gSTWatermarkCachedPath isEqualToString:path] &&
        gSTWatermarkCachedSize == size &&
        ((modified == nil && gSTWatermarkCachedDate == nil) || [modified isEqualToDate:gSTWatermarkCachedDate])) {
        UIImage *cached = gSTWatermarkCachedImage;
        [lock unlock];
        return cached;
    }
    // ImageIO + ShouldCacheImmediately 强制当场解码：imageWithContentsOfFile
    // 是懒解码，缓存住的只是未解码图，第一次绘制照样卡。失败退回旧路径。
    UIImage *image = nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length) {
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (src) {
            NSDictionary *opts = @{(__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES};
            CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
            if (cg) {
                image = [UIImage imageWithCGImage:cg scale:1.0 orientation:UIImageOrientationUp];
                CGImageRelease(cg);
            }
            CFRelease(src);
        }
        if (!image) image = [UIImage imageWithData:data];
    }
    if (!image || !image.CGImage) image = [UIImage imageWithContentsOfFile:path];
    // 统一成 CGImage 直出、无方向信息，避免 drawInRect 受方向/缩放影响。
    UIImage *normalized = (image && image.CGImage)
        ? [UIImage imageWithCGImage:image.CGImage scale:1.0 orientation:UIImageOrientationUp] : nil;
    if (!normalized) {
        // 素材已删/损坏：清掉旧缓存，别让旧图在 mtime 凑巧对上时复活。
        gSTWatermarkCachedImage = nil;
        gSTWatermarkCachedPath = nil;
        gSTWatermarkCachedDate = nil;
        gSTWatermarkCachedSize = 0;
        [lock unlock];
        return nil;
    }
    gSTWatermarkCachedImage = normalized;
    gSTWatermarkCachedPath = [path copy];
    gSTWatermarkCachedDate = modified;
    gSTWatermarkCachedSize = size;
    [lock unlock];
    return normalized;
}

void STPrewarmWatermarkImage(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            if (STWatermarkReady()) STWatermarkLoadImage();
        }
    });
}

#pragma mark - 高斯模糊（vImage 三次盒式模糊近似）

static UIImage *STWatermarkBoxBlurImage(UIImage *image, CGFloat radius) {
    CGImageRef cg = image.CGImage;
    if (!cg || radius < 0.5) return nil;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (!w || !h) return nil;
    size_t bytesPerRow = w * 4;
    NSMutableData *bufA = [NSMutableData dataWithLength:bytesPerRow * h];
    NSMutableData *bufB = [NSMutableData dataWithLength:bytesPerRow * h];
    if (!bufA.length || !bufB.length) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(bufA.mutableBytes, w, h, 8, bytesPerRow, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    vImage_Buffer a = { bufA.mutableBytes, (vImagePixelCount)h, (vImagePixelCount)w, bytesPerRow };
    vImage_Buffer b = { bufB.mutableBytes, (vImagePixelCount)h, (vImagePixelCount)w, bytesPerRow };
    int ksize = ((int)lround(radius) * 2) | 1;
    if (ksize < 3) ksize = 3;
    if (ksize > 255) ksize = 255;
    vImage_Error err = kvImageNoError;
    for (int pass = 0; pass < 3; pass++) {
        err = vImageBoxConvolve_ARGB8888(&a, &b, NULL, 0, 0, (uint32_t)ksize, (uint32_t)ksize, NULL, kvImageEdgeExtend);
        if (err != kvImageNoError) break;
        vImage_Buffer t = a; a = b; b = t;
    }
    if (err != kvImageNoError) return nil;
    NSData *resultData = (a.data == bufA.mutableBytes) ? bufA : bufB;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)resultData);
    if (!provider) return nil;
    CGColorSpaceRef outCS = CGColorSpaceCreateDeviceRGB();
    CGImageRef outCG = CGImageCreate(w, h, 8, 32, bytesPerRow, outCS,
                                     kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
                                     provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(outCS);
    CGDataProviderRelease(provider);
    if (!outCG) return nil;
    UIImage *out = [UIImage imageWithCGImage:outCG scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(outCG);
    return out;
}

#pragma mark - CoreGraphics 合成（截图 / 拼图 / 长截图）

static CGBlendMode STWatermarkCGBlendMode(NSInteger mode) {
    switch (mode) {
        case STWatermarkBlendOverlay: return kCGBlendModeOverlay;
        case STWatermarkBlendScreen: return kCGBlendModeScreen;
        case STWatermarkBlendSoftLight: return kCGBlendModeSoftLight;
        default: return kCGBlendModeNormal;
    }
}

// 水印画在原图上层：先画原图，再用当前透明度 / 混合模式把水印铺满整张图 draw 上去。
// 直接使用 CGBitmapContext 位图绘制（不走 UIKit 渲染器，截图服务进程里也稳定）。
UIImage *STWatermarkApplyToImage(UIImage *base, UIImage *watermark) {
    if (!base) return base;
    CGImageRef baseCG = base.CGImage;
    if (!baseCG) return base;
    size_t w = CGImageGetWidth(baseCG), h = CGImageGetHeight(baseCG);
    if (!w || !h) return base;
    CGFloat opacity = MAX(0.0, MIN(1.0, STWatermarkOpacityValue()));
    NSInteger blendValue = STWatermarkBlendModeValue();
    CGImageRef markCG = watermark.CGImage;
    UIImage *mark = markCG ? [UIImage imageWithCGImage:markCG scale:1.0 orientation:UIImageOrientationUp] : nil;
    UIImage *baseImage = [UIImage imageWithCGImage:baseCG scale:1.0 orientation:UIImageOrientationUp];
    if (!baseImage) return base;

    // 高斯模糊：由「高斯模糊强度」滑杆控制，作用于底下的截图/视频画面；
    // 不依赖水印透明度，也不依赖是否选择了「高斯模糊」混合模式。
    CGFloat blurRadius = STWatermarkBlurValue() / 100.0 * 0.05 * MIN((CGFloat)w, (CGFloat)h);
    BOOL blurredBase = NO;
    if (blurRadius > 0.3) {
        UIImage *blurred = STWatermarkBoxBlurImage(baseImage, blurRadius);
        if (blurred) { baseImage = blurred; blurredBase = YES; }
    }
    BOOL drawMark = (mark != nil && opacity > 0.001);
    if (!drawMark && !blurredBase) return base;

    size_t bytesPerRow = w * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:bytesPerRow * h];
    if (!pixels.length) return base;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, bytesPerRow, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return base;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), baseImage.CGImage);
    if (drawMark) {
        CGBlendMode blend = (blendValue == STWatermarkBlendBlur) ? kCGBlendModeNormal : STWatermarkCGBlendMode(blendValue);
        CGContextSaveGState(ctx);
        CGContextSetAlpha(ctx, opacity);
        CGContextSetBlendMode(ctx, blend);
        CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), mark.CGImage);
        CGContextRestoreGState(ctx);
    }
    CGImageRef outCG = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!outCG) return base;
    UIImage *output = [UIImage imageWithCGImage:outCG scale:base.scale orientation:base.imageOrientation];
    CGImageRelease(outCG);
    return output ?: base;
}

#pragma mark - CoreImage 合成（录屏逐帧用）

CIImage *STWatermarkOverlayCIImage(UIImage *watermark, CGRect extent) {
    if (!watermark || extent.size.width <= 0 || extent.size.height <= 0) return nil;
    CGImageRef markCG = watermark.CGImage;
    if (!markCG) return nil;
    CGFloat w = extent.size.width, h = extent.size.height;
    CGSize markSize = CGSizeMake(CGImageGetWidth(markCG), CGImageGetHeight(markCG));
    if (markSize.width <= 0 || markSize.height <= 0) return nil;
    CIImage *overlay = [[CIImage alloc] initWithCGImage:markCG];
    if (!overlay) return nil;
    overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeScale(w / markSize.width, h / markSize.height)];
    if (extent.origin.x != 0 || extent.origin.y != 0) {
        overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeTranslation(extent.origin.x, extent.origin.y)];
    }
    CGFloat opacity = STWatermarkOpacityValue();
    if (opacity < 0.999) {
        @try {
            CIFilter *matrix = [CIFilter filterWithName:@"CIColorMatrix"];
            if (matrix) {
                [matrix setValue:overlay forKey:kCIInputImageKey];
                [matrix setValue:[CIVector vectorWithX:opacity Y:0 Z:0 W:0] forKey:@"inputRVector"];
                [matrix setValue:[CIVector vectorWithX:0 Y:opacity Z:0 W:0] forKey:@"inputGVector"];
                [matrix setValue:[CIVector vectorWithX:0 Y:0 Z:opacity W:0] forKey:@"inputBVector"];
                [matrix setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:opacity] forKey:@"inputAVector"];
                CIImage *out = matrix.outputImage;
                if (out) overlay = out;
            }
        } @catch (__unused NSException *e) {}
    }
    return overlay;
}

CIImage *STWatermarkCompositeCIImage(CIImage *base, UIImage *watermark) {
    if (!base) return base;
    CGRect extent = base.extent;
    if (extent.size.width <= 0 || extent.size.height <= 0) return base;
    NSInteger mode = STWatermarkBlendModeValue();
    // 高斯模糊：作用于底下的画面（录屏逐帧一样），由强度滑杆控制，与透明度/混合模式无关。
    CGFloat radius = STWatermarkBlurValue() / 100.0 * 0.05 * MIN(extent.size.width, extent.size.height);
    if (radius > 0.3) {
        @try {
            CIImage *clamped = base;
            CIFilter *clamp = [CIFilter filterWithName:@"CIAffineClamp"];
            if (clamp) {
                [clamp setValue:base forKey:kCIInputImageKey];
                [clamp setValue:[NSValue valueWithCGAffineTransform:CGAffineTransformIdentity] forKey:@"inputTransform"];
                if (clamp.outputImage) clamped = clamp.outputImage;
            }
            CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
            if (blur) {
                [blur setValue:clamped forKey:kCIInputImageKey];
                [blur setValue:@(radius) forKey:kCIInputRadiusKey];
                CIImage *blurredBase = blur.outputImage;
                if (blurredBase) base = [blurredBase imageByCroppingToRect:extent];
            }
        } @catch (__unused NSException *e) {}
    }
    CGFloat opacity = STWatermarkOpacityValue();
    if (!watermark || opacity <= 0.001) return base;
    CIImage *overlay = STWatermarkOverlayCIImage(watermark, extent);
    if (!overlay) return base;
    if (mode == STWatermarkBlendBlur) mode = STWatermarkBlendNormal;
    CIImage *result = nil;
    if (mode == STWatermarkBlendOverlay || mode == STWatermarkBlendScreen || mode == STWatermarkBlendSoftLight) {
        NSString *filterName = mode == STWatermarkBlendOverlay ? @"CIOverlayBlendMode" :
                               mode == STWatermarkBlendScreen ? @"CIScreenBlendMode" : @"CISoftLightBlendMode";
        @try {
            CIFilter *blend = [CIFilter filterWithName:filterName];
            if (blend) {
                [blend setValue:overlay forKey:kCIInputImageKey];
                [blend setValue:base forKey:kCIInputBackgroundImageKey];
                result = blend.outputImage;
            }
        } @catch (__unused NSException *e) { result = nil; }
    }
    if (!result) result = [overlay imageByCompositingOverImage:base];
    if (!result) return base;
    @try { result = [result imageByCroppingToRect:extent]; } @catch (__unused NSException *e) {}
    return result;
}
