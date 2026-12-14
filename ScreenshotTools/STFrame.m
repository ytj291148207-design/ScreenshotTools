#import "STFrame.h"
#import "FrameDocument.h"
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>

#import <dlfcn.h>
#import <errno.h>
#import <rootless.h>
#import <unistd.h>

// Resolve relative to the installed components, not the host's home directory.
static NSString *STActivePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *mapped=ROOT_PATH_NS(@"/Library/" ST_ACTIVE_DIR "/" ST_ACTIVE_FILE);
        // Prefer libroot's native mapping when available. A converted package
        // may have only the generic /var/jb fallback, not the actual prefix.
        if (mapped && [NSFileManager.defaultManager fileExistsAtPath:mapped.stringByDeletingLastPathComponent]) {
            path=mapped;
            return;
        }
        Dl_info info={0};
        char resolved[PATH_MAX];
        if (dladdr((const void *)&STActivePath,&info) && info.dli_fname &&
            STResolveActivePath(info.dli_fname,resolved,sizeof(resolved))==0)
            path=[NSString stringWithUTF8String:resolved];
        if (!path) path=ROOT_PATH_NS(@"/Library/" ST_ACTIVE_DIR "/" ST_ACTIVE_FILE);
    });
    return path;
}

@implementation STActiveFrame {
    int _fd;
    STFrameHeader _header;
}
- (instancetype)init {
    if ((self=[super init])) _fd=-1;
    return self;
}
+ (instancetype)openWithError:(NSError **)error {
    STActiveFrame *selection=[self new];
    selection->_fd=STOpenFrame(STActivePath().fileSystemRepresentation,&selection->_header);
    if (selection->_fd<0) {
        int code=errno;
        if (error) *error=[NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
        return nil;
    }
    return selection;
}
- (void)dealloc { if (_fd>=0) close(_fd); }
- (STFrameKind)kind { return (STFrameKind)_header.kind; }
- (NSString *)identifier {
    if (self.kind==STFrameBuiltin) return ST_BUILTIN_ID;
    return self.kind==STFrameCustom?[NSString stringWithUTF8String:_header.uuid]:nil;
}
- (UIImage *)applyOnce:(UIImage *)shot {
    if (_fd<0 || self.kind!=STFrameCustom) return nil;
    NSMutableData *png=[NSMutableData dataWithLength:_header.pngLength];
    NSMutableData *cfg=[NSMutableData dataWithLength:_header.cfgLength];
    int result=STReadFrameBytes(_fd,&_header,png.mutableBytes,cfg.mutableBytes);
    close(_fd); _fd=-1;
    if (result) return nil;
    UIImage *shell=STReadPNG(png,0);
    STQuad quad;
    if (!shell || !STDecodeConfig(cfg,shell.size.width,shell.size.height,&quad,NULL,NULL)) return nil;
    return STComposite(shot,shell,quad);
}
- (BOOL)readOverlayImage:(UIImage **)outImage quad:(STQuad *)outQuad {
    if (self.kind!=STFrameCustom) return NO;
    STActiveFrame *fresh=[STActiveFrame openWithError:NULL];
    if (!fresh || fresh.kind!=STFrameCustom) return NO;
    NSMutableData *png=[NSMutableData dataWithLength:fresh->_header.pngLength];
    NSMutableData *cfg=[NSMutableData dataWithLength:fresh->_header.cfgLength];
    int result=STReadFrameBytes(fresh->_fd,&fresh->_header,png.mutableBytes,cfg.mutableBytes);
    close(fresh->_fd); fresh->_fd=-1;
    if (result) return NO;
    UIImage *shell=STReadPNG(png,0);
    STQuad quad;
    if (!shell || !STDecodeConfig(cfg,shell.size.width,shell.size.height,&quad,NULL,NULL)) return NO;
    if (outImage) *outImage=shell;
    if (outQuad) *outQuad=quad;
    return YES;
}
@end

NSString *STSelectedFrame(void) {
    return [STActiveFrame openWithError:NULL].identifier;
}
static BOOL STSelectError(NSError **error, NSInteger code, NSString *text) {
    if (error) *error=[NSError errorWithDomain:@"ScreenshotTools.Frame" code:code userInfo:@{NSLocalizedDescriptionKey:text}];
    return NO;
}
BOOL STSetSelectedFrame(NSString *identifier, NSError **error) {
    BOOL builtin=[identifier isEqualToString:ST_BUILTIN_ID];
    NSData *png=nil, *cfg=nil;
    NSString *uuid=nil;
    if (!builtin) {
        uuid=identifier?[[NSUUID alloc] initWithUUIDString:identifier].UUIDString:nil;
        if (!uuid) return STSelectError(error,1,@"请选择一套有效素材。");
        NSURL *folder=STFrameFolder(uuid);
        png=STReadFile([folder URLByAppendingPathComponent:@"frame.png"],ST_PNG_LIMIT);
        cfg=STReadFile([folder URLByAppendingPathComponent:@"frame.cfg"],ST_ACTIVE_CFG_MAX);
        UIImage *shell=STReadPNG(png,0);
        STQuad quad;
        if (!shell || !STDecodeConfig(cfg,shell.size.width,shell.size.height,&quad,NULL,NULL))
            return STSelectError(error,2,@"这套 PNG 或 CFG 不完整或不匹配，未切换。请重新导入。");
    }
    if (STPublishFrame(STActivePath().fileSystemRepresentation,uuid.UTF8String,png.bytes,png.length,cfg.bytes,cfg.length)) {
        int code=errno;
        NSString *msg=code==ENOSPC?@"剩余空间不足，未切换套壳。":
            [NSString stringWithFormat:@"无法写入套壳共享目录（%d），未切换。请确认已安装对应版本并重载桌面。",code];
        return STSelectError(error,code,msg);
    }
    if (![STSelectedFrame() isEqualToString:identifier])
        return STSelectError(error,3,@"无法确认已选素材，请重新点选。");
    return YES;
}

NSURL *STFrameFolder(NSString *identifier) {
    NSURL *url = [NSURL fileURLWithPath:@"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames" isDirectory:YES];
    if (!identifier) return url;
    NSString *uuid = [[NSUUID alloc] initWithUUIDString:identifier].UUIDString;
    return uuid ? [url URLByAppendingPathComponent:uuid isDirectory:YES] : nil;
}
NSData *STReadFile(NSURL *url, NSUInteger maximum) {
    if (!url.isFileURL) return nil;
    NSNumber *number=nil, *regular=nil, *symlink=nil;
    if (![url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] || !regular.boolValue ||
        ![url getResourceValue:&symlink forKey:NSURLIsSymbolicLinkKey error:nil] || symlink.boolValue ||
        ![url getResourceValue:&number forKey:NSURLFileSizeKey error:nil] || number.unsignedLongLongValue>maximum) return nil;
    NSFileHandle *f = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if (!f || !number.unsignedLongLongValue) return nil;
    NSMutableData *data=[NSMutableData dataWithCapacity:number.unsignedIntegerValue];
    while (data.length<number.unsignedIntegerValue) {
        NSData *chunk=[f readDataUpToLength:number.unsignedIntegerValue-data.length error:nil];
        if (!chunk.length) break;
        [data appendData:chunk];
    }
    [f closeAndReturnError:nil];
    return data.length && data.length<=maximum && data.length==number.unsignedLongLongValue ? data : nil;
}
UIImage *STReadPNG(NSData *data, NSUInteger maxSide) {
    if (data.length<24 || data.length>ST_PNG_LIMIT || memcmp(data.bytes,"\x89PNG\r\n\x1a\n",8)) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data,NULL);
    if (!src) return nil;
    NSDictionary *info = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src,0,NULL));
    double w = [info[(__bridge NSString *)kCGImagePropertyPixelWidth] doubleValue];
    double h = [info[(__bridge NSString *)kCGImagePropertyPixelHeight] doubleValue];
    CGImageRef cg = NULL;
    if (w>=16 && h>=16 && MAX(w,h)<=8192 && w*h<=16000000 && CGImageSourceGetCount(src)==1) {
        if (maxSide && MAX(w,h)>maxSide) {
            NSDictionary *opts=@{(__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
                                 (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize:@(maxSide)};
            cg=CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opts);
        } else cg=CGImageSourceCreateImageAtIndex(src,0,NULL);
    }
    CFRelease(src);
    if (!cg) return nil;
    UIImage *result = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return result;
}

UIImage *STComposite(UIImage *shot, UIImage *overlay, STQuad q) {
    if (!shot.CGImage || !overlay.CGImage) return nil;
    CGFloat w=CGImageGetWidth(overlay.CGImage), h=CGImageGetHeight(overlay.CGImage);
    if (!STValidQuad(q,w,h)) return nil;
    // Preserve screenshot detail: if the template canvas is smaller than the
    // screenshot area defined by CFG, scale the whole canvas up uniformly.
    double minX=q.p[0].x, maxX=q.p[0].x, minY=q.p[0].y, maxY=q.p[0].y;
    for (int i=1;i<4;i++) { minX=fmin(minX,q.p[i].x); maxX=fmax(maxX,q.p[i].x); minY=fmin(minY,q.p[i].y); maxY=fmax(maxY,q.p[i].y); }
    double qw=maxX-minX, qh=maxY-minY;
    CGFloat shotScale=MAX(shot.scale,1);
    CGFloat shotW=shot.size.width*shotScale, shotH=shot.size.height*shotScale;
    CGFloat scale=1;
    if (qw>0 && qh>0 && shotW>0 && shotH>0) {
        scale=MAX(shotW/qw, shotH/qh);
        if (scale>4) scale=4;
        if (scale<1) scale=1;
    }
    if (w*scale>6000 || h*scale>6000) scale=fmin(6000/w,6000/h);
    if ((w*scale)*(h*scale) > 24000000.0) scale=sqrt(24000000.0/(w*h));
    if (scale<1) scale=1;
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context=[CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}]; });
    const int orientations[] = {1,3,8,6,2,4,5,7};
    CIImage *image=[CIImage imageWithCGImage:shot.CGImage];
    if ((NSUInteger)shot.imageOrientation<8) image=[image imageByApplyingOrientation:orientations[shot.imageOrientation]];
    CIFilter *warp=[CIFilter filterWithName:@"CIPerspectiveTransform"];
    [warp setValue:image forKey:kCIInputImageKey];
    NSArray *keys=@[@"inputTopLeft",@"inputTopRight",@"inputBottomRight",@"inputBottomLeft"];
    // CFG is top-left based; Core Image has a bottom-left origin.
    for (int i=0; i<4; i++) [warp setValue:[CIVector vectorWithX:q.p[i].x*scale Y:(h-q.p[i].y)*scale] forKey:keys[i]];
    CIImage *background=warp.outputImage;
    if (!background) return nil;
    CGFloat outW=ceil(w*scale), outH=ceil(h*scale);
    CGRect canvas=CGRectMake(0,0,outW,outH);
    CIImage *shell=[CIImage imageWithCGImage:overlay.CGImage];
    if (scale!=1) shell=[shell imageByApplyingTransform:CGAffineTransformMakeScale(scale,scale)];
    CIImage *render=[shell imageByCompositingOverImage:[background imageByCroppingToRect:canvas]];
    CGImageRef result=[context createCGImage:render fromRect:canvas];
    if (!result) return nil;
    UIImage *output=[UIImage imageWithCGImage:result];
    CGImageRelease(result);
    return output;
}

UIImage *STApplyBuiltinDeviceFrame(UIImage *image) {
    if (!image.CGImage) return nil;
    UIImage *source = [UIImage imageWithCGImage:image.CGImage scale:1 orientation:image.imageOrientation];
    CGFloat w = source.size.width, h = source.size.height;
    if (w <= 0 || h <= 0) return nil;
    CGFloat unit = MIN(w,h) / 390.0;
    CGFloat bezel = ceil(unit * 13), gap = ceil(unit * 29), inset = bezel + gap;
    CGSize size = CGSizeMake(w + 2 * inset, h + 2 * inset);
    if (size.width * size.height > 24000000 || MAX(size.width,size.height) > 16000) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        [[UIColor colorWithRed:0.93 green:0.94 blue:0.96 alpha:1] setFill];
        CGContextFillRect(cg, (CGRect){CGPointZero,size});
        CGRect screen = CGRectMake(inset, inset, w, h);
        CGRect body = CGRectInset(screen, -bezel, -bezel);
        CGFloat radius = 38 * unit;
        UIBezierPath *rim = [UIBezierPath bezierPathWithRoundedRect:body cornerRadius:radius + bezel];
        CGContextSaveGState(cg);
        CGContextSetShadowWithColor(cg, CGSizeMake(0,unit*8), unit*15, [UIColor colorWithWhite:0 alpha:0.27].CGColor);
        [[UIColor colorWithWhite:0.16 alpha:1] setFill];
        [rim fill];
        CGContextRestoreGState(cg);
        CGContextSaveGState(cg);
        if (w > h) {
            CGContextTranslateCTM(cg, 0, size.height);
            CGContextRotateCTM(cg, -M_PI_2);
        }
        CGFloat outerWidth = MIN(size.width,size.height), length = MAX(w,h);
        CGFloat offsets[] = {0.16, 0.25, 0.34, 0.27};
        CGFloat lengths[] = {0.045, 0.072, 0.072, 0.11};
        [[UIColor colorWithWhite:0.24 alpha:1] setFill];
        for (int i=0; i<4; i++) {
            CGFloat x = i == 3 ? outerWidth-gap-unit : gap-3*unit;
            CGRect key = CGRectMake(x, inset+offsets[i]*length, 4*unit, lengths[i]*length);
            [[UIBezierPath bezierPathWithRoundedRect:key cornerRadius:unit*1.6] fill];
        }
        CGContextRestoreGState(cg);
        for (int i=1; i<=3; i++) {
            CGFloat d = unit*i;
            [[UIColor colorWithWhite:i==1 ? 0.60 : (i==2 ? 0.32 : 0.035) alpha:1] setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectInset(body,d,d) cornerRadius:radius+bezel-d] fill];
        }
        CGRect speaker = w > h ? CGRectMake(gap+unit*5, size.height/2-26*unit, 2*unit, 52*unit)
                               : CGRectMake(size.width/2-26*unit, gap+unit*5, 52*unit, 2*unit);
        [[UIColor colorWithWhite:0.22 alpha:1] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:speaker cornerRadius:unit] fill];
        [[UIBezierPath bezierPathWithRoundedRect:screen cornerRadius:radius] addClip];
        [source drawInRect:screen];
    }];
}
