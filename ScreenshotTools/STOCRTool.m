// stocrtool：OCR/扫码/系统翻译守护进程（学 Snapper3 snapper3ocrd /
// Clippa clippad：LaunchDaemon 随包发布、mobile 用户、KeepAlive）。
// Vision 与 LTTranslator 只在这里跑：SpringBoard 内跑 Vision 会在
// ANE 模型 dealloc 时崩进安全模式，从 SB spawn 子进程又继承 SB
// 沙盒使 perform 全败。launchd 拉起的守护进程两者皆无。
//
// 协议：轮询共享目录 ocr_req_*.req（四行：类型 ocr|scan|translate /
// 参数 / 载荷路径 / 结果路径），Darwin 通知唤醒、轮询兜底；每秒
// 更新心跳文件 mtime 供 SB 侧判断存活。每请求 fork 子进程处理：
// 子进程写结果（失败写 <result>.err，内容为可 toast 的原因）后
// 直接 _exit，永不 dealloc Vision/ANE 对象，崩溃也只死子进程，
// 父进程 waitpid 后继续服务。
#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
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
#import <sys/wait.h>
#import <dirent.h>
#import <notify.h>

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
    NSString *logPath = [STToolSharedDir()
        stringByAppendingPathComponent:@"stocrtool.log"];
    int fd = open(logPath.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_APPEND, 0666);
    if (fd < 0) return;
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length) {
        ssize_t written = write(fd, data.bytes, data.length);
        (void)written;
        fsync(fd);
    }
    close(fd);
}

// 结果落盘：临时文件 → fsync → rename，SB 侧读到的永远是完整文件。
static BOOL STToolWriteResult(NSString *path, NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp%d", path, (int)getpid()];
    int fd = open(tmpPath.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
    if (fd < 0) return NO;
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
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    chmod(path.fileSystemRepresentation, 0666);
    return YES;
}

static void STToolFail(NSString *resultPath, NSString *message) {
    STToolLog(@"fail %@", message);
    STToolWriteResult([resultPath stringByAppendingString:@".err"], message);
}

// PNG → 标准 sRGB 不透明位图（排除 P3/alpha 格式干扰 Vision）；
// invert 时反色（深底码扫码兜底）。
static CGImageRef STToolLoadImage(NSString *path, BOOL invert) {
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (!image) return NULL;
    size_t w = CGImageGetWidth(image);
    size_t h = CGImageGetHeight(image);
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

// ------------------------------------------------ OCR

// 把想要的语言映射为该 revision 支持表的原样字符串（支持表里
// 中文可能是 zh-Hans 也可能带地区后缀，传表外字符串 perform 会败）。
static NSString *STToolSupportedLanguage(NSString *wanted, NSUInteger revision) {
    NSArray<NSString *> *supported = nil;
    if ([VNRecognizeTextRequest respondsToSelector:
            @selector(supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:)])
        supported = [VNRecognizeTextRequest
            supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
            revision:revision error:nil];
    for (NSString *lang in supported ?: @[]) {
        if ([lang isEqualToString:wanted] ||
            [lang hasPrefix:[wanted stringByAppendingString:@"-"]] ||
            [wanted hasPrefix:[lang stringByAppendingString:@"-"]])
            return lang;
    }
    return wanted;
}

static void STToolOCR(NSString *imagePath, NSString *language,
                      NSString *resultPath) {
    CGImageRef cgImage = STToolLoadImage(imagePath, NO);
    if (!cgImage) {
        STToolFail(resultPath, @"图片读取失败");
        return;
    }
    // iOS 16+ revision 3（中文模型质变），15 用 revision 2。
    BOOL rev3 = [NSProcessInfo.processInfo
        isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
    NSUInteger revision = rev3 ? VNRecognizeTextRequestRevision3
                               : VNRecognizeTextRequestRevision2;
    NSString *lang = STToolSupportedLanguage(
        language.length ? language : @"zh-Hans", revision);
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.revision = revision;
    // 单语言：多语言列表会让英文模型抢走中文（拉丁乱码）。
    request.recognitionLanguages = @[lang];
    request.usesLanguageCorrection = YES;
    if ([request respondsToSelector:@selector(setAutomaticallyDetectsLanguage:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setAutomaticallyDetectsLanguage:), NO);
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    NSError *error = nil;
    BOOL performed = NO;
    @try {
        performed = [handler performRequests:@[request] error:&error];
    } @catch (NSException *exception) {
        STToolLog(@"ocr exception %@ reason=%@",
                  exception.name ?: @"?", exception.reason ?: @"?");
    }
    if (!performed) {
        STToolLog(@"ocr perform fail rev=%lu lang=%@ error=%@ code=%ld %@",
                  (unsigned long)revision, lang, error.domain ?: @"-",
                  (long)error.code, error.localizedDescription ?: @"");
        STToolFail(resultPath, @"系统 Vision 识别失败，请重试");
        return;
    }
    NSMutableArray<VNRecognizedTextObservation *> *obsList =
        [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        if (top.string.length && top.confidence >= 0.1)
            [obsList addObject:obs];
    }
    // 按行排序：同行（纵向重叠过半）左→右，否则上→下
    //（Vision 坐标原点左下，maxY 大者在上）。
    [obsList sortUsingComparator:^NSComparisonResult(
        VNRecognizedTextObservation *a, VNRecognizedTextObservation *b) {
        CGRect ba = a.boundingBox, bb = b.boundingBox;
        CGFloat overlap = MIN(CGRectGetMaxY(ba), CGRectGetMaxY(bb)) -
                          MAX(CGRectGetMinY(ba), CGRectGetMinY(bb));
        CGFloat minH = MIN(ba.size.height, bb.size.height);
        if (minH > 0 && overlap > minH * 0.5)
            return ba.origin.x < bb.origin.x ? NSOrderedAscending
                                             : NSOrderedDescending;
        return CGRectGetMaxY(ba) > CGRectGetMaxY(bb)
            ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    CGRect lineBox = CGRectNull;
    for (VNRecognizedTextObservation *obs in obsList) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        CGRect box = obs.boundingBox;
        BOOL sameLine = !CGRectIsNull(lineBox) &&
            (MIN(CGRectGetMaxY(lineBox), CGRectGetMaxY(box)) -
             MAX(CGRectGetMinY(lineBox), CGRectGetMinY(box))) >
                MIN(lineBox.size.height, box.size.height) * 0.5;
        if (sameLine && lines.count) {
            NSString *prev = lines.lastObject;
            BOOL needSpace = prev.length && top.string.length &&
                ![prev hasSuffix:@" "] &&
                [[NSCharacterSet alphanumericCharacterSet]
                    characterIsMember:[prev characterAtIndex:prev.length - 1]] &&
                [[NSCharacterSet alphanumericCharacterSet]
                    characterIsMember:[top.string characterAtIndex:0]];
            lines[lines.count - 1] = [prev stringByAppendingFormat:
                @"%@%@", needSpace ? @" " : @"", top.string];
            lineBox = CGRectUnion(lineBox, box);
        } else {
            [lines addObject:top.string];
            lineBox = box;
        }
    }
    NSString *text = [lines componentsJoinedByString:@"\n"];
    STToolLog(@"ocr ok rev=%lu lang=%@ lines=%lu chars=%lu",
              (unsigned long)revision, lang,
              (unsigned long)lines.count, (unsigned long)text.length);
    if (!STToolWriteResult(resultPath, text))
        STToolFail(resultPath, @"识别结果写入失败");
}

// ------------------------------------------------ 扫码

static NSArray<NSString *> *STToolScanOnce(CGImageRef cgImage) {
    VNDetectBarcodesRequest *request = [[VNDetectBarcodesRequest alloc] init];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    NSError *error = nil;
    BOOL performed = NO;
    @try {
        performed = [handler performRequests:@[request] error:&error];
    } @catch (NSException *exception) {
        STToolLog(@"scan exception %@ reason=%@",
                  exception.name ?: @"?", exception.reason ?: @"?");
    }
    if (!performed) return @[];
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
    NSArray<NSString *> *payloads = STToolScanOnce(cgImage);
    if (!payloads.count) {
        CGImageRef inverted = STToolLoadImage(imagePath, YES);
        if (inverted) payloads = STToolScanOnce(inverted);
    }
    STToolLog(@"scan ok payloads=%lu", (unsigned long)payloads.count);
    if (!STToolWriteResult(resultPath,
            [payloads componentsJoinedByString:@"\n"]))
        STToolFail(resultPath, @"扫码结果写入失败");
}

// ------------------------------------------------ 系统翻译

// Apple 私有 Translation 框架 LTTranslator（Clippa 同款，iOS 15+）。
// 全部动态探测；子进程内跑，崩溃只死子进程，SB 侧回退谷歌。
static void STToolTranslate(NSString *textPath, NSString *targetLocaleId,
                            NSString *resultPath) {
    NSString *text = [NSString stringWithContentsOfFile:textPath
        encoding:NSUTF8StringEncoding error:nil];
    if (!text.length) {
        STToolFail(resultPath, @"没有可翻译的文字");
        return;
    }
    dlopen("/System/Library/PrivateFrameworks/Translation.framework/Translation",
           RTLD_LAZY);
    Class translatorClass = NSClassFromString(@"LTTranslator");
    Class requestClass = NSClassFromString(@"LTParagraphTranslationRequest");
    if (!translatorClass || !requestClass) {
        STToolFail(resultPath, @"系统翻译框架不可用");
        return;
    }
    NSLocale *target = [NSLocale localeWithLocaleIdentifier:
        targetLocaleId.length ? targetLocaleId : @"zh-CN"];
    __block NSString *translated = nil;
    __block NSString *failure = nil;
    __block BOOL finished = NO;
    @try {
        id translator = nil;
        SEL initSel = @selector(initWithSourceLocale:targetLocale:);
        if ([translatorClass instancesRespondToSelector:initSel]) {
            translator = ((id (*)(id, SEL, id, id))objc_msgSend)(
                [translatorClass alloc], initSel, nil, target);
        } else {
            translator = [[translatorClass alloc] init];
            if ([translator respondsToSelector:@selector(setTargetLocale:)])
                [translator setValue:target forKey:@"targetLocale"];
        }
        id request = nil;
        NSArray *paragraphs = [text componentsSeparatedByString:@"\n"];
        SEL reqInit = @selector(initWithParagraphs:sourceLocale:targetLocale:);
        if ([requestClass instancesRespondToSelector:reqInit]) {
            request = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
                [requestClass alloc], reqInit, paragraphs, nil, target);
        } else {
            request = [[requestClass alloc] init];
            if ([request respondsToSelector:@selector(setParagraphs:)])
                [request setValue:paragraphs forKey:@"paragraphs"];
            if ([request respondsToSelector:@selector(setTargetLocale:)])
                [request setValue:target forKey:@"targetLocale"];
        }
        SEL withCompletion = @selector(translate:useDedicatedTextMachPort:completion:);
        if (!translator || !request ||
            ![translator respondsToSelector:withCompletion]) {
            STToolFail(resultPath, @"系统翻译入口不可用");
            return;
        }
        void (^handleResult)(id, NSError *) = ^(id result, NSError *error) {
            if (error) {
                failure = error.localizedDescription ?: @"系统翻译失败";
                finished = YES;
                return;
            }
            NSMutableArray *lines = [NSMutableArray array];
            id paras = nil;
            @try { paras = [result valueForKey:@"paragraphs"]; }
            @catch (__unused NSException *e) {}
            if ([paras isKindOfClass:NSArray.class]) {
                for (id para in (NSArray *)paras) {
                    NSString *t = nil;
                    if ([para isKindOfClass:NSString.class]) t = para;
                    else @try { t = [para valueForKey:@"translatedText"]; }
                         @catch (__unused NSException *e) {}
                    [lines addObject:[t isKindOfClass:NSString.class] ? t : @""];
                }
            }
            if (!lines.count && [result isKindOfClass:NSString.class])
                [lines addObject:result];
            NSString *joined = [lines componentsJoinedByString:@"\n"];
            BOOL hasContent = [joined stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
            if (hasContent) translated = joined;
            else failure = @"系统翻译未返回译文";
            finished = YES;
        };
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
            translator, withCompletion, request, NO, handleResult);
        // 回调可能落在主队列：转 runloop 等，最多 8 秒（首次可能
        // 要下载语言包，超时由 SB 侧回退谷歌）。
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
        while (!finished && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop]
                runMode:NSDefaultRunLoopMode
                beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        (void)translator;
        (void)request;
    } @catch (NSException *exception) {
        STToolLog(@"translate exception %@ reason=%@",
                  exception.name ?: @"?", exception.reason ?: @"?");
        failure = @"系统翻译异常";
    }
    if (translated.length) {
        STToolLog(@"translate ok chars=%lu", (unsigned long)translated.length);
        if (!STToolWriteResult(resultPath, translated))
            STToolFail(resultPath, @"译文写入失败");
    } else {
        STToolFail(resultPath, failure ?: @"系统翻译超时");
    }
}

// ------------------------------------------------ 守护进程主循环

static void STToolProcessRequest(NSString *reqPath) {
    NSString *content = [NSString stringWithContentsOfFile:reqPath
        encoding:NSUTF8StringEncoding error:nil];
    // 先删请求再处理：子进程崩溃也不会重复处理。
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
    pid_t pid = fork();
    if (pid == 0) {
        // 子进程：Vision/Espresso 要写模型缓存，HOME/TMPDIR 指向
        // mobile 可写位置（launchd 环境极简）。
        setenv("HOME", "/var/mobile", 1);
        setenv("CFFIXED_USER_HOME", "/var/mobile", 1);
        setenv("TMPDIR", STToolSharedDir().fileSystemRepresentation, 1);
        @autoreleasepool {
            if ([type isEqualToString:@"ocr"])
                STToolOCR(payloadPath, arg, resultPath);
            else if ([type isEqualToString:@"scan"])
                STToolScan(payloadPath, resultPath);
            else if ([type isEqualToString:@"translate"])
                STToolTranslate(payloadPath, arg, resultPath);
            else
                STToolFail(resultPath, @"未知请求类型");
        }
        fflush(NULL);
        // 直接 _exit：不走 Vision/ANE 对象 dealloc（崩溃点）。
        _exit(0);
    }
    if (pid < 0) {
        STToolLog(@"fork fail errno=%d %s", errno, strerror(errno));
        STToolFail(resultPath, @"识别组件启动失败，请重试");
        return;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (WIFSIGNALED(status)) {
        STToolLog(@"child signal %d type=%@", WTERMSIG(status), type);
        // 子进程崩溃且没写结果/.err 时补写失败，SB 不必等满超时。
        if (access(resultPath.fileSystemRepresentation, F_OK) != 0 &&
            access([resultPath stringByAppendingString:@".err"]
                       .fileSystemRepresentation, F_OK) != 0)
            STToolFail(resultPath, @"识别组件异常退出，请重试");
    }
}

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSString *dir = STToolSharedDir();
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
            withIntermediateDirectories:YES attributes:nil error:nil];
        // 日志超 128KB 截断，避免无限增长。
        NSString *logPath = [dir stringByAppendingPathComponent:@"stocrtool.log"];
        struct stat logStat = {0};
        if (stat(logPath.fileSystemRepresentation, &logStat) == 0 &&
            logStat.st_size > 131072)
            truncate(logPath.fileSystemRepresentation, 0);
        STToolLog(@"daemon start uid=%d", (int)getuid());
        int notifyToken = 0;
        notify_register_check("com.netskao.screenshottools.ocr.request",
                              &notifyToken);
        NSString *heartbeat = [dir stringByAppendingPathComponent:
            @"ocr_daemon.alive"];
        time_t lastHeartbeat = 0;
        while (YES) {
            @autoreleasepool {
                time_t now = time(NULL);
                if (now != lastHeartbeat) {
                    lastHeartbeat = now;
                    int hb = open(heartbeat.fileSystemRepresentation,
                                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
                    if (hb >= 0) {
                        char buf[32];
                        int len = snprintf(buf, sizeof(buf), "%d\n",
                                           (int)getpid());
                        if (len > 0) {
                            ssize_t written = write(hb, buf, (size_t)len);
                            (void)written;
                        }
                        close(hb);
                        chmod(heartbeat.fileSystemRepresentation, 0666);
                    }
                }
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
                if (!didWork) {
                    int check = 0;
                    notify_check(notifyToken, &check);
                    // 有通知唤醒则短睡快响应，否则 250ms 轮询。
                    usleep(check ? 20000 : 250000);
                }
            }
        }
    }
    return 0;
}
