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
// 参数 / 载荷路径 / 结果路径），Darwin 通知唤醒、轮询兜底；每秒
// 更新心跳文件 mtime 供 SB 侧判断存活。每请求 fork 子进程处理：
// 子进程写结果（失败写 <result>.err，内容为可 toast 的原因）后
// 直接 _exit，永不 dealloc Vision/ANE 对象，崩溃也只死子进程，
// 父进程 waitpid 后继续服务。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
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
#import <signal.h>
#import <dirent.h>
#import <notify.h>

// 子进程内强引用 Vision/翻译对象直到 _exit：ARC 局部变量在函数
// 返回时释放会走 dealloc（正是 ANE 崩溃点），挂到静态数组上永不
// 释放，进程退出由内核回收。
static void STToolKeepAlive(id object) {
    static NSMutableArray *kept = nil;
    if (!kept) kept = [NSMutableArray array];
    if (object) [kept addObject:object];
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
    // 大图先缩到宽 2000 内再喂 Vision（DeepSeek 方案 1600-2000：
    // 截图原宽 1170-1290 不触发，长图/拼图大图提速且精度掉得少）。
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
    CGImageRef cgImage = STToolLoadImageScaled(imagePath, NO, 2000);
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
    STToolKeepAlive(request);
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.revision = revision;
    // 单语言：多语言列表会让英文模型抢走中文（拉丁乱码）。
    request.recognitionLanguages = @[lang];
    request.usesLanguageCorrection = YES;
    // minimumTextHeight 默认 1/32 图高：全屏截图正文约 40/2532
    // ≈0.016，低于默认门槛会被整行丢弃（报未识别到文字）。
    // 压到 0.008 让小字也进观测，噪点靠置信度过滤。
    if ([request respondsToSelector:@selector(setMinimumTextHeight:)])
        ((void (*)(id, SEL, float))objc_msgSend)(request,
            @selector(setMinimumTextHeight:), 0.008f);
    // Clippa 普通 OCR（非 blocks）设 usesCPUOnly=YES：完全绕开
    // ANE，CPU 识别截图尺寸足够，且无 ANE dealloc 崩溃面。
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), YES);
    // 对齐 Clippa：用请求实例的支持语言表校验（其不设 revision、
    // 不设语言修正/自动检测，靠默认；我们显式 revision 只为钉住
    // iOS 16+ 中文 rev3 / iOS 15 rev2，与默认最新版等价）。
    if ([request respondsToSelector:
            @selector(supportedRecognitionLanguagesAndReturnError:)]) {
        NSArray<NSString *> *supported = [request
            supportedRecognitionLanguagesAndReturnError:nil];
        STToolLog(@"ocr config rev=%lu level=accurate lang=%@ supported=%lu contains=%d",
                  (unsigned long)revision, lang,
                  (unsigned long)supported.count,
                  (int)[supported containsObject:lang]);
        if (supported.count && ![supported containsObject:lang]) {
            // 想要中文时优先挑 zh 候选：支持表顺序不定，先碰到
            // en 就选英文会让中文整段识别不到（未识别到文字）。
            NSString *prefix = [lang hasPrefix:@"zh"] ? @"zh"
                : [lang substringToIndex:MIN((NSUInteger)2, lang.length)];
            NSString *picked = nil;
            for (NSString *candidate in supported)
                if ([candidate hasPrefix:prefix]) { picked = candidate; break; }
            if (!picked)
                for (NSString *candidate in supported)
                    if ([candidate hasPrefix:@"zh"] ||
                        [candidate hasPrefix:@"en"]) { picked = candidate; break; }
            if (picked) lang = picked;
            request.recognitionLanguages = @[lang];
            STToolLog(@"ocr lang remapped to %@", lang);
        }
    }
    // automaticallyDetectsLanguage 仅 revision3 有（iOS 16+）：
    // rev2 上不存在该属性，靠 recognitionLanguages 手动塞语种。
    // 保持关闭：自动检测会让英文模型抢走中文（拉丁乱码实证）。
    if (rev3 && [request respondsToSelector:
            @selector(setAutomaticallyDetectsLanguage:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setAutomaticallyDetectsLanguage:), NO);
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    STToolKeepAlive(handler);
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
    STToolLog(@"ocr perform ok rawObs=%lu",
              (unsigned long)(request.results ?: @[]).count);
    if (!(request.results ?: @[]).count) {
        // 零观测重试：换一套配置（默认 revision、中英双语、
        // 关语言修正、不设 CPU-only、minimumTextHeight=0）。
        // ANE 若崩只死本子进程，父进程补写失败，SB 不受影响。
        STToolLog(@"ocr zero obs, retry alt config");
        VNRecognizeTextRequest *retry = [[VNRecognizeTextRequest alloc] init];
        STToolKeepAlive(retry);
        retry.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        retry.recognitionLanguages = @[
            STToolSupportedLanguage(@"zh-Hans", revision),
            STToolSupportedLanguage(@"en-US", revision)];
        retry.usesLanguageCorrection = NO;
        if ([retry respondsToSelector:@selector(setMinimumTextHeight:)])
            ((void (*)(id, SEL, float))objc_msgSend)(retry,
                @selector(setMinimumTextHeight:), 0.0f);
        VNImageRequestHandler *retryHandler =
            [[VNImageRequestHandler alloc] initWithCGImage:cgImage
                orientation:kCGImagePropertyOrientationUp options:@{}];
        STToolKeepAlive(retryHandler);
        NSError *retryError = nil;
        BOOL retryOK = NO;
        @try {
            retryOK = [retryHandler performRequests:@[retry]
                                              error:&retryError];
        } @catch (NSException *exception) {
            STToolLog(@"ocr retry exception %@ reason=%@",
                      exception.name ?: @"?", exception.reason ?: @"?");
        }
        STToolLog(@"ocr retry ok=%d rawObs=%lu error=%@ code=%ld",
                  (int)retryOK,
                  (unsigned long)(retry.results ?: @[]).count,
                  retryError.domain ?: @"-", (long)retryError.code);
        if (retryOK && (retry.results ?: @[]).count)
            request = retry;
    }
    NSMutableArray<VNRecognizedTextObservation *> *obsList =
        [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        // 置信度只滤极低垃圾（<0.05 多为噪点误识）：Clippa 不设
        // 门槛因小字中文 confidence 可低于 0.1，DeepSeek 方案的
        // 0.3 门槛会整行丢中文，故取 0.05 保行去噪。
        if (top.string.length && top.confidence >= 0.05f)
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
    NSMutableArray<NSValue *> *lineBoxes = [NSMutableArray array];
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
            lineBoxes[lineBoxes.count - 1] =
                [NSValue valueWithCGRect:lineBox];
        } else {
            // 段落组装：与上一行纵向间距超过约一行高视为新段落，
            // 插入空行分隔（Vision 原点左下，上一行 minY 在本行
            // maxY 之上，gap 为正）。
            if (lineBoxes.count) {
                CGRect prevBox = lineBoxes.lastObject.CGRectValue;
                CGFloat gap = CGRectGetMinY(prevBox) - CGRectGetMaxY(box);
                CGFloat lineH = MIN(prevBox.size.height, box.size.height);
                if (lineH > 0 && gap > lineH * 0.9) {
                    [lines addObject:@""];
                    [lineBoxes addObject:[NSValue valueWithCGRect:box]];
                }
            }
            [lines addObject:top.string];
            [lineBoxes addObject:[NSValue valueWithCGRect:box]];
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
    STToolKeepAlive(request);
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), YES);
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    STToolKeepAlive(handler);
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
// locale，源=目标时直接返回原文。全部在子进程主线程跑，崩溃
// 只死子进程，SB 侧回退谷歌。
static NSString *STToolSourceLocaleId(NSString *text, NSString *targetLocaleId) {
    dlopen("/System/Library/Frameworks/NaturalLanguage.framework/NaturalLanguage",
           RTLD_LAZY);
    Class recognizerClass = NSClassFromString(@"NLLanguageRecognizer");
    NSString *dominant = nil;
    if ([recognizerClass respondsToSelector:
            @selector(dominantLanguageForString:)]) {
        dominant = ((id (*)(id, SEL, id))objc_msgSend)(recognizerClass,
            @selector(dominantLanguageForString:), text);
    }
    NSDictionary<NSString *, NSString *> *map = @{
        @"zh-Hans": @"zh-CN", @"zh-Hant": @"zh-TW",
        @"en": @"en-US", @"ja": @"ja-JP", @"ko": @"ko-KR",
        @"fr": @"fr-FR", @"de": @"de-DE", @"es": @"es-ES",
        @"it": @"it-IT", @"pt": @"pt-BR", @"ru": @"ru-RU",
        @"ar": @"ar-AE", @"hi": @"hi-IN", @"id": @"id-ID",
        @"nl": @"nl-NL", @"pl": @"pl-PL", @"th": @"th-TH",
        @"tr": @"tr-TR", @"uk": @"uk-UA", @"vi": @"vi-VN",
    };
    STToolLog(@"translate detect dominant=%@", dominant ?: @"-");
    NSString *source = dominant.length ? (map[dominant] ?: dominant) : nil;
    if (!source.length) {
        // Clippa englishContext 兜底：检测不到且含拉丁字母按英文，
        // 含汉字按简体中文，其余放弃（SB 回退谷歌）。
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
            source = @"zh-CN";
        else if (hasLatin && ![targetLocaleId hasPrefix:@"en"])
            source = @"en-US";
    }
    return source;
}

static NSString *STToolExtractTranslation(id result) {
    if ([result isKindOfClass:NSString.class]) return result;
    if ([result isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)result) {
            NSString *t = STToolExtractTranslation(item);
            if (t.length) return t;
        }
        return nil;
    }
    if (result) {
        // LTTextTranslationRequest 结果可能带 sentences 数组，
        // 每句取 translatedText/formattedString 拼接。
        @try {
            id sentences = [result valueForKey:@"sentences"];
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
                                @"text", @"string"]) {
            id value = nil;
            @try { value = [result valueForKey:key]; }
            @catch (__unused NSException *e) {}
            if ([value isKindOfClass:NSString.class] &&
                [(NSString *)value length])
                return value;
        }
    }
    return nil;
}

static void STToolTranslate(NSString *textPath, NSString *targetLocaleId,
                            NSString *resultPath) {
    NSString *text = [NSString stringWithContentsOfFile:textPath
        encoding:NSUTF8StringEncoding error:nil];
    if (!text.length) {
        STToolFail(resultPath, @"没有可翻译的文字");
        return;
    }
    NSString *targetId = targetLocaleId.length ? targetLocaleId : @"zh-CN";
    NSString *sourceId = STToolSourceLocaleId(text, targetId);
    if (!sourceId.length) {
        STToolFail(resultPath, @"系统翻译无法判断源语言");
        return;
    }
    if ([sourceId isEqualToString:targetId] ||
        ([sourceId hasPrefix:@"zh"] && [targetId hasPrefix:@"zh"] &&
         [sourceId isEqualToString:targetId])) {
        // 源=目标：Clippa 直接返回原文。
        if (!STToolWriteResult(resultPath, text))
            STToolFail(resultPath, @"译文写入失败");
        return;
    }
    if (!dlopen("/System/Library/PrivateFrameworks/Translation.framework/Translation",
                RTLD_LAZY))
        dlopen("/System/Library/Frameworks/Translation.framework/Translation",
               RTLD_LAZY);
    // 类名多候选探测：Clippa 实查带下划线版优先，DeepSeek 方案
    // 的无下划线版（LTTranslator/LTTextTranslationRequest）兜底，
    // 各系统版本类名会漂。命中哪个写 diag 日志便于真机核对。
    Class translatorClass = NSClassFromString(@"_LTTranslator") ?:
        NSClassFromString(@"LTTranslator");
    Class requestClass =
        NSClassFromString(@"_LTParagraphTranslationRequest") ?:
        (NSClassFromString(@"LTParagraphTranslationRequest") ?:
         NSClassFromString(@"LTTextTranslationRequest"));
    STToolLog(@"translate classes translator=%@ request=%@ %@->%@",
              translatorClass ? NSStringFromClass(translatorClass) : @"-",
              requestClass ? NSStringFromClass(requestClass) : @"-",
              sourceId, targetId);
    if (!translatorClass || !requestClass) {
        STToolFail(resultPath, @"系统翻译框架不可用");
        return;
    }
    NSLocale *source = [NSLocale localeWithLocaleIdentifier:sourceId];
    NSLocale *target = [NSLocale localeWithLocaleIdentifier:targetId];
    __block NSString *translated = nil;
    __block NSString *failure = nil;
    __block BOOL finished = NO;
    id translator = nil;
    id request = nil;
    @try {
        SEL reqInit = @selector(initWithSourceLocale:targetLocale:);
        if (![requestClass instancesRespondToSelector:@selector(setText:)] ||
            ![requestClass instancesRespondToSelector:
                @selector(setCompletionHandler:)]) {
            STToolLog(@"translate request %@ missing setText/completion",
                      NSStringFromClass(requestClass));
            STToolFail(resultPath, @"系统翻译入口不可用");
            return;
        }
        if ([requestClass instancesRespondToSelector:reqInit]) {
            request = ((id (*)(id, SEL, id, id))objc_msgSend)(
                [requestClass alloc], reqInit, source, target);
        } else {
            // 无双 locale 构造的变体：alloc/init 后 KVC 塞 locale。
            request = [[requestClass alloc] init];
            @try {
                [request setValue:source forKey:@"sourceLocale"];
                [request setValue:target forKey:@"targetLocale"];
            } @catch (__unused NSException *e) {}
            STToolLog(@"translate request %@ plain init + KVC locale",
                      NSStringFromClass(requestClass));
        }
        translator = [[translatorClass alloc] init];
        STToolKeepAlive(request);
        STToolKeepAlive(translator);
        if (!request || !translator) {
            STToolFail(resultPath, @"系统翻译入口不可用");
            return;
        }
        ((void (*)(id, SEL, id))objc_msgSend)(request,
            @selector(setText:), text);
        void (^handler)(id, NSError *) = ^(id result, NSError *error) {
            if (error) {
                STToolLog(@"translate error domain=%@ code=%ld %@",
                          error.domain ?: @"-", (long)error.code,
                          error.localizedDescription ?: @"");
                failure = error.localizedDescription ?: @"系统翻译失败";
            } else {
                NSString *t = STToolExtractTranslation(result);
                NSString *trimmed = [t stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (trimmed.length) translated = t;
                else failure = @"系统翻译未返回译文";
            }
            finished = YES;
        };
        ((void (*)(id, SEL, id))objc_msgSend)(request,
            @selector(setCompletionHandler:), handler);
        SEL dedicated = @selector(translate:useDedicatedTextMachPort:);
        SEL plain = @selector(translate:);
        if ([translator respondsToSelector:dedicated]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                translator, dedicated, request, YES);
        } else if ([translator respondsToSelector:plain]) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                translator, plain, request);
        } else {
            STToolFail(resultPath, @"系统翻译入口不可用");
            return;
        }
        // 回调可能落在主队列：转 runloop 等，最多 8 秒（首次可能
        // 要下载语言包，超时由 SB 侧回退谷歌）。
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
        while (!finished && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop]
                runMode:NSDefaultRunLoopMode
                beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
    } @catch (NSException *exception) {
        STToolLog(@"translate exception %@ reason=%@",
                  exception.name ?: @"?", exception.reason ?: @"?");
        failure = @"系统翻译异常";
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
    if (translated.length) {
        STToolLog(@"translate ok %@->%@ chars=%lu", sourceId, targetId,
                  (unsigned long)translated.length);
        if (!STToolWriteResult(resultPath, translated))
            STToolFail(resultPath, @"译文写入失败");
    } else {
        STToolFail(resultPath, failure ?: @"系统翻译超时");
    }
}

// ------------------------------------------------ 守护进程主循环

static void STToolHeartbeat(void) {
    NSString *heartbeat = [STToolSharedDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    int hb = open(heartbeat.fileSystemRepresentation,
                  O_CREAT | O_WRONLY | O_TRUNC, 0666);
    if (hb < 0) return;
    char buf[32];
    int len = snprintf(buf, sizeof(buf), "%d\n", (int)getpid());
    if (len > 0) {
        ssize_t written = write(hb, buf, (size_t)len);
        (void)written;
    }
    close(hb);
    chmod(heartbeat.fileSystemRepresentation, 0666);
}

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
        // 不套 autoreleasepool：pool drain 会释放 Vision/ANE 对象
        // 走 dealloc（崩溃点）；对象全挂 STToolKeepAlive，处理完
        // 直接 _exit，内核回收。
        if ([type isEqualToString:@"ocr"])
            STToolOCR(payloadPath, arg, resultPath);
        else if ([type isEqualToString:@"scan"])
            STToolScan(payloadPath, resultPath);
        else if ([type isEqualToString:@"translate"])
            STToolTranslate(payloadPath, arg, resultPath);
        else
            STToolFail(resultPath, @"未知请求类型");
        fflush(NULL);
        _exit(0);
    }
    if (pid < 0) {
        STToolLog(@"fork fail errno=%d %s", errno, strerror(errno));
        STToolFail(resultPath, @"识别组件启动失败，请重试");
        return;
    }
    // 截止恢复（对齐 Clippa scheduleDeadline→recoverBlockedToken
    // →exitWorker+KeepAlive 重拉；我们有 fork 隔离，只杀子进程，
    // 父进程继续服务且心跳不断）。期限短于 SB 侧超时
    //（OCR/扫码 25s、翻译 12s），SB 不必等满。
    NSTimeInterval childTimeout =
        [type isEqualToString:@"translate"] ? 10.0 : 20.0;
    NSDate *childDeadline = [NSDate dateWithTimeIntervalSinceNow:childTimeout];
    int status = 0;
    BOOL reaped = NO;
    BOOL killed = NO;
    while (!reaped) {
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) { reaped = YES; break; }
        if (done < 0 && errno != EINTR) { reaped = YES; break; }
        if (!killed && childDeadline.timeIntervalSinceNow <= 0) {
            killed = YES;
            STToolLog(@"child deadline type=%@ kill pid=%d", type, (int)pid);
            kill(pid, SIGKILL);
        }
        STToolHeartbeat();
        usleep(100000);
    }
    if (killed) {
        if (access(resultPath.fileSystemRepresentation, F_OK) != 0 &&
            access([resultPath stringByAppendingString:@".err"]
                       .fileSystemRepresentation, F_OK) != 0)
            STToolFail(resultPath, @"识别超时，请重试");
    } else if (WIFSIGNALED(status)) {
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
        time_t lastHeartbeat = 0;
        while (YES) {
            @autoreleasepool {
                time_t now = time(NULL);
                if (now != lastHeartbeat) {
                    lastHeartbeat = now;
                    STToolHeartbeat();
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
