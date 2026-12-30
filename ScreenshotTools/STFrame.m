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
// 多条 LRU（最多 4 套）：壳图预解码后常驻，来回切换素材直接命中，
// 不重复读 PNG/CFG/解码；超限淘汰最久未用，内存警告只留最近一套。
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

static NSMutableDictionary<NSString *, NSDictionary *> *gSTFrameCacheEntries;
static NSMutableArray<NSString *> *gSTFrameCacheOrder; // 旧 -> 新
static const NSUInteger kSTFrameCacheMaxEntries = 4;

static NSLock *STFrameCacheLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSLock new];
        gSTFrameCacheEntries = [NSMutableDictionary dictionary];
        gSTFrameCacheOrder = [NSMutableArray array];
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            [lock lock];
            while (gSTFrameCacheOrder.count > 1) {
                NSString *oldest = gSTFrameCacheOrder.firstObject;
                [gSTFrameCacheOrder removeObjectAtIndex:0];
                [gSTFrameCacheEntries removeObjectForKey:oldest];
            }
            [lock unlock];
        }];
    });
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
static NSString *STFrameCacheKeyString(NSString *path, const STFrameCacheKey *key) {
    return [NSString stringWithFormat:@"%@|%llu|%llu|%lld|%lld|%ld|%u|%u|%s",
        path, (unsigned long long)key->dev, (unsigned long long)key->ino,
        (long long)key->size, (long long)key->mtimeSec, key->mtimeNsec,
        key->pngLength, key->cfgLength, key->uuid];
}
// 以下两个函数调用方须已持 STFrameCacheLock。
static BOOL STFrameCacheLookup(NSString *path, const STFrameCacheKey *key,
                               UIImage **outShell, STQuad *outQuad) {
    NSString *keyString = STFrameCacheKeyString(path, key);
    NSDictionary *entry = gSTFrameCacheEntries[keyString];
    if (!entry) return NO;
    [gSTFrameCacheOrder removeObject:keyString];
    [gSTFrameCacheOrder addObject:keyString]; // LRU 提升
    if (outShell) *outShell = entry[@"shell"];
    if (outQuad) [entry[@"quad"] getValue:outQuad];
    return YES;
}
static void STFrameCacheStore(NSString *path, const STFrameCacheKey *key,
                              UIImage *shell, STQuad quad) {
    if (!shell) return;
    // 入缓存即同步预解码：之后切换命中/合成不再等懒解码。
    if ([shell respondsToSelector:@selector(prepareForDisplay)])
        shell = [shell performSelector:@selector(prepareForDisplay)] ?: shell;
    NSString *keyString = STFrameCacheKeyString(path, key);
    gSTFrameCacheEntries[keyString] = @{
        @"shell": shell,
        @"quad": [NSValue valueWithBytes:&quad objCType:@encode(STQuad)],
    };
    [gSTFrameCacheOrder removeObject:keyString];
    [gSTFrameCacheOrder addObject:keyString];
    while (gSTFrameCacheOrder.count > kSTFrameCacheMaxEntries) {
        NSString *oldest = gSTFrameCacheOrder.firstObject;
        [gSTFrameCacheOrder removeObjectAtIndex:0];
        [gSTFrameCacheEntries removeObjectForKey:oldest];
    }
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
- (UIImage *)applyOnceLong:(UIImage *)shot {
    if (self.kind==STFrameBuiltin)
        return STApplyBuiltinDeviceFrameLong(shot);
    UIImage *shell=nil;
    STQuad quad;
    if (![self loadShell:&shell quad:&quad reason:NULL]) return nil;
    UIImage *out=STCompositeLong(shot,shell,quad);
    if (!out) NSLog(@"[ScreenshotTools] long frame composite failed shot=%.0fx%.0f shell=%.0fx%.0f",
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
    // 校验时已解码好的壳图直接进缓存（入缓存预解码），选完第一次
    // 套壳即命中；切回内置不清自定义缓存，切回来仍命中不重解码。
    if (!builtin && shell) {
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

// 横屏套壳：截图与 cfg 屏幕区横竖不一致时旋转壳图+quad，内容保持
// 正向贴合横屏壳，不把横屏图透视压进竖屏屏幕区（旧版全屏横屏
// 套壳会被压扁拉长）。旋转方向跟随当前物理横屏侧：设备左横时
// 机身顶（灵动岛侧）在左，壳逆时针转；右横则顺时针。非横屏
// 场景（贴图/历史后套壳）默认逆时针，成品仍为正向横屏壳。
BOOL STRotateShellForAspect(CGFloat shotAspect, UIImage **overlay, STQuad *q,
                             BOOL clockwise) {
    if (shotAspect < 0.01 || !overlay || !(*overlay).CGImage || !q) return NO;
    CGFloat w = CGImageGetWidth((*overlay).CGImage);
    CGFloat h = CGImageGetHeight((*overlay).CGImage);
    if (!STValidQuad(*q, w, h)) return NO;
    double minX=q->p[0].x, maxX=q->p[0].x, minY=q->p[0].y, maxY=q->p[0].y;
    for (int i=1;i<4;i++) {
        minX=fmin(minX,q->p[i].x); maxX=fmax(maxX,q->p[i].x);
        minY=fmin(minY,q->p[i].y); maxY=fmax(maxY,q->p[i].y);
    }
    double qw=maxX-minX, qh=maxY-minY;
    if (qw<1 || qh<1) return NO;
    double quadAspect = qw / qh;
    BOOL mismatch = (shotAspect > 1.15 && quadAspect < 0.87) ||
                    (shotAspect < 0.87 && quadAspect > 1.15);
    if (!mismatch) return NO;
    UIImageOrientation orientation = clockwise
        ? UIImageOrientationRight : UIImageOrientationLeft;
    UIImage *oriented = [UIImage imageWithCGImage:(*overlay).CGImage
                                            scale:1 orientation:orientation];
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = NO;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(h, w) format:fmt];
    UIImage *rotated = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
            (void)ctx;
            [oriented drawInRect:CGRectMake(0, 0, h, w)];
        }];
    if (!rotated.CGImage) return NO;
    STQuad old = *q, next;
    if (clockwise) {
        // (x,y)->(h-y,x)；新序 TL/TR/BR/BL = 旧 BL/TL/TR/BR。
        int order[4] = {3, 0, 1, 2};
        for (int i=0;i<4;i++) {
            next.p[i].x = h - old.p[order[i]].y;
            next.p[i].y = old.p[order[i]].x;
        }
    } else {
        // (x,y)->(y,w-x)；新序 TL/TR/BR/BL = 旧 TR/BR/BL/TL。
        int order[4] = {1, 2, 3, 0};
        for (int i=0;i<4;i++) {
            next.p[i].x = old.p[order[i]].y;
            next.p[i].y = w - old.p[order[i]].x;
        }
    }
    if (!STValidQuad(next, h, w)) return NO;
    *overlay = rotated;
    *q = next;
    NSLog(@"[ScreenshotTools] frame shell rotated %@ aspect=%.3f quad=%.0fx%.0f",
          clockwise ? @"cw" : @"ccw", shotAspect, qw, qh);
    return YES;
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
    STRotateShellForAspect(shot.size.width / MAX(1.0, shot.size.height),
                           &overlay, &q,
                           UIDevice.currentDevice.orientation ==
                               UIDeviceOrientationLandscapeRight);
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

// ------------------------------------------------ 长图套壳
// 壳身纵向拉长拼接：cfg 屏幕区须近矩形（透视素材退化区域套壳）。
// 顶段（0..屏幕区上边，含顶边框/灵动岛区）与底段（屏幕区下边..
// 壳底，含底边框）原样保留；中段不整段拉伸（侧键会被拉成长条），
// 而是扫描屏幕区行带、挑左右边框列逐行变化最小的一带（安静带，
// 通常是无按键的直边框段）纵向平铺到长图高度，平铺接缝落在边框
// 均匀处不可见。长图内容按屏幕区宽等比缩放、高度完整贴合延伸后
// 的屏幕区，内容不裁切不拉伸；壳外透明区保持透明。
// 内存守卫：输出像素上限 40MP、单边上限 60000px，超限整体降采样
// （长图本身已受拼接画布预算约束，正常不触发）；绘制按 2048px
// 横带分段裁剪，避免整幅中间栅格。

// 扫描壳图边框列，返回中段安静带起始行（壳像素坐标）。
// 失败/无边框列时返回屏幕区中部行带。
static CGFloat STLongFrameQuietBandY(CGImageRef shellCG, CGFloat shellW,
                                     CGFloat shellH, CGRect screen,
                                     CGFloat bandH) {
    CGFloat fallback = screen.origin.y +
        MAX(0, (screen.size.height - bandH) / 2);
    NSUInteger w = (NSUInteger)shellW, h = (NSUInteger)shellH;
    if (!shellCG || w < 8 || h < 8 || w * h > 20000000) return fallback;
    NSUInteger sx = (NSUInteger)MAX(0, floor(screen.origin.x));
    NSUInteger ex = (NSUInteger)MIN((CGFloat)w,
        ceil(screen.origin.x + screen.size.width));
    if (sx < 2 && ex > w - 2) return fallback; // 满幅壳无边框列可扫
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) return fallback;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), shellCG);
    const uint8_t *px = CGBitmapContextGetData(ctx);
    if (!px) { CGContextRelease(ctx); return fallback; }
    // 上下文原点左下：像素行 r（自上而下）对应内存行 h-1-r。
    NSUInteger y0 = (NSUInteger)MAX(0, floor(screen.origin.y));
    NSUInteger y1 = (NSUInteger)MIN((CGFloat)h,
        ceil(screen.origin.y + screen.size.height));
    NSUInteger bh = (NSUInteger)MAX(4, floor(bandH));
    if (y1 - y0 <= bh) { CGContextRelease(ctx); return fallback; }
    double bestScore = DBL_MAX;
    NSUInteger bestY = (NSUInteger)fallback;
    for (NSUInteger cand = y0; cand + bh <= y1; cand += 4) {
        double score = 0;
        for (NSUInteger r = cand + 1; r < cand + bh; r += 2) {
            const uint8_t *rowA = px + (h - r) * w * 4;
            const uint8_t *rowB = px + (h - 1 - r) * w * 4;
            for (NSUInteger x = 0; x < w; x += 2) {
                if (x >= sx && x < ex) continue; // 只看边框列
                const uint8_t *a = rowA + x * 4, *b = rowB + x * 4;
                score += abs(a[0] - b[0]) + abs(a[1] - b[1]) +
                         abs(a[2] - b[2]) + abs(a[3] - b[3]);
            }
        }
        // 平铺接缝：带尾行接带首行，差异加权，防按键在接缝处断开。
        const uint8_t *tail = px + (h - (cand + bh - 1) - 1) * w * 4;
        const uint8_t *head = px + (h - cand - 1) * w * 4;
        for (NSUInteger x = 0; x < w; x += 2) {
            if (x >= sx && x < ex) continue;
            const uint8_t *a = tail + x * 4, *b = head + x * 4;
            score += 4.0 * (abs(a[0] - b[0]) + abs(a[1] - b[1]) +
                            abs(a[2] - b[2]) + abs(a[3] - b[3]));
        }
        if (score < bestScore) { bestScore = score; bestY = cand; }
        if (bestScore == 0) break;
    }
    CGContextRelease(ctx);
    return (CGFloat)bestY;
}

static UIImage *STCompositeLongInternal(UIImage *shot, UIImage *overlay,
                                        STQuad q, CGFloat maxWidth) {
    if (!shot.CGImage || !overlay.CGImage) return nil;
    CGFloat shellW = CGImageGetWidth(overlay.CGImage);
    CGFloat shellH = CGImageGetHeight(overlay.CGImage);
    if (!STValidQuad(q, shellW, shellH)) return nil;
    // 近矩形校验：左右边竖直、上下边水平（容差 1% 壳尺寸或 4px）。
    CGFloat tolX = MAX(4.0, shellW * 0.01), tolY = MAX(4.0, shellH * 0.01);
    if (fabs(q.p[0].x - q.p[3].x) > tolX ||
        fabs(q.p[1].x - q.p[2].x) > tolX ||
        fabs(q.p[0].y - q.p[1].y) > tolY ||
        fabs(q.p[3].y - q.p[2].y) > tolY) {
        NSLog(@"[ScreenshotTools] long frame: quad not rectangular "
              @"(%.0f,%.0f)(%.0f,%.0f)(%.0f,%.0f)(%.0f,%.0f) shell=%.0fx%.0f, "
              @"caller falls back to region frame",
              q.p[0].x, q.p[0].y, q.p[1].x, q.p[1].y,
              q.p[2].x, q.p[2].y, q.p[3].x, q.p[3].y, shellW, shellH);
        return nil;
    }
    CGRect screen = CGRectMake(MIN(q.p[0].x, q.p[3].x),
                               MIN(q.p[0].y, q.p[1].y),
                               fabs(q.p[1].x - q.p[0].x),
                               fabs(q.p[3].y - q.p[0].y));
    if (screen.size.width < shellW * 0.3 ||
        screen.size.height < shellH * 0.3) {
        NSLog(@"[ScreenshotTools] long frame: screen rect too small %@",
              NSStringFromCGRect(screen));
        return nil;
    }
    CGFloat shotW = CGImageGetWidth(shot.CGImage);
    CGFloat shotH = CGImageGetHeight(shot.CGImage);
    if (shot.imageOrientation == UIImageOrientationLeft ||
        shot.imageOrientation == UIImageOrientationRight ||
        shot.imageOrientation == UIImageOrientationLeftMirrored ||
        shot.imageOrientation == UIImageOrientationRightMirrored) {
        CGFloat t = shotW; shotW = shotH; shotH = t;
    }
    if (shotW < 8 || shotH < 8) return nil;
    // 输出缩放：内容宽对齐屏幕区宽保细节（k=shotW/屏幕区宽），
    // 壳随之放大但封顶 3 倍防糊；像素/单边上限触发整体降采样。
    CGFloat k = MIN(shotW / screen.size.width, 3.0);
    if (maxWidth > 0) k = MIN(k, maxWidth / shellW);
    CGFloat outW = shellW * k;
    CGFloat contentH = shotH * (screen.size.width * k / shotW);
    CGFloat outH = (shellH - screen.size.height) * k + contentH;
    const double pixelCap = 40000000.0;
    double shrink = 1.0;
    if (outW * outH > pixelCap) shrink = sqrt(pixelCap / (outW * outH));
    if (outH * shrink > 60000.0) shrink = MIN(shrink, 60000.0 / outH);
    if (shrink < 1.0) {
        NSLog(@"[ScreenshotTools] long frame: output %.0fx%.0f over cap, "
              @"downsample x%.3f", outW, outH, shrink);
        k *= shrink; outW *= shrink; contentH *= shrink; outH *= shrink;
    }
    outW = floor(outW); outH = floor(outH);
    if (outW < 16 || outH < 16) return nil;
    CGFloat topH = screen.origin.y * k;
    CGFloat bottomY = topH + contentH;
    CGFloat bottomH = outH - bottomY;
    CGFloat bandH = MIN(128.0, MAX(16.0, screen.size.height / 8.0));
    bandH = MIN(bandH, screen.size.height);
    // 安静带扫描结果按壳图缓存：监控窗预览每 3 帧合成一次，
    // 不能每次重扫壳像素拖住拼接队列。壳图来自素材缓存指针稳定；
    // 换素材指针/尺寸/屏幕区变化即失效重扫。
    static UIImage *cachedShell = nil; // 强引用防指针复用串话
    static CGRect cachedScreen;
    static CGFloat cachedBandY = 0, cachedBandH = 0;
    static NSLock *bandLock = nil;
    static dispatch_once_t bandOnce;
    dispatch_once(&bandOnce, ^{ bandLock = [NSLock new]; });
    CGFloat bandY;
    [bandLock lock];
    if (cachedShell == overlay &&
        CGRectEqualToRect(cachedScreen, screen) && cachedBandH == bandH) {
        bandY = cachedBandY;
        [bandLock unlock];
    } else {
        [bandLock unlock];
        bandY = STLongFrameQuietBandY(overlay.CGImage, shellW, shellH,
                                      screen, bandH);
        [bandLock lock];
        cachedShell = overlay;
        cachedScreen = screen;
        cachedBandY = bandY;
        cachedBandH = bandH;
        [bandLock unlock];
    }
    CGImageRef topCG = screen.origin.y > 0.5
        ? CGImageCreateWithImageInRect(overlay.CGImage,
              CGRectMake(0, 0, shellW, screen.origin.y)) : NULL;
    CGImageRef bandCG = CGImageCreateWithImageInRect(overlay.CGImage,
        CGRectMake(0, bandY, shellW, bandH));
    CGFloat bottomSrcY = screen.origin.y + screen.size.height;
    CGImageRef bottomCG = shellH - bottomSrcY > 0.5
        ? CGImageCreateWithImageInRect(overlay.CGImage,
              CGRectMake(0, bottomSrcY, shellW, shellH - bottomSrcY))
        : NULL;
    if (!bandCG) {
        if (topCG) CGImageRelease(topCG);
        if (bottomCG) CGImageRelease(bottomCG);
        return nil;
    }
    UIImage *topImg = topCG ? [UIImage imageWithCGImage:topCG] : nil;
    UIImage *bandImg = [UIImage imageWithCGImage:bandCG];
    UIImage *bottomImg = bottomCG ? [UIImage imageWithCGImage:bottomCG] : nil;
    if (topCG) CGImageRelease(topCG);
    CGImageRelease(bandCG);
    if (bottomCG) CGImageRelease(bottomCG);

    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = NO; // 壳外透明保持透明
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(outW, outH) format:fmt];
    CGRect contentRect = CGRectMake(screen.origin.x * k, topH,
                                    screen.size.width * k, contentH);
    UIImage *out = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGContextSetInterpolationQuality(cg, kCGInterpolationHigh);
        // 内容分横带绘制（裁剪带内画整图）， bound 中间栅格内存；
        // 四角靠壳 PNG 遮盖，不做圆角裁切。
        const CGFloat sliceH = 2048.0;
        CGContextSaveGState(cg);
        for (CGFloat y = contentRect.origin.y;
             y < CGRectGetMaxY(contentRect); y += sliceH) {
            CGContextSaveGState(cg);
            CGContextClipToRect(cg, CGRectMake(contentRect.origin.x, y,
                contentRect.size.width,
                MIN(sliceH, CGRectGetMaxY(contentRect) - y)));
            [shot drawInRect:contentRect];
            CGContextRestoreGState(cg);
        }
        CGContextRestoreGState(cg);
        // 壳三段叠上：顶/底原样，中段安静带平铺（末带裁剪不压扁）。
        if (topImg) [topImg drawInRect:CGRectMake(0, 0, outW, topH)];
        CGFloat bandOutH = bandH * k;
        for (CGFloat y = topH; y < bottomY; y += bandOutH) {
            CGContextSaveGState(cg);
            CGContextClipToRect(cg,
                CGRectMake(0, y, outW, MIN(bandOutH, bottomY - y)));
            [bandImg drawInRect:CGRectMake(0, y, outW, bandOutH)];
            CGContextRestoreGState(cg);
        }
        if (bottomImg && bottomH > 0)
            [bottomImg drawInRect:CGRectMake(0, bottomY, outW, bottomH)];
    }];
    if (!out.CGImage) return nil;
    if (maxWidth > 0) return out; // 预览小图不刷日志
    NSLog(@"[ScreenshotTools] long frame ok shot=%.0fx%.0f shell=%.0fx%.0f "
          @"screen=%@ bandY=%.0f bandH=%.0f out=%.0fx%.0f",
          shotW, shotH, shellW, shellH, NSStringFromCGRect(screen),
          bandY, bandH, outW, outH);
    return out;
}

UIImage *STCompositeLong(UIImage *shot, UIImage *overlay, STQuad q) {
    return STCompositeLongInternal(shot, overlay, q, 0);
}
UIImage *STCompositeLongPreview(UIImage *shot, UIImage *overlay,
                                STQuad q, CGFloat maxWidth) {
    return STCompositeLongInternal(shot, overlay, q,
                                   maxWidth > 0 ? maxWidth : 570.0);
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
            if ([shell respondsToSelector:@selector(prepareForDisplay)])
                shell = [shell performSelector:@selector(prepareForDisplay)] ?: shell;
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
UIImage *STApplyBuiltinDeviceFrameLong(UIImage *image) {
    if (!image.CGImage) return nil;
    UIImage *shell = nil;
    STQuad quad;
    if (!STBuiltinFrameShell(&shell, &quad)) return nil;
    return STCompositeLong(image, shell, quad);
}
