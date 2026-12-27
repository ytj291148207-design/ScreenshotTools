// OCR / 翻译服务实现。网络请求异步、超时 15 秒；在线 OCR 未填密钥或失败时
// 回退系统 Vision 并把原因交给调用方 toast。CommonCrypto 在 libSystem 中，
// 无需额外链接库（HMAC/SHA256/MD5 均可用）。
#import "STTextServices.h"
#import "STShared.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <unistd.h>
#import <sys/stat.h>
#import <errno.h>
#import <string.h>
#import <fcntl.h>
#import <stdlib.h>
#import <notify.h>
#import <time.h>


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

// ------------------------------------------------ 守护进程客户端
// Vision（OCR/扫码）与系统翻译（_LTTranslator）一律在 launchd 拉起的
// stocrtool 守护进程里跑（学 Snapper3 snapper3ocrd / Clippa clippad）：
// 进程内 Vision 会在 ANE 模型 dealloc 时崩 SpringBoard 进安全模式，
// 从 SpringBoard 直接 spawn 子进程又继承 SB 沙盒、Vision perform
// 全部失败（真机退出码 4 实证），故没有 spawn 兜底——守护进程不在
// 就明确报错。IPC 用共享目录请求文件（无 Mach 服务/entitlement 依赖）：
// 写 ocr_req_<uuid>.req（四行：类型/参数/载荷路径/结果路径）+
// Darwin 通知唤醒，轮询结果文件；失败时守护进程写 <result>.err
//（内容为可直接 toast 的原因）。心跳文件 mtime 判断守护进程存活。
static NSString *STDaemonDir(void) {
    return @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
}

static BOOL STDaemonAlive(void) {
    NSString *heartbeat = [STDaemonDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    struct stat st = {0};
    return stat(heartbeat.fileSystemRepresentation, &st) == 0 &&
           time(NULL) - st.st_mtime <= 5;
}

// 同步等守护进程处理（调用方在后台队列）。返回结果文本（可为空串
// = 成功但无内容）；失败返回 nil 并置 errorMessage。
static NSString *STDaemonRequest(NSString *type, NSString *arg,
                                 NSString *payloadPath,
                                 NSTimeInterval timeout,
                                 NSString **errorMessage) {
    NSString *dir = STDaemonDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    chmod(dir.fileSystemRepresentation, 0755);
    if (!STDaemonAlive()) {
        STDiagLog([NSString stringWithFormat:
            @"daemon not alive type=%@", type]);
        if (errorMessage)
            *errorMessage = @"OCR 守护进程未运行，请重新越狱/重启后再试，或在设置改用在线服务";
        return nil;
    }
    NSString *stamp = NSUUID.UUID.UUIDString;
    NSString *resultPath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_%@.txt", stamp]];
    NSString *errPath = [resultPath stringByAppendingString:@".err"];
    NSString *reqPath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_req_%@.req", stamp]];
    NSString *reqContent = [NSString stringWithFormat:@"%@\n%@\n%@\n%@\n",
        type, arg ?: @"", payloadPath, resultPath];
    // 原子写：守护进程不会读到写一半的请求。
    if (![reqContent writeToFile:reqPath atomically:YES
            encoding:NSUTF8StringEncoding error:nil]) {
        if (errorMessage) *errorMessage = @"临时文件写入失败";
        return nil;
    }
    chmod(reqPath.fileSystemRepresentation, 0644);
    notify_post("com.netskao.screenshottools.ocr.request");
    NSString *result = nil;
    NSString *failure = nil;
    int polls = (int)(timeout / 0.05);
    for (int i = 0; i < polls; i++) {
        if (access(resultPath.fileSystemRepresentation, F_OK) == 0) {
            result = [NSString stringWithContentsOfFile:resultPath
                encoding:NSUTF8StringEncoding error:nil] ?: @"";
            break;
        }
        if (access(errPath.fileSystemRepresentation, F_OK) == 0) {
            failure = [[NSString stringWithContentsOfFile:errPath
                encoding:NSUTF8StringEncoding error:nil]
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            break;
        }
        usleep(50000);
    }
    [[NSFileManager defaultManager] removeItemAtPath:reqPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:resultPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:errPath error:nil];
    if (result) {
        STDiagLog([NSString stringWithFormat:
            @"daemon %@ ok chars=%lu", type, (unsigned long)result.length]);
        return result;
    }
    STDiagLog([NSString stringWithFormat:
        @"daemon %@ fail %@", type, failure ?: @"timeout"]);
    if (errorMessage)
        *errorMessage = failure.length ? failure : @"识别超时，请重试";
    return nil;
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

// 写归一化 PNG 到共享目录，返回路径（失败 nil）。
static NSString *STDaemonWritePNG(UIImage *image) {
    UIImage *normalized = STVisionNormalizedImage(image);
    NSData *png = normalized.CGImage ? UIImagePNGRepresentation(normalized) : nil;
    if (!png.length) return nil;
    NSString *dir = STDaemonDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    chmod(dir.fileSystemRepresentation, 0755);
    NSString *path = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_%@.png", NSUUID.UUID.UUIDString]];
    if (![png writeToFile:path atomically:YES]) return nil;
    chmod(path.fileSystemRepresentation, 0644);
    return path;
}

// 全部守护进程请求串行化 + 在飞守卫：连点 OCR/翻译/扫码不叠加。
static NSString *STDaemonVisionRequest(NSString *type, NSString *arg,
                                       UIImage *image, NSString **errorMessage) {
    static NSLock *inFlightLock;
    static dispatch_once_t lockOnce;
    dispatch_once(&lockOnce, ^{ inFlightLock = [NSLock new]; });
    if (![inFlightLock tryLock]) {
        if (errorMessage) *errorMessage = @"识别中，请稍候再试";
        return nil;
    }
    NSString *result = nil;
    NSString *err = nil;
    @try {
        NSString *pngPath = STDaemonWritePNG(image);
        if (!pngPath) {
            err = @"图片编码失败";
        } else {
            result = STDaemonRequest(type, arg, pngPath, 25.0, &err);
            [[NSFileManager defaultManager] removeItemAtPath:pngPath error:nil];
        }
    } @catch (NSException *exception) {
        err = [NSString stringWithFormat:@"识别失败：%@",
               exception.reason ?: @"未知异常"];
        result = nil;
    } @finally {
        [inFlightLock unlock];
    }
    if (errorMessage) *errorMessage = err;
    return result;
}

static NSString *STVisionRecognize(UIImage *image, NSString **errorMessage) {
    NSString *text = STDaemonVisionRequest(@"ocr",
        STVisionLanguage(STOCRLanguageValue()), image, errorMessage);
    text = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text && !text.length && errorMessage && !*errorMessage)
        *errorMessage = @"未识别到文字";
    return text.length ? text : nil;
}

void STScanBarcodes(UIImage *image, STScanCompletion completion) {
    if (!completion) return;
    if (!image.CGImage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(@[], @"图片无效，无法扫码");
        });
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = nil;
        NSString *text = STDaemonVisionRequest(@"scan", @"", image, &err);
        NSMutableArray<NSString *> *payloads = [NSMutableArray array];
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            NSString *payload = [line stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (payload.length && ![payloads containsObject:payload])
                [payloads addObject:payload];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(payloads, payloads.count ? nil
                : (err ?: @"未识别到条码/二维码，请框住完整的码再试"));
        });
    });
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


// 系统翻译（Clippa 做法）：_LTTranslator 在守护进程里跑（私有
// Translation 框架对象 dealloc/mach port 风险不进 SpringBoard），
// 失败/超时/守护进程不在时回退谷歌并说明。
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

static void STSystemTranslate(NSString *text, STTranslateCompletion completion) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *dir = STDaemonDir();
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
            withIntermediateDirectories:YES attributes:nil error:nil];
        chmod(dir.fileSystemRepresentation, 0755);
        NSString *textPath = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"ocr_%@.src.txt",
                NSUUID.UUID.UUIDString]];
        NSString *err = nil;
        NSString *result = nil;
        if ([text writeToFile:textPath atomically:YES
                encoding:NSUTF8StringEncoding error:nil]) {
            chmod(textPath.fileSystemRepresentation, 0644);
            result = STDaemonRequest(@"translate", STAppleTargetLocaleId(),
                                     textPath, 12.0, &err);
            [[NSFileManager defaultManager] removeItemAtPath:textPath
                error:nil];
        } else {
            err = @"临时文件写入失败";
        }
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
