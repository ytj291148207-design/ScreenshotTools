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
    return CGRectMake((base.width - width) / 2.0, (base.height - height) / 2.0, width, height);
}

UIImage *STWatermarkApplyToImage(UIImage *base, UIImage *watermark) {
    if (!base || !watermark) return base;
    CGImageRef baseCG = base.CGImage;
    CGImageRef markCG = watermark.CGImage;
    if (!baseCG || !markCG) return base;
    size_t pixelW = CGImageGetWidth(baseCG), pixelH = CGImageGetHeight(baseCG);
    if (!pixelW || !pixelH) return base;
    CGRect rect = STWatermarkFitRect(CGSizeMake(pixelW, pixelH), CGSizeMake(CGImageGetWidth(markCG), CGImageGetHeight(markCG)));
    if (CGRectIsEmpty(rect)) return base;
    UIImage *flatBase = [UIImage imageWithCGImage:baseCG scale:1 orientation:UIImageOrientationUp];
    UIImage *flatMark = [UIImage imageWithCGImage:markCG scale:1 orientation:watermark.imageOrientation];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = NO;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(pixelW, pixelH) format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [flatBase drawInRect:CGRectMake(0, 0, pixelW, pixelH)];
        CGContextSetAlpha(context.CGContext, STWatermarkOpacityValue());
        [flatMark drawInRect:rect];
        CGContextSetAlpha(context.CGContext, 1.0);
    }];
}

CIImage *STWatermarkOverlayCIImage(UIImage *watermark, CGRect extent) {
    if (!watermark || extent.size.width <= 0 || extent.size.height <= 0) return nil;
    CGImageRef markCG = watermark.CGImage;
    if (!markCG) return nil;
    CGSize markSize = CGSizeMake(CGImageGetWidth(markCG), CGImageGetHeight(markCG));
    CGRect rect = STWatermarkFitRect(extent.size, markSize);
    if (CGRectIsEmpty(rect) || markSize.width <= 0 || markSize.height <= 0) return nil;
    CIImage *overlay = [[CIImage alloc] initWithCGImage:markCG];
    if (!overlay) return nil;
    CGFloat sx = rect.size.width / markSize.width;
    CGFloat sy = rect.size.height / markSize.height;
    overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeScale(sx, sy)];
    overlay = [overlay imageByApplyingTransform:CGAffineTransformMakeTranslation(rect.origin.x, rect.origin.y)];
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
