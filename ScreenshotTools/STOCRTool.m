// 【已恢复】SB 内直跑真机 .ips 实证：perform 中
// CRTextSequenceRecognizerModelEspresso dealloc → ANE semaphore
// dispose 崩 SpringBoard，usesCPUOnly=YES 未能阻止。故 OCR/扫码/
// 系统翻译回本守护进程，SB 侧零 Vision/LT（见 STTextServices.m
// 守护客户端），安装拉起由 postinst 探测 jbroot 后写 plist 并
// bootout/bootstrap/kickstart 全试、失败写共享目录日志。
//
// stocrtool：OCR/扫码/系统翻译守护进程（对齐 Clippa 1.3.1 clippad
// 实查：LaunchDaemon mobile 用户、RunAtLoad+KeepAlive，SB 内零
// Vision/LT，共享目录请求文件 + Darwin 通知，单飞 + 截止恢复）。
// Vision 与 _LTTranslator 只在这里跑：SpringBoard 内跑 Vision 会在
// ANE 模型 dealloc 时崩进安全模式，从 SB spawn 子进程又继承 SB
// 沙盒使 perform 全败。launchd 拉起的守护进程两者皆无。
//
// 协议：轮询共享目录 ocr_req_*.req（四行：类型 ocr|scan|translate /
// 参数 / 载荷路径 / 结果路径），Darwin 通知唤醒、轮询兜底；心跳
// 线程每秒更新心跳文件（内容「<pid> <版本号>」）供 SB 侧判断
// 存活与进程新旧。请求在守护主进程
// 内串行处理（对齐 Clippa clippad 不 fork）。-6662 真因：守护没抬
// jetsam 内存上限，launchd 默认小上限下 CVPixelBuffer/IOSurface
// 分配失败、模型加载被 jetsam 杀；main 最前面 memorystatus_control
// 抬到 256MB（Clippa clippad / Snapper3 ocrd 同款）。
// Vision/LT 对象只保留最近一份 handler/request（防 ANE dealloc
// 崩溃面又不永久累积），
// 单请求看门狗超时写 .err 后 _exit，KeepAlive 拉起新进程；崩溃
// 只死守护进程自动重启，SB 不受影响。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <unistd.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <stdarg.h>
#import <fcntl.h>
#import <errno.h>
#import <time.h>
#import <sys/stat.h>
#import <pthread.h>
#import <signal.h>
#import <dirent.h>
#import <notify.h>
#import <stdint.h>
#import <mach/mach.h>

// 只保留最近一份 handler/request（翻译为 request/translator 一对）：
// ARC 局部变量返回时释放会走 dealloc（ANE 崩溃点在 SB 实证，守护
// 里最坏死守护且有 KeepAlive），但永久累积会吃光 256MB 上限。
// 数组必须 alloc/init：主进程每轮 autoreleasepool 会 drain，
// autoreleased 数组被释放将连带 dealloc 全部 Vision 对象。
static void STToolKeepAlive(id object) {
    static NSMutableArray *kept = nil;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    if (!object) return;
    // 预热线程与主循环并发调用，数组增删加锁防竞态。
    pthread_mutex_lock(&lock);
    if (!kept) kept = [[NSMutableArray alloc] init];
    [kept addObject:object];
    while (kept.count > 8) [kept removeObjectAtIndex:0];
    pthread_mutex_unlock(&lock);
}

// phys_footprint（MB）日志用；os_proc_available_memory 对非 app
// 进程恒返回 0 会误导，改 task_info TASK_VM_INFO 直读，取不到 -1。
static long long STToolFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO,
        (task_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return -1;
    return (long long)(info.phys_footprint / (1024 * 1024));
}

static NSString *STToolSharedDir(void) {
    return @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
}

static void STToolLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void STToolLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    char timeBuffer[32] = {0};
    time_t now = time(NULL);
    struct tm local = {0};
    localtime_r(&now, &local);
    strftime(timeBuffer, sizeof(timeBuffer), "%H:%M:%S", &local);
    NSString *line = [NSString stringWithFormat:@"[%s][stocrtool pid=%d] %@\n",
                      timeBuffer, (int)getpid(), message ?: @""];
    // fd 常驻+不 fsync：旧版每行 open+fsync+close，一次 OCR
    // 十几行日志串行刷盘，perform 前后白等。预热线程与主
    // 循环并发打日志，mutex 护 fd 与整行写入。
    static int logFd = -1;
    static pthread_mutex_t logLock = PTHREAD_MUTEX_INITIALIZER;
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    pthread_mutex_lock(&logLock);
    if (logFd < 0) {
        NSString *logPath = [STToolSharedDir()
            stringByAppendingPathComponent:@"stocrtool.log"];
        logFd = open(logPath.fileSystemRepresentation,
                     O_CREAT | O_WRONLY | O_APPEND, 0666);
    }
    if (logFd >= 0) {
        ssize_t written = write(logFd, data.bytes, data.length);
        (void)written;
    }
    pthread_mutex_unlock(&logLock);
}

// ------------------------------------------------ jetsam 内存上限
// XNU memorystatus_memlimit_properties 真实布局（核对 kern_
// memorystatus.h / WebKit AvailableMemory）：active、active_attr、
// inactive、inactive_attr 交错排布，共 16 字节；attr 原值不动。
// cmd: SET=7、GET=8。抬失败不退出（KeepAlive 会反复重启），降级
// 继续跑；已是 -1（无上限）或 >=256 时不下调。
typedef struct {
    int32_t memlimit_active;
    uint32_t memlimit_active_attr;
    int32_t memlimit_inactive;
    uint32_t memlimit_inactive_attr;
} STMemlimitProperties;
extern int memorystatus_control(uint32_t command, int32_t pid,
                                uint32_t flags, uint64_t buffer,
                                size_t buffersize);

// 返回日志行（main 里共享目录建好后再打，避免首装日志丢失）。
static NSString *STToolRaiseMemlimit(void) {
    STMemlimitProperties props = {0};
    int getRc = memorystatus_control(8, (int32_t)getpid(), 0,
        (uint64_t)(uintptr_t)&props, sizeof(props));
    int32_t beforeActive = getRc == 0 ? props.memlimit_active : -999;
    int32_t beforeInactive = getRc == 0 ? props.memlimit_inactive : -999;
    if (getRc != 0) {
        props.memlimit_active_attr = 0;
        props.memlimit_inactive_attr = 0;
    }
    if (props.memlimit_active >= 0 && props.memlimit_active < 256)
        props.memlimit_active = 256;
    if (props.memlimit_inactive >= 0 && props.memlimit_inactive < 256)
        props.memlimit_inactive = 256;
    errno = 0;
    int setRc = memorystatus_control(7, (int32_t)getpid(), 0,
        (uint64_t)(uintptr_t)&props, sizeof(props));
    int setErrno = errno;
    STMemlimitProperties after = {0};
    int verifyRc = memorystatus_control(8, (int32_t)getpid(), 0,
        (uint64_t)(uintptr_t)&after, sizeof(after));
    int32_t afterActive = verifyRc == 0 ? after.memlimit_active : -999;
    int32_t afterInactive = verifyRc == 0 ? after.memlimit_inactive : -999;
    // 启动探针：抬上限后建一次带 IOSurface 背衬的像素缓冲，
    // 验证 -6662 的分配面已通；探针缓冲立即释放。
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVPixelBufferRef probe = NULL;
    CVReturn probeStatus = CVPixelBufferCreate(
        kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA,
        (__bridge CFDictionaryRef)attrs, &probe);
    if (probe) CVPixelBufferRelease(probe);
    return [NSString stringWithFormat:
        @"memlimit before active=%d inactive=%d set_rc=%d errno=%d "
        @"after active=%d inactive=%d uid=%d probe_status=%d footprintMB=%lld",
        beforeActive, beforeInactive, setRc, setErrno,
        afterActive, afterInactive, (int)getuid(),
        (int)probeStatus, STToolFootprintMB()];
}

// ------------------------------------------------ 启动探针（只打日志）
// 验证 exception entitlement 是否生效：IOSurfaceRootUserClient 能否
// IOServiceOpen（缺 iokit exception 时 -6662 的源头）、translationd
// 能否 bootstrap_look_up（缺 mach-lookup exception 时 code=11 源头）。
// IOKit 符号 dlsym 动态取，避免新增链接框架；取不到 kr=-9999，
// 匹配不到 service kr=-9998。打开/查到立即关闭释放，不留句柄。
typedef CFMutableDictionaryRef (*STIOServiceMatchingFn)(const char *);
typedef mach_port_t (*STIOServiceGetMatchingServiceFn)(mach_port_t,
                                                       CFDictionaryRef);
typedef kern_return_t (*STIOServiceOpenFn)(mach_port_t, mach_port_t,
                                           uint32_t, mach_port_t *);
typedef kern_return_t (*STIOServiceCloseFn)(mach_port_t);
typedef kern_return_t (*STIOObjectReleaseFn)(mach_port_t);
extern mach_port_t bootstrap_port;
extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *name,
                                       mach_port_t *port);

static void STToolStartupProbe(void) {
    int iosurfaceKr = -9999;
    void *iokit = dlopen(
        "/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    STIOServiceMatchingFn matchingFn = iokit
        ? (STIOServiceMatchingFn)dlsym(iokit, "IOServiceMatching") : NULL;
    STIOServiceGetMatchingServiceFn getServiceFn = iokit
        ? (STIOServiceGetMatchingServiceFn)dlsym(
              iokit, "IOServiceGetMatchingService") : NULL;
    STIOServiceOpenFn openFn = iokit
        ? (STIOServiceOpenFn)dlsym(iokit, "IOServiceOpen") : NULL;
    STIOServiceCloseFn closeFn = iokit
        ? (STIOServiceCloseFn)dlsym(iokit, "IOServiceClose") : NULL;
    STIOObjectReleaseFn releaseFn = iokit
        ? (STIOObjectReleaseFn)dlsym(iokit, "IOObjectRelease") : NULL;
    if (matchingFn && getServiceFn && openFn) {
        // service 名 IOSurfaceRoot，open 出的 user client 即
        // IOSurfaceRootUserClient（exception 列表里那一项）。
        CFMutableDictionaryRef matching = matchingFn("IOSurfaceRoot");
        mach_port_t service = matching
            ? getServiceFn(0, matching) : 0;
        if (!service) {
            iosurfaceKr = -9998;
        } else {
            mach_port_t connect = 0;
            iosurfaceKr = (int)openFn(service, mach_task_self(), 0,
                                      &connect);
            if (iosurfaceKr == KERN_SUCCESS && connect && closeFn)
                closeFn(connect);
            if (releaseFn) releaseFn(service);
        }
    }
    mach_port_t translationPort = 0;
    int translationKr = (int)bootstrap_look_up(
        bootstrap_port, "com.apple.translationd", &translationPort);
    if (translationKr == KERN_SUCCESS && translationPort)
        mach_port_deallocate(mach_task_self(), translationPort);
    const char *home = getenv("HOME");
    STToolLog(@"probe iosurface_open_kr=%d translationd_lookup_kr=%d "
              @"footprintMB=%lld uid=%d home=%s",
              iosurfaceKr, translationKr, STToolFootprintMB(),
              (int)getuid(), home ? home : "-");
}

// 结果落盘：临时文件 → fsync → rename，SB 侧读到的永远是完整文件。
static BOOL STToolWriteResult(NSString *path, NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp%d", path, (int)getpid()];
    int fd = open(tmpPath.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
    if (fd < 0) {
        STToolLog(@"write result open fail path=%@ errno=%d",
                  path, errno);
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t left = data.length;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t n = write(fd, bytes, left);
        if (n <= 0) { ok = NO; break; }
        bytes += (size_t)n;
        left -= (size_t)n;
    }
    if (ok && fsync(fd) != 0) ok = NO;
    close(fd);
    if (!ok || rename(tmpPath.fileSystemRepresentation,
                      path.fileSystemRepresentation) != 0) {
        STToolLog(@"write result rename fail path=%@ errno=%d",
                  path, errno);
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    chmod(path.fileSystemRepresentation, 0666);
    return YES;
}

static void STToolFail(NSString *resultPath, NSString *message) {
    if (!message.length) message = @"守护处理失败（无具体原因）";
    STToolLog(@"fail %@", message);
    NSString *errPath = [resultPath stringByAppendingString:@".err"];
    if (STToolWriteResult(errPath, message)) return;
    // 原子写失败（权限/rename）时直写 .err 兜底：失败原因绝不
    // 能因为写不进去被客户端吞成「未返回译文」。
    int fd = open(errPath.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
    if (fd < 0) {
        STToolLog(@"fail err direct open fail path=%@ errno=%d",
                  errPath, errno);
        return;
    }
    NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding];
    ssize_t written = write(fd, data.bytes, data.length);
    (void)written;
    fsync(fd);
    close(fd);
    chmod(errPath.fileSystemRepresentation, 0666);
}

// PNG → 标准 sRGB 不透明位图（排除 P3/alpha 格式干扰 Vision）；
// invert 时反色（深底码扫码兜底）。
static CGImageRef STToolLoadImageScaled(NSString *path, BOOL invert,
                                        size_t maxWidth) {
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (!image) return NULL;
    size_t w = CGImageGetWidth(image);
    size_t h = CGImageGetHeight(image);
    // 不缩放不反色时直喂解码图：Vision 自行处理 P3/alpha，
    // 省掉整图 sRGB 重绘（全屏截图一遍像素拷贝+强制解码，
    // 是 perform 之外最大的一块耗时）。Clippa 亦直喂 CGImage。
    if (!invert && !(maxWidth && w > maxWidth)) return image;
    // 大图缩到宽上限内再喂 Vision：截图原宽 1170-1290 不触发；
    // 上限 2560（原 2000 对长图小字伤精度，2560 仍控住像素量）。
    if (maxWidth && w > maxWidth && w > 0) {
        h = (size_t)((double)h * (double)maxWidth / (double)w);
        if (h < 1) h = 1;
        w = maxWidth;
        STToolLog(@"image downscale to %zux%zu", w, h);
    }
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, w, h, 8, w * 4, srgb,
        (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little));
    if (srgb) CGColorSpaceRelease(srgb);
    if (!ctx) return image;
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGImageRelease(image);
    if (invert) {
        CGContextSetBlendMode(ctx, kCGBlendModeDifference);
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
    }
    CGImageRef result = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return result;
}

static CGImageRef STToolLoadImage(NSString *path, BOOL invert) {
    return STToolLoadImageScaled(path, invert, 0);
}

// ------------------------------------------------ Vision 单路输入
// 内存上限抬到 256MB 后回到 Clippa clippad 同款单路：CGImage +
// accurate + usesCPUOnly=YES。多路重试（自建像素缓冲/CIImage/
// fast/rev2）已删——-6662 真因是 jetsam 上限，换输入绕不过。
static VNImageRequestHandler *STToolHandler(CGImageRef cgImage) {
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    STToolKeepAlive(handler);
    return handler;
}

// 单路 perform + 日志（含可用内存，盯 footprint 是否逼近上限）。
static BOOL STToolPerform(NSString *label,
                          VNImageRequestHandler *handler,
                          VNRequest *request) {
    if (!handler || !request) {
        STToolLog(@"perform %@ handler/request nil", label);
        return NO;
    }
    NSError *error = nil;
    BOOL performed = NO;
    NSDate *performStarted = [NSDate date];
    @try {
        performed = [handler performRequests:@[request] error:&error];
    } @catch (NSException *exception) {
        STToolLog(@"perform %@ exception %@ reason=%@", label,
                  exception.name ?: @"?", exception.reason ?: @"?");
    }
    STToolLog(@"perform %@ performed=%d obs=%lu ms=%.0f error=%@ code=%ld %@ footprintMB=%lld",
              label, (int)performed,
              (unsigned long)(request.results ?: @[]).count,
              -performStarted.timeIntervalSinceNow * 1000.0,
              error.domain ?: @"-", (long)error.code,
              error.localizedDescription ?: @"", STToolFootprintMB());
    return performed;
}

// ------------------------------------------------ OCR

// 把想要的语言映射为该 revision 支持表的原样字符串（支持表里
// 中文可能是 zh-Hans 也可能带地区后缀，传表外字符串 perform 会败）。
static NSString *STToolSupportedLanguage(NSString *wanted, NSUInteger revision) {
    // 映射结果缓存：支持表查询每次请求都跑是纯浪费（预热线程
    // 与主循环并发，@synchronized 护住字典）。
    static NSMutableDictionary *cache = nil;
    NSString *cacheKey = [NSString stringWithFormat:@"%lu|%@",
        (unsigned long)revision, wanted];
    @synchronized ([VNRecognizeTextRequest class]) {
        if (!cache) cache = [[NSMutableDictionary alloc] init];
        NSString *hit = cache[cacheKey];
        if (hit) return hit;
    }
    NSArray<NSString *> *supported = nil;
    if ([VNRecognizeTextRequest respondsToSelector:
            @selector(supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:)])
        supported = [VNRecognizeTextRequest
            supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
            revision:revision error:nil];
    NSString *mapped = wanted;
    for (NSString *lang in supported ?: @[]) {
        if ([lang isEqualToString:wanted] ||
            [lang hasPrefix:[wanted stringByAppendingString:@"-"]] ||
            [wanted hasPrefix:[lang stringByAppendingString:@"-"]]) {
            mapped = lang;
            break;
        }
    }
    @synchronized ([VNRecognizeTextRequest class]) {
        cache[cacheKey] = mapped;
    }
    return mapped;
}

// 逗号分隔多语言规格 -> 支持表原样字符串数组（保序去重）。
// 表外语言直接剔除：recognitionLanguages 含不支持语种 perform
// 会整路失败，旧单语言映射回退传原样在多语言下不能再用；
// 全被剔（极旧系统）回退 zh-Hans 单语言保底。
static NSArray<NSString *> *STToolSupportedLanguages(NSString *spec,
                                                     NSUInteger revision) {
    // 支持表按 revision 缓存：主路+探针每请求重复查系统表是纯浪费。
    static NSMutableDictionary *supportedCache = nil;
    NSArray<NSString *> *supported = nil;
    @synchronized ([VNRecognizeTextRequest class]) {
        if (!supportedCache)
            supportedCache = [[NSMutableDictionary alloc] init];
        supported = supportedCache[@(revision)];
    }
    if (!supported &&
        [VNRecognizeTextRequest respondsToSelector:
            @selector(supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:)]) {
        supported = [VNRecognizeTextRequest
            supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
            revision:revision error:nil];
        if (supported.count)
            @synchronized ([VNRecognizeTextRequest class]) {
                supportedCache[@(revision)] = supported;
            }
    }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    // 自动档 "*": 只跑主路四语种，优先中英，随后越南语、繁体
    // （简中>英文>越南语>繁中，2026-12-31 主人定序）。
    // 原先系统全部语种一起上：十几个模型逐个加载+互抢，多文字
    // 选区一趟数秒（真机英文整段约 7 秒）；韩/日排在中文后本就
    // 进不了脚本模型、靠探针路（韩>日）整图/裁剪重跑，泰/俄/阿
    // 同理空结果探针，其余拉丁语系英文+越南语（带声调）已覆盖。
    // 简中排首防拉丁模型抢中文，英文紧随其后优先于越南语/繁体。
    if ([spec isEqualToString:@"*"] && supported.count) {
        NSArray<NSString *> *priority = @[@"zh-Hans", @"en-US",
            @"vi-VN", @"zh-Hant"];
        for (NSString *wanted in priority) {
            for (NSString *lang in supported) {
                if (([lang isEqualToString:wanted] ||
                     [lang hasPrefix:[wanted stringByAppendingString:@"-"]] ||
                     [wanted hasPrefix:[lang stringByAppendingString:@"-"]]) &&
                    ![out containsObject:lang]) {
                    [out addObject:lang];
                    break;
                }
            }
        }
        if (out.count) return out;
    }
    for (NSString *part in [spec componentsSeparatedByString:@","]) {
        NSString *wanted = [part stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
        if (!wanted.length) continue;
        NSString *mapped = nil;
        if (!supported.count) {
            mapped = STToolSupportedLanguage(wanted, revision);
        } else {
            for (NSString *lang in supported) {
                if ([lang isEqualToString:wanted] ||
                    [lang hasPrefix:[wanted stringByAppendingString:@"-"]] ||
                    [wanted hasPrefix:[lang stringByAppendingString:@"-"]]) {
                    mapped = lang;
                    break;
                }
            }
        }
        if (mapped.length && ![out containsObject:mapped])
            [out addObject:mapped];
    }
    if (!out.count)
        [out addObject:STToolSupportedLanguage(@"zh-Hans", revision)];
    return out;
}

// 表情/图标被 Vision 认成乱字过滤：表情本身不在识别模型词表，
// 常被读成 ©/®/@/# 等孤立符号、私用区/替换符，或一两个低置信
// 拉丁碎片。分三层，宁可漏删不可误删正常文案：
// 1) 字符层：私用区、替换符、控制符、零宽/变体选择符、绘文字
//    与杂项符号区整段剔除（组合序列含任一即整段丢，如 ❤️/1️⃣），
//    混在句中的表情只去掉它本身，前后文字保留；
// 2) 观测层：标点一律保留——Vision 常把行尾逗号/句号拆成独立
//    观测（无字母数字汉字），整段丢会吃掉句中标点（真机实证）；
//    只有非常规符号（非中英常用标点）孤立串才丢；
// 3) 低置信短乱码：单拉丁字母（I/a 除外）、无元音的短拉丁碎片、
//    符号占比过半的短串、单个生僻文字母，置信度低时丢。
// 正常中英文、数字、常用标点（中英）一律保留；小字中文置信度
// 可低于 0.1，故汉字/假名/谚文不参与低置信短串规则。
static BOOL STToolScalarIsDropped(uint32_t s) {
    if (s < 0x20 || (s >= 0x7F && s <= 0x9F)) return YES; // 控制符
    if (s == 0x00AD) return YES;                          // 软连字符
    if (s >= 0x200B && s <= 0x200F) return YES;           // 零宽/方向符
    if (s >= 0x202A && s <= 0x202E) return YES;
    if (s >= 0x2060 && s <= 0x2064) return YES;
    if (s == 0xFEFF || s == 0xFFFC || s == 0xFFFD) return YES;
    if (s >= 0xFE00 && s <= 0xFE0F) return YES;           // 变体选择符
    if (s >= 0xFFF0 && s <= 0xFFFF) return YES;           // 特殊区
    if (s >= 0xE000 && s <= 0xF8FF) return YES;           // 私用区
    if (s >= 0xF0000 && s <= 0x10FFFD) return YES;        // 补充私用区
    if (s >= 0x1F000 && s <= 0x1FAFF) return YES;         // 绘文字/ pictograph
    if (s >= 0x1FB00 && s <= 0x1FBFF) return YES;         // 旧计算符号块
    if (s >= 0xE0000 && s <= 0xE0FFF) return YES;         // 标签/变体选择补充
    if (s >= 0x20D0 && s <= 0x20FF) return YES;           // 组合包围记号 1️⃣
    if (s >= 0x2190 && s <= 0x21FF) return YES;           // 箭头 ←→↑↓⬅
    if (s >= 0x2300 && s <= 0x23FF) return YES;           // 杂项技术符号 ⌚⏰
    if (s >= 0x2460 && s <= 0x2473) return NO;            // 带圈数字 ①-⑳ 是真序号，保留
    if (s >= 0x2460 && s <= 0x24FF) return YES;           // 其余带圈字符 Ⓐ
    if (s >= 0x2500 && s <= 0x25FF) return YES;           // 制表/方块/几何图形
    if (s >= 0x2600 && s <= 0x27BF) return YES;           // 杂项符号/装饰符 ★♥✂❌✔
    if (s >= 0x27F0 && s <= 0x27FF) return YES;           // 补充箭头
    if (s >= 0x2900 && s <= 0x297F) return YES;           // 补充箭头-B
    if (s >= 0x2B00 && s <= 0x2BFF) return YES;           // 星/粗箭头 ⭐
    if (s == 0x2139 || s == 0x3030 || s == 0x303D ||
        s == 0x3297 || s == 0x3299)
        return YES;                                       // ℹ〰〽㊗㊙（‼⁉ 是标点保留）
    return NO;
}

static BOOL STToolScalarIsCJK(uint32_t s) {
    return (s >= 0x3400 && s <= 0x4DBF) || (s >= 0x4E00 && s <= 0x9FFF) ||
           (s >= 0xF900 && s <= 0xFAFF) || (s >= 0x20000 && s <= 0x2FA1F) ||
           (s >= 0x3040 && s <= 0x30FF) || (s >= 0x31F0 && s <= 0x31FF) ||
           (s >= 0xAC00 && s <= 0xD7AF) || (s >= 0x1100 && s <= 0x11FF) ||
           (s >= 0x3130 && s <= 0x318F);
}

static BOOL STToolScalarIsCommonPunct(uint32_t s) {
    if (s > 0xFFFF) return NO;
    static NSString *common = nil;
    if (!common)
        common = @".,!?:;'\"()[]{}<>/" @"\\|@#$%^&*+=~`_-"
                  @"。，、；：？！·…—「」『』【】《》〈〉“”‘’"
                  @"＂＇（）［］｛｝＜＞／＼｜＠＃＄％＾＆＊＋＝～｀＿－"
                  @"｡､･«»‹›„‚‛“”„†‡§¶•·‥…‰‱′″‴※‼⁉"
                  @"¥￥$€£¢°℃℉©®™";
    unichar c = (unichar)s;
    return [common rangeOfString:
        [NSString stringWithCharacters:&c length:1]].location != NSNotFound;
}

// ❌/✖ 这类图标 Vision 常不返回原符号，而是误读成字母 X/x、
// 乘号 ×、全角 Ｘ/ｘ、希腊 Χ/χ、西里尔 Х/х（字形同为叉），
// 字符层过滤拦不住。按位置剥：整段只有一个叉字形、或行首/行尾
// 空格分隔的孤立叉字形（激活码后跟 ❌ 的实证形态）一律去掉；
// 贴在长串尾部的 × 也去掉。粘连的字母 X 不剥（码本身可能以 X
// 结尾），句中 "3 × 4" 的 × 不剥。
static BOOL STToolTokenIsCrossGlyph(NSString *tok) {
    if (tok.length != 1) return NO;
    unichar c = [tok characterAtIndex:0];
    return c == 'X' || c == 'x' || c == 0x00D7 ||      // X x ×
           c == 0xFF38 || c == 0xFF58 ||               // Ｘ ｘ
           c == 0x03A7 || c == 0x03C7 ||               // Χ χ
           c == 0x0425 || c == 0x0445 ||               // Х х
           c == 0x2A2F;                                // ⨯
}
static BOOL STToolRestIsCodeOrCJK(NSString *rest) {
    if ([rest rangeOfString:@" "].location == NSNotFound) return YES;
    for (NSUInteger i = 0; i < rest.length; i++) {
        unichar c = [rest characterAtIndex:i];
        if ((c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF))
            return YES;
    }
    return NO;
}
static NSString *STToolStripCrossGlyphs(NSString *text) {
    NSString *t = text;
    while (t.length) {
        if (STToolTokenIsCrossGlyph(t)) return @"";
        NSRange sp = [t rangeOfString:@" "
                              options:NSBackwardsSearch];
        if (sp.location != NSNotFound && sp.location >= 4 &&
            STToolRestIsCodeOrCJK([t substringToIndex:sp.location]) &&
            STToolTokenIsCrossGlyph(
                [t substringFromIndex:sp.location + 1])) {
            t = [[t substringToIndex:sp.location]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceCharacterSet]];
            continue;
        }
        NSRange fp = [t rangeOfString:@" "];
        if (fp.location != NSNotFound &&
            t.length - fp.location - 1 >= 4 &&
            [t rangeOfString:@" " options:0
                        range:NSMakeRange(fp.location + 1,
                            t.length - fp.location - 1)]
                    .location == NSNotFound &&
            STToolTokenIsCrossGlyph(
                [t substringToIndex:fp.location])) {
            t = [[t substringFromIndex:fp.location + 1]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceCharacterSet]];
            continue;
        }
        if (t.length >= 5 &&
            [t characterAtIndex:t.length - 1] == 0x00D7) {
            t = [t substringToIndex:t.length - 1];
            continue;
        }
        break;
    }
    return t;
}

// 返回清洗后的文本；整段判定为乱字时返回 nil。
static NSString *STToolFilteredOCRString(NSString *raw, float confidence) {
    if (!raw.length) return nil;
    NSMutableString *cleaned = [NSMutableString string];
    [raw enumerateSubstringsInRange:NSMakeRange(0, raw.length)
        options:NSStringEnumerationByComposedCharacterSequences
        usingBlock:^(NSString *seq, NSRange range, NSRange enclosing,
                     BOOL *stop) {
            // 解码组合序列内全部标量，含任一非常规字符整段丢；
            // 孤立组合记号（无基字）同样丢。
            BOOL drop = NO;
            uint32_t first = 0;
            for (NSUInteger i = 0; i < seq.length && !drop; i++) {
                uint32_t s = [seq characterAtIndex:i];
                if (s >= 0xD800 && s <= 0xDBFF && i + 1 < seq.length) {
                    uint32_t lo = [seq characterAtIndex:i + 1];
                    if (lo >= 0xDC00 && lo <= 0xDFFF) {
                        s = 0x10000 + ((s - 0xD800) << 10) + (lo - 0xDC00);
                        i++;
                    }
                }
                if (!first) first = s;
                if (STToolScalarIsDropped(s)) drop = YES;
            }
            if ((first >= 0x0300 && first <= 0x036F) ||
                (first >= 0x1AB0 && first <= 0x1AFF) ||
                (first >= 0x1DC0 && first <= 0x1DFF) ||
                (first >= 0x20D0 && first <= 0x20FF) ||
                (first >= 0xFE20 && first <= 0xFE2F))
                drop = YES;
            if (drop) return;
            if (first == 0x00A0) [cleaned appendString:@" "];
            else [cleaned appendString:seq];
        }];
    NSString *text = STToolStripCrossGlyphs(
        [cleaned stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]]);
    if (!text.length) return nil;

    __block NSUInteger total = 0, core = 0, cjk = 0, digit = 0;
    __block NSUInteger latin = 0, vowel = 0, symbol = 0, weird = 0;
    __block NSUInteger rare = 0;
    __block uint32_t onlyScalar = 0;
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
        options:NSStringEnumerationByComposedCharacterSequences
        usingBlock:^(NSString *seq, NSRange range, NSRange enclosing,
                     BOOL *stop) {
            uint32_t s = [seq characterAtIndex:0];
            if (s >= 0xD800 && s <= 0xDBFF && seq.length > 1) {
                uint32_t lo = [seq characterAtIndex:1];
                if (lo >= 0xDC00 && lo <= 0xDFFF)
                    s = 0x10000 + ((s - 0xD800) << 10) + (lo - 0xDC00);
            }
            if (s == ' ' || s == '\t') return;
            total++;
            onlyScalar = total == 1 ? s : 0;
            BOOL isCJK = STToolScalarIsCJK(s);
            BOOL isDigit = s <= 0xFFFF &&
                [digits characterIsMember:(unichar)s];
            BOOL isLatin = (s >= 'A' && s <= 'Z') ||
                (s >= 'a' && s <= 'z') ||
                (s >= 0x00C0 && s <= 0x024F && s != 0x00D7 && s != 0x00F7) ||
                (s >= 0x1E00 && s <= 0x1EFF);
            BOOL isCore = isCJK || isDigit || isLatin ||
                (s <= 0xFFFF && [alnum characterIsMember:(unichar)s]);
            if (isCJK) cjk++;
            if (isDigit) digit++;
            if (isLatin) {
                latin++;
                if (s == 'a' || s == 'e' || s == 'i' || s == 'o' ||
                    s == 'u' || s == 'A' || s == 'E' || s == 'I' ||
                    s == 'O' || s == 'U')
                    vowel++;
            }
            if (isCore) {
                core++;
                BOOL greek = (s >= 0x0370 && s <= 0x03FF) ||
                             (s >= 0x1F00 && s <= 0x1FFF);
                BOOL cyrillic = s >= 0x0400 && s <= 0x04FF;
                if (!isCJK && !isDigit && !isLatin && !greek && !cyrillic)
                    rare++;
            } else {
                symbol++;
                if (!STToolScalarIsCommonPunct(s)) weird++;
            }
        }];
    if (!total) return nil;
    // 孤立标点串只保留句读标点（行尾逗号被拆成独立观测）；
    // 纯符号串（©®™°•—*** 等图标误识）整段丢。
    if (!core) {
        static NSString *sentencePunct = nil;
        if (!sentencePunct)
            sentencePunct = @".,!?;:。，、；：？！…";
        BOOL hasSentencePunct = NO;
        for (NSUInteger i = 0; i < text.length; i++) {
            unichar c = [text characterAtIndex:i];
            if ([sentencePunct rangeOfString:
                    [NSString stringWithCharacters:&c length:1]]
                    .location != NSNotFound) {
                hasSentencePunct = YES;
                break;
            }
        }
        if (!hasSentencePunct) return nil;
        if (weird) return nil;
    }
    // 非常规符号占比过半的短串整段丢；长串只剔非常规字符保正文。
    if (weird * 2 >= total && total <= 6) return nil;
    if (weird && total > 6) {
        NSMutableString *stripped = [NSMutableString string];
        [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
            options:NSStringEnumerationByComposedCharacterSequences
            usingBlock:^(NSString *seq, NSRange range, NSRange enclosing,
                         BOOL *stop) {
                uint32_t s = [seq characterAtIndex:0];
                BOOL isCore = STToolScalarIsCJK(s) ||
                    (s <= 0xFFFF &&
                     [alnum characterIsMember:(unichar)s]);
                if (isCore || s == ' ' || STToolScalarIsCommonPunct(s))
                    [stripped appendString:seq];
            }];
        text = [stripped stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!text.length) return nil;
    }
    if (confidence < 0.30f && total <= 4 && weird &&
        symbol * 2 >= total && weird * 2 >= symbol)
        return nil; // 低置信且非常规符号过半碎片；常用标点不参与
    if (!cjk && !digit) {
        // 单拉丁字母低置信多为图标误识（I/a 是真词保留）。
        if (confidence < 0.35f && total == 1 && latin == 1 &&
            onlyScalar != 'I' && onlyScalar != 'a')
            return nil;
        // 无元音短拉丁碎片（xk/qz）；全大写缩写（TV/ID）保留。
        if (confidence < 0.25f && total <= 3 && latin == total &&
            !vowel && ![text isEqualToString:text.uppercaseString])
            return nil;
        // 单个生僻文字母低置信（表情误识常见形态）。
        if (confidence < 0.35f && total == 1 && rare == 1)
            return nil;
    }
    return text;
}

// 同句折行合并：聊天气泡/正文一句话被宽度折成两行时，Vision
// 给两个观测行，旧版逐行 \n 拼，复制下来一句话中间带换行。
// 按几何判折行：行距近（无空行分隔）、字高相近、续行左缘与
// 上行对齐、上行是长行且右缘不短于续行（填满栏宽）、上行
// 没句末标点、续行不是列表项。列表短行（套壳功能等）上行
// 宽度不足六个字高，不并；真段落有空行/句号，不并。
static BOOL STToolLineEndsSentence(NSString *t) {
    NSString *x = [t stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    while (x.length) {
        unichar c = [x characterAtIndex:x.length - 1];
        if (c == '"' || c == '\'' || c == 0x201D || c == 0x2019 ||
            c == ')' || c == 0xFF09 || c == ']' || c == 0x300D ||
            c == 0x300F) { x = [x substringToIndex:x.length - 1]; continue; }
        return c == 0x3002 || c == 0xFF01 || c == 0xFF1F ||
               c == '!' || c == '?' || c == 0xFF1B || c == ';' ||
               c == 0x2026 || c == '.';
    }
    return YES;
}
static BOOL STToolLineStartsListItem(NSString *t) {
    NSString *x = [t stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    if (!x.length) return YES;
    unichar c = [x characterAtIndex:0];
    if (c == 0x2022 || c == 0x00B7 || c == '-' || c == '*' ||
        c == 0x25AA || c == 0x2013) return YES;
    if (c >= '0' && c <= '9') {
        NSUInteger i = 0;
        while (i < x.length) {
            unichar d = [x characterAtIndex:i];
            if (d < '0' || d > '9') break;
            i++;
        }
        if (i < x.length) {
            unichar d = [x characterAtIndex:i];
            if (d == '.' || d == 0x3001 || d == ')' || d == 0xFF09)
                return YES;
        }
    }
    return NO;
}
// 英文短语短行（Shell function / Watermark function 这类
// 列表项）：两三个词、纯拉丁字母，宽度虽够六个字高（英文
// 字母窄），但它没填满栏宽、不是折行，绝不能与下一行并。
// 真折行的英文上一行是整句长行，词数远多于三个；中文行
// 无空格分词且含汉字，不受此判影响。
static BOOL STToolLineIsShortPhrase(NSString *t) {
    NSUInteger latin = 0, cjk = 0;
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) latin++;
        else if (c >= 0x4E00 && c <= 0x9FFF) cjk++;
    }
    if (!latin || cjk) return NO;
    NSArray<NSString *> *words = [t componentsSeparatedByCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    NSUInteger count = 0;
    for (NSString *w in words) if (w.length) count++;
    return count <= 3;
}
// 韩文靠空格分词（与中文/日文不同）：折行合并、同行碎片拼接、
// 空格过滤都必须把谚文当拉丁词字处理，否则词间空格全丢、
// 整句粘成一串。谚文音节+字母+兼容字母+半角字母全算。
static BOOL STToolIsHangulChar(unichar c) {
    return (c >= 0xAC00 && c <= 0xD7A3) || // 谚文音节
           (c >= 0x1100 && c <= 0x11FF) || // 谚文字母
           (c >= 0x3130 && c <= 0x318F) || // 兼容字母
           (c >= 0xA960 && c <= 0xA97F) || // 扩展字母 A
           (c >= 0xD7B0 && c <= 0xD7FF) || // 扩展字母 B
           (c >= 0xFFA0 && c <= 0xFFDC);   // 半角字母
}
static BOOL STToolIsSpacedWordChar(unichar c) {
    return (c >= '0' && c <= '9') ||
           (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
           STToolIsHangulChar(c);
}
static NSString *STToolJoinWrapped(NSString *a, NSString *b) {
    if ([a hasSuffix:@"-"] && a.length > 1) {
        unichar p = [a characterAtIndex:a.length - 2];
        unichar n = b.length ? [b characterAtIndex:0] : 0;
        BOOL pl = (p >= 'a' && p <= 'z') || (p >= 'A' && p <= 'Z');
        BOOL nl = (n >= 'a' && n <= 'z') || (n >= 'A' && n <= 'Z');
        if (pl && nl)
            return [[a substringToIndex:a.length - 1]
                    stringByAppendingString:b];
    }
    unichar last = a.length ? [a characterAtIndex:a.length - 1] : 0;
    unichar first = b.length ? [b characterAtIndex:0] : 0;
    // 拉丁/数字/谚文两侧折行处原本是词间空格，合并补回；
    // 中文/假名直接连（本无空格）。
    if (STToolIsSpacedWordChar(last) && STToolIsSpacedWordChar(first))
        return [a stringByAppendingFormat:@" %@", b];
    return [a stringByAppendingString:b];
}

// 识别结果质量统计：观测数/平均置信/谚文假名字数/非空总字数。
// 主路中文排第一，苹果文档明说中文只能再配英文，韩/日/泰等
// 排在中文后面的语种实际进不了脚本模型（韩文整屏报未识别到
// 文字实证），故主路空结果或低置信时要补跑探针路（见 STToolOCR）。
static void STToolOCRStats(VNRecognizeTextRequest *request,
                           NSUInteger *obsCount, float *avgConf,
                           NSUInteger *scriptChars,
                           NSUInteger *totalChars,
                           NSUInteger *kanaChars,
                           NSUInteger *hangulChars) {
    NSUInteger obs = 0, script = 0, total = 0;
    NSUInteger kana = 0, hangul = 0;
    double confSum = 0;
    for (VNRecognizedTextObservation *o in request.results ?: @[]) {
        VNRecognizedText *top = [o topCandidates:1].firstObject;
        if (!top.string.length || top.confidence < 0.05f) continue;
        NSString *cleaned = STToolFilteredOCRString(top.string,
                                                    top.confidence);
        if (!cleaned.length) continue;
        obs++;
        confSum += top.confidence;
        for (NSUInteger i = 0; i < cleaned.length; i++) {
            unichar c = [cleaned characterAtIndex:i];
            if (c == ' ' || c == '\n' || c == '\t') continue;
            total++;
            // 谚文音节 + 平假名/片假名：探针路认对脚本的硬证据。
            // 分开计数：主路只认出零星假名/谚文（占比远低于真
            // 日/韩文）说明中文模型在硬读外文，须按对应语种探针。
            if (c >= 0xAC00 && c <= 0xD7A3) { script++; hangul++; }
            else if (c >= 0x3040 && c <= 0x30FF) { script++; kana++; }
        }
    }
    *obsCount = obs;
    *avgConf = obs ? (float)(confSum / obs) : 0;
    *scriptChars = script;
    *totalChars = total;
    if (kanaChars) *kanaChars = kana;
    if (hangulChars) *hangulChars = hangul;
}


// 文本里假名/谚文字数（探针按行替换的实证计数）。
static NSUInteger STToolScriptCount(NSString *text, BOOL kana) {
    NSUInteger n = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (kana ? (c >= 0x3040 && c <= 0x30FF)
                 : (c >= 0xAC00 && c <= 0xD7A3)) n++;
    }
    return n;
}

// 文本里汉字/拉丁字母数（探针采用门对照被替换主路行用）。
static NSUInteger STToolHanCount(NSString *text) {
    NSUInteger n = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= 0x4E00 && c <= 0x9FFF) n++;
    }
    return n;
}
static NSUInteger STToolLatinCount(NSString *text) {
    NSUInteger n = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) n++;
    }
    return n;
}

// 日文探针把中文/拉丁行硬读成假名时的典型乱码形态：长音符
// 连排（ーー）或一串里三个以上长音符（真机「iPhone 储存
// 空间」被读成「ハナーーームと」）。真日文行几乎不会这样，
// 探针行命中即丢，不进采用判定；主路结果不走此过滤。
static BOOL STToolKanaGarbage(NSString *text) {
    NSUInteger choon = 0;
    BOOL prevChoon = NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        BOOL isChoon = [text characterAtIndex:i] == 0x30FC;
        if (isChoon) {
            if (prevChoon) return YES;
            if (++choon >= 3) return YES;
        }
        prevChoon = isChoon;
    }
    return NO;
}

// 观测 -> 组装条目 {t, box}：清洗文本+几何框。transform 为
// 条目所在图在整图中的归一化区域（裁剪探针回映射用），整图
// 传 (0,0,1,1)。组装只认条目不认观测对象，探针裁剪路才能
// 把日文行条目拼回主路结果（观测 boundingBox 只读改不了）。
static NSMutableArray<NSDictionary *> *STToolOCRItems(
    VNRecognizeTextRequest *request, CGRect transform) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSUInteger dropped = 0;
    for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        // 置信度只滤极低垃圾（<0.05 多为噪点误识），口径同旧组装。
        if (!top.string.length || top.confidence < 0.05f) continue;
        NSString *cleaned = STToolFilteredOCRString(top.string,
                                                    top.confidence);
        if (!cleaned.length) {
            dropped++;
            STToolLog(@"ocr drop gibberish conf=%.2f text=%@",
                      top.confidence, top.string);
            continue;
        }
        CGRect b = obs.boundingBox;
        CGRect mapped = CGRectMake(
            transform.origin.x + b.origin.x * transform.size.width,
            transform.origin.y + b.origin.y * transform.size.height,
            b.size.width * transform.size.width,
            b.size.height * transform.size.height);
        [items addObject:@{@"t": cleaned,
            @"box": [NSValue valueWithCGRect:mapped]}];
    }
    if (dropped)
        STToolLog(@"ocr gibberish dropped=%lu kept=%lu",
                  (unsigned long)dropped, (unsigned long)items.count);
    return items;
}

// 行是否以汉字/假名/谚文为主（折行合并放宽判据用）。
static BOOL STToolLineIsCJKish(NSString *t) {
    NSUInteger cjk = 0, total = 0;
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if (c == ' ' || c == '\t') continue;
        total++;
        if ((c >= 0x4E00 && c <= 0x9FFF) ||
            (c >= 0x3040 && c <= 0x30FF) ||
            (c >= 0xAC00 && c <= 0xD7A3)) cjk++;
    }
    return total && cjk * 2 >= total;
}

// 探针路：目标语种排第一（脚本模型由首位语种决定）+ 英文兜底。
// 该语种在当前 revision 不支持（如 iOS 15 rev2 无韩/日）返回 nil。
static VNRecognizeTextRequest *STToolOCRProbe(CGImageRef cgImage,
                                              NSString *spec,
                                              NSString *wantPrefix,
                                              NSUInteger revision,
                                              BOOL rev3) {
    NSArray<NSString *> *langs =
        STToolSupportedLanguages(spec, revision);
    if (!langs.count ||
        ![langs.firstObject hasPrefix:wantPrefix])
        return nil;
    VNRecognizeTextRequest *probe =
        [[VNRecognizeTextRequest alloc] init];
    STToolKeepAlive(probe);
    probe.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    probe.revision = revision;
    probe.recognitionLanguages = langs;
    // 日/韩探针开语言修正：假名/谚文靠上下文定词（は/が/を、
    // 词尾活用），关修正时逐字硬读错字多；探针只在有脚本实证
    // 或主路为空时跑、且有采用门槛，不会把中文专名修正掉。
    probe.usesLanguageCorrection =
        [wantPrefix isEqualToString:@"ja"] ||
        [wantPrefix isEqualToString:@"ko"];
    if ([probe respondsToSelector:@selector(setMinimumTextHeight:)])
        ((void (*)(id, SEL, float))objc_msgSend)(probe,
            @selector(setMinimumTextHeight:), 0.01f);
    if ([probe respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(probe,
            @selector(setUsesCPUOnly:), NO);
    if (rev3 && [probe respondsToSelector:
            @selector(setAutomaticallyDetectsLanguage:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(probe,
            @selector(setAutomaticallyDetectsLanguage:), NO);
    NSString *label = [NSString stringWithFormat:@"ocr probe %@",
        langs.firstObject];
    if (!STToolPerform(label, STToolHandler(cgImage), probe))
        return nil;
    return probe;
}

// boxes=YES 时结果为 JSON 数组 [{t,x,y,w,h}]（Vision 归一化
// 坐标，原点左下），供底部全屏翻译原位覆盖；NO 时纯文本。
static void STToolOCR(NSString *imagePath, NSString *language,
                      NSString *resultPath, BOOL boxes) {
    NSDate *ocrStarted = [NSDate date];
    CGImageRef cgImage = STToolLoadImageScaled(imagePath, NO, 2560);
    double decodeMs = -ocrStarted.timeIntervalSinceNow * 1000.0;
    if (!cgImage) {
        STToolFail(resultPath, @"图片读取失败");
        return;
    }
    // iOS 16+ revision 3（中文模型质变），15 用 revision 2。
    BOOL rev3 = [NSProcessInfo.processInfo
        isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
    NSUInteger revision = rev3 ? VNRecognizeTextRequestRevision3
                               : VNRecognizeTextRequestRevision2;
    NSArray<NSString *> *langs = STToolSupportedLanguages(
        language.length ? language : @"zh-Hans,en-US", revision);
    NSString *lang = [langs componentsJoinedByString:@","];
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    STToolKeepAlive(request);
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.revision = revision;
    // 多语言混排按优先级：简中>英文>越南语>繁中，韩/日等靠
    // 探针（韩>日>泰>俄>阿）。简中在前防拉丁模型抢中文，英文
    // 紧随优先，越南语认带声调拉丁字；单选档所选第一+中英兜底，
    // 规格由客户端 STDaemonLanguage 组装。
    request.recognitionLanguages = langs;
    // 关语言修正：截图是 UI 文案/专名/数字/中英混排，语言模型
    // 会把生僻字、英文、代码「修正」成常见词，是错字来源之一；
    // 截图 OCR 要的是原样转录。Clippa 不设此项（默认开），
    // Snapper3 把它做成开关（ocrLanguageCorrection）。
    request.usesLanguageCorrection = NO;
    // minimumTextHeight 默认 1/32 图高：全屏截图正文约 40/2532
    // ≈0.016，低于默认门槛会被整行丢弃（报未识别到文字）。
    // 压到 0.01（约 25px）让小字进观测；再低（旧 0.008）会把
    // 图标纹理/噪点也捞进来误识，噪点另靠置信度过滤。
    if ([request respondsToSelector:@selector(setMinimumTextHeight:)])
        ((void (*)(id, SEL, float))objc_msgSend)(request,
            @selector(setMinimumTextHeight:), 0.01f);
    // Clippa 普通 OCR（非 blocks）设 usesCPUOnly=YES：完全绕开
    // ANE，CPU 识别截图尺寸足够，且无 ANE dealloc 崩溃面。
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), NO);
    // 语言已由 STToolSupportedLanguage 映射到支持表原样字符串
    // （结果缓存），不再每请求查实例支持表，省一次模型侧查询。
    STToolLog(@"ocr config rev=%lu level=accurate lang=%@ ane=on",
              (unsigned long)revision, lang);
    // automaticallyDetectsLanguage 仅 revision3 有（iOS 16+）：
    // rev2 上不存在该属性，靠 recognitionLanguages 手动塞语种。
    // 保持关闭：自动检测会让英文模型抢走中文（拉丁乱码实证）。
    if (rev3 && [request respondsToSelector:
            @selector(setAutomaticallyDetectsLanguage:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setAutomaticallyDetectsLanguage:), NO);
    BOOL performed = STToolPerform(@"ocr", STToolHandler(cgImage),
                                   request);
    if (!performed) {
        STToolLog(@"ocr perform failed rev=%lu lang=%@ footprintMB=%lld",
                  (unsigned long)revision, lang, STToolFootprintMB());
        CGImageRelease(cgImage);
        STToolFail(resultPath, @"系统 Vision 识别失败，请重试");
        return;
    }
    STToolLog(@"ocr perform ok rawObs=%lu",
              (unsigned long)(request.results ?: @[]).count);
    if (!(request.results ?: @[]).count) {
        // 零观测重试一次：同多语言列表、关语言修正、
        // minimumTextHeight=0，仍单路 CGImage + CPU-only。
        STToolLog(@"ocr zero obs, retry alt config");
        VNRecognizeTextRequest *retry = [[VNRecognizeTextRequest alloc] init];
        STToolKeepAlive(retry);
        retry.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        retry.recognitionLanguages = langs;
        retry.usesLanguageCorrection = NO;
        if ([retry respondsToSelector:@selector(setMinimumTextHeight:)])
            ((void (*)(id, SEL, float))objc_msgSend)(retry,
                @selector(setMinimumTextHeight:), 0.0f);
        if ([retry respondsToSelector:@selector(setUsesCPUOnly:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(retry,
                @selector(setUsesCPUOnly:), NO);
        BOOL retryOK = STToolPerform(@"ocr zero-retry dual-lang",
                                     STToolHandler(cgImage), retry);
        if (retryOK && (retry.results ?: @[]).count)
            request = retry;
    }
    // 探针路：主路中文首位，韩/日等排后面的语种进不了脚本模型，
    // 整屏韩文会被中文模型吞成零观测或低置信乱字；日文更隐蔽：
    // 汉字部分认得对、假名只认出零星几个（如「の」），其余假名
    // 被硬读成形近汉字，平均置信还不低——真日文假名占比通常
    // 三成以上，主路假名占比不足三成即是中文模型硬读的证据。
    // 触发：空结果 / 平均置信 <0.60 / 假名或谚文占比不足三成。
    // 正常中文无假名谚文且置信高，不触发，速度不受影响；中文
    // 偶含假名引用时只多跑一趟对应探针，采用门槛守住不误换。
    // 空结果时同理补泰/俄/阿拉伯（同为中文后排不进模型的一类）。
    NSMutableArray<NSDictionary *> *splicedItems = nil;
    BOOL primaryEmpty = NO;
    {
        NSUInteger obs = 0, script = 0, total = 0;
        NSUInteger kana = 0, hangul = 0;
        float avgConf = 0;
        STToolOCRStats(request, &obs, &avgConf, &script, &total,
                       &kana, &hangul);
        BOOL empty = (obs == 0 || total == 0);
        primaryEmpty = empty;
        BOOL partialKana = kana > 0 && kana * 10 < total * 3;
        BOOL partialHangul = hangul > 0 && hangul * 10 < total * 3;
        BOOL partialScript = partialKana || partialHangul;
        // 长文已成段（>=40 字）且置信不算崩（>=0.35）、又无假名/
        // 谚文实证时不探针：英文长段主路置信常在 0.4-0.6，原先
        // <0.60 就整图重跑韩+日两趟 Accurate，耗时翻三倍还不采用。
        // 真韩文整屏主路为空、真日文有零星假名，仍走 empty/
        // partialScript 触发，不受此门影响。
        BOOL lowConf = avgConf < 0.60f &&
            !(total >= 40 && avgConf >= 0.35f);
        if (empty || lowConf || partialScript) {
            // 有假名/谚文实证时不再整图探针：多语种整页里日文
            // 只占一段，整图探针的假名占比被中英文字数稀释，
            // 过不了采用门槛，日文段就留在中文模型硬读版（假名
            // 变形近汉字）；且整图多跑一趟 Accurate 很慢。改只
            // 裁实证行所在横带跑对应语种探针（图小、快），探针
            // 行按几何拼回主路、只替换实证行，中英段不动。单
            // 独日文时横带即全图，整段换日文模型读。
            BOOL cropAttempted = NO;
            if (partialScript && !empty) {
                NSMutableArray<NSDictionary *> *items =
                    STToolOCRItems(request, CGRectMake(0, 0, 1, 1));
                BOOL didSplice = NO;
                // 整页汉字数：中文占优页里零星假名多半是误识，
                // 探针采用门要拿它跟被替换行对照（见下）。
                NSUInteger pageHan = 0;
                for (NSDictionary *item in items)
                    pageHan += STToolHanCount(item[@"t"]);
                // 探针定序韩>日，与整图/缺段探针一致；带英文
                // 兜底同整图探针，免纯日/韩模型把 iPhone 等
                // 拉丁词硬读成假名/谚文。
                NSArray<NSArray *> *scriptSpecs = @[
                    @[@"ko-KR,en-US", @"ko", @(partialHangul)],
                    @[@"ja-JP,en-US", @"ja", @(partialKana)]];
                for (NSArray *spec in scriptSpecs) {
                    if (![spec[2] boolValue]) continue;
                    BOOL isKana = [spec[1] isEqualToString:@"ja"];
                    // 实证行按纵向间隙分簇：两段日文中间隔着
                    // 中文段时分开裁，免中间段被探针行替换。
                    NSMutableArray<NSDictionary *> *evItems =
                        [NSMutableArray array];
                    for (NSDictionary *item in items) {
                        NSUInteger n = STToolScriptCount(item[@"t"],
                                                         isKana);
                        if (n) [evItems addObject:@{
                            @"box": item[@"box"], @"n": @(n)}];
                    }
                    [evItems sortUsingComparator:
                        ^NSComparisonResult(NSDictionary *a,
                                           NSDictionary *b) {
                        CGFloat ay = CGRectGetMaxY(
                            [a[@"box"] CGRectValue]);
                        CGFloat by = CGRectGetMaxY(
                            [b[@"box"] CGRectValue]);
                        return ay > by ? NSOrderedAscending
                                       : NSOrderedDescending;
                    }];
                    NSMutableArray<NSDictionary *> *clusters =
                        [NSMutableArray array];
                    CGRect curBox = CGRectNull;
                    NSUInteger curScript = 0;
                    CGFloat curH = 0, prevMinY = 0;
                    for (NSDictionary *ev in evItems) {
                        CGRect b = [ev[@"box"] CGRectValue];
                        CGFloat gap = prevMinY - CGRectGetMaxY(b);
                        if (!CGRectIsNull(curBox) &&
                            gap > MAX(curH, b.size.height) * 2.0) {
                            [clusters addObject:@{
                                @"box": [NSValue valueWithCGRect:curBox],
                                @"script": @(curScript),
                                @"lineH": @(curH)}];
                            curBox = CGRectNull;
                            curScript = 0;
                            curH = 0;
                        }
                        curBox = CGRectIsNull(curBox) ? b
                            : CGRectUnion(curBox, b);
                        curScript += [ev[@"n"] unsignedIntegerValue];
                        curH = MAX(curH, b.size.height);
                        prevMinY = CGRectGetMinY(b);
                    }
                    if (!CGRectIsNull(curBox))
                        [clusters addObject:@{
                            @"box": [NSValue valueWithCGRect:curBox],
                            @"script": @(curScript),
                            @"lineH": @(curH)}];
                    for (NSDictionary *cluster in clusters) {
                    CGRect evidence =
                        [cluster[@"box"] CGRectValue];
                    NSUInteger evScript =
                        [cluster[@"script"] unsignedIntegerValue];
                    CGFloat evLineH =
                        [cluster[@"lineH"] doubleValue];
                    if (evLineH <= 0) continue;
                    // 中文占优页（汉字>=15）里假名实证不足 3 个
                    // 多半是图标/笔画误识，不值得拿日文模型去
                    // 硬读邻行——探针制造的纯假名行旧采用门只
                    // 看自身占比、照样过门替换正确中文行（真机
                    // 「iPhone 储存空间」变假名乱码）。真日文段
                    // 主路至少认出数个假名，不受此门影响。标
                    // cropAttempted 免转走整图探针把整页硬读。
                    if (isKana && pageHan >= 15 && evScript < 3) {
                        cropAttempted = YES;
                        STToolLog(@"ocr crop probe ja skipped weak "
                                  @"evidence=%lu pageHan=%lu",
                                  (unsigned long)evScript,
                                  (unsigned long)pageHan);
                        continue;
                    }
                    // 裁剪带放宽到上下约三行：混排页主路常只认出
                    // 日/韩段中间一行、邻行被吞或硬读成形近汉字，
                    // 只裁实证行救不回整段（真机日文只剩一行实证）。
                    CGFloat padY = evLineH * 4.6;
                    CGFloat cropY = MAX(0, evidence.origin.y - padY);
                    CGFloat cropTop = MIN(1,
                        CGRectGetMaxY(evidence) + padY);
                    CGRect crop = CGRectMake(0, cropY, 1,
                                             cropTop - cropY);
                    size_t imgW = CGImageGetWidth(cgImage);
                    size_t imgH = CGImageGetHeight(cgImage);
                    // Vision 框原点左下，CGImage 裁剪原点左上。
                    CGRect pix = CGRectMake(0,
                        (1.0 - cropTop) * (CGFloat)imgH,
                        (CGFloat)imgW, crop.size.height * (CGFloat)imgH);
                    CGImageRef cropImg =
                        CGImageCreateWithImageInRect(cgImage, pix);
                    if (!cropImg) continue;
                    VNRecognizeTextRequest *probe = STToolOCRProbe(
                        cropImg, spec[0], spec[1], revision, rev3);
                    CGImageRelease(cropImg);
                    if (!probe) continue;
                    cropAttempted = YES;
                    NSMutableArray<NSDictionary *> *kept =
                        [NSMutableArray array];
                    NSUInteger keptScript = 0, keptTotal = 0;
                    CGFloat evLo = evidence.origin.y - evLineH * 0.35;
                    CGFloat evHi = CGRectGetMaxY(evidence) +
                                   evLineH * 0.35;
                    for (NSDictionary *item in
                             STToolOCRItems(probe, crop)) {
                        // 假名乱码行（长音连排）是探针硬读中
                        // 文/拉丁行的产物，直接丢不参与采用。
                        if (isKana && STToolKanaGarbage(item[@"t"]))
                            continue;
                        CGRect b = [item[@"box"] CGRectValue];
                        CGFloat cy = CGRectGetMidY(b);
                        // 实证横带内的探针行全收；横带外只收脚本
                        // 实证强的行（假名/谚文>=4 且占比>=三成，
                        // 是被主路吞掉的同段邻行），裁剪垫边带进
                        // 的中文邻段被探针硬读时脚本占比低，不收。
                        if (cy < evLo || cy > evHi) {
                            NSUInteger ls = STToolScriptCount(
                                item[@"t"], isKana);
                            NSUInteger lt = 0;
                            for (NSUInteger i = 0;
                                 i < [item[@"t"] length]; i++) {
                                unichar c = [item[@"t"]
                                    characterAtIndex:i];
                                if (c != ' ' && c != '\t') lt++;
                            }
                            if (ls < 4 || ls * 10 < lt * 3) continue;
                        }
                        [kept addObject:item];
                        keptScript += STToolScriptCount(item[@"t"],
                                                        isKana);
                        for (NSUInteger i = 0;
                             i < [item[@"t"] length]; i++) {
                            unichar c = [item[@"t"]
                                characterAtIndex:i];
                            if (c != ' ' && c != '\t') keptTotal++;
                        }
                    }
                    STToolLog(@"ocr crop probe %@ kept=%lu script=%lu "
                              @"total=%lu evidenceScript=%lu",
                              spec[1], (unsigned long)kept.count,
                              (unsigned long)keptScript,
                              (unsigned long)keptTotal,
                              (unsigned long)evScript);
                    // 采用门：探针行脚本占比 >=15% 且脚本字数不
                    // 低于主路实证八成。旧门要求严格多于实证：
                    // 主路已把中间一行认对时探针同数即被拒，邻
                    // 行整段救不回（真机实证）。同数时换探针版
                    // 也不亏（同语种模型读的）；中文偶含假名引
                    // 用时占比门仍守住不误换。
                    if (keptScript < 2 ||
                        keptScript * 20 < keptTotal * 3 ||
                        keptScript * 5 < evScript * 4)
                        continue;
                    NSMutableArray<NSDictionary *> *next =
                        [NSMutableArray array];
                    NSUInteger replacedHan = 0, replacedLatin = 0;
                    for (NSDictionary *item in items) {
                        CGRect b = [item[@"box"] CGRectValue];
                        BOOL replaced = NO;
                        for (NSDictionary *k in kept) {
                            CGRect kb = [k[@"box"] CGRectValue];
                            CGFloat vOver =
                                MIN(CGRectGetMaxY(b),
                                    CGRectGetMaxY(kb)) -
                                MAX(CGRectGetMinY(b),
                                    CGRectGetMinY(kb));
                            CGFloat hOver =
                                MIN(CGRectGetMaxX(b),
                                    CGRectGetMaxX(kb)) -
                                MAX(CGRectGetMinX(b),
                                    CGRectGetMinX(kb));
                            CGFloat minH = MIN(b.size.height,
                                               kb.size.height);
                            if (minH > 0 && vOver > minH * 0.5 &&
                                hOver > 0) {
                                replaced = YES;
                                break;
                            }
                        }
                        if (!replaced) [next addObject:item];
                        else {
                            replacedHan += STToolHanCount(item[@"t"]);
                            replacedLatin +=
                                STToolLatinCount(item[@"t"]);
                        }
                    }
                    // 对照门：旧采用门只看探针行自身脚本占比，
                    // 日文模型把正确中文行硬读成纯假名时占比
                    // 反而拉满、照样替换（真机「iPhone 储存
                    // 空间」变纯假名乱码、其余行全对）。被替换
                    // 主路行有拉丁词而探针行拉丁全丢，或中文
                    // 占优页里被替换行是扎实汉字行而探针行纯
                    // 假名无汉字无拉丁，即判定制造乱码、整簇
                    // 拒绝保留主路。真日文段探针行带汉字或
                    // 拉丁、被替换行是主路硬读的形近汉字，不
                    // 命中此门。韩文现代文本本就纯谚文，不设。
                    if (isKana) {
                        NSUInteger keptHan = 0, keptLatin = 0;
                        for (NSDictionary *k in kept) {
                            keptHan += STToolHanCount(k[@"t"]);
                            keptLatin += STToolLatinCount(k[@"t"]);
                        }
                        if ((replacedLatin >= 3 && !keptLatin) ||
                            (pageHan >= 15 && replacedHan >= 4 &&
                             !keptHan && !keptLatin)) {
                            STToolLog(@"ocr crop probe ja rejected "
                                      @"manufactured replacedHan=%lu "
                                      @"replacedLatin=%lu keptHan=%lu "
                                      @"keptLatin=%lu pageHan=%lu",
                                      (unsigned long)replacedHan,
                                      (unsigned long)replacedLatin,
                                      (unsigned long)keptHan,
                                      (unsigned long)keptLatin,
                                      (unsigned long)pageHan);
                            continue;
                        }
                    }
                    [next addObjectsFromArray:kept];
                    items = next;
                    didSplice = YES;
                    }
                }
                if (didSplice) splicedItems = items;
            }
            // 裁剪探针已跑过就不再整图重跑同一模型（慢且采用
            // 口径已被裁剪路覆盖）；没跑成（裁图/探针失败）或
            // 无实证（空/低置信）才走整图探针。
            if (!splicedItems && !cropAttempted) {
            NSArray<NSArray<NSString *> *> *probes;
            if (empty)
                probes = @[@[@"ko-KR,en-US", @"ko"],
                           @[@"ja-JP,en-US", @"ja"],
                           @[@"th-TH,en-US", @"th"],
                           @[@"ru-RU,en-US", @"ru"],
                           @[@"ar-SA,en-US", @"ar"]];
            else if (partialKana && !partialHangul)
                probes = @[@[@"ja-JP,en-US", @"ja"]];
            else if (partialHangul && !partialKana)
                probes = @[@[@"ko-KR,en-US", @"ko"]];
            else
                probes = @[@[@"ko-KR,en-US", @"ko"],
                           @[@"ja-JP,en-US", @"ja"]];
            // 已有零星假名/谚文实证时采用门槛降到 15%（汉字多
            // 的日文假名占比本就可能低于三成）；无实证靠低置信
            // 触发的仍须三成，防探针把中文误读成日韩字。
            NSUInteger adoptNum = 3;
            NSUInteger adoptDen = partialScript ? 20 : 10;
            VNRecognizeTextRequest *best = nil;
            NSUInteger bestScript = 0, bestTotal = 0;
            float bestConf = 0;
            for (NSArray<NSString *> *spec in probes) {
                VNRecognizeTextRequest *probe = STToolOCRProbe(
                    cgImage, spec[0], spec[1], revision, rev3);
                if (!probe) continue;
                NSUInteger pObs = 0, pScript = 0, pTotal = 0;
                NSUInteger pKana = 0, pHangul = 0;
                float pConf = 0;
                STToolOCRStats(probe, &pObs, &pConf,
                               &pScript, &pTotal, &pKana, &pHangul);
                STToolLog(@"ocr probe %@ obs=%lu conf=%.2f "
                          @"script=%lu kana=%lu hangul=%lu total=%lu",
                          spec[1], (unsigned long)pObs, pConf,
                          (unsigned long)pScript,
                          (unsigned long)pKana,
                          (unsigned long)pHangul,
                          (unsigned long)pTotal);
                if (!pObs || !pTotal) continue;
                // 韩/日探针须有对应脚本硬证据（日探针数假名、
                // 韩探针数谚文，不混算）；泰/俄/阿探针只在主路
                // 为空时跑，有结果即可候选。
                BOOL isJa = [spec[1] isEqualToString:@"ja"];
                BOOL isKo = [spec[1] isEqualToString:@"ko"];
                NSUInteger matchScript = isJa ? pKana
                                       : isKo ? pHangul : pScript;
                if ((isJa || isKo) &&
                    (matchScript < 2 ||
                     matchScript * adoptDen < pTotal * adoptNum))
                    continue;
                if (!best || matchScript > bestScript ||
                    (matchScript == bestScript && pConf > bestConf)) {
                    best = probe;
                    bestScript = matchScript;
                    bestTotal = pTotal;
                    bestConf = pConf;
                }
                // 已认出占优脚本就停，免白跑后面几路。
                if (bestScript >= 2 &&
                    bestScript * adoptDen >= bestTotal * adoptNum)
                    break;
            }
            if (best) {
                STToolLog(@"ocr probe adopted script=%lu total=%lu "
                          @"conf=%.2f (primary obs=%lu conf=%.2f "
                          @"kana=%lu hangul=%lu total=%lu)",
                          (unsigned long)bestScript,
                          (unsigned long)bestTotal, bestConf,
                          (unsigned long)obs, avgConf,
                          (unsigned long)kana,
                          (unsigned long)hangul,
                          (unsigned long)total);
                request = best;
            }
            }
        }
    }

    // 缺段探针：混排页里韩文段被中文模型整段吞掉时主路零谚文
    // 实证、置信还高，partialScript/lowConf 全不触发，整段就
    // 丢了（真机韩文整段丢失实证）。被吞段在版面里留一个远
    // 大于段距的纵向空带：找行带之间 >3.2 倍行高（边缘
    // >4.5 倍）的空带，裁带跑韩/日探针，只收脚本实证强的行
    // 拼回。空带是图片/卡片间距时探针认不出脚本行、整带丢
    // 弃，只多花两趟小图识别；最多探最大的两个空带封顶耗时。
    if (!primaryEmpty) {
        NSMutableArray<NSDictionary *> *baseItems = splicedItems ?:
            STToolOCRItems(request, CGRectMake(0, 0, 1, 1));
        NSMutableArray<NSNumber *> *heights = [NSMutableArray array];
        for (NSDictionary *item in baseItems) {
            CGFloat h = [item[@"box"] CGRectValue].size.height;
            if (h > 0) [heights addObject:@(h)];
        }
        [heights sortUsingComparator:^NSComparisonResult(
            NSNumber *a, NSNumber *b) { return [a compare:b]; }];
        CGFloat medianH = heights.count
            ? heights[heights.count / 2].doubleValue : 0;
        if (baseItems.count >= 4 && medianH > 0) {
            // 行带合并：纵向重叠过半的条目并成一条带。
            NSMutableArray<NSDictionary *> *sorted =
                [baseItems mutableCopy];
            [sorted sortUsingComparator:^NSComparisonResult(
                NSDictionary *a, NSDictionary *b) {
                CGFloat ay = CGRectGetMaxY([a[@"box"] CGRectValue]);
                CGFloat by = CGRectGetMaxY([b[@"box"] CGRectValue]);
                return ay > by ? NSOrderedAscending
                               : NSOrderedDescending;
            }];
            NSMutableArray<NSMutableArray<NSNumber *> *> *bands =
                [NSMutableArray array]; // 每带 [lo, hi]
            for (NSDictionary *item in sorted) {
                CGRect b = [item[@"box"] CGRectValue];
                BOOL merged = NO;
                for (NSMutableArray<NSNumber *> *band in bands) {
                    CGFloat lo = band[0].doubleValue;
                    CGFloat hi = band[1].doubleValue;
                    CGFloat over = MIN(hi, CGRectGetMaxY(b)) -
                                   MAX(lo, CGRectGetMinY(b));
                    CGFloat minH = MIN(hi - lo, b.size.height);
                    if (minH > 0 && over > minH * 0.5) {
                        band[0] = @(MIN(lo, CGRectGetMinY(b)));
                        band[1] = @(MAX(hi, CGRectGetMaxY(b)));
                        merged = YES;
                        break;
                    }
                }
                if (!merged)
                    [bands addObject:[@[ @(CGRectGetMinY(b)),
                        @(CGRectGetMaxY(b)) ] mutableCopy]];
            }
            [bands sortUsingComparator:^NSComparisonResult(
                NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
                return a[1].doubleValue > b[1].doubleValue
                    ? NSOrderedAscending : NSOrderedDescending;
            }];
            NSMutableArray<NSArray<NSNumber *> *> *gaps =
                [NSMutableArray array]; // [lo, hi]
            for (NSUInteger i = 0; i + 1 < bands.count; i++) {
                CGFloat gapLo = bands[i + 1][1].doubleValue;
                CGFloat gapHi = bands[i][0].doubleValue;
                if (gapHi - gapLo > medianH * 3.2)
                    [gaps addObject:@[ @(gapLo), @(gapHi) ]];
            }
            if (bands.count) {
                CGFloat topHi = bands.firstObject[1].doubleValue;
                CGFloat botLo = bands.lastObject[0].doubleValue;
                if (1.0 - topHi > medianH * 4.5)
                    [gaps addObject:@[ @(topHi), @1.0 ]];
                if (botLo > medianH * 4.5)
                    [gaps addObject:@[ @0.0, @(botLo) ]];
            }
            [gaps sortUsingComparator:^NSComparisonResult(
                NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
                CGFloat as = a[1].doubleValue - a[0].doubleValue;
                CGFloat bs = b[1].doubleValue - b[0].doubleValue;
                return as > bs ? NSOrderedAscending
                               : NSOrderedDescending;
            }];
            if (gaps.count > 2)
                [gaps removeObjectsInRange:
                    NSMakeRange(2, gaps.count - 2)];
            for (NSArray<NSNumber *> *gap in gaps) {
                CGFloat gapLo = gap[0].doubleValue;
                CGFloat gapHi = gap[1].doubleValue;
                CGFloat cropY = MAX(0, gapLo - medianH * 0.3);
                CGFloat cropTop = MIN(1, gapHi + medianH * 0.3);
                CGRect crop = CGRectMake(0, cropY, 1,
                                         cropTop - cropY);
                size_t imgW = CGImageGetWidth(cgImage);
                size_t imgH = CGImageGetHeight(cgImage);
                CGRect pix = CGRectMake(0,
                    (1.0 - cropTop) * (CGFloat)imgH,
                    (CGFloat)imgW, crop.size.height * (CGFloat)imgH);
                CGImageRef cropImg =
                    CGImageCreateWithImageInRect(cgImage, pix);
                if (!cropImg) continue;
                // 带英文兜底同整图探针，免纯日/韩模型把空带
                // 边缘的拉丁词硬读成假名/谚文拼回。
                NSArray<NSArray<NSString *> *> *gapSpecs = @[
                    @[@"ko-KR,en-US", @"ko"],
                    @[@"ja-JP,en-US", @"ja"]];
                for (NSArray<NSString *> *spec in gapSpecs) {
                    BOOL isKana = [spec[1] isEqualToString:@"ja"];
                    VNRecognizeTextRequest *probe = STToolOCRProbe(
                        cropImg, spec[0], spec[1], revision, rev3);
                    if (!probe) continue;
                    NSMutableArray<NSDictionary *> *kept =
                        [NSMutableArray array];
                    NSUInteger keptScript = 0;
                    for (NSDictionary *item in
                             STToolOCRItems(probe, crop)) {
                        // 假名乱码行（长音连排）是探针硬读中
                        // 文/拉丁行的产物，直接丢不拼回。
                        if (isKana && STToolKanaGarbage(item[@"t"]))
                            continue;
                        CGRect b = [item[@"box"] CGRectValue];
                        CGFloat cy = CGRectGetMidY(b);
                        if (cy < gapLo - medianH * 0.25 ||
                            cy > gapHi + medianH * 0.25)
                            continue;
                        NSUInteger ls = STToolScriptCount(
                            item[@"t"], isKana);
                        NSUInteger lt = 0;
                        for (NSUInteger i = 0;
                             i < [item[@"t"] length]; i++) {
                            unichar c = [item[@"t"]
                                characterAtIndex:i];
                            if (c != ' ' && c != '\t') lt++;
                        }
                        // 只收脚本实证强行：谚文/假名>=4 且占
                        // 比>=四分之一，图片纹理误识进不来。
                        if (ls < 4 || ls * 4 < lt) continue;
                        [kept addObject:item];
                        keptScript += ls;
                    }
                    STToolLog(@"ocr gap probe %@ kept=%lu script=%lu "
                              @"gap=%.3f-%.3f medianH=%.3f",
                              spec[1], (unsigned long)kept.count,
                              (unsigned long)keptScript,
                              gapLo, gapHi, medianH);
                    if (!kept.count || keptScript < 6) continue;
                    // 中文占优页的分组空带（设置页卡片间距等）
                    // 也会触发缺段探针，日文模型把空带边缘的
                    // 中文行硬读成纯假名时脚本数照样过门拼回
                    // 替换正确行。整页汉字>=15 且探针行纯假名
                    // 无汉字无拉丁即判定制造乱码不拼回；真被
                    // 吞的日文段探针行带汉字，不命中。韩文现
                    // 代文本本就纯谚文，不设此门。
                    if (isKana) {
                        NSUInteger baseHan = 0;
                        for (NSDictionary *item in baseItems)
                            baseHan += STToolHanCount(item[@"t"]);
                        NSUInteger keptHan = 0, keptLatin = 0;
                        for (NSDictionary *k in kept) {
                            keptHan += STToolHanCount(k[@"t"]);
                            keptLatin += STToolLatinCount(k[@"t"]);
                        }
                        if (baseHan >= 15 && !keptHan && !keptLatin) {
                            STToolLog(@"ocr gap probe ja rejected "
                                      @"manufactured baseHan=%lu "
                                      @"script=%lu",
                                      (unsigned long)baseHan,
                                      (unsigned long)keptScript);
                            continue;
                        }
                    }
                    NSMutableArray<NSDictionary *> *next =
                        [NSMutableArray array];
                    for (NSDictionary *item in baseItems) {
                        CGRect b = [item[@"box"] CGRectValue];
                        BOOL replaced = NO;
                        for (NSDictionary *k in kept) {
                            CGRect kb = [k[@"box"] CGRectValue];
                            CGFloat vOver =
                                MIN(CGRectGetMaxY(b),
                                    CGRectGetMaxY(kb)) -
                                MAX(CGRectGetMinY(b),
                                    CGRectGetMinY(kb));
                            CGFloat hOver =
                                MIN(CGRectGetMaxX(b),
                                    CGRectGetMaxX(kb)) -
                                MAX(CGRectGetMinX(b),
                                    CGRectGetMinX(kb));
                            CGFloat minH = MIN(b.size.height,
                                               kb.size.height);
                            if (minH > 0 && vOver > minH * 0.5 &&
                                hOver > 0) {
                                replaced = YES;
                                break;
                            }
                        }
                        if (!replaced) [next addObject:item];
                    }
                    [next addObjectsFromArray:kept];
                    baseItems = next;
                    splicedItems = baseItems;
                    break; // 本空带已救回，不再跑另一语种
                }
                CGImageRelease(cropImg);
            }
        }
    }
    NSDate *assembleStarted = [NSDate date];
    // 组装条目：裁剪探针拼回版优先，否则所选请求（主路或整图
    // 探针采用版）转条目。清洗/置信过滤在 STToolOCRItems 内。
    NSMutableArray<NSDictionary *> *obsList = splicedItems ?:
        STToolOCRItems(request, CGRectMake(0, 0, 1, 1));
    // 行聚类组装（旧版两两比较器非传递序，多列/错行时会错序）：
    // 先按顶边上→下排，再逐个并入纵向重叠过半的已有行（取重叠
    // 最大者），无匹配开新行；行内左→右，行间上→下，间距超过
    // 约一行高插空行分段。Vision 坐标原点左下，maxY 大者在上。
    [obsList sortUsingComparator:^NSComparisonResult(
        NSDictionary *a, NSDictionary *b) {
        CGRect ab = [a[@"box"] CGRectValue];
        CGRect bb = [b[@"box"] CGRectValue];
        CGFloat ay = CGRectGetMaxY(ab);
        CGFloat by = CGRectGetMaxY(bb);
        if (ay != by)
            return ay > by ? NSOrderedAscending : NSOrderedDescending;
        return ab.origin.x < bb.origin.x
            ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray<NSMutableArray<NSDictionary *> *>
        *lineGroups = [NSMutableArray array];
    NSMutableArray<NSValue *> *lineBoxes = [NSMutableArray array];
    for (NSDictionary *obs in obsList) {
        CGRect box = [obs[@"box"] CGRectValue];
        NSInteger bestLine = -1;
        CGFloat bestOverlap = 0;
        for (NSUInteger i = 0; i < lineBoxes.count; i++) {
            CGRect lineBox = lineBoxes[i].CGRectValue;
            CGFloat overlap =
                MIN(CGRectGetMaxY(lineBox), CGRectGetMaxY(box)) -
                MAX(CGRectGetMinY(lineBox), CGRectGetMinY(box));
            CGFloat minH = MIN(lineBox.size.height, box.size.height);
            if (minH > 0 && overlap > minH * 0.5 &&
                overlap > bestOverlap) {
                bestOverlap = overlap;
                bestLine = (NSInteger)i;
            }
        }
        if (bestLine >= 0) {
            [lineGroups[(NSUInteger)bestLine] addObject:obs];
            lineBoxes[(NSUInteger)bestLine] = [NSValue valueWithCGRect:
                CGRectUnion(lineBoxes[(NSUInteger)bestLine].CGRectValue,
                            box)];
        } else {
            [lineGroups addObject:[NSMutableArray arrayWithObject:obs]];
            [lineBoxes addObject:[NSValue valueWithCGRect:box]];
        }
    }
    NSMutableArray<NSNumber *> *lineOrder = [NSMutableArray array];
    for (NSUInteger i = 0; i < lineGroups.count; i++)
        [lineOrder addObject:@(i)];
    [lineOrder sortUsingComparator:^NSComparisonResult(
        NSNumber *a, NSNumber *b) {
        CGFloat ay = CGRectGetMaxY(
            lineBoxes[a.unsignedIntegerValue].CGRectValue);
        CGFloat by = CGRectGetMaxY(
            lineBoxes[b.unsignedIntegerValue].CGRectValue);
        return ay > by ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *boxLines = [NSMutableArray array];
    CGRect prevLineBox = CGRectNull;
    for (NSNumber *index in lineOrder) {
        NSMutableArray<NSDictionary *> *group =
            lineGroups[index.unsignedIntegerValue];
        [group sortUsingComparator:^NSComparisonResult(
            NSDictionary *a, NSDictionary *b) {
            return [a[@"box"] CGRectValue].origin.x <
                   [b[@"box"] CGRectValue].origin.x
                ? NSOrderedAscending : NSOrderedDescending;
        }];
        NSMutableString *line = [NSMutableString string];
        CGRect prevPieceBox = CGRectNull;
        for (NSDictionary *obs in group) {
            NSString *piece = obs[@"t"];
            CGRect obsBox = [obs[@"box"] CGRectValue];
            if (!piece.length) continue;
            // HammerIt token 的 hasBlankBefore 思路：同行碎片间
            // 是否有空格看几何间隙，不只看字符类——间隙够宽
            // （>0.35 字高）才补空格。韩文词距窄（空格约
            // 0.25em、碎片盒贴字形），谚文侧门槛降到 0.18
            // 字高，免得词间空格被间隙门槛吞掉；词内音节
            // 间隙远小于此，不会误插。
            CGFloat pieceGap = CGRectIsNull(prevPieceBox) ? 0
                : obsBox.origin.x -
                      CGRectGetMaxX(prevPieceBox);
            CGFloat pieceH = MAX(prevPieceBox.size.height,
                                 obsBox.size.height);
            unichar lineLast = line.length
                ? [line characterAtIndex:line.length - 1] : 0;
            unichar pieceFirst = [piece characterAtIndex:0];
            CGFloat gapThreshold =
                (STToolIsHangulChar(lineLast) ||
                 STToolIsHangulChar(pieceFirst)) ? 0.18 : 0.35;
            BOOL needSpace = line.length &&
                ![line hasSuffix:@" "] &&
                pieceH > 0 && pieceGap > pieceH * gapThreshold &&
                [[NSCharacterSet alphanumericCharacterSet]
                    characterIsMember:lineLast] &&
                [[NSCharacterSet alphanumericCharacterSet]
                    characterIsMember:pieceFirst];
            if (needSpace) [line appendString:@" "];
            [line appendString:piece];
            prevPieceBox = obsBox;
        }
        if (!line.length) continue;
        CGRect lineBox = lineBoxes[index.unsignedIntegerValue].CGRectValue;
        BOOL blankBefore = NO;
        if (!CGRectIsNull(prevLineBox)) {
            CGFloat gap = CGRectGetMinY(prevLineBox) -
                          CGRectGetMaxY(lineBox);
            CGFloat lineH = MIN(prevLineBox.size.height,
                                lineBox.size.height);
            // 空行门槛 1.4 字高：气泡内正常行距间隙约 1 字高，
            // 假名行字形盒比汉字矮（平假名不满格），同样行距
            // 间隙/字高比更大，旧 1.15 把日文折行误判段落空行
            // 连带禁合并（单独 OCR 日文被换行实证）。真段落空
            // 行间隙约 3 字高、气泡间隔含内边距，仍远大于此。
            if (lineH > 0 && gap > lineH * 1.4) {
                [lines addObject:@""];
                blankBefore = YES;
            }
        }
        [lines addObject:line];
        [entries addObject:@{@"t": line,
            @"box": [NSValue valueWithCGRect:lineBox],
            @"blank": @(blankBefore)}];
        // boxes（全屏翻译原位覆盖）按栏拆段：同行左右两栏
        // （如副标题+右侧 GET 按钮）间隙远超词距时拆成两个
        // 紧贴文字的块，照 Clippa 每块一贴片；整行并集框会
        // 让擦除片横跨中间空白拖成长色带。文本行 line 不拆，
        // OCR 卡片/复制口径不变。间隙门槛 2.5 字高：正常词距
        // 约 0.3 字高、两端对齐拉伸也难超 1 字高。
        {
            NSMutableString *segText = [NSMutableString string];
            CGRect segBox = CGRectNull;
            CGRect prevObsBox = CGRectNull;
            for (NSDictionary *obs in group) {
                NSString *piece = obs[@"t"];
                if (!piece.length) continue;
                CGRect ob = [obs[@"box"] CGRectValue];
                CGFloat gap = CGRectIsNull(prevObsBox) ? 0
                    : ob.origin.x - CGRectGetMaxX(prevObsBox);
                CGFloat h = MAX(prevObsBox.size.height,
                                ob.size.height);
                if (segText.length && h > 0 && gap > h * 2.5) {
                    [boxLines addObject:@{@"t": [segText copy],
                        @"x": @(segBox.origin.x),
                        @"y": @(segBox.origin.y),
                        @"w": @(segBox.size.width),
                        @"h": @(segBox.size.height)}];
                    segText = [NSMutableString string];
                    segBox = CGRectNull;
                }
                // 与文本行同口径：谚文侧间隙门槛 0.18 字高。
                unichar segLast = segText.length
                    ? [segText characterAtIndex:segText.length - 1] : 0;
                unichar segFirst = [piece characterAtIndex:0];
                CGFloat segGapThreshold =
                    (STToolIsHangulChar(segLast) ||
                     STToolIsHangulChar(segFirst)) ? 0.18 : 0.35;
                if (segText.length &&
                    ![segText hasSuffix:@" "] &&
                    h > 0 && gap > h * segGapThreshold &&
                    [[NSCharacterSet alphanumericCharacterSet]
                        characterIsMember:segLast] &&
                    [[NSCharacterSet alphanumericCharacterSet]
                        characterIsMember:segFirst])
                    [segText appendString:@" "];
                [segText appendString:piece];
                segBox = CGRectIsNull(segBox) ? ob
                    : CGRectUnion(segBox, ob);
                prevObsBox = ob;
            }
            if (segText.length && !CGRectIsNull(segBox))
                [boxLines addObject:@{@"t": [segText copy],
                    @"x": @(segBox.origin.x),
                    @"y": @(segBox.origin.y),
                    @"w": @(segBox.size.width),
                    @"h": @(segBox.size.height)}];
            else if (!segText.length)
                [boxLines addObject:@{@"t": line,
                    @"x": @(lineBox.origin.x),
                    @"y": @(lineBox.origin.y),
                    @"w": @(lineBox.size.width),
                    @"h": @(lineBox.size.height)}];
        }
        prevLineBox = lineBox;
    }
    CGImageRelease(cgImage);
    // 换行/折行（对照 HammerIt）：它 Vision 每观测行直接
    // componentsJoinedByString 换行拼、token 流 supportEnterWrap
    // 保持原文布局，回车是布局标记、视觉折行不产生回车。
    // 咱们在此基础上多判一步同句折行合并（复制不带假换行），
    // 判据全几何：行距是正常行距（非段落空行）、字高相近、
    // 上行右缘贴齐所在块右界（填满块宽才会被折）、续行左缘
    // 与上行左缘相近（容许段落缩进/悬挂缩进）、上行没句末
    // 标点、续行不是列表项、英文短语短行不并。真换行（列表/
    // 标题/句末/段落间距）一律保留 \n，空行分段 \n\n。
    // 栏界必须按局部块算、不能按全图：聊天界面左右气泡错位，
    // 全图右界是对方/自己最宽气泡的右缘，单个气泡的上行永远
    // 「填不满全图栏宽」、续行左缘也离全图左界很远，旧判据
    // 在气泡场景必然误判成真换行（夕熙实测经常多出换行）。
    // 局部块 = 与本对行左缘相近、行距正常、字高相近的上下
    // 连续行（同一气泡/同一栏）；块右界取块内最长行右缘。
    // boxes 模式仍逐行原样（全屏翻译原位覆盖）。
    NSMutableString *paragraphs = [NSMutableString string];
    NSDictionary *prevEntry = nil;
    for (NSUInteger ei = 0; ei < entries.count; ei++) {
        NSDictionary *entry = entries[ei];
        NSString *line = entry[@"t"];
        CGRect box = [entry[@"box"] CGRectValue];
        BOOL merge = NO;
        if (prevEntry && ![entry[@"blank"] boolValue]) {
            NSString *prevText = prevEntry[@"t"];
            CGRect prevBox = [prevEntry[@"box"] CGRectValue];
            CGFloat hRatio = prevBox.size.height > 0
                ? box.size.height / prevBox.size.height : 0;
            CGFloat lineGap = CGRectGetMinY(prevBox) -
                              CGRectGetMaxY(box);
            CGFloat refH = MIN(prevBox.size.height, box.size.height);
            // 局部块右界：从本对行向上下扩，左缘偏离上行超过
            // 2.2 字高、行距超 1.4 字高或字高悬殊即出块
            // （换了气泡/栏/标题），不计入块宽。
            CGFloat blockRight = MAX(CGRectGetMaxX(prevBox),
                                     CGRectGetMaxX(box));
            if (refH > 0) {
                CGRect curBox = prevBox;
                for (NSInteger j = (NSInteger)ei - 2; j >= 0; j--) {
                    CGRect b = [entries[(NSUInteger)j][@"box"]
                        CGRectValue];
                    CGFloat g = CGRectGetMinY(b) -
                                CGRectGetMaxY(curBox);
                    CGFloat mh = MIN(b.size.height,
                                     curBox.size.height);
                    if (mh <= 0 || g > mh * 1.4 ||
                        fabs(b.origin.x - prevBox.origin.x) >
                            refH * 2.2 ||
                        b.size.height < refH * 0.65 ||
                        b.size.height > refH * 1.55)
                        break;
                    blockRight = MAX(blockRight, CGRectGetMaxX(b));
                    curBox = b;
                }
                curBox = box;
                for (NSUInteger j = ei + 1; j < entries.count; j++) {
                    CGRect b = [entries[j][@"box"] CGRectValue];
                    CGFloat g = CGRectGetMinY(curBox) -
                                CGRectGetMaxY(b);
                    CGFloat mh = MIN(b.size.height,
                                     curBox.size.height);
                    if (mh <= 0 || g > mh * 1.4 ||
                        fabs(b.origin.x - prevBox.origin.x) >
                            refH * 2.2 ||
                        b.size.height < refH * 0.65 ||
                        b.size.height > refH * 1.55)
                        break;
                    blockRight = MAX(blockRight, CGRectGetMaxX(b));
                    curBox = b;
                }
            }
            // 上行填满块宽：右缘离块右界不超过约 1.5 个字高；
            // 手动换行的短上行右缘远离块界不并（英文短语另有
            // 短行守卫双保险）。
            // 日文禁则（kinsoku）会把行尾标点挤到下一行、上行
            // 可短约 2 字，汉字/假名行填满容差放宽到 2.2 字高。
            BOOL cjkPair = STToolLineIsCJKish(prevText) &&
                           STToolLineIsCJKish(line);
            BOOL prevFillsBlock =
                CGRectGetMaxX(prevBox) >=
                    blockRight - prevBox.size.height *
                        (cjkPair ? 2.2 : 1.5);
            // 续行左缘与上行对齐（气泡内左对齐；段落首行缩进
            // 时续行比上行左约 2 字，悬挂缩进时右约 2 字）。
            BOOL nextAlignedLeft = refH > 0 &&
                fabs(box.origin.x - prevBox.origin.x) <= refH * 2.2;
            merge = hRatio > 0.65 && hRatio < 1.55 &&
                refH > 0 &&
                lineGap <= refH * (cjkPair ? 1.35 : 1.0) &&
                prevFillsBlock && nextAlignedLeft &&
                prevBox.size.width >= prevBox.size.height * 5 &&
                !STToolLineEndsSentence(prevText) &&
                !STToolLineIsShortPhrase(prevText) &&
                !STToolLineStartsListItem(line);
        }
        if (!paragraphs.length) {
            [paragraphs appendString:line];
        } else if (merge) {
            NSString *joined = STToolJoinWrapped(paragraphs, line);
            [paragraphs setString:joined];
        } else {
            [paragraphs appendString:[entry[@"blank"] boolValue]
                ? @"\n\n" : @"\n"];
            [paragraphs appendString:line];
        }
        prevEntry = entry;
    }
    NSString *text = paragraphs.length ? paragraphs
        : [lines componentsJoinedByString:@"\n"];
    if (boxes) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:boxLines
            options:0 error:nil];
        text = json ? [[NSString alloc] initWithData:json
            encoding:NSUTF8StringEncoding] : @"[]";
    }
    STToolLog(@"ocr ok rev=%lu lang=%@ lines=%lu chars=%lu "
              @"decodeMs=%.0f assembleMs=%.0f totalMs=%.0f",
              (unsigned long)revision, lang,
              (unsigned long)lines.count, (unsigned long)text.length,
              decodeMs,
              -assembleStarted.timeIntervalSinceNow * 1000.0,
              -ocrStarted.timeIntervalSinceNow * 1000.0);
    if (!STToolWriteResult(resultPath, text))
        STToolFail(resultPath, @"识别结果写入失败");
}

// ------------------------------------------------ 扫码

// 补白边静区 + 小图最近邻放大：用户拉框常紧贴码边裁掉静区，
// Vision 无静区定位失败（真机扫不出的主因）；小图放大用最近邻
// 保模块边缘锐利，插值模糊反而糊掉密集码。padRatio 以长边计。
static CGImageRef STToolScanPaddedImage(CGImageRef image, CGFloat padRatio,
                                        CGFloat minLongEdge, BOOL darkPad) {
    size_t w = CGImageGetWidth(image);
    size_t h = CGImageGetHeight(image);
    if (!w || !h) return NULL;
    CGFloat longEdge = MAX(w, h);
    CGFloat scale = longEdge < minLongEdge ? minLongEdge / longEdge : 1.0;
    size_t pad = (size_t)ceil(longEdge * scale * padRatio);
    size_t outW = (size_t)ceil(w * scale) + pad * 2;
    size_t outH = (size_t)ceil(h * scale) + pad * 2;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, outW, outH, 8, outW * 4, srgb,
        (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little));
    if (srgb) CGColorSpaceRelease(srgb);
    if (!ctx) return NULL;
    CGFloat padWhite = darkPad ? 0 : 1;
    CGContextSetRGBFillColor(ctx, padWhite, padWhite, padWhite, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, outW, outH));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(pad, pad, ceil(w * scale),
                                       ceil(h * scale)), image);
    CGImageRef result = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return result;
}

static NSArray<NSString *> *STToolScanOnce(CGImageRef cgImage,
                                           NSString *label) {
    // 码制显式列常用集（对齐 Clippa clippad 显式 setSymbologies；
    // 默认全码制在部分系统 revision 上慢且定位不稳）。不设
    // usesCPUOnly（Clippa 亦不设，条码走默认加速路径）。
    VNDetectBarcodesRequest *request =
        [[VNDetectBarcodesRequest alloc] init];
    STToolKeepAlive(request);
    request.symbologies = @[
        VNBarcodeSymbologyQR, VNBarcodeSymbologyAztec,
        VNBarcodeSymbologyDataMatrix, VNBarcodeSymbologyPDF417,
        VNBarcodeSymbologyMicroQR, VNBarcodeSymbologyMicroPDF417,
        VNBarcodeSymbologyEAN13, VNBarcodeSymbologyEAN8,
        VNBarcodeSymbologyUPCE, VNBarcodeSymbologyCode128,
        VNBarcodeSymbologyCode39, VNBarcodeSymbologyCode93,
        VNBarcodeSymbologyITF14, VNBarcodeSymbologyCodabar,
        VNBarcodeSymbologyI2of5, VNBarcodeSymbologyGS1DataBar,
    ];
    STToolLog(@"scan pass=%@ image=%zux%zu symbologies=%lu", label,
              CGImageGetWidth(cgImage), CGImageGetHeight(cgImage),
              (unsigned long)request.symbologies.count);
    if (!STToolPerform(label, STToolHandler(cgImage), request))
        return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (VNBarcodeObservation *obs in request.results ?: @[]) {
        NSString *payload = obs.payloadStringValue;
        if (!payload.length && [obs respondsToSelector:@selector(payloadData)]) {
            NSData *raw = [obs valueForKey:@"payloadData"];
            if (raw.length)
                payload = [[NSString alloc] initWithData:raw
                    encoding:NSUTF8StringEncoding];
        }
        if (payload.length && ![out containsObject:payload])
            [out addObject:payload];
    }
    return out;
}

static void STToolScan(NSString *imagePath, NSString *resultPath) {
    CGImageRef cgImage = STToolLoadImage(imagePath, NO);
    if (!cgImage) {
        STToolFail(resultPath, @"图片读取失败");
        return;
    }
    // 三路：原图 → 补静区+小图放大（紧贴拉框/小码）→ 反色补
    // 静区（深底码）。任一路出码即停。
    NSArray<NSString *> *payloads = STToolScanOnce(cgImage, @"scan");
    if (!payloads.count) {
        CGImageRef padded = STToolScanPaddedImage(cgImage, 0.12, 1200, NO);
        if (padded) {
            payloads = STToolScanOnce(padded, @"scan-padded");
            CGImageRelease(padded);
        }
    }
    CGImageRelease(cgImage);
    if (!payloads.count) {
        CGImageRef inverted = STToolLoadImage(imagePath, YES);
        if (inverted) {
            CGImageRef paddedInv =
                STToolScanPaddedImage(inverted, 0.12, 1200, YES);
            payloads = STToolScanOnce(paddedInv ?: inverted,
                                      @"scan-inverted");
            if (paddedInv) CGImageRelease(paddedInv);
            CGImageRelease(inverted);
        }
    }
    STToolLog(@"scan ok payloads=%lu firstLen=%lu",
              (unsigned long)payloads.count,
              (unsigned long)payloads.firstObject.length);
    if (!STToolWriteResult(resultPath,
            [payloads componentsJoinedByString:@"\n"]))
        STToolFail(resultPath, @"扫码结果写入失败");
}

// ------------------------------------------------ 系统翻译

// Apple 私有 Translation 框架（Clippa 1.3.1 clippad 实查，
// CLPAppleTranslation）：dlopen Translation.framework（iOS 18 前
// 在 PrivateFrameworks，之后在 Frameworks，两路都试）；类名带
// 下划线 _LTTranslator / _LTParagraphTranslationRequest；
// request = [[_LTParagraphTranslationRequest alloc]
//   initWithSourceLocale:targetLocale:]，[request setText:]，
// [request setCompletionHandler:^(result, error)]，
// translator = [_LTTranslator new]，
// [translator translate:request useDedicatedTextMachPort:YES]
//（无此 selector 时退 [translator translate:request]）；
// 结果取 firstObject.formattedString；清理 [request
// setCompletionHandler:nil] + [translator cleanup]。源语言用
// NLLanguageRecognizer dominantLanguageForString: 检测并映射
// locale，源=目标时直接返回原文。全部在守护主进程主线程跑，
// 崩溃只死守护进程（KeepAlive 拉起），失败原因回 SB 侧兜底链。
// englishContext 对照 Clippa CLPAppleTranslation：它只管源语言
// 检测不到时的英文兜底（Clippa 选项 appleTranslateEnglishContext
// 经 options 传入），不决定 dedicated/plain 通道——反汇编里
// englishContext 寄存器在源语言兜底后即被 CLPAppleMethod 的
// dedicated selector 探测结果覆写，通道分支看的是 selector
// 是否存在。本插件无此设置项，恒 YES 保留英文兜底（短英文
// NL 检测不到时按 en_US，不回退成无法判断源语言）。
static NSString *STToolSourceLocaleId(NSString *text,
                                      NSString *targetLocaleId,
                                      BOOL englishContext) {
    dlopen("/System/Library/Frameworks/NaturalLanguage.framework/NaturalLanguage",
           RTLD_LAZY);
    Class recognizerClass = NSClassFromString(@"NLLanguageRecognizer");
    NSString *dominant = nil;
    if ([recognizerClass respondsToSelector:
            @selector(dominantLanguageForString:)]) {
        dominant = ((id (*)(id, SEL, id))objc_msgSend)(recognizerClass,
            @selector(dominantLanguageForString:), text);
    }
    // 源语言只给语言码（中文保留脚本）：en-US->zh-CN 真机实证
    // TranslationErrorDomain code=11 不支持，框架认 en->zh-Hans
    // 这类语言/脚本级 locale，地区后缀反而被拒。
    // Clippa clippad 反汇编实查：源语言映射值是下划线地区级
    // locale（en_US/ja_JP/hi_IN/vi_VN…），目标中文是脚本级
    // zh-Hans/zh-Hant。我们此前只试过 en->zh-Hans 与
    // en-US->zh-CN，从未试 Clippa 的 en_US->zh-Hans 组合。
    NSDictionary<NSString *, NSString *> *map = @{
        @"zh-Hans": @"zh_CN", @"zh-Hant": @"zh_TW",
        @"en": @"en_US", @"ja": @"ja_JP", @"ko": @"ko_KR",
        @"fr": @"fr_FR", @"de": @"de_DE", @"es": @"es_ES",
        @"it": @"it_IT", @"pt": @"pt_BR", @"ru": @"ru_RU",
        @"ar": @"ar_AE", @"hi": @"hi_IN", @"id": @"id_ID",
        @"nl": @"nl_NL", @"pl": @"pl_PL", @"th": @"th_TH",
        @"tr": @"tr_TR", @"uk": @"uk_UA", @"vi": @"vi_VN",
    };
    STToolLog(@"translate detect dominant=%@", dominant ?: @"-");
    NSString *source = dominant.length ? (map[dominant] ?: dominant) : nil;
    if (!source.length) {
        // Clippa englishContext 兜底：englishContext 开且检测不到
        // 含拉丁字母按英文；含汉字按简体中文，其余放弃。
        BOOL hasLatin = [text rangeOfCharacterFromSet:
            [NSCharacterSet characterSetWithCharactersInString:
                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"]
            ].location != NSNotFound;
        BOOL hasCJK = NO;
        for (NSUInteger i = 0; i < text.length; i++) {
            unichar c = [text characterAtIndex:i];
            if (c >= 0x4E00 && c <= 0x9FFF) { hasCJK = YES; break; }
        }
        if (hasCJK && ![targetLocaleId hasPrefix:@"zh"])
            source = @"zh_CN";
        else if (englishContext && hasLatin &&
                 ![targetLocaleId hasPrefix:@"en"])
            source = @"en_US";
    }
    return source;
}

static id STToolTranslationValue(id object, NSString *key) {
    if (!object || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    if ([object respondsToSelector:sel]) {
        @try { return ((id (*)(id, SEL))objc_msgSend)(object, sel); }
        @catch (__unused NSException *e) {}
    }
    @try { return [object valueForKey:key]; }
    @catch (__unused NSException *e) { return nil; }
}

static NSString *STToolExtractTranslation(id result) {
    if ([result isKindOfClass:NSString.class]) return result;
    if ([result isKindOfClass:NSAttributedString.class])
        return [(NSAttributedString *)result string];
    if ([result isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)result) {
            NSString *t = STToolExtractTranslation(item);
            if (t.length) return t;
        }
        return nil;
    }
    if (result) {
        // 与 Clippa 一样：_LTTranslationResult 有时外层不暴露
        // 字符串，译文实际在 translations.firstObject.formattedString。
        id translations = STToolTranslationValue(result, @"translations");
        if ([translations isKindOfClass:NSArray.class]) {
            NSMutableString *joined = [NSMutableString string];
            for (id item in (NSArray *)translations) {
                id formatted = STToolTranslationValue(item, @"formattedString");
                NSString *part = STToolExtractTranslation(formatted ?: item);
                if (part.length) [joined appendString:part];
            }
            if (joined.length) return joined;
        }
        // LTTextTranslationRequest 结果可能带 sentences 数组，
        // 每句取 translatedText/formattedString 拼接。
        @try {
            id sentences = nil;
            for (NSString *arrayKey in @[@"sentences", @"results",
                                         @"paragraphs"]) {
                @try { sentences = [result valueForKey:arrayKey]; }
                @catch (__unused NSException *e) { sentences = nil; }
                if ([sentences isKindOfClass:NSArray.class] &&
                    [(NSArray *)sentences count]) break;
                sentences = nil;
            }
            if ([sentences isKindOfClass:NSArray.class] &&
                [(NSArray *)sentences count]) {
                NSMutableString *joined = [NSMutableString string];
                for (id sentence in (NSArray *)sentences) {
                    NSString *t = STToolExtractTranslation(sentence);
                    if (t.length) [joined appendString:t];
                }
                if (joined.length) return joined;
            }
        } @catch (__unused NSException *e) {}
        for (NSString *key in @[@"formattedString", @"translatedText",
                                @"targetText", @"translation",
                                @"attributedString", @"text", @"string"]) {
            id value = nil;
            @try { value = [result valueForKey:key]; }
            @catch (__unused NSException *e) {}
            if ([value isKindOfClass:NSAttributedString.class])
                value = [(NSAttributedString *)value string];
            if ([value isKindOfClass:NSString.class] &&
                [(NSString *)value length])
                return value;
        }
    }
    return nil;
}

// 目标 locale 归一（en_US->zh-Hans 为轮试首组）：code=11
// 公开定义为语言配对不受支持，locale 写法组合在
// STToolLocaleCombos 轮试定案，不再单组定生死。
static NSString *STToolNormalizedTarget(NSString *targetId) {
    if ([targetId hasPrefix:@"zh"]) {
        if ([targetId containsString:@"Hant"] ||
            [targetId isEqualToString:@"zh-TW"] ||
            [targetId isEqualToString:@"zh-HK"])
            return @"zh-Hant";
        return @"zh-Hans";
    }
    // 非中文目标同样下划线地区级（en_US/ja_JP…，对齐 Clippa
    // 语言选项表），不再剥成语言级 en/ja。
    return [targetId stringByReplacingOccurrencesOfString:@"-"
                                               withString:@"_"];
}


// code=11 语言配对嫌疑轮试（同 STTextServices 口径）：同一
// 语种对换 locale 写法组合逐组试，成功组缓存（守护长驻，
// 下次直达）。顺序当前 Clippa 组优先，其后语言级/连字符
// 地区级/纯语言码等写法。
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *
    gSTToolComboCache = nil;

static NSArray<NSArray<NSString *> *> *STToolLocaleCombos(
        NSString *sourceId, NSString *targetRaw, NSString *targetNorm) {
    NSString *srcLang = [[sourceId componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"_-"]]
        firstObject] ?: sourceId;
    NSString *tgtLang = [[targetNorm componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"_-"]]
        firstObject] ?: targetNorm;
    NSString *srcUnder = [sourceId stringByReplacingOccurrencesOfString:@"-"
                                                             withString:@"_"];
    NSString *srcHyphen = [sourceId stringByReplacingOccurrencesOfString:@"_"
                                                              withString:@"-"];
    NSString *tgtUnder = [targetRaw stringByReplacingOccurrencesOfString:@"-"
                                                              withString:@"_"];
    NSArray<NSArray<NSString *> *> *ordered = @[
        // UI probe 1.0.0 同机实测 en_US->zh_CN dedicated/plain
        // 都返回译文；放到首组，避免先耗时踩过 4 个 code=11 pair。
        @[srcUnder, tgtUnder],
        @[srcUnder, targetNorm],
        @[srcLang, targetNorm],
        @[srcHyphen, targetRaw],
        @[srcLang, tgtLang],
        @[srcUnder, tgtUnder],
        @[srcHyphen, targetNorm],
        @[srcLang, targetRaw],
        @[srcUnder, tgtLang],
    ];
    NSMutableArray<NSArray<NSString *> *> *combos = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSArray<NSString *> *cached =
        gSTToolComboCache[[NSString stringWithFormat:@"%@>%@",
                           srcLang, tgtLang]];
    if (cached.count == 2) {
        [combos addObject:cached];
        [seen addObject:[cached componentsJoinedByString:@"->"]];
    }
    for (NSArray<NSString *> *pair in ordered) {
        if ([pair[0] isEqualToString:pair[1]]) continue;
        NSString *key = [pair componentsJoinedByString:@"->"];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [combos addObject:pair];
    }
    return combos;
}

static void STToolCacheCombo(NSString *sourceId, NSString *targetId) {
    NSString *srcLang = [[sourceId componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"_-"]]
        firstObject] ?: sourceId;
    NSString *tgtLang = [[targetId componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"_-"]]
        firstObject] ?: targetId;
    if (!gSTToolComboCache)
        gSTToolComboCache = [[NSMutableDictionary alloc] init];
    gSTToolComboCache[[NSString stringWithFormat:@"%@>%@",
                       srcLang, tgtLang]] = @[sourceId, targetId];
    STToolLog(@"translate combo cached %@->%@", sourceId, targetId);
}

// 单组 locale 尝试：新建 request/translator，最多等 waitSeconds。
// 通道由调用方一次定死（对照 Clippa：translator 响应
// translate:useDedicatedTextMachPort: 就走 dedicated YES，否则
// plain translate:），本函数不再中途换通道、不做 plain 对照。
// 成功返回译文，失败写 *failureOut / *codeOut（0=无错误码）并日志。
static NSString *STToolTranslateAttempt(Class translatorClass,
                                        Class requestClass,
                                        NSString *text,
                                        NSString *sourceId,
                                        NSString *targetId,
                                        NSTimeInterval waitSeconds,
                                        BOOL useDedicated,
                                        NSString **failureOut,
                                        NSInteger *codeOut) {
    if (codeOut) *codeOut = 0;
    NSLocale *source = [NSLocale localeWithLocaleIdentifier:sourceId];
    NSLocale *target = [NSLocale localeWithLocaleIdentifier:targetId];
    __block NSString *translated = nil;
    __block NSString *failure = nil;
    __block NSInteger failureCode = 0;
    __block BOOL finished = NO;
    id translator = nil;
    id request = nil;
    @try {
        SEL reqInit = @selector(initWithSourceLocale:targetLocale:);
        if ([requestClass instancesRespondToSelector:reqInit]) {
            request = ((id (*)(id, SEL, id, id))objc_msgSend)(
                [requestClass alloc], reqInit, source, target);
        } else {
            request = [[requestClass alloc] init];
            @try {
                [request setValue:source forKey:@"sourceLocale"];
                [request setValue:target forKey:@"targetLocale"];
            } @catch (__unused NSException *e) {}
        }
        translator = [[translatorClass alloc] init];
        STToolKeepAlive(request);
        STToolKeepAlive(translator);
        if (!request || !translator) {
            if (failureOut) *failureOut = @"系统翻译入口不可用";
            STToolLog(@"translate try %@->%@ nil entry",
                      sourceId, targetId);
            return nil;
        }
        ((void (*)(id, SEL, id))objc_msgSend)(request,
            @selector(setText:), text);
        void (^handler)(id, NSError *) = ^(id result, NSError *error) {
            if (error) {
                failure = [NSString stringWithFormat:@"%@ code=%ld %@",
                           error.domain ?: @"系统翻译失败",
                           (long)error.code,
                           error.localizedDescription ?: @""];
                failureCode = error.code;
                NSString *info = error.userInfo.description ?: @"{}";
                if (info.length > 800)
                    info = [info substringToIndex:800];
                STToolLog(@"translate try %@->%@ %@ translator=%@ "
                          @"request=%@ bundle=%@ error=%@ code=%ld "
                          @"desc=%@ userInfo=%@",
                          sourceId, targetId,
                          useDedicated ? @"dedicated" : @"plain",
                          NSStringFromClass(translatorClass),
                          NSStringFromClass(requestClass),
                          NSBundle.mainBundle.bundleIdentifier
                              ?: @"(none)",
                          error.domain ?: @"-", (long)error.code,
                          error.localizedDescription ?: @"", info);
            } else {
                NSString *t = STToolExtractTranslation(result);
                NSString *trimmed = [t stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (trimmed.length) translated = t;
                else {
                    failure = [NSString stringWithFormat:@"系统翻译未返回译文(%@)", result ? NSStringFromClass([result class]) : @"nil"];
                    // 空结果定案日志：结果类名/描述，区分框架回空
                    // 与提取键不对（下次看 stocrtool.log 即知）。
                    NSString *desc = result ? [result description] : @"(nil)";
                    if (desc.length > 300)
                        desc = [desc substringToIndex:300];
                    STToolLog(@"translate try %@->%@ %@ empty result=%@ %@",
                              sourceId, targetId,
                              useDedicated ? @"dedicated" : @"plain",
                              result ? NSStringFromClass([result class])
                                     : @"(nil)", desc);
                }
            }
            finished = YES;
        };
        ((void (*)(id, SEL, id))objc_msgSend)(request,
            @selector(setCompletionHandler:), handler);
        SEL dedicated = @selector(translate:useDedicatedTextMachPort:);
        SEL plain = @selector(translate:);
        if (useDedicated) {
            if (![translator respondsToSelector:dedicated]) {
                if (failureOut) *failureOut = @"系统翻译入口不可用";
                return nil;
            }
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                translator, dedicated, request, YES);
        } else if ([translator respondsToSelector:plain]) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                translator, plain, request);
        } else {
            if (failureOut) *failureOut = @"系统翻译入口不可用";
            return nil;
        }
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:waitSeconds];
        while (!finished && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop]
                runMode:NSRunLoopCommonModes
                beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        if (!finished) {
            STToolLog(@"translate try %@->%@ timeout %.1fs",
                      sourceId, targetId, waitSeconds);
            // 超时也要有具体 failure 写进 .err，不能靠调用方
            // 兜底成泛化文案（旧版 failure 空 -> 「系统翻译
            // 超时」，看不出通道/locale/等了多久）。
            failure = [NSString stringWithFormat:
                @"系统翻译超时（%@ %@->%@ 等%.1fs回调未回）",
                useDedicated ? @"dedicated" : @"plain",
                sourceId, targetId, waitSeconds];
        }
    } @catch (NSException *exception) {
        STToolLog(@"translate try %@->%@ exception %@ reason=%@",
                  sourceId, targetId, exception.name ?: @"?",
                  exception.reason ?: @"?");
        failure = [NSString stringWithFormat:@"系统翻译异常 %@ %@",
                   exception.name ?: @"?", exception.reason ?: @"?"];
    }
    // Clippa clearRequest：先摘 completion 再 cleanup translator。
    @try {
        if ([request respondsToSelector:@selector(setCompletionHandler:)])
            ((void (*)(id, SEL, id))objc_msgSend)(request,
                @selector(setCompletionHandler:), nil);
        if ([translator respondsToSelector:@selector(cleanup)])
            ((void (*)(id, SEL))objc_msgSend)(translator,
                @selector(cleanup));
    } @catch (__unused NSException *e) {}
    if (translated.length)
        STToolLog(@"translate try %@->%@ %@ ok chars=%lu",
                  sourceId, targetId,
                  useDedicated ? @"dedicated" : @"plain",
                  (unsigned long)translated.length);
    if (failureOut) *failureOut = failure;
    if (codeOut) *codeOut = failureCode;
    return translated;
}

static void STToolTranslate(NSString *textPath, NSString *targetLocaleId,
                            NSString *resultPath) {
    NSString *text = [NSString stringWithContentsOfFile:textPath
        encoding:NSUTF8StringEncoding error:nil];
    if (!text.length) {
        STToolFail(resultPath, @"没有可翻译的文字");
        return;
    }
    NSString *targetId = STToolNormalizedTarget(
        targetLocaleId.length ? targetLocaleId : @"zh-CN");
    const BOOL englishContext = YES;
    NSString *sourceId = STToolSourceLocaleId(text, targetId,
                                              englishContext);
    if (!sourceId.length) {
        STToolFail(resultPath, @"系统翻译无法判断源语言");
        return;
    }
    BOOL sameChinese = ([sourceId isEqualToString:@"zh_CN"] &&
                        [targetId isEqualToString:@"zh-Hans"]) ||
                       ([sourceId isEqualToString:@"zh_TW"] &&
                        [targetId isEqualToString:@"zh-Hant"]);
    if ([sourceId isEqualToString:targetId] || sameChinese) {
        // 源=目标：Clippa 直接返回原文。
        if (!STToolWriteResult(resultPath, text))
            STToolFail(resultPath, @"译文写入失败");
        return;
    }
    if (!dlopen("/System/Library/PrivateFrameworks/Translation.framework/Translation",
                RTLD_LAZY))
        dlopen("/System/Library/Frameworks/Translation.framework/Translation",
               RTLD_LAZY);
    // 类名多候选探测：Clippa 实查带下划线版优先，无下划线版兜底。
    Class translatorClass = NSClassFromString(@"_LTTranslator") ?:
        NSClassFromString(@"LTTranslator");
    Class requestClass =
        NSClassFromString(@"_LTParagraphTranslationRequest") ?:
        (NSClassFromString(@"LTParagraphTranslationRequest") ?:
         NSClassFromString(@"LTTextTranslationRequest"));
    STToolLog(@"translate classes translator=%@ request=%@ %@->%@ bundle=%@ home=%@",
              translatorClass ? NSStringFromClass(translatorClass) : @"-",
              requestClass ? NSStringFromClass(requestClass) : @"-",
              sourceId, targetId,
              NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
              NSHomeDirectory() ?: @"-");
    if (!translatorClass || !requestClass) {
        STToolFail(resultPath, @"系统翻译框架不可用");
        return;
    }
    if (![requestClass instancesRespondToSelector:@selector(setText:)] ||
        ![requestClass instancesRespondToSelector:
            @selector(setCompletionHandler:)]) {
        STToolLog(@"translate request %@ missing setText/completion",
                  NSStringFromClass(requestClass));
        STToolFail(resultPath, @"系统翻译入口不可用");
        return;
    }
    // 通道对照 Clippa 一次定死：translator 响应 dedicated
    // selector 就全程 dedicated YES，否则 plain；englishContext
    // 只管上方源语言英文兜底、不参与通道选择（见
    // STToolSourceLocaleId 注释）。不再 dedicated 组合全败后
    // 追加 plain 对照一组——那是旧诊断路，会把等待预算吃到
    // 客户端超时边缘，且与 Clippa 单通道机制不一致。身份靠
    // 签名 entitlements 的 application-identifier=
    // com.netskao.screenshottools.ocrd（与内嵌 Info.plist 的
    // CFBundleIdentifier、LaunchDaemon Label 三处一致）+
    // com.apple.private.translation + translationd mach-lookup
    // exception，照 Clippa clippad 签名身份口径。
    // locale 组合轮试（单通道）：首组等 4 秒冷启动，其后
    // 1.5 秒/组，总预算 9 秒（最坏约 10.5 秒回，客户端等
    // 14 秒）。只有错误码/空结果换下一组；超时（failure 空）/
    // 异常是通道问题直接停。
    NSString *failure = nil;
    NSInteger failureCode = 0;
    NSString *translated = nil;
    BOOL useDedicated = [translatorClass instancesRespondToSelector:
        @selector(translate:useDedicatedTextMachPort:)];
    STToolLog(@"translate channel=%@ englishContext=%d",
              useDedicated ? @"dedicated" : @"plain",
              (int)englishContext);
    NSArray<NSArray<NSString *> *> *combos = STToolLocaleCombos(
        sourceId, targetLocaleId.length ? targetLocaleId : @"zh-CN",
        targetId);
    NSDate *comboStarted = [NSDate date];
    NSUInteger tried = 0;
    for (NSArray<NSString *> *pair in combos) {
        if (tried > 0 && -comboStarted.timeIntervalSinceNow > 9.0)
            break;
        NSString *f = nil; NSInteger c = 0;
        translated = STToolTranslateAttempt(
            translatorClass, requestClass, text, pair[0], pair[1],
            tried == 0 ? 4.0 : 1.5, useDedicated, &f, &c);
        tried++;
        if (translated.length) {
            STToolCacheCombo(pair[0], pair[1]);
            sourceId = pair[0]; targetId = pair[1];
            break;
        }
        if (f.length) { failure = f; failureCode = c; }
        STToolLog(@"translate combo %lu/%lu %@->%@ fail %@",
                  (unsigned long)tried, (unsigned long)combos.count,
                  pair[0], pair[1], f ?: @"timeout");
        if (!f.length || [f hasPrefix:@"系统翻译异常"] ||
            [f hasPrefix:@"系统翻译入口不可用"] ||
            [f hasPrefix:@"系统翻译超时"])
            break;
    }
    if (failure.length && !translated.length)
        failure = [NSString stringWithFormat:@"%@（已试%lu组locale）",
                   failure, (unsigned long)tried];
    if (translated.length) {
        STToolLog(@"translate ok %@->%@ chars=%lu", sourceId, targetId,
                  (unsigned long)translated.length);
        if (!STToolWriteResult(resultPath, translated))
            STToolFail(resultPath, @"译文写入失败");
        return;
    }
    if (failureCode == 11) {
        // code=11：locale 组合已轮试全败，看 stocrtool.log 的
        // userInfo 定案配对还是身份。不误导用户去下载语言包。
        STToolFail(resultPath, failure ?: @"系统翻译暂不可用");
    } else {
        STToolFail(resultPath, failure ?: @"系统翻译超时");
    }
}

// ------------------------------------------------ 守护进程主循环

// 守护版本号：与 control / stocrtool-Info.plist 同步改。心跳
// 内容「<pid> <版本号>」，客户端 STDaemonHeartbeatPid 只解析
// 首个整数、STDaemonHeartbeatVersion 取第二段；旧守护只有 pid
// 一段，客户端读到无版本号即知是旧进程。注意版本号在多次
// 编译间不变，区分新旧进程仍以 pid 变化为准（postinst 比对）。
// 心跳构建标识用于确认当前重启进程包含输出校验与裁图日志。
static const char *STToolVersion = "1.0.4-source5";

static void STToolHeartbeat(void) {
    NSString *heartbeat = [STToolSharedDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    int hb = open(heartbeat.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
    if (hb < 0) return;
    char buf[64];
    int len = snprintf(buf, sizeof(buf), "%d %s\n",
                       (int)getpid(), STToolVersion);
    if (len > 0) {
        ssize_t written = write(hb, buf, (size_t)len);
        (void)written;
    }
    close(hb);
    chmod(heartbeat.fileSystemRepresentation, 0666);
}

// 看门狗：单请求超时（perform 挂死/翻译回调不来）写 .err 后
// _exit，launchd KeepAlive 拉起新守护进程。信号处理里只能用
// async-signal-safe 调用，.err 路径预先存进静态缓冲。
static char gSTWatchdogErrPath[1024];
static char gSTWatchdogMessage[128] = "识别超时，请重试";
static void STToolWatchdogHandler(int signo) {
    (void)signo;
    if (gSTWatchdogErrPath[0]) {
        int fd = open(gSTWatchdogErrPath, O_CREAT | O_WRONLY | O_TRUNC, 0666);
        if (fd >= 0) {
            ssize_t written = write(fd, gSTWatchdogMessage,
                                    strlen(gSTWatchdogMessage));
            (void)written;
            close(fd);
        }
    }
    _exit(2);
}

static long long STToolFileSize(NSString *path) {
    struct stat st = {0};
    if (stat(path.fileSystemRepresentation, &st) != 0) return -1;
    return (long long)st.st_size;
}

static void STToolProcessRequest(NSString *reqPath) {
    NSString *content = [NSString stringWithContentsOfFile:reqPath
        encoding:NSUTF8StringEncoding error:nil];
    // 先删请求再处理：守护进程崩溃也不会重复处理。
    unlink(reqPath.fileSystemRepresentation);
    NSArray<NSString *> *parts = [content componentsSeparatedByString:@"\n"];
    if (parts.count < 4) {
        STToolLog(@"bad request %@", reqPath);
        return;
    }
    NSString *type = parts[0];
    NSString *arg = parts[1];
    NSString *payloadPath = parts[2];
    NSString *resultPath = parts[3];
    // 期限短于 SB 侧超时（OCR/扫码 15s、翻译 12s），SB 不必等满；
    // 翻译两通道各等 5s，看门狗 14s 兜底（SB 侧等 16s）。
    unsigned int timeout =
        [type isEqualToString:@"translate"] ? 32 : 12;
    NSString *errPath = [resultPath stringByAppendingString:@".err"];
    snprintf(gSTWatchdogErrPath, sizeof(gSTWatchdogErrPath), "%s",
             errPath.fileSystemRepresentation);
    snprintf(gSTWatchdogMessage, sizeof(gSTWatchdogMessage), "%s",
             [type isEqualToString:@"translate"]
                 ? "系统翻译守护超时被看门狗终止，请重试"
                 : "识别超时，请重试");
    signal(SIGALRM, STToolWatchdogHandler);
    alarm(timeout);
    NSDate *started = [NSDate date];
    STToolLog(@"request start type=%@ timeout=%us", type, timeout);
    // 主进程内串行处理，不 fork（对齐 Clippa clippad）。处理函数
    // 抛异常不能崩守护留空结果：捕获后写 .err 真实异常。
    @try {
        if ([type isEqualToString:@"ocr"])
            STToolOCR(payloadPath, arg, resultPath, NO);
        else if ([type isEqualToString:@"ocrboxes"])
            STToolOCR(payloadPath, arg, resultPath, YES);
        else if ([type isEqualToString:@"scan"])
            STToolScan(payloadPath, resultPath);
        else if ([type isEqualToString:@"translate"])
            STToolTranslate(payloadPath, arg, resultPath);
        else
            STToolFail(resultPath, @"未知请求类型");
    } @catch (NSException *exception) {
        STToolLog(@"request %@ exception %@ reason=%@", type,
                  exception.name ?: @"?", exception.reason ?: @"?");
        STToolFail(resultPath, [NSString stringWithFormat:
            @"守护处理异常 %@ %@", exception.name ?: @"?",
            exception.reason ?: @"?"]);
    }
    // 强制校验：处理完必须有非空 result 或非空 .err。translate
    // 空 result 不是合法结果（OCR 未识别/扫码无码才合法空），
    // 一律补写 .err 真实状态，客户端不再拿到空文件吞成
    // 「未返回译文」。其余类型两者皆缺/皆空同样补 .err。
    long long resultSize = STToolFileSize(resultPath);
    long long errSize = STToolFileSize(errPath);
    BOOL noOutput = errSize <= 0 &&
        (resultSize < 0 ||
         ([type isEqualToString:@"translate"] && resultSize == 0));
    if (noOutput) {
        STToolLog(@"request %@ no output resultSize=%lld errSize=%lld",
                  type, resultSize, errSize);
        STToolFail(resultPath, [NSString stringWithFormat:
            @"守护未写出结果（type=%@ result%@ err%@）", type,
            resultSize < 0 ? @"缺失" : @"为空",
            errSize < 0 ? @"缺失" : @"为空"]);
    }
    alarm(0);
    gSTWatchdogErrPath[0] = '\0';
    STToolLog(@"request done type=%@ elapsed=%.0fms", type,
              -started.timeIntervalSinceNow * 1000.0);
}

// Vision 预热：守护启动后后台小图跑一次 accurate 请求，把
// 模型加载/编译成本提前付掉，首个真实 OCR 不再等冷启动。
// 独立线程不阻塞主循环与心跳；与真实请求并发 perform 用各自
// request/handler，KeepAlive 已加锁。预热图画几条黑杠模拟文字
// 行（纯白图可能走快速路径不加载完整模型）。
static void *STToolPrewarmThread(void *unused) {
    (void)unused;
    @autoreleasepool {
        NSDate *started = [NSDate date];
        size_t w = 640, h = 200;
        CGColorSpaceRef srgb =
            CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(
            NULL, w, h, 8, w * 4, srgb,
            (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst |
                           kCGBitmapByteOrder32Little));
        if (srgb) CGColorSpaceRelease(srgb);
        if (!ctx) return NULL;
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
        for (int row = 0; row < 4; row++)
            for (int col = 0; col < 12; col++)
                CGContextFillRect(ctx, CGRectMake(
                    24 + col * 48, 24 + row * 44, 32, 24));
        CGImageRef image = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (!image) return NULL;
        BOOL rev3 = [NSProcessInfo.processInfo
            isOperatingSystemAtLeastVersion:
                (NSOperatingSystemVersion){16, 0, 0}];
        NSUInteger revision = rev3 ? VNRecognizeTextRequestRevision3
                                   : VNRecognizeTextRequestRevision2;
        VNRecognizeTextRequest *request =
            [[VNRecognizeTextRequest alloc] init];
        STToolKeepAlive(request);
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.revision = revision;
        // 预热常用多语言模型（不预热全部语种，免启动加载十几个模型
        // 拖慢守护/占内存；自动档其余语种首用时系统按需加载）。
        // 预热顺序与识别定序一致：简中>英文>越南语>繁中>韩>日。
        request.recognitionLanguages = STToolSupportedLanguages(
            @"zh-Hans,en-US,vi-VN,zh-Hant,ko-KR,ja-JP", revision);
        request.usesLanguageCorrection = NO;
        if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
                @selector(setUsesCPUOnly:), NO);
        STToolPerform(@"ocr prewarm", STToolHandler(image), request);
        CGImageRelease(image);
        STToolLog(@"ocr prewarm done ms=%.0f footprintMB=%lld",
                  -started.timeIntervalSinceNow * 1000.0,
                  STToolFootprintMB());
    }
    return NULL;
}

// 心跳独立线程：主线程串行跑 Vision/翻译时心跳不断，SB 侧
// 6 秒存活判定不会把忙碌中的守护误判为未运行。
static void *STToolHeartbeatThread(void *unused) {
    (void)unused;
    while (YES) {
        @autoreleasepool {
            STToolHeartbeat();
        }
        sleep(1);
    }
    return NULL;
}

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        // 第一件事抬 jetsam 上限到 256MB（设 HOME 之前，Clippa
        // clippad 同款）；日志行等共享目录建好再打。
        NSString *memlimitLog = STToolRaiseMemlimit();
        NSString *dir = STToolSharedDir();
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
            withIntermediateDirectories:YES attributes:nil error:nil];
        // 日志超 128KB 截断，避免无限增长。
        NSString *logPath = [dir stringByAppendingPathComponent:@"stocrtool.log"];
        struct stat logStat = {0};
        if (stat(logPath.fileSystemRepresentation, &logStat) == 0 &&
            logStat.st_size > 131072)
            truncate(logPath.fileSystemRepresentation, 0);
        // Vision/Espresso 要写模型缓存，HOME/TMPDIR 指向 mobile
        // 可写位置（launchd 环境极简）；必须在首次 Vision 前设好。
        setenv("HOME", "/var/mobile", 1);
        setenv("CFFIXED_USER_HOME", "/var/mobile", 1);
        setenv("TMPDIR", dir.fileSystemRepresentation, 1);
        STToolLog(@"daemon start uid=%d version=%s (in-process, no fork)",
                  (int)getuid(), STToolVersion);
        STToolLog(@"%@", memlimitLog);
        STToolStartupProbe();
        pthread_t heartbeatThread;
        if (pthread_create(&heartbeatThread, NULL,
                           STToolHeartbeatThread, NULL) == 0)
            pthread_detach(heartbeatThread);
        else
            STToolLog(@"heartbeat thread create fail errno=%d", errno);
        pthread_t prewarmThread;
        if (pthread_create(&prewarmThread, NULL,
                           STToolPrewarmThread, NULL) == 0)
            pthread_detach(prewarmThread);
        else
            STToolLog(@"prewarm thread create fail errno=%d", errno);
        // Darwin 通知信号量唤醒：旧版 30ms 睡眠轮询+空转扫
        // 目录，请求平均白等约 15ms、空闲还一直扫盘。通知
        // 到即醒接单；250ms 超时兜底扫一次防通知丢失。
        dispatch_semaphore_t wake =
            dispatch_semaphore_create(0);
        int notifyToken = 0;
        notify_register_dispatch(
            "com.netskao.screenshottools.ocr.request", &notifyToken,
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
            ^(int token) {
                (void)token;
                dispatch_semaphore_signal(wake);
            });
        while (YES) {
            @autoreleasepool {
                BOOL didWork = NO;
                DIR *d = opendir(dir.fileSystemRepresentation);
                if (d) {
                    struct dirent *entry;
                    while ((entry = readdir(d)) != NULL) {
                        NSString *name = [NSString
                            stringWithUTF8String:entry->d_name];
                        if ([name hasPrefix:@"ocr_req_"] &&
                            [name hasSuffix:@".req"]) {
                            STToolProcessRequest(
                                [dir stringByAppendingPathComponent:name]);
                            didWork = YES;
                        }
                    }
                    closedir(d);
                }
                if (!didWork)
                    dispatch_semaphore_wait(wake,
                        dispatch_time(DISPATCH_TIME_NOW,
                            (int64_t)(0.25 * NSEC_PER_SEC)));
            }
        }
    }
    return 0;
}
