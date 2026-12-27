// OCR / 翻译服务实现。网络请求异步、超时 15 秒；在线 OCR 未填密钥或失败时
// 回退系统 Vision 并把原因交给调用方 toast。CommonCrypto 在 libSystem 中，
// 无需额外链接库（HMAC/SHA256/MD5 均可用）。
#import "STTextServices.h"
#import "STShared.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/wait.h>
#import <signal.h>
#import <unistd.h>
#import <sys/stat.h>
#import <errno.h>
#import <string.h>

extern char **environ;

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

// ------------------------------------------------ 系统 Vision（独立进程 stocrtool）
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

// 工具路径解析：真机报「组件缺失」= 旧版只试 dylib 后缀推导 +
// /var/jb + /usr/bin 且用 NSFileManager isExecutableFileAtPath 判定，
// 隐根（roothide）下 jbroot 路径对 SpringBoard 可能不可 stat，
// 后缀不匹配时也直接落空。现多路探测：
// 1. postinst 落到共享目录的副本（/var/mobile/...，SB 必可达）；
// 2. dylib 每个祖先目录下的 usr/bin/stocrtool；
// 3. dylib 路径首个 /Library/ 前缀（STJBRootPrefix 同法）；
// 4. 固定 /var/jb、/usr/bin。
// 判定用 access()，存在但不可执行时尝试 chmod；全部候选与 errno
// 写诊断日志。找到 jbroot 原件时顺手复制一份到共享目录供下次直达。
static NSString *STOCRSharedToolPath(void) {
    return @"/var/mobile/Library/Preferences/"
           @"com.netskao.screenshottools.frames/stocrtool";
}
static NSString *STOCRToolPath(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    [candidates addObject:STOCRSharedToolPath()];
    Dl_info info;
    if (dladdr((const void *)STOCRToolPath, &info) && info.dli_fname) {
        NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
        STDiagLog([NSString stringWithFormat:@"OCR dylib=%@", dylibPath]);
        NSString *dir = dylibPath.stringByDeletingLastPathComponent;
        while (dir.length > 1) {
            [candidates addObject:[dir stringByAppendingPathComponent:
                @"usr/bin/stocrtool"]];
            NSString *parent = dir.stringByDeletingLastPathComponent;
            if ([parent isEqualToString:dir]) break;
            dir = parent;
        }
        NSRange libRange = [dylibPath rangeOfString:@"/Library/"];
        if (libRange.location != NSNotFound && libRange.location > 0) {
            NSString *root = [dylibPath substringToIndex:libRange.location];
            [candidates addObject:[root stringByAppendingPathComponent:
                @"usr/bin/stocrtool"]];
        }
    }
    [candidates addObjectsFromArray:@[@"/var/jb/usr/bin/stocrtool",
                                      @"/usr/bin/stocrtool"]];
    NSString *existing = nil;
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *path in candidates) {
        if ([seen containsObject:path]) continue;
        [seen addObject:path];
        const char *fsPath = path.fileSystemRepresentation;
        if (access(fsPath, X_OK) == 0) {
            // 原件可达时复制到共享目录（隐根下次免走 jbroot）
            if (![path isEqualToString:STOCRSharedToolPath()] &&
                access(STOCRSharedToolPath().fileSystemRepresentation,
                       X_OK) != 0) {
                NSFileManager *fm = NSFileManager.defaultManager;
                NSString *sharedDir = STOCRSharedToolPath()
                    .stringByDeletingLastPathComponent;
                [fm createDirectoryAtPath:sharedDir
                    withIntermediateDirectories:YES attributes:nil error:nil];
                [fm removeItemAtPath:STOCRSharedToolPath() error:nil];
                if ([fm copyItemAtPath:path
                                toPath:STOCRSharedToolPath() error:nil])
                    chmod(STOCRSharedToolPath().fileSystemRepresentation, 0755);
            }
            return path;
        }
        int accessErrno = errno;
        if (access(fsPath, F_OK) == 0) {
            chmod(fsPath, 0755);
            if (access(fsPath, X_OK) == 0) return path;
            if (!existing) existing = path;
            STDiagLog([NSString stringWithFormat:
                @"OCR tool exists not exec %@ errno=%d", path, accessErrno]);
        }
    }
    STDiagLog([NSString stringWithFormat:
        @"OCR tool missing candidates=%@", [seen.allObjects componentsJoinedByString:@","]]);
    // 存在但权限判定不过也尝试 spawn（stat 被拦时 spawn 可能可达），
    // 失败由调用方报启动失败并带 errno，不再误报组件缺失。
    return existing;
}

// 独立进程 OCR（根治安全模式）：SpringBoard 内绝不跑 Vision，
// 选区图写临时 PNG → posix_spawn stocrtool → 读结果文件。
// 工具崩溃/超时只 toast 失败，SB 不受影响。翻译复用此链。
static NSString *STVisionRecognizeImpl(UIImage *image, NSString **errorMessage) {
    UIImage *base = STVisionNormalizedImage(image, 1.0);
    if (!base.CGImage) {
        if (errorMessage) *errorMessage = @"图片无效（无像素数据）";
        return nil;
    }
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    CGFloat factor = pixelLong > 2048 ? 2048.0 / pixelLong
                   : (pixelLong < 1024 ? MIN(2.0, 1024.0 / MAX(pixelLong, 1)) : 1.0);
    UIImage *sized = factor == 1.0 ? base
                                   : STVisionNormalizedImage(image, factor);
    if (!sized.CGImage) sized = base;
    NSData *png = UIImagePNGRepresentation(sized);
    if (!png.length) {
        if (errorMessage) *errorMessage = @"图片编码失败";
        return nil;
    }
    NSString *toolPath = STOCRToolPath();
    if (!toolPath.length) {
        STDiagLog(@"OCR tool missing");
        if (errorMessage)
            *errorMessage = @"OCR 组件缺失，请重装插件后再试";
        return nil;
    }
    NSString *dir = @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *stamp = NSUUID.UUID.UUIDString;
    NSString *imagePath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_%@.png", stamp]];
    NSString *resultPath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_%@.txt", stamp]];
    if (![png writeToFile:imagePath atomically:YES]) {
        if (errorMessage) *errorMessage = @"临时文件写入失败";
        return nil;
    }
    NSArray<NSString *> *wanted = STVisionLanguages(STOCRLanguageValue());
    NSString *languageArg = [wanted componentsJoinedByString:@","];
    STDiagLog([NSString stringWithFormat:
        @"OCR spawn tool=%@ lang=%@ img=%dx%d", toolPath, languageArg,
        (int)CGImageGetWidth(sized.CGImage),
        (int)CGImageGetHeight(sized.CGImage)]);
    const char *argv[] = {toolPath.fileSystemRepresentation,
                          imagePath.fileSystemRepresentation,
                          languageArg.UTF8String,
                          resultPath.fileSystemRepresentation, NULL};
    pid_t pid = 0;
    int spawnResult = posix_spawn(&pid, toolPath.fileSystemRepresentation,
                                  NULL, NULL, (char *const *)argv, environ);
    NSString *text = nil;
    NSString *failure = nil;
    if (spawnResult != 0 || pid <= 0) {
        STDiagLog([NSString stringWithFormat:
            @"OCR spawn fail path=%@ result=%d %s", toolPath,
            spawnResult, strerror(spawnResult)]);
        failure = [NSString stringWithFormat:
            @"OCR 组件启动失败（%d）", spawnResult];
    } else {
        // 12 秒超时：轮询 waitpid，超时杀进程。
        int status = 0;
        BOOL finished = NO;
        for (int i = 0; i < 120; i++) {
            pid_t done = waitpid(pid, &status, WNOHANG);
            if (done == pid) { finished = YES; break; }
            if (done < 0) break;
            usleep(100000);
        }
        if (!finished) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            failure = @"OCR 超时，请重试";
        } else if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
            failure = [NSString stringWithFormat:
                @"OCR 组件异常退出（status %d）", status];
        } else {
            text = [NSString stringWithContentsOfFile:resultPath
                encoding:NSUTF8StringEncoding error:nil];
            text = [text stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        }
    }
    [[NSFileManager defaultManager] removeItemAtPath:imagePath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:resultPath error:nil];
    STDiagLog(text.length ? @"OCR end ok (tool)"
                          : [NSString stringWithFormat:@"OCR end fail (tool) %@",
                             failure ?: @"empty"]);
    if (text.length) return text;
    if (errorMessage)
        *errorMessage = failure ?: @"未识别到文字";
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
        static NSMutableArray *retainedForever;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{ retainedForever = [NSMutableArray array]; });
        @synchronized (retainedForever) {
            [retainedForever addObject:translator];
            [retainedForever addObject:request];
        }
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
