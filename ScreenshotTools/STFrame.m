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
#import <sys/mman.h>
#import <fcntl.h>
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
// 区域套壳选定素材发布文件：与全屏 active.stf 同目录同格式，
// 只是换文件名，两套选择互不覆盖。
static NSString *STActiveRegionPath(void) {
    return [STActivePath().stringByDeletingLastPathComponent
        stringByAppendingPathComponent:@"active-region.stf"];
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


// ------------------------------------------------ 落盘解码缓存
// 内存 LRU 跨不了进程：导入在设置进程解码，套壳在 SpringBoard
// 用，重启/重装后内存缓存全空、第一次套壳还得现解 PNG。故解码
// 结果落盘一份原始 BGRA（预乘，与 prepareForDisplay 同格式）：
// 导入/选定时写（导入即选定，走 STSetSelectedFrame），安装后
// 桌面启动/打开套壳素材页时扫一遍、没解码的补齐
// （STPrewarmAllFrameDecodedCaches）。套壳时 mmap 直接用，
// 不解 PNG、不整图拷贝，页缓存由系统管。文件名 =
// uuid + PNG 内容哈希：素材换图必换名，旧缓存不会串话；
// 孤儿文件在补齐扫描时清掉。失败一律回退现解 PNG，不阻断套壳。
typedef struct {
    uint32_t magic;    // 'STDC'
    uint32_t width;
    uint32_t height;
    uint32_t rowBytes;
    uint64_t reserved;
} STDecodedCacheHeader;
#define ST_DECODED_CACHE_MAGIC 0x53544443u

static NSString *STDecodedCacheFolder(void) {
    // 统一落素材根 缓存/套壳解码（旧位置共享支持目录
    // decoded-frames 由 postinst/预热扫描一次性迁走并清掉）。
    NSString *folder = STFrameDecodedCacheFolder();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:folder]) {
        [fm createDirectoryAtPath:folder withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755} error:nil];
    }
    return folder;
}
static NSString *STDecodedCachePath(NSString *uuid, NSData *png) {
    if (!uuid.length || !png.length) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(png.bytes, (CC_LONG)png.length, digest);
    NSMutableString *hash = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 8; i++) [hash appendFormat:@"%02x", digest[i]];
    return [STDecodedCacheFolder() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.rgba", uuid, hash]];
}
// 同步写（调用方保证不在主线程/套壳热路径）：已存在直接跳过。
static void STWriteDecodedCacheSync(NSString *uuid, NSData *png,
                                    UIImage *shell) {
    NSString *path = STDecodedCachePath(uuid, png);
    CGImageRef cg = shell.CGImage;
    if (!path || !cg) return;
    if ([NSFileManager.defaultManager fileExistsAtPath:path]) return;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (!w || !h || w > 8192 || h > 8192) return;
    size_t rowBytes = w * 4;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, rowBytes, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
        (CGBitmapInfo)kCGBitmapByteOrder32Little);
    if (space) CGColorSpaceRelease(space);
    if (!ctx) return;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    NSMutableData *data = [NSMutableData dataWithLength:
        sizeof(STDecodedCacheHeader) + rowBytes * h];
    STDecodedCacheHeader *header = data.mutableBytes;
    header->magic = ST_DECODED_CACHE_MAGIC;
    header->width = (uint32_t)w;
    header->height = (uint32_t)h;
    header->rowBytes = (uint32_t)rowBytes;
    memcpy((uint8_t *)data.mutableBytes + sizeof(STDecodedCacheHeader),
           CGBitmapContextGetData(ctx), rowBytes * h);
    CGContextRelease(ctx);
    NSString *tmp = [path stringByAppendingFormat:@".tmp-%d", getpid()];
    if ([data writeToFile:tmp atomically:NO]) {
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm removeItemAtPath:path error:nil];
        if ([fm moveItemAtPath:tmp toPath:path error:nil])
            [fm setAttributes:@{NSFilePosixPermissions: @0644}
                 ofItemAtPath:path error:nil];
        else
            [fm removeItemAtPath:tmp error:nil];
    }
}
// 异步写：导入/选定/首次套壳都不等落盘；同路径进行中去重。
static void STWriteDecodedCache(NSString *uuid, NSData *png, UIImage *shell) {
    NSString *path = STDecodedCachePath(uuid, png);
    if (!path || !shell) return;
    if ([NSFileManager.defaultManager fileExistsAtPath:path]) return;
    static NSMutableSet<NSString *> *inFlight;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inFlight = [NSMutableSet set]; });
    @synchronized (inFlight) {
        if ([inFlight containsObject:path]) return;
        [inFlight addObject:path];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            STWriteDecodedCacheSync(uuid, png, shell);
            @synchronized (inFlight) { [inFlight removeObject:path]; }
        }
    });
}
typedef struct { void *base; size_t length; } STDecodedMapping;
static void STDecodedMappingRelease(void *info, const void *data, size_t size) {
    (void)data; (void)size;
    STDecodedMapping *mapping = info;
    if (mapping) {
        munmap(mapping->base, mapping->length);
        free(mapping);
    }
}
// mmap 读缓存：校验头与文件大小，任何不一致返回 nil 回退现解。
static UIImage *STLoadDecodedCache(NSString *uuid, NSData *png) {
    NSString *path = STDecodedCachePath(uuid, png);
    if (!path) return nil;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return nil;
    struct stat st;
    STDecodedCacheHeader header;
    BOOL ok = !fstat(fd, &st) &&
        st.st_size > (off_t)sizeof(header) &&
        pread(fd, &header, sizeof(header), 0) == (ssize_t)sizeof(header) &&
        header.magic == ST_DECODED_CACHE_MAGIC &&
        header.width && header.height &&
        header.width <= 8192 && header.height <= 8192 &&
        header.rowBytes == header.width * 4 &&
        st.st_size == (off_t)(sizeof(header) +
                              (size_t)header.rowBytes * header.height);
    if (!ok) { close(fd); return nil; }
    size_t length = (size_t)st.st_size;
    void *base = mmap(NULL, length, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (base == MAP_FAILED) return nil;
    STDecodedMapping *mapping = malloc(sizeof(*mapping));
    if (!mapping) { munmap(base, length); return nil; }
    mapping->base = base;
    mapping->length = length;
    CGDataProviderRef provider = CGDataProviderCreateWithData(mapping,
        (uint8_t *)base + sizeof(header), length - sizeof(header),
        STDecodedMappingRelease);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef cg = provider ? CGImageCreate(header.width, header.height,
        8, 32, header.rowBytes, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
        (CGBitmapInfo)kCGBitmapByteOrder32Little,
        provider, NULL, false, kCGRenderingIntentDefault) : NULL;
    if (space) CGColorSpaceRelease(space);
    if (provider) CGDataProviderRelease(provider);
    if (!cg) return nil;
    UIImage *shell = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return shell;
}

@interface STActiveFrame ()
+ (instancetype)openAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)loadShell:(UIImage **)outShell quad:(STQuad *)outQuad
           reason:(NSString **)outReason;
@end

@implementation STActiveFrame {
    int _fd;
    STFrameHeader _header;
    STFrameCacheKey _key;
    BOOL _keyValid;
    NSString *_path; // 本实例打开的是哪份发布文件（全屏/区域），缓存键与重读都认它
}
- (instancetype)init {
    if ((self=[super init])) _fd=-1;
    return self;
}
+ (instancetype)openAtPath:(NSString *)path error:(NSError **)error {
    STActiveFrame *selection=[self new];
    selection->_path=[path copy];
    selection->_fd=STOpenFrame(path.fileSystemRepresentation,&selection->_header);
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
+ (instancetype)openWithError:(NSError **)error {
    return [self openAtPath:STActivePath() error:error];
}
+ (instancetype)openRegionWithError:(NSError **)error {
    NSError *regionError=nil;
    STActiveFrame *selection=[self openAtPath:STActiveRegionPath()
                                        error:&regionError];
    if (selection) return selection;
    // 区域素材从未选过（文件不存在）：回退全屏选定，老用户
    // 选区套壳行为不变；文件在但损坏不回退，错误照报不掩盖。
    if (regionError.code==ENOENT)
        return [self openWithError:error];
    if (error) *error=regionError;
    return nil;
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
    NSString *path=_path.length?_path:STActivePath();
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
            // 先用落盘解码缓存（mmap，不解 PNG）；没有才现解，
            // 解完异步落盘，下次（含重启/重装后）直接命中。
            NSString *uuid=[NSString stringWithUTF8String:_header.uuid];
            shell=STLoadDecodedCache(uuid,png);
            if (!shell) {
                shell=STReadPNG(png,0);
                if (shell) STWriteDecodedCache(uuid,png,shell);
            }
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
    STScrollshotLayout layout;
    UIImage *out=STScrollshotLayoutForIdentifier(self.identifier,
            CGSizeMake(CGImageGetWidth(shell.CGImage),
                       CGImageGetHeight(shell.CGImage)), &layout)
        ? STCompositeScrollshot(shot,shell,quad,region,layout)
        : (region ? STCompositeRegion(shot,shell,quad)
                  : STComposite(shot,shell,quad));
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
    STScrollshotLayout layout;
    UIImage *out=STScrollshotLayoutForIdentifier(self.identifier,
            CGSizeMake(CGImageGetWidth(shell.CGImage),
                       CGImageGetHeight(shell.CGImage)), &layout)
        ? STCompositeLongScrollshot(shot,shell,quad,layout)
        : STCompositeLong(shot,shell,quad);
    if (!out) NSLog(@"[ScreenshotTools] long frame composite failed shot=%.0fx%.0f shell=%.0fx%.0f",
                    shot.size.width,shot.size.height,shell.size.width,shell.size.height);
    return out;
}
- (BOOL)readOverlayImage:(UIImage **)outImage quad:(STQuad *)outQuad {
    if (self.kind==STFrameBuiltin) return STBuiltinFrameShell(outImage,outQuad);
    if (self.kind!=STFrameCustom) return NO;
    STActiveFrame *fresh=[STActiveFrame openAtPath:(_path.length?_path:STActivePath()) error:NULL];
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

// ------------------------------------------------ 滚动长截图素材兼容
// manifest.json 结构（长截图素材包）：键=平铺 PNG 文件名，值含
// model/color/family/size[宽,高]/screen[x0,y0,x1,y1]（壳像素坐标），
// 缩略图在 thumbs/<同名 PNG>。只认统一目录一份，不扫旧候选目录
// （旧目录是长截图插件自己的兜底，截图工具不掺和）。
static BOOL STScrollshotNumberArray(id value, NSUInteger count) {
    if (![value isKindOfClass:NSArray.class] ||
        ((NSArray *)value).count != count) return NO;
    for (id n in (NSArray *)value)
        if (![n isKindOfClass:NSNumber.class]) return NO;
    return YES;
}
NSArray<NSDictionary *> *STScrollshotFrameItems(void) {
    NSString *root = STScrollshotMockupFolder();
    NSData *data = [NSData dataWithContentsOfFile:
        [root stringByAppendingPathComponent:@"manifest.json"]];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data
        options:0 error:nil] : nil;
    if (![json isKindOfClass:NSDictionary.class]) return @[];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
    // 文件名排序遍历：同名去重时留哪套结果确定，不随字典序漂移。
    NSArray<NSString *> *files = [[(NSDictionary *)json allKeys]
        sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    for (NSString *file in files) {
        // 只认平铺 PNG：带路径分隔/隐藏文件/非 png 一律剔除，
        // 防 manifest 写出目录外路径。
        if (![file isKindOfClass:NSString.class] || !file.length ||
            [file hasPrefix:@"."] || [file containsString:@"/"] ||
            ![file.pathExtension.lowercaseString isEqualToString:@"png"])
            continue;
        id value = [(NSDictionary *)json objectForKey:file];
        if (![value isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *entry = value;
        if (!STScrollshotNumberArray(entry[@"size"], 2) ||
            !STScrollshotNumberArray(entry[@"screen"], 4)) continue;
        double w = [((NSArray *)entry[@"size"])[0] doubleValue];
        double h = [((NSArray *)entry[@"size"])[1] doubleValue];
        double x0 = [((NSArray *)entry[@"screen"])[0] doubleValue];
        double y0 = [((NSArray *)entry[@"screen"])[1] doubleValue];
        double x1 = [((NSArray *)entry[@"screen"])[2] doubleValue];
        double y1 = [((NSArray *)entry[@"screen"])[3] doubleValue];
        if (w < 16 || h < 16 || w > 8192 || h > 8192 ||
            x0 < 0 || y0 < 0 || x1 > w || y1 > h ||
            x1 - x0 < 16 || y1 - y0 < 16) continue;
        NSString *pngPath = [root stringByAppendingPathComponent:file];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:pngPath isDirectory:&isDir] || isDir)
            continue;
        NSString *model = [entry[@"model"] isKindOfClass:NSString.class]
            ? entry[@"model"] : @"";
        NSString *color = [entry[@"color"] isKindOfClass:NSString.class]
            ? entry[@"color"] : @"";
        NSString *name = model.length
            ? (color.length ? [NSString stringWithFormat:@"%@ · %@", model, color]
                            : model)
            : file.stringByDeletingPathExtension;
        if ([seenNames containsObject:name]) continue; // 同名去重
        [seenNames addObject:name];
        NSString *family = [entry[@"family"] isKindOfClass:NSString.class]
            ? entry[@"family"] : @"";
        NSMutableDictionary *item = [@{
            @"id": STFrameIdentifierForFolderName(
                [@"scrollshot:" stringByAppendingString:file]),
            @"name": name, @"model": model, @"color": color,
            @"family": family, @"file": file, @"pngPath": pngPath,
            @"thumbPath": [[root stringByAppendingPathComponent:@"thumbs"]
                stringByAppendingPathComponent:file],
            @"size": entry[@"size"], @"screen": entry[@"screen"],
        } mutableCopy];
        // 延伸布局字段（长截图插件同口径）：缺失/非数字不带，
        // 合成时按 screen 上下边兜底，不剔除素材。
        for (NSString *key in @[@"stripY", @"topCut", @"bottomCut"])
            if ([entry[key] isKindOfClass:NSNumber.class])
                item[key] = entry[key];
        [items addObject:item];
    }
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                    NSDictionary *b) {
        NSInteger fa = [a[@"family"] isEqualToString:@"iPhone"] ? 0
            : ([a[@"family"] isEqualToString:@"iPad"] ? 1 : 2);
        NSInteger fb = [b[@"family"] isEqualToString:@"iPhone"] ? 0
            : ([b[@"family"] isEqualToString:@"iPad"] ? 1 : 2);
        if (fa != fb) return fa < fb ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult r = [a[@"model"] compare:b[@"model"]
            options:NSNumericSearch];
        if (r != NSOrderedSame) return r;
        r = [a[@"color"] compare:b[@"color"]];
        if (r != NSOrderedSame) return r;
        return [a[@"file"] compare:b[@"file"]];
    }];
    return items;
}
UIImage *STScrollshotFrameThumbnail(NSDictionary *item) {
    NSString *file = item[@"file"];
    if (!file.length) return nil;
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 220;
    });
    // 缓存键带源文件大小+修改时间：Filza 里删掉再放同名新素材
    // 不能命中旧缩略图；源文件已被删时不拿缓存冒充素材还在。
    NSString *thumbPath = item[@"thumbPath"];
    NSString *sourcePath = thumbPath.length &&
        [NSFileManager.defaultManager fileExistsAtPath:thumbPath]
        ? thumbPath : item[@"pngPath"];
    NSDictionary *attrs = sourcePath.length
        ? [NSFileManager.defaultManager
              attributesOfItemAtPath:sourcePath error:nil] : nil;
    if (!attrs) return nil;
    NSString *key = [NSString stringWithFormat:@"%@|%llu|%.0f", file,
        attrs.fileSize,
        attrs.fileModificationDate.timeIntervalSince1970];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;
    UIImage *img = thumbPath.length
        ? [UIImage imageWithContentsOfFile:thumbPath] : nil;
    if (!img) {
        NSString *pngPath = item[@"pngPath"];
        CGImageSourceRef src = pngPath.length ? CGImageSourceCreateWithURL(
            (__bridge CFURLRef)[NSURL fileURLWithPath:pngPath], NULL) : NULL;
        if (src) {
            NSDictionary *opts = @{
                (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @240,
            };
            CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(
                src, 0, (__bridge CFDictionaryRef)opts);
            if (thumb) {
                img = [UIImage imageWithCGImage:thumb];
                CGImageRelease(thumb);
            }
            CFRelease(src);
        }
    }
    if (img) [cache setObject:img forKey:key];
    return img;
}
// 按 id 找长截图素材并读出 PNG + 合成 CFG（screen 矩形即 quad 四角）。
// manifest size 与 PNG 实际像素不一致时 screen 按比例换算，
// 不让过期 manifest 把屏幕区贴偏。
static BOOL STReadScrollshotFrame(NSString *uuid, NSData **outPNG,
                                  NSData **outCFG) {
    NSDictionary *found = nil;
    for (NSDictionary *item in STScrollshotFrameItems())
        if ([item[@"id"] isEqualToString:uuid]) { found = item; break; }
    if (!found) return NO;
    NSData *png = STReadFile([NSURL fileURLWithPath:found[@"pngPath"]],
                             ST_PNG_LIMIT);
    UIImage *shell = png.length ? STReadPNG(png, 0) : nil;
    if (!shell) return NO;
    double mw = [((NSArray *)found[@"size"])[0] doubleValue];
    double mh = [((NSArray *)found[@"size"])[1] doubleValue];
    double sx = shell.size.width / mw, sy = shell.size.height / mh;
    double x0 = [((NSArray *)found[@"screen"])[0] doubleValue] * sx;
    double y0 = [((NSArray *)found[@"screen"])[1] doubleValue] * sy;
    double x1 = [((NSArray *)found[@"screen"])[2] doubleValue] * sx;
    double y1 = [((NSArray *)found[@"screen"])[3] doubleValue] * sy;
    NSString *cfgText = [NSString stringWithFormat:
        @"tl=%.12g,%.12g\ntr=%.12g,%.12g\nbr=%.12g,%.12g\nbl=%.12g,%.12g\n",
        x0, y0, x1, y0, x1, y1, x0, y1];
    NSData *cfg = [cfgText dataUsingEncoding:NSUTF8StringEncoding];
    STQuad quad;
    if (!STDecodeConfig(cfg, shell.size.width, shell.size.height,
                        &quad, NULL, NULL)) return NO;
    if (outPNG) *outPNG = png;
    if (outCFG) *outCFG = cfg;
    return YES;
}

// 按 id 查长截图素材延伸布局，manifest 坐标按壳图实际像素缩放；
// 校验/兜底与长截图插件一致：topCut 越界取屏幕区上边，bottomCut
// 越界取下边，stripY 不在 [topCut, bottomCut-12] 取中段。非长截图
// 素材（自有 cfg/内置）返回 NO，调用方走原合成不动。
BOOL STScrollshotLayoutForIdentifier(NSString *identifier, CGSize shellSize,
                                     STScrollshotLayout *outLayout) {
    if (outLayout) *outLayout = (STScrollshotLayout){0};
    if (!identifier.length || shellSize.width <= 0 || shellSize.height <= 0)
        return NO;
    NSDictionary *found = nil;
    for (NSDictionary *item in STScrollshotFrameItems())
        if ([item[@"id"] isEqualToString:identifier]) { found = item; break; }
    if (!found) return NO;
    double mw = [((NSArray *)found[@"size"])[0] doubleValue];
    double mh = [((NSArray *)found[@"size"])[1] doubleValue];
    if (mw <= 0 || mh <= 0) return NO;
    double sx = shellSize.width / mw, sy = shellSize.height / mh;
    double y0 = [((NSArray *)found[@"screen"])[1] doubleValue];
    double y1 = [((NSArray *)found[@"screen"])[3] doubleValue];
    double topCut = [found[@"topCut"] isKindOfClass:NSNumber.class]
        ? [found[@"topCut"] doubleValue] : y0;
    double bottomCut = [found[@"bottomCut"] isKindOfClass:NSNumber.class]
        ? [found[@"bottomCut"] doubleValue] : y1;
    if (topCut < y0 || topCut > y1) topCut = y0;
    if (bottomCut < topCut || bottomCut > y1) bottomCut = y1;
    double stripY = [found[@"stripY"] isKindOfClass:NSNumber.class]
        ? [found[@"stripY"] doubleValue] : (topCut + bottomCut) / 2.0;
    if (stripY < topCut || stripY + 12 > bottomCut)
        stripY = MAX(topCut, (topCut + bottomCut) / 2.0 - 6);
    double stripH = MIN(12.0, bottomCut - stripY);
    if (stripH < 2) stripH = 2;
    if (outLayout) {
        outLayout->valid = YES;
        outLayout->stripY = (CGFloat)(stripY * sy);
        outLayout->stripH = (CGFloat)(stripH * sy);
        outLayout->topCut = (CGFloat)(topCut * sy);
        outLayout->bottomCut = (CGFloat)(bottomCut * sy);
    }
    (void)sx;
    return YES;
}

NSString *STSelectedFrame(void) {
    return [STActiveFrame openWithError:NULL].identifier;
}
// 区域选定只读区域发布文件本身：从未选过返回 nil（设置页据此
// 显示「跟随全屏套壳素材」），不拿回退后的全屏素材冒充已选。
NSString *STSelectedRegionFrame(void) {
    return [STActiveFrame openAtPath:STActiveRegionPath()
                                error:NULL].identifier;
}
static BOOL STSelectError(NSError **error, NSInteger code, NSString *text) {
    if (error) *error=[NSError errorWithDomain:@"ScreenshotTools.Frame" code:code userInfo:@{NSLocalizedDescriptionKey:text}];
    return NO;
}
static BOOL STSetSelectedFrameAtPath(NSString *identifier, NSString *path, NSError **error) {
    BOOL builtin=[identifier isEqualToString:ST_BUILTIN_ID];
    NSData *png=nil, *cfg=nil;
    NSString *uuid=nil;
    UIImage *shell=nil;
    STQuad quad;
    if (!builtin) {
        uuid=identifier?[[NSUUID alloc] initWithUUIDString:identifier].UUIDString:nil;
        if (!uuid) return STSelectError(error,1,@"请选择一套有效素材。");
        NSURL *folder=STFrameFolder(uuid);
        // 自有素材文件夹优先；找不到再按长截图素材 id 解析
        // （manifest 平铺 PNG + screen 合成 CFG），发布口径一致。
        if ((!folder || !STReadFrameFolder(folder,&png,&cfg)) &&
            !STReadScrollshotFrame(uuid,&png,&cfg))
            return STSelectError(error,2,@"这套素材文件夹里缺少 PNG 或 CFG，未切换。");
        shell=STReadPNG(png,0);
        if (!shell || !STDecodeConfig(cfg,shell.size.width,shell.size.height,&quad,NULL,NULL))
            return STSelectError(error,2,@"这套 PNG 或 CFG 不完整或不匹配，未切换。请重新导入。");
    }
    if (STPublishFrame(path.fileSystemRepresentation,uuid.UTF8String,png.bytes,png.length,cfg.bytes,cfg.length)) {
        int code=errno;
        NSString *msg=code==ENOSPC?@"剩余空间不足，未切换套壳。":
            [NSString stringWithFormat:@"无法写入套壳共享目录（%d），未切换。请确认已安装对应版本并重载桌面。",code];
        return STSelectError(error,code,msg);
    }
    if (![[STActiveFrame openAtPath:path error:NULL].identifier isEqualToString:identifier])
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
        if (!stat(path.fileSystemRepresentation,&st) &&
            STFrameKeyFromStat(&st,&header,&key)) {
            [STFrameCacheLock() lock];
            STFrameCacheStore(path,&key,shell,quad);
            [STFrameCacheLock() unlock];
        }
        // 导入/选定即解码落盘：SpringBoard 套壳时 mmap 命中，
        // 不用等第一次套壳现解（导入走 storePNG->choose->此处）。
        STWriteDecodedCache(uuid,png,shell);
    }
    return YES;
}

BOOL STSetSelectedFrame(NSString *identifier, NSError **error) {
    return STSetSelectedFrameAtPath(identifier, STActivePath(), error);
}
BOOL STSetSelectedRegionFrame(NSString *identifier, NSError **error) {
    return STSetSelectedFrameAtPath(identifier, STActiveRegionPath(), error);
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

// ------------------------------------------------ 透明通道蒙版开口
// 壳图屏幕开口是透明的，机身轮廓外也是透明的，单看 alpha 分不清；
// 从屏幕区中心在 quad 包围矩形内做连通域填充，填到的才是真开口
// （刘海/灵动岛 alpha 与边框同级，自然排除）。
// 阈值不能写死 128：长截图素材有半透明壳——开口盖半透玻璃时
// 开口 alpha 可 >=128，写死阈值整张蒙版放弃、原图方角漏在壳外；
// 边框半透 alpha<128 时连通域又会穿过边框漏到四角、把角当开口
// 不擦。改按壳图实际 alpha 自适应：中心区中位 alpha=开口级 Ac，
// quad 外四边射线最大值中位=边框级 Ab，阈值取两者中点（普通壳
// Ac=0/Ab=255 时即旧 128，行为不变）。
// 另加壳外连通域兜底：从图边对 alpha<壳外阈值填充，填到的是机身
// 轮廓外（四角漏出的原图方角就在这里），开口判不出时也照擦四角。
// 擦除蒙版 alpha：开口内 = max(0, 壳alpha-Ac)（玻璃开口不挖内容、
// 抗锯齿边缘半透保留）；壳外/开口外透明区 = 255-壳alpha（壳盖不住
// 的原图擦掉，轮廓抗锯齿边缘平滑过渡）；边框/岛（alpha>=阈值）
// = 0 不擦（壳图盖上即可，长图顶段盖不到岛时也不挖透明洞）。
// 合成时原图先方框满屏贴 quad，再 destination-out 擦开口外，
// 最后壳图盖上——方壳满屏、圆壳跟壳，不猜圆角半径。长截图素材
// 的 screen 矩形与自有 cfg quad 同走此路。开口与壳外都判不出
// （全不透明方壳等）才返回 nil，调用方回退原合成不擦。
static int STAlphaMedian(const uint8_t *buf, size_t W,
                         int rx0, int ry0, int rx1, int ry1, int step) {
    size_t hist[256] = {0};
    size_t total = 0;
    for (int y = ry0; y < ry1; y += step)
        for (int x = rx0; x < rx1; x += step) {
            hist[buf[((size_t)y * W + (size_t)x) * 4 + 3]]++;
            total++;
        }
    if (!total) return 0;
    size_t acc = 0;
    for (int a = 0; a < 256; a++) {
        acc += hist[a];
        if (acc * 2 >= total) return a;
    }
    return 255;
}
static CGImageRef STCreateEraseMask(CGImageRef frame, int x0, int y0,
                                    int x1, int y1) {
    size_t W = CGImageGetWidth(frame), H = CGImageGetHeight(frame);
    if (!W || !H || W * H > 20000000 || x1 <= x0 || y1 <= y0 ||
        x0 < 0 || y0 < 0 || x1 > (int)W || y1 > (int)H) return NULL;
    size_t screenArea = (size_t)(x1 - x0) * (size_t)(y1 - y0);
    uint8_t *buf = calloc(W * H * 4, 1);
    uint8_t *visited = calloc(W * H, 1);   // 开口连通域
    uint8_t *exterior = calloc(W * H, 1);  // 壳外连通域
    uint32_t *stack = malloc(W * H * sizeof(uint32_t));
    if (!buf || !visited || !exterior || !stack) {
        free(buf); free(visited); free(exterior); free(stack);
        return NULL;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, W, H, 8, W * 4, cs,
                                             kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(buf); free(visited); free(exterior); free(stack);
        return NULL;
    }
    // bitmap buffer 首行 = 壳图顶行（与长截图插件实测同一约定）。
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)W, (CGFloat)H), frame);
    CGContextRelease(ctx);
    // 开口级 Ac：quad 中心 1/5 区域 alpha 中位（避开岛/刘海）。
    int qw = x1 - x0, qh = y1 - y0;
    int ac = STAlphaMedian(buf, W,
        x0 + qw * 2 / 5, y0 + qh * 2 / 5,
        x0 + qw * 3 / 5, y0 + qh * 3 / 5, 2);
    // 边框级 Ab：quad 四边外 1/4、1/2、3/4 处向外射线的 alpha
    // 最大值，取 12 条射线中位（侧键/阴影不带偏）。quad 贴图边
    // 无外侧像素的射线跳过；全跳过按不透明边框计。
    int rayMax[12], rayCount = 0;
    const double frac[3] = {0.25, 0.5, 0.75};
    for (int i = 0; i < 3; i++) {
        int px = x0 + (int)(qw * frac[i]);
        int py = y0 + (int)(qh * frac[i]);
        int m;
        if (y0 > 0) { // 上边框
            m = 0;
            for (int y = y0 - 1; y >= 0; y--)
                m = MAX(m, buf[((size_t)y * W + (size_t)px) * 4 + 3]);
            rayMax[rayCount++] = m;
        }
        if (y1 < (int)H) { // 下边框
            m = 0;
            for (int y = y1; y < (int)H; y++)
                m = MAX(m, buf[((size_t)y * W + (size_t)px) * 4 + 3]);
            rayMax[rayCount++] = m;
        }
        if (x0 > 0) { // 左边框
            m = 0;
            for (int x = x0 - 1; x >= 0; x--)
                m = MAX(m, buf[((size_t)py * W + (size_t)x) * 4 + 3]);
            rayMax[rayCount++] = m;
        }
        if (x1 < (int)W) { // 右边框
            m = 0;
            for (int x = x1; x < (int)W; x++)
                m = MAX(m, buf[((size_t)py * W + (size_t)x) * 4 + 3]);
            rayMax[rayCount++] = m;
        }
    }
    int ab = 255;
    if (rayCount) {
        for (int i = 0; i < rayCount; i++)
            for (int j = i + 1; j < rayCount; j++)
                if (rayMax[j] < rayMax[i]) {
                    int t = rayMax[i]; rayMax[i] = rayMax[j]; rayMax[j] = t;
                }
        ab = rayMax[rayCount / 2];
    }
    // 壳外级 Ae：四角小块 alpha 中位（取四角中最小者，壳贴角时
    // 另三角仍是壳外）。与 Ab 差太小则壳外判不出，不做壳外填充。
    int patch = (int)MIN(MIN(W, H) / 20, 16);
    if (patch < 2) patch = 2;
    int ae = 255;
    const int cornerX[4] = {0, (int)W - patch, 0, (int)W - patch};
    const int cornerY[4] = {0, 0, (int)H - patch, (int)H - patch};
    for (int i = 0; i < 4; i++)
        ae = MIN(ae, STAlphaMedian(buf, W, cornerX[i], cornerY[i],
                                   cornerX[i] + patch,
                                   cornerY[i] + patch, 1));
    BOOL openingKnown = ab - ac >= 24;
    int openThreshold = openingKnown ? ac + (ab - ac) / 2 : 256;
    BOOL exteriorKnown = ab - ae >= 24;
    int extThreshold = exteriorKnown ? ae + (ab - ae) / 2 : 0;
    // 开口连通域：种子在 quad 中央区找 alpha 最接近 Ac 的像素
    // （玻璃开口中心被反光/岛占时也不落进四角透明袋）。
    size_t count = 0;
    if (openingKnown) {
        int seedX = -1, seedY = -1, bestDiff = 256;
        for (int y = y0 + qh / 4; y < y0 + qh * 3 / 4; y += 2)
            for (int x = x0 + qw / 4; x < x0 + qw * 3 / 4; x += 2) {
                int a = buf[((size_t)y * W + (size_t)x) * 4 + 3];
                if (a >= openThreshold) continue;
                int diff = abs(a - ac);
                if (diff < bestDiff) {
                    bestDiff = diff; seedX = x; seedY = y;
                }
            }
        if (seedX >= 0) {
            size_t sp = 0;
            size_t seed = (size_t)seedY * W + (size_t)seedX;
            visited[seed] = 1;
            stack[sp++] = (uint32_t)seed;
            while (sp > 0) {
                size_t idx = stack[--sp];
                count++;
                long x = (long)(idx % W), y = (long)(idx / W);
                const long dx[4] = {1, -1, 0, 0}, dy[4] = {0, 0, 1, -1};
                for (int i = 0; i < 4; i++) {
                    long nx = x + dx[i], ny = y + dy[i];
                    // 只在 quad 包围矩形内填充；自适应阈值下半透
                    // 边框也挡得住，不穿边框漏到四角。
                    if (nx < x0 || nx >= x1 || ny < y0 || ny >= y1)
                        continue;
                    size_t n = (size_t)ny * W + (size_t)nx;
                    if (visited[n] ||
                        buf[n * 4 + 3] >= openThreshold) continue;
                    visited[n] = 1;
                    stack[sp++] = (uint32_t)n;
                }
            }
        }
    }
    BOOL openingOK = count >= screenArea / 5;
    // 壳外连通域：图边 alpha<壳外阈值的像素为种子全图填充，
    // 机身轮廓（alpha>=阈值）挡住；四角方角漏光区在此域内。
    size_t extCount = 0;
    if (exteriorKnown) {
        size_t sp = 0;
        for (size_t x = 0; x < W; x++) {
            size_t top = x, bottom = (H - 1) * W + x;
            if (buf[top * 4 + 3] < extThreshold && !exterior[top]) {
                exterior[top] = 1; stack[sp++] = (uint32_t)top;
            }
            if (buf[bottom * 4 + 3] < extThreshold && !exterior[bottom]) {
                exterior[bottom] = 1; stack[sp++] = (uint32_t)bottom;
            }
        }
        for (size_t y = 0; y < H; y++) {
            size_t left = y * W, right = y * W + (W - 1);
            if (buf[left * 4 + 3] < extThreshold && !exterior[left]) {
                exterior[left] = 1; stack[sp++] = (uint32_t)left;
            }
            if (buf[right * 4 + 3] < extThreshold && !exterior[right]) {
                exterior[right] = 1; stack[sp++] = (uint32_t)right;
            }
        }
        while (sp > 0) {
            size_t idx = stack[--sp];
            extCount++;
            long x = (long)(idx % W), y = (long)(idx / W);
            const long dx[4] = {1, -1, 0, 0}, dy[4] = {0, 0, 1, -1};
            for (int i = 0; i < 4; i++) {
                long nx = x + dx[i], ny = y + dy[i];
                if (nx < 0 || nx >= (long)W || ny < 0 || ny >= (long)H)
                    continue;
                size_t n = (size_t)ny * W + (size_t)nx;
                if (exterior[n] || buf[n * 4 + 3] >= extThreshold)
                    continue;
                exterior[n] = 1;
                stack[sp++] = (uint32_t)n;
            }
        }
    }
    free(stack);
    NSLog(@"[ScreenshotTools] erase mask ac=%d ab=%d ae=%d "
          @"openT=%d extT=%d opening=%zu/%zu exterior=%zu",
          ac, ab, ae, openThreshold, extThreshold,
          count, screenArea, extCount);
    if (!openingOK && !extCount) {
        free(buf); free(visited); free(exterior);
        return NULL;
    }
    for (size_t i = 0; i < W * H; i++) {
        uint8_t a = buf[i * 4 + 3];
        int erase;
        if (visited[i] && openingOK)
            // 开口内（含边缘抗锯齿过渡）原图保持满 alpha：旧版
            // 擦 a-ac，边缘列原图半透明、壳边也半透明，叠起来
            // 不满格，编辑器白底透出白边（Duo 接缝最明显）。
            erase = 0;
        else if (exterior[i])
            // 壳外原图全擦，只剩壳自身 alpha 轮廓；旧版擦 255-a
            // 留下 alpha=a 的原图与壳叠加，圆角外漏色边。
            erase = 255;
        else if (openingOK && a < openThreshold &&
                 (long)(i % W) >= x0 && (long)(i % W) < x1 &&
                 (long)(i / W) >= y0 && (long)(i / W) < y1)
            // quad 内开口外透明袋（圆角外）：壳盖不住，全擦原图。
            // 开口判不出时不走此路，防把玻璃开口内容整片挖掉。
            erase = 255;
        else
            erase = 0;
        buf[i * 4] = 0; buf[i * 4 + 1] = 0; buf[i * 4 + 2] = 0;
        buf[i * 4 + 3] = (uint8_t)MIN(255, erase);
    }
    free(visited);
    free(exterior);
    cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef outCtx = CGBitmapContextCreate(buf, W, H, 8, W * 4, cs,
                                                kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!outCtx) { free(buf); return NULL; }
    CGImageRef mask = CGBitmapContextCreateImage(outCtx);
    CGContextRelease(outCtx);
    free(buf);
    return mask;
}
// 蒙版内存缓存：键含壳图指针（LRU 素材缓存指针稳定）+ 尺寸 + quad，
// 换素材/旋转壳图指针变即重算；失败（无开口）也缓存空标记，
// 不每次合成重扫像素。预热时提前算，点套壳不等待连通域填充。
UIImage *STFrameEraseMask(UIImage *overlay, STQuad q) {
    if (!overlay.CGImage) return nil;
    CGFloat w = CGImageGetWidth(overlay.CGImage);
    CGFloat h = CGImageGetHeight(overlay.CGImage);
    double minX = q.p[0].x, maxX = q.p[0].x, minY = q.p[0].y, maxY = q.p[0].y;
    for (int i = 1; i < 4; i++) {
        minX = fmin(minX, q.p[i].x); maxX = fmax(maxX, q.p[i].x);
        minY = fmin(minY, q.p[i].y); maxY = fmax(maxY, q.p[i].y);
    }
    int x0 = MAX(0, (int)floor(minX)), y0 = MAX(0, (int)floor(minY));
    int x1 = MIN((int)w, (int)ceil(maxX)), y1 = MIN((int)h, (int)ceil(maxY));
    if (x1 - x0 < 16 || y1 - y0 < 16) return nil;
    static NSCache<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 4;
    });
    NSString *key = [NSString stringWithFormat:@"%p|%.0fx%.0f|%d,%d,%d,%d",
        overlay, w, h, x0, y0, x1, y1];
    id cached = [cache objectForKey:key];
    if (cached) return cached == NSNull.null ? nil : cached;
    CGImageRef maskCG = STCreateEraseMask(overlay.CGImage, x0, y0, x1, y1);
    UIImage *mask = maskCG
        ? [UIImage imageWithCGImage:maskCG scale:1
                        orientation:UIImageOrientationUp] : nil;
    if (maskCG) CGImageRelease(maskCG);
    [cache setObject:mask ?: NSNull.null forKey:key];
    return mask;
}

static UIImage *STCompositeInternal(UIImage *shot, UIImage *overlay, STQuad q,
                                    BOOL region, STScrollshotLayout layout);
static UIImage *STCompositeLongInternal(UIImage *shot, UIImage *overlay,
                                        STQuad q, CGFloat maxWidth,
                                        STScrollshotLayout layout);
// 长截图素材壳自适应判定（合成/编辑器几何/面纱壳图共用同一口径，
// 防三处阈值漂移）：全屏、屏幕区近矩形、延伸布局有效、横竖方向
// 一致（不一致走旋转壳旧路，延伸带坐标是原方向的不能套用）、
// 屏幕区与原图比例差 >12%。比例接近不自适应，原壳精确贴合不
// 动（普通手机壳套普通截图恒走原路）。
static BOOL STScrollshotShouldAdapt(CGFloat shotW, CGFloat shotH,
                                    CGFloat shellW, CGFloat shellH,
                                    STQuad q, STScrollshotLayout layout,
                                    CGRect *outScreen) {
    if (!layout.valid || shotW < 8 || shotH < 8 ||
        shellW < 16 || shellH < 16 || !STValidQuad(q, shellW, shellH))
        return NO;
    CGFloat tolX = MAX(4.0, shellW * 0.01), tolY = MAX(4.0, shellH * 0.01);
    if (fabs(q.p[0].x - q.p[3].x) > tolX ||
        fabs(q.p[1].x - q.p[2].x) > tolX ||
        fabs(q.p[0].y - q.p[1].y) > tolY ||
        fabs(q.p[3].y - q.p[2].y) > tolY)
        return NO; // 透视 quad 无延伸段可拉，退旧路
    CGRect screen = CGRectMake(MIN(q.p[0].x, q.p[3].x),
                               MIN(q.p[0].y, q.p[1].y),
                               fabs(q.p[1].x - q.p[0].x),
                               fabs(q.p[3].y - q.p[0].y));
    if (screen.size.width < shellW * 0.3 ||
        screen.size.height < shellH * 0.3)
        return NO;
    if (layout.topCut < screen.origin.y ||
        layout.bottomCut < layout.topCut ||
        layout.bottomCut > screen.origin.y + screen.size.height ||
        layout.stripY < layout.topCut ||
        layout.stripY + layout.stripH > layout.bottomCut + 1)
        return NO;
    double quadAspect = screen.size.width / screen.size.height;
    double shotAspect = shotW / shotH;
    if ((shotAspect > 1.15 && quadAspect < 0.87) ||
        (shotAspect < 0.87 && quadAspect > 1.15))
        return NO; // 横竖不一致：旋转壳旧路
    if (fabs(shotAspect - quadAspect) / quadAspect <= 0.12)
        return NO;
    if (outScreen) *outScreen = screen;
    return YES;
}
// 整屏截图套壳：cfg+png 原合成，整屏图精确贴合屏幕区，不做填充改造。
UIImage *STComposite(UIImage *shot, UIImage *overlay, STQuad q) {
    return STCompositeInternal(shot, overlay, q, NO, (STScrollshotLayout){0});
}
// 区域套壳：居中 aspect-fit，空白透明无背景。
UIImage *STCompositeRegion(UIImage *shot, UIImage *overlay, STQuad q) {
    return STCompositeInternal(shot, overlay, q, YES, (STScrollshotLayout){0});
}
UIImage *STCompositeScrollshot(UIImage *shot, UIImage *overlay, STQuad q,
                               BOOL region, STScrollshotLayout layout) {
    // 壳自适应原图（同长截图插件）：比例差大时不把内容 aspect-fit
    // 塞进宽屏幕区留大边、也不横向拉宽，而是顶/底段原样、直边带
    // 纵向拉伸/收缩让壳身比例跟原图走，内容按屏幕区宽贴满、高度
    // 完整，边框/侧键在顶底段不复制不变形。合成直接复用长图套壳
    // 同一实现（延伸带/蒙版三块/输出缩放口径全一致）；自适应合成
    // 失败（极端内存等）才退回旧 aspect-fit，不丢成品。
    if (!region && shot.CGImage && overlay.CGImage) {
        CGFloat shotW = CGImageGetWidth(shot.CGImage);
        CGFloat shotH = CGImageGetHeight(shot.CGImage);
        if (shot.imageOrientation == UIImageOrientationLeft ||
            shot.imageOrientation == UIImageOrientationRight ||
            shot.imageOrientation == UIImageOrientationLeftMirrored ||
            shot.imageOrientation == UIImageOrientationRightMirrored) {
            CGFloat t = shotW; shotW = shotH; shotH = t;
        }
        CGRect screen;
        if (STScrollshotShouldAdapt(shotW, shotH,
                CGImageGetWidth(overlay.CGImage),
                CGImageGetHeight(overlay.CGImage), q, layout, &screen)) {
            UIImage *adapted = STCompositeLongInternal(shot, overlay, q,
                                                       0, layout);
            if (adapted) {
                NSLog(@"[ScreenshotTools] scrollshot frame adapted "
                      @"shot=%.0fx%.0f screen=%.0fx%.0f out=%.0fx%.0f",
                      shotW, shotH, screen.size.width, screen.size.height,
                      (CGFloat)CGImageGetWidth(adapted.CGImage),
                      (CGFloat)CGImageGetHeight(adapted.CGImage));
                return adapted;
            }
            NSLog(@"[ScreenshotTools] scrollshot frame adapt failed, "
                  @"fall back to aspect-fit");
        }
    }
    return STCompositeInternal(shot, overlay, q, region, layout);
}
static UIImage *STCompositeInternal(UIImage *shot, UIImage *overlay, STQuad q,
                                    BOOL region, STScrollshotLayout layout) {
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
    // 长截图素材全屏比例差大时正常走壳自适应（STCompositeScrollshot
    // 先行拦截）；走到这里只剩自适应合成失败/横竖旋转/透视 quad 的
    // 兜底：aspect-fit 居中不拉宽、两侧透明。比例接近仍整屏精确
    // 贴合。普通 cfg 素材 layout 无效，行为不变。
    if (layout.valid && !region && qw>0 && qh>0 && shotW>0 && shotH>0) {
        double quadAspect=qw/qh, shotAspect=shotW/shotH;
        if (fabs(shotAspect-quadAspect)/quadAspect>0.12) {
            region=YES;
            NSLog(@"[ScreenshotTools] scrollshot frame aspect-fit "
                  @"shot=%.3f quad=%.3f", shotAspect, quadAspect);
        }
    }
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
    // 内容四角沿质心方向外扩 2 输出像素到边框底下：quad 边缘
    // 分数像素覆盖不满 + 壳内缘半透明会透白边；外扩部分被壳
    // 边框盖住、开口外被蒙版全擦，几何口径仍按原 quad。
    double cx=0, cy=0;
    for (int i=0;i<4;i++) { cx+=q.p[i].x/4.0; cy+=q.p[i].y/4.0; }
    double bleed=2.0/MAX(scale,0.01);
    // CFG is top-left based; Core Image has a bottom-left origin.
    for (int i=0; i<4; i++) {
        double dx=q.p[i].x-cx, dy=q.p[i].y-cy;
        double len=sqrt(dx*dx+dy*dy);
        double bx=len>0.01 ? dx/len*bleed : 0;
        double by=len>0.01 ? dy/len*bleed : 0;
        [warp setValue:[CIVector vectorWithX:(q.p[i].x+bx)*scale
                                           Y:(h-q.p[i].y-by)*scale]
                forKey:keys[i]];
    }
    CIImage *background=warp.outputImage;
    if (!background) return nil;
    CGFloat outW=ceil(w*scale), outH=ceil(h*scale);
    CGRect canvas=CGRectMake(0,0,outW,outH);
    // 透明通道蒙版开口：壳图有透明开口时原图方框满屏后擦掉开口外
    // （圆角外不露原图、方壳满屏）；无开口回退原合成。带 blendMode
    // 绘制擦除，普通 drawInRect 忽略混合模式会把蒙版涂黑。
    UIImage *mask=STFrameEraseMask(overlay,q);
    if (mask) {
        CGImageRef bgCG=[context createCGImage:
            [background imageByCroppingToRect:canvas] fromRect:canvas];
        if (bgCG) {
            UIImage *bg=[UIImage imageWithCGImage:bgCG];
            CGImageRelease(bgCG);
            UIGraphicsImageRendererFormat *fmt=
                [UIGraphicsImageRendererFormat defaultFormat];
            fmt.scale=1; fmt.opaque=NO;
            fmt.preferredRange=UIGraphicsImageRendererFormatRangeStandard;
            UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc]
                initWithSize:CGSizeMake(outW,outH) format:fmt];
            UIImage *output=[renderer imageWithActions:
                ^(UIGraphicsImageRendererContext *ctx) {
                (void)ctx;
                [bg drawInRect:canvas];
                [mask drawInRect:canvas
                       blendMode:kCGBlendModeDestinationOut alpha:1.0];
                [overlay drawInRect:canvas];
            }];
            if (output.CGImage) return output;
        }
    }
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
                                        STQuad q, CGFloat maxWidth,
                                        STScrollshotLayout layout) {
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
    // 长截图素材按 manifest 延伸布局（与长截图插件同口径）：顶段
    // 0..topCut、stripY 起 12px 直边带纵向拉伸、底段 bottomCut..壳底；
    // 无布局（普通 cfg）走原安静带平铺，顶/底按屏幕区上下边切。
    BOOL useLayout = layout.valid &&
        layout.topCut >= screen.origin.y &&
        layout.bottomCut >= layout.topCut &&
        layout.bottomCut <= screen.origin.y + screen.size.height &&
        layout.stripY >= layout.topCut &&
        layout.stripY + layout.stripH <= layout.bottomCut + 1;
    CGFloat topCut = useLayout ? layout.topCut : screen.origin.y;
    CGFloat bottomCut = useLayout ? layout.bottomCut
                                  : screen.origin.y + screen.size.height;
    CGFloat topH = topCut * k;
    CGFloat contentTop = screen.origin.y * k;
    CGFloat bottomY = contentTop + contentH;
    CGFloat railBottom = outH - (shellH - bottomCut) * k;
    CGFloat bottomH = outH - railBottom;
    CGFloat bandH = useLayout ? layout.stripH
        : MIN(MIN(128.0, MAX(16.0, screen.size.height / 8.0)),
              screen.size.height);
    // 安静带扫描结果按壳图缓存：监控窗预览每 3 帧合成一次，
    // 不能每次重扫壳像素拖住拼接队列。壳图来自素材缓存指针稳定；
    // 换素材指针/尺寸/屏幕区变化即失效重扫。
    static UIImage *cachedShell = nil; // 强引用防指针复用串话
    static CGRect cachedScreen;
    static CGFloat cachedBandY = 0, cachedBandH = 0;
    static NSLock *bandLock = nil;
    static dispatch_once_t bandOnce;
    dispatch_once(&bandOnce, ^{ bandLock = [NSLock new]; });
    CGFloat bandY = useLayout ? layout.stripY : 0;
    if (!useLayout) {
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
    }
    CGImageRef topCG = topCut > 0.5
        ? CGImageCreateWithImageInRect(overlay.CGImage,
              CGRectMake(0, 0, shellW, topCut)) : NULL;
    CGImageRef bandCG = CGImageCreateWithImageInRect(overlay.CGImage,
        CGRectMake(0, bandY, shellW, bandH));
    CGImageRef bottomCG = shellH - bottomCut > 0.5
        ? CGImageCreateWithImageInRect(overlay.CGImage,
              CGRectMake(0, bottomCut, shellW, shellH - bottomCut))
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
    // 内容四边外扩 4 输出像素到壳边框底下：屏幕区落点是分数像素
    // （如 Duo 自适应接缝），内容正好贴满时边缘列只有半格覆盖、
    // alpha 不满，壳内缘抗锯齿又是半透明，两层叠起来不满格，
    // 编辑器白底透出白细线。外扩后边缘列是内容内侧满 alpha，
    // 开口内蒙版不擦、壳段盖住外扩部分，壳外/圆角外仍被蒙版
    // 全擦；内容仅拉伸 8px 不可察，壳不变形。
    const CGFloat bleed = 4.0;
    CGRect contentRect = CGRectInset(
        CGRectMake(screen.origin.x * k, contentTop,
                   screen.size.width * k, contentH),
        -bleed, -bleed);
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
        // 透明通道蒙版开口：内容方框满屏后擦上下圆角外（中段侧边
        // 由平铺壳带盖住）；蒙版不透明区不擦，灵动岛不挖透明洞。
        UIImage *mask = STFrameEraseMask(overlay, q);
        if (mask.CGImage && useLayout) {
            // 与长截图插件同口径：蒙版按顶段/延伸带/底段三块擦，
            // 每块源矩形与壳段源矩形一致、落点与壳段落点一致。
            struct { CGRect src; CGRect dst; } slices[3] = {
                { CGRectMake(0, bandY, shellW, bandH),
                  CGRectMake(0, topH, outW, railBottom - topH) },
                { CGRectMake(0, 0, shellW, topCut),
                  CGRectMake(0, 0, outW, topH) },
                { CGRectMake(0, bottomCut, shellW, shellH - bottomCut),
                  CGRectMake(0, railBottom, outW, bottomH) },
            };
            for (int i = 0; i < 3; i++) {
                if (slices[i].src.size.height < 1 ||
                    slices[i].dst.size.height < 1) continue;
                CGImageRef piece = CGImageCreateWithImageInRect(mask.CGImage,
                    slices[i].src);
                if (!piece) continue;
                [[UIImage imageWithCGImage:piece scale:1
                               orientation:UIImageOrientationUp]
                    drawInRect:slices[i].dst
                     blendMode:kCGBlendModeDestinationOut alpha:1.0];
                CGImageRelease(piece);
            }
            (void)mask; // 保活到擦除完成
        } else if (mask.CGImage) {
            CGFloat eraseH = screen.size.height / 2.0;
            struct { CGFloat srcY; CGFloat dstY; } slices[2] = {
                { screen.origin.y, contentTop },
                { screen.origin.y + eraseH, bottomY - eraseH * k },
            };
            for (int i = 0; i < 2; i++) {
                CGImageRef piece = CGImageCreateWithImageInRect(mask.CGImage,
                    CGRectMake(screen.origin.x, slices[i].srcY,
                               screen.size.width, eraseH));
                if (!piece) continue;
                [[UIImage imageWithCGImage:piece scale:1
                               orientation:UIImageOrientationUp]
                    drawInRect:CGRectMake(screen.origin.x * k, slices[i].dstY,
                                          screen.size.width * k, eraseH * k)
                     blendMode:kCGBlendModeDestinationOut alpha:1.0];
                CGImageRelease(piece);
            }
            (void)mask; // 保活到擦除完成
        }
        // 壳三段叠上：顶/底原样；长截图素材中段指定带纵向拉伸
        // （同长截图插件，插值关防边框糊），普通 cfg 安静带平铺。
        if (useLayout) {
            if (railBottom > topH) {
                CGContextSetInterpolationQuality(cg, kCGInterpolationNone);
                [bandImg drawInRect:CGRectMake(0, topH, outW,
                                               railBottom - topH)];
                CGContextSetInterpolationQuality(cg, kCGInterpolationHigh);
            }
            if (topImg) [topImg drawInRect:CGRectMake(0, 0, outW, topH)];
            if (bottomImg && bottomH > 0)
                [bottomImg drawInRect:CGRectMake(0, railBottom,
                                                 outW, bottomH)];
        } else {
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
        }
    }];
    if (!out.CGImage) return nil;
    if (maxWidth > 0) return out; // 预览小图不刷日志
    NSLog(@"[ScreenshotTools] long frame ok shot=%.0fx%.0f shell=%.0fx%.0f "
          @"screen=%@ bandY=%.0f bandH=%.0f layout=%d topCut=%.0f "
          @"bottomCut=%.0f out=%.0fx%.0f",
          shotW, shotH, shellW, shellH, NSStringFromCGRect(screen),
          bandY, bandH, (int)useLayout, topCut, bottomCut, outW, outH);
    return out;
}

UIImage *STCompositeLong(UIImage *shot, UIImage *overlay, STQuad q) {
    return STCompositeLongInternal(shot, overlay, q, 0,
                                   (STScrollshotLayout){0});
}
UIImage *STCompositeLongPreview(UIImage *shot, UIImage *overlay,
                                STQuad q, CGFloat maxWidth) {
    return STCompositeLongInternal(shot, overlay, q,
                                   maxWidth > 0 ? maxWidth : 570.0,
                                   (STScrollshotLayout){0});
}
UIImage *STCompositeLongScrollshot(UIImage *shot, UIImage *overlay,
                                   STQuad q, STScrollshotLayout layout) {
    return STCompositeLongInternal(shot, overlay, q, 0, layout);
}
UIImage *STCompositeLongPreviewScrollshot(UIImage *shot, UIImage *overlay,
                                          STQuad q, CGFloat maxWidth,
                                          STScrollshotLayout layout) {
    return STCompositeLongInternal(shot, overlay, q,
                                   maxWidth > 0 ? maxWidth : 570.0, layout);
}

// 壳自适应几何：与 STCompositeLongInternal 同公式（输出宽=壳宽·k、
// 内容高=屏幕区宽·k·原图高/宽、输出高=上下边框·k+内容高），k 与
// 像素上限降采样都是等比缩放，归一化后消掉，只剩壳像素口径。
BOOL STScrollshotAdaptedQuadNormalized(CGSize shotSize, CGSize shellSize,
                                       STQuad q, STScrollshotLayout layout,
                                       NSArray<NSNumber *> **outQuadNormalized) {
    CGRect screen;
    if (!STScrollshotShouldAdapt(shotSize.width, shotSize.height,
                                 shellSize.width, shellSize.height,
                                 q, layout, &screen))
        return NO;
    CGFloat contentH = screen.size.width *
                       shotSize.height / shotSize.width;
    CGFloat outH = (shellSize.height - screen.size.height) + contentH;
    if (outH <= 0) return NO;
    CGFloat x0 = screen.origin.x / shellSize.width;
    CGFloat x1 = (screen.origin.x + screen.size.width) / shellSize.width;
    CGFloat y0 = screen.origin.y / outH;
    CGFloat y1 = (screen.origin.y + contentH) / outH;
    if (outQuadNormalized)
        *outQuadNormalized = @[@(x0), @(y0), @(x1), @(y0),
                               @(x1), @(y1), @(x0), @(y1)];
    return YES;
}

// 壳自适应后的壳图本体：拿同比例透明图走同一长图合成，内容区
// 透明、只剩顶/延伸带/底三段壳身，与成品同画布比例。限宽 1024
// 只供高亮面纱色调图（alpha 形状），不占全分辨率内存。
UIImage *STScrollshotAdaptedShellImage(CGSize shotSize, UIImage *overlay,
                                       STQuad q, STScrollshotLayout layout) {
    if (!overlay.CGImage) return nil;
    CGRect screen;
    if (!STScrollshotShouldAdapt(shotSize.width, shotSize.height,
            CGImageGetWidth(overlay.CGImage),
            CGImageGetHeight(overlay.CGImage), q, layout, &screen))
        return nil;
    CGFloat aspect = shotSize.width / shotSize.height;
    CGFloat w, h;
    if (aspect >= 1.0) { w = 1600.0; h = w / aspect; }
    else { h = 2400.0; w = h * aspect; }
    if (w < 16.0) { w = 16.0; h = MIN(12000.0, w / aspect); }
    if (h < 16.0) { h = 16.0; w = MIN(12000.0, h * aspect); }
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = NO;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(floor(w), floor(h)) format:fmt];
    UIImage *transparent = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) { (void)ctx; }];
    if (!transparent.CGImage) return nil;
    return STCompositeLongPreviewScrollshot(transparent, overlay, q,
                                            1024.0, layout);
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
            // 全屏与区域两套选定一起预热（区域未选过时打开的
            // 就是全屏那套，重复 loadShell 命中缓存无额外解码）。
            for (STActiveFrame *frame in @[
                     [STActiveFrame openWithError:NULL] ?: NSNull.null,
                     [STActiveFrame openRegionWithError:NULL] ?: NSNull.null]) {
                if (![frame isKindOfClass:STActiveFrame.class]) continue;
                if (frame.kind == STFrameBuiltin) {
                    STBuiltinFrameShell(NULL, NULL);
                } else if (frame.kind == STFrameCustom) {
                    UIImage *shell = nil;
                    STQuad quad;
                    // 连透明通道蒙版一起预热，点套壳不等待连通域填充。
                    if ([frame loadShell:&shell quad:&quad reason:NULL] && shell)
                        STFrameEraseMask(shell, quad);
                }
            }
        }
    });
}


// ------------------------------------------------ 预缓存补齐
// 夕熙定：安装/注销后后台把没缓存的套壳素材都缓存一次（自有
// 套壳素材 + 滚动长截图素材一起），都缓存了就停止检查，不再
// 反复扫；后面新加入的素材导入/改名/选用时定向补缓存那一套，
// 不重扫全库。索引文件记每套源 PNG 的大小+修改时间签名：
// 重启后只 stat 比对，签名没变且 .rgba 在就跳过，不读 PNG、
// 不解码；签名变了（Filza 换图）才重解那一套。utility 串行
// 队列跑，不抢前台/套壳热路径。
static dispatch_queue_t STDecodedCacheQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.netskao.screenshottools.decoded-cache",
                                      DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(queue,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    });
    return queue;
}
static NSString *STDecodedCacheIndexPath(void) {
    return [STDecodedCacheFolder()
        stringByAppendingPathComponent:@"decoded-cache-index.plist"];
}
static NSMutableDictionary<NSString *, NSString *> *STDecodedCacheIndex(void) {
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:
        STDecodedCacheIndexPath()];
    NSMutableDictionary *index = [NSMutableDictionary dictionary];
    for (NSString *key in saved)
        if ([key isKindOfClass:NSString.class] &&
            [saved[key] isKindOfClass:NSString.class])
            index[key] = saved[key];
    return index;
}
static void STSaveDecodedCacheIndex(NSDictionary *index) {
    NSString *path = STDecodedCacheIndexPath();
    if ([index writeToFile:path atomically:YES])
        [NSFileManager.defaultManager
            setAttributes:@{NSFilePosixPermissions: @0644}
             ofItemAtPath:path error:nil];
}
// 源 PNG 签名：大小+修改时间（纳秒）。只 stat，不读文件内容。
static NSString *STFrameSourceSignature(NSString *pngPath) {
    struct stat st;
    if (!pngPath.length ||
        stat(pngPath.fileSystemRepresentation, &st) ||
        !S_ISREG(st.st_mode) || st.st_size <= 0)
        return nil;
    return [NSString stringWithFormat:@"%lld:%lld.%09ld",
        (long long)st.st_size, (long long)st.st_mtimespec.tv_sec,
        st.st_mtimespec.tv_nsec];
}
// 自有素材文件夹里实际用的 PNG 路径（与 STReadFrameFolder 同选法，
// 只 stat 不读内容）；缺 PNG 或 CFG 返回 nil。
static NSString *STOwnFramePNGPath(NSString *folder) {
    NSArray<NSString *> *names = [NSFileManager.defaultManager
        contentsOfDirectoryAtPath:folder error:nil];
    NSMutableArray<NSString *> *pngs = [NSMutableArray array];
    NSMutableArray<NSString *> *cfgs = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *ext = name.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"png"]) [pngs addObject:name];
        else if ([ext isEqualToString:@"cfg"]) [cfgs addObject:name];
    }
    if (!pngs.count || !cfgs.count) return nil;
    NSString *pngName = nil;
    if ([pngs containsObject:@"frame.png"] &&
        [cfgs containsObject:@"frame.cfg"])
        pngName = @"frame.png";
    if (!pngName) {
        for (NSString *p in pngs) {
            if ([cfgs containsObject:
                    [p.stringByDeletingPathExtension
                        stringByAppendingPathExtension:@"cfg"]]) {
                pngName = p;
                break;
            }
        }
    }
    if (!pngName) pngName = pngs.firstObject;
    return [folder stringByAppendingPathComponent:pngName];
}
// 全部可缓存素材：uuid -> 源 PNG 路径。自有套壳 + 长截图素材。
static NSDictionary<NSString *, NSString *> *STAllFrameSources(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableDictionary *sources = [NSMutableDictionary dictionary];
    NSString *root = STFrameLibraryFolder();
    for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *folder = [root stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:folder isDirectory:&isDir] || !isDir)
            continue;
        NSString *uuid = STFrameIdentifierForFolderName(name);
        NSString *pngPath = uuid ? STOwnFramePNGPath(folder) : nil;
        if (uuid && pngPath) sources[uuid] = pngPath;
    }
    for (NSDictionary *item in STScrollshotFrameItems()) {
        NSString *uuid = item[@"id"];
        NSString *pngPath = item[@"pngPath"];
        if (uuid.length && pngPath.length && !sources[uuid])
            sources[uuid] = pngPath;
    }
    return sources;
}
// 缓存夹里已有 .rgba 的 uuid 集合（文件名 uuid-哈希.rgba）。
static NSSet<NSString *> *STCachedFrameUUIDs(void) {
    NSMutableSet *cached = [NSMutableSet set];
    for (NSString *file in [NSFileManager.defaultManager
             contentsOfDirectoryAtPath:STDecodedCacheFolder() error:nil])
        if ([file hasSuffix:@".rgba"] && file.length > 36)
            [cached addObject:[file substringToIndex:36]];
    return cached;
}
// 补一套（队列内调用）：签名与索引一致且缓存文件在就跳过；
// 否则读 PNG 解码落盘并更新索引。返回是否已缓存好。
static BOOL STEnsureDecodedCache(NSString *uuid, NSString *pngPath,
                                 NSMutableDictionary *index,
                                 NSSet<NSString *> *cached) {
    NSString *signature = STFrameSourceSignature(pngPath);
    if (!signature) return NO;
    if ([cached containsObject:uuid] &&
        (!index[uuid] || [index[uuid] isEqualToString:signature])) {
        // 已有缓存直接认账（旧版没索引也不重解一遍），补记签名。
        index[uuid] = signature;
        return YES;
    }
    NSData *png = STReadFile([NSURL fileURLWithPath:pngPath],
                             ST_PNG_LIMIT);
    UIImage *shell = png.length ? STReadPNG(png, 0) : nil;
    if (!shell) {
        [index removeObjectForKey:uuid];
        return NO;
    }
    STWriteDecodedCacheSync(uuid, png, shell);
    if (![NSFileManager.defaultManager
            fileExistsAtPath:STDecodedCachePath(uuid, png)]) {
        [index removeObjectForKey:uuid];
        return NO;
    }
    index[uuid] = signature;
    return YES;
}

void STPrewarmAllFrameDecodedCaches(void) {
    // 本进程只全扫一次：扫完（都缓存了）后续调用直接返回，
    // 打开素材页/重复触发都不再检查。新素材走定向补缓存。
    static BOOL done, inFlight;
    @synchronized (STFrameCacheLock()) {
        if (done || inFlight) return;
        inFlight = YES;
    }
    dispatch_async(STDecodedCacheQueue(), ^{
        @autoreleasepool {
            // 旧落盘缓存位置迁到素材根 缓存/套壳解码（只移缺失）。
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *legacy = [STSharedSupportFolder()
                stringByAppendingPathComponent:@"decoded-frames"];
            BOOL legacyIsDir = NO;
            if ([fm fileExistsAtPath:legacy isDirectory:&legacyIsDir] &&
                legacyIsDir) {
                NSString *dest = STDecodedCacheFolder();
                for (NSString *file in
                     [fm contentsOfDirectoryAtPath:legacy error:nil]) {
                    NSString *src = [legacy
                        stringByAppendingPathComponent:file];
                    NSString *dst = [dest
                        stringByAppendingPathComponent:file];
                    if ([file hasSuffix:@".rgba"] &&
                        ![fm fileExistsAtPath:dst])
                        [fm moveItemAtPath:src toPath:dst error:nil];
                }
                [fm removeItemAtPath:legacy error:nil];
            }
            STPrewarmActiveFrame();
            NSDictionary *sources = STAllFrameSources();
            NSMutableSet<NSString *> *valid =
                [NSMutableSet setWithArray:sources.allKeys];
            NSString *active = STSelectedFrame();
            if (active.length &&
                ![active isEqualToString:ST_BUILTIN_ID])
                [valid addObject:active];
            NSString *activeRegion = STSelectedRegionFrame();
            if (activeRegion.length &&
                ![activeRegion isEqualToString:ST_BUILTIN_ID])
                [valid addObject:activeRegion];
            NSMutableDictionary *index = STDecodedCacheIndex();
            NSSet<NSString *> *cached = STCachedFrameUUIDs();
            NSUInteger filled = 0;
            for (NSString *uuid in sources) {
                BOOL already = [index[uuid] isEqualToString:
                                    STFrameSourceSignature(sources[uuid])] &&
                               [cached containsObject:uuid];
                if (!already &&
                    STEnsureDecodedCache(uuid, sources[uuid],
                                         index, cached))
                    filled++;
            }
            // 清孤儿缓存 + 索引只留现存素材。
            NSString *cacheFolder = STDecodedCacheFolder();
            for (NSString *file in
                 [fm contentsOfDirectoryAtPath:cacheFolder error:nil]) {
                if (![file hasSuffix:@".rgba"]) continue;
                NSString *uuid = file.length > 36
                    ? [file substringToIndex:36] : nil;
                if (!uuid || ![valid containsObject:uuid])
                    [fm removeItemAtPath:
                        [cacheFolder stringByAppendingPathComponent:file]
                                   error:nil];
            }
            for (NSString *uuid in index.allKeys.copy)
                if (!sources[uuid]) [index removeObjectForKey:uuid];
            STSaveDecodedCacheIndex(index);
            NSLog(@"[ScreenshotTools] frame decoded precache done "
                  @"total=%lu filled=%lu",
                  (unsigned long)sources.count, (unsigned long)filled);
            @synchronized (STFrameCacheLock()) {
                inFlight = NO;
                done = YES;
            }
        }
    });
}

// 定向补一套：新导入/改名/编辑器新选的素材自己缓存，不重扫全库。
void STPrewarmFrameDecodedCacheForIdentifier(NSString *identifier) {
    if (!identifier.length ||
        [identifier isEqualToString:ST_BUILTIN_ID])
        return;
    NSString *uuid = [[NSUUID alloc]
        initWithUUIDString:identifier].UUIDString ?: identifier;
    dispatch_async(STDecodedCacheQueue(), ^{
        @autoreleasepool {
            // 只认这一套：自有文件夹优先，否则长截图 manifest。
            NSString *pngPath = nil;
            NSURL *folder = STFrameFolder(uuid);
            if (folder) pngPath = STOwnFramePNGPath(folder.path);
            if (!pngPath)
                for (NSDictionary *item in STScrollshotFrameItems())
                    if ([item[@"id"] isEqualToString:uuid]) {
                        pngPath = item[@"pngPath"];
                        break;
                    }
            if (!pngPath) return;
            NSMutableDictionary *index = STDecodedCacheIndex();
            if (STEnsureDecodedCache(uuid, pngPath, index,
                                     STCachedFrameUUIDs()))
                STSaveDecodedCacheIndex(index);
        }
    });
}

// 编辑器本地切换用：先取落盘解码缓存（mmap，不解 PNG），
// 没有才由调用方现解、再 STCacheDecodedShell 落盘，下次命中。
UIImage *STDecodedCachedShell(NSString *uuid, NSData *png) {
    return STLoadDecodedCache(uuid, png);
}
void STCacheDecodedShell(NSString *uuid, NSData *png, UIImage *shell) {
    STWriteDecodedCache(uuid, png, shell);
    // 索引签名同步到源文件，后台全扫时这一套直接跳过。
    STPrewarmFrameDecodedCacheForIdentifier(uuid);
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
