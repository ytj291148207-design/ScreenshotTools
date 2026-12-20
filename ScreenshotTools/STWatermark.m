#import "STWatermark.h"
#import "STShared.h"
#import <Accelerate/Accelerate.h>

static UIImage *gSTWatermarkImage = nil;
static NSString *gSTWatermarkPath = nil;
static NSDate *gSTWatermarkDate = nil;

BOOL STWatermarkReady(void) {
    // 是否启用由各功能的开关决定（STWatermarkFrameEnabled 等），这里只看素材是否存在。
    return [[NSFileManager defaultManager] fileExistsAtPath:STWatermarkPath()];
}

UIImage *STWatermarkLoadImage(void) {
    NSString *path = STWatermarkPath();
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSDate *modified = attrs[NSFileModificationDate];
    if (gSTWatermarkImage && [gSTWatermarkPath isEqualToString:path] &&
        ((modified == nil && gSTWatermarkDate == nil) || [modified isEqualToDate:gSTWatermarkDate])) {
        return gSTWatermarkImage;
    }
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (!image || !image.CGImage) return nil;
    gSTWatermarkImage = image;
    gSTWatermarkPath = path;
    gSTWatermarkDate = modified;
    return image;
}

static CGRect STWatermarkFitRect(CGSize base, CGSize mark) {
    // 铺满模式: the watermark always covers the whole base image (stretched to
    // full width and height, centered by definition). Position/size choices are gone.
    if (base.width <= 0 || base.height <= 0 || mark.width <= 0 || mark.height <= 0) return CGRectZero;
    return CGRectMake(0, 0, base.width, base.height);
}

static CIContext *STWatermarkCIContext(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO,
                                                  kCIContextUseSoftwareRenderer: @NO}];
    });
    return context;
}

static UIImage *STWatermarkApplyToImageCIFallback(UIImage *base, UIImage *watermark) {
    CGImageRef baseCG = base.CGImage;
    if (!baseCG || !watermark.CGImage) return base;
    CIImage *baseCI = [[CIImage alloc] initWithCGImage:baseCG];
    if (!baseCI) return base;
    CIImage *out = STWatermarkCompositeCIImage(baseCI, watermark);
    if (!out) return base;
    CGImageRef result = [STWatermarkCIContext() createCGImage:out fromRect:baseCI.extent];
    if (!result) return base;
    UIImage *image = [UIImage imageWithCGImage:result scale:base.scale orientation:base.imageOrientation];
    CGImageRelease(result);
    return image;
}

// vImage 三次盒式模糊近似高斯（不依赖 CoreImage，截图服务里也稳定可用）。失败返回 nil。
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
    UIImage *out = [UIImage imageWithCGImage:outCG scale:image.scale orientation:image.imageOrientation];
    CGImageRelease(outCG);
    return out;
}

// 高斯模糊（仅高斯模糊混合模式用）；失败则返回原图。
static UIImage *STWatermarkBlurredImage(UIImage *watermark, CGFloat radius) {
    if (!watermark.CGImage || radius <= 0.3) return watermark;
    UIImage *box = STWatermarkBoxBlurImage(watermark, radius);
    if (box) return box;
    @try {
        CIImage *input = [[CIImage alloc] initWithCGImage:watermark.CGImage];
        if (!input) return watermark;
        CGRect extent = input.extent;
        CIImage *clamped = input;
        CIFilter *clampFilter = [CIFilter filterWithName:@"CIAffineClamp"];
        if (clampFilter) {
            [clampFilter setValue:input forKey:kCIInputImageKey];
            [clampFilter setValue:[NSValue valueWithCGAffineTransform:CGAffineTransformIdentity] forKey:@"inputTransform"];
            if (clampFilter.outputImage) clamped = clampFilter.outputImage;
        }
        CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
        if (!blur) return watermark;
        [blur setValue:clamped forKey:kCIInputImageKey];
        [blur setValue:@(radius) forKey:kCIInputRadiusKey];
        CIImage *out = blur.outputImage;
        if (!out) return watermark;
        out = [out imageByCroppingToRect:extent];
        CGImageRef cg = [STWatermarkCIContext() createCGImage:out fromRect:extent];
        if (!cg) return watermark;
        UIImage *result = [UIImage imageWithCGImage:cg scale:watermark.scale orientation:watermark.imageOrientation];
        CGImageRelease(cg);
        return result ?: watermark;
    } @catch (__unused NSException *e) { return watermark; }
}

// 用 CoreGraphics 把水印画在原图上层（source-over / 混合模式由水印混合模式决定）。
// 不走 CIContext 输出：截图服务进程里 CIContext 可能创建/渲染失败，导致水印永远出不来。
UIImage *STWatermarkApplyToImage(UIImage *base, UIImage *watermark) {
    if (!base || !watermark) return base;
    CGImageRef baseCG = base.CGImage;
    CGImageRef markCG = watermark.CGImage;
    if (!baseCG || !markCG) return base;
    size_t w = CGImageGetWidth(baseCG), h = CGImageGetHeight(baseCG);
    if (!w || !h) return base;

    NSInteger blendValue = STWatermarkBlendModeValue();
    CGFloat opacity = STWatermarkOpacityValue();
    UIImage *mark = watermark;
    CGBlendMode blend = kCGBlendModeNormal;
    if (blendValue == STWatermarkBlendBlur) {
        CGFloat radius = STWatermarkBlurValue() / 100.0 * 0.02 * MIN((CGFloat)w, (CGFloat)h);
        mark = STWatermarkBlurredImage(watermark, radius);
    } else if (blendValue == STWatermarkBlendOverlay) {
        blend = kCGBlendModeOverlay;
    } else if (blendValue == STWatermarkBlendScreen) {
        blend = kCGBlendModeScreen;
    } else if (blendValue == STWatermarkBlendSoftLight) {
        blend = kCGBlendModeSoftLight;
    }
    UIImage *output = nil;
    @try {
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = NO;
        format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake((CGFloat)w, (CGFloat)h) format:format];
        output = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            CGContextRef cg = context.CGContext;
            [[UIImage imageWithCGImage:baseCG] drawInRect:CGRectMake(0, 0, (CGFloat)w, (CGFloat)h)];
            CGContextSaveGState(cg);
            CGContextSetAlpha(cg, MAX(0.0, MIN(1.0, opacity)));
            CGContextSetBlendMode(cg, blend);
            [mark drawInRect:CGRectMake(0, 0, (CGFloat)w, (CGFloat)h)];
            CGContextRestoreGState(cg);
        }];
    } @catch (__unused NSException *e) { output = nil; }
    if (!output || !output.CGImage) {
        // CoreGraphics 失败时退回 CoreImage 管线再试一次。
        return STWatermarkApplyToImageCIFallback(base, watermark);
    }
    return [UIImage imageWithCGImage:output.CGImage scale:base.scale orientation:base.imageOrientation];
}

CIImage *STWatermarkOverlayCIImage(UIImage *watermark, CGRect extent) {
    if (!watermark || extent.size.width <= 0 || extent.size.height <= 0) return nil;
    CGImageRef markCG = watermark.CGImage;
    if (!markCG) return nil;
    CGSize markSize = CGSizeMake(CGImageGetWidth(markCG), CGImageGetHeight(markCG));
    CGRect rect = STWatermarkFitRect(extent.size, markSize);
    if (CGRectIsEmpty(rect) || markSize.width <= 0 || markSize.height <= 0) return nil;
    CGFloat sx = rect.size.width / markSize.width;
    CGFloat sy = rect.size.height / markSize.height;
    rect.origin.x += extent.origin.x;
    rect.origin.y += extent.origin.y;
    CIImage *overlay = [[CIImage alloc] initWithCGImage:markCG];
    if (!overlay) return nil;
    overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeScale(sx, sy)];
    overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeTranslation(rect.origin.x, rect.origin.y)];
    if (STWatermarkBlendModeValue() == STWatermarkBlendBlur) {
        CGFloat radius = STWatermarkBlurValue() / 100.0 * 0.02 * MIN(extent.size.width, extent.size.height);
        if (radius > 0.3) {
            @try {
                CIImage *clamped = overlay;
                CIFilter *clamp = [CIFilter filterWithName:@"CIAffineClamp"];
                if (clamp) {
                    [clamp setValue:overlay forKey:kCIInputImageKey];
                    [clamp setValue:[NSValue valueWithCGAffineTransform:CGAffineTransformIdentity] forKey:@"inputTransform"];
                    [clamp setValue:[CIVector vectorWithCGRect:rect] forKey:@"inputExtent"];
                    if (clamp.outputImage) clamped = clamp.outputImage;
                }
                CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
                if (blur) {
                    [blur setValue:clamped forKey:kCIInputImageKey];
                    [blur setValue:@(radius) forKey:kCIInputRadiusKey];
                    CIImage *blurred = blur.outputImage;
                    if (blurred) overlay = [blurred imageByCroppingToRect:rect];
                }
            } @catch (__unused NSException *e) {}
        }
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
                CIImage *output = matrix.outputImage;
                if (output) overlay = output;
            }
        } @catch (__unused NSException *e) {}
    }
    return overlay;
}

CIImage *STWatermarkCompositeCIImage(CIImage *base, UIImage *watermark) {
    if (!base || !watermark) return base;
    CGRect extent = base.extent;
    if (extent.size.width <= 0 || extent.size.height <= 0) return base;
    CIImage *overlay = STWatermarkOverlayCIImage(watermark, extent);
    if (!overlay) return base;
    NSInteger mode = STWatermarkBlendModeValue();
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
