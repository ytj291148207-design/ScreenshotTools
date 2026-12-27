// OCR / 翻译服务实现。Vision（OCR/扫码，usesCPUOnly=YES 绕 ANE）
// 与系统翻译（_LTTranslator dlopen）在 SpringBoard 内直跑，串行
// 队列 + 单飞 + 看门狗超时，守护进程 stocrtool 已退役。网络请求
// 异步、超时 15 秒；在线 OCR 未填密钥或失败时回退系统 Vision 并
// 把原因交给调用方 toast。CommonCrypto 在 libSystem 中，无需额外
// 链接库（HMAC/SHA256/MD5 均可用）。
#import "STTextServices.h"
#import "STShared.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <Vision/Vision.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdlib.h>


static const NSTimeInterval STTextServiceTimeout = 15.0;

// ------------------------------------------------ 通用工具

static NSString *STFormEncode(NSString *value) {
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-_.~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSString *STFormBody(NSDictionary<NSString *, NSString *> *params) {
    NSMutableArray<NSString *> *pairs = [NSMutableArray array];
    for (NSString *key in params)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@",
                          STFormEncode(key), STFormEncode(params[key] ?: @"")]];
    return [pairs componentsJoinedByString:@"&"];
}

static NSString *STHexString(NSData *data) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    for (NSUInteger i = 0; i < data.length; i++)
        [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}

static NSData *STSHA256Data(NSData *data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSString *STSHA256Hex(NSString *text) {
    return STHexString(STSHA256Data([text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]));
}

static NSString *STMD5Hex(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    uint8_t digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    return STHexString([NSData dataWithBytes:digest length:sizeof(digest)]);
}

static NSData *STHMACSHA256(NSData *key, NSString *message) {
    NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, data.bytes, data.length, mac);
    return [NSData dataWithBytes:mac length:sizeof(mac)];
}

// completion(data, httpStatus, errorMessage)，回调队列任意。
typedef void (^STHTTPCompletion)(NSData * _Nullable data, NSInteger status,
                                 NSString * _Nullable errorMessage);
static void STHTTPPerform(NSMutableURLRequest *request, STHTTPCompletion completion) {
    request.timeoutInterval = STTextServiceTimeout;
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = STTextServiceTimeout;
    config.timeoutIntervalForResource = STTextServiceTimeout;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSString *message = nil;
            if (error) message = error.localizedDescription ?: @"网络请求失败";
            completion(data, status, message);
            [session finishTasksAndInvalidate];
        }];
    [task resume];
}

static id STJSONParse(NSData *data) {
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return json;
}

static NSString *STJSONStringValue(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    return nil;
}

// 图片转 JPEG base64；方向归一化，体积过大时逐步缩小（百度限 base64 < 4MB）。
static NSString *STImageBase64(UIImage *image) {
    UIImage *normalized = image;
    if (image.imageOrientation != UIImageOrientationUp) {
        UIGraphicsBeginImageContextWithOptions(image.size, NO, image.scale);
        [image drawInRect:CGRectMake(0, 0, image.size.width, image.size.height)];
        normalized = UIGraphicsGetImageFromCurrentImageContext() ?: image;
        UIGraphicsEndImageContext();
    }
    NSData *jpeg = UIImageJPEGRepresentation(normalized, 0.85);
    CGFloat scale = 1.0;
    while (jpeg.length > 3 * 1024 * 1024 && scale > 0.25) {
        scale *= 0.7;
        CGSize size = CGSizeMake(normalized.size.width * scale,
                                 normalized.size.height * scale);
        UIGraphicsBeginImageContextWithOptions(size, NO, 1.0);
        [normalized drawInRect:CGRectMake(0, 0, size.width, size.height)];
        UIImage *smaller = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (!smaller) break;
        jpeg = UIImageJPEGRepresentation(smaller, 0.8);
    }
    return [jpeg base64EncodedStringWithOptions:0];
}

// ------------------------------------------------ SB 内本地识别
// Vision（OCR/扫码）与系统翻译（_LTTranslator）改在 SpringBoard 内
// 直跑，守护进程 stocrtool 已退役（真机多轮组件缺失/异常退出/退出
// 码 4，launchd 拉起在 rootless/roothide 下不可靠）。SB 内跑 Vision
// 曾因 ANE 模型 dealloc 崩 SpringBoard（.ips: _ANEProgramForEvaluation
// dealloc），绕法照 Clippa clippad 普通 OCR：usesCPUOnly=YES 完全
// 不碰 ANE（反汇编实查 setUsesCPUOnly: 传 !blocks，普通 OCR=YES、
// blocks=NO；扫码 Clippa 未设，我们同样 CPU-only 求稳）。全部本地
// 任务走一条串行队列 + 单飞守卫（连点不叠加、Vision 请求对象不
// 并发），同步 perform 配看门狗超时 cancel，失败原因带进 toast。

static dispatch_queue_t STLocalQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        queue = dispatch_queue_create(
            "com.netskao.screenshottools.localvision", attr);
    });
    return queue;
}

static NSLock *STLocalFlightLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

// 单飞执行（已在 STLocalQueue 上调用）：忙则直接返回 NO，调用方
// toast「识别中」；work 内异常兜底转 errorMessage，不让异常穿出
// 队列崩 SB。返回 YES 表示已执行（成败看 work 自己的出参）。
static BOOL STLocalRunSingleFlight(NSString *kind,
                                   NSString **errorMessage,
                                   void (^work)(void)) {
    if (![STLocalFlightLock() tryLock]) {
        STDiagLog([NSString stringWithFormat:@"local %@ busy", kind]);
        if (errorMessage) *errorMessage = @"识别中，请稍候再试";
        return NO;
    }
    @try {
        work();
    } @catch (NSException *exception) {
        STDiagLog([NSString stringWithFormat:@"local %@ exception %@ %@",
                   kind, exception.name ?: @"?",
                   exception.reason ?: @"?"]);
        if (errorMessage && !*errorMessage)
            *errorMessage = [NSString stringWithFormat:@"识别失败：%@",
                exception.reason ?: @"未知异常"];
    } @finally {
        [STLocalFlightLock() unlock];
    }
    return YES;
}

// 看门狗：performRequests 同步阻塞串行队列，超 deadline 从全局
// 队列调 [request cancel]（VNRequest cancel 可跨线程调）让它带
// 错误返回；cancel 也不回时队列被占、后续请求走单飞「识别中」
// 降级，SB 主线程不受影响。返回的 token 块在 perform 返回后调用
// 解除看门狗。deadline 须短于用户耐心、长于 CPU 识别正常耗时。
static void (^STVisionWatchdog(id request, NSString *kind,
                               NSTimeInterval deadline))(void) {
    __block BOOL done = NO;
    NSLock *doneLock = [NSLock new];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(deadline * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [doneLock lock];
        BOOL finished = done;
        [doneLock unlock];
        if (finished) return;
        STDiagLog([NSString stringWithFormat:
            @"local %@ watchdog cancel after %.0fs", kind, deadline]);
        if ([request respondsToSelector:@selector(cancel)])
            ((void (*)(id, SEL))objc_msgSend)(request, @selector(cancel));
    });
    return ^{
        [doneLock lock];
        done = YES;
        [doneLock unlock];
    };
}

// 单语言识别：多语言列表（如 zh-Hans+en-US）会让英文模型抢走中文
// 变拉丁乱码，中文必须只给 zh-Hans（中英混排 Vision 本身可处理）。
static NSString *STVisionLanguage(STOCRLanguage language) {
    switch (language) {
        case STOCRLanguageZhHant: return @"zh-Hant";
        case STOCRLanguageEnglish: return @"en-US";
        case STOCRLanguageJapanese: return @"ja-JP";
        case STOCRLanguageKorean: return @"ko-KR";
        case STOCRLanguageAuto:
        case STOCRLanguageZhHans:
        default: return @"zh-Hans";
    }
}

// 图片归一化：方向摆正、透明底垫白、不透明重绘（脱离 IOSurface
// 背衬），长边压到 2048、小图放大到 1024（小字识别率）。
static UIImage *STVisionNormalizedImage(UIImage *image) {
    if (!image.CGImage) return nil;
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    if (pixelLong < 1) return nil;
    CGFloat factor = pixelLong > 2048 ? 2048.0 / pixelLong
                   : (pixelLong < 1024 ? MIN(2.0, 1024.0 / pixelLong) : 1.0);
    CGFloat w = floor(image.size.width * image.scale * factor);
    CGFloat h = floor(image.size.height * image.scale * factor);
    if (w < 1 || h < 1) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(w, h) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGRect full = CGRectMake(0, 0, w, h);
        [[UIColor whiteColor] setFill];
        CGContextFillRect(ctx.CGContext, full);
        [image drawInRect:full]; // drawInRect 按 imageOrientation 摆正
    }];
}

// 归一化图 → 标准 sRGB 不透明位图（排除 P3/alpha 格式干扰
// Vision，原守护进程同款）；invert 时反色（深底码扫码兜底）。
// 返回 +1 引用，调用方 CFRelease。
static CGImageRef STVisionSRGBImage(UIImage *image, BOOL invert) {
    UIImage *normalized = STVisionNormalizedImage(image);
    CGImageRef source = normalized.CGImage;
    if (!source) return NULL;
    size_t w = CGImageGetWidth(source);
    size_t h = CGImageGetHeight(source);
    if (!w || !h) return NULL;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, w, h, 8, w * 4, srgb,
        (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little));
    if (srgb) CGColorSpaceRelease(srgb);
    if (!ctx) return CGImageRetain(source);
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), source);
    if (invert) {
        CGContextSetBlendMode(ctx, kCGBlendModeDifference);
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
    }
    CGImageRef result = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return result;
}

// 同步 OCR（串行队列上、单飞内调用）。参数逐项照 Clippa clippad
// CLPTextRecognizer 实查：recognitionLevel=Accurate（Clippa 由
// options 传入、默认精确）、recognitionLanguages 单语言且先用
// supportedRecognitionLanguagesAndReturnError: 校验、revision 不设
// （Clippa 无 setRevision:，走系统默认最新版，iOS 16+ 即 rev3、
// iOS 15 即 rev2）、usesLanguageCorrection 不设即默认开（我们显式
// YES 同义）、automaticallyDetectsLanguage 不设即默认关（显式 NO
// 同义，防默认漂移）、usesCPUOnly=YES（普通 OCR）、topCandidates:1
// 且不设信心门槛（小字中文 confidence 可低于 0.1）。与 Clippa
// 差异：它 initWithCompletionHandler: + initWithData:options:（PNG），
// 我们 plain init + performRequests:error: + CGImage 同步跑，结果
// 取 request.results，语义等价。
static NSString *STVisionRecognizeSync(UIImage *image,
                                       NSString **errorMessage) {
    CGImageRef cgImage = STVisionSRGBImage(image, NO);
    if (!cgImage) {
        if (errorMessage) *errorMessage = @"图片编码失败";
        return nil;
    }
    NSString *lang = STVisionLanguage(STOCRLanguageValue());
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.recognitionLanguages = @[lang];
    request.usesLanguageCorrection = YES;
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), YES);
    if ([request respondsToSelector:@selector(setAutomaticallyDetectsLanguage:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setAutomaticallyDetectsLanguage:), NO);
    // 支持表校验（Clippa 同款）：想要的语言不在表内时换表内同语系
    // 首个，传表外字符串 perform 必败。
    if ([request respondsToSelector:
            @selector(supportedRecognitionLanguagesAndReturnError:)]) {
        NSArray<NSString *> *supported = [request
            supportedRecognitionLanguagesAndReturnError:nil];
        STDiagLog([NSString stringWithFormat:
            @"vision ocr config level=accurate lang=%@ cpuOnly=1 supported=%lu contains=%d",
            lang, (unsigned long)supported.count,
            (int)[supported containsObject:lang]]);
        if (supported.count && ![supported containsObject:lang]) {
            NSString *prefix = [lang componentsSeparatedByString:@"-"].firstObject;
            for (NSString *candidate in supported) {
                if ([candidate hasPrefix:prefix] ||
                    [candidate hasPrefix:@"en"]) { lang = candidate; break; }
            }
            request.recognitionLanguages = @[lang];
        }
    }
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    void (^disarm)(void) = STVisionWatchdog(request, @"ocr", 20.0);
    NSError *error = nil;
    BOOL performed = [handler performRequests:@[request] error:&error];
    disarm();
    CGImageRelease(cgImage);
    if (!performed) {
        STDiagLog([NSString stringWithFormat:
            @"vision ocr fail lang=%@ error=%@ code=%ld %@",
            lang, error.domain ?: @"-", (long)error.code,
            error.localizedDescription ?: @""]);
        if (errorMessage)
            *errorMessage = error.localizedDescription.length
                ? [NSString stringWithFormat:@"系统 Vision 识别失败：%@",
                   error.localizedDescription]
                : @"系统 Vision 识别失败，请重试";
        return nil;
    }
    NSMutableArray<VNRecognizedTextObservation *> *obsList =
        [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        if (top.string.length) [obsList addObject:obs];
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
    NSString *text = [[lines componentsJoinedByString:@"\n"]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
    STDiagLog([NSString stringWithFormat:
        @"vision ocr ok lang=%@ lines=%lu chars=%lu", lang,
        (unsigned long)lines.count, (unsigned long)text.length]);
    if (!text.length && errorMessage && !*errorMessage)
        *errorMessage = @"未识别到文字";
    return text.length ? text : nil;
}

static void STVisionFallback(UIImage *image, NSString *reason, STOCRCompletion completion) {
    dispatch_async(STLocalQueue(), ^{
        __block NSString *text = nil;
        __block NSString *visionError = nil;
        STLocalRunSingleFlight(@"ocr", &visionError, ^{
            text = STVisionRecognizeSync(image, &visionError);
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (text.length) {
                completion(text, reason.length
                    ? [NSString stringWithFormat:@"%@，已用系统 Vision 识别", reason] : nil);
            } else if (visionError.length) {
                completion(nil, reason.length
                    ? [NSString stringWithFormat:@"%@；%@", reason, visionError]
                    : visionError);
            } else {
                completion(nil, reason.length
                    ? [NSString stringWithFormat:@"%@；系统 Vision 也未识别到文字", reason]
                    : @"未识别到文字");
            }
        });
    });
}

// ------------------------------------------------ 扫码（SB 内）
// Clippa CLPDecodeQRHandler 只设 symbologies=@[QR]、未设
// usesCPUOnly；我们保留条码+二维码（symbologies 默认全集）且
// CPU-only，payloadStringValue 为主、payloadData 兜底，无结果
// 时反色重试（深底码）。
static NSArray<NSString *> *STScanOnceSync(CGImageRef cgImage,
                                           NSString **errorMessage) {
    VNDetectBarcodesRequest *request = [[VNDetectBarcodesRequest alloc] init];
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), YES);
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    void (^disarm)(void) = STVisionWatchdog(request, @"scan", 15.0);
    NSError *error = nil;
    BOOL performed = [handler performRequests:@[request] error:&error];
    disarm();
    if (!performed) {
        STDiagLog([NSString stringWithFormat:
            @"vision scan fail error=%@ code=%ld %@",
            error.domain ?: @"-", (long)error.code,
            error.localizedDescription ?: @""]);
        if (errorMessage && error.localizedDescription.length)
            *errorMessage = [NSString stringWithFormat:@"扫码失败：%@",
                error.localizedDescription];
        return @[];
    }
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

void STScanBarcodes(UIImage *image, STScanCompletion completion) {
    if (!completion) return;
    if (!image.CGImage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(@[], @"图片无效，无法扫码");
        });
        return;
    }
    dispatch_async(STLocalQueue(), ^{
        __block NSArray<NSString *> *payloads = @[];
        __block NSString *err = nil;
        STLocalRunSingleFlight(@"scan", &err, ^{
            CGImageRef cgImage = STVisionSRGBImage(image, NO);
            if (!cgImage) { err = @"图片编码失败"; return; }
            payloads = STScanOnceSync(cgImage, &err);
            CGImageRelease(cgImage);
            if (!payloads.count) {
                CGImageRef inverted = STVisionSRGBImage(image, YES);
                if (inverted) {
                    NSString *invertError = nil;
                    payloads = STScanOnceSync(inverted, &invertError);
                    CGImageRelease(inverted);
                    if (!payloads.count && invertError.length) err = invertError;
                }
            }
            STDiagLog([NSString stringWithFormat:
                @"vision scan ok payloads=%lu",
                (unsigned long)payloads.count]);
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(payloads, payloads.count ? nil
                : (err ?: @"未识别到条码/二维码，请框住完整的码再试"));
        });
    });
}
// ------------------------------------------------ 百度 OCR

static NSString *STBaiduOCRLanguageType(STOCRLanguage language) {
    switch (language) {
        case STOCRLanguageEnglish: return @"ENG";
        case STOCRLanguageJapanese: return @"JAP";
        case STOCRLanguageKorean: return @"KOR";
        // 百度 general_basic 无繁体单独类型，中英混合 CHN_ENG 覆盖简/繁。
        case STOCRLanguageAuto:
        case STOCRLanguageZhHans:
        case STOCRLanguageZhHant:
        default: return @"CHN_ENG";
    }
}

static id STBaiduTokenLock(void) {
    static id lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSString *gSTBaiduOCRToken = nil;
static NSDate *gSTBaiduOCRTokenExpiry = nil;
static NSString *gSTBaiduOCRTokenKey = nil; // apiKey+secret 指纹，换密钥后失效

static void STBaiduOCRToken(NSString *apiKey, NSString *secretKey,
                            void (^completion)(NSString * _Nullable token,
                                               NSString * _Nullable errorMessage)) {
    NSString *fingerprint = [NSString stringWithFormat:@"%@|%@", apiKey, secretKey];
    @synchronized (STBaiduTokenLock()) {
        if (gSTBaiduOCRToken.length &&
            [gSTBaiduOCRTokenKey isEqualToString:fingerprint] &&
            gSTBaiduOCRTokenExpiry.timeIntervalSinceNow > 60) {
            completion(gSTBaiduOCRToken, nil);
            return;
        }
    }
    NSString *urlString = [NSString stringWithFormat:
        @"https://aip.baidubce.com/oauth/2.0/token?grant_type=client_credentials&client_id=%@&client_secret=%@",
        STFormEncode(apiKey), STFormEncode(secretKey)];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        if (errorMessage) { completion(nil, errorMessage); return; }
        NSDictionary *json = STJSONParse(data);
        if (![json isKindOfClass:NSDictionary.class]) {
            completion(nil, [NSString stringWithFormat:@"百度 OCR 令牌响应异常（HTTP %ld）", (long)status]);
            return;
        }
        NSString *token = STJSONStringValue(json[@"access_token"]);
        if (!token.length) {
            NSString *desc = STJSONStringValue(json[@"error_description"])
                ?: STJSONStringValue(json[@"error"]) ?: @"密钥不正确";
            completion(nil, [NSString stringWithFormat:@"百度 OCR 令牌获取失败：%@", desc]);
            return;
        }
        NSTimeInterval expires = [json[@"expires_in"] isKindOfClass:NSNumber.class]
            ? [(NSNumber *)json[@"expires_in"] doubleValue] : 2592000;
        @synchronized (STBaiduTokenLock()) {
            gSTBaiduOCRToken = token;
            gSTBaiduOCRTokenKey = fingerprint;
            gSTBaiduOCRTokenExpiry = [NSDate dateWithTimeIntervalSinceNow:expires];
        }
        completion(token, nil);
    });
}

static void STBaiduOCRRecognize(UIImage *image, STOCRCompletion completion) {
    NSString *apiKey = STPrefString(ST_OCR_BAIDU_API_KEY);
    NSString *secretKey = STPrefString(ST_OCR_BAIDU_SECRET_KEY);
    if (!apiKey.length || !secretKey.length) {
        STVisionFallback(image, @"百度 OCR 未填密钥，请在设置→OCR 服务填写", completion);
        return;
    }
    NSString *base64 = STImageBase64(image);
    if (!base64.length) {
        STVisionFallback(image, @"图片编码失败", completion);
        return;
    }
    STBaiduOCRToken(apiKey, secretKey, ^(NSString *token, NSString *tokenError) {
        if (!token.length) {
            STVisionFallback(image, tokenError ?: @"百度 OCR 令牌获取失败", completion);
            return;
        }
        NSString *urlString = [NSString stringWithFormat:
            @"https://aip.baidubce.com/rest/2.0/ocr/v1/general_basic?access_token=%@",
            STFormEncode(token)];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
        request.HTTPMethod = @"POST";
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = [STFormBody(@{
            @"image": base64,
            @"language_type": STBaiduOCRLanguageType(STOCRLanguageValue()),
            @"detect_direction": @"true",
        }) dataUsingEncoding:NSUTF8StringEncoding];
        STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
            if (errorMessage) {
                STVisionFallback(image, [NSString stringWithFormat:@"百度 OCR 请求失败：%@", errorMessage], completion);
                return;
            }
            NSDictionary *json = STJSONParse(data);
            if (![json isKindOfClass:NSDictionary.class]) {
                STVisionFallback(image, [NSString stringWithFormat:@"百度 OCR 响应异常（HTTP %ld）", (long)status], completion);
                return;
            }
            if (json[@"error_code"]) {
                // 令牌失效类错误清缓存，下次重新获取。
                NSInteger code = [json[@"error_code"] isKindOfClass:NSNumber.class]
                    ? [(NSNumber *)json[@"error_code"] integerValue] : 0;
                if (code == 110 || code == 111) {
                    @synchronized (STBaiduTokenLock()) {
                        gSTBaiduOCRToken = nil;
                        gSTBaiduOCRTokenExpiry = nil;
                    }
                }
                NSString *msg = STJSONStringValue(json[@"error_msg"]) ?: @"未知错误";
                STVisionFallback(image, [NSString stringWithFormat:@"百度 OCR 失败：%@", msg], completion);
                return;
            }
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            id words = json[@"words_result"];
            if ([words isKindOfClass:NSArray.class]) {
                for (id item in (NSArray *)words) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    NSString *word = STJSONStringValue(((NSDictionary *)item)[@"words"]);
                    if (word.length) [lines addObject:word];
                }
            }
            NSString *text = [lines componentsJoinedByString:@"\n"];
            if (text.length) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(text, nil); });
            } else {
                STVisionFallback(image, @"百度 OCR 未识别到文字", completion);
            }
        });
    });
}

// ------------------------------------------------ 腾讯 OCR（TC3-HMAC-SHA256）

static NSString *STTencentOCRLanguageType(STOCRLanguage language) {
    switch (language) {
        case STOCRLanguageEnglish: return @"en";
        case STOCRLanguageJapanese: return @"jap";
        case STOCRLanguageKorean: return @"kor";
        case STOCRLanguageAuto:
        case STOCRLanguageZhHans:
        case STOCRLanguageZhHant:
        default: return @"zh";
    }
}

static void STTencentOCRRecognize(UIImage *image, STOCRCompletion completion) {
    NSString *secretId = STPrefString(ST_OCR_TENCENT_SECRET_ID_KEY);
    NSString *secretKey = STPrefString(ST_OCR_TENCENT_SECRET_KEY_KEY);
    if (!secretId.length || !secretKey.length) {
        STVisionFallback(image, @"腾讯 OCR 未填密钥，请在设置→OCR 服务填写", completion);
        return;
    }
    NSString *base64 = STImageBase64(image);
    if (!base64.length) {
        STVisionFallback(image, @"图片编码失败", completion);
        return;
    }
    NSDictionary *payloadDict = @{
        @"ImageBase64": base64,
        @"LanguageType": STTencentOCRLanguageType(STOCRLanguageValue()),
    };
    NSData *payload = [NSJSONSerialization dataWithJSONObject:payloadDict options:0 error:nil];
    if (!payload.length) {
        STVisionFallback(image, @"图片编码失败", completion);
        return;
    }
    NSString *payloadString = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding] ?: @"{}";
    NSTimeInterval timestamp = NSDate.date.timeIntervalSince1970;
    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    dateFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    dateFormatter.timeZone = [NSTimeZone timeZoneWithName:@"UTC"];
    dateFormatter.dateFormat = @"yyyy-MM-dd";
    NSString *date = [dateFormatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
    NSString *service = @"ocr";
    NSString *host = @"ocr.tencentcloudapi.com";
    NSString *contentType = @"application/json; charset=utf-8";
    NSString *canonicalRequest = [NSString stringWithFormat:
        @"POST\n/\n\ncontent-type:%@\nhost:%@\n\ncontent-type;host\n%@",
        contentType, host, STSHA256Hex(payloadString)];
    NSString *credentialScope = [NSString stringWithFormat:@"%@/%@/tc3_request", date, service];
    NSString *stringToSign = [NSString stringWithFormat:
        @"TC3-HMAC-SHA256\n%lld\n%@\n%@",
        (long long)timestamp, credentialScope, STSHA256Hex(canonicalRequest)];
    NSData *kDate = STHMACSHA256([[@"TC3" stringByAppendingString:secretKey]
        dataUsingEncoding:NSUTF8StringEncoding], date);
    NSData *kService = STHMACSHA256(kDate, service);
    NSData *kSigning = STHMACSHA256(kService, @"tc3_request");
    NSString *signature = STHexString(STHMACSHA256(kSigning, stringToSign));
    NSString *authorization = [NSString stringWithFormat:
        @"TC3-HMAC-SHA256 Credential=%@/%@, SignedHeaders=content-type;host, Signature=%@",
        secretId, credentialScope, signature];
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://%@/", host]]];
    request.HTTPMethod = @"POST";
    [request setValue:contentType forHTTPHeaderField:@"Content-Type"];
    [request setValue:host forHTTPHeaderField:@"Host"];
    [request setValue:authorization forHTTPHeaderField:@"Authorization"];
    [request setValue:@"GeneralBasicOCR" forHTTPHeaderField:@"X-TC-Action"];
    [request setValue:@"2018-11-19" forHTTPHeaderField:@"X-TC-Version"];
    [request setValue:[NSString stringWithFormat:@"%lld", (long long)timestamp]
        forHTTPHeaderField:@"X-TC-Timestamp"];
    [request setValue:@"ap-guangzhou" forHTTPHeaderField:@"X-TC-Region"];
    request.HTTPBody = payload;
    STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        if (errorMessage) {
            STVisionFallback(image, [NSString stringWithFormat:@"腾讯 OCR 请求失败：%@", errorMessage], completion);
            return;
        }
        NSDictionary *json = STJSONParse(data);
        NSDictionary *response = [json isKindOfClass:NSDictionary.class]
            && [json[@"Response"] isKindOfClass:NSDictionary.class] ? json[@"Response"] : nil;
        if (!response) {
            STVisionFallback(image, [NSString stringWithFormat:@"腾讯 OCR 响应异常（HTTP %ld）", (long)status], completion);
            return;
        }
        NSDictionary *error = [response[@"Error"] isKindOfClass:NSDictionary.class]
            ? response[@"Error"] : nil;
        if (error) {
            NSString *msg = STJSONStringValue(error[@"Message"])
                ?: STJSONStringValue(error[@"Code"]) ?: @"未知错误";
            STVisionFallback(image, [NSString stringWithFormat:@"腾讯 OCR 失败：%@", msg], completion);
            return;
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        id detections = response[@"TextDetections"];
        if ([detections isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)detections) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSString *word = STJSONStringValue(((NSDictionary *)item)[@"DetectedText"]);
                if (word.length) [lines addObject:word];
            }
        }
        NSString *text = [lines componentsJoinedByString:@"\n"];
        if (text.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(text, nil); });
        } else {
            STVisionFallback(image, @"腾讯 OCR 未识别到文字", completion);
        }
    });
}

void STOCRRecognize(UIImage *image, STOCRCompletion completion) {
    if (!completion) return;
    if (!image.CGImage) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, @"图片无效，无法 OCR"); });
        return;
    }
    STDiagLog(@"OCR trigger");
    @try {
        switch (STOCRServiceValue()) {
            case STOCRServiceBaidu: STBaiduOCRRecognize(image, completion); break;
            case STOCRServiceTencent: STTencentOCRRecognize(image, completion); break;
            case STOCRServiceVision:
            default: STVisionFallback(image, nil, completion); break;
        }
    } @catch (NSException *exception) {
        STDiagLog([NSString stringWithFormat:@"OCR trigger exception %@",
                   exception.reason ?: exception.name]);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, @"OCR 失败，请重试");
        });
    }
}

// ------------------------------------------------ 翻译

static void STTranslateFinish(STTranslateCompletion completion,
                              NSString *translated, NSString *errorMessage) {
    dispatch_async(dispatch_get_main_queue(), ^{ completion(translated, errorMessage); });
}

static NSString *STGoogleTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetEnglish: return @"en";
        case STTranslateTargetJapanese: return @"ja";
        case STTranslateTargetKorean: return @"ko";
        case STTranslateTargetZhHant: return @"zh-TW";
        case STTranslateTargetZhHans:
        default: return @"zh-CN";
    }
}

static void STGoogleTranslate(NSString *text, STTranslateCompletion completion) {
    NSString *urlString = [NSString stringWithFormat:
        @"https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=%@&dt=t&q=%@",
        STGoogleTargetCode(STTranslateTargetValue()), STFormEncode(text)];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    [request setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"谷歌翻译请求失败：%@", errorMessage]);
            return;
        }
        id json = STJSONParse(data);
        NSMutableString *result = [NSMutableString string];
        if ([json isKindOfClass:NSArray.class] && [(NSArray *)json count] > 0
            && [((NSArray *)json)[0] isKindOfClass:NSArray.class]) {
            for (id segment in (NSArray *)((NSArray *)json)[0]) {
                if ([segment isKindOfClass:NSArray.class] && [(NSArray *)segment count] > 0) {
                    NSString *part = STJSONStringValue(((NSArray *)segment)[0]);
                    if (part.length) [result appendString:part];
                }
            }
        }
        if (result.length) STTranslateFinish(completion, result, nil);
        else STTranslateFinish(completion, nil,
            [NSString stringWithFormat:@"谷歌翻译失败（HTTP %ld）", (long)status]);
    });
}

static NSString *STYoudaoTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetEnglish: return @"en";
        case STTranslateTargetJapanese: return @"ja";
        case STTranslateTargetKorean: return @"ko";
        case STTranslateTargetZhHant: return @"zh-CHT";
        case STTranslateTargetZhHans:
        default: return @"zh-CHS";
    }
}

static void STYoudaoTranslate(NSString *text, STTranslateCompletion completion) {
    NSString *appKey = STPrefString(ST_TRANSLATE_YOUDAO_APP_KEY);
    NSString *appSecret = STPrefString(ST_TRANSLATE_YOUDAO_APP_SECRET_KEY);
    if (!appKey.length || !appSecret.length) {
        STTranslateFinish(completion, nil, @"有道翻译未填密钥，请在设置→翻译服务填写");
        return;
    }
    NSString *salt = NSUUID.UUID.UUIDString;
    NSString *curtime = [NSString stringWithFormat:@"%lld",
        (long long)NSDate.date.timeIntervalSince1970];
    // 有道 v3 签名 input 截断规则：长度 >20 时取前10+长度+后10。
    NSString *input = text;
    if (text.length > 20) {
        input = [NSString stringWithFormat:@"%@%lu%@",
            [text substringToIndex:10], (unsigned long)text.length,
            [text substringFromIndex:text.length - 10]];
    }
    NSString *sign = STSHA256Hex([NSString stringWithFormat:@"%@%@%@%@%@",
        appKey, input, salt, curtime, appSecret]);
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:@"https://openapi.youdao.com/api"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [STFormBody(@{
        @"q": text,
        @"from": @"auto",
        @"to": STYoudaoTargetCode(STTranslateTargetValue()),
        @"appKey": appKey,
        @"salt": salt,
        @"sign": sign,
        @"signType": @"v3",
        @"curtime": curtime,
    }) dataUsingEncoding:NSUTF8StringEncoding];
    STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"有道翻译请求失败：%@", errorMessage]);
            return;
        }
        NSDictionary *json = STJSONParse(data);
        if (![json isKindOfClass:NSDictionary.class]) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"有道翻译响应异常（HTTP %ld）", (long)status]);
            return;
        }
        NSString *code = STJSONStringValue(json[@"errorCode"]) ?: @"";
        id translation = json[@"translation"];
        NSString *result = nil;
        if ([translation isKindOfClass:NSArray.class] && [(NSArray *)translation count] > 0)
            result = STJSONStringValue(((NSArray *)translation)[0]);
        if ([code isEqualToString:@"0"] && result.length) {
            STTranslateFinish(completion, result, nil);
        } else {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"有道翻译失败（错误码 %@，请检查密钥与余额）",
                 code.length ? code : @"未知"]);
        }
    });
}

static NSString *STBaiduTranslateTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetEnglish: return @"en";
        case STTranslateTargetJapanese: return @"jp";
        case STTranslateTargetKorean: return @"kor";
        case STTranslateTargetZhHant: return @"cht";
        case STTranslateTargetZhHans:
        default: return @"zh";
    }
}

static void STBaiduTranslate(NSString *text, STTranslateCompletion completion) {
    NSString *appId = STPrefString(ST_TRANSLATE_BAIDU_APP_ID_KEY);
    NSString *secret = STPrefString(ST_TRANSLATE_BAIDU_SECRET_KEY);
    if (!appId.length || !secret.length) {
        STTranslateFinish(completion, nil, @"百度翻译未填密钥，请在设置→翻译服务填写");
        return;
    }
    NSString *salt = [NSString stringWithFormat:@"%u", arc4random_uniform(1000000000)];
    NSString *sign = STMD5Hex([NSString stringWithFormat:@"%@%@%@%@",
        appId, text, salt, secret]);
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:@"https://fanyi-api.baidu.com/api/trans/vip/translate"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [STFormBody(@{
        @"q": text,
        @"from": @"auto",
        @"to": STBaiduTranslateTargetCode(STTranslateTargetValue()),
        @"appid": appId,
        @"salt": salt,
        @"sign": sign,
    }) dataUsingEncoding:NSUTF8StringEncoding];
    STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"百度翻译请求失败：%@", errorMessage]);
            return;
        }
        NSDictionary *json = STJSONParse(data);
        if (![json isKindOfClass:NSDictionary.class]) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"百度翻译响应异常（HTTP %ld）", (long)status]);
            return;
        }
        if (json[@"error_code"]) {
            NSString *msg = STJSONStringValue(json[@"error_msg"]) ?: @"未知错误";
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"百度翻译失败：%@", msg]);
            return;
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        id results = json[@"trans_result"];
        if ([results isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)results) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSString *dst = STJSONStringValue(((NSDictionary *)item)[@"dst"]);
                if (dst.length) [lines addObject:dst];
            }
        }
        NSString *result = [lines componentsJoinedByString:@"\n"];
        if (result.length) STTranslateFinish(completion, result, nil);
        else STTranslateFinish(completion, nil, @"百度翻译未返回译文");
    });
}


// 系统翻译（Clippa CLPAppleTranslation 做法，改 SB 内直跑）：
// dlopen Translation.framework（iOS 18 前在 PrivateFrameworks，
// 之后在 Frameworks，两路都试；本包 iOS 15-17.3.1 走前者）；类名
// 带下划线 _LTTranslator / _LTParagraphTranslationRequest；
// request = [[_LTParagraphTranslationRequest alloc]
//   initWithSourceLocale:targetLocale:]，[request setText:]，
// [request setCompletionHandler:^(result, error)]，
// translator = [_LTTranslator new]，
// [translator translate:request useDedicatedTextMachPort:YES]
//（无此 selector 时退 [translator translate:request]）；结果取
// firstObject.formattedString；清理先 [request
// setCompletionHandler:nil] 再 [translator cleanup]。源语言用
// NLLanguageRecognizer dominantLanguageForString: 检测并映射
// locale，源=目标直接返回原文。跑在本地串行队列 + 单飞内，泵
// 本线程 runloop 等回调（回调落主队列时主线程空闲可达，落本
// 线程时被泵到），8 秒超时/失败回退谷歌并 toast 原因。
static NSString *STAppleTargetLocaleId(void) {
    switch (STTranslateTargetValue()) {
        case STTranslateTargetEnglish: return @"en-US";
        case STTranslateTargetJapanese: return @"ja-JP";
        case STTranslateTargetKorean: return @"ko-KR";
        case STTranslateTargetZhHant: return @"zh-TW";
        case STTranslateTargetZhHans:
        default: return @"zh-CN";
    }
}

static NSString *STAppleSourceLocaleId(NSString *text, NSString *targetLocaleId) {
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
    NSString *source = dominant.length ? (map[dominant] ?: dominant) : nil;
    if (!source.length) {
        // Clippa englishContext 兜底：检测不到且含拉丁字母按英文，
        // 含汉字按简体中文，其余放弃（回退谷歌）。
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

static NSString *STAppleExtractTranslation(id result) {
    if ([result isKindOfClass:NSString.class]) return result;
    if ([result isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)result) {
            NSString *t = STAppleExtractTranslation(item);
            if (t.length) return t;
        }
        return nil;
    }
    if (result) {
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

// 同步系统翻译（串行队列上、单飞内调用），失败返回 nil + 原因。
static NSString *STAppleTranslateSync(NSString *text,
                                      NSString **errorMessage) {
    NSString *targetId = STAppleTargetLocaleId();
    NSString *sourceId = STAppleSourceLocaleId(text, targetId);
    if (!sourceId.length) {
        if (errorMessage) *errorMessage = @"系统翻译无法判断源语言";
        return nil;
    }
    if ([sourceId isEqualToString:targetId]) return text; // 源=目标返回原文
    if (!dlopen("/System/Library/PrivateFrameworks/Translation.framework/Translation",
                RTLD_LAZY))
        dlopen("/System/Library/Frameworks/Translation.framework/Translation",
               RTLD_LAZY);
    Class translatorClass = NSClassFromString(@"_LTTranslator")
        ?: NSClassFromString(@"LTTranslator");
    Class requestClass = NSClassFromString(@"_LTParagraphTranslationRequest")
        ?: NSClassFromString(@"LTParagraphTranslationRequest");
    if (!translatorClass || !requestClass) {
        STDiagLog(@"apple translate framework unavailable");
        if (errorMessage) *errorMessage = @"系统翻译框架不可用";
        return nil;
    }
    SEL reqInit = @selector(initWithSourceLocale:targetLocale:);
    if (![requestClass instancesRespondToSelector:reqInit] ||
        ![requestClass instancesRespondToSelector:@selector(setText:)] ||
        ![requestClass instancesRespondToSelector:
            @selector(setCompletionHandler:)]) {
        STDiagLog(@"apple translate entry unavailable");
        if (errorMessage) *errorMessage = @"系统翻译入口不可用";
        return nil;
    }
    NSLocale *source = [NSLocale localeWithLocaleIdentifier:sourceId];
    NSLocale *target = [NSLocale localeWithLocaleIdentifier:targetId];
    id request = ((id (*)(id, SEL, id, id))objc_msgSend)(
        [requestClass alloc], reqInit, source, target);
    id translator = [[translatorClass alloc] init];
    if (!request || !translator) {
        if (errorMessage) *errorMessage = @"系统翻译入口不可用";
        return nil;
    }
    // settled 守卫：超时后迟到回调直接丢弃，不写已返回的出参。
    NSLock *stateLock = [NSLock new];
    __block NSString *translated = nil;
    __block NSString *failure = nil;
    __block BOOL settled = NO;
    ((void (*)(id, SEL, id))objc_msgSend)(request,
        @selector(setText:), text);
    void (^handler)(id, NSError *) = ^(id result, NSError *error) {
        NSString *value = nil;
        NSString *problem = nil;
        if (error) {
            problem = error.localizedDescription ?: @"系统翻译失败";
        } else {
            NSString *t = STAppleExtractTranslation(result);
            NSString *trimmed = [t stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length) value = t;
            else problem = @"系统翻译未返回译文";
        }
        [stateLock lock];
        if (!settled) {
            settled = YES;
            translated = value;
            failure = problem;
        }
        [stateLock unlock];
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
        STDiagLog(@"apple translate selector unavailable");
        ((void (*)(id, SEL, id))objc_msgSend)(request,
            @selector(setCompletionHandler:), nil);
        if (errorMessage) *errorMessage = @"系统翻译入口不可用";
        return nil;
    }
    // 首次可能要下载语言包，最多等 8 秒，超时回退谷歌。
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
    while (deadline.timeIntervalSinceNow > 0) {
        [stateLock lock];
        BOOL done = settled;
        [stateLock unlock];
        if (done) break;
        [[NSRunLoop currentRunLoop]
            runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        // 串行队列线程 runloop 无源时 runMode 立即返回，小睡防忙转。
        [NSThread sleepForTimeInterval:0.02];
    }
    [stateLock lock];
    if (!settled) {
        settled = YES;
        failure = @"系统翻译超时";
    }
    NSString *result = translated;
    NSString *problem = failure;
    [stateLock unlock];
    // Clippa clearRequest：先摘 completion 再 cleanup translator；
    // request/translator 强引用活到此处才释放。
    @try {
        if ([request respondsToSelector:@selector(setCompletionHandler:)])
            ((void (*)(id, SEL, id))objc_msgSend)(request,
                @selector(setCompletionHandler:), nil);
        if ([translator respondsToSelector:@selector(cleanup)])
            ((void (*)(id, SEL))objc_msgSend)(translator,
                @selector(cleanup));
    } @catch (__unused NSException *e) {}
    if (result.length) {
        STDiagLog([NSString stringWithFormat:
            @"apple translate ok %@->%@ chars=%lu", sourceId, targetId,
            (unsigned long)result.length]);
        return result;
    }
    STDiagLog([NSString stringWithFormat:
        @"apple translate fail %@->%@ %@", sourceId, targetId,
        problem ?: @"timeout"]);
    if (errorMessage) *errorMessage = problem ?: @"系统翻译超时";
    return nil;
}

static void STSystemTranslate(NSString *text, STTranslateCompletion completion) {
    dispatch_async(STLocalQueue(), ^{
        __block NSString *result = nil;
        __block NSString *err = nil;
        STLocalRunSingleFlight(@"translate", &err, ^{
            result = STAppleTranslateSync(text, &err);
        });
        result = [result stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (result.length) {
            STTranslateFinish(completion, result, nil);
            return;
        }
        NSString *reason = err.length ? err : @"系统翻译未返回译文";
        STGoogleTranslate(text, ^(NSString *translated, NSString *errorMessage) {
            STTranslateFinish(completion, translated, translated.length
                ? [NSString stringWithFormat:@"%@，已用谷歌翻译", reason]
                : (errorMessage ?: @"翻译失败"));
        });
    });
}
void STTranslateText(NSString *text, STTranslateCompletion completion) {
    if (!completion) return;
    if (!text.length) {
        STTranslateFinish(completion, nil, @"没有可翻译的文字");
        return;
    }
    switch (STTranslateServiceValue()) {
        case STTranslateServiceGoogle: STGoogleTranslate(text, completion); break;
        case STTranslateServiceYoudao: STYoudaoTranslate(text, completion); break;
        case STTranslateServiceBaidu: STBaiduTranslate(text, completion); break;
        case STTranslateServiceSystem: STSystemTranslate(text, completion); break;
        case STTranslateServiceOff:
        default:
            STTranslateFinish(completion, nil, @"翻译服务未开启，请在设置→翻译服务开启");
            break;
    }
}
