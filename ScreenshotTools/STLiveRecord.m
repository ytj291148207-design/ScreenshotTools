#import "STLiveRecord.h"
#import "STShared.h"
#import "STFrame.h"
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>

static UIImage *gLiveShell;
static STQuad gLiveQuad;
static BOOL gLiveHasFrame;
static BOOL gLiveEnabled = YES;
static CFAbsoluteTime gLastConfigCheck;

static void STLiveRefreshConfig(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastConfigCheck < 1.0) return;
    gLastConfigCheck = now;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    gLiveEnabled = STEnabled(ST_REC_KEY);
    if (!gLiveEnabled) { gLiveHasFrame = NO; gLiveShell = nil; return; }
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    UIImage *shell = nil;
    STQuad quad;
    if (active && [active readOverlayImage:&shell quad:&quad]) {
        gLiveShell = shell;
        gLiveQuad = quad;
        gLiveHasFrame = YES;
    } else {
        gLiveShell = nil;
        gLiveHasFrame = NO;
    }
}

static void STLiveWriteMarker(void) {
    NSData *empty = [NSData data];
    for (NSString *path in STLiveMarkerPaths()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) return;
        [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [empty writeToFile:path atomically:YES];
    }
}

CMSampleBufferRef STLiveTransformVideoSample(CMSampleBufferRef sample) {
    if (!sample) return NULL;
    STLiveRefreshConfig();
    if (!gLiveEnabled || !gLiveHasFrame || !gLiveShell.CGImage) return NULL;
    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sample);
    if (!pixelBuffer) return NULL;
    size_t w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer);
    if (w < 64 || h < 64) return NULL;
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);
    CMVideoFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!format) return NULL;

    static CIContext *ciContext;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ciContext = [CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO, kCIContextUseSoftwareRenderer:@NO}];
    });
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    CVPixelBufferRef outBuffer = NULL;
    CVReturn ret = CVPixelBufferCreate(kCFAllocatorDefault, w, h, pixelFormat, (__bridge CFDictionaryRef)attrs, &outBuffer);
    if (ret != kCVReturnSuccess || !outBuffer) { CGColorSpaceRelease(colorSpace); return NULL; }

    CIImage *source = [CIImage imageWithCVPixelBuffer:pixelBuffer];
    CGRect extent = source.extent;
    CIImage *normalized = source;
    if (extent.size.width > 0 && extent.size.height > 0) {
        normalized = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
    }
    CGFloat shellW = gLiveShell.size.width, shellH = gLiveShell.size.height;
    CGFloat sx = (CGFloat)w / MAX(shellW, 1.0), sy = (CGFloat)h / MAX(shellH, 1.0);
    CIFilter *warp = [CIFilter filterWithName:@"CIPerspectiveTransform"];
    [warp setValue:normalized forKey:kCIInputImageKey];
    NSArray<NSString *> *keys = @[@"inputTopLeft", @"inputTopRight", @"inputBottomRight", @"inputBottomLeft"];
    for (int i = 0; i < 4; i++) {
        CGFloat x = gLiveQuad.p[i].x * sx;
        CGFloat y = h - gLiveQuad.p[i].y * sy;
        [warp setValue:[CIVector vectorWithX:x Y:y] forKey:keys[i]];
    }
    CIImage *background = warp.outputImage;
    CIImage *render = nil;
    if (background) {
        CIImage *shell = [CIImage imageWithCGImage:gLiveShell.CGImage];
        if (sx != 1.0 || sy != 1.0) shell = [shell imageByApplyingTransform:CGAffineTransformMakeScale(sx, sy)];
        CGRect canvas = CGRectMake(0, 0, w, h);
        render = [shell imageByCompositingOverImage:[background imageByCroppingToRect:canvas]];
    }
    if (!render) {
        CGColorSpaceRelease(colorSpace);
        CVPixelBufferRelease(outBuffer);
        return NULL;
    }
    [ciContext render:render toCVPixelBuffer:outBuffer bounds:CGRectMake(0, 0, w, h) colorSpace:colorSpace];
    CGColorSpaceRelease(colorSpace);

    CMSampleTimingInfo timing;
    timing.duration = CMSampleBufferGetOutputDuration(sample);
    timing.presentationTimeStamp = CMSampleBufferGetOutputPresentationTimeStamp(sample);
    timing.decodeTimeStamp = kCMTimeInvalid;
    size_t sampleSize = CVPixelBufferGetDataSize(outBuffer);
    CMSampleBufferRef output = NULL;
    OSStatus status = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, outBuffer, true, NULL, NULL, format, &timing, &sampleSize, &output);
    CVPixelBufferRelease(outBuffer);
    if (status != noErr || !output) return NULL;
    STLiveWriteMarker();
    return output;
}
