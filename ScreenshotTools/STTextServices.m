// OCR / 翻译服务实现。网络请求异步、超时 15 秒；在线 OCR 未填密钥或失败时
// 回退系统 Vision 并把原因交给调用方 toast。CommonCrypto 在 libSystem 中，
// 无需额外链接库（HMAC/SHA256/MD5 均可用）。
#import "STTextServices.h"
#import "STShared.h"
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <objc/message.h>
#import <dlfcn.h>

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

// ------------------------------------------------ 系统 Vision（本地）

// Vision 请求/处理器永不释放池：崩溃 .ips 实证为 ANE 模型 dealloc 时
// _dispatch_semaphore_dispose「Semaphore object deallocated while in
// use」（iOS 16.3.1 SpringBoard 内）。Snapper3 把 OCR 放独立守护进程
// snapper3ocrd 避开此坑；进程内最稳妥的等价手段是请求/处理器用完
// 不 dealloc（OCR 低频，每次多留一份模型引用，换绝不安全模式）。
static void STVisionRetainForever(id object) {
    if (!object) return;
    static NSMutableArray *pool;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pool = [NSMutableArray array]; });
    @synchronized (pool) { [pool addObject:object]; }
}
// Snapper 守护进程同款参数：preferBackgroundProcessing + usesCPUOnly，
// 两者都在全部配置完成后最后设置（改 revision/语言可能重置）。
static void STVisionApplySafeConfig(VNRecognizeTextRequest *request) {
    if ([request respondsToSelector:@selector(setPreferBackgroundProcessing:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setPreferBackgroundProcessing:), YES);
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), YES);
}

static NSArray<NSString *> *STVisionLanguages(STOCRLanguage language) {
    switch (language) {
        case STOCRLanguageZhHant: return @[@"zh-Hant", @"en-US"];
        case STOCRLanguageEnglish: return @[@"en-US"];
        case STOCRLanguageJapanese: return @[@"ja-JP", @"en-US"];
        case STOCRLanguageKorean: return @[@"ko-KR", @"en-US"];
        case STOCRLanguageZhHans: return @[@"zh-Hans", @"en-US"];
        case STOCRLanguageAuto:
        default: return @[@"zh-Hans", @"zh-Hant", @"en-US"];
    }
}

// 图片归一化：方向摆正、透明底垫白、不透明重绘（脱离 IOSurface 背衬），
// 保证 Vision 拿到的是标准位图。scaleFactor>1 时放大（小字兜底）。
static UIImage *STVisionNormalizedImage(UIImage *image, CGFloat scaleFactor) {
    if (!image.CGImage) return nil;
    // 用方向摆正后的像素尺寸：Left/Right 方向宽高互换，按 CGImage
    // 原始宽高画会把图拉变形，识别文字与原文对不上。
    CGFloat w = image.size.width * image.scale * scaleFactor;
    CGFloat h = image.size.height * image.scale * scaleFactor;
    if (w < 1 || h < 1) return nil;
    if (MAX(w, h) > 6000) {
        CGFloat f = 6000 / MAX(w, h);
        w *= f; h *= f;
    }
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(floor(w), floor(h)) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGRect full = CGRectMake(0, 0, floor(w), floor(h));
        [[UIColor whiteColor] setFill];
        CGContextFillRect(ctx.CGContext, full);
        [image drawInRect:full]; // drawInRect 按 imageOrientation 摆正
    }];
}

// 灰度 + 对比增强版（深色底/低对比截图兜底）。
static UIImage *STVisionEnhancedImage(UIImage *image) {
    if (!image.CGImage) return nil;
    CIImage *input = [CIImage imageWithCGImage:image.CGImage];
    CIFilter *mono = [CIFilter filterWithName:@"CIColorControls"];
    [mono setValue:input forKey:kCIInputImageKey];
    [mono setValue:@0.0 forKey:kCIInputSaturationKey];
    [mono setValue:@1.35 forKey:kCIInputContrastKey];
    [mono setValue:@0.05 forKey:kCIInputBrightnessKey];
    CIImage *output = mono.outputImage;
    if (!output) return nil;
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:nil]; });
    CGImageRef cg = [context createCGImage:output fromRect:output.extent];
    if (!cg) return nil;
    UIImage *result = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return result;
}

static NSString *STVisionRecognizeScored(UIImage *image, BOOL correction,
    VNRequestTextRecognitionLevel level, NSInteger revision,
    NSArray<NSString *> *languages, NSString **errorMessage, double *outScore,
    BOOL preferCJK);
static NSString *STVisionRecognizeSnapperStyle(UIImage *image,
    VNRequestTextRecognitionLevel level, NSInteger revision,
    NSString *language, NSString **errorMessage, double *outScore,
    BOOL preferCJK);
// 同步执行，调用方放后台队列。image 须已归一化（方向 Up）。
static NSString *STVisionRecognizeOnce(UIImage *image, BOOL correction,
                                       VNRequestTextRecognitionLevel level,
                                       NSInteger revision,
                                       NSArray<NSString *> *languages,
                                       NSString **errorMessage) {
    return STVisionRecognizeScored(image, correction, level, revision,
                                   languages, errorMessage, NULL, NO);
}
static NSString *STVisionRecognizeScored(UIImage *image, BOOL correction,
                                       VNRequestTextRecognitionLevel level,
                                       NSInteger revision,
                                       NSArray<NSString *> *languages,
                                       NSString **errorMessage,
                                       double *outScore,
                                       BOOL preferCJK) {
    if (!image.CGImage) {
        if (errorMessage) *errorMessage = @"图片无效";
        return nil;
    }
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = level;
    if (revision > 0) request.revision = (NSUInteger)revision;
    // minimumTextHeight 为 iOS 16+ 属性（默认 1/32 会吞掉截图正文
    // 小字，设 0 不设下限）；iOS 15 无此 setter，必须运行时守卫，
    // 否则 unrecognized selector 崩溃。iOS 15 靠 2x 放大兜底小字。
    // 不设 minimumTextHeight（Snapper 守护进程亦不设；0 会让检测器
    // 走全图小字路径，模型负载与崩溃面都更大）。小字靠放大钳制。
    // iOS 16+ 自动检测语言会忽略 recognitionLanguages（中文被按英文
    // 模型识别成拉丁乱码的头号嫌疑），必须显式关掉；语言最后设置，
    // 避免改 revision/level 时被重置。zh-Hans 必须排第一。
    if ([request respondsToSelector:@selector(setAutomaticallyDetectsLanguage:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setAutomaticallyDetectsLanguage:), NO);
    if (languages.count) request.recognitionLanguages = languages;
    // 语言校正由调用方决定（现统一开，中文也开）。
    request.usesLanguageCorrection = correction;
    STVisionApplySafeConfig(request);
    NSLog(@"[ScreenshotTools OCR] revision=%ld level=%ld correction=%d "
          @"languages=%@ image=%dx%d",
          (long)revision, (long)level, correction,
          [request.recognitionLanguages componentsJoinedByString:@","],
          (int)CGImageGetWidth(image.CGImage),
          (int)CGImageGetHeight(image.CGImage));
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:image.CGImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    STVisionRetainForever(request);
    STVisionRetainForever(handler);
    STDiagLog(@"OCR perform begin");
    NSError *performError = nil;
    BOOL performed = NO;
    // iOS 16.3.1 Vision/ANE 已知崩溃（.ips：VNCRImageReaderDetector
    // 线程内 _ANEModel dealloc 时 semaphore deallocated while in use）：
    // 请求/处理器在 autoreleasepool 内保活到结果取完，链路串行化见
    // STVisionRecognize 入口的串行队列，避免并发 OCR/扫码叠加。
    @try {
        performed = [handler performRequests:@[request] error:&performError];
    } @catch (NSException *exception) {
        performed = NO;
        if (!performError)
            performError = [NSError errorWithDomain:@"STVision" code:-1
                userInfo:@{NSLocalizedDescriptionKey:
                    exception.reason ?: @"Vision 异常"}];
    }
    (void)handler; (void)request;
    if (!performed) {
        if (errorMessage)
            *errorMessage = [NSString stringWithFormat:@"Vision 识别失败：%@",
                             performError.localizedDescription ?: @"未知错误"];
        return nil;
    }
    // 阅读顺序排序：Vision 结果顺序不保证行序。按 boundingBox
    // （原点左下）顶边从上到下、同行（纵向重叠过半）从左到右，
    // 同行碎片合并一行，标点原样保留。低置信噪声（图标误认）过滤。
    NSMutableArray<VNRecognizedTextObservation *> *obsList =
        [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        if (top.string.length && top.confidence >= 0.25) [obsList addObject:obs];
    }
    [obsList sortUsingComparator:^NSComparisonResult(
        VNRecognizedTextObservation *a, VNRecognizedTextObservation *b) {
        CGRect ba = a.boundingBox, bb = b.boundingBox;
        CGFloat overlap = MIN(CGRectGetMaxY(ba), CGRectGetMaxY(bb)) -
                          MAX(CGRectGetMinY(ba), CGRectGetMinY(bb));
        CGFloat minH = MIN(ba.size.height, bb.size.height);
        if (minH > 0 && overlap > minH * 0.5) // 同一行
            return ba.origin.x < bb.origin.x ? NSOrderedAscending
                                             : NSOrderedDescending;
        return CGRectGetMaxY(ba) > CGRectGetMaxY(bb) ? NSOrderedAscending
                                                      : NSOrderedDescending;
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    CGRect lineBox = CGRectNull;
    double score = 0;
    for (VNRecognizedTextObservation *obs in obsList) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        double lineScore = (double)top.string.length * (0.5 + top.confidence);
        if (preferCJK) {
            // 中文优先择优：CJK 字符加权、纯拉丁乱码降权，防止放大版
            // 英文模型乱码靠字数赢过正确中文（真机中文全错即此类）。
            NSUInteger cjk = 0;
            for (NSUInteger ci = 0; ci < top.string.length; ci++) {
                unichar ch = [top.string characterAtIndex:ci];
                if (ch >= 0x4E00 && ch <= 0x9FFF) cjk++;
            }
            lineScore += (double)cjk * 2.0;
            if (cjk == 0) lineScore *= 0.35;
        }
        score += lineScore;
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
            lines[lines.count - 1] = [prev stringByAppendingFormat:@"%@%@",
                needSpace ? @" " : @"", top.string];
            lineBox = CGRectUnion(lineBox, box);
        } else {
            [lines addObject:top.string];
            lineBox = box;
        }
    }
    if (outScore) *outScore = score;
    NSString *text = [lines componentsJoinedByString:@"\n"];
    return text.length ? text : nil;
}

// Snapper3 等价配置（反编译行为移植）：原始 CGImage 直喂无 orientation
// 参数、单语言、usesLanguageCorrection=YES（中文也开）、usesCPUOnly=YES、
// 不设 minimumTextHeight / automaticallyDetectsLanguage。中文乱码时
// 这组已验证组合优先，其余增强链随后按 CJK 加权分择优。
static NSString *STVisionRecognizeSnapperStyle(UIImage *image,
    VNRequestTextRecognitionLevel level, NSInteger revision,
    NSString *language, NSString **errorMessage, double *outScore,
    BOOL preferCJK) {
    if (!image.CGImage || !language.length) return nil;
    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = level;
    request.usesLanguageCorrection = YES;
    request.recognitionLanguages = @[language];
    if (revision > 0) request.revision = (NSUInteger)revision;
    // 改 revision 会重置语言，之后再设一次保证单语言生效。
    request.recognitionLanguages = @[language];
    STVisionApplySafeConfig(request);
    NSLog(@"[ScreenshotTools OCR] snapper-style level=%ld revision=%ld "
          @"language=%@ image=%dx%d", (long)level, (long)revision, language,
          (int)CGImageGetWidth(image.CGImage),
          (int)CGImageGetHeight(image.CGImage));
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:image.CGImage options:@{}];
    STVisionRetainForever(request);
    STVisionRetainForever(handler);
    NSError *performError = nil;
    BOOL performed = NO;
    // iOS 16.3.1 Vision/ANE 已知崩溃（.ips：VNCRImageReaderDetector
    // 线程内 _ANEModel dealloc 时 semaphore deallocated while in use）：
    // 请求/处理器在 autoreleasepool 内保活到结果取完，链路串行化见
    // STVisionRecognize 入口的串行队列，避免并发 OCR/扫码叠加。
    @try {
        performed = [handler performRequests:@[request] error:&performError];
    } @catch (NSException *exception) {
        performed = NO;
        if (!performError)
            performError = [NSError errorWithDomain:@"STVision" code:-1
                userInfo:@{NSLocalizedDescriptionKey:
                    exception.reason ?: @"Vision 异常"}];
    }
    (void)handler; (void)request;
    if (!performed) {
        if (errorMessage)
            *errorMessage = [NSString stringWithFormat:@"Vision 识别失败：%@",
                             performError.localizedDescription ?: @"未知错误"];
        return nil;
    }
    NSMutableArray<VNRecognizedTextObservation *> *obsList =
        [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in request.results ?: @[])
        if ([obs topCandidates:1].firstObject.string.length)
            [obsList addObject:obs];
    [obsList sortUsingComparator:^NSComparisonResult(
        VNRecognizedTextObservation *a, VNRecognizedTextObservation *b) {
        CGRect ba = a.boundingBox, bb = b.boundingBox;
        CGFloat overlap = MIN(CGRectGetMaxY(ba), CGRectGetMaxY(bb)) -
                          MAX(CGRectGetMinY(ba), CGRectGetMinY(bb));
        CGFloat minH = MIN(ba.size.height, bb.size.height);
        if (minH > 0 && overlap > minH * 0.5)
            return ba.origin.x < bb.origin.x ? NSOrderedAscending
                                             : NSOrderedDescending;
        return CGRectGetMaxY(ba) > CGRectGetMaxY(bb) ? NSOrderedAscending
                                                      : NSOrderedDescending;
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    CGRect lineBox = CGRectNull;
    double score = 0;
    for (VNRecognizedTextObservation *obs in obsList) {
        VNRecognizedText *top = [obs topCandidates:1].firstObject;
        double lineScore = (double)top.string.length * (0.5 + top.confidence);
        if (preferCJK) {
            NSUInteger cjk = 0;
            for (NSUInteger ci = 0; ci < top.string.length; ci++) {
                unichar ch = [top.string characterAtIndex:ci];
                if (ch >= 0x4E00 && ch <= 0x9FFF) cjk++;
            }
            lineScore += (double)cjk * 2.0;
            if (cjk == 0) lineScore *= 0.35;
        }
        score += lineScore;
        CGRect box = obs.boundingBox;
        BOOL sameLine = !CGRectIsNull(lineBox) &&
            (MIN(CGRectGetMaxY(lineBox), CGRectGetMaxY(box)) -
             MAX(CGRectGetMinY(lineBox), CGRectGetMinY(box))) >
                MIN(lineBox.size.height, box.size.height) * 0.5;
        if (sameLine && lines.count) {
            lines[lines.count - 1] = [lines.lastObject
                stringByAppendingString:top.string];
            lineBox = CGRectUnion(lineBox, box);
        } else {
            [lines addObject:top.string];
            lineBox = box;
        }
    }
    if (outScore) *outScore = score;
    NSString *text = [lines componentsJoinedByString:@"\n"];
    return text.length ? text : nil;
}

static BOOL STTextContainsCJK(NSString *text) {
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar ch = [text characterAtIndex:i];
        if (ch >= 0x4E00 && ch <= 0x9FFF) return YES;
    }
    return NO;
}

static NSString *STVisionRecognizeImpl(UIImage *image, NSString **errorMessage) {
    UIImage *base = STVisionNormalizedImage(image, 1.0);
    if (!base.CGImage) {
        if (errorMessage) *errorMessage = @"图片无效（无像素数据）";
        return nil;
    }
    // Accurate + Revision3（iOS 16+；iOS 15 无 Rev3 用 Rev2）：Fast+
    // Rev2 中文乱码实证（「系统 Vision（本地）」→拉丁乱码）。防崩靠
    // 请求/处理器永不释放 + 单次 + 串行 + 钳制 + preferBackground，
    // 不再靠降级识别质量。
    BOOL rev3 = [NSProcessInfo.processInfo
        isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
    NSInteger primaryRevision = rev3
        ? (NSInteger)VNRecognizeTextRequestRevision3
        : (NSInteger)VNRecognizeTextRequestRevision2;
    // 语言：与当前 revision 支持表取交集；查不到表时直接用期望语言，
    // 绝不因查询失败把语言清空（旧版清空后默认英文，中文必空）。
    NSArray<NSString *> *wanted = STVisionLanguages(STOCRLanguageValue());
    NSError *supportedError = nil;
    NSArray<NSString *> *supported = nil;
    if ([VNRecognizeTextRequest respondsToSelector:
            @selector(supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:)])
        supported = [VNRecognizeTextRequest
            supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
            revision:(NSUInteger)primaryRevision error:&supportedError];
    NSMutableArray<NSString *> *languages = [NSMutableArray array];
    if (supported.count) {
        // 前缀匹配：支持表写法与期望不一致（如带地区后缀）时旧版精确
        // 匹配会把 zh-Hans 过滤掉、只剩 en-US，中文必变拉丁乱码。
        for (NSString *lang in wanted) {
            for (NSString *sup in supported) {
                if ([sup isEqualToString:lang] ||
                    [sup hasPrefix:[lang stringByAppendingString:@"-"]] ||
                    [lang hasPrefix:[sup stringByAppendingString:@"-"]]) {
                    if (![languages containsObject:lang])
                        [languages addObject:lang];
                    break;
                }
            }
        }
    }
    // 期望语言绝不丢：交集缺了中文也把期望列表整体用上（Vision 对
    // 不支持的语言至多忽略该项，不会把中文降级成英文模型）。
    if (![languages containsObject:wanted.firstObject])
        languages = [wanted mutableCopy];
    NSLog(@"[ScreenshotTools OCR] wanted=%@ supported=%@ using=%@",
          [wanted componentsJoinedByString:@","],
          supported.count ? [supported componentsJoinedByString:@","] : @"(nil)",
          [languages componentsJoinedByString:@","]);
    BOOL chinese = NO;
    for (NSString *lang in languages)
        if ([lang hasPrefix:@"zh"]) chinese = YES;

    NSString *lastError = nil;
    NSString *text = nil;
    // Snapper 等价单语言：取支持表原样字符串（不自拼），查不到用期望值。
    NSString *singleLanguage = wanted.firstObject;
    for (NSString *sup in supported ?: @[]) {
        if ([sup isEqualToString:wanted.firstObject] ||
            [sup hasPrefix:[wanted.firstObject stringByAppendingString:@"-"]]) {
            singleLanguage = sup;
            break;
        }
    }
    // 兜底链：原图精确（中文关校正）→ 原图开校正 → 2x 放大 →
    // 灰度增强 → 快速级别 → 旧 revision。任一出字即返回。
    // 准确优先：原图与 2x 放大都试，按字数×置信度择优（旧版任一
    // 出字即返回，小字误认/漏行也直接交差，与原文对不上）。
    // 单次识别（彻底防崩）：旧链最多 3 次 performRequests 仍在
    // iOS 16.3.1 触发 Vision ANE 模型 dealloc 信号量崩溃。现只跑
    // 一次：图片长边钳到 1024–2048（过大降采样防 ANE 内存峰值，
    // 过小放大保小字），Accurate + 单/主语言 + 校正 + CPU only。
    // 识别为空直接返回，不再重试叠加模型建毁。
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    CGFloat factor = pixelLong > 2048 ? 2048.0 / pixelLong
                   : (pixelLong < 1024 ? MIN(2.0, 1024.0 / MAX(pixelLong, 1)) : 1.0);
    UIImage *sized = factor == 1.0 ? base
                                   : STVisionNormalizedImage(image, factor);
    if (!sized.CGImage) sized = base;
    NSArray<NSString *> *primaryLanguages = languages;
    if (chinese && languages.count > 1)
        primaryLanguages = @[singleLanguage];
    double score = 0;
    STDiagLog([NSString stringWithFormat:
        @"OCR begin lang=%@ rev=%ld accurate=1 img=%dx%d",
        [primaryLanguages componentsJoinedByString:@","],
        (long)primaryRevision,
        (int)CGImageGetWidth(sized.CGImage),
        (int)CGImageGetHeight(sized.CGImage)]);
    // 语言校正开（中文也开，Snapper 同款；关校正中文乱码）。
    text = STVisionRecognizeScored(sized, YES,
        VNRequestTextRecognitionLevelAccurate, primaryRevision,
        primaryLanguages, &lastError, &score, chinese);
    STDiagLog(text.length ? @"OCR end ok" : @"OCR end empty/fail");
    if (text.length) return text;
    if (errorMessage) {
        *errorMessage = lastError.length ? lastError :
            [NSString stringWithFormat:
             @"未识别到文字（图 %dx%d，语言 %@，revision %ld）",
             (int)CGImageGetWidth(sized.CGImage),
             (int)CGImageGetHeight(sized.CGImage),
             [primaryLanguages componentsJoinedByString:@"/"],
             (long)primaryRevision];
    }
    return nil;
}

// 全部 Vision OCR 串行化：并发 performRequests（OCR+翻译+扫码叠加）
// 会放大 iOS 16.3.1 ANE 模型 dealloc 信号量崩溃。串行队列同步执行，
// 调用方本就在后台队列，不阻塞主线程。
static NSString *STVisionRecognize(UIImage *image, NSString **errorMessage) {
    static dispatch_queue_t visionQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        visionQueue = dispatch_queue_create("com.netskao.screenshottools.vision",
                                            DISPATCH_QUEUE_SERIAL);
    });
    // 在飞守卫：连点 OCR/翻译不叠加第二次 Vision（串行队列只排队
    // 不防叠加，排队连跑同样反复建毁 ANE 模型）。忙时直接报错。
    static NSLock *inFlightLock;
    static dispatch_once_t lockOnce;
    dispatch_once(&lockOnce, ^{ inFlightLock = [NSLock new]; });
    if (![inFlightLock tryLock]) {
        if (errorMessage) *errorMessage = @"识别中，请稍候再试";
        return nil;
    }
    __block NSString *result = nil;
    __block NSString *err = nil;
    @try {
        dispatch_sync(visionQueue, ^{
            @autoreleasepool { result = STVisionRecognizeImpl(image, &err); }
        });
    } @catch (NSException *exception) {
        err = [NSString stringWithFormat:@"Vision 识别失败：%@",
               exception.reason ?: @"未知异常"];
        result = nil;
    } @finally {
        [inFlightLock unlock];
    }
    if (errorMessage) *errorMessage = err;
    return result;
}
static void STVisionFallback(UIImage *image, NSString *reason, STOCRCompletion completion) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *visionError = nil;
        NSString *text = STVisionRecognize(image, &visionError);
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

// 系统翻译（Clippa 做法）：Apple 原生私有 Translation 框架
// LTTranslator + LTParagraphTranslationRequest，iOS 15 起可用，
// 无需 17.4。全部动态探测 + @try 兜底，失败/超时回退谷歌并说明。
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

static void STAppleTranslateFallback(NSString *text,
                                     STTranslateCompletion completion,
                                     NSString *reason) {
    STGoogleTranslate(text, ^(NSString *result, NSString *errorMessage) {
        STTranslateFinish(completion, result, result.length
            ? [NSString stringWithFormat:@"%@，已用谷歌翻译", reason]
            : (errorMessage ?: @"翻译失败"));
    });
}

static void STSystemTranslate(NSString *text, STTranslateCompletion completion) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/Translation.framework/Translation",
               RTLD_LAZY);
    });
    Class translatorClass = NSClassFromString(@"LTTranslator");
    Class requestClass = NSClassFromString(@"LTParagraphTranslationRequest");
    if (!translatorClass || !requestClass) {
        STAppleTranslateFallback(text, completion, @"系统翻译框架不可用");
        return;
    }
    __block BOOL finished = NO;
    void (^finishOnce)(NSString *, NSString *) = ^(NSString *result, NSString *err) {
        if (finished) return;
        finished = YES;
        if (result.length) STTranslateFinish(completion, result, nil);
        else STAppleTranslateFallback(text, completion,
                                      err ?: @"系统翻译未返回译文");
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        finishOnce(nil, @"系统翻译超时");
    });
    @try {
        NSLocale *target = [NSLocale localeWithLocaleIdentifier:STAppleTargetLocaleId()];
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
        if (!translator || !request) {
            finishOnce(nil, @"系统翻译初始化失败");
            return;
        }
        // 同 Vision：translator/request 永不释放，防私有框架对象
        // dealloc 时 mach port/信号量崩溃带崩 SpringBoard。
        STVisionRetainForever(translator);
        STVisionRetainForever(request);
        STDiagLog(@"system translate begin");
        // Clippa 用的入口：translate:useDedicatedTextMachPort:，
        // 结果经 delegate/completion 回调；多签名探测。
        void (^handleResult)(id, NSError *) = ^(id result, NSError *error) {
            if (error) { finishOnce(nil, error.localizedDescription); return; }
            NSMutableArray *lines = [NSMutableArray array];
            id paras = nil;
            @try { paras = [result valueForKey:@"paragraphs"]; } @catch (__unused NSException *e) {}
            if ([paras isKindOfClass:NSArray.class]) {
                for (id para in (NSArray *)paras) {
                    NSString *t = nil;
                    if ([para isKindOfClass:NSString.class]) t = para;
                    else @try { t = [para valueForKey:@"translatedText"]; }
                         @catch (__unused NSException *e) {}
                    if (t.length) [lines addObject:t];
                }
            }
            if (!lines.count && [result isKindOfClass:NSString.class])
                [lines addObject:result];
            finishOnce([lines componentsJoinedByString:@"\n"], nil);
        };
        SEL withCompletion = @selector(translate:useDedicatedTextMachPort:completion:);
        SEL plain = @selector(translate:useDedicatedTextMachPort:);
        if ([translator respondsToSelector:withCompletion]) {
            ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
                translator, withCompletion, request, NO, handleResult);
        } else if ([translator respondsToSelector:plain]) {
            if ([translator respondsToSelector:@selector(setDelegate:)])
                [translator setValue:(id)handleResult forKey:@"delegate"];
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                translator, plain, request, NO);
        } else {
            finishOnce(nil, @"系统翻译入口不可用");
        }
        // 保活到回调/超时
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 9 * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{ (void)translator; (void)request; });
    } @catch (NSException *e) {
        finishOnce(nil, [NSString stringWithFormat:@"系统翻译异常：%@", e.reason ?: e.name]);
    }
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
