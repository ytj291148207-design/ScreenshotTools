// OCR / 翻译服务实现。本地识别（OCR/扫码）走 stocrtool 守护
// 进程：SpringBoard 内零 Vision——真机 .ips 实证 SB 内 perform
// 中模型 dealloc 会崩进安全模式，CPU-only 也未阻止。系统翻译
// 系统翻译改走系统翻译弹窗（选词菜单「翻译」sheet，见
// STPresentSystemTranslationPopup）：弹窗由系统翻译 UI 服务
// 自己呈现、不经咱们的进程身份调 translationd。弹窗不回传
// 译文，故系统翻译不走 STTranslateText 的 completion 路，
// 各入口直接弹弹窗；失败明说、不回退 Google 掩盖。唯一例外
// 是全屏原位翻译：译文要贴回原文位置、弹窗给不了，夕熙定
// 自动换能回传译文的非系统兜底链（DeepL→有道免API→Google→百度/有道密钥，STTranslateTextInPlace），
// 不弹弹窗、不改设置里的服务选择。Apple Translate（原生）
// 只走 stocrtool 守护直连引擎回填，宿主进程内不调 _LTTranslator。
// 网络请求异步、
// 超时 15 秒；在线 OCR 未填密钥或失败时回退本地守护进程识别并
// 把原因交给调用方 toast。CommonCrypto 在 libSystem 中，无需额外
// 链接库（HMAC/SHA256/MD5 均可用）。
#import "STTextServices.h"
#import "STShared.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <notify.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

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
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
#pragma clang diagnostic pop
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
static void STHTTPPerformTimeout(NSMutableURLRequest *request,
                                 NSTimeInterval timeout,
                                 STHTTPCompletion completion) {
    request.timeoutInterval = timeout;
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = timeout;
    config.timeoutIntervalForResource = timeout;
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
static void STHTTPPerform(NSMutableURLRequest *request, STHTTPCompletion completion) {
    STHTTPPerformTimeout(request, STTextServiceTimeout, completion);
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
// 本地 OCR/扫码/系统翻译走 stocrtool 守护进程（对齐 Clippa
// clippad：LaunchDaemon mobile 用户、RunAtLoad+KeepAlive，SB 内
// 零本地识别框架）。协议与 STOCRTool.m 约定：共享目录写
// ocr_req_<id>.req（四行：类型 ocr|scan|translate / 参数 / 载荷
// 路径 / 结果路径），Darwin 通知唤醒；守护主进程内串行处理，
// 结果落 <result>、失败落 <result>.err（内容为可 toast 的原因）；
// 心跳 ocr_daemon.alive 每秒更新 mtime 且内容为「<pid> <版本号>」
// （旧守护只有 pid，无版本号即旧进程）。空结果文件不立即定案：
// 继续轮询 .err 一段宽限，.err 原因优先于空结果，不吞原因。守护不
// 在（心跳缺失/过期）只返回失败原因给调用方 toast，绝不在 SB
// 内兜底直跑识别。全部请求走一条串行队列 + 单飞守卫。

static NSString *STDaemonSharedDir(void) {
    return @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
}

static dispatch_queue_t STLocalQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        queue = dispatch_queue_create(
            "com.netskao.screenshottools.daemonclient", attr);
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
        STDiagLog([NSString stringWithFormat:@"daemon %@ busy", kind]);
        if (errorMessage) *errorMessage = @"识别中，请稍候再试";
        return NO;
    }
    @try {
        work();
    } @catch (NSException *exception) {
        STDiagLog([NSString stringWithFormat:@"daemon %@ exception %@ %@",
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

// 守护存活：心跳 mtime 在 6 秒内（守护心跳线程每秒更新，串行
// 处理请求期间也不断）。
static BOOL STDaemonAlive(void) {
    NSString *heartbeat = [STDaemonSharedDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    struct stat st = {0};
    if (stat(heartbeat.fileSystemRepresentation, &st) != 0) return NO;
    return (time(NULL) - st.st_mtime) <= 6;
}

// 心跳文件里的守护 pid（读不到/解析失败返回 0）。内容
// 「<pid> <版本号>」，intValue 只解析首个整数，兼容旧格式。
static int STDaemonHeartbeatPid(void) {
    NSString *heartbeat = [STDaemonSharedDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    NSString *text = [NSString stringWithContentsOfFile:heartbeat
        encoding:NSUTF8StringEncoding error:nil];
    return text.length ? text.intValue : 0;
}

// 心跳文件里的守护版本号（第二段）；旧守护心跳只有 pid、
// 无版本号，返回 nil，日志里标旧进程便于定案进程没换掉。
static NSString *STDaemonHeartbeatVersion(void) {
    NSString *heartbeat = [STDaemonSharedDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    NSString *text = [NSString stringWithContentsOfFile:heartbeat
        encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [text
            componentsSeparatedByCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet])
        if (part.length) [parts addObject:part];
    return parts.count > 1 ? parts[1] : nil;
}

// 原子落盘：临时文件 → rename，守护读到的永远是完整文件。
static BOOL STDaemonWriteFile(NSString *path, NSData *data) {
    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp%d",
                         path, (int)getpid()];
    if (![data writeToFile:tmpPath atomically:NO]) return NO;
    chmod(tmpPath.fileSystemRepresentation, 0666);
    if (rename(tmpPath.fileSystemRepresentation,
               path.fileSystemRepresentation) != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    chmod(path.fileSystemRepresentation, 0666);
    return YES;
}

// 同步发一个守护请求（串行队列上、单飞内调用）。成功返回结果
// 文本（可为空串，调用方判空）；失败返回 nil + 可 toast 原因。
// 守护不在时先等 2 秒（刚装完/刚开机守护可能还在拉起），仍不
// 在直接失败，不写请求、不在 SB 内兜底。
static NSString *STDaemonRequestSync(NSString *type, NSString *arg,
                                     NSData *payload, NSString *payloadExt,
                                     NSTimeInterval timeout,
                                     NSString **errorMessage) {
    if (!STDaemonAlive()) {
        NSDate *grace = [NSDate dateWithTimeIntervalSinceNow:2.0];
        while (!STDaemonAlive() && grace.timeIntervalSinceNow > 0)
            [NSThread sleepForTimeInterval:0.1];
    }
    if (!STDaemonAlive()) {
        STDiagLog([NSString stringWithFormat:
            @"daemon %@ unavailable (no heartbeat)", type]);
        if (errorMessage)
            *errorMessage = @"识别组件未运行，请重启设备或重新安装插件";
        return nil;
    }
    NSString *version = STDaemonHeartbeatVersion();
    if (![version isEqualToString:@"1.0.5-source5"]) {
        STDiagLog([NSString stringWithFormat:
            @"daemon %@ wrong build %@ require 1.0.5-source5",
            type, version ?: @"(no version)"]);
        if (errorMessage)
            *errorMessage = [NSString stringWithFormat:
                @"识别组件版本不匹配（%@），请重新安装并重启守护进程",
                version ?: @"旧版"];
        return nil;
    }
    NSString *dir = STDaemonSharedDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *reqId = [NSString stringWithFormat:@"%d-%lld-%@",
        (int)getpid(), (long long)(NSDate.date.timeIntervalSince1970 * 1000),
        NSUUID.UUID.UUIDString];
    NSString *payloadPath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_payload_%@.%@", reqId, payloadExt]];
    NSString *resultPath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_result_%@.txt", reqId]];
    NSString *errPath = [resultPath stringByAppendingString:@".err"];
    NSString *reqPath = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ocr_req_%@.req", reqId]];
    NSString *result = nil;
    NSString *failure = nil;
    if (!STDaemonWriteFile(payloadPath, payload)) {
        failure = @"图片编码失败";
    } else {
        NSString *request = [NSString stringWithFormat:@"%@\n%@\n%@\n%@",
                             type, arg ?: @"", payloadPath, resultPath];
        NSData *requestData = [request
            dataUsingEncoding:NSUTF8StringEncoding];
        if (!STDaemonWriteFile(reqPath, requestData)) {
            failure = @"识别请求写入失败，请重试";
        } else {
            // 发请求前记守护 pid：轮询中 pid 变化（守护崩溃被
            // KeepAlive 拉起）或心跳超 3 秒未更新，立即失败，
            // 不让用户等满超时。
            int daemonPid = STDaemonHeartbeatPid();
            STDiagLog([NSString stringWithFormat:
                @"daemon %@ request pid=%d version=%@", type, daemonPid,
                STDaemonHeartbeatVersion() ?: @"(none, old daemon)"]);
            notify_post("com.netskao.screenshottools.ocr.request");
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
            // 空结果/空 .err 不立即定案（旧守护可能先落空文件、
            // 随后才写 .err 原因；看门狗 .err 也是先截断后写）：
            // 继续轮询 3 秒宽限，期间 .err 有内容优先于空结果、
            // 结果有内容优先于空 .err，不把原因吞成「未返回」。
            // 宽限过后仍只有空结果才按空结果返回（OCR 未识别/
            // 扫码无码的合法空），只有空 .err 才报通用失败。
            NSDate *emptySince = nil;
            BOOL sawEmptyResult = NO;
            BOOL sawEmptyErr = NO;
            NSDate *lastHeartbeatCheck = [NSDate date];
            while (deadline.timeIntervalSinceNow > 0) {
                // stat 看大小再读文件：旧版每 10ms fileExists+
                // 整文件读一遍（空文件也读），轮询本身抢 CPU
                // 与守护 perform 争核（HammerIt 进程内无此开销，
                // IPC 轮询必须够轻）。
                struct stat errStat = {0}, resultStat = {0};
                if (stat(errPath.fileSystemRepresentation, &errStat) == 0) {
                    if (errStat.st_size > 0) {
                        NSString *errText = [NSString
                            stringWithContentsOfFile:errPath
                            encoding:NSUTF8StringEncoding error:nil];
                        NSString *errTrimmed = [errText
                            stringByTrimmingCharactersInSet:
                                NSCharacterSet.whitespaceAndNewlineCharacterSet];
                        if (errTrimmed.length) {
                            failure = errTrimmed;
                            break;
                        }
                    }
                    sawEmptyErr = YES;
                    if (!emptySince) emptySince = [NSDate date];
                }
                if (stat(resultPath.fileSystemRepresentation,
                         &resultStat) == 0) {
                    if (resultStat.st_size > 0) {
                        NSString *resultText = [NSString
                            stringWithContentsOfFile:resultPath
                            encoding:NSUTF8StringEncoding error:nil] ?: @"";
                        if (resultText.length) {
                            result = resultText;
                            break;
                        }
                    }
                    sawEmptyResult = YES;
                    if (!emptySince) emptySince = [NSDate date];
                }
                if (emptySince) {
                    if (-emptySince.timeIntervalSinceNow < 3.0) {
                        [NSThread sleepForTimeInterval:0.01];
                        continue;
                    }
                    STDiagLog([NSString stringWithFormat:
                        @"daemon %@ empty result=%d err=%d after grace, no err content pid=%d version=%@",
                        type, (int)sawEmptyResult, (int)sawEmptyErr,
                        STDaemonHeartbeatPid(),
                        STDaemonHeartbeatVersion() ?: @"(none, old daemon)"]);
                    if (sawEmptyResult &&
                        ![type isEqualToString:@"translate"])
                        result = @"";
                    else if ([type isEqualToString:@"translate"])
                        // translate 空结果不合法：报守护 pid/version
                        // 区分旧守护未替换（version 无 err1 标记）
                        // 与新守护写空，不再裸「未返回译文」。
                        failure = [NSString stringWithFormat:
                            @"未返回译文（空结果文件，守护 pid=%d version=%@）",
                            STDaemonHeartbeatPid(),
                            STDaemonHeartbeatVersion()
                                ?: @"无（旧守护未替换）"];
                    else failure = @"识别失败，请重试";
                    break;
                }
                // 心跳 pid 读文件+stat 节流到 0.2s 一次：崩溃
                // 判定晚 0.2s 无感，轮询热循环只剩两次 stat。
                if (-lastHeartbeatCheck.timeIntervalSinceNow < 0.2) {
                    [NSThread sleepForTimeInterval:0.01];
                    continue;
                }
                lastHeartbeatCheck = [NSDate date];
                int currentPid = STDaemonHeartbeatPid();
                NSString *heartbeat = [STDaemonSharedDir()
                    stringByAppendingPathComponent:@"ocr_daemon.alive"];
                struct stat hbStat = {0};
                BOOL heartbeatStale =
                    stat(heartbeat.fileSystemRepresentation, &hbStat) != 0 ||
                    (time(NULL) - hbStat.st_mtime) > 3;
                if ((daemonPid > 0 && currentPid > 0 &&
                     currentPid != daemonPid) || heartbeatStale) {
                    STDiagLog([NSString stringWithFormat:
                        @"daemon %@ restarted pid %d->%d stale=%d version=%@",
                        type, daemonPid, currentPid, (int)heartbeatStale,
                        STDaemonHeartbeatVersion() ?: @"(none, old daemon)"]);
                    failure = @"识别组件重启，请重试";
                    break;
                }
                [NSThread sleepForTimeInterval:0.01];
            }
            if (!result && !failure) {
                // 超时定案前最后查一次 .err：宽限/截止边缘落的
                // 原因不能吞；只有空结果则按空结果返回不报超时。
                NSString *errText = [NSString
                    stringWithContentsOfFile:errPath
                    encoding:NSUTF8StringEncoding error:nil];
                NSString *errTrimmed = [errText
                    stringByTrimmingCharactersInSet:
                        NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (errTrimmed.length) {
                    failure = errTrimmed;
                } else if (sawEmptyResult &&
                           ![type isEqualToString:@"translate"]) {
                    result = @"";
                } else if (sawEmptyResult) {
                    failure = [NSString stringWithFormat:
                        @"未返回译文（空结果文件，守护 pid=%d version=%@）",
                        STDaemonHeartbeatPid(),
                        STDaemonHeartbeatVersion()
                            ?: @"无（旧守护未替换）"];
                } else {
                    STDiagLog([NSString stringWithFormat:
                        @"daemon %@ timeout %.0fs alive=%d pid=%d version=%@",
                        type, timeout, (int)STDaemonAlive(),
                        STDaemonHeartbeatPid(),
                        STDaemonHeartbeatVersion() ?: @"(none, old daemon)"]);
                    failure = STDaemonAlive() ? @"识别超时，请重试"
                        : @"识别组件未运行，请重启设备或重新安装插件";
                }
            }
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:payloadPath error:nil];
    [fm removeItemAtPath:resultPath error:nil];
    [fm removeItemAtPath:errPath error:nil];
    [fm removeItemAtPath:reqPath error:nil];
    if (!result && errorMessage) *errorMessage = failure;
    return result;
}

// OCR 恒自动多语言：传 "*" 给守护，主路只跑简中/繁中/英文/越南语
// （简中优先防拉丁模型抢中文；日韩泰俄阿靠探针路），不再有识别
// 语言选择。全部语种一起跑是多文字选区慢的主因，已收窄。

// 图片归一化：方向摆正、透明底垫白、不透明重绘（脱离 IOSurface
// 背衬），长边压到 2560（与守护上限同口径，全屏截图不再先
// 缩到 2048 重绘一遍）、小图放大到 1024（小字识别率）。
static UIImage *STDaemonNormalizedImage(UIImage *image) {
    if (!image.CGImage) return nil;
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    if (pixelLong < 1) return nil;
    CGFloat factor = pixelLong > 2560 ? 2560.0 / pixelLong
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

static NSData *STDaemonImagePayload(UIImage *image) {
    // 已摆正、不透明、长边在 1024-2560 内时直出 JPEG，省整图重绘
    // 一遍像素拷贝（多文字选区图大，重绘+编码是 perform 外主要耗时）。
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    CGImageAlphaInfo alpha = image.CGImage
        ? CGImageGetAlphaInfo(image.CGImage) : kCGImageAlphaLast;
    BOOL opaque = alpha == kCGImageAlphaNone ||
        alpha == kCGImageAlphaNoneSkipFirst ||
        alpha == kCGImageAlphaNoneSkipLast;
    if (image.imageOrientation == UIImageOrientationUp && opaque &&
        pixelLong >= 1024 && pixelLong <= 2560) {
        NSData *direct = UIImageJPEGRepresentation(image, 0.92);
        if (direct.length) return direct;
    }
    UIImage *normalized = STDaemonNormalizedImage(image);
    if (!normalized) return nil;
    // JPEG 0.92：PNG 编码全屏图是 IPC 最大耗时，JPEG 编/解码
    // 快一个量级，0.92 质量对 OCR/扫码精度无可见影响。
    return UIImageJPEGRepresentation(normalized, 0.92);
}

// 本地 OCR（守护进程）：在线服务失败/未填密钥的回退与默认服务
// 都走这里。reason 为需带进 toast 的回退原因，无则 nil。
static void STDaemonFallback(UIImage *image, NSString *reason, STOCRCompletion completion) {
    dispatch_async(STLocalQueue(), ^{
        __block NSString *text = nil;
        __block NSString *daemonError = nil;
        STLocalRunSingleFlight(@"ocr", &daemonError, ^{
            NSData *payload = STDaemonImagePayload(image);
            if (!payload.length) { daemonError = @"图片编码失败"; return; }
            NSString *raw = STDaemonRequestSync(@"ocr",
                @"*", payload, @"jpg",
                15.0, &daemonError);
            text = [raw stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (raw && !text.length && !daemonError)
                daemonError = @"未识别到文字";
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (text.length) {
                completion(text, reason.length
                    ? [NSString stringWithFormat:@"%@，已用系统 Vision 识别", reason] : nil);
            } else if (daemonError.length) {
                completion(nil, reason.length
                    ? [NSString stringWithFormat:@"%@；%@", reason, daemonError]
                    : daemonError);
            } else {
                completion(nil, reason.length
                    ? [NSString stringWithFormat:@"%@；系统 Vision 也未识别到文字", reason]
                    : @"未识别到文字");
            }
        });
    });
}

// 带坐标 OCR：守护 ocrboxes 返回 JSON 行段（文本+归一化坐标）。
void STOCRRecognizeBoxes(UIImage *image, STOCRBoxesCompletion completion) {
    if (!completion) return;
    if (!image.CGImage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(@[], @"图片无效，无法识别");
        });
        return;
    }
    dispatch_async(STLocalQueue(), ^{
        __block NSArray<NSDictionary *> *segments = @[];
        __block NSString *err = nil;
        STLocalRunSingleFlight(@"ocrboxes", &err, ^{
            NSData *payload = STDaemonImagePayload(image);
            if (!payload.length) { err = @"图片编码失败"; return; }
            NSString *raw = STDaemonRequestSync(@"ocrboxes", @"*",
                payload, @"jpg", 15.0, &err);
            if (!raw.length) return;
            id json = [NSJSONSerialization
                JSONObjectWithData:[raw dataUsingEncoding:
                    NSUTF8StringEncoding] options:0 error:nil];
            if (![json isKindOfClass:NSArray.class]) {
                err = @"识别结果异常，请重试";
                return;
            }
            NSMutableArray *out = [NSMutableArray array];
            for (id item in (NSArray *)json)
                if ([item isKindOfClass:NSDictionary.class] &&
                    [item[@"t"] isKindOfClass:NSString.class] &&
                    [item[@"t"] length])
                    [out addObject:item];
            segments = out;
            STDiagLog([NSString stringWithFormat:
                @"daemon ocrboxes segments=%lu",
                (unsigned long)segments.count]);
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            // 全屏翻译需文字坐标，固定走系统 Vision 取坐标
            // （翻译仍走所选翻译服务）；夕熙定此事不再弹窗
            // 提示，成功时 message 为 nil，只报识别失败。
            completion(segments, segments.count ? nil
                : (err ?: @"未识别到文字"));
        });
    });
}

// ------------------------------------------------ 扫码（守护进程）
// 条码+二维码、反色兜底都在守护进程内，SB 只发请求等结果。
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
            // 扫码载荷走 PNG 无损原图：JPEG 伪影+归一化缩放插值
            // 会糊掉密集码模块（OCR 的 JPEG 路不适用于扫码）。
            // 方向已正时直出原像素；需摆正才走归一化重绘。
            NSData *payload = nil;
            NSString *ext = @"png";
            if (image.imageOrientation == UIImageOrientationUp)
                payload = UIImagePNGRepresentation(image);
            if (!payload.length) {
                payload = STDaemonImagePayload(image);
                ext = @"jpg";
            }
            if (!payload.length) { err = @"图片编码失败"; return; }
            STDiagLog([NSString stringWithFormat:
                @"daemon scan payload ext=%@ bytes=%lu image=%.0fx%.0f@%.0fx",
                ext, (unsigned long)payload.length,
                image.size.width, image.size.height, image.scale]);
            NSString *raw = STDaemonRequestSync(@"scan", @"", payload,
                                                ext, 15.0, &err);
            if (!raw) return;
            NSMutableArray<NSString *> *out = [NSMutableArray array];
            for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
                NSString *item = [line stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (item.length && ![out containsObject:item])
                    [out addObject:item];
            }
            payloads = out;
            STDiagLog([NSString stringWithFormat:
                @"daemon scan ok payloads=%lu",
                (unsigned long)payloads.count]);
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(payloads, payloads.count ? nil
                : (err ?: @"未识别到条码/二维码，请框住完整的码再试"));
        });
    });
}

// ------------------------------------------------ 百度 OCR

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

// 韩文靠空格分词：谚文与拉丁/数字一样是「空格分词字」，
// 折行合并补空格、自动过滤空格保留，口径与守护路一致。
static BOOL STOCRIsHangulChar(unichar c) {
    return (c >= 0xAC00 && c <= 0xD7A3) ||
           (c >= 0x1100 && c <= 0x11FF) ||
           (c >= 0x3130 && c <= 0x318F) ||
           (c >= 0xA960 && c <= 0xA97F) ||
           (c >= 0xD7B0 && c <= 0xD7FF) ||
           (c >= 0xFFA0 && c <= 0xFFDC);
}
static BOOL STOCRIsSpacedWordChar(unichar c) {
    return (c >= '0' && c <= '9') ||
           (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
           STOCRIsHangulChar(c);
}

// 同句折行合并（无几何的百度/腾讯路；守护 Vision 路按几何判，不走这里，免得把几何判开的两个气泡又并回去）：上一行
// 是长行（>=12 字，气泡一行常只有十二三字）且没句末标点、
// 下一行不是列表项/空行分隔，
// 判为宽度折行并成一句，复制不带换行。短行列表、标题、句号
// 结尾、空行分段都不并。英文/韩文折行两词间补空格，中文
// 直接连，英文连字符断词去掉连字符。
// 英文短语短行（Watermark function 等列表项）：两三个词、
// 纯拉丁字母，字符数虽过 12 也不是折行，不与下一行并。
// 与守护 Vision 路 STToolLineIsShortPhrase 同口径。
static BOOL STOCRLineIsShortPhrase(NSString *t) {
    NSUInteger latin = 0, cjk = 0;
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) latin++;
        else if (c >= 0x4E00 && c <= 0x9FFF) cjk++;
    }
    if (!latin || cjk) return NO;
    NSUInteger count = 0;
    for (NSString *w in [t componentsSeparatedByCharactersInSet:
             [NSCharacterSet whitespaceCharacterSet]])
        if (w.length) count++;
    return count <= 3;
}
// 百度/腾讯路逐行符号清洗（与守护 Vision 路 STToolFilteredOCRString
// 同口径的精简版）：表情/图标符号区整段剔除，❌ 误读成的孤立
// X/x/×/Ｘ/Χ/Х 行首尾剥掉，纯符号行整行丢；句读标点行保留。
static BOOL STOCRScalarIsSymbol(uint32_t s) {
    return (s >= 0x2190 && s <= 0x21FF) || (s >= 0x2300 && s <= 0x23FF) ||
           (s >= 0x2460 && s <= 0x24FF) || (s >= 0x2500 && s <= 0x25FF) ||
           (s >= 0x2600 && s <= 0x27BF) || (s >= 0x27F0 && s <= 0x27FF) ||
           (s >= 0x2900 && s <= 0x297F) || (s >= 0x2B00 && s <= 0x2BFF) ||
           (s >= 0x1F000 && s <= 0x1FAFF) || (s >= 0x1FB00 && s <= 0x1FBFF) ||
           (s >= 0xE000 && s <= 0xF8FF) || (s >= 0xFE00 && s <= 0xFE0F) ||
           (s >= 0x20D0 && s <= 0x20FF) || s == 0xFFFC || s == 0xFFFD;
}
static BOOL STOCRTokenIsCrossGlyph(NSString *tok) {
    if (tok.length != 1) return NO;
    unichar c = [tok characterAtIndex:0];
    return c == 'X' || c == 'x' || c == 0x00D7 || c == 0xFF38 ||
           c == 0xFF58 || c == 0x03A7 || c == 0x03C7 || c == 0x0425 ||
           c == 0x0445 || c == 0x2A2F;
}
static BOOL STOCRRestIsCodeOrCJK(NSString *rest) {
    if ([rest rangeOfString:@" "].location == NSNotFound) return YES;
    for (NSUInteger i = 0; i < rest.length; i++) {
        unichar c = [rest characterAtIndex:i];
        if ((c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF))
            return YES;
    }
    return NO;
}
static NSString *STOCRCleanLine(NSString *raw) {
    if (!raw.length) return nil;
    NSMutableString *cleaned = [NSMutableString string];
    [raw enumerateSubstringsInRange:NSMakeRange(0, raw.length)
        options:NSStringEnumerationByComposedCharacterSequences
        usingBlock:^(NSString *seq, NSRange range, NSRange enclosing,
                     BOOL *stop) {
            BOOL drop = NO;
            for (NSUInteger i = 0; i < seq.length && !drop; i++) {
                uint32_t s = [seq characterAtIndex:i];
                if (s >= 0xD800 && s <= 0xDBFF && i + 1 < seq.length) {
                    uint32_t lo = [seq characterAtIndex:i + 1];
                    if (lo >= 0xDC00 && lo <= 0xDFFF) {
                        s = 0x10000 + ((s - 0xD800) << 10) + (lo - 0xDC00);
                        i++;
                    }
                }
                if (STOCRScalarIsSymbol(s)) drop = YES;
            }
            if (!drop) [cleaned appendString:seq];
        }];
    NSString *t = [cleaned stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while (t.length) {
        if (STOCRTokenIsCrossGlyph(t)) return nil;
        NSRange sp = [t rangeOfString:@" " options:NSBackwardsSearch];
        if (sp.location != NSNotFound && sp.location >= 4 &&
            STOCRRestIsCodeOrCJK([t substringToIndex:sp.location]) &&
            STOCRTokenIsCrossGlyph([t substringFromIndex:sp.location + 1])) {
            t = [[t substringToIndex:sp.location]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceCharacterSet]];
            continue;
        }
        NSRange fp = [t rangeOfString:@" "];
        if (fp.location != NSNotFound && t.length - fp.location - 1 >= 4 &&
            [t rangeOfString:@" " options:0
                        range:NSMakeRange(fp.location + 1,
                            t.length - fp.location - 1)]
                    .location == NSNotFound &&
            STOCRTokenIsCrossGlyph([t substringToIndex:fp.location])) {
            t = [[t substringFromIndex:fp.location + 1]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceCharacterSet]];
            continue;
        }
        if (t.length >= 5 && [t characterAtIndex:t.length - 1] == 0x00D7) {
            t = [t substringToIndex:t.length - 1];
            continue;
        }
        break;
    }
    if (!t.length) return nil;
    // 纯符号行丢（无字母数字汉字且无句读标点）。
    BOOL hasCore = NO, hasSentencePunct = NO;
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if ([alnum characterIsMember:c]) hasCore = YES;
        if ([@".,!?;:。，、；：？！…" rangeOfString:
                [NSString stringWithCharacters:&c length:1]]
                .location != NSNotFound)
            hasSentencePunct = YES;
    }
    if (!hasCore && !hasSentencePunct) return nil;
    return t;
}
static NSString *STOCRMergeWrappedLines(NSString *text) {
    if (![text containsString:@"\n"]) return text;
    NSArray<NSString *> *rows = [text componentsSeparatedByString:@"\n"];
    NSMutableString *out = [NSMutableString string];
    NSString *prev = nil;
    BOOL prevBlank = YES;
    for (NSString *row in rows) {
        NSString *line = [row stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) { prevBlank = YES; prev = nil; continue; }
        BOOL merge = NO;
        if (prev && !prevBlank && prev.length >= 12 &&
            !STOCRLineIsShortPhrase(prev)) {
            unichar last = [prev characterAtIndex:prev.length - 1];
            BOOL terminal = last == 0x3002 || last == 0xFF01 ||
                last == 0xFF1F || last == '!' || last == '?' ||
                last == 0xFF1B || last == ';' || last == 0x2026 ||
                last == '.';
            unichar first = [line characterAtIndex:0];
            BOOL listItem = first == 0x2022 || first == 0x00B7 ||
                first == '-' || first == '*';
            if (!listItem && first >= '0' && first <= '9') {
                NSUInteger i = 0;
                while (i < line.length) {
                    unichar d = [line characterAtIndex:i];
                    if (d < '0' || d > '9') break;
                    i++;
                }
                if (i < line.length) {
                    unichar d = [line characterAtIndex:i];
                    listItem = d == '.' || d == 0x3001 || d == ')';
                }
            }
            merge = !terminal && !listItem;
        }
        if (!out.length) {
            [out appendString:line];
        } else if (merge) {
            if ([out hasSuffix:@"-"]) {
                [out deleteCharactersInRange:
                    NSMakeRange(out.length - 1, 1)];
                [out appendString:line];
            } else {
                unichar last = [out characterAtIndex:out.length - 1];
                unichar first = [line characterAtIndex:0];
                if (STOCRIsSpacedWordChar(last) &&
                    STOCRIsSpacedWordChar(first))
                    [out appendString:@" "];
                [out appendString:line];
            }
        } else {
            [out appendString:prevBlank && prev == nil && out.length
                ? @"\n\n" : @"\n"];
            [out appendString:line];
        }
        prev = line;
        prevBlank = NO;
    }
    return out.length ? out : text;
}

static void STBaiduOCRRecognize(UIImage *image, STOCRCompletion completion) {
    NSString *apiKey = STPrefString(ST_OCR_BAIDU_API_KEY);
    NSString *secretKey = STPrefString(ST_OCR_BAIDU_SECRET_KEY);
    if (!apiKey.length || !secretKey.length) {
        STDaemonFallback(image, @"百度 OCR 未填密钥，请在设置→OCR服务填写", completion);
        return;
    }
    NSString *base64 = STImageBase64(image);
    if (!base64.length) {
        STDaemonFallback(image, @"图片编码失败", completion);
        return;
    }
    STBaiduOCRToken(apiKey, secretKey, ^(NSString *token, NSString *tokenError) {
        if (!token.length) {
            STDaemonFallback(image, tokenError ?: @"百度 OCR 令牌获取失败", completion);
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
            @"language_type": @"CHN_ENG" /* 云端单语言类型，默认中英混合 */,
            @"detect_direction": @"true",
        }) dataUsingEncoding:NSUTF8StringEncoding];
        STHTTPPerform(request, ^(NSData *data, NSInteger status, NSString *errorMessage) {
            if (errorMessage) {
                STDaemonFallback(image, [NSString stringWithFormat:@"百度 OCR 请求失败：%@", errorMessage], completion);
                return;
            }
            NSDictionary *json = STJSONParse(data);
            if (![json isKindOfClass:NSDictionary.class]) {
                STDaemonFallback(image, [NSString stringWithFormat:@"百度 OCR 响应异常（HTTP %ld）", (long)status], completion);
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
                STDaemonFallback(image, [NSString stringWithFormat:@"百度 OCR 失败：%@", msg], completion);
                return;
            }
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            id words = json[@"words_result"];
            if ([words isKindOfClass:NSArray.class]) {
                for (id item in (NSArray *)words) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    NSString *word = STOCRCleanLine(
                        STJSONStringValue(((NSDictionary *)item)[@"words"]));
                    if (word.length) [lines addObject:word];
                }
            }
            NSString *text = STOCRMergeWrappedLines([lines componentsJoinedByString:@"\n"]);
            if (text.length) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(text, nil); });
            } else {
                STDaemonFallback(image, @"百度 OCR 未识别到文字", completion);
            }
        });
    });
}

// ------------------------------------------------ 腾讯 OCR（TC3-HMAC-SHA256）

static void STTencentOCRRecognize(UIImage *image, STOCRCompletion completion) {
    NSString *secretId = STPrefString(ST_OCR_TENCENT_SECRET_ID_KEY);
    NSString *secretKey = STPrefString(ST_OCR_TENCENT_SECRET_KEY_KEY);
    if (!secretId.length || !secretKey.length) {
        STDaemonFallback(image, @"腾讯 OCR 未填密钥，请在设置→OCR服务填写", completion);
        return;
    }
    NSString *base64 = STImageBase64(image);
    if (!base64.length) {
        STDaemonFallback(image, @"图片编码失败", completion);
        return;
    }
    NSDictionary *payloadDict = @{
        @"ImageBase64": base64,
        @"LanguageType": @"zh" /* 云端单语言类型，默认中英文 */,
    };
    NSData *payload = [NSJSONSerialization dataWithJSONObject:payloadDict options:0 error:nil];
    if (!payload.length) {
        STDaemonFallback(image, @"图片编码失败", completion);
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
            STDaemonFallback(image, [NSString stringWithFormat:@"腾讯 OCR 请求失败：%@", errorMessage], completion);
            return;
        }
        NSDictionary *json = STJSONParse(data);
        NSDictionary *response = [json isKindOfClass:NSDictionary.class]
            && [json[@"Response"] isKindOfClass:NSDictionary.class] ? json[@"Response"] : nil;
        if (!response) {
            STDaemonFallback(image, [NSString stringWithFormat:@"腾讯 OCR 响应异常（HTTP %ld）", (long)status], completion);
            return;
        }
        NSDictionary *error = [response[@"Error"] isKindOfClass:NSDictionary.class]
            ? response[@"Error"] : nil;
        if (error) {
            NSString *msg = STJSONStringValue(error[@"Message"])
                ?: STJSONStringValue(error[@"Code"]) ?: @"未知错误";
            STDaemonFallback(image, [NSString stringWithFormat:@"腾讯 OCR 失败：%@", msg], completion);
            return;
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        id detections = response[@"TextDetections"];
        if ([detections isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)detections) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSString *word = STOCRCleanLine(
                    STJSONStringValue(((NSDictionary *)item)[@"DetectedText"]));
                if (word.length) [lines addObject:word];
            }
        }
        NSString *text = STOCRMergeWrappedLines([lines componentsJoinedByString:@"\n"]);
        if (text.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(text, nil); });
        } else {
            STDaemonFallback(image, @"腾讯 OCR 未识别到文字", completion);
        }
    });
}

// 自动过滤空格：中文/标点旁的空格去掉，英文/韩文单词之间保留
// （韩文靠空格分词，删掉整句粘成一串）。规则：空格串（半角/
// 全角/不换行空格/制表符，连续多个算一串）两侧都是拉丁字母、
// 数字或谚文时保留为一个半角空格（如 hello world、안녕 하세요、
// iPhone 16、138 0013 分组数字）；英文句读（,.;:!?）后接拉丁
// 字母/谚文也保留（hello, world / 안녕, 하세요）；谚文与汉字
// 相邻的空格保留（中韩混排的词界）。其余一律去掉：中文之间、
// 中文与英文/数字之间、中文标点旁、行首行尾。换行保留。
static BOOL STOCRIsLatinWordChar(unichar c) {
    if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
        (c >= '0' && c <= '9')) return YES;
    if (c >= 0x00C0 && c <= 0x024F && c != 0x00D7 && c != 0x00F7) return YES;
    if (c >= 0x1E00 && c <= 0x1EFF) return YES; // 越南语等拉丁扩展
    if (c >= 0x0300 && c <= 0x036F) return YES; // 组合变音符
    if (STOCRIsHangulChar(c)) return YES; // 谚文同拉丁：空格分词
    return NO;
}

static NSString *STOCRFilterSpaces(NSString *text) {
    if (!text.length) return text;
    NSUInteger len = text.length;
    NSMutableString *out = [NSMutableString stringWithCapacity:len];
    NSUInteger i = 0;
    while (i < len) {
        unichar c = [text characterAtIndex:i];
        if (c == ' ' || c == '\t' || c == 0x3000 || c == 0x00A0) {
            NSUInteger j = i;
            while (j < len) {
                unichar s = [text characterAtIndex:j];
                if (s != ' ' && s != '\t' && s != 0x3000 && s != 0x00A0) break;
                j++;
            }
            unichar prev = out.length ? [out characterAtIndex:out.length - 1] : 0;
            unichar next = j < len ? [text characterAtIndex:j] : 0;
            BOOL keep = NO;
            if (prev && next) {
                if (STOCRIsLatinWordChar(prev) && STOCRIsLatinWordChar(next))
                    keep = YES;
                else if ((prev == ',' || prev == '.' || prev == ';' ||
                          prev == ':' || prev == '!' || prev == '?') &&
                         STOCRIsLatinWordChar(next) &&
                         !(next >= '0' && next <= '9'))
                    keep = YES; // 英文/韩文句读后空格
                else if ((STOCRIsHangulChar(prev) &&
                          next >= 0x4E00 && next <= 0x9FFF) ||
                         (prev >= 0x4E00 && prev <= 0x9FFF &&
                          STOCRIsHangulChar(next)))
                    keep = YES; // 中韩混排词界空格
            }
            if (keep) [out appendString:@" "];
            i = j;
        } else {
            [out appendFormat:@"%C", c];
            i++;
        }
    }
    return out;
}

void STOCRRecognize(UIImage *image, STOCRCompletion rawCompletion) {
    if (!rawCompletion) return;
    // 出口统一过滤：本地/百度/腾讯/回退四路结果都经此回调，
    // 面板显示、复制、翻译、识别测试用到的都是过滤后文本。
    STOCRCompletion completion = ^(NSString *text, NSString *message) {
        if (text.length && STOCRFilterSpacesEnabled())
            text = STOCRFilterSpaces(text);
        rawCompletion(text, message);
    };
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
            default: STDaemonFallback(image, nil, completion); break;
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
        case STTranslateTargetZhHans: return @"zh-CN";
        case STTranslateTargetVietnamese: return @"vi";
        case STTranslateTargetFrench: return @"fr";
        case STTranslateTargetGerman: return @"de";
        case STTranslateTargetSpanish: return @"es";
        case STTranslateTargetRussian: return @"ru";
        case STTranslateTargetThai: return @"th";
        case STTranslateTargetArabic: return @"ar";
        case STTranslateTargetPortuguese: return @"pt";
        case STTranslateTargetItalian: return @"it";
        case STTranslateTargetIndonesian: return @"id";
        case STTranslateTargetDutch: return @"nl";
        case STTranslateTargetPolish: return @"pl";
        case STTranslateTargetTurkish: return @"tr";
        case STTranslateTargetUkrainian: return @"uk";
default: return @"zh-CN";
    }
}

// Google 免 API 原始请求（无兜底，兜底链在 STTranslateNonSystem）：
// 先 translate.googleapis.com gtx，失败再试 clients5.google.com
// dict-chrome-ex（不同域名，gtx 被墙/超时时偶尔能通）。两家都
// 不通才报失败给兜底链换 DeepL/百度。超时各 4 秒：真机实测
// 谷歌域名在国内网络会干等到超时，压短免得拖住兜底。
static void STGoogleTranslateHost(NSString *text, BOOL secondHost,
                                  STTranslateTarget target,
                                  STTranslateCompletion completion) {
    NSString *urlString = secondHost
        ? [NSString stringWithFormat:
            @"https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=auto&tl=%@&q=%@",
            STGoogleTargetCode(target), STFormEncode(text)]
        : [NSString stringWithFormat:
            @"https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=%@&dt=t&q=%@",
            STGoogleTargetCode(target), STFormEncode(text)];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    [request setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    STHTTPPerformTimeout(request, 4.0, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        id json = errorMessage ? nil : STJSONParse(data);
        NSMutableString *result = [NSMutableString string];
        if ([json isKindOfClass:NSArray.class] && [(NSArray *)json count] > 0
            && [((NSArray *)json)[0] isKindOfClass:NSArray.class]) {
            NSArray *first = ((NSArray *)json)[0];
            if (first.count > 0 && [first[0] isKindOfClass:NSString.class]) {
                // clients5 格式：[["译文","en"]]
                [result appendString:first[0]];
            } else {
                // gtx 格式：[[["译文","原文",...],...],...]
                for (id segment in first) {
                    if ([segment isKindOfClass:NSArray.class] && [(NSArray *)segment count] > 0) {
                        NSString *part = STJSONStringValue(((NSArray *)segment)[0]);
                        if (part.length) [result appendString:part];
                    }
                }
            }
        }
        if (result.length) {
            STTranslateFinish(completion, result, nil);
        } else if (!secondHost) {
            STGoogleTranslateHost(text, YES, target, completion);
        } else if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"Google 请求失败：%@", errorMessage]);
        } else {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"Google 失败（HTTP %ld）", (long)status]);
        }
    });
}

static void STGoogleTranslateRaw(NSString *text, STTranslateTarget target,
                                 STTranslateCompletion completion) {
    STGoogleTranslateHost(text, NO, target, completion);
}

static NSString *STYoudaoTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetEnglish: return @"en";
        case STTranslateTargetJapanese: return @"ja";
        case STTranslateTargetKorean: return @"ko";
        case STTranslateTargetZhHant: return @"zh-CHT";
        case STTranslateTargetZhHans: return @"zh-CHS";
        case STTranslateTargetVietnamese: return @"vi";
        case STTranslateTargetFrench: return @"fr";
        case STTranslateTargetGerman: return @"de";
        case STTranslateTargetSpanish: return @"es";
        case STTranslateTargetRussian: return @"ru";
        case STTranslateTargetThai: return @"th";
        case STTranslateTargetArabic: return @"ar";
        case STTranslateTargetPortuguese: return @"pt";
        case STTranslateTargetItalian: return @"it";
        case STTranslateTargetIndonesian: return @"id";
        case STTranslateTargetDutch: return @"nl";
        case STTranslateTargetPolish: return @"pl";
        case STTranslateTargetTurkish: return @"tr";
        case STTranslateTargetUkrainian: return @"uk";
default: return @"zh-CHS";
    }
}

static void STYoudaoTranslateRaw(NSString *text, STTranslateTarget target,
                                 STTranslateCompletion completion) {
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
        @"to": STYoudaoTargetCode(target),
        @"appKey": appKey,
        @"salt": salt,
        @"sign": sign,
        @"signType": @"v3",
        @"curtime": curtime,
    }) dataUsingEncoding:NSUTF8StringEncoding];
    STHTTPPerformTimeout(request, 10.0, ^(NSData *data, NSInteger status, NSString *errorMessage) {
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

// 有道翻译（免API）：fanyi.youdao.com 网页版同款，免密钥、
// 国内域名。aidemo.youdao.com/trans 演示接口实测匿名回
// 401 not login 已死；旧 dict.youdao.com/webtranslate 加密
// 接口实测译文与原文无关（反爬毒化），都不用。现行路：
// 先 POST dict-trans.youdao.com/translate/key 取临时
// token/secretKey，再 POST /webtranslate/sse 流式翻译，
// 拼 data: 里的 transIncre。签名为网页 bundle 通用机制：
// 参数删空值、key 字典序、末尾 key=<secret>，整串 MD5；
// pointParam 为 key 列表逗号连接。i 先百分号编码再签名。
// 非官方接口、随时可能变化失效（设置行小字已注明），失败
// 报原因进兜底链。2026-12-31 VM 实测英译中/多行/中译英/
// 英译日均通，from=auto 可用、换行保留。
static NSDictionary<NSString *, NSString *> *
STYoudaoWebSignedParams(NSDictionary<NSString *, NSString *> *extra,
                        NSString *secret, NSString *keyid,
                        NSString *keyfrom, NSString *client,
                        NSString *appVersion) {
    NSMutableDictionary<NSString *, NSString *> *params =
        [NSMutableDictionary dictionaryWithDictionary:@{
            @"appVersion": appVersion ?: @"12.0.0",
            @"client": client ?: @"web",
            @"mid": @"1",
            @"vendor": @"web",
            @"screen": @"1",
            @"model": @"1",
            @"imei": @"1",
            @"network": @"wifi",
            @"product": @"webfanyi",
            @"keyfrom": keyfrom ?: @"",
            @"keyid": keyid ?: @"",
            @"mysticTime": [NSString stringWithFormat:@"%lld",
                (long long)(NSDate.date.timeIntervalSince1970 * 1000)],
            @"yduuid": @"abcdefg",
        }];
    [params addEntriesFromDictionary:extra];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *key in params)
        if (params[key].length) [keys addObject:key];
    [keys sortUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *pairs = [NSMutableArray array];
    for (NSString *key in keys)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@",
                          key, params[key]]];
    [pairs addObject:[NSString stringWithFormat:@"key=%@", secret]];
    params[@"sign"] = STMD5Hex([pairs componentsJoinedByString:@"&"]);
    [keys addObject:@"key"];
    params[@"pointParam"] = [keys componentsJoinedByString:@","];
    return params;
}

static void STYoudaoFreeTranslateRaw(NSString *text,
                                     STTranslateTarget target,
                                     STTranslateCompletion completion) {
    if (target == STTranslateTargetUkrainian ||
        target == STTranslateTargetPolish) {
        // 网页版语种表无乌克兰语/波兰语，实测回 HTTP 500，
        // 立即明说进兜底链，不干等。
        STTranslateFinish(completion, nil,
            @"有道翻译（免API）不支持当前目标语言");
        return;
    }
    NSDictionary *tokenParams = STYoudaoWebSignedParams(@{
            @"keyid": @"translate-webmain-key-getter",
            @"targetKeyid": @"translate-webfanyi-webmain",
        }, @"kSy5gtKA4yRUxAVPJPrdYKZ0jBKyd3t1",
        @"translate-webmain-key-getter", @"webfanyi.webmain",
        @"webmain", nil);
    NSString *tokenURL = [NSString stringWithFormat:
        @"https://dict-trans.youdao.com/translate/key?%@",
        STFormBody(tokenParams)];
    NSMutableURLRequest *tokenRequest = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:tokenURL]];
    tokenRequest.HTTPMethod = @"POST";
    [tokenRequest setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    [tokenRequest setValue:@"https://fanyi.youdao.com/"
        forHTTPHeaderField:@"Referer"];
    STHTTPPerformTimeout(tokenRequest, 8.0,
        ^(NSData *data, NSInteger status, NSString *errorMessage) {
        NSDictionary *json = errorMessage ? nil : STJSONParse(data);
        NSDictionary *cred = [json isKindOfClass:NSDictionary.class]
            && [json[@"data"] isKindOfClass:NSDictionary.class]
            ? json[@"data"] : nil;
        NSString *token = STJSONStringValue(cred[@"token"]);
        NSString *secretKey = STJSONStringValue(cred[@"secretKey"]);
        if (!token.length || !secretKey.length) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:
                    @"有道翻译（免API）取凭证失败%@",
                    errorMessage.length
                        ? [NSString stringWithFormat:@"：%@", errorMessage]
                        : [NSString stringWithFormat:@"（HTTP %ld）",
                           (long)status]]);
            return;
        }
        NSDictionary *params = STYoudaoWebSignedParams(@{
                @"product": @"webfanyi",
                @"appVersion": @"1",
                @"client": @"webmain",
                @"keyfrom": @"webfanyi.webmain",
                @"keyid": @"translate-webfanyi-webmain",
                @"modelName": @"llmLite",
                @"useTerm": @"false",
                @"i": STFormEncode(text),
                @"from": @"auto",
                @"to": STYoudaoTargetCode(target),
                @"signSecretKey": secretKey,
                @"keyId": @"translate-webfanyi-webmain",
                @"token": token,
                @"source": @"webmain",
            }, secretKey, @"translate-webfanyi-webmain",
            @"webfanyi.webmain", @"webmain", @"1");
        NSMutableURLRequest *request = [NSMutableURLRequest
            requestWithURL:[NSURL URLWithString:
                @"https://dict-trans.youdao.com/webtranslate/sse"]];
        request.HTTPMethod = @"POST";
        [request setValue:@"application/x-www-form-urlencoded"
            forHTTPHeaderField:@"Content-Type"];
        [request setValue:@"text/event-stream"
            forHTTPHeaderField:@"Accept"];
        [request setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
        [request setValue:@"https://fanyi.youdao.com/"
            forHTTPHeaderField:@"Referer"];
        request.HTTPBody = [STFormBody(params)
            dataUsingEncoding:NSUTF8StringEncoding];
        STHTTPPerformTimeout(request, 15.0,
            ^(NSData *sseData, NSInteger sseStatus,
              NSString *sseError) {
            if (sseError) {
                STTranslateFinish(completion, nil,
                    [NSString stringWithFormat:
                        @"有道翻译（免API）请求失败：%@", sseError]);
                return;
            }
            NSString *raw = [[NSString alloc] initWithData:sseData
                encoding:NSUTF8StringEncoding] ?: @"";
            NSMutableString *result = [NSMutableString string];
            for (NSString *line in
                 [raw componentsSeparatedByString:@"\n"]) {
                NSString *trimmed = [line
                    stringByTrimmingCharactersInSet:
                        NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (![trimmed hasPrefix:@"data:"]) continue;
                NSString *payloadText = [[trimmed substringFromIndex:5]
                    stringByTrimmingCharactersInSet:
                        NSCharacterSet.whitespaceCharacterSet];
                NSDictionary *payload = STJSONParse(
                    [payloadText dataUsingEncoding:NSUTF8StringEncoding]);
                if (![payload isKindOfClass:NSDictionary.class])
                    continue;
                NSString *incre = STJSONStringValue(payload[@"transIncre"]);
                if (incre.length) [result appendString:incre];
            }
            if (result.length) {
                STTranslateFinish(completion, result, nil);
            } else {
                STTranslateFinish(completion, nil,
                    [NSString stringWithFormat:
                        @"有道翻译（免API）失败（HTTP %ld）",
                        (long)sseStatus]);
            }
        });
    });
}

static NSString *STBaiduTranslateTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetEnglish: return @"en";
        case STTranslateTargetJapanese: return @"jp";
        case STTranslateTargetKorean: return @"kor";
        case STTranslateTargetZhHant: return @"cht";
        case STTranslateTargetZhHans: return @"zh";
        case STTranslateTargetVietnamese: return @"vie";
        case STTranslateTargetFrench: return @"fra";
        case STTranslateTargetGerman: return @"de";
        case STTranslateTargetSpanish: return @"spa";
        case STTranslateTargetRussian: return @"ru";
        case STTranslateTargetThai: return @"th";
        case STTranslateTargetArabic: return @"ara";
        case STTranslateTargetPortuguese: return @"pt";
        case STTranslateTargetItalian: return @"it";
        case STTranslateTargetIndonesian: return @"id";
        case STTranslateTargetDutch: return @"nl";
        case STTranslateTargetPolish: return @"pl";
        case STTranslateTargetTurkish: return @"tr";
        case STTranslateTargetUkrainian: return @"ukr";
default: return @"zh";
    }
}

static void STBaiduTranslateRaw(NSString *text, STTranslateTarget target,
                                STTranslateCompletion completion) {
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
        @"to": STBaiduTranslateTargetCode(target),
        @"appid": appId,
        @"salt": salt,
        @"sign": sign,
    }) dataUsingEncoding:NSUTF8StringEncoding];
    STHTTPPerformTimeout(request, 10.0, ^(NSData *data, NSInteger status, NSString *errorMessage) {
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

// DeepL 免 API（新版协议）：旧 www2.deepl.com/jsonrpc
// LMT_handle_texts 已被服务端封禁——返回「旧版本」15 国语言
// 提示当译文或 429。改走官方 Chrome 扩展/iOS App 同款
// oneshot 端点 oneshot-free.www.deepl.com/v1/translate：
// Authorization: None（字面量）、纯 JSON、服务端自动判源语言。
// 非官方接口，失败报给兜底链换其他非系统服务并把原因报给
// 用户。目标语言 oneshot 不支持泰语，同样走兜底链；越南语
// 新版已支持。
static NSString *STDeepLTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetZhHans: return @"zh-Hans";
        case STTranslateTargetZhHant: return @"zh-Hant";
        case STTranslateTargetEnglish: return @"en-US";
        case STTranslateTargetJapanese: return @"ja";
        case STTranslateTargetKorean: return @"ko";
        case STTranslateTargetVietnamese: return @"vi";
        case STTranslateTargetFrench: return @"fr";
        case STTranslateTargetGerman: return @"de";
        case STTranslateTargetSpanish: return @"es";
        case STTranslateTargetRussian: return @"ru";
        case STTranslateTargetArabic: return @"ar";
        case STTranslateTargetPortuguese: return @"pt-BR";
        case STTranslateTargetItalian: return @"it";
        case STTranslateTargetIndonesian: return @"id";
        case STTranslateTargetDutch: return @"nl";
        case STTranslateTargetPolish: return @"pl";
        case STTranslateTargetTurkish: return @"tr";
        case STTranslateTargetUkrainian: return @"uk";
        case STTranslateTargetThai:
        default: return nil;
    }
}

// instance_id 进程内固定一个 UUID（扩展同款 chrome.storage
// 固定 ID；每请求轮换反而是更强指纹信号）。
static NSString *STDeepLInstanceId(void) {
    static NSString *instanceId = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instanceId = NSUUID.UUID.UUIDString.lowercaseString;
    });
    return instanceId;
}

static void STDeepLTranslateRaw(NSString *text,
                                STTranslateTarget effectiveTarget,
                                STTranslateCompletion completion) {
    NSString *target = STDeepLTargetCode(effectiveTarget);
    if (!target.length) {
        STTranslateFinish(completion, nil, @"DeepL 不支持当前目标语言");
        return;
    }
    NSDictionary *body = @{
        @"text": @[text],
        @"target_lang": target,
        @"usage_type": @"Translate",
        @"app_information": @{
            @"os": @"brex_macOS",
            @"os_version": @"brex_chrome_120.0.0.0",
            @"app_version": @"1.86.0",
            @"app_build": @"chrome_web_store",
            @"instance_id": STDeepLInstanceId(),
        },
    };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:body
                                                       options:0
                                                         error:nil];
    if (!jsonData.length) {
        STTranslateFinish(completion, nil, @"DeepL 请求构造失败");
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:
            @"https://oneshot-free.www.deepl.com/v1/translate"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"None" forHTTPHeaderField:@"Authorization"];
    [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                      @"AppleWebKit/537.36 (KHTML, like Gecko) "
                      @"Chrome/120.0.0.0 Safari/537.36"
        forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"chrome-extension://cofdbpoegempjloogbagkncekinflcnj"
        forHTTPHeaderField:@"Origin"];
    [request setValue:@"en-US,en;q=0.9" forHTTPHeaderField:@"Accept-Language"];
    request.HTTPBody = jsonData;
    STHTTPPerformTimeout(request, 6.0, ^(NSData *data, NSInteger status, NSString *errorMessage) {
        if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"DeepL 请求失败：%@", errorMessage]);
            return;
        }
        NSDictionary *root = STJSONParse(data);
        NSString *result = nil;
        if ([root isKindOfClass:NSDictionary.class]) {
            id translations = root[@"translations"];
            if ([translations isKindOfClass:NSArray.class] &&
                [(NSArray *)translations count] > 0 &&
                [((NSArray *)translations)[0] isKindOfClass:NSDictionary.class])
                result = STJSONStringValue(((NSArray *)translations)[0][@"text"]);
        }
        // 旧版封禁提示绝不当译文输出（服务端曾把 15 国语言
        // 「请更新」塞进译文字段返回 200）。
        if (result.length &&
            ([result containsString:@"older version of DeepL"] ||
             [result containsString:@"旧版本的 DeepL"] ||
             [result containsString:@"update to the latest version"]))
            result = nil;
        if (result.length) {
            STTranslateFinish(completion, result, nil);
        } else if (status == 429) {
            STTranslateFinish(completion, nil, @"DeepL 免费接口限流（429）");
        } else {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"DeepL 翻译失败（HTTP %ld）",
                 (long)status]);
        }
    });
}

// ---------- 系统翻译弹窗（选词菜单「翻译」sheet） ----------
// Apple Translate（弹窗）走系统自己的翻译弹窗：隐藏 UITextView 装原文、全选、触发
// 系统编辑菜单的 _translate: 动作（Telegram iOS 15 起同路、
// Chromium 编辑菜单里该动作 selector 亦为 _translate:），
// 弹窗由系统翻译 UI 服务呈现，身份/语言包/目标语言全归
// 系统，咱们只负责把选中的原文递过去。代价：弹窗不回传
// 译文，OCR 卡片回填译文/看原文切换在系统翻译下不成立，
// 译文只在弹窗里看/复制；全屏原位覆盖不走弹窗、自动换非
// 系统兜底链拿译文贴回（STTranslateTextInPlace）；目标语言
// 设置对弹窗不生效（弹窗记自己上次选的语言）。
// 表情符号会让系统翻译动作崩（Telegram 实证需过滤），递
// 过去前把 emoji 段换成空格，原文在卡片里仍完整保留。
static NSString *STSystemPopupSanitizedText(NSString *text) {
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length];
    NSUInteger i = 0;
    while (i < text.length) {
        unichar c = [text characterAtIndex:i];
        uint32_t scalar = c;
        NSUInteger width = 1;
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < text.length) {
            unichar lo = [text characterAtIndex:i + 1];
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
                scalar = 0x10000 + ((uint32_t)(c - 0xD800) << 10) +
                         (uint32_t)(lo - 0xDC00);
                width = 2;
            }
        }
        BOOL emoji = (scalar >= 0x1F000 && scalar <= 0x1FAFF) ||
                     (scalar >= 0x2600 && scalar <= 0x27BF) ||
                     scalar == 0xFE0F || scalar == 0x200D ||
                     scalar == 0x20E3;
        [out appendString:emoji ? @" "
            : [text substringWithRange:NSMakeRange(i, width)]];
        i += width;
    }
    return [out stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// 弹窗挂靠视图：调用方给的视图在窗口层级里就用它（OCR
// 卡片/全局窗根视图），否则找当前进程前台 key window 的
// top VC 视图（设置页走这条）。
static UIView *STSystemPopupHostView(UIView *sourceView) {
    if (sourceView.window) return sourceView;
    UIWindow *window = nil;
    UIWindow *fallback = nil;
    for (UIScene *scene in
         UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen != UIScreen.mainScreen) continue;
        for (UIWindow *candidate in windowScene.windows) {
            if (!fallback && candidate.rootViewController)
                fallback = candidate;
            if (candidate.isKeyWindow &&
                windowScene.activationState ==
                    UISceneActivationStateForegroundActive)
                window = candidate;
        }
    }
    if (!window) window = fallback;
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController)
        top = top.presentedViewController;
    return top.view;
}

// 隐藏文本框保活到弹窗呈现完再撤：系统动作可能异步读选区
// 原文，触发完立刻 remove 有读空风险；留 3 秒足够呈现，
// 期间 1x1 透明不可交互，用户看不见也点不到。
static UITextView *gSTSystemPopupTextView = nil;
static NSUInteger gSTSystemPopupToken = 0;

BOOL STPresentSystemTranslationPopup(NSString *text, UIView *sourceView) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STPresentSystemTranslationPopup(text, sourceView);
        });
        return YES; // 已排队到主线程，成败看日志/弹窗本身
    }
    NSString *clean = STSystemPopupSanitizedText(text ?: @"");
    UIView *host = STSystemPopupHostView(sourceView);
    SEL translateAction = NSSelectorFromString(@"_translate:");
    if (!clean.length || !host) {
        STDiagLog([NSString stringWithFormat:
            @"system translate popup unavailable len=%lu host=%d",
            (unsigned long)clean.length, host != nil]);
        return NO;
    }
    // 上一个隐藏文本框还没撤（连点）：先撤旧的再上新的，
    // 免两个选区抢系统动作。
    [gSTSystemPopupTextView removeFromSuperview];
    gSTSystemPopupTextView = nil;
    // 选区整页 OCR 原文可达数千字、多语种混排，_translate:
    // 对超长选区会抛异常（宿主进程触发即 return NO、ack
    // 不回，SB 等满超时才报打开失败，2026-12-31 备忘录整页
    // 选区视频）。触发抛异常时按 2000/800 字截断重试（截到
    // 换行处不断句），短文本只试一次、行为不变。
    NSUInteger limits[] = {clean.length, 2000, 800};
    for (int attempt = 0; attempt < 3; attempt++) {
        NSUInteger limit = limits[attempt];
        if (attempt > 0 && clean.length <= limit) break;
        NSString *chunk = clean;
        if (clean.length > limit) {
            chunk = [clean substringToIndex:limit];
            NSRange nl = [chunk rangeOfString:@"\n"
                                      options:NSBackwardsSearch];
            if (nl.location != NSNotFound && nl.location > limit / 2)
                chunk = [chunk substringToIndex:nl.location];
        }
        UITextView *textView = [[UITextView alloc] initWithFrame:
            CGRectMake(CGRectGetMidX(host.bounds),
                       CGRectGetMidY(host.bounds), 1, 1)];
        textView.text = chunk;
        textView.editable = NO;
        textView.selectable = YES;
        textView.scrollEnabled = NO;
        textView.dataDetectorTypes = UIDataDetectorTypeNone;
        textView.backgroundColor = UIColor.clearColor;
        textView.textColor = UIColor.clearColor;
        textView.tintColor = UIColor.clearColor;
        textView.userInteractionEnabled = NO;
        textView.accessibilityElementsHidden = YES;
        if (![textView respondsToSelector:translateAction]) {
            STDiagLog(@"system translate popup no _translate: action");
            return NO;
        }
        [host addSubview:textView];
        [host layoutIfNeeded];
        // 系统翻译动作认第一响应者与 key window：选区翻译在
        // SpringBoard 全局窗触发时，框选退出后窗口已交还 key、
        // 隐藏文本框也不是第一响应者，_translate: 会被系统静默
        // 吞掉（OCR 卡片/设置页在宿主 key window 里才弹得出）。
        // 触发前先把挂靠窗口设为 key 并让文本框成为第一响应者
        // 再全选；不可编辑时若成不了第一响应者，临时开 editable
        // 并给空 inputView 保底（不弹键盘，文字/选区仍全透明）。
        if (host.window && !host.window.isKeyWindow)
            [host.window makeKeyAndVisible];
        BOOL firstResponder = [textView becomeFirstResponder];
        if (!firstResponder) {
            textView.inputView =
                [[UIView alloc] initWithFrame:CGRectZero];
            textView.editable = YES;
            firstResponder = [textView becomeFirstResponder];
        }
        [textView selectAll:nil];
        textView.selectedRange = NSMakeRange(0, chunk.length);
        if (textView.selectedRange.length == 0 && chunk.length) {
            // 选区没落上（宿主已有编辑第一响应者抢占等）：
            // 开 editable 再抢一次第一响应者并重选，空选区
            // 触发 _translate: 只会被系统吞掉。
            textView.inputView =
                [[UIView alloc] initWithFrame:CGRectZero];
            textView.editable = YES;
            firstResponder = [textView becomeFirstResponder];
            [textView selectAll:nil];
            textView.selectedRange = NSMakeRange(0, chunk.length);
        }
        BOOL canPerform = [textView canPerformAction:translateAction
                                           withSender:nil];
        STDiagLog([NSString stringWithFormat:
            @"system translate popup trigger len=%lu attempt=%d "
            @"can=%d fr=%d sel=%lu key=%d process=%@",
            (unsigned long)chunk.length, attempt, canPerform,
            firstResponder,
            (unsigned long)textView.selectedRange.length,
            host.window.isKeyWindow,
            NSProcessInfo.processInfo.processName ?: @"?"]);
        // canPerformAction 在选区语言不受支持时可能为 NO，但
        // 动作本身仍可能弹语言选择；照常触发，成败以弹窗为准，
        // 不在这里替系统判死刑。触发异常则截断重试（见上）。
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(textView,
                                                  translateAction, nil);
        } @catch (NSException *exception) {
            [textView removeFromSuperview];
            STDiagLog([NSString stringWithFormat:
                @"system translate popup exception %@ len=%lu",
                exception.name ?: @"?",
                (unsigned long)chunk.length]);
            continue;
        }
        gSTSystemPopupTextView = textView;
        NSUInteger token = ++gSTSystemPopupToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gSTSystemPopupToken != token) return;
            [gSTSystemPopupTextView resignFirstResponder];
            [gSTSystemPopupTextView removeFromSuperview];
            gSTSystemPopupTextView = nil;
        });
        return YES;
    }
    return NO;
}

// Apple Translate（原生）只走 stocrtool 守护进程，不再在宿主
// 进程内直连 _LTTranslator：注入代码跑在 Preferences/
// SpringBoard/宿主 App 里，audit token 是宿主的，拿不到守护
// 签名 entitlements（application-identifier=
// com.netskao.screenshottools.ocrd + com.apple.private.
// translation + translationd mach-lookup exception），进程内
// 一路只会以错误身份被 translationd 拒（真机 code=11）并与
// 守护竞速抢结果。对照 Clippa：clippad 以自身签名身份在守护
// 内调 _LTTranslator，宿主侧只发请求等译文回填。
static NSString *STAppleTargetLocaleId(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetEnglish: return @"en-US";
        case STTranslateTargetJapanese: return @"ja-JP";
        case STTranslateTargetKorean: return @"ko-KR";
        case STTranslateTargetZhHant: return @"zh-TW";
        case STTranslateTargetZhHans: return @"zh-CN";
        case STTranslateTargetVietnamese: return @"vi-VN";
        case STTranslateTargetFrench: return @"fr-FR";
        case STTranslateTargetGerman: return @"de-DE";
        case STTranslateTargetSpanish: return @"es-ES";
        case STTranslateTargetRussian: return @"ru-RU";
        case STTranslateTargetThai: return @"th-TH";
        case STTranslateTargetArabic: return @"ar-SA";
        case STTranslateTargetPortuguese: return @"pt-BR";
        case STTranslateTargetItalian: return @"it-IT";
        case STTranslateTargetIndonesian: return @"id-ID";
        case STTranslateTargetDutch: return @"nl-NL";
        case STTranslateTargetPolish: return @"pl-PL";
        case STTranslateTargetTurkish: return @"tr-TR";
        case STTranslateTargetUkrainian: return @"uk-UA";
default: return @"zh-CN";
    }
}

// 原生单路守护：请求发 stocrtool，译文回填 completion（主线程）。
// 等待预算与守护内 locale 组合轮试对齐：守护首组等 4 秒、其后
// 1.5 秒/组、总预算约 9 秒（最坏约 10.5 秒才回），客户端等
// 14 秒，不再出现守护还没回客户端先超时清理的
// 竞态（旧双路竞速客户端只等守护 11 秒）。失败原因原样交兜底
// 链换下一条并提示，不静默掩盖。
static void STAppleNativeTranslate(NSString *text,
                                   STTranslateTarget target,
                                   STTranslateCompletion completion) {
    dispatch_async(STLocalQueue(), ^{
        __block NSString *result = nil;
        __block NSString *err = nil;
        STLocalRunSingleFlight(@"translate", &err, ^{
            NSData *payload =
                [text dataUsingEncoding:NSUTF8StringEncoding];
            NSString *raw = STDaemonRequestSync(@"translate",
                STAppleTargetLocaleId(target), payload, @"txt", 14.0, &err);
            result = [raw stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (raw && !result.length && !err)
                err = @"未返回译文";
        });
        STDiagLog([NSString stringWithFormat:
            @"apple native %@ daemon=%@",
            result.length ? @"ok" : @"fail",
            result.length ? @"ok" : (err ?: @"未返回译文")]);
        if (result.length) {
            STTranslateFinish(completion, result, nil);
        } else {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:
                    @"Apple Translate（原生）失败：守护 %@",
                    err ?: @"未返回译文"]);
        }
    });
}

// 非系统翻译兜底链：选的那家失败（DeepL/Google 域名国内
// 不通或限流、百度/有道密钥或余额问题）自动换下一家，译文
// 照样出，失败原因随译文一起报（「xxx，已用 DeepL」），
// 不静默掩盖。顺序：选的服务 → DeepL → 有道翻译（免API，
// 网页版接口）→ Google →
// 百度（填了密钥才试）→ 有道（填了密钥才试）。系统翻译不在链内、也不走链：用户
// 选系统翻译就是要看系统本身行不行，失败直接报错（见上）。
// 全屏原位翻译例外：弹窗不回传译文贴不回去，夕熙定自动换
// 能译服务进本链（DeepL 为主），
// 失败原因照常随
// 译文/错误报出，不静默掩盖。
// 刚失败过的服务 120 秒内直接跳过（还有别的候选时）：全屏
// 逐行/逐段补译不再每段都先干等不通的服务超时——旧逻辑只
// 缓存「主服务失败+兜底成功」，全挂时每段重复整条链超时，
// 全屏几十段等于永远翻不完。全部候选都刚失败过则照常全试
// （手动重试不被缓存挡死）。
static NSMutableDictionary<NSNumber *, NSDate *> *
    gSTTranslateServiceFailedAt = nil;

static NSString *STTranslateServiceName(STTranslateService service) {
    switch ((NSInteger)service) {
        case STTranslateServiceGoogle: return @"Google";
        case STTranslateServiceYoudao: return @"有道翻译";
        case STTranslateServiceBaidu: return @"百度翻译";
        case STTranslateServiceDeepL: return @"DeepL";
        case STTranslateServiceYoudaoFree: return @"有道翻译（免API）";
        case STTranslateServiceAppleNative: return @"Apple Translate（原生）";
        default: return @"翻译服务";
    }
}

static BOOL STTranslateServiceUsable(STTranslateService service) {
    switch ((NSInteger)service) {
        case STTranslateServiceGoogle:
        case STTranslateServiceDeepL:
        case STTranslateServiceYoudaoFree: // 有道网页版
        case STTranslateServiceAppleNative: // 原生直连，无需密钥
            return YES; // 免 API 无需密钥
        case STTranslateServiceBaidu:
            return STPrefString(ST_TRANSLATE_BAIDU_APP_ID_KEY).length &&
                   STPrefString(ST_TRANSLATE_BAIDU_SECRET_KEY).length;
        case STTranslateServiceYoudao:
            return STPrefString(ST_TRANSLATE_YOUDAO_APP_KEY).length &&
                   STPrefString(ST_TRANSLATE_YOUDAO_APP_SECRET_KEY).length;
        default:
            return NO;
    }
}

static void STTranslateRaw(STTranslateService service, NSString *text,
                           STTranslateTarget target,
                           STTranslateCompletion completion) {
    switch ((NSInteger)service) {
        case STTranslateServiceGoogle: STGoogleTranslateRaw(text, target, completion); break;
        case STTranslateServiceYoudao: STYoudaoTranslateRaw(text, target, completion); break;
        case STTranslateServiceBaidu: STBaiduTranslateRaw(text, target, completion); break;
        case STTranslateServiceDeepL: STDeepLTranslateRaw(text, target, completion); break;
        case STTranslateServiceYoudaoFree: STYoudaoFreeTranslateRaw(text, target, completion); break;
        case STTranslateServiceAppleNative: STAppleNativeTranslate(text, target, completion); break;
        default:
            STTranslateFinish(completion, nil, @"翻译服务未开启，请在设置→翻译服务开启");
            break;
    }
}

// 服务把原文原样当译文回（原生守护源=目标误判、网络服务
// 源语言误判时都会）：目标简/繁中而原文是英文句子、或目标
// 英文而原文含汉字，回原文不算成功，交兜底链换下一家，
// 全回原文则报失败原因，不再把英文原文当译文上卡片。
// 专有名词/版本号/包名这类本就可能原样保留的不拦：目标
// 中文时要求原文含小写起头的普通词（version、software），
// Minis Root / OpenMinis / com.xxx 不触发整条链空转。
static BOOL STTranslateResultIsUntranslatedOriginal(
        NSString *text, NSString *translated,
        STTranslateTarget target) {
    NSString *src = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *dst = [translated stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!src.length || ![src isEqualToString:dst]) return NO;
    NSUInteger cjkCount = 0, latinCount = 0;
    for (NSUInteger i = 0; i < src.length; i++) {
        unichar c = [src characterAtIndex:i];
        if ((c >= 0x3400 && c <= 0x4DBF) ||
            (c >= 0x4E00 && c <= 0x9FFF) ||
            (c >= 0xF900 && c <= 0xFAFF)) cjkCount++;
        else if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                 (c >= 0x00C0 && c <= 0x024F && c != 0x00D7 &&
                  c != 0x00F7)) latinCount++;
    }
    if (target == STTranslateTargetEnglish) return cjkCount > 0;
    if (target != STTranslateTargetZhHans &&
        target != STTranslateTargetZhHant) return NO;
    // 中英混排整页带标记请求时，服务把源语言误认成中文、
    // 目标又是中文，就会把整页原文原样回（Sileo 页英文占
    // 多数、夹「获取/付费」中文按钮实证，旧口径只要含一个
    // 汉字就放行，英文全没译还报「已是目标语言」）。只有
    // 中文确实占优（汉字加权盖过拉丁字母）回原文才算已是
    // 中文；英文占优的混排回原文按未翻译走兜底链。
    if (cjkCount * 3 >= latinCount) return NO;
    // 包名/网址/邮箱（无空格带点或 @）本就原样保留，不拦。
    if ([src rangeOfCharacterFromSet:
            NSCharacterSet.whitespaceCharacterSet].location ==
            NSNotFound &&
        ([src containsString:@"."] || [src containsString:@"@"]))
        return NO;
    // 英文普通词：小写字母起头、长度>=3 的词；或三个以上
    // 长度>=3 的词组成的标题/句子（Hot Right Now 这类全
    // 首字母大写的界面标题也该译，单个专名不拦）。
    NSUInteger wordLen = 0, wordCount = 0;
    BOOL wordLowerStart = NO;
    for (NSUInteger i = 0; i <= src.length; i++) {
        unichar c = i < src.length ? [src characterAtIndex:i] : 0;
        BOOL letter = (c >= 'a' && c <= 'z') ||
                      (c >= 'A' && c <= 'Z');
        if (letter) {
            if (!wordLen) wordLowerStart = (c >= 'a' && c <= 'z');
            wordLen++;
        } else {
            if (wordLen >= 3) {
                if (wordLowerStart) return YES;
                wordCount++;
            }
            wordLen = 0;
            wordLowerStart = NO;
        }
    }
    return wordCount >= 3;
}

// pin（全屏整页翻译传，非空）：整页钉住同一家服务。首块
// 实际成功的是哪家就记进 pin[@"service"]，后续块优先用它，
// 不让兜底链逐块换服务——同一词在不同块被不同服务译成
// 不同说法（获取→Get/Obtain/Fetch）就是这么来的。钉住的
// 服务中途失败仍走兜底链，成功后改钉新服务。卡片/选区/
// 测试传 nil，行为不变。
static void STTranslateNonSystem(NSString *text,
                                 STTranslateService primary,
                                 STTranslateTarget target,
                                 BOOL bypassFailureCache,
                                 NSMutableDictionary *pin,
                                 BOOL strictPrimary,
                                 STTranslateCompletion completion) {
    if (!gSTTranslateServiceFailedAt)
        gSTTranslateServiceFailedAt = [NSMutableDictionary dictionary];
    STTranslateService pinned = pin[@"service"]
        ? (STTranslateService)[pin[@"service"] integerValue]
        : STTranslateServiceOff;
    // 钉住的服务排第一（它就是本页实际在用的服务），其余
    // 顺序与旧兜底链一致。
    NSMutableArray<NSNumber *> *candidates = [NSMutableArray array];
    if (pinned != STTranslateServiceOff) [candidates addObject:@(pinned)];
    [candidates addObjectsFromArray:@[
        @(primary), @(STTranslateServiceDeepL),
        @(STTranslateServiceYoudaoFree), @(STTranslateServiceGoogle),
        @(STTranslateServiceBaidu), @(STTranslateServiceYoudao)]];
    NSMutableArray<NSNumber *> *usable = [NSMutableArray array];
    for (NSNumber *candidate in candidates) {
        STTranslateService service = (STTranslateService)candidate.integerValue;
        if ([usable containsObject:candidate]) continue;
        // 主服务没填密钥也先试（失败原因要报「未填密钥」）；
        // 兜底的百度/有道没填密钥直接跳过，不浪费往返。
        // 钉住的服务刚成功过，不按可用性跳过。
        if (service != primary && service != pinned &&
            !STTranslateServiceUsable(service)) continue;
        [usable addObject:candidate];
    }
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    for (NSNumber *candidate in usable) {
        // 翻译测试入口不吃失败缓存：每次真试所选服务（原生
        // 失败第一次报、之后 120 秒被跳过且兜底成功不再报
        // 原因，主人以为不报错了）；普通翻译保留缓存。
        // 全屏翻译（strictPrimary，夕熙定）：用哪个翻译服务
        // 就先真试哪个，所选服务与本页已钉住的服务不吃失败
        // 缓存跳过——翻不出来才走回退，且回退原因照常提示，
        // 不许因 120 秒缓存静默换家。
        BOOL strictExempt = strictPrimary &&
            (candidate.integerValue == (NSInteger)primary ||
             candidate.integerValue == (NSInteger)pinned);
        if (!bypassFailureCache && !strictExempt) {
            NSDate *failedAt = gSTTranslateServiceFailedAt[candidate];
            if (failedAt && -failedAt.timeIntervalSinceNow < 120) continue;
        }
        [order addObject:candidate];
    }
    // 钉住的服务就是本页主服务：它成功不报「已用某服务」，
    // 它被失败缓存跳过时兜底成功也不重复报原因。
    STTranslateService effectivePrimary =
        pinned != STTranslateServiceOff ? pinned : primary;
    BOOL primarySkipped = ![order containsObject:@(effectivePrimary)];
    if (!order.count) { // 全刚失败过：手动重试照常全试
        order = usable;
        primarySkipped = NO;
    }
    __block NSUInteger idx = 0;
    __block NSString *firstReason = nil;
    __block void (^next)(void) = nil;
    void (^step)(void) = ^{
        // next 是 step 唯一强引用，执行中置 nil 会自毁 block，
        // 之后读 __block 捕获即空指针崩（#355 真机 .ips）。
        __attribute__((objc_precise_lifetime)) void (^keepAlive)(void) = next;
        (void)keepAlive;
        if (idx >= order.count) {
            NSString *reason = firstReason.length ? firstReason : @"翻译失败";
            STTranslateFinish(completion, nil, reason);
            next = nil;
            return;
        }
        STTranslateService service =
            (STTranslateService)order[idx++].integerValue;
        STTranslateRaw(service, text, target,
            ^(NSString *translated, NSString *errorMessage) {
            STDiagLog([NSString stringWithFormat:
                @"translate %@ target=%ld len=%lu %@",
                STTranslateServiceName(service),
                (long)target, (unsigned long)text.length,
                translated.length ? @"ok"
                    : (errorMessage ?: @"fail")]);
            if (translated.length &&
                STTranslateResultIsUntranslatedOriginal(
                    text, translated, target)) {
                // 回原文冒充成功：按失败走兜底链（下方统一
                // 记失败缓存与原因），不把原文当译文交付。
                STDiagLog([NSString stringWithFormat:
                    @"translate %@ returned original, fallback",
                    STTranslateServiceName(service)]);
                translated = nil;
                errorMessage = [NSString stringWithFormat:
                    @"%@返回原文未翻译",
                    STTranslateServiceName(service)];
            }
            if (translated.length) {
                [gSTTranslateServiceFailedAt
                    removeObjectForKey:@(service)];
                if (pin) pin[@"service"] = @(service);
                if (service == effectivePrimary || primarySkipped) {
                    // 主服务成功照常；主服务刚失败被跳过、兜底
                    // 成功时不重复报原因（首次失败那次已报过），
                    // 免全屏逐行每行都弹一遍。
                    STTranslateFinish(completion, translated, nil);
                } else {
                    STTranslateFinish(completion, translated,
                        [NSString stringWithFormat:@"%@，已用 %@",
                            firstReason.length ? firstReason
                                : @"所选翻译服务失败",
                            STTranslateServiceName(service)]);
                }
                next = nil;
                return;
            }
            // 测试入口也不写失败缓存，免得测一次把普通翻译
            // 的主服务挡 120 秒、连测又被自己挡住。
            if (!bypassFailureCache)
                gSTTranslateServiceFailedAt[@(service)] = NSDate.date;
            NSString *reason = errorMessage.length ? errorMessage
                : [NSString stringWithFormat:@"%@未返回译文",
                   STTranslateServiceName(service)];
            if (!firstReason.length) {
                firstReason = reason;
            } else if (idx >= order.count) {
                firstReason = [NSString stringWithFormat:
                    @"%@；兜底也失败（%@）", firstReason, reason];
            }
            if (next) next();
        });
    };
    next = step;
    step();
}

// 单段超长先切块：DeepL 免接口单次上限 1500 字（超了回
// 400）、Google 走 GET 网址太长也挂，全屏整段合并请求正好
// 撞上——单独几个词能翻、全屏翻不出就是它。按句末标点/空格
// 切到约 900 字一块串行翻再拼回，块失败留该块原文，全失败
// 才报失败。
static void STTranslateTextSingle(NSString *text,
                                  BOOL forceNonSystem,
                                  BOOL bypassFailureCache,
                                  STTranslateTarget target,
                                  NSMutableDictionary *pin,
                                  BOOL strictPrimary,
                                  STTranslateCompletion completion);
static void STTranslateTextChunked(NSString *text,
                                   BOOL forceNonSystem,
                                   BOOL bypassFailureCache,
                                   STTranslateTarget target,
                                   NSMutableDictionary *pin,
                                   BOOL strictPrimary,
                                   STTranslateCompletion completion) {
    if (text.length <= 1200) {
        STTranslateTextSingle(text, forceNonSystem,
                              bypassFailureCache, target, pin,
                              strictPrimary, completion);
        return;
    }
    NSMutableArray<NSString *> *pieces = [NSMutableArray array];
    NSUInteger pos = 0;
    while (pos < text.length) {
        NSUInteger remain = text.length - pos;
        if (remain <= 900) {
            [pieces addObject:[text substringFromIndex:pos]];
            break;
        }
        NSUInteger cut = pos + 900;
        // 在 600..900 区间找最后一个句末/空格断点，找不到硬切。
        NSCharacterSet *breaks = [NSCharacterSet
            characterSetWithCharactersInString:@"。！？；.!?; \n"];
        NSUInteger found = NSNotFound;
        for (NSUInteger i = cut; i > pos + 600; i--) {
            if ([breaks characterIsMember:[text characterAtIndex:i - 1]]) {
                found = i;
                break;
            }
        }
        if (found != NSNotFound) cut = found;
        [pieces addObject:[text substringWithRange:
            NSMakeRange(pos, cut - pos)]];
        pos = cut;
    }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    __block NSUInteger idx = 0;
    __block NSUInteger succeeded = 0;
    __block NSString *firstError = nil;
    __block void (^next)(void) = nil;
    void (^step)(void) = ^{
        __attribute__((objc_precise_lifetime)) void (^keepAlive)(void) = next;
        (void)keepAlive;
        if (idx >= pieces.count) {
            if (!succeeded) {
                STTranslateFinish(completion, nil,
                    firstError.length ? firstError : @"翻译失败");
            } else {
                NSString *joiner =
                    (target == STTranslateTargetZhHans ||
                     target == STTranslateTargetZhHant ||
                     target == STTranslateTargetJapanese ||
                     target == STTranslateTargetThai) ? @"" : @" ";
                STTranslateFinish(completion,
                    [out componentsJoinedByString:joiner], firstError);
            }
            next = nil;
            return;
        }
        NSString *piece = pieces[idx++];
        STTranslateTextSingle(piece, forceNonSystem,
                              bypassFailureCache, target, pin,
                              strictPrimary,
            ^(NSString *one, NSString *oneError) {
            if (one.length) {
                [out addObject:[one stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet]];
                succeeded++;
            } else {
                [out addObject:piece];
            }
            if (!firstError.length && oneError.length)
                firstError = oneError;
            if (next) next();
        });
    };
    next = step;
    step();
}

static void STTranslateTextSingle(NSString *text,
                                  BOOL forceNonSystem,
                                  BOOL bypassFailureCache,
                                  STTranslateTarget target,
                                  NSMutableDictionary *pin,
                                  BOOL strictPrimary,
                                  STTranslateCompletion completion) {
    STTranslateService service = STTranslateServiceValue();
    if (service == STTranslateServiceSystem) {
        if (!forceNonSystem) {
            // 系统翻译走系统弹窗、不回传译文（见
            // STPresentSystemTranslationPopup），各入口已直接
            // 弹弹窗、不经这里。走到这里说明入口漏接：立即
            // 明说，不再干等直连 code=11，也不回退掩盖。
            STDiagLog(@"system translate via completion path (unwired entry)");
            STTranslateFinish(completion, nil,
                @"Apple Translate（弹窗）请从翻译入口打开");
            return;
        }
        // 全屏原位翻译（forceNonSystem）：选弹窗时弹窗不回
        // 传译文、贴不回原文位置，夕熙定改走 Apple Translate
        // （原生）回填；原生超时/失败进兜底链换下一条
        // （DeepL→有道免API→Google→百度/有道密钥）并
        // 提示原因。只影响本次全屏，不改设置里的选择。
        service = STTranslateServiceAppleNative;
    }
    if (service == STTranslateServiceOff ||
        service == STTranslateServiceTencent) // 已删占位，防旧偏好
        service = STTranslateServiceGoogle;
    STTranslateNonSystem(text, service, target, bypassFailureCache, pin,
                         strictPrimary, completion);
}

// 全屏整页翻译（夕熙 2026-12-31 定版）：整页判定语言、
// 整页带上下文一次请求、再按段贴回，同一词译法一致。
// 旧逻辑逐段/逐块孤立翻译：块在中英边界被切碎、译文行
// 数对不上就逐行重译、兜底链逐块换服务，同一界面「获取」
// 能译出 Get/Obtain/Fetch 三种。新口径：
// 1. 整页判定（自动中英，夕熙是中国人、界面英文要变
//    中文）：只要页里有非中文段，就只把非中文段按阅读序
//    拼成一整块译简中，中文段原样保留不送译——中英混排
//    整页一个请求时服务会把源语言误认成中文、目标又是
//    中文，整页原样返回报「已是目标语言」（Sileo 页实
//    证）；中文段也不再反译成英文。整页纯中文才译英文，
//    纯非中文译简中。固定目标语言整页一目标。
// 2. 段序号标记：每段前加 [n]，整页一次请求（超 1200
//    字才按段边界切块，标记号连续），译文按标记拆回各
//    段——服务把短行合并/拆行也不错位，不再因行数对不
//    上退化成逐行孤立重译；标记丢失的段才逐段补译。
// 3. 同一段文字整页只译一次，重复段复用同一译文；整页
//    钉住同一家服务（见 STTranslateNonSystem 的 pin）。
// 入参 lines 为整页全部段（含已是目标语言/数字段，作上
// 下文），出参与 lines 等行数，调用方只贴需译的段。
static NSString *STFlattenTranslatedLine(NSString *text) {
    NSString *flat = [[text
        stringByReplacingOccurrencesOfString:@"\r\n" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    flat = [flat stringByReplacingOccurrencesOfString:@"\r"
                                           withString:@" "];
    return [flat stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceCharacterSet];
}

// 按 [n] 标记拆译文：标记号 -> 该段译文（压成一行）。
// 同号重复出现只认首个，后出现的同号多半是正文里的
// 字面 [n]。标记被服务吃掉的段不在表里，调用方补译。
static NSDictionary<NSNumber *, NSString *> *
STParseMarkedTranslation(NSString *result) {
    NSMutableDictionary<NSNumber *, NSString *> *map =
        [NSMutableDictionary dictionary];
    if (!result.length) return map;
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"\\[(\\d{1,4})\\]"
                             options:0 error:nil];
    NSArray<NSTextCheckingResult *> *matches = [re
        matchesInString:result options:0
                  range:NSMakeRange(0, result.length)];
    for (NSUInteger i = 0; i < matches.count; i++) {
        NSTextCheckingResult *match = matches[i];
        NSNumber *num = @([[result substringWithRange:
            [match rangeAtIndex:1]] integerValue]);
        if (map[num]) continue;
        NSUInteger start = NSMaxRange(match.range);
        NSUInteger end = i + 1 < matches.count
            ? matches[i + 1].range.location : result.length;
        NSString *piece = STFlattenTranslatedLine([result
            substringWithRange:NSMakeRange(start, end - start)]);
        if (piece.length) map[num] = piece;
    }
    return map;
}

static void STTranslatePageInPlace(NSArray<NSString *> *lines,
                                   STTranslateTarget configured,
                                   BOOL forceNonSystem,
                                   BOOL bypassFailureCache,
                                   BOOL strictPrimary,
                                   STTranslateCompletion completion) {
    NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
    NSMutableArray<NSString *> *trimmed =
        [NSMutableArray arrayWithCapacity:lines.count];
    for (NSString *line in lines)
        [trimmed addObject:[line stringByTrimmingCharactersInSet:ws]];
    NSMutableArray<NSString *> *out = [lines mutableCopy];
    NSMutableSet<NSNumber *> *succeededRows = [NSMutableSet set];
    NSMutableDictionary *pin = [NSMutableDictionary dictionary];
    __block NSUInteger succeeded = 0;
    __block NSString *firstError = nil;
    void (^noteError)(NSString *) = ^(NSString *error) {
        if (!firstError.length && error.length) firstError = error;
    };

    // ---- 整页判定语言并分组 ----
    // 每组：@{target, rows}，rows 为段下标（阅读序）。
    NSMutableArray<NSDictionary *> *groups = [NSMutableArray array];
    if (configured != STTranslateTargetAutoZhEn) {
        NSMutableArray<NSNumber *> *rows = [NSMutableArray array];
        for (NSUInteger i = 0; i < lines.count; i++)
            if (trimmed[i].length) [rows addObject:@(i)];
        [groups addObject:@{@"target": @(configured), @"rows": rows}];
    } else {
        NSMutableArray<NSNumber *> *zhRows = [NSMutableArray array];
        NSMutableArray<NSNumber *> *otherRows = [NSMutableArray array];
        for (NSUInteger i = 0; i < lines.count; i++) {
            if (!trimmed[i].length) continue;
            if (STTextIsChineseDominant(trimmed[i]))
                [zhRows addObject:@(i)];
            else
                [otherRows addObject:@(i)];
        }
        // 中英混排（夕熙定版）：英文译中文、中文原样保留。
        // 只送非中文段整块译简中，中文段不进请求——混在一
        // 个请求里服务按中文源语言判定、目标同为中文就整页
        // 原样返回；中文段反译英文也不是主人要的。非中文段
        // 之间仍是整块上下文+序号标记，同一词同译法不变。
        // 整页纯中文（无非中文段）才走中文译英文。
        if (otherRows.count) {
            [groups addObject:@{
                @"target": @(STTranslateTargetZhHans),
                @"rows": otherRows}];
        } else if (zhRows.count) {
            [groups addObject:@{
                @"target": @(STTranslateTargetEnglish),
                @"rows": zhRows}];
        }
        STDiagLog([NSString stringWithFormat:
            @"translate page auto zhRows=%lu otherRows=%lu target=%@",
            (unsigned long)zhRows.count,
            (unsigned long)otherRows.count,
            otherRows.count ? @"zh-Hans" : @"en"]);
    }

    // ---- 组内去重 + 按段边界切块成 job ----
    // job：@{target, rows(唯一段), nums(标记号，与 rows
    // 对位；单段超长 job nums 为空走无标记切句路)}。
    // dupOf：重复段下标 -> 唯一段下标，译完复制同一译文。
    NSMutableArray<NSDictionary *> *jobs = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *dupOf =
        [NSMutableDictionary dictionary];
    for (NSDictionary *group in groups) {
        NSMutableDictionary<NSString *, NSNumber *> *seen =
            [NSMutableDictionary dictionary];
        NSMutableArray<NSNumber *> *uniqueRows = [NSMutableArray array];
        for (NSNumber *row in group[@"rows"]) {
            NSNumber *first = seen[trimmed[row.unsignedIntegerValue]];
            if (first) {
                dupOf[row] = first;
            } else {
                seen[trimmed[row.unsignedIntegerValue]] = row;
                [uniqueRows addObject:row];
            }
        }
        STTranslateTarget target =
            (STTranslateTarget)[group[@"target"] integerValue];
        NSMutableArray<NSNumber *> *chunkRows = [NSMutableArray array];
        NSMutableArray<NSNumber *> *chunkNums = [NSMutableArray array];
        __block NSUInteger chunkLen = 0;
        NSUInteger marker = 0;
        void (^flushChunk)(void) = ^{
            if (!chunkRows.count) return;
            [jobs addObject:@{@"target": @(target),
                              @"rows": [chunkRows copy],
                              @"nums": [chunkNums copy]}];
            [chunkRows removeAllObjects];
            [chunkNums removeAllObjects];
            chunkLen = 0;
        };
        for (NSNumber *row in uniqueRows) {
            marker++;
            NSUInteger lineLen =
                trimmed[row.unsignedIntegerValue].length;
            if (lineLen > 1100) {
                // 单段超长：自成无标记 job 走切句路，不拖
                // 整页标记块撞服务单次上限。
                flushChunk();
                [jobs addObject:@{@"target": @(target),
                                  @"rows": @[row],
                                  @"nums": @[]}];
                continue;
            }
            // 标记 [n] 占约 6 字，一块封顶 1200（DeepL 免
            // 接口上限 1500、Google GET 长度都避开）。
            if (chunkRows.count && chunkLen + lineLen + 7 > 1200)
                flushChunk();
            [chunkRows addObject:row];
            [chunkNums addObject:@(marker)];
            chunkLen += lineLen + 7;
        }
        flushChunk();
    }
    STDiagLog([NSString stringWithFormat:
        @"translate page lines=%lu groups=%lu jobs=%lu dups=%lu",
        (unsigned long)lines.count, (unsigned long)groups.count,
        (unsigned long)jobs.count, (unsigned long)dupOf.count]);

    // 逐段补译（标记丢失/整块失败时才走）：目标用整页判
    // 定的组目标，不逐段翻转；服务仍钉整页那家。
    void (^translateRows)(NSArray<NSNumber *> *, STTranslateTarget,
                          void (^)(void)) =
    ^(NSArray<NSNumber *> *rows, STTranslateTarget target,
      void (^done)(void)) {
        __block NSUInteger rowIdx = 0;
        __block void (^nextRow)(void) = nil;
        void (^rowStep)(void) = ^{
            __attribute__((objc_precise_lifetime))
                void (^keepAlive)(void) = nextRow;
            (void)keepAlive;
            if (rowIdx >= rows.count) {
                nextRow = nil;
                done();
                return;
            }
            NSUInteger cur = rows[rowIdx++].unsignedIntegerValue;
            STTranslateTextChunked(trimmed[cur], forceNonSystem,
                                   bypassFailureCache, target, pin,
                                   strictPrimary,
                ^(NSString *one, NSString *oneError) {
                if (one.length) {
                    out[cur] = STFlattenTranslatedLine(one);
                    [succeededRows addObject:@(cur)];
                    succeeded++;
                }
                noteError(oneError);
                if (nextRow) nextRow();
            });
        };
        nextRow = rowStep;
        rowStep();
    };

    __block NSUInteger jobIdx = 0;
    __block void (^nextJob)(void) = nil;
    void (^jobStep)(void) = ^{
        __attribute__((objc_precise_lifetime))
            void (^keepAlive)(void) = nextJob;
        (void)keepAlive;
        if (jobIdx >= jobs.count) {
            // 重复段复用唯一段译文：同一段文字整页同译法。
            for (NSNumber *dup in dupOf) {
                NSNumber *first = dupOf[dup];
                if ([succeededRows containsObject:first])
                    out[dup.unsignedIntegerValue] =
                        out[first.unsignedIntegerValue];
            }
            STDiagLog([NSString stringWithFormat:
                @"translate page done ok=%lu service=%@",
                (unsigned long)succeeded,
                pin[@"service"] ? STTranslateServiceName(
                    (STTranslateService)[pin[@"service"] integerValue])
                    : @"none"]);
            if (!succeeded) {
                STTranslateFinish(completion, nil,
                    firstError.length ? firstError : @"翻译失败");
            } else {
                STTranslateFinish(completion,
                    [out componentsJoinedByString:@"\n"], firstError);
            }
            nextJob = nil;
            return;
        }
        NSDictionary *job = jobs[jobIdx++];
        STTranslateTarget target =
            (STTranslateTarget)[job[@"target"] integerValue];
        NSArray<NSNumber *> *rows = job[@"rows"];
        NSArray<NSNumber *> *nums = job[@"nums"];
        void (^advance)(void) = ^{ if (nextJob) nextJob(); };
        if (!nums.count) { // 单段超长无标记 job
            translateRows(rows, target, advance);
            return;
        }
        NSMutableArray<NSString *> *marked =
            [NSMutableArray arrayWithCapacity:rows.count];
        for (NSUInteger i = 0; i < rows.count; i++)
            [marked addObject:[NSString stringWithFormat:@"[%@] %@",
                nums[i], trimmed[rows[i].unsignedIntegerValue]]];
        STTranslateTextSingle(
            [marked componentsJoinedByString:@"\n"],
            forceNonSystem, bypassFailureCache, target, pin,
            strictPrimary,
            ^(NSString *result, NSString *errorMessage) {
            noteError(errorMessage);
            NSDictionary<NSNumber *, NSString *> *byMarker =
                STParseMarkedTranslation(result);
            NSMutableArray<NSNumber *> *missing =
                [NSMutableArray array];
            for (NSUInteger i = 0; i < rows.count; i++) {
                NSString *piece = byMarker[nums[i]];
                NSUInteger cur = rows[i].unsignedIntegerValue;
                if (piece.length) {
                    out[cur] = piece;
                    [succeededRows addObject:@(cur)];
                    succeeded++;
                } else {
                    [missing addObject:@(cur)];
                }
            }
            if (!missing.count) {
                advance();
                return;
            }
            if (missing.count == rows.count && result.length) {
                // 标记全被吃掉但行数对得上：按行对位贴回
                // （剥掉行首残留标记），不逐行孤立重译。
                NSString *body = result;
                while ([body hasSuffix:@"\n"])
                    body = [body substringToIndex:body.length - 1];
                NSArray<NSString *> *resultLines =
                    [body componentsSeparatedByString:@"\n"];
                if (resultLines.count == rows.count) {
                    NSRegularExpression *lead = [NSRegularExpression
                        regularExpressionWithPattern:
                            @"^\\s*\\[\\d{1,4}\\]\\s*"
                                             options:0 error:nil];
                    for (NSUInteger i = 0; i < rows.count; i++) {
                        NSString *line = [lead
                            stringByReplacingMatchesInString:resultLines[i]
                                                     options:0
                                                       range:NSMakeRange(0, resultLines[i].length)
                                                withTemplate:@""];
                        NSUInteger cur = rows[i].unsignedIntegerValue;
                        out[cur] = STFlattenTranslatedLine(line);
                        [succeededRows addObject:@(cur)];
                        succeeded++;
                    }
                    advance();
                    return;
                }
            }
            // 只补译标记丢失/整块失败的段，其余段已带整页
            // 上下文译好，不整块推倒逐行重来。
            STDiagLog([NSString stringWithFormat:
                @"translate page chunk missing=%lu/%lu, per-line fill",
                (unsigned long)missing.count,
                (unsigned long)rows.count]);
            translateRows(missing, target, advance);
        });
    };
    nextJob = jobStep;
    jobStep();
}

// 逐行对齐：原文几行，译文就几行，短行不合并。各家服务
// 整段翻译时会把英文短行列表并成一行，回行数与原文不一致
// 时改逐行串行翻译再按原行序拼回，空行原样保留；单行译文
// 若自带换行压成空格，保证一行对一行。
// 分块请求：一块约 1000 字（DeepL 免接口上限 1500、Google
// GET 网址长度都避开），全屏几十段不再一整段撞上限全挂；
// 块整翻失败也逐行重试（旧逻辑整段全失败直接报错，几十行
// 一行都翻不出），逐行单行失败留该行原文不挡其余，全失败
// 才报失败，失败原因随译文报出不静默。
// autoPerLine：YES=全屏原位翻译，走上方整页翻译（整页
// 判定语言、整页带上下文、标记拆回贴段）；NO=卡片/选区/
// 测试，整段文本解析一次自动中英，分块与逐行重试不中途
// 翻转。
static void STTranslateTextInternal(NSString *text,
                                    BOOL forceNonSystem,
                                    BOOL bypassFailureCache,
                                    BOOL autoPerLine,
                                    STTranslateCompletion completion) {
    if (!completion) return;
    if (!text.length) {
        STTranslateFinish(completion, nil, @"没有可翻译的文字");
        return;
    }
    NSString *normalized = [[text
        stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
        stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSArray<NSString *> *lines =
        [normalized componentsSeparatedByString:@"\n"];
    NSUInteger nonEmpty = 0;
    for (NSString *line in lines)
        if ([line stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceCharacterSet]].length)
            nonEmpty++;
    STTranslateTarget configured = STTranslateTargetValue();
    STTranslateTarget wholeTarget =
        STTranslateEffectiveTargetForText(configured, normalized);
    // 全屏翻译（autoPerLine）严格先用所选翻译服务，翻不出
    // 来才回退并提示（夕熙定）；卡片/选区/测试保持原口径。
    BOOL strictPrimary = autoPerLine;
    if (lines.count < 2 || nonEmpty < 2) {
        STTranslateTextChunked(normalized, forceNonSystem,
                               bypassFailureCache, wholeTarget, nil,
                               strictPrimary, completion);
        return;
    }
    if (autoPerLine) {
        // 全屏：整页判定+整页上下文+标记贴回（见上方）。
        STTranslatePageInPlace(lines, configured, forceNonSystem,
                               bypassFailureCache, strictPrimary,
                               completion);
        return;
    }
    // 切块（卡片/选区/测试路）：连续行累计约 1000 字一块，
    // 单行超长自成一块（块内逐行时再走 Chunked 切句），
    // 全文一个有效目标。全屏路已在上方整页翻译返回。
    NSMutableArray<NSArray<NSNumber *> *> *chunks =
        [NSMutableArray array];
    NSMutableArray<NSNumber *> *chunkTargets =
        [NSMutableArray array];
    NSMutableArray<NSNumber *> *chunk = [NSMutableArray array];
    NSUInteger chunkLen = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        if (chunk.count && chunkLen + lines[i].length > 1000) {
            [chunks addObject:[chunk copy]];
            [chunkTargets addObject:@(wholeTarget)];
            chunk = [NSMutableArray array];
            chunkLen = 0;
        }
        [chunk addObject:@(i)];
        chunkLen += lines[i].length + 1;
    }
    if (chunk.count) {
        [chunks addObject:[chunk copy]];
        [chunkTargets addObject:@(wholeTarget)];
    }

    NSMutableArray<NSString *> *out =
        [NSMutableArray arrayWithCapacity:lines.count];
    for (NSUInteger i = 0; i < lines.count; i++)
        [out addObject:lines[i]]; // 默认留原文，译成再覆盖
    __block NSUInteger chunkIdx = 0;
    __block NSUInteger succeeded = 0;
    __block NSString *firstError = nil;
    __block void (^nextChunk)(void) = nil;

    // 块内逐行：整块失败/行数对不上时逐行翻，空行原样。
    void (^translateLines)(NSArray<NSNumber *> *, void (^)(void)) =
    ^(NSArray<NSNumber *> *rows, void (^done)(void)) {
        __block NSUInteger rowIdx = 0;
        __block void (^nextRow)(void) = nil;
        void (^rowStep)(void) = ^{
            __attribute__((objc_precise_lifetime)) void (^keepAlive)(void) = nextRow;
            (void)keepAlive;
            if (rowIdx >= rows.count) {
                nextRow = nil;
                done();
                return;
            }
            NSUInteger cur = rows[rowIdx++].unsignedIntegerValue;
            NSString *line = [lines[cur]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceCharacterSet]];
            if (!line.length) {
                if (nextRow) nextRow();
                return;
            }
            STTranslateTextChunked(line, forceNonSystem,
                                   bypassFailureCache, wholeTarget, nil,
                                   strictPrimary,
                ^(NSString *one, NSString *oneError) {
                if (one.length) {
                    NSString *flat = [[one
                        stringByReplacingOccurrencesOfString:@"\r\n"
                            withString:@" "]
                        stringByReplacingOccurrencesOfString:@"\n"
                            withString:@" "];
                    flat = [flat
                        stringByReplacingOccurrencesOfString:@"\r"
                            withString:@" "];
                    out[cur] = [flat stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceCharacterSet]];
                    succeeded++;
                }
                if (!firstError.length && oneError.length)
                    firstError = oneError;
                if (nextRow) nextRow();
            });
        };
        nextRow = rowStep;
        rowStep();
    };

    void (^chunkStep)(void) = ^{
        __attribute__((objc_precise_lifetime)) void (^keepAlive)(void) = nextChunk;
        (void)keepAlive;
        if (chunkIdx >= chunks.count) {
            if (!succeeded) {
                STTranslateFinish(completion, nil,
                    firstError.length ? firstError : @"翻译失败");
            } else {
                STTranslateFinish(completion,
                    [out componentsJoinedByString:@"\n"], firstError);
            }
            nextChunk = nil;
            return;
        }
        STTranslateTarget blockTarget =
            (STTranslateTarget)chunkTargets[chunkIdx].integerValue;
        NSArray<NSNumber *> *rows = chunks[chunkIdx++];
        NSMutableArray<NSString *> *chunkLines = [NSMutableArray array];
        NSUInteger chunkNonEmpty = 0;
        for (NSNumber *row in rows) {
            [chunkLines addObject:lines[row.unsignedIntegerValue]];
            if ([lines[row.unsignedIntegerValue]
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceCharacterSet]].length)
                chunkNonEmpty++;
        }
        if (chunkNonEmpty < 2) { // 单行块直接逐行路
            translateLines(rows, ^{ if (nextChunk) nextChunk(); });
            return;
        }
        STTranslateTextChunked(
            [chunkLines componentsJoinedByString:@"\n"],
            forceNonSystem, bypassFailureCache, blockTarget, nil,
            strictPrimary,
            ^(NSString *result, NSString *errorMessage) {
            NSString *trimmed = result;
            while ([trimmed hasSuffix:@"\n"])
                trimmed = [trimmed substringToIndex:trimmed.length - 1];
            NSArray<NSString *> *resultLines = trimmed.length
                ? [trimmed componentsSeparatedByString:@"\n"] : @[];
            if (resultLines.count == rows.count) {
                for (NSUInteger i = 0; i < rows.count; i++) {
                    NSUInteger cur = rows[i].unsignedIntegerValue;
                    if ([lines[cur] stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]].length) {
                        out[cur] = resultLines[i];
                        succeeded++;
                    }
                }
                if (!firstError.length && errorMessage.length)
                    firstError = errorMessage;
                if (nextChunk) nextChunk();
                return;
            }
            // 整块失败或行数对不上：逐行重试，不整块放弃。
            if (!firstError.length && errorMessage.length)
                firstError = errorMessage;
            translateLines(rows, ^{ if (nextChunk) nextChunk(); });
        });
    };
    nextChunk = chunkStep;
    chunkStep();
}

void STTranslateText(NSString *text, STTranslateCompletion completion) {
    // 卡片/选区整段解析自动中英。
    STTranslateTextInternal(text, NO, NO, NO, completion);
}

void STTranslateTextForCard(NSString *text,
                            STTranslateCompletion completion) {
    // forceNonSystem=YES：选弹窗时内部改走原生拿回译文（见
    // STTranslateTextSingle）；autoPerLine=NO 保持卡片整段/
    // 切块口径，不走全屏整页贴回。弹窗改原生这一步必须明说，
    // 随译文/失败原因一起报，不静默换服务。
    BOOL popupSelected =
        STTranslateServiceValue() == STTranslateServiceSystem;
    STTranslateTextInternal(text, YES, NO, NO,
        ^(NSString *translated, NSString *errorMessage) {
            if (!completion) return;
            if (!popupSelected) {
                completion(translated, errorMessage);
                return;
            }
            NSString *notice =
                @"Apple Translate（弹窗）不回传译文，"
                @"卡片已改用 Apple Translate（原生）";
            if (errorMessage.length)
                notice = [NSString stringWithFormat:@"%@；%@",
                          notice, errorMessage];
            completion(translated, notice);
        });
}

// 设置页翻译测试专用：不吃 120 秒失败缓存，每次真试所选
// 服务、失败原因每次都随兜底译文报出；普通翻译走上面
// STTranslateText 保留缓存（全屏逐段不重复干等）。
void STTranslateTextForTest(NSString *text,
                            STTranslateCompletion completion) {
    STTranslateTextInternal(text, NO, YES, NO, completion);
}

// 全屏原位翻译：见头文件。系统翻译自动换非系统兜底链拿回
// 译文贴回原文位置（含逐行对齐/逐段补译同一口径），其它
// 服务与 STTranslateText 一致。
void STTranslateTextInPlace(NSString *text,
                            STTranslateCompletion completion) {
    // 全屏整页翻译：整页判定+整页上下文+标记贴回（段间
    // 换行分隔，见 STTranslatePageInPlace）。
    STTranslateTextInternal(text, YES, NO, YES, completion);
}

// ------------------------------------------------ AI服务（中转站）
// OpenAI 兼容接口：GET /v1/models 拉模型、POST
// /v1/chat/completions stream=true 流式问答。地址填根地址
// （https://中转站）或带 /v1、甚至误填完整
// /v1/chat/completions 都归一到 .../v1，免用户对格式。

static NSString *STAINormalizedBaseURL(void) {
    NSString *base = STAIBaseURL();
    if (!base.length) return nil;
    while ([base hasSuffix:@"/"])
        base = [base substringToIndex:base.length - 1];
    for (NSString *suffix in @[@"/chat/completions", @"/models"]) {
        if ([base hasSuffix:suffix]) {
            base = [base substringToIndex:base.length - suffix.length];
            while ([base hasSuffix:@"/"])
                base = [base substringToIndex:base.length - 1];
            break;
        }
    }
    if (![base hasSuffix:@"/v1"]) base = [base stringByAppendingString:@"/v1"];
    NSURL *url = [NSURL URLWithString:base];
    if (!url.host.length ||
        !([url.scheme isEqualToString:@"https"] ||
          [url.scheme isEqualToString:@"http"]))
        return nil;
    return base;
}

// 缺配置明说缺哪项（needModel=NO 时拉模型列表不要求已选模型）。
static NSString *STAIMissingConfigMessage(BOOL needModel) {
    if (!STAIBaseURL().length)
        return @"未填写 AI 服务地址，请在设置→AI中转站服务填写中转站地址";
    if (!STAINormalizedBaseURL())
        return @"AI 服务地址无效，请在设置→AI中转站服务检查中转站地址";
    if (!STAIAPIKey().length)
        return @"未填写 AI 服务密钥，请在设置→AI中转站服务填写密钥";
    if (needModel && !STAIModel().length)
        return @"未选择 AI 模型，请在设置→AI中转站服务获取模型后选择";
    return nil;
}

static NSMutableURLRequest *STAIRequest(NSString *path) {
    NSString *base = STAINormalizedBaseURL();
    if (!base) return nil;
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:path]];
    if (!url) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", STAIAPIKey()]
        forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    return request;
}

// 中转站错误体取原因：{error:{message}} / {message} / {detail}。
static NSString *STAIErrorMessage(NSData *data, NSInteger status) {
    id json = STJSONParse(data);
    if ([json isKindOfClass:[NSDictionary class]]) {
        id error = ((NSDictionary *)json)[@"error"];
        if ([error isKindOfClass:[NSDictionary class]]) {
            NSString *message = STJSONStringValue(
                ((NSDictionary *)error)[@"message"]);
            if (message.length) return message;
        }
        NSString *message = STJSONStringValue(error);
        if (!message.length)
            message = STJSONStringValue(((NSDictionary *)json)[@"message"]);
        if (!message.length)
            message = STJSONStringValue(((NSDictionary *)json)[@"detail"]);
        if (message.length) return message;
    }
    return [NSString stringWithFormat:@"AI 服务请求失败（HTTP %ld）",
            (long)status];
}

// 共享长连接 session（实现见下方流式代理处）：拉模型、
// 预热、流式问答共用一个 session，连接池常驻复用。
// 旧版每轮新建 ephemeral session 且结束 invalidate，
// 连接池随之销毁，首轮（及每轮）都要现做 DNS+TCP+TLS，
// 这是首字慢的主因之一；后续轮次快只是系统级 DNS/TLS
// 会话缓存还在。session 本体永不 invalidate（进程级单例）。
static NSURLSession *STAISharedSession(void);
static void STAIMarkActivity(void);

void STAIFetchModels(STAIModelsCompletion completion) {
    NSString *missing = STAIMissingConfigMessage(NO);
    if (missing) { completion(nil, missing); return; }
    NSMutableURLRequest *request = STAIRequest(@"/models");
    if (!request) { completion(nil, @"AI 服务地址无效"); return; }
    request.HTTPMethod = @"GET";
    request.timeoutInterval = STTextServiceTimeout;
    NSURLSessionDataTask *task = [STAISharedSession()
        dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
        STAIMarkActivity();
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSString *errorMessage = error
            ? (error.localizedDescription ?: @"网络请求失败") : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (errorMessage.length) { completion(nil, errorMessage); return; }
            if (status != 200) {
                completion(nil, STAIErrorMessage(data, status));
                return;
            }
            id json = STJSONParse(data);
            NSMutableArray<NSString *> *models = [NSMutableArray array];
            id list = [json isKindOfClass:[NSDictionary class]]
                ? ((NSDictionary *)json)[@"data"] : nil;
            if ([list isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)list) {
                    NSString *modelID = [item isKindOfClass:[NSDictionary class]]
                        ? STJSONStringValue(((NSDictionary *)item)[@"id"])
                        : STJSONStringValue(item);
                    if (modelID.length &&
                        ![models containsObject:modelID])
                        [models addObject:modelID];
                }
            }
            if (!models.count) {
                completion(nil, @"中转站未返回模型列表");
                return;
            }
            [models sortUsingSelector:@selector(localizedStandardCompare:)];
            completion(models, nil);
        });
        }];
    [task resume];
}

NSDictionary *STAIUserMessage(NSString *text, UIImage *image) {
    NSString *prompt = text.length ? text : @"描述这张图片。";
    if (!image.CGImage)
        return @{@"role": @"user", @"content": prompt};
    // 长边封顶 2048 再 JPEG：选区原图直发体积大、首字慢，
    // 2048 看图答题/取字足够（不缩到伤小字）。
    UIImage *send = image;
    CGFloat longEdge = MAX(image.size.width, image.size.height);
    if (longEdge > 2048) {
        CGFloat scale = 2048.0 / longEdge;
        CGSize size = CGSizeMake(MAX(1, image.size.width * scale),
                                 MAX(1, image.size.height * scale));
        UIGraphicsImageRendererFormat *fmt =
            [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 1;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
        send = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *ctx) {
            [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }];
    }
    NSData *jpeg = UIImageJPEGRepresentation(send, 0.85);
    if (!jpeg.length)
        return @{@"role": @"user", @"content": prompt};
    NSString *uri = [NSString stringWithFormat:
        @"data:image/jpeg;base64,%@",
        [jpeg base64EncodedStringWithOptions:0]];
    return @{@"role": @"user", @"content": @[
        @{@"type": @"text", @"text": prompt},
        @{@"type": @"image_url",
          @"image_url": @{@"url": uri}},
    ]};
}

// 流式状态（每请求一份）：SSE 逐行解析
// choices[0].delta.content 增量。非 200 时整包收错误体，
// 结束时取原因明说，不把错误 JSON 当回答流出去。
// 取消（关卡片）不回调。共享 session 的代理按 task 分发
// 到各自状态，session 本体常驻不 invalidate，连接复用。
@interface STAIStreamDelegate : NSObject
@property(nonatomic, copy) STAIStreamDelta onDelta;
@property(nonatomic, copy) STAIStreamDone onDone;
@property(nonatomic, strong) NSMutableData *buffer;
@property(nonatomic, strong) NSMutableData *errorData;
@property(nonatomic) NSInteger status;
@property(nonatomic) BOOL finished;
- (void)processBuffer:(BOOL)flush;
- (void)finishWithError:(NSError *)error;
@end

@interface STAISessionDelegate : NSObject <NSURLSessionDataDelegate>
@property(nonatomic, strong)
    NSMutableDictionary<NSNumber *, STAIStreamDelegate *> *states;
@end

static STAISessionDelegate *STAISharedDelegate(void) {
    static STAISessionDelegate *delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        delegate = [STAISessionDelegate new];
        delegate.states = [NSMutableDictionary dictionary];
    });
    return delegate;
}

static NSURLSession *STAISharedSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config =
            [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 120;
        config.timeoutIntervalForResource = 600;
        config.requestCachePolicy =
            NSURLRequestReloadIgnoringLocalCacheData;
        config.URLCache = nil;
        // 预热与真请求可并行（HTTP/1.1 时不互相堵），
        // HTTP/2 时自动多路复用同一条连接。
        config.HTTPMaximumConnectionsPerHost = 4;
        NSOperationQueue *queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 1;
        queue.name = @"com.ntonia.screenshottools.ai";
        session = [NSURLSession sessionWithConfiguration:config
            delegate:STAISharedDelegate() delegateQueue:queue];
    });
    return session;
}

// 最近一次 AI 网络活动（拉模型/预热/问答完成）与预热
// 状态：45 秒内刚用过就不再预热，免每次开卡都打一发
// /models；地址换了（base 不同）则重新预热。
static NSDate *STAILastActivity;
static NSString *STAILastWarmBase;
static BOOL STAIWarmInFlight;

static void STAIMarkActivity(void) {
    @synchronized (STAISharedDelegate()) {
        STAILastActivity = [NSDate date];
    }
}

void STAIPrewarmConnection(void) {
    if (STAIMissingConfigMessage(NO)) return; // 缺配置静默跳过
    NSString *base = STAINormalizedBaseURL();
    if (!base) return;
    @synchronized (STAISharedDelegate()) {
        if (STAIWarmInFlight) return;
        if ([base isEqualToString:STAILastWarmBase] &&
            STAILastActivity &&
            -STAILastActivity.timeIntervalSinceNow < 45)
            return;
        STAIWarmInFlight = YES;
        STAILastWarmBase = [base copy];
    }
    NSMutableURLRequest *request = STAIRequest(@"/models");
    if (!request) {
        @synchronized (STAISharedDelegate()) { STAIWarmInFlight = NO; }
        return;
    }
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 10;
    request.networkServiceType = NSURLNetworkServiceTypeResponsiveData;
    // 只为把 DNS+TCP+TLS 握手提前做完、连接留池复用；
    // 结果不看、失败不报，真发送时照常明说。
    NSURLSessionDataTask *task = [STAISharedSession()
        dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
            (void)data; (void)response; (void)error;
            @synchronized (STAISharedDelegate()) {
                STAIWarmInFlight = NO;
                if (!error) STAILastActivity = [NSDate date];
            }
        }];
    [task resume];
}

@implementation STAIStreamDelegate
- (void)emitDelta:(NSString *)delta {
    if (!delta.length || !self.onDelta) return;
    STAIStreamDelta onDelta = self.onDelta;
    dispatch_async(dispatch_get_main_queue(), ^{ onDelta(delta); });
}
- (void)processLine:(NSString *)line {
    NSString *trimmed = [line stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![trimmed hasPrefix:@"data:"]) return;
    NSString *payload = [[trimmed substringFromIndex:5]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
    if (!payload.length || [payload isEqualToString:@"[DONE]"]) return;
    id json = STJSONParse([payload dataUsingEncoding:NSUTF8StringEncoding]);
    if (![json isKindOfClass:[NSDictionary class]]) return;
    id choices = ((NSDictionary *)json)[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] ||
        ![(NSArray *)choices count]) return;
    id first = [(NSArray *)choices firstObject];
    if (![first isKindOfClass:[NSDictionary class]]) return;
    // 流式走 delta.content；个别中转站不流式整包回 message.content。
    for (NSString *key in @[@"delta", @"message"]) {
        id part = ((NSDictionary *)first)[key];
        if (![part isKindOfClass:[NSDictionary class]]) continue;
        NSString *content = STJSONStringValue(
            ((NSDictionary *)part)[@"content"]);
        if (content.length) { [self emitDelta:content]; return; }
    }
}
- (void)processBuffer:(BOOL)flush {
    while (YES) {
        NSRange newline = [self.buffer rangeOfData:
            [@"\n" dataUsingEncoding:NSUTF8StringEncoding]
            options:0 range:NSMakeRange(0, self.buffer.length)];
        if (newline.location == NSNotFound) break;
        NSData *lineData = [self.buffer subdataWithRange:
            NSMakeRange(0, newline.location)];
        [self.buffer replaceBytesInRange:
            NSMakeRange(0, newline.location + 1)
            withBytes:NULL length:0];
        NSString *line = [[NSString alloc] initWithData:lineData
            encoding:NSUTF8StringEncoding];
        if (line) [self processLine:line];
    }
    if (flush && self.buffer.length) {
        NSString *line = [[NSString alloc] initWithData:self.buffer
            encoding:NSUTF8StringEncoding];
        self.buffer.length = 0;
        if (line) [self processLine:line];
    }
}
- (void)finishWithError:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    STAIMarkActivity();
    BOOL cancelled = error.code == NSURLErrorCancelled;
    NSString *message = nil;
    if (!cancelled) {
        if (self.status != 200)
            message = STAIErrorMessage(self.errorData, self.status);
        else if (error)
            message = error.localizedDescription ?: @"AI 服务请求失败";
        else
            [self processBuffer:YES];
    }
    STAIStreamDone onDone = self.onDone;
    self.onDelta = nil;
    self.onDone = nil;
    if (!cancelled && onDone)
        dispatch_async(dispatch_get_main_queue(), ^{ onDone(message); });
}
@end

// 共享 session 代理：按 taskIdentifier 分发到各请求状态。
// 拉模型/预热走 completionHandler，不登记状态，这里查不到
// 就放行（didComplete 对它们也会回调）。session 永不
// invalidate，连接留在池里给下一轮/下次开卡复用。
@implementation STAISessionDelegate
- (STAIStreamDelegate *)stateForTask:(NSURLSessionTask *)task {
    @synchronized (self) {
        return self.states[@(task.taskIdentifier)];
    }
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
    STAIStreamDelegate *state = [self stateForTask:dataTask];
    if (state)
        state.status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
    handler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    STAIStreamDelegate *state = [self stateForTask:dataTask];
    if (!state) return;
    if (state.status != 200) { [state.errorData appendData:data]; return; }
    [state.buffer appendData:data];
    [state processBuffer:NO];
}
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    STAIStreamDelegate *state = nil;
    @synchronized (self) {
        state = self.states[@(task.taskIdentifier)];
        [self.states removeObjectForKey:@(task.taskIdentifier)];
    }
    [state finishWithError:error];
}
@end

NSURLSessionDataTask *STAIChatStream(NSArray<NSDictionary *> *messages,
                                     STAIStreamDelta onDelta,
                                     STAIStreamDone onDone) {
    NSString *missing = STAIMissingConfigMessage(YES);
    if (missing) { if (onDone) onDone(missing); return nil; }
    NSMutableURLRequest *request = STAIRequest(@"/chat/completions");
    if (!request) {
        if (onDone) onDone(@"AI 服务地址无效");
        return nil;
    }
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 120;
    request.networkServiceType = NSURLNetworkServiceTypeResponsiveData;
    [request setValue:@"text/event-stream" forHTTPHeaderField:@"Accept"];
    NSDictionary *body = @{
        @"model": STAIModel(),
        @"messages": messages ?: @[],
        @"stream": @YES,
    };
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body
        options:0 error:nil];
    if (!request.HTTPBody.length) {
        if (onDone) onDone(@"AI 请求组装失败");
        return nil;
    }
    STAIStreamDelegate *state = [STAIStreamDelegate new];
    state.onDelta = onDelta;
    state.onDone = onDone;
    state.buffer = [NSMutableData data];
    state.errorData = [NSMutableData data];
    // 共享 session：复用预热/上一轮留下的长连接，首字不再
    // 等 DNS+TCP+TLS。状态先登记再 resume，代理按 task 分发。
    NSURLSessionDataTask *task =
        [STAISharedSession() dataTaskWithRequest:request];
    STAISessionDelegate *delegate = STAISharedDelegate();
    @synchronized (delegate) {
        delegate.states[@(task.taskIdentifier)] = state;
    }
    [task resume];
    return task;
}
