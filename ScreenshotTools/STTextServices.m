// OCR / 翻译服务实现。本地识别（OCR/扫码）走 stocrtool 守护
// 进程：SpringBoard 内零 Vision——真机 .ips 实证 SB 内 perform
// 中模型 dealloc 会崩进安全模式，CPU-only 也未阻止。系统翻译
// 系统翻译改走系统翻译弹窗（选词菜单「翻译」sheet，见
// STPresentSystemTranslationPopup）：直连 _LTTranslator 在
// 宿主进程 dedicated/plain 与守护进程三路真机都回
// TranslationErrorDomain code=11，弹窗由系统翻译 UI 服务
// 自己呈现、不经咱们的进程身份调 translationd。弹窗不回传
// 译文，故系统翻译不走 STTranslateText 的 completion 路，
// 各入口直接弹弹窗；失败明说、不回退 Google 掩盖。唯一例外
// 是全屏原位翻译：译文要贴回原文位置、弹窗给不了，夕熙定
// 自动换能回传译文的非系统兜底链（DeepL→有道免API→Google→腾讯→百度/有道密钥，STTranslateTextInPlace），
// 不弹弹窗、不改设置里的服务选择。下方
// _LTTranslator 直连代码暂留作对照/回退参考，不再被调用。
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
// 心跳 ocr_daemon.alive 每秒更新 mtime 且内容为守护 pid。守护不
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

// 心跳文件里的守护 pid（读不到/解析失败返回 0）。
static int STDaemonHeartbeatPid(void) {
    NSString *heartbeat = [STDaemonSharedDir()
        stringByAppendingPathComponent:@"ocr_daemon.alive"];
    NSString *text = [NSString stringWithContentsOfFile:heartbeat
        encoding:NSUTF8StringEncoding error:nil];
    return text.length ? text.intValue : 0;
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
            notify_post("com.netskao.screenshottools.ocr.request");
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
            while (deadline.timeIntervalSinceNow > 0) {
                if ([[NSFileManager defaultManager]
                        fileExistsAtPath:resultPath]) {
                    result = [NSString stringWithContentsOfFile:resultPath
                        encoding:NSUTF8StringEncoding error:nil] ?: @"";
                    break;
                }
                if ([[NSFileManager defaultManager]
                        fileExistsAtPath:errPath]) {
                    failure = [NSString stringWithContentsOfFile:errPath
                        encoding:NSUTF8StringEncoding error:nil];
                    if (!failure.length) failure = @"识别失败，请重试";
                    break;
                }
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
                        @"daemon %@ restarted pid %d->%d stale=%d",
                        type, daemonPid, currentPid, (int)heartbeatStale]);
                    failure = @"识别组件重启，请重试";
                    break;
                }
                [NSThread sleepForTimeInterval:0.01];
            }
            if (!result && !failure) {
                STDiagLog([NSString stringWithFormat:
                    @"daemon %@ timeout %.0fs alive=%d", type, timeout,
                    (int)STDaemonAlive()]);
                failure = STDaemonAlive() ? @"识别超时，请重试"
                    : @"识别组件未运行，请重启设备或重新安装插件";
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
// 背衬），长边压到 2048、小图放大到 1024（小字识别率）。守护侧
// 再转标准 sRGB 位图。
static UIImage *STDaemonNormalizedImage(UIImage *image) {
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

static NSData *STDaemonImagePayload(UIImage *image) {
    // 已摆正、不透明、长边在 1024-2048 内时直出 JPEG，省整图重绘
    // 一遍像素拷贝（多文字选区图大，重绘+编码是 perform 外主要耗时）。
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    CGImageAlphaInfo alpha = image.CGImage
        ? CGImageGetAlphaInfo(image.CGImage) : kCGImageAlphaLast;
    BOOL opaque = alpha == kCGImageAlphaNone ||
        alpha == kCGImageAlphaNoneSkipFirst ||
        alpha == kCGImageAlphaNoneSkipLast;
    if (image.imageOrientation == UIImageOrientationUp && opaque &&
        pixelLong >= 1024 && pixelLong <= 2048) {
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
            // 全屏翻译需文字坐标，固定走系统 Vision：选了
            // 百度/腾讯 OCR 也明说未走云端，不静默换路
            // （夕熙定回退要给说明）。选系统 Vision 无提示。
            NSString *notice = nil;
            if (segments.count &&
                STOCRServiceValue() != STOCRServiceVision)
                notice = [NSString stringWithFormat:
                    @"全屏翻译需文字坐标，已用系统 Vision 识别，未走%@",
                    STOCRServiceTitles()[(NSUInteger)
                        STOCRServiceValue()]];
            completion(segments, segments.count ? notice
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
                                  STTranslateCompletion completion) {
    NSString *urlString = secondHost
        ? [NSString stringWithFormat:
            @"https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=auto&tl=%@&q=%@",
            STGoogleTargetCode(STTranslateTargetValue()), STFormEncode(text)]
        : [NSString stringWithFormat:
            @"https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=%@&dt=t&q=%@",
            STGoogleTargetCode(STTranslateTargetValue()), STFormEncode(text)];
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
            STGoogleTranslateHost(text, YES, completion);
        } else if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"Google 请求失败：%@", errorMessage]);
        } else {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"Google 失败（HTTP %ld）", (long)status]);
        }
    });
}

static void STGoogleTranslateRaw(NSString *text, STTranslateCompletion completion) {
    STGoogleTranslateHost(text, NO, completion);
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

static void STYoudaoTranslateRaw(NSString *text, STTranslateCompletion completion) {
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
                                     STTranslateCompletion completion) {
    STTranslateTarget target = STTranslateTargetValue();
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

static void STBaiduTranslateRaw(NSString *text, STTranslateCompletion completion) {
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

// 腾讯 TranSmart（翻译君网页同款，免密钥）：只做中英互译，
// 真机实测请求挂着不回、8 秒超时（2026-12-31，VM 侧连接
// 同样超时；翻译君消费端/API 已于 2025-03/04 关停导流混元，
// TranSmart 接口现状不明、不保证能通）。故降为兜底链 DeepL
// 之后、全屏自动换服务改以 DeepL 为主；选中腾讯仍以它为
// 主服务试，5 秒快速失败进兜底链并报原因，不静默掩盖。
static NSString *STTranSmartTargetCode(STTranslateTarget target) {
    switch (target) {
        case STTranslateTargetZhHans: return @"zh";
        case STTranslateTargetZhHant: return @"zh-TW";
        case STTranslateTargetEnglish: return @"en";
        case STTranslateTargetJapanese: return @"ja";
        case STTranslateTargetKorean: return @"ko";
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
        default: return @"zh";
    }
}

static void STTranSmartTranslateRaw(NSString *text,
                                    STTranslateCompletion completion) {
    // TranSmart 只做中英互译（开源实现实证：目标非 zh/en 直接
    // 拒，旧代码把 19 种目标全发过去、源语言还写 auto，非中英
    // 请求服务端挂着不回、真机 8 秒超时）。目标非简中/英文或
    // 源文非中英时立即明说失败进兜底链，不干等超时；源语言
    // 按汉字有无显式给 zh/en，不再 auto。
    NSString *targetCode = STTranSmartTargetCode(STTranslateTargetValue());
    if (![targetCode isEqualToString:@"zh"] &&
        ![targetCode isEqualToString:@"en"]) {
        STTranslateFinish(completion, nil,
            @"腾讯翻译仅支持中英互译，当前目标语言不支持");
        return;
    }
    BOOL hasHan = [text rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithRange:
            NSMakeRange(0x4E00, 0x9FFF - 0x4E00 + 1)]].location != NSNotFound;
    NSString *sourceCode = hasHan ? @"zh" : @"en";
    if ([sourceCode isEqualToString:targetCode]) {
        STTranslateFinish(completion, nil,
            @"腾讯翻译仅支持中英互译，原文与目标同语种");
        return;
    }
    NSString *clientKey = [NSString stringWithFormat:
        @"browser-chrome-110.0.0-Windows 10-%@-%lld",
        NSUUID.UUID.UUIDString.lowercaseString,
        (long long)(NSDate.date.timeIntervalSince1970 * 1000)];
    NSDictionary *body = @{
        @"header": @{
            @"fn": @"auto_translation",
            @"session": @"",
            @"client_key": clientKey,
            @"user": @"",
        },
        @"type": @"plain",
        @"model_category": @"normal",
        @"text_domain": @"",
        @"source": @{@"lang": sourceCode, @"text_list": @[text]},
        @"target": @{@"lang": targetCode},
    };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:body
                                                       options:0
                                                         error:nil];
    if (!jsonData.length) {
        STTranslateFinish(completion, nil, @"腾讯翻译请求构造失败");
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:
            @"https://transmart.qq.com/api/imt"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"https://transmart.qq.com"
        forHTTPHeaderField:@"Origin"];
    [request setValue:@"https://transmart.qq.com/zh-CN/index"
        forHTTPHeaderField:@"Referer"];
    [request setValue:@"Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                      @"AppleWebKit/537.36 (KHTML, like Gecko) "
                      @"Chrome/110.0.0.0 Safari/537.36"
        forHTTPHeaderField:@"User-Agent"];
    request.HTTPBody = jsonData;
    STHTTPPerformTimeout(request, 5.0, ^(NSData *data, NSInteger status,
                                         NSString *errorMessage) {
        if (errorMessage) {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"腾讯翻译请求失败：%@",
                    errorMessage]);
            return;
        }
        NSDictionary *root = STJSONParse(data);
        NSMutableString *result = [NSMutableString string];
        if ([root isKindOfClass:NSDictionary.class]) {
            id list = root[@"auto_translation"];
            if ([list isKindOfClass:NSArray.class]) {
                for (id item in (NSArray *)list) {
                    NSString *part = STJSONStringValue(item);
                    if (part.length) [result appendString:part];
                }
            }
        }
        if (result.length) {
            STTranslateFinish(completion, result, nil);
        } else {
            STTranslateFinish(completion, nil,
                [NSString stringWithFormat:@"腾讯翻译失败（HTTP %ld）",
                    (long)status]);
        }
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

static void STDeepLTranslateRaw(NSString *text, STTranslateCompletion completion) {
    NSString *target = STDeepLTargetCode(STTranslateTargetValue());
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
// 直连 _LTTranslator 三路（宿主 dedicated/plain、守护进程）
// 真机都回 TranslationErrorDomain code=11 且不说原因，改走
// 系统自己的翻译弹窗：隐藏 UITextView 装原文、全选、触发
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
// top VC 视图（设置页/Sileo 长按走这条）。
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
    UITextView *textView = [[UITextView alloc] initWithFrame:
        CGRectMake(CGRectGetMidX(host.bounds),
                   CGRectGetMidY(host.bounds), 1, 1)];
    textView.text = clean;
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
    textView.selectedRange = NSMakeRange(0, clean.length);
    BOOL canPerform = [textView canPerformAction:translateAction
                                       withSender:nil];
    STDiagLog([NSString stringWithFormat:
        @"system translate popup trigger len=%lu can=%d fr=%d key=%d process=%@",
        (unsigned long)clean.length, canPerform, firstResponder,
        host.window.isKeyWindow,
        NSProcessInfo.processInfo.processName ?: @"?"]);
    // canPerformAction 在选区语言不受支持时可能为 NO，但
    // 动作本身仍可能弹语言选择；照常触发，成败以弹窗为准，
    // 不在这里替系统判死刑。触发异常则明说失败。
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(textView,
                                              translateAction, nil);
    } @catch (NSException *exception) {
        [textView removeFromSuperview];
        STDiagLog([NSString stringWithFormat:
            @"system translate popup exception %@",
            exception.name ?: @"?"]);
        return NO;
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

// 以下 _LTTranslator 直连实现暂留对照，不再被调用（系统
// 翻译已改走上方系统弹窗；直连三路真机 code=11）。
// 系统翻译：宿主进程内先跑，守护进程兜底。
// 实查依据：StayShot 0.5.5 无任何翻译实现（无 _LT/网络翻译
// 字符串），SSHammerItPlugin processImage: 直接转交
// HammerItSnapperInterface hammerImage:isTranslate:；HammerIt
// 1.7.1 翻译全在宿主进程内（内置 DeepL/Google/百度 API，
// 「禁用系统翻译按钮」管的是系统选词菜单），没有守护进程。
// 咱们此前只在 stocrtool 守护进程里调 _LTTranslator（裸进程
// 身份、靠 entitlements+内嵌 Info.plist 冒充），locale/通道
// 对齐 Clippa 后仍不通；宿主进程（SpringBoard/设置）身份与
// 系统翻译菜单一致，先在这里跑同一套 Clippa 参数（源
// en_US 下划线地区级、目标 zh-Hans 脚本级、dedicated 通道、
// 主线程），失败再发守护进程请求兜底。两路都失败直接报错，
// 不回退 Google——用户选系统翻译就是要看系统本身行不行。
// Vision 仍只在守护进程，SB 内零 Vision 不变；_LTTranslator
// 只是 translationd 的 XPC 客户端，不在进程内加载模型。
static NSString *STAppleTargetLocaleId(void) {
    switch (STTranslateTargetValue()) {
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

// 目标归一（同守护进程）：中文脚本级 zh-Hans/zh-Hant，非中文
// 下划线地区级 en_US/ja_JP。
static NSString *STAppleNormalizedTarget(NSString *targetId) {
    if ([targetId hasPrefix:@"zh"]) {
        if ([targetId containsString:@"Hant"] ||
            [targetId isEqualToString:@"zh-TW"] ||
            [targetId isEqualToString:@"zh-HK"])
            return @"zh-Hant";
        return @"zh-Hans";
    }
    return [targetId stringByReplacingOccurrencesOfString:@"-"
                                               withString:@"_"];
}

// 源语言检测+映射（同守护进程 Clippa 口径）。
static NSString *STAppleSourceLocaleId(NSString *text,
                                       NSString *targetId) {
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
        @"zh-Hans": @"zh_CN", @"zh-Hant": @"zh_TW",
        @"en": @"en_US", @"ja": @"ja_JP", @"ko": @"ko_KR",
        @"fr": @"fr_FR", @"de": @"de_DE", @"es": @"es_ES",
        @"it": @"it_IT", @"pt": @"pt_BR", @"ru": @"ru_RU",
        @"ar": @"ar_AE", @"hi": @"hi_IN", @"id": @"id_ID",
        @"nl": @"nl_NL", @"pl": @"pl_PL", @"th": @"th_TH",
        @"tr": @"tr_TR", @"uk": @"uk_UA", @"vi": @"vi_VN",
    };
    NSString *source = dominant.length ? (map[dominant] ?: dominant) : nil;
    if (!source.length) {
        BOOL hasLatin = [text rangeOfCharacterFromSet:
            [NSCharacterSet characterSetWithCharactersInString:
                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"]
            ].location != NSNotFound;
        BOOL hasCJK = NO;
        for (NSUInteger i = 0; i < text.length; i++) {
            unichar c = [text characterAtIndex:i];
            if (c >= 0x4E00 && c <= 0x9FFF) { hasCJK = YES; break; }
        }
        if (hasCJK && ![targetId hasPrefix:@"zh"])
            source = @"zh_CN";
        else if (hasLatin && ![targetId hasPrefix:@"en"])
            source = @"en_US";
    }
    return source;
}


// code=11 语言配对嫌疑（2026-12-31 外部排查指出公开
// TranslationError.unsupportedLanguagePairing=11）：同一语种对
// 换 locale 写法轮试——下划线地区级/语言级/连字符地区级/
// 脚本级交叉组合，code=11 立刻换下一组，成功组缓存下次直达。
// 顺序：当前 Clippa 组优先，其后 en->zh-Hans、en-US->zh-CN、
// en->zh 等写法（泛化到任意源/目标语种）。
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *
    gSTAppleComboCache = nil;

static NSArray<NSArray<NSString *> *> *STAppleLocaleCombos(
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
    NSString *cacheKey = [NSString stringWithFormat:@"%@>%@",
                          srcLang, tgtLang];
    NSArray<NSString *> *cached = gSTAppleComboCache[cacheKey];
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

static void STAppleCacheCombo(NSString *sourceId, NSString *targetId) {
    NSString *srcLang = [[sourceId componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"_-"]]
        firstObject] ?: sourceId;
    NSString *tgtLang = [[targetId componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"_-"]]
        firstObject] ?: targetId;
    if (!gSTAppleComboCache)
        gSTAppleComboCache = [[NSMutableDictionary alloc] init];
    gSTAppleComboCache[[NSString stringWithFormat:@"%@>%@",
                        srcLang, tgtLang]] = @[sourceId, targetId];
    STDiagLog([NSString stringWithFormat:
        @"apple native combo cached %@->%@", sourceId, targetId]);
}

// NSError 全量日志：domain/code/描述/userInfo（截断防日志爆炸），
// 定案 code=11 到底是配对还是身份看 userInfo。
static NSString *STAppleErrorDetail(NSError *error) {
    NSString *info = error.userInfo.description ?: @"{}";
    if (info.length > 800) info = [info substringToIndex:800];
    return [NSString stringWithFormat:@"%@ code=%ld desc=%@ userInfo=%@",
            error.domain ?: @"-", (long)error.code,
            error.localizedDescription ?: @"-", info];
}

static NSString *STAppleExtractTranslation(id result) {
    if ([result isKindOfClass:NSString.class]) return result;
    if ([result isKindOfClass:NSAttributedString.class])
        return [(NSAttributedString *)result string];
    if ([result isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)result) {
            NSString *t = STAppleExtractTranslation(item);
            if (t.length) return t;
        }
        return nil;
    }
    if (result) {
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

// request/translator 只保留最近几份防 dealloc 时机问题，又不
// 永久累积（同守护进程 KeepAlive 口径）。
static void STAppleKeepAlive(id object) {
    static NSMutableArray *kept = nil;
    if (!object) return;
    if (!kept) kept = [[NSMutableArray alloc] init];
    [kept addObject:object];
    while (kept.count > 8) [kept removeObjectAtIndex:0];
}

// 宿主进程内系统翻译：主线程，dedicated 通道优先。
// Clippa clippad 反汇编复核（CLPAppleTranslation
// translateText:targetLanguage:englishContext:completion:）：
// englishContext 只管源语言检测不到时的英文兜底；通道选择
// 看 translator 是否响应 translate:useDedicatedTextMachPort:，
// 响应就走 dedicated YES，不响应才退 plain translate:。
// 此前误读成 plain 优先、dedicated 仅 englishContext，进程
// 内只跑 plain 从未试 dedicated，真机 plain 回 code=11。
// 现 dedicated 先跑、失败再 plain 兜底，两路原因都报。
// completion 主线程回调，成功给译文、失败给原因（调用方
// 再走守护兜底）。
static void STAppleInProcessAttempt(NSString *text, NSString *sourceId,
                                    NSString *targetId, BOOL useDedicated,
                                    NSTimeInterval waitSeconds,
                                    STTranslateCompletion completion) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!dlopen("/System/Library/PrivateFrameworks/Translation.framework/Translation",
                    RTLD_LAZY))
            dlopen("/System/Library/Frameworks/Translation.framework/Translation",
                   RTLD_LAZY);
        Class translatorClass = NSClassFromString(@"_LTTranslator") ?:
            NSClassFromString(@"LTTranslator");
        Class requestClass =
            NSClassFromString(@"_LTParagraphTranslationRequest") ?:
            (NSClassFromString(@"LTParagraphTranslationRequest") ?:
             NSClassFromString(@"LTTextTranslationRequest"));
        if (!translatorClass || !requestClass) {
            completion(nil, @"系统翻译框架不可用");
            return;
        }
        __block BOOL finished = NO;
        __block id request = nil;
        __block id translator = nil;
        __block NSString *translatorName =
            NSStringFromClass(translatorClass) ?: @"-";
        __block NSString *requestName =
            NSStringFromClass(requestClass) ?: @"-";
        void (^finish)(NSString *, NSString *, NSString *) =
            ^(NSString *translated, NSString *reason, NSString *detail) {
            if (finished) return;
            finished = YES;
            @try {
                if ([request respondsToSelector:
                        @selector(setCompletionHandler:)])
                    ((void (*)(id, SEL, id))objc_msgSend)(request,
                        @selector(setCompletionHandler:), nil);
                if ([translator respondsToSelector:@selector(cleanup)])
                    ((void (*)(id, SEL))objc_msgSend)(translator,
                        @selector(cleanup));
            } @catch (__unused NSException *e) {}
            STDiagLog([NSString stringWithFormat:
                @"apple in-process %@->%@ %@ translator=%@ request=%@ "
                @"bundle=%@ %@",
                sourceId, targetId,
                useDedicated ? @"dedicated" : @"plain",
                translatorName, requestName,
                NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
                translated.length ? @"ok"
                                  : (detail ?: reason ?: @"fail")]);
            completion(translated, reason);
        };
        @try {
            NSLocale *source =
                [NSLocale localeWithLocaleIdentifier:sourceId];
            NSLocale *target =
                [NSLocale localeWithLocaleIdentifier:targetId];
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
            STAppleKeepAlive(request);
            STAppleKeepAlive(translator);
            if (!request || !translator) {
                finish(nil, @"系统翻译入口不可用", nil);
                return;
            }
            ((void (*)(id, SEL, id))objc_msgSend)(request,
                @selector(setText:), text);
            void (^handler)(id, NSError *) =
                ^(id result, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (error) {
                        finish(nil, [NSString stringWithFormat:
                            @"%@ code=%ld",
                            error.domain ?: @"系统翻译失败",
                            (long)error.code],
                            STAppleErrorDetail(error));
                        return;
                    }
                    NSString *t = STAppleExtractTranslation(result);
                    NSString *trimmed = [t
                        stringByTrimmingCharactersInSet:
                            NSCharacterSet
                                .whitespaceAndNewlineCharacterSet];
                    if (trimmed.length) finish(t, nil, nil);
                    else finish(nil, [NSString stringWithFormat:
                        @"未返回译文(%@)",
                        result ? NSStringFromClass([result class])
                               : @"nil"], nil);
                });
            };
            ((void (*)(id, SEL, id))objc_msgSend)(request,
                @selector(setCompletionHandler:), handler);
            SEL dedicated =
                @selector(translate:useDedicatedTextMachPort:);
            if (useDedicated &&
                [translator respondsToSelector:dedicated]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                    translator, dedicated, request, YES);
            } else if ([translator respondsToSelector:
                           @selector(translate:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(
                    translator, @selector(translate:), request);
            } else if ([translator respondsToSelector:dedicated]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                    translator, dedicated, request, YES);
            } else {
                finish(nil, @"系统翻译入口不可用", nil);
                return;
            }
        } @catch (NSException *exception) {
            finish(nil, [NSString stringWithFormat:@"系统翻译异常 %@",
                         exception.name ?: @"?"],
                   [NSString stringWithFormat:@"exception %@ reason=%@",
                    exception.name ?: @"?", exception.reason ?: @"?"]);
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(waitSeconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            finish(nil, @"进程内超时", nil);
        });
    });
}


// 进程内轮试：locale 组合逐组试（首组等 4 秒冷启动，其后
// 1.5 秒/组，总预算 9.5 秒不超原生总限时）。只有错误码/
// 空结果才换下一组（配对被拒的形态）；超时/异常/框架不可用
// 是通道问题，换写法救不了，直接报。成功组缓存。
static void STAppleInProcessTranslate(NSString *text,
                                      STTranslateCompletion completion) {
    NSString *targetRaw = STAppleTargetLocaleId();
    NSString *targetNorm = STAppleNormalizedTarget(targetRaw);
    NSString *sourceId = STAppleSourceLocaleId(text, targetNorm);
    if (!sourceId.length) {
        completion(nil, @"无法判断源语言");
        return;
    }
    BOOL sameChinese =
        ([sourceId isEqualToString:@"zh_CN"] &&
         [targetNorm isEqualToString:@"zh-Hans"]) ||
        ([sourceId isEqualToString:@"zh_TW"] &&
         [targetNorm isEqualToString:@"zh-Hant"]);
    if ([sourceId isEqualToString:targetNorm] || sameChinese) {
        completion(text, nil);
        return;
    }
    NSArray<NSArray<NSString *> *> *combos =
        STAppleLocaleCombos(sourceId, targetRaw, targetNorm);
    NSDate *started = [NSDate date];
    __block void (^tryNext)(NSUInteger) = nil;
    void (^step)(NSUInteger) = ^(NSUInteger index) {
        if (index >= combos.count ||
            -started.timeIntervalSinceNow > 9.5) {
            completion(nil, [NSString stringWithFormat:
                @"已试%lu组locale均失败",
                (unsigned long)MIN(index, combos.count)]);
            return;
        }
        NSArray<NSString *> *pair = combos[index];
        STAppleInProcessAttempt(text, pair[0], pair[1], YES,
            index == 0 ? 4.0 : 1.5,
            ^(NSString *translated, NSString *reason) {
            NSString *trimmed = [translated
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length) {
                STAppleCacheCombo(pair[0], pair[1]);
                completion(translated, nil);
                return;
            }
            BOOL pairingSuspect =
                [reason containsString:@"code="] ||
                [reason hasPrefix:@"未返回译文"];
            STDiagLog([NSString stringWithFormat:
                @"apple in-process combo %lu/%lu %@->%@ fail %@%@",
                (unsigned long)(index + 1),
                (unsigned long)combos.count, pair[0], pair[1],
                reason ?: @"-",
                pairingSuspect ? @"" : @" (stop)"]);
            if (pairingSuspect && index + 1 < combos.count)
                tryNext(index + 1);
            else
                completion(nil, [NSString stringWithFormat:
                    @"%@（已试%lu组locale）", reason ?: @"失败",
                    (unsigned long)(index + 1)]);
        });
    };
    tryNext = step;
    STAppleKeepAlive(step);
    step(0);
}

// Apple Translate（原生）：宿主进程内与守护进程两路并行竞速，
// 任一先出译文即用，总限时 12 秒——超时/两路都失败把原因交
// 兜底链换下一条并提示，不干等串行三路（旧串行最长 54 秒）。
// 通道口径照 Clippa：translator 响应 dedicated selector 就走
// dedicated YES，否则 plain，只跑一路不叠加。code=11 历史上
// 宿主 dedicated/plain、守护三路都回过；守护 entitlements 已
// 补 mach-lookup exception（translationd）与 private.translation，
// 本服务即真机定案入口：日志 apple native in-process/daemon
// 两行看哪路通。completion 主线程回调。
static void STAppleNativeTranslate(NSString *text,
                                   STTranslateCompletion completion) {
    NSLock *lock = [NSLock new];
    __block BOOL finished = NO;
    __block NSString *inProcessReason = nil;
    __block NSString *daemonReason = nil;
    __block NSInteger failed = 0;
    void (^finish)(NSString *, NSString *) =
        ^(NSString *translated, NSString *reason) {
        [lock lock];
        if (finished) { [lock unlock]; return; }
        finished = YES;
        [lock unlock];
        STDiagLog([NSString stringWithFormat:
            @"apple native %@ in-process=%@ daemon=%@",
            translated.length ? @"ok" : @"fail",
            inProcessReason ?: @"-", daemonReason ?: @"-"]);
        STTranslateFinish(completion, translated, reason);
    };
    void (^failOne)(BOOL, NSString *) = ^(BOOL isDaemon, NSString *reason) {
        [lock lock];
        if (isDaemon) daemonReason = reason ?: @"未返回译文";
        else inProcessReason = reason ?: @"未返回译文";
        failed++;
        BOOL both = failed >= 2;
        NSString *bothReason = both ? [NSString stringWithFormat:
            @"Apple Translate（原生）失败：进程内 %@；守护 %@",
            inProcessReason ?: @"未返回译文",
            daemonReason ?: @"未返回译文"] : nil;
        [lock unlock];
        if (both) finish(nil, bothReason);
    };
    // 路一：宿主进程内（dedicated 通道，locale 组合轮试）。
    STAppleInProcessTranslate(text,
        ^(NSString *translated, NSString *reason) {
        NSString *trimmed = [translated
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) finish(translated, nil);
        else failOne(NO, reason);
    });
    // 路二：守护进程（clippad 同架构，entitlements 带
    // translationd mach-lookup exception），限时 11 秒。
    dispatch_async(STLocalQueue(), ^{
        __block NSString *result = nil;
        __block NSString *err = nil;
        STLocalRunSingleFlight(@"translate", &err, ^{
            NSData *payload =
                [text dataUsingEncoding:NSUTF8StringEncoding];
            NSString *raw = STDaemonRequestSync(@"translate",
                STAppleTargetLocaleId(), payload, @"txt", 11.0, &err);
            result = [raw stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (raw && !result.length && !err)
                err = @"未返回译文";
        });
        if (result.length) finish(result, nil);
        else failOne(YES, err);
    });
    // 总限时：到点未出译文按超时失败，兜底链换下一条并提示。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [lock lock];
        NSString *reason = [NSString stringWithFormat:
            @"Apple Translate（原生）超时（进程内 %@；守护 %@）",
            inProcessReason ?: @"未返回", daemonReason ?: @"未返回"];
        [lock unlock];
        finish(nil, reason);
    });
}

// 非系统翻译兜底链：选的那家失败（DeepL/Google 域名国内
// 不通或限流、百度/有道密钥或余额问题）自动换下一家，译文
// 照样出，失败原因随译文一起报（「xxx，已用腾讯翻译」），
// 不静默掩盖。顺序：选的服务 → DeepL → 有道翻译（免API，
// 网页版接口）→ Google → 腾讯翻译（已停服、只中英）→
// 百度（填了密钥才试）→ 有道（填了密钥才试）。系统翻译不在链内、也不走链：用户
// 选系统翻译就是要看系统本身行不行，失败直接报错（见上）。
// 全屏原位翻译例外：弹窗不回传译文贴不回去，夕熙定自动换
// 能译服务进本链（DeepL 为主，腾讯真机超时降为兜底），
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
        case STTranslateServiceTencent: return @"腾讯翻译（免API）";
        case STTranslateServiceYoudaoFree: return @"有道翻译（免API）";
        case STTranslateServiceAppleNative: return @"Apple Translate（原生）";
        default: return @"翻译服务";
    }
}

static BOOL STTranslateServiceUsable(STTranslateService service) {
    switch ((NSInteger)service) {
        case STTranslateServiceGoogle:
        case STTranslateServiceDeepL:
        case STTranslateServiceTencent: // 腾讯 TranSmart（已停服）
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
                           STTranslateCompletion completion) {
    switch ((NSInteger)service) {
        case STTranslateServiceGoogle: STGoogleTranslateRaw(text, completion); break;
        case STTranslateServiceYoudao: STYoudaoTranslateRaw(text, completion); break;
        case STTranslateServiceBaidu: STBaiduTranslateRaw(text, completion); break;
        case STTranslateServiceDeepL: STDeepLTranslateRaw(text, completion); break;
        case STTranslateServiceTencent: STTranSmartTranslateRaw(text, completion); break;
        case STTranslateServiceYoudaoFree: STYoudaoFreeTranslateRaw(text, completion); break;
        case STTranslateServiceAppleNative: STAppleNativeTranslate(text, completion); break;
        default:
            STTranslateFinish(completion, nil, @"翻译服务未开启，请在设置→翻译服务开启");
            break;
    }
}

static void STTranslateNonSystem(NSString *text,
                                 STTranslateService primary,
                                 BOOL bypassFailureCache,
                                 STTranslateCompletion completion) {
    if (!gSTTranslateServiceFailedAt)
        gSTTranslateServiceFailedAt = [NSMutableDictionary dictionary];
    NSArray<NSNumber *> *candidates = @[
        @(primary), @(STTranslateServiceDeepL),
        @(STTranslateServiceYoudaoFree), @(STTranslateServiceGoogle),
        @(STTranslateServiceTencent),
        @(STTranslateServiceBaidu), @(STTranslateServiceYoudao)];
    NSMutableArray<NSNumber *> *usable = [NSMutableArray array];
    for (NSNumber *candidate in candidates) {
        STTranslateService service = (STTranslateService)candidate.integerValue;
        if ([usable containsObject:candidate]) continue;
        // 主服务没填密钥也先试（失败原因要报「未填密钥」）；
        // 兜底的百度/有道没填密钥直接跳过，不浪费往返。
        if (service != primary && !STTranslateServiceUsable(service)) continue;
        [usable addObject:candidate];
    }
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    for (NSNumber *candidate in usable) {
        // 翻译测试入口不吃失败缓存：每次真试所选服务（原生
        // 失败第一次报、之后 120 秒被跳过且兜底成功不再报
        // 原因，主人以为不报错了）；普通翻译保留缓存。
        if (!bypassFailureCache) {
            NSDate *failedAt = gSTTranslateServiceFailedAt[candidate];
            if (failedAt && -failedAt.timeIntervalSinceNow < 120) continue;
        }
        [order addObject:candidate];
    }
    BOOL primarySkipped = ![order containsObject:@(primary)];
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
        STTranslateRaw(service, text,
            ^(NSString *translated, NSString *errorMessage) {
            STDiagLog([NSString stringWithFormat:
                @"translate %@ len=%lu %@",
                STTranslateServiceName(service),
                (unsigned long)text.length,
                translated.length ? @"ok"
                    : (errorMessage ?: @"fail")]);
            if (translated.length) {
                [gSTTranslateServiceFailedAt
                    removeObjectForKey:@(service)];
                if (service == primary || primarySkipped) {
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
                                  STTranslateCompletion completion);
static void STTranslateTextChunked(NSString *text,
                                   BOOL forceNonSystem,
                                   BOOL bypassFailureCache,
                                   STTranslateCompletion completion) {
    if (text.length <= 1200) {
        STTranslateTextSingle(text, forceNonSystem,
                              bypassFailureCache, completion);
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
                STTranslateTarget target = STTranslateTargetValue();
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
                              bypassFailureCache,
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
        // （DeepL→有道免API→Google→腾讯→百度/有道密钥）并
        // 提示原因。只影响本次全屏，不改设置里的选择。
        service = STTranslateServiceAppleNative;
    }
    if (service == STTranslateServiceOff) service = STTranslateServiceGoogle;
    STTranslateNonSystem(text, service, bypassFailureCache, completion);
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
static void STTranslateTextInternal(NSString *text,
                                    BOOL forceNonSystem,
                                    BOOL bypassFailureCache,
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
    if (lines.count < 2 || nonEmpty < 2) {
        STTranslateTextChunked(normalized, forceNonSystem,
                               bypassFailureCache, completion);
        return;
    }
    // 切块：连续行累计约 1000 字一块，单行超长自成一块
    // （块内逐行时再走 Chunked 切句）。
    NSMutableArray<NSArray<NSNumber *> *> *chunks =
        [NSMutableArray array];
    NSMutableArray<NSNumber *> *chunk = [NSMutableArray array];
    NSUInteger chunkLen = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        if (chunk.count && chunkLen + lines[i].length > 1000) {
            [chunks addObject:[chunk copy]];
            chunk = [NSMutableArray array];
            chunkLen = 0;
        }
        [chunk addObject:@(i)];
        chunkLen += lines[i].length + 1;
    }
    if (chunk.count) [chunks addObject:[chunk copy]];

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
                                   bypassFailureCache,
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
            forceNonSystem, bypassFailureCache,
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
    STTranslateTextInternal(text, NO, NO, completion);
}

// 设置页翻译测试专用：不吃 120 秒失败缓存，每次真试所选
// 服务、失败原因每次都随兜底译文报出；普通翻译走上面
// STTranslateText 保留缓存（全屏逐段不重复干等）。
void STTranslateTextForTest(NSString *text,
                            STTranslateCompletion completion) {
    STTranslateTextInternal(text, NO, YES, completion);
}

// 全屏原位翻译：见头文件。系统翻译自动换非系统兜底链拿回
// 译文贴回原文位置（含逐行对齐/逐段补译同一口径），其它
// 服务与 STTranslateText 一致。
void STTranslateTextInPlace(NSString *text,
                            STTranslateCompletion completion) {
    STTranslateTextInternal(text, YES, NO, completion);
}
