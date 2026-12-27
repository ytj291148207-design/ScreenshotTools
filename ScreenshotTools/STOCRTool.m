// stocrtool：独立进程 Vision OCR（学 Snapper3 snapper3ocrd）。
// SpringBoard 内跑 Vision 会在 ANE 模型 dealloc 时信号量崩溃进安全
// 模式（.ips 实证），故识别全部在本工具进程内完成；本进程崩溃不
// 影响 SpringBoard。用法：stocrtool <image.png> <lang1,lang2> <result.txt>
// 成功（包括未识别到文字）写 result.txt 并 exit 0；失败 exit 非 0：
// 2 参数、3 读图、4 Vision perform 全败、5 结果落盘、6 未捕获异常。
//
// 诊断：每阶段同步写共享目录 stocrtool.log（open/write/fsync，不经
// Foundation 缓冲，崩溃/被杀前已落盘）并镜像到 stderr（SB 侧重定向
// 到 stocrtool-spawn.log，连 dyld/AMFI 阶段的报错也能留痕）。
// 信号处理只记录当前阶段后恢复默认重抛，退出 status 保持真实信号。
#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <unistd.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <stdarg.h>
#import <fcntl.h>
#import <signal.h>
#import <errno.h>
#import <time.h>
#import <sys/stat.h>

static int gSTToolLogFd = -1;
static char gSTToolStage[64] = "start";

static void STToolSetStage(const char *stage) {
    strncpy(gSTToolStage, stage ?: "?", sizeof(gSTToolStage) - 1);
    gSTToolStage[sizeof(gSTToolStage) - 1] = '\0';
}

static void STToolLogRaw(const char *line, size_t length) {
    if (gSTToolLogFd >= 0) {
        ssize_t written = write(gSTToolLogFd, line, length);
        (void)written;
        fsync(gSTToolLogFd);
    }
    ssize_t written = write(STDERR_FILENO, line, length);
    (void)written;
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
    NSString *line = [NSString stringWithFormat:@"[%s][stocrtool pid=%d stage=%s] %@\n",
                      timeBuffer, (int)getpid(), gSTToolStage, message ?: @""];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length) STToolLogRaw((const char *)data.bytes, data.length);
}

// 异步信号安全：只用 write 记录阶段，随后恢复默认处理并重抛，
// 让 SB 侧 waitpid 看到真实信号（SIGKILL 无法捕获，靠阶段日志定位）。
static void STToolSignalHandler(int signalNumber) {
    char buffer[160];
    int length = snprintf(buffer, sizeof(buffer),
        "[stocrtool pid=%d] signal %d at stage=%s\n",
        (int)getpid(), signalNumber, gSTToolStage);
    if (length > 0) {
        if (gSTToolLogFd >= 0) {
            ssize_t written = write(gSTToolLogFd, buffer, (size_t)length);
            (void)written;
            fsync(gSTToolLogFd);
        }
        ssize_t written = write(STDERR_FILENO, buffer, (size_t)length);
        (void)written;
    }
    signal(signalNumber, SIG_DFL);
    raise(signalNumber);
    _exit(128 + signalNumber);
}

static void STToolExceptionHandler(NSException *exception) {
    STToolLog(@"uncaught exception %@ reason=%@",
              exception.name ?: @"?", exception.reason ?: @"?");
    fflush(NULL);
    _exit(6);
}

static void STToolOpenLog(NSString *resultPath) {
    NSString *dir = resultPath.stringByDeletingLastPathComponent;
    if (!dir.length)
        dir = @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
    NSString *logPath = [dir stringByAppendingPathComponent:@"stocrtool.log"];
    gSTToolLogFd = open(logPath.fileSystemRepresentation,
                        O_CREAT | O_WRONLY | O_APPEND, 0666);
    if (gSTToolLogFd >= 0) {
        // 日志超 128KB 截断，避免无限增长。
        struct stat st = {0};
        if (fstat(gSTToolLogFd, &st) == 0 && st.st_size > 131072) {
            ftruncate(gSTToolLogFd, 0);
            lseek(gSTToolLogFd, 0, SEEK_SET);
        }
    }
}

// 结果落盘：写临时文件 → fsync → rename → fsync 目录，保证 _exit
// 或紧随其后的崩溃都不会丢结果；SB 侧也会在异常退出时先查结果。
static BOOL STToolWriteResult(NSString *path, NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp%d", path, (int)getpid()];
    int fd = open(tmpPath.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
    if (fd < 0) {
        STToolLog(@"result open fail %@ errno=%d %s", tmpPath, errno, strerror(errno));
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
        STToolLog(@"result write/rename fail errno=%d %s", errno, strerror(errno));
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    NSString *dir = path.stringByDeletingLastPathComponent;
    int dirFd = open(dir.fileSystemRepresentation, O_RDONLY);
    if (dirFd >= 0) { fsync(dirFd); close(dirFd); }
    return YES;
}

static void STToolExit(int code) {
    STToolSetStage("exit");
    STToolLog(@"exit code=%d", code);
    fflush(NULL);
    if (gSTToolLogFd >= 0) fsync(gSTToolLogFd);
    // 直接 _exit：不走 Vision/ANE 对象 dealloc（崩溃点）。
    _exit(code);
}

// 按 revision 的支持表把想要的语言映射为支持表原样字符串；
// 中文只用单语言（多语言列表会让中文被英文模型抢走变拉丁乱码）。
static NSArray<NSString *> *STToolPrimaryLanguages(NSArray<NSString *> *wanted,
                                                   NSInteger revision) {
    NSArray<NSString *> *supported = nil;
    if ([VNRecognizeTextRequest respondsToSelector:
            @selector(supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:)])
        supported = [VNRecognizeTextRequest
            supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
            revision:(NSUInteger)revision error:nil];
    STToolLog(@"supported rev=%ld langs=%@", (long)revision,
              [supported componentsJoinedByString:@","] ?: @"(nil)");
    NSMutableArray<NSString *> *languages = [NSMutableArray array];
    for (NSString *lang in wanted) {
        NSString *match = lang;
        for (NSString *sup in supported ?: @[]) {
            if ([sup isEqualToString:lang] ||
                [sup hasPrefix:[lang stringByAppendingString:@"-"]] ||
                [lang hasPrefix:[sup stringByAppendingString:@"-"]]) {
                match = sup;
                break;
            }
        }
        if (![languages containsObject:match]) [languages addObject:match];
    }
    BOOL chinese = [languages.firstObject hasPrefix:@"zh"];
    return (chinese && languages.count > 1) ? @[languages.firstObject] : languages;
}

typedef struct {
    NSInteger revision;
    VNRequestTextRecognitionLevel level;
    BOOL cpuOnly;
    BOOL background;
    const char *label;
} STToolAttempt;

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // 先开日志（参数不全时落默认共享目录），再装信号/异常处理。
        STToolOpenLog(argc >= 4 ? [NSString stringWithUTF8String:argv[3]] : nil);
        signal(SIGSEGV, STToolSignalHandler);
        signal(SIGBUS, STToolSignalHandler);
        signal(SIGABRT, STToolSignalHandler);
        signal(SIGILL, STToolSignalHandler);
        signal(SIGFPE, STToolSignalHandler);
        signal(SIGPIPE, SIG_IGN);
        NSSetUncaughtExceptionHandler(STToolExceptionHandler);
#if defined(__arm64e__)
        const char *arch = "arm64e";
#elif defined(__arm64__)
        const char *arch = "arm64";
#else
        const char *arch = "other";
#endif
        STToolLog(@"start argc=%d arch=%s uid=%d gid=%d HOME=%s TMPDIR=%s",
                  argc, arch, (int)getuid(), (int)getgid(),
                  getenv("HOME") ?: "(unset)", getenv("TMPDIR") ?: "(unset)");
        if (argc < 4) {
            STToolLog(@"bad args, usage: stocrtool <image.png> <langs> <result.txt>");
            STToolExit(2);
        }
        NSString *imagePath = [NSString stringWithUTF8String:argv[1]];
        NSString *languageArg = [NSString stringWithUTF8String:argv[2]];
        NSString *resultPath = [NSString stringWithUTF8String:argv[3]];
        STToolLog(@"args image=%@ langs=%@ result=%@", imagePath, languageArg, resultPath);
        if (!imagePath.length || !resultPath.length) STToolExit(2);

        // Vision/Espresso 要写模型缓存：HOME/TMPDIR 缺失时补共享位置，
        // 避免继承 SpringBoard 环境时落到不可写目录导致 perform 失败。
        if (!getenv("HOME") || !getenv("HOME")[0])
            setenv("HOME", "/var/mobile", 1);
        NSString *resultDir = resultPath.stringByDeletingLastPathComponent;
        if (resultDir.length && (!getenv("TMPDIR") || !getenv("TMPDIR")[0]))
            setenv("TMPDIR", resultDir.fileSystemRepresentation, 1);

        STToolSetStage("load-image");
        struct stat imageStat = {0};
        if (stat(imagePath.fileSystemRepresentation, &imageStat) == 0)
            STToolLog(@"image file size=%lld mode=%o",
                      (long long)imageStat.st_size, (unsigned)imageStat.st_mode);
        else
            STToolLog(@"image stat fail errno=%d %s", errno, strerror(errno));
        CGImageRef cgImage = NULL;
        NSURL *url = [NSURL fileURLWithPath:imagePath];
        CGImageSourceRef source = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)url, NULL);
        if (source) {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, NULL);
            CFRelease(source);
        }
        if (!cgImage) {
            STToolLog(@"image decode fail");
            STToolExit(3);
        }
        STToolLog(@"image decoded %zux%zu",
                  CGImageGetWidth(cgImage), CGImageGetHeight(cgImage));

        NSArray<NSString *> *wanted = [languageArg componentsSeparatedByString:@","];
        if (!wanted.count || !wanted.firstObject.length)
            wanted = @[@"zh-Hans", @"en-US"];

        BOOL rev3 = [NSProcessInfo.processInfo
            isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
        NSInteger preferredRevision = rev3
            ? (NSInteger)VNRecognizeTextRequestRevision3
            : (NSInteger)VNRecognizeTextRequestRevision2;

        // 尝试链：先 Snapper 守护进程同款（CPUOnly+后台，避 ANE），
        // perform 失败再逐步放宽（普通路径 → rev2 → fast），任一
        // 成功即停；崩溃则靠阶段日志定位是哪一档出的问题。
        STToolAttempt attempts[4];
        int attemptCount = 0;
        attempts[attemptCount++] = (STToolAttempt){
            preferredRevision, VNRequestTextRecognitionLevelAccurate, YES, YES, "snapper"};
        attempts[attemptCount++] = (STToolAttempt){
            preferredRevision, VNRequestTextRecognitionLevelAccurate, NO, NO, "normal"};
        if (preferredRevision != (NSInteger)VNRecognizeTextRequestRevision2)
            attempts[attemptCount++] = (STToolAttempt){
                (NSInteger)VNRecognizeTextRequestRevision2,
                VNRequestTextRecognitionLevelAccurate, NO, NO, "rev2"};
        attempts[attemptCount++] = (STToolAttempt){
            (NSInteger)VNRecognizeTextRequestRevision2,
            VNRequestTextRecognitionLevelFast, NO, NO, "fast"};

        VNRecognizeTextRequest *request = nil;
        BOOL performed = NO;
        for (int i = 0; i < attemptCount && !performed; i++) {
            STToolAttempt attempt = attempts[i];
            STToolSetStage("perform");
            NSArray<NSString *> *primary =
                STToolPrimaryLanguages(wanted, attempt.revision);
            STToolLog(@"attempt %d %s rev=%ld level=%ld cpuOnly=%d background=%d langs=%@",
                      i, attempt.label, (long)attempt.revision, (long)attempt.level,
                      attempt.cpuOnly, attempt.background,
                      [primary componentsJoinedByString:@","]);
            VNRecognizeTextRequest *candidate =
                [[VNRecognizeTextRequest alloc] init];
            candidate.recognitionLevel = attempt.level;
            candidate.revision = (NSUInteger)attempt.revision;
            if ([candidate respondsToSelector:@selector(setAutomaticallyDetectsLanguage:)])
                ((void (*)(id, SEL, BOOL))objc_msgSend)(candidate,
                    @selector(setAutomaticallyDetectsLanguage:), NO);
            candidate.recognitionLanguages = primary;
            candidate.usesLanguageCorrection = YES;
            // 最后设置（改 revision/语言可能重置）。
            if ([candidate respondsToSelector:@selector(setPreferBackgroundProcessing:)])
                ((void (*)(id, SEL, BOOL))objc_msgSend)(candidate,
                    @selector(setPreferBackgroundProcessing:), attempt.background);
            if ([candidate respondsToSelector:@selector(setUsesCPUOnly:)])
                ((void (*)(id, SEL, BOOL))objc_msgSend)(candidate,
                    @selector(setUsesCPUOnly:), attempt.cpuOnly);
            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
                initWithCGImage:cgImage
                    orientation:kCGImagePropertyOrientationUp options:@{}];
            NSError *performError = nil;
            @try {
                performed = [handler performRequests:@[candidate]
                                               error:&performError];
            } @catch (NSException *exception) {
                performed = NO;
                STToolLog(@"attempt %d exception %@ reason=%@", i,
                          exception.name ?: @"?", exception.reason ?: @"?");
            }
            STToolLog(@"attempt %d performed=%d error=%@ code=%ld %@",
                      i, performed, performError.domain ?: @"-",
                      (long)performError.code,
                      performError.localizedDescription ?: @"");
            if (performed) request = candidate;
        }
        if (!performed || !request) {
            STToolLog(@"all attempts failed");
            STToolExit(4);
        }

        STToolSetStage("collect");
        NSMutableArray<VNRecognizedTextObservation *> *obsList =
            [NSMutableArray array];
        for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
            VNRecognizedText *top = [obs topCandidates:1].firstObject;
            if (top.string.length && top.confidence >= 0.25)
                [obsList addObject:obs];
        }
        STToolLog(@"observations raw=%lu kept=%lu",
                  (unsigned long)(request.results.count),
                  (unsigned long)obsList.count);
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
        STToolSetStage("write-result");
        NSString *resultText = [lines componentsJoinedByString:@"\n"];
        if (!STToolWriteResult(resultPath, resultText)) STToolExit(5);
        STToolLog(@"result written lines=%lu chars=%lu",
                  (unsigned long)lines.count, (unsigned long)resultText.length);
        STToolExit(0);
    }
}
