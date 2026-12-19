#import "STWatermark.h"
#import "STShared.h"

static UIImage *gSTWatermarkImage = nil;
static NSString *gSTWatermarkPath = nil;
static NSDate *gSTWatermarkDate = nil;

BOOL STWatermarkReady(void) {
    if (!STWatermarkEnabled()) return NO;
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
    if (base.width <= 0 || base.height <= 0 || mark.width <= 0 || mark.height <= 0) return CGRectZero;
    CGFloat scale = STWatermarkScaleValue();
    CGFloat width = base.width * scale;
    CGFloat ratio = mark.height / mark.width;
    CGFloat height = width * ratio;
    if (width > base.width) { width = base.width; height = width * ratio; }
    if (height > base.height) { height = base.height; width = height / ratio; }
    CGFloat x = (base.width - width) / 2.0;
    CGFloat y = (base.height - height) / 2.0;
    CGFloat margin = MIN(base.width, base.height) * 0.03;
    switch (STWatermarkPositionValue()) {
        case STWatermarkPositionTopLeft: x = margin; y = margin; break;
        case STWatermarkPositionTopRight: x = base.width - width - margin; y = margin; break;
        case STWatermarkPositionBottomLeft: x = margin; y = base.height - height - margin; break;
        case STWatermarkPositionBottomRight: x = base.width - width - margin; y = base.height - height - margin; break;
        default: break;
    }
    x = MAX(0.0, MIN(base.width - width, x));
    y = MAX(0.0, MIN(base.height - height, y));
    return CGRectMake(x, y, width, height);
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

UIImage *STWatermarkApplyToImage(UIImage *base, UIImage *watermark) {
    if (!base || !watermark) return base;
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
