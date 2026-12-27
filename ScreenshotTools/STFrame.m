#import "STFrame.h"
#import "STShared.h"
#import "STBuiltinFrame.h"
#import "FrameDocument.h"
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>

#import <dlfcn.h>
#import <errno.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// libroot's arm64e slice is unavailable with the Linux lld toolchain, so
// derive the jailbreak prefix from this dylib's own installed path
// (<prefix>/Library/MobileSubstrate/DynamicLibraries/ScreenshotTools.dylib).
static NSString *STJBRootPrefix(void) {
    static NSString *prefix;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info={0};
        if (dladdr((const void *)&STJBRootPrefix,&info) && info.dli_fname) {
            NSString *own=[NSString stringWithUTF8String:info.dli_fname];
            NSRange r=[own rangeOfString:@"/Library/"];
            if (r.location!=NSNotFound && r.location>0)
                prefix=[own substringToIndex:r.location];
        }
        if (!prefix) prefix=@"/var/jb";
    });
    return prefix;
}

// Resolve relative to the installed components, not the host's home directory.
static NSString *STActivePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *mapped=[STJBRootPrefix() stringByAppendingString:@"/Library/" ST_ACTIVE_DIR "/" ST_ACTIVE_FILE];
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
        if (!path) path=[STJBRootPrefix() stringByAppendingString:@"/Library/" ST_ACTIVE_DIR "/" ST_ACTIVE_FILE];
    });
    return path;
}

NSString *STSharedSupportFolder(void) {
    return STActivePath().stringByDeletingLastPathComponent;
}

// ------------------------------------------------ 自定义素材缓存
// active.stf 同时只有一套素材，缓存只留一条：壳图 + quad。
// 键 = 路径 + mtime(秒+纳秒) + size，再加 inode/uuid/png+cfg 长度
// 防同尺寸同 mtime 换素材串话。身份在 open 时对已钉住的 fd fstat
// 取得：open 后用户换了素材，本次仍用 open 时那套（fd 语义不变），
// 只是缓存键对不上、走正常读文件。发布走 rename 换 inode，
// 正常切换必 miss。失败不缓存，下次重试。
typedef struct {
    dev_t dev;
    ino_t ino;
    off_t size;
    time_t mtimeSec;
    long mtimeNsec;
    uint32_t pngLength;
    uint32_t cfgLength;
    char uuid[37];
} STFrameCacheKey;

static NSString *gSTFrameCachePath;
static STFrameCacheKey gSTFrameCacheKey;
static UIImage *gSTFrameCacheShell;
static STQuad gSTFrameCacheQuad;
static BOOL gSTFrameCacheValid;

static NSLock *STFrameCacheLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
static BOOL STFrameKeyFromStat(const struct stat *st, const STFrameHeader *header,
                               STFrameCacheKey *key) {
    if (!st || !header || !key || header->kind != STFrameCustom) return NO;
    memset(key, 0, sizeof(*key));
    key->dev = st->st_dev;
    key->ino = st->st_ino;
    key->size = st->st_size;
    key->mtimeSec = st->st_mtimespec.tv_sec;
    key->mtimeNsec = st->st_mtimespec.tv_nsec;
    key->pngLength = header->pngLength;
    key->cfgLength = header->cfgLength;
    memcpy(key->uuid, header->uuid, sizeof(key->uuid));
    return YES;
}
static BOOL STFrameKeyEqual(const STFrameCacheKey *a, const STFrameCacheKey *b) {
    return a->dev == b->dev && a->ino == b->ino && a->size == b->size &&
           a->mtimeSec == b->mtimeSec && a->mtimeNsec == b->mtimeNsec &&
           a->pngLength == b->pngLength && a->cfgLength == b->cfgLength &&
           !memcmp(a->uuid, b->uuid, sizeof(a->uuid));
}
// 以下两个函数调用方须已持 STFrameCacheLock。
static BOOL STFrameCacheLookup(NSString *path, const STFrameCacheKey *key,
                               UIImage **outShell, STQuad *outQuad) {
    if (!gSTFrameCacheValid || !gSTFrameCacheShell ||
        ![gSTFrameCachePath isEqualToString:path] ||
        !STFrameKeyEqual(&gSTFrameCacheKey, key)) return NO;
    if (outShell) *outShell = gSTFrameCacheShell;
    if (outQuad) *outQuad = gSTFrameCacheQuad;
    return YES;
}
static void STFrameCacheStore(NSString *path, const STFrameCacheKey *key,
                              UIImage *shell, STQuad quad) {
    gSTFrameCachePath = [path copy];
    gSTFrameCacheKey = *key;
    gSTFrameCacheShell = shell;
    gSTFrameCacheQuad = quad;
    gSTFrameCacheValid = shell != nil;
}
static void STFrameCacheClear(void) {
    [STFrameCacheLock() lock];
    gSTFrameCachePath = nil;
    gSTFrameCacheShell = nil;
    gSTFrameCacheValid = NO;
    [STFrameCacheLock() unlock];
}

@interface STActiveFrame ()
- (BOOL)loadShell:(UIImage **)outShell quad:(STQuad *)outQuad
           reason:(NSString **)outReason;
@end

@implementation STActiveFrame {
    int _fd;
    STFrameHeader _header;
    STFrameCacheKey _key;
    BOOL _keyValid;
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
    struct stat st;
    if (!fstat(selection->_fd,&st))
        selection->_keyValid=STFrameKeyFromStat(&st,&selection->_header,&selection->_key);
    return selection;
}
- (void)dealloc { if (_fd>=0) close(_fd); }
- (STFrameKind)kind { return (STFrameKind)_header.kind; }
- (NSString *)identifier {
    if (self.kind==STFrameBuiltin) return ST_BUILTIN_ID;
    return self.kind==STFrameCustom?[NSString stringWithUTF8String:_header.uuid]:nil;
}
- (UIImage *)applyOnce:(UIImage *)shot { return [self applyOnce:shot region:NO]; }
// 取壳图+quad：命中缓存直接用（不读文件/不验 CRC/不解析 CFG/
// 不新建 CGImage）；未命中才读 fd 并填缓存。锁内完成加载 =
// 并发调用单飞，只解码一次，后到者等锁后命中。无论成败都消费
// 并关闭 fd，保持 applyOnce 只用一次的原语义。
- (BOOL)loadShell:(UIImage **)outShell quad:(STQuad *)outQuad
           reason:(NSString **)outReason {
    if (_fd<0 || self.kind!=STFrameCustom) return NO;
    NSString *path=STActivePath();
    NSLock *lock=STFrameCacheLock();
    [lock lock];
    UIImage *shell=nil;
    STQuad quad;
    BOOL ok=_keyValid && STFrameCacheLookup(path,&_key,&shell,&quad);
    if (!ok) {
        NSMutableData *png=[NSMutableData dataWithLength:_header.pngLength];
        NSMutableData *cfg=[NSMutableData dataWithLength:_header.cfgLength];
        int result=STReadFrameBytes(_fd,&_header,png.mutableBytes,cfg.mutableBytes);
        if (result) {
            NSLog(@"[ScreenshotTools] frame read bytes failed %d",result);
        } else {
            shell=STReadPNG(png,0);
            NSString *reason=nil;
            if (shell && STDecodeConfig(cfg,shell.size.width,shell.size.height,&quad,NULL,&reason)) {
                ok=YES;
                if (_keyValid) STFrameCacheStore(path,&_key,shell,quad);
            } else {
                NSLog(@"[ScreenshotTools] frame cfg decode failed shell=%@ reason=%@",shell,reason);
                if (outReason) *outReason=reason;
                shell=nil;
            }
        }
    }
    close(_fd); _fd=-1;
    [lock unlock];
    if (!ok) return NO;
    if (outShell) *outShell=shell;
    if (outQuad) *outQuad=quad;
    return YES;
}
- (UIImage *)applyOnce:(UIImage *)shot region:(BOOL)region {
    if (self.kind==STFrameBuiltin)
        return region ? STApplyBuiltinDeviceFrameRegion(shot)
                      : STApplyBuiltinDeviceFrame(shot);
    UIImage *shell=nil;
    STQuad quad;
    if (![self loadShell:&shell quad:&quad reason:NULL]) return nil;
    UIImage *out=region ? STCompositeRegion(shot,shell,quad)
                        : STComposite(shot,shell,quad);
    if (!out) NSLog(@"[ScreenshotTools] frame composite failed shot=%.0fx%.0f shell=%.0fx%.0f",
                    shot.size.width,shot.size.height,shell.size.width,shell.size.height);
    return out;
}
- (BOOL)readOverlayImage:(UIImage **)outImage quad:(STQuad *)outQuad {
    if (self.kind==STFrameBuiltin) return STBuiltinFrameShell(outImage,outQuad);
    if (self.kind!=STFrameCustom) return NO;
    STActiveFrame *fresh=[STActiveFrame openWithError:NULL];
    if (!fresh || fresh.kind!=STFrameCustom) return NO;
    return [fresh loadShell:outImage quad:outQuad reason:NULL];
}
@end

NSString *STFrameIdentifierForFolderName(NSString *folderName) {
    if (!folderName.length) return nil;
    NSString *upper = folderName.uppercaseString;
    if ([[NSUUID alloc] initWithUUIDString:upper]) return upper;   // 旧版素材：文件夹名就是 UUID
    NSData *utf8 = [folderName dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8.length) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(utf8.bytes, (CC_LONG)utf8.length, digest);   // 只用于生成稳定 ID（非安全用途），取前 16 字节拼成 UUID 形式
    return [NSString stringWithFormat:@"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]];
}

BOOL STReadFrameFolder(NSURL *folder, NSData **outPNG, NSData **outCFG) {
    if (!folder.isFileURL) return NO;
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder.path error:nil];
    if (!names.count) return NO;
    NSMutableArray<NSString *> *pngs = [NSMutableArray array], *cfgs = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *ext = name.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"png"]) [pngs addObject:name];
        else if ([ext isEqualToString:@"cfg"]) [cfgs addObject:name];
    }
    if (!pngs.count || !cfgs.count) return NO;
    NSString *pngName = nil, *cfgName = nil;
    if ([pngs containsObject:@"frame.png"] && [cfgs containsObject:@"frame.cfg"]) { pngName = @"frame.png"; cfgName = @"frame.cfg"; }
    if (!pngName) {
        for (NSString *p in pngs) {
            NSString *base = p.stringByDeletingPathExtension;
            for (NSString *c in cfgs) {
                if ([c.stringByDeletingPathExtension isEqualToString:base]) { pngName = p; cfgName = c; break; }
            }
            if (pngName) break;
        }
    }
    if (!pngName) { pngName = pngs.firstObject; cfgName = cfgs.firstObject; }
    NSData *png = STReadFile([folder URLByAppendingPathComponent:pngName], ST_PNG_LIMIT);
    NSData *cfg = STReadFile([folder URLByAppendingPathComponent:cfgName], ST_ACTIVE_CFG_MAX);
    if (!png.length || !cfg.length) return NO;
    if (outPNG) *outPNG = png;
    if (outCFG) *outCFG = cfg;
    return YES;
}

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
    UIImage *shell=nil;
    STQuad quad;
    if (!builtin) {
        uuid=identifier?[[NSUUID alloc] initWithUUIDString:identifier].UUIDString:nil;
        if (!uuid) return STSelectError(error,1,@"请选择一套有效素材。");
        NSURL *folder=STFrameFolder(uuid);
        if (!folder || !STReadFrameFolder(folder,&png,&cfg))
            return STSelectError(error,2,@"这套素材文件夹里缺少 PNG 或 CFG，未切换。");
        shell=STReadPNG(png,0);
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
    // 校验时已解码好的壳图直接进缓存，选完第一次套壳即命中；
    // 切回内置则清掉自定义缓存释放壳图。
    if (builtin) {
        STFrameCacheClear();
    } else if (shell) {
        struct stat st;
        STFrameHeader header={0};
        header.kind=STFrameCustom;
        header.pngLength=(uint32_t)png.length;
        header.cfgLength=(uint32_t)cfg.length;
        strncpy(header.uuid,uuid.UTF8String,sizeof(header.uuid)-1);
        STFrameCacheKey key;
        if (!stat(STActivePath().fileSystemRepresentation,&st) &&
            STFrameKeyFromStat(&st,&header,&key)) {
            [STFrameCacheLock() lock];
            STFrameCacheStore(STActivePath(),&key,shell,quad);
            [STFrameCacheLock() unlock];
        }
    }
    return YES;
}

NSURL *STFrameFolder(NSString *identifier) {
    NSURL *url = [NSURL fileURLWithPath:STFrameLibraryFolder() isDirectory:YES];
    if (!identifier) return url;
    NSString *uuid = [[NSUUID alloc] initWithUUIDString:identifier].UUIDString;
    if (!uuid) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    // 旧版素材：文件夹名就是 UUID
    NSURL *direct = [url URLByAppendingPathComponent:uuid isDirectory:YES];
    if ([fm fileExistsAtPath:direct.path isDirectory:&isDir] && isDir) return direct;
    // 新版素材：文件夹名 = 素材名，identifier 由文件夹名派生
    NSArray<NSURL *> *entries = [fm contentsOfDirectoryAtURL:url includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    for (NSURL *entry in entries) {
        NSNumber *dirFlag = nil;
        if (![entry getResourceValue:&dirFlag forKey:NSURLIsDirectoryKey error:nil] || !dirFlag.boolValue) continue;
        if ([STFrameIdentifierForFolderName(entry.lastPathComponent) isEqualToString:uuid]) return entry;
    }
    return nil;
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

static UIImage *STCompositeInternal(UIImage *shot, UIImage *overlay, STQuad q, BOOL region);
// 整屏截图套壳：cfg+png 原合成，整屏图精确贴合屏幕区，不做填充改造。
UIImage *STComposite(UIImage *shot, UIImage *overlay, STQuad q) {
    return STCompositeInternal(shot, overlay, q, NO);
}
// 区域套壳：居中 aspect-fit，空白透明无背景。
UIImage *STCompositeRegion(UIImage *shot, UIImage *overlay, STQuad q) {
    return STCompositeInternal(shot, overlay, q, YES);
}
static UIImage *STCompositeInternal(UIImage *shot, UIImage *overlay, STQuad q, BOOL region) {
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
    // 注意：触发上限后 scale 可 <1，不得再钳回 1 撤销上限（全屏大图
    // 画布失控会让 createCGImage 失败）。
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context=[CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}]; });
    const int orientations[] = {1,3,8,6,2,4,5,7};
    CIImage *image=[CIImage imageWithCGImage:shot.CGImage];
    if ((NSUInteger)shot.imageOrientation<8) image=[image imageByApplyingOrientation:orientations[shot.imageOrientation]];
    // 区域套壳不拉伸：选区图比例与屏幕区（quad）不一致时 aspect-fit
    // 居中放进 quad 比例画布，空白透明无背景，再透视贴合。
    // 整屏套壳（region=NO）不走此路：整屏图按 cfg 精确进屏幕区。
    if (region && qw>0 && qh>0 && shotW>0 && shotH>0) {
        double quadAspect=qw/qh, shotAspect=shotW/shotH;
        if (fabs(shotAspect-quadAspect)/quadAspect>0.01) {
            double cw,ch;
            if (shotAspect>quadAspect) { cw=shotW; ch=shotW/quadAspect; }
            else { ch=shotH; cw=shotH*quadAspect; }
            if (cw>6000 || ch>6000) { double f=fmin(6000/cw,6000/ch); cw*=f; ch*=f; }
            CGSize canvasSize=CGSizeMake(floor(cw),floor(ch));
            UIGraphicsImageRendererFormat *fmt=[UIGraphicsImageRendererFormat defaultFormat];
            fmt.scale=1; fmt.opaque=NO; // 空白透明，无背景填充
            fmt.preferredRange=UIGraphicsImageRendererFormatRangeStandard;
            UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc]
                initWithSize:canvasSize format:fmt];
            UIImage *fitted=[renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx){
                (void)ctx; // 画布透明：空白无背景，不填充不压暗
                // 原图 aspect-fit 居中，不裁切不拉伸
                CGFloat fitScale=fmin(canvasSize.width/shotW,canvasSize.height/shotH);
                CGSize fitSize=CGSizeMake(shotW*fitScale,shotH*fitScale);
                [shot drawInRect:CGRectMake((canvasSize.width-fitSize.width)/2,
                                            (canvasSize.height-fitSize.height)/2,
                                            fitSize.width,fitSize.height)];
            }];
            if (fitted.CGImage) image=[CIImage imageWithCGImage:fitted.CGImage];
        }
    }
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
    // 原合成：屏幕图透视贴合 cfg 屏幕区，壳 PNG 叠上；壳外透明区
    // 保持透明（cfg+png 本来面貌），不加模糊背景填充。
    CIImage *render=[shell imageByCompositingOverImage:
        [background imageByCroppingToRect:canvas]];
    CGImageRef result=[context createCGImage:render fromRect:canvas];
    if (!result) return nil;
    UIImage *output=[UIImage imageWithCGImage:result];
    CGImageRelease(result);
    return output;
}

static UIImage *gSTBuiltinShell = nil;
static STQuad gSTBuiltinQuad;
static BOOL gSTBuiltinReady = NO;
static BOOL gSTBuiltinTried = NO;

BOOL STBuiltinFrameShell(UIImage **outImage, STQuad *outQuad) {
    // 锁内单飞：并发首调只解码一次（原无锁版会重复解码/竞态写全局）。
    NSLock *lock = STFrameCacheLock();
    [lock lock];
    if (!gSTBuiltinTried) {
        gSTBuiltinTried = YES;
        NSData *png = STBuiltinFramePNGData();
        NSData *cfg = STBuiltinFrameCFGData();
        UIImage *shell = (png.length && cfg.length) ? STReadPNG(png, 0) : nil;
        STQuad quad;
        if (shell && STDecodeConfig(cfg, shell.size.width, shell.size.height, &quad, NULL, NULL)) {
            gSTBuiltinShell = shell;
            gSTBuiltinQuad = quad;
            gSTBuiltinReady = YES;
        }
    }
    BOOL ready = gSTBuiltinReady;
    if (ready) {
        if (outImage) *outImage = gSTBuiltinShell;
        if (outQuad) *outQuad = gSTBuiltinQuad;
    }
    [lock unlock];
    return ready;
}

void STPrewarmActiveFrame(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            STActiveFrame *frame = [STActiveFrame openWithError:NULL];
            if (!frame) return;
            if (frame.kind == STFrameBuiltin) {
                STBuiltinFrameShell(NULL, NULL);
            } else if (frame.kind == STFrameCustom) {
                [frame loadShell:NULL quad:NULL reason:NULL];
            }
        }
    });
}

UIImage *STApplyBuiltinDeviceFrame(UIImage *image) {
    if (!image.CGImage) return nil;
    UIImage *shell = nil;
    STQuad quad;
    if (!STBuiltinFrameShell(&shell, &quad)) return nil;
    return STComposite(image, shell, quad);
}
UIImage *STApplyBuiltinDeviceFrameRegion(UIImage *image) {
    if (!image.CGImage) return nil;
    UIImage *shell = nil;
    STQuad quad;
    if (!STBuiltinFrameShell(&shell, &quad)) return nil;
    return STCompositeRegion(image, shell, quad);
}
