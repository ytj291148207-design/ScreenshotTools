// stocrtool：独立进程 Vision OCR（学 Snapper3 snapper3ocrd）。
// SpringBoard 内跑 Vision 会在 ANE 模型 dealloc 时信号量崩溃进安全
// 模式（.ips 实证），故识别全部在本工具进程内完成；本进程崩溃不
// 影响 SpringBoard。用法：stocrtool <image.png> <lang1,lang2> <result.txt>
// 成功（包括未识别到文字）写 result.txt 并 exit 0；失败 exit 非 0。
#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <unistd.h>
#import <stdio.h>

static void STToolWriteResult(NSString *path, NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    [data writeToFile:path atomically:YES];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 4) return 2;
        NSString *imagePath = [NSString stringWithUTF8String:argv[1]];
        NSString *languageArg = [NSString stringWithUTF8String:argv[2]];
        NSString *resultPath = [NSString stringWithUTF8String:argv[3]];
        if (!imagePath.length || !resultPath.length) return 2;

        CGImageRef cgImage = NULL;
        NSURL *url = [NSURL fileURLWithPath:imagePath];
        CGImageSourceRef source = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)url, NULL);
        if (source) {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, NULL);
            CFRelease(source);
        }
        if (!cgImage) return 3;

        NSArray<NSString *> *wanted = [languageArg componentsSeparatedByString:@","];
        if (!wanted.count || !wanted.firstObject.length)
            wanted = @[@"zh-Hans", @"en-US"];

        BOOL rev3 = [NSProcessInfo.processInfo
            isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
        NSInteger revision = rev3
            ? (NSInteger)VNRecognizeTextRequestRevision3
            : (NSInteger)VNRecognizeTextRequestRevision2;

        // 语言与支持表前缀匹配，取支持表原样字符串；中文只用单语言
        // （多语言列表会让中文被英文模型抢走变拉丁乱码）。
        NSArray<NSString *> *supported = nil;
        if ([VNRecognizeTextRequest respondsToSelector:
                @selector(supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:)])
            supported = [VNRecognizeTextRequest
                supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
                revision:(NSUInteger)revision error:nil];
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
        NSArray<NSString *> *primary = (chinese && languages.count > 1)
            ? @[languages.firstObject] : languages;

        VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.revision = (NSUInteger)revision;
        if ([request respondsToSelector:@selector(setAutomaticallyDetectsLanguage:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
                @selector(setAutomaticallyDetectsLanguage:), NO);
        request.recognitionLanguages = primary;
        request.usesLanguageCorrection = YES;
        // Snapper 守护进程同款，最后设置（改 revision/语言可能重置）。
        if ([request respondsToSelector:@selector(setPreferBackgroundProcessing:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
                @selector(setPreferBackgroundProcessing:), YES);
        if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
                @selector(setUsesCPUOnly:), YES);

        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
            initWithCGImage:cgImage
                orientation:kCGImagePropertyOrientationUp options:@{}];
        NSError *performError = nil;
        BOOL performed = NO;
        @try {
            performed = [handler performRequests:@[request] error:&performError];
        } @catch (NSException *exception) {
            performed = NO;
        }
        if (!performed) {
            CGImageRelease(cgImage);
            return 4;
        }

        NSMutableArray<VNRecognizedTextObservation *> *obsList =
            [NSMutableArray array];
        for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
            VNRecognizedText *top = [obs topCandidates:1].firstObject;
            if (top.string.length && top.confidence >= 0.25)
                [obsList addObject:obs];
        }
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
        STToolWriteResult(resultPath,
                          [lines componentsJoinedByString:@"\n"]);
        // 直接 _exit：不走 Vision/ANE 对象 dealloc（崩溃点），
        // 结果已落盘，退出码干净。
        fflush(NULL);
        _exit(0);
    }
}
