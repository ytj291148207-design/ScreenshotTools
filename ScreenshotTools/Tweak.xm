#import "STShared.h"
#import "STAlbumSaver.h"
#import "STWatermark.h"
#import "STFrame.h"
#import "STLongStitch.h"
#import "STRecord.h"
#import "STEditor.h"
#import "STLiveRecord.h"
#import <CoreMedia/CoreMedia.h>
#import <objc/message.h>
#import <Photos/Photos.h>
#include <errno.h>
#include <stdlib.h>

static NSArray *gSTSavedPasteboardItems;
static NSUInteger gSTPasteboardRestoreGen = 0;

static void STRestorePasteboardItemsIfNeeded(void) {
    if (!gSTSavedPasteboardItems) return;
    NSArray *items = gSTSavedPasteboardItems;
    gSTSavedPasteboardItems = nil;
    @try { [UIPasteboard generalPasteboard].items = items; } @catch (__unused NSException *e) {}
}

static void STEditClosedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        STRestorePasteboardItemsIfNeeded();
    });
}

@interface SSSScreenshot : NSObject
@property (nonatomic, readonly) UIImage *backingImage;
- (void)requestImageInTransition:(BOOL)transition withBlock:(void (^)(id value))block;
@end
@interface SSSScreenshotsViewController : UIViewController
@property (nonatomic, readonly) NSArray<SSSScreenshot *> *visibleScreenshots;
@property (nonatomic, readonly) SSSScreenshot *currentScreenshot;
@end

// UIKit properties and operation state are confined to the main queue.
@interface STScreenshotManager : NSObject
@property (nonatomic, weak) SSSScreenshotsViewController *editor;
@property (nonatomic) NSUInteger job;
@property (nonatomic) BOOL busy;
@property (nonatomic) STFrameKind frameKind;
@property (nonatomic) NSInteger action; // 0 frame, 1 side-by-side, 2 long screenshot
@property (nonatomic) NSUInteger longShotCount;
@property (nonatomic) NSInteger actionRetry;
@property (nonatomic, copy) NSArray<UIImage *> *sourceImagesForDelete;
@property (nonatomic) CFTimeInterval lastScreenshotBindTime;
@property (nonatomic, weak) SSSScreenshot *latestBoundScreenshot;
@property (nonatomic, weak) SSSScreenshot *previousCurrentScreenshot;
@property (nonatomic, copy) NSArray<SSSScreenshot *> *knownVisibleScreenshots;
@property (nonatomic, copy) NSArray<SSSScreenshot *> *actionScreenshots;

- (void)refreshScreenshotBinding:(SSSScreenshotsViewController *)editor;
+ (instancetype)shared;
- (void)performAction:(NSInteger)action;
- (void)presentEditorWithImage:(UIImage *)image;
- (UIImage *)composeAll:(NSArray<UIImage *> *)images;
- (UIImage *)deviceFrame:(UIImage *)image;
- (void)save:(UIImage *)image job:(NSUInteger)job;
- (void)presentDeletePromptWithFingerprints:(NSArray<NSData *> *)fingerprints savedKey:(CFStringRef)savedKey;
@end

static UIImage *STOriginal(id value) {
    if ([value isKindOfClass:NSData.class]) value = [UIImage imageWithData:value scale:1];
    if ([value isKindOfClass:UIImage.class] && [(UIImage *)value CGImage]) return value;
    if (value && [value respondsToSelector:NSSelectorFromString(@"backingImage")]) {
        @try { id inner = [value valueForKey:@"backingImage"]; return STOriginal(inner); } @catch (__unused NSException *e) {}
    }
    return nil;
}

static void STCaptureLatestSourceAssetID(void) {
    PHFetchOptions *options=[PHFetchOptions new];
    options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit=20;
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-600.0];
    NSString *fallback=nil;
    for(PHAsset *asset in result) {
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        if(!fallback) fallback=asset.localIdentifier;
        if((asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) != 0) {
            STWriteSourceAssetIdentifiers(@[asset.localIdentifier]);
            NSLog(@"[ScreenshotTools] pre-captured screenshot assetID=%@", asset.localIdentifier);
            return;
        }
    }
    if(fallback.length) {
        STWriteSourceAssetIdentifiers(@[fallback]);
        NSLog(@"[ScreenshotTools] pre-captured recent image assetID=%@", fallback);
    } else {
        NSLog(@"[ScreenshotTools] pre-capture found no recent image asset");
    }
}

static UIImage *STShotFallbackImage(id shot) {
    if (!shot) return nil;
    NSArray<NSString *> *names = @[@"backingImage", @"image", @"previewImage", @"snapshotImage", @"fullImage"];
    for (NSString *name in names) {
        SEL sel = NSSelectorFromString(name);
        if (![shot respondsToSelector:sel]) continue;
        @try {
            id value = [shot valueForKey:name];
            UIImage *image = STOriginal(value);
            if (image) return image;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

static void STRequest(SSSScreenshot *shot, void (^finish)(UIImage *)) {
    if (!shot) { if (finish) finish(nil); return; }
    if (![shot respondsToSelector:@selector(requestImageInTransition:withBlock:)]) {
        if (finish) finish(STShotFallbackImage(shot));
        return;
    }
    __block BOOL delivered = NO;
    __block NSInteger attempts = 0;
    void (^deliver)(UIImage *) = ^(UIImage *image) {
        if (delivered || !image) return;
        delivered = YES;
        if (finish) finish(image);
    };
    __block NSInteger watchdogAttempts = 0;
    __block void (^watchdog)(void);
    watchdog = ^{
        if (delivered) return;
        UIImage *fallback = STShotFallbackImage(shot);
        if (fallback) { deliver(fallback); return; }
        watchdogAttempts++;
        if (watchdogAttempts < 3) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), watchdog);
            return;
        }
        delivered = YES;
        if (finish) finish(nil);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), watchdog);
    __block void (^requestOnce)(void);
    requestOnce = ^{
        attempts++;
        BOOL transition = attempts > 1;
        [shot requestImageInTransition:transition withBlock:^(id value) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (delivered) return;
                UIImage *image = STOriginal(value);
                if (!image) image = STShotFallbackImage(shot);
                if (image) { deliver(image); return; }
                if (attempts < 3) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), requestOnce);
                }
            });
        }];
    };
    requestOnce();
}

static UIWindow *gSTDeletePromptWindow = nil;
static UIViewController *gSTDeletePromptRoot = nil;
static UIAlertController *gSTDeletePromptAlert = nil;
static BOOL gSTDeletePromptPresented = NO;        // 本进程询问弹窗已显示
static BOOL gSTDeletePromptFallbackPosted = NO;   // 已交 SpringBoard 兜底弹窗

static void STCloseDeletePromptWindow(UIAlertController *alert) {
    UIViewController *root = gSTDeletePromptRoot;
    UIWindow *window = gSTDeletePromptWindow;
    gSTDeletePromptRoot = nil;
    gSTDeletePromptWindow = nil;
    gSTDeletePromptAlert = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIViewController *presenter = alert.presentingViewController ?: root;
            [presenter dismissViewControllerAnimated:NO completion:nil];
        } @catch (__unused NSException *e) {}
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            window.hidden = YES;
        });
    });
}

@implementation STScreenshotManager
+ (instancetype)shared {
    static STScreenshotManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [STScreenshotManager new]; });
    return manager;
}
- (void)finish:(NSUInteger)job result:(CFStringRef)result {
    if (job != self.job || !self.busy) return;
    self.busy = NO;
    // 释放本次操作持有的截屏模型与原图：截图服务进程常驻，否则内存会一直残留。
    self.actionScreenshots = nil;
    self.sourceImagesForDelete = nil;
    self.knownVisibleScreenshots = nil;
    STPost(result);
}
- (void)refreshScreenshotBinding:(SSSScreenshotsViewController *)editor {
    if (!editor) return;
    self.editor = editor;
    NSArray<SSSScreenshot *> *visible = [editor respondsToSelector:@selector(visibleScreenshots)] ? editor.visibleScreenshots : nil;
    if (![visible isKindOfClass:NSArray.class]) visible = @[];
    SSSScreenshot *current = [editor respondsToSelector:@selector(currentScreenshot)] ? editor.currentScreenshot : nil;
    SSSScreenshot *newlyAdded = nil;
    for (SSSScreenshot *shot in visible) {
        if (![self.knownVisibleScreenshots containsObject:shot]) newlyAdded = shot;
    }
    BOOL recentBind = self.lastScreenshotBindTime > 0 && (CACurrentMediaTime() - self.lastScreenshotBindTime) < 2.0;
    if (newlyAdded) self.latestBoundScreenshot = newlyAdded;
    else if (current && [visible containsObject:current]) {
        BOOL latestStillVisible = self.latestBoundScreenshot && [visible containsObject:self.latestBoundScreenshot];
        if (!recentBind || !latestStillVisible || current == self.latestBoundScreenshot) self.latestBoundScreenshot = current;
    } else if (!self.latestBoundScreenshot || ![visible containsObject:self.latestBoundScreenshot]) {
        self.latestBoundScreenshot = visible.lastObject;
    }
    if (current && [visible containsObject:current]) self.previousCurrentScreenshot = current;
    self.knownVisibleScreenshots = [visible copy];
    self.lastScreenshotBindTime = CACurrentMediaTime();
}
- (void)performAction:(NSInteger)action {
    if (self.busy) { STPost(ST_BUSY); return; }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    BOOL frame = action == 0;
    BOOL edit = action == 3;
    CFStringRef key = frame ? ST_FRAME_KEY : action == 2 ? ST_LONG_KEY : ST_EDIT_KEY;
    if (!STEnabled(key)) return;
    SSSScreenshotsViewController *editor = self.editor;
    if (!editor || !editor.viewIfLoaded.window) { STPost(ST_NO_IMAGE); return; }
    [self refreshScreenshotBinding:editor];
    NSArray *shots = [editor respondsToSelector:@selector(visibleScreenshots)] ? [editor.visibleScreenshots copy] : nil;
    if (![shots isKindOfClass:NSArray.class]) shots = nil;
    if (frame || edit) {
        id current = [editor respondsToSelector:@selector(currentScreenshot)] ? editor.currentScreenshot : nil;
        // The system updates currentScreenshot a beat after the preview is inserted.
        // Immediately after capture, prefer the newest visible model we bound to.
        SSSScreenshot *latest = self.latestBoundScreenshot;
        BOOL justCaptured = self.lastScreenshotBindTime > 0 && (CACurrentMediaTime() - self.lastScreenshotBindTime) < 2.0;
        SSSScreenshot *mostRecentVisible = shots.lastObject;
        if (justCaptured && latest && [shots containsObject:latest]) current = latest;
        else if (!current || ![shots containsObject:current]) current = mostRecentVisible;
        if (!current) current = mostRecentVisible;
        if (!current) { STPost(ST_NO_IMAGE); return; }
        shots = @[current];
    } else {
        if (shots.count < 2) {
            // The second screenshot preview is inserted a beat after capture.
            if (self.actionRetry < 10) {
                self.actionRetry += 1;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self performAction:action];
                });
                return;
            }
            self.actionRetry = 0;
            STPost(ST_NEED_TWO);
            return;
        }
        self.actionRetry = 0;
        // Pin this exact preview queue; later PhotoKit changes cannot affect the action.
        self.actionScreenshots = [shots copy];
    }
    if (frame || edit) self.actionScreenshots = [shots copy];
    // Pin one complete snapshot at tap time. Never infer a built-in request
    // from a missing preference, an unreadable library, or failed decoding.
    STActiveFrame *selection = nil;
    if (frame) {
        NSError *error = nil;
        selection = [STActiveFrame openWithError:&error];
        if (!selection && error.code == ENOENT) {
            // First use / nothing chosen yet: the built-in frame is the default.
            STSetSelectedFrame(ST_BUILTIN_ID, NULL);
            error = nil;
            selection = [STActiveFrame openWithError:&error];
        }
        if (!selection) {
            NSLog(@"[ScreenshotTools] Cannot open active frame: %ld", (long)error.code);
            STPost(error.code == ENOENT ? ST_NO_FRAME : error.code == EBADMSG ? ST_BAD_FRAME : ST_FRAME_DENIED);
            return;
        }
    }
    self.busy = YES;
    // Clear stale image fingerprints but deliberately preserve the PhotoKit
    // localIdentifier captured when this screenshot preview appeared. This is
    // the identity of the screenshot the user is about to frame.
    STClearSourceFingerprintsOnly();
    // 套壳动作总是记录原图像素：是否询问/删除由保存完成后的开关判断，
    // 不再依赖截图服务能否读到 CFPreferences（沙盒内可能读不到，导致此前全部静默失效）。
    if (action == 0) STClearSourceAssetIdentifiersOnly();
    self.sourceImagesForDelete = nil;
    self.frameKind = selection.kind;
    self.action = action;
    NSUInteger job = ++self.job;
    __block NSUInteger remaining = shots.count;
    NSMutableArray *images = [NSMutableArray arrayWithCapacity:shots.count];
    for (NSUInteger i = 0; i < shots.count; i++) [images addObject:NSNull.null];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (remaining) [self finish:job result:ST_NO_IMAGE];
    });
    NSArray<SSSScreenshot *> *pinnedShots = self.actionScreenshots ?: shots;
    for (NSUInteger i = 0; i < pinnedShots.count; i++) {
        STRequest(pinnedShots[i], ^(UIImage *image) {
            if (job != self.job || !self.busy) return;
            if (!image) { [self finish:job result:ST_NO_IMAGE]; return; }
            images[i] = image;
            if (--remaining) return;
            // Persist the exact pixels of the selected source screenshot immediately.
            // SpringBoard resolves these against the recent PhotoKit screenshots
            // before the framed output is written, then deletes the resolved localID.
            if (action == 0) {
                // 保存本次套壳的原图指纹，供询问/自动删除使用。
                STWriteSourceFingerprints(@[images[i]]);
                STPost(ST_PREPARE_AUTO_DELETE);
            }
            // Keep the captured preview images in memory; do not consult the photo library.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    if (action == 3) {
                        // Keep the exact source screenshot fingerprint alive while
                        // the editor window is open. The editor may be launched
                        // after the preview is dismissed, so it must not depend on
                        // a stale/cleared exchange file from an earlier action.
                        STWriteSourceFingerprints(@[images[0]]);
                        self.sourceImagesForDelete = @[images[0]];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            self.busy = NO;
                            [self presentEditorWithImage:images[0]];
                            // 原图已写入 transfer 文件/剪贴板，这里不再保留原图与截屏模型。
                            self.sourceImagesForDelete = nil;
                            self.actionScreenshots = nil;
                            self.knownVisibleScreenshots = nil;
                        });
                        return;
                    }
                    UIImage *output = nil;
                    NSUInteger usedShots = 0;
                    NSUInteger usedStart = 0;
                    // 水印按功能分别开关：套壳 / 拼图 / 长截图（录屏套壳在 STRecord 里判断）。
                    BOOL watermarkAllowed = NO;
                    if (STWatermarkShotEnabled()) {
                        if (action == 0) watermarkAllowed = STWatermarkFrameEnabled();
                        else if (action == 1) watermarkAllowed = STWatermarkPairEnabled();
                        else if (action == 2) watermarkAllowed = STWatermarkLongEnabled();
                    }
                    UIImage *watermarkImage = (watermarkAllowed && STWatermarkReady()) ? STWatermarkLoadImage() : nil;
                    BOOL watermarkAfter = STWatermarkModeValue() == STWatermarkModeAfterFrame;
                    {
                        NSString *wmDiag = [NSString stringWithFormat:@"action=%ld shot=%d frame=%d pair=%d long=%d allowed=%d ready=%d img=%d mode=%ld blend=%ld op=%d%% blur=%d%%",
                                            (long)action, STWatermarkShotEnabled(), STWatermarkFrameEnabled(), STWatermarkPairEnabled(), STWatermarkLongEnabled(),
                                            watermarkAllowed, STWatermarkReady(), watermarkImage != nil,
                                            (long)STWatermarkModeValue(), (long)STWatermarkBlendModeValue(),
                                            (int)round(STWatermarkOpacityValue() * 100.0), (int)round(STWatermarkBlurValue())];
                        STWatermarkDebugWrite(wmDiag);
                        NSString *wmdName = [NSString stringWithFormat:@"com.netskao.screenshottools.wmd.%d.%d.%d.%d.%d.%d.%d.%ld.%ld.%d.%d",
                                            STWatermarkShotEnabled(), STWatermarkFrameEnabled(), STWatermarkPairEnabled(), STWatermarkLongEnabled(),
                                            watermarkAllowed, STWatermarkReady(), watermarkImage != nil,
                                            (long)STWatermarkModeValue(), (long)STWatermarkBlendModeValue(),
                                            (int)round(STWatermarkOpacityValue() * 100.0), (int)round(STWatermarkBlurValue())];
                        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)wmdName, NULL, NULL, YES);
                    }
                    if (action == 1) {
                        NSArray<UIImage *> *pairImages = images;
                        if (watermarkImage && !watermarkAfter) {
                            NSMutableArray<UIImage *> *marked = [NSMutableArray arrayWithCapacity:images.count];
                            for (UIImage *shotImage in images) {
                                UIImage *item = STWatermarkApplyToImage(shotImage, watermarkImage) ?: shotImage;
                                [marked addObject:item];
                            }
                            pairImages = marked;
                        }
                        if (STEnabled(ST_PAIR_FRAME_KEY)) {
                            NSMutableArray<UIImage *> *framed = [NSMutableArray arrayWithCapacity:pairImages.count];
                            CFStringRef frameError = nil;
                            for (UIImage *shotImage in pairImages) {
                                STActiveFrame *sel = [STActiveFrame openWithError:NULL];
                                if (!sel) { frameError = ST_NO_FRAME; break; }
                                UIImage *decorated = nil;
                                if (sel.kind == STFrameCustom) decorated = [sel applyOnce:shotImage];
                                else if (sel.kind == STFrameBuiltin) decorated = STApplyBuiltinDeviceFrame(shotImage);
                                if (!decorated) { frameError = ST_BAD_FRAME; break; }
                                [framed addObject:decorated];
                            }
                            if (frameError) {
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    [self finish:job result:frameError];
                                });
                                return;
                            }
                            pairImages = framed;
                        }
                        output = [self composeAll:pairImages];
                        if (output && watermarkImage && watermarkAfter) output = STWatermarkApplyToImage(output, watermarkImage) ?: output;
                    }
                    else if (action == 2) {
                        STResetLongStitchState();
                        NSUInteger count = images.count;
                        UIImage *acc = images.firstObject;
                        for (NSUInteger i = 1; i < count && acc; i++) {
                            acc = STStitchLongScreenshot(acc, images[i]);
                        }
                        if (acc && count >= 2) {
                            UIImage *marked = watermarkImage ? STWatermarkApplyToImage(acc, watermarkImage) : nil;
                            output = marked ?: acc;
                            usedShots = count;
                            usedStart = 0;
                        }
                    }
                    else {
                        UIImage *baseImage = images[0];
                        if (watermarkImage && !watermarkAfter) baseImage = STWatermarkApplyToImage(baseImage, watermarkImage) ?: baseImage;
                        if (selection.kind == STFrameCustom) output = [selection applyOnce:baseImage];
                        else if (selection.kind == STFrameBuiltin) output = STApplyBuiltinDeviceFrame(baseImage);
                        if (output && watermarkImage && watermarkAfter) output = STWatermarkApplyToImage(output, watermarkImage) ?: output;
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!output) {
                            if (action == 2) [self finish:job result:ST_NO_OVERLAP];
                            else [self finish:job result:selection ? ST_BAD_FRAME : ST_FAILED];
                        } else {
                            self.longShotCount = action == 2 ? usedShots : 0;
                            if(action==2 && usedShots>=2 && usedStart+usedShots<=images.count){
                                NSRange usedRange=NSMakeRange(usedStart,usedShots);
                                self.sourceImagesForDelete=[images subarrayWithRange:usedRange];
                            } else if(action==1) {
                                self.sourceImagesForDelete=[images copy];
                            } else {
                                self.sourceImagesForDelete=nil;
                                if (action == 0) {
                                    // 套壳原图始终保留在内存里交给 writeAsset 判断询问/删除。
                                    STClearSourceFingerprintsOnly();
                                    self.sourceImagesForDelete = @[images[0]];
                                } else {
                                    STClearSourceFingerprints();
                                }
                            }
                            [self save:output job:job];
                        }
                    });
                }
            });
        });
    }
}
- (void)presentEditorWithImage:(UIImage *)image {
    SSSScreenshotsViewController *presenter = self.editor;
    if (!image) return;
    NSData *png = UIImagePNGRepresentation(image);
    NSString *transferPath = STEditorTransferPaths().firstObject;
    NSString *transferDir = transferPath.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:transferDir withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:transferPath error:nil];
    BOOL saved = png.length && [png writeToFile:transferPath atomically:YES];
    if (saved) {
        // A file handoff is deterministic; UIPasteboard may still serve the prior screenshot.
        STPost(ST_HIDE);
        STPost(ST_EDIT_SHOW);
        return;
    }
    UIPasteboard *pasteboard = UIPasteboard.generalPasteboard;
    if (png.length) {
        gSTSavedPasteboardItems = [pasteboard.items copy];
        NSUInteger gen = ++gSTPasteboardRestoreGen;
        // 兜底：编辑器没打开/没收到关闭通知时，45 秒后也恢复并释放暂存的剪贴板内容。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gen == gSTPasteboardRestoreGen) STRestorePasteboardItemsIfNeeded();
        });
        [pasteboard setData:png forPasteboardType:@"public.png"];
        STPost(ST_HIDE);
        STPost(ST_EDIT_SHOW);
        return;
    }
    if (!presenter) return;
    STEditorViewController *vc = [[STEditorViewController alloc] initWithImage:image completion:^{
        STPost(ST_SHOW);
    }];
    STPost(ST_HIDE);
    [presenter presentViewController:vc animated:YES completion:nil];
}
- (UIImage *)composeAll:(NSArray<UIImage *> *)images {
    NSUInteger count = images.count;
    if (count < 2 || count > 64) return nil;
    CGFloat *heights = (CGFloat *)calloc(count, sizeof(CGFloat));
    CGFloat *widths = (CGFloat *)calloc(count, sizeof(CGFloat));
    if (!heights || !widths) { free(heights); free(widths); return nil; }
    CGFloat totalWidth = 0, height = 0;
    for (NSUInteger i = 0; i < count; i++) {
        UIImage *image = images[i];
        if (![image isKindOfClass:UIImage.class] || !image.CGImage) {
            free(heights); free(widths); return nil;
        }
        CGFloat scale = MAX(image.scale, 1);
        CGFloat h = image.size.height * scale;
        CGFloat w = h * (image.size.width / MAX(image.size.height, 1));
        heights[i] = h; widths[i] = w;
        totalWidth += w;
        height = MAX(height, h);
    }
    if (totalWidth <= 0 || height <= 0) {
        free(heights); free(widths); return nil;
    }
    CGFloat fitScale = 1.0;
    if (totalWidth * height > 24000000.0) fitScale = sqrt(24000000.0 / (totalWidth * height));
    if (totalWidth * fitScale > 16000.0) fitScale = MIN(fitScale, 16000.0 / totalWidth);
    if (height * fitScale > 16000.0) fitScale = MIN(fitScale, 16000.0 / height);
    if (fitScale <= 0) { free(heights); free(widths); return nil; }
    CGSize size = CGSizeMake(ceil(totalWidth * fitScale), ceil(height * fitScale));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    format.scale = 1; format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *result = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [[UIColor whiteColor] setFill]; CGContextFillRect(context.CGContext, (CGRect){CGPointZero, size});
        CGFloat x = 0;
        CGFloat outH = height * fitScale;
        for (NSUInteger i = 0; i < count; i++) {
            CGFloat w = widths[i] * fitScale, h = heights[i] * fitScale;
            [images[i] drawInRect:CGRectMake(x, (outH - h) / 2, w, h)];
            x += w;
        }
    }];
    free(heights); free(widths);
    return result;
}
- (UIImage *)deviceFrame:(UIImage *)image {
    if (!image.CGImage) return nil;
    UIImage *source = [UIImage imageWithCGImage:image.CGImage scale:1 orientation:image.imageOrientation];
    CGFloat w = source.size.width, h = source.size.height;
    if (w <= 0 || h <= 0) return nil;
    CGFloat unit = MIN(w,h) / 390.0;
    CGFloat bezel = ceil(unit * 13), gap = ceil(unit * 29), inset = bezel + gap;
    CGSize size = CGSizeMake(w + 2 * inset, h + 2 * inset);
    if (size.width * size.height > 24000000 || MAX(size.width,size.height) > 16000) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        [[UIColor colorWithRed:0.93 green:0.94 blue:0.96 alpha:1] setFill];
        CGContextFillRect(cg, (CGRect){CGPointZero,size});
        CGRect screen = CGRectMake(inset, inset, w, h);
        CGRect body = CGRectInset(screen, -bezel, -bezel);
        CGFloat radius = 38 * unit;
        UIBezierPath *rim = [UIBezierPath bezierPathWithRoundedRect:body cornerRadius:radius + bezel];
        CGContextSaveGState(cg);
        CGContextSetShadowWithColor(cg, CGSizeMake(0,unit*8), unit*15, [UIColor colorWithWhite:0 alpha:0.27].CGColor);
        [[UIColor colorWithWhite:0.16 alpha:1] setFill];
        [rim fill];
        CGContextRestoreGState(cg);
        // Design the side buttons and speaker in portrait coordinates, then rotate
        // just the hardware for a landscape screenshot. Keep screen pixels upright.
        CGContextSaveGState(cg);
        if (w > h) {
            CGContextTranslateCTM(cg, 0, size.height);
            CGContextRotateCTM(cg, -M_PI_2);
        }
        CGFloat outerWidth = MIN(size.width,size.height), length = MAX(w,h);
        CGFloat offsets[] = {0.16, 0.25, 0.34, 0.27};
        CGFloat lengths[] = {0.045, 0.072, 0.072, 0.11};
        [[UIColor colorWithWhite:0.24 alpha:1] setFill];
        for (int i=0; i<4; i++) {
            CGFloat x = i == 3 ? outerWidth-gap-unit : gap-3*unit;
            CGRect key = CGRectMake(x, inset+offsets[i]*length, 4*unit, lengths[i]*length);
            [[UIBezierPath bezierPathWithRoundedRect:key cornerRadius:unit*1.6] fill];
        }
        CGContextRestoreGState(cg);
        for (int i=1; i<=3; i++) {
            CGFloat d = unit*i;
            [[UIColor colorWithWhite:i==1 ? 0.60 : (i==2 ? 0.32 : 0.035) alpha:1] setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectInset(body,d,d) cornerRadius:radius+bezel-d] fill];
        }
        CGRect speaker = w > h ? CGRectMake(gap+unit*5, size.height/2-26*unit, 2*unit, 52*unit)
                               : CGRectMake(size.width/2-26*unit, gap+unit*5, 52*unit, 2*unit);
        [[UIColor colorWithWhite:0.22 alpha:1] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:speaker cornerRadius:unit] fill];
        [[UIBezierPath bezierPathWithRoundedRect:screen cornerRadius:radius] addClip];
        [source drawInRect:screen];
    }];
}
- (void)save:(UIImage *)image job:(NSUInteger)job {
    // Save a new asset, never modify the system screenshot. Do not pass a UIImage
    // to registerImageForPersistable: (it expects a screenshot model, not pixels).
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusNotDetermined &&
        [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus choice) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (choice == PHAuthorizationStatusAuthorized || choice == PHAuthorizationStatusLimited) {
                    [self writeAsset:image job:job];
                } else [self finish:job result:ST_NO_ACCESS];
            });
        }];
    } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        [self writeAsset:image job:job];
    } else [self finish:job result:ST_NO_ACCESS];
}
- (void)writeAsset:(UIImage *)image job:(NSUInteger)job {
    // 所有“是否询问/静默删除原图”的判断都交给 SpringBoard（那里读开关最可靠）：
    // 保存成功后发已保存事件（拼接/长截图附带张数），由 SpringBoard 决定弹询问或静默删除。
    void (^finish)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!success) NSLog(@"[ScreenshotTools] PhotoKit %@ %ld", error.domain, (long)error.code);
            CFStringRef saved = self.action == 2 ? ST_LONG_SAVED :
                                self.action == 1 ? ST_PAIR_SAVED :
                                self.frameKind == STFrameCustom ? ST_CUSTOM_SAVED :
                                self.frameKind == STFrameBuiltin ? ST_BUILTIN_SAVED : ST_SAVED;
            if (success && (self.action == 1 || self.action == 2)) {
                NSUInteger count = self.sourceImagesForDelete.count;
                if (count >= 2 && count <= 12) {
                    NSString *name = [NSString stringWithFormat:@"com.netskao.screenshottools.saved.%@.%lu",
                                      self.action == 1 ? @"pair" : @"long", (unsigned long)count];
                    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                         (__bridge CFStringRef)name, NULL, NULL, YES);
                }
            }
            [self finish:job result:success ? saved : ST_FAILED];
        });
    };
    // Save into the 截屏工具 album with continuous kind-specific names:
    // 套壳 tk-n.png / 拼图 pt-n.png / 长截图 cjt-n.png.
    NSString *prefix = self.action == 2 ? @"cjt" : (self.action == 1 ? @"pt" : @"tk");
    STSaveImageToAlbum(image, prefix, finish);
}
- (void)presentDeletePromptWithFingerprints:(NSArray<NSData *> *)fingerprints savedKey:(CFStringRef)savedKey {
    if (fingerprints.count < 1) return;
    BOOL singleSource = fingerprints.count == 1;
    CFStringRef savedName = savedKey ?: ST_PAIR_SAVED;
    NSString *promptMessage = singleSource ? @"是否删除这张原截图？"
        : [NSString stringWithFormat:@"是否删除本次使用的 %lu 张原截图？", (unsigned long)fingerprints.count];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图已保存"
                                                                       message:promptMessage
                                                                preferredStyle:UIAlertControllerStyleAlert];
        void (^finish)(void) = ^{
            STPost(ST_HIDE);
            STPost(savedName);
        };
        [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
            STClearSourceFingerprints();
            STCloseDeletePromptWindow(alert);
            finish();
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            STDeleteSourceFingerprints(fingerprints, ^(BOOL ok, NSString *message) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (ok) {
                        STCloseDeletePromptWindow(alert);
                        finish();
                        return;
                    }
                    @try {
                        UIViewController *again = gSTDeletePromptRoot;
                        if (again && again.viewIfLoaded && again.viewIfLoaded.window) {
                            UIAlertController *fail = [UIAlertController alertControllerWithTitle:@"无法删除原图" message:message preferredStyle:UIAlertControllerStyleAlert];
                            [fail addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                                STCloseDeletePromptWindow(fail);
                                if (singleSource) STPost(ST_AUTO_DELETE);   // 交给 SpringBoard 再试一次
                                finish();
                            }]];
                            [again presentViewController:fail animated:YES completion:nil];
                            return;
                        }
                    } @catch (__unused NSException *e) {}
                    STCloseDeletePromptWindow(alert);
                    if (singleSource) STPost(ST_AUTO_DELETE);
                    finish();
                });
            });
        }]];
        @try {
            // Present in our own window: the screenshot preview window is dismissed
            // by the system right after save and would take an alert attached to it
            // down with it before the user can answer.
            UIWindowScene *scene = nil;
            UIWindow *editorWindow = self.editor.viewIfLoaded.window;
            if (editorWindow.windowScene) scene = editorWindow.windowScene;
            if (!scene) {
                UIWindowScene *anyScene = nil;
                for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
                    if (![candidate isKindOfClass:UIWindowScene.class]) continue;
                    UIWindowScene *windowScene = (UIWindowScene *)candidate;
                    if (!anyScene) anyScene = windowScene;
                    if (windowScene.activationState == UISceneActivationStateForegroundActive) { scene = windowScene; break; }
                }
                if (!scene) scene = anyScene;
            }
            if (scene) {
                UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
                window.frame = scene.coordinateSpace.bounds;
                window.windowLevel = UIWindowLevelAlert + 1000;
                window.backgroundColor = UIColor.clearColor;
                UIViewController *root = [UIViewController new];
                root.view.backgroundColor = UIColor.clearColor;
                window.rootViewController = root;
                window.hidden = NO;
                [window makeKeyAndVisible];
                gSTDeletePromptWindow = window;
                gSTDeletePromptRoot = root;
                gSTDeletePromptAlert = alert;
                [root presentViewController:alert animated:YES completion:^{
                    gSTDeletePromptPresented = YES;
                }];
                return;
            }
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] delete prompt window exception: %@", e.reason);
        }
        // Could not present here: hand over to SpringBoard (it reads the shared file).
        gSTDeletePromptFallbackPosted = YES;
        finish();
        STPost(ST_ASK_DELETE);
    });
}
@end

static void STAction(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSInteger action = CFEqual(name, ST_FRAME) ? 0 : CFEqual(name, ST_LONG) ? 2 : 3;
    // Resolve the tap immediately; STBind keeps the newest model refreshed asynchronously.
    dispatch_async(dispatch_get_main_queue(), ^{ [[STScreenshotManager shared] performAction:action]; });
}

static void STRefreshBindingLater(SSSScreenshotsViewController *editor, NSUInteger generation) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!editor || !editor.viewIfLoaded.window) return;
        [[STScreenshotManager shared] refreshScreenshotBinding:editor];
        if (generation < 3) STRefreshBindingLater(editor, generation + 1);
    });
}
static void STBind(SSSScreenshotsViewController *editor) {
    STScreenshotManager *manager = [STScreenshotManager shared];
    [manager refreshScreenshotBinding:editor];
    // Keep the source asset ID captured by the PhotoKit observer; if unavailable,
    // the action will resolve the exact selected image fingerprint to a PHAsset.

    STPost(ST_CAPTURE);
    STPost(ST_SHOW);
    STRefreshBindingLater(editor, 1);
}

%group ScreenshotEditorHooks
%hook SSSScreenshotsViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    STBind(self);
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    if ([STScreenshotManager shared].editor == self) {
        [STScreenshotManager shared].editor = nil;
        STPost(ST_HIDE);
    }
}
%end
%end

%group ScreenshotAddedHooks
%hook SSSScreenshotsViewController
- (void)parentScreenshotView:(id)view animated:(BOOL)animated {
    %orig;
    STBind(self);
}
%end
%end

// The host window lives in SpringBoard. The separate remote editor owns the images.
%group ScreenshotWindowHooks
%hook SSScreenshotsWindowRootViewController
// Do not post ST_SHOW here: this controller can appear during respring for the
// preloaded screenshot window, which used to pop the overlay on the Home Screen.
- (void)viewWillDisappear:(BOOL)animated { %orig; STPost(ST_HIDE); }
%end
%end

%group CaptureHooks
%hook SSScreenCapturer
- (void)screenshotWindowWillBeDisplayed { %orig; STPost(ST_CAPTURE); }
- (void)screenshotWindowWasDismissed { %orig; STPost(ST_HIDE); }
%end
%end

static void STSetupHooks(void) {
    static BOOL editorInstalled, rootInstalled, captureInstalled;
    BOOL board = [NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"];
    Class editor = NSClassFromString(@"SSSScreenshotsViewController");
    if (!board && !editorInstalled && editor) {
        editorInstalled = YES;
        STListen(ST_FRAME, STAction);
        STListen(ST_LONG, STAction);
        STListen(ST_EDIT, STAction);
        STListen(ST_EDIT_CLOSED, STEditClosedCallback);
        %init(ScreenshotEditorHooks);
        if ([editor instancesRespondToSelector:@selector(parentScreenshotView:animated:)]) {
            %init(ScreenshotAddedHooks);
        }
        NSLog(@"[ScreenshotTools] preview editor ready");
    }
    if (board && !rootInstalled && NSClassFromString(@"SSScreenshotsWindowRootViewController")) {
        rootInstalled = YES;
        %init(ScreenshotWindowHooks);
    }
    Class capturer = NSClassFromString(@"SSScreenCapturer");
    if (board && !captureInstalled && [capturer instancesRespondToSelector:@selector(screenshotWindowWillBeDisplayed)] &&
        [capturer instancesRespondToSelector:@selector(screenshotWindowWasDismissed)]) {
        captureInstalled = YES;
        %init(CaptureHooks);
    }
}

static void STSetupLiveRecordingHooks(void) {
    // Realtime sample interception re-rendered every captured frame on replayd,
    // causing low-FPS source recordings. Post-process after capture using the
    // offline AVAssetReader/Metal/AVAssetWriter path instead.
}

// ---------------------------------------------------------------- 跨进程文字输入
// SpringBoard 的编辑器窗口在别的 App 前台时唤不出系统键盘（键盘焦点属于前台 App 的 scene）。
// 所以让“当前前台 App”（同样注入了本 tweak）在自己的进程里弹输入框（窗口层级高于 SpringBoard 编辑器窗口），
// 输入完成后把文字写入剪贴板 + 发 Darwin 通知回传 SpringBoard。
static UIWindow *gSTTextInputWindow = nil;
static UIViewController *gSTTextInputRoot = nil;
static BOOL gSTTextInputShownFlag = NO;              // 系统键盘已实际显示
static BOOL gSTTextInputPresentedFlag = NO;          // Alert 已显示，不代表键盘已显示
static BOOL gSTTextInputKeyboardReadyFlag = NO;      // 仅收到 UIKeyboardDidShow 才为 YES
static NSUInteger gSTTextInputRequestGeneration = 0; // 丢弃旧请求的延迟兜底，避免旧 timer 弹出重复窗口
static __weak UITextField *gSTTextInputField = nil;
static id gSTKeyboardDidShowObserver = nil;
static BOOL gSTKeyboardDidShowForWindow = NO;
static BOOL gSTForceActiveState = NO;   // 仅文字输入窗口显示期间：让 SpringBoard 的 applicationState 表现为 Active（键盘需要）

%group STForcedActiveStateHooks
%hook UIApplication
- (UIApplicationState)applicationState {
    if (gSTForceActiveState) return UIApplicationStateActive;
    return %orig;
}
%end
%end

void STSetForcedActiveState(BOOL forced) {
    gSTForceActiveState = forced;
}

// 能成为 key window 的输入窗口（默认 UIWindow.canBecomeKeyWindow = YES，这里显式声明确保）。
@interface STTextInputWindow : UIWindow
@end
@implementation STTextInputWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

static BOOL STTextInputHasForegroundActiveScene(UIApplication *app) {
    for (UIScene *candidate in app.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) return YES;
    }
    for (UIWindow *win in app.windows) {
        UIWindowScene *scene = win.windowScene;
        if (scene && scene.screen == UIScreen.mainScreen && scene.activationState == UISceneActivationStateForegroundActive) return YES;
    }
    return NO;
}
static BOOL STTextInputHasVisibleWindow(UIApplication *app) {
    for (UIWindow *win in app.windows) {
        if (win.hidden || win.alpha < 0.05) continue;
        if (!win.windowScene || win.windowScene.screen != UIScreen.mainScreen) continue;
        if (win.bounds.size.width < 1 || win.bounds.size.height < 1) continue;
        return YES;
    }
    return NO;
}

static void STTextInputLogWindows(NSString *tag) {
    @try {
        for (UIWindow *win in UIApplication.sharedApplication.windows) {
            NSString *cls = NSStringFromClass(win.class);
            if ([cls containsString:@"Keyboard"] || [cls containsString:@"TextEffects"] || win.windowLevel >= 10000) {
                STDiagLog([NSString stringWithFormat:@"%@ window %@ level=%.0f hidden=%d alpha=%.2f", tag, cls, win.windowLevel, win.hidden, win.alpha]);
            }
        }
    } @catch (__unused NSException *e) {}
}

static void STTextInputPresentedNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gSTTextInputPresentedFlag = YES;
        STDiagLog([NSString stringWithFormat:@"input alert presented ACK in %@", NSProcessInfo.processInfo.processName]);
    });
}
static void STTextInputShownNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gSTTextInputShownFlag = YES;
        gSTTextInputKeyboardReadyFlag = YES;
        STDiagLog([NSString stringWithFormat:@"keyboard shown ACK in %@", NSProcessInfo.processInfo.processName]);
    });
}

static void STTextInputCloseWindow(void) {
    UIWindow *w = gSTTextInputWindow;
    gSTTextInputWindow = nil;
    gSTTextInputRoot = nil;
    gSTTextInputField = nil;
    gSTTextInputShownFlag = NO;
    gSTTextInputPresentedFlag = NO;
    gSTTextInputKeyboardReadyFlag = NO;
    gSTKeyboardDidShowForWindow = NO;
    if (gSTKeyboardDidShowObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:gSTKeyboardDidShowObserver];
        gSTKeyboardDidShowObserver = nil;
    }
    gSTForceActiveState = NO;
    STDiagLog([NSString stringWithFormat:@"close input window host=%@ existed=%d", NSProcessInfo.processInfo.processName, w != nil]);
    if (w) {
        UIViewController *root = w.rootViewController;
        [root dismissViewControllerAnimated:NO completion:nil];
        w.hidden = YES;
        // 先把 key window 还给 App，再把隐藏输入窗彻底从 scene 脱离。
        for (UIWindow *other in UIApplication.sharedApplication.windows) {
            if (other != w && !other.hidden && other.windowLevel < UIWindowLevelAlert) {
                [other makeKeyWindow];
                break;
            }
        }
        w.rootViewController = nil;
        if (@available(iOS 13.0, *)) w.windowScene = nil;
    }
}

// 在 alert 弹出后反复确认：窗口是 key window + 输入框是 first responder —— 两者缺一键盘都不会出来。
static void STTextInputForceKeyboardShow(void) {
    // 先通过标准 first-responder/input-view 路径请求键盘；若 UIKit 没有主动显示，
    // 再让 UIKeyboardImpl 补发 showKeyboardIfNeeded/showKeyboard（都做 selector 检查，兼容不同 iOS）。
    Class cls = NSClassFromString(@"UIKeyboardImpl");
    id keyboard = nil;
    SEL active = NSSelectorFromString(@"activeInstance");
    SEL shared = NSSelectorFromString(@"sharedInstance");
    if (cls && [cls respondsToSelector:active]) {
        @try { keyboard = ((id (*)(id, SEL))objc_msgSend)(cls, active); } @catch (__unused NSException *e) {}
    }
    if (!keyboard && cls && [cls respondsToSelector:shared]) {
        @try { keyboard = ((id (*)(id, SEL))objc_msgSend)(cls, shared); } @catch (__unused NSException *e) {}
    }
    for (NSString *name in @[@"showKeyboardIfNeeded", @"showKeyboard"]) {
        SEL sel = NSSelectorFromString(name);
        if (keyboard && [keyboard respondsToSelector:sel]) {
            @try { ((void (*)(id, SEL))objc_msgSend)(keyboard, sel); } @catch (__unused NSException *e) {}
            break;
        }
    }
}

static void STTextInputFocusAttempt(UITextField *field, UIWindow *w, NSInteger attempt) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gSTTextInputWindow || gSTTextInputWindow != w || !field) return;
        [w makeKeyWindow];
        if (!field.isFirstResponder) [field becomeFirstResponder];
        if (field.isFirstResponder) {
            [field reloadInputViews];
            STTextInputForceKeyboardShow();
        }
        STDiagLog([NSString stringWithFormat:@"focus attempt=%ld keyWindow=%d fieldFR=%d keyboardShown=%d appState=%ld", (long)attempt, w.isKeyWindow, field.isFirstResponder, gSTKeyboardDidShowForWindow, (long)UIApplication.sharedApplication.applicationState]);
        // 不以 firstResponder 为成功条件；一直重试到系统真的发出 UIKeyboardDidShowNotification。
        if (attempt < 12 && !gSTKeyboardDidShowForWindow) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                STTextInputFocusAttempt(field, w, attempt + 1);
            });
        }
    });
}

// 只有“真正的用户 App”（以及 SpringBoard / 截图预览服务这两个特殊宿主）才允许响应跨进程文字输入请求。
// 诊断日志显示 AccessibilityUIServer 也会收到广播并在自己进程里弹输入框（它的窗口层级最高 10000002，
// 而且它拿不到系统键盘 keyboardShown=0），把真正宿主（如设置 App）已经弹出的键盘盖住 →
// 用户只看到“桌面 + 输入框”，看不到键盘。系统守护进程的 bundle 都在 /System 或 /usr 下，
// 普通 App 都在 /Applications 或 /var/containers/Bundle/Application（越狱环境在 /var/jb 等，统一以 /var 判断）。
static BOOL STTextInputProcessAllowedToHost(void) {
    NSString *process = NSProcessInfo.processInfo.processName ?: @"";
    if ([process isEqualToString:@"AccessibilityUIServer"]) return NO;
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if ([bundleID isEqualToString:@"com.apple.AccessibilityUIServer"] ||
        [bundleID isEqualToString:@"com.apple.accessibility.AccessibilityUIServer"]) return NO;
    if ([process isEqualToString:@"SpringBoard"] || [process isEqualToString:@"ScreenshotServicesService"]) return YES;
    NSString *path = NSBundle.mainBundle.bundlePath ?: @"";
    if ([path hasPrefix:@"/Applications/"] || [path hasPrefix:@"/var/"] || [path hasPrefix:@"/private/var/"]) return YES;
    return NO;
}

// SpringBoard 里用 LaunchServices 的私有接口拿当前最前台 App 的 bundle id（拿不到返回 nil）。
static NSString *STTextInputFrontmostBundleID(void) {
    @try {
        Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!wsClass) return nil;
        SEL defSel = NSSelectorFromString(@"defaultWorkspace");
        id ws = [wsClass respondsToSelector:defSel] ? ((id (*)(id, SEL))objc_msgSend)(wsClass, defSel) : nil;
        for (NSString *name in @[@"frontmostApplication", @"_frontmostApplication"]) {
            SEL s = NSSelectorFromString(name);
            if (!ws || ![ws respondsToSelector:s]) continue;
            id application = ((id (*)(id, SEL))objc_msgSend)(ws, s);
            SEL bidSel = NSSelectorFromString(@"bundleIdentifier");
            if (application && [application respondsToSelector:bidSel]) {
                id bid = ((id (*)(id, SEL))objc_msgSend)(application, bidSel);
                if ([bid isKindOfClass:NSString.class] && [(NSString *)bid length]) return bid;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static void STPresentTextInputInCurrentApp(void) {
    UIApplication *app = UIApplication.sharedApplication;
    NSString *process = NSProcessInfo.processInfo.processName;
    BOOL isSpringBoard = [process isEqualToString:@"SpringBoard"];
    BOOL isScreenshotService = [process isEqualToString:@"ScreenshotServicesService"];
    if (gSTTextInputWindow) return;
    if (!STTextInputProcessAllowedToHost()) {
        STDiagLog([NSString stringWithFormat:@"skip disallowed host process=%@ bundle=%@ path=%@", process, NSBundle.mainBundle.bundleIdentifier, NSBundle.mainBundle.bundlePath]);
        return;
    }
    // 普通 App 必须真的有 ForegroundActive 场景（不要用被 hook 过的 applicationState 判断，防止误判后台 App）。
    // ScreenshotServicesService 仅在它确实持有可见窗口（截图预览正在显示）时才允许作为特殊宿主；
    // 没有预览时它可能仍有进程/隐藏窗口，若让它抢答会弹出无键盘的输入框。
    if (!isSpringBoard) {
        if (isScreenshotService) {
            if (!STTextInputHasVisibleWindow(app)) {
                STDiagLog([NSString stringWithFormat:@"skip screenshot service without visible window windows=%lu", (unsigned long)app.windows.count]);
                return;
            }
        } else if (!STTextInputHasForegroundActiveScene(app)) {
            STDiagLog([NSString stringWithFormat:@"skip non-foreground process=%@ state=%ld", process, (long)app.applicationState]);
            return;
        }
    }
    UIWindowScene *scene = nil;
    UIWindowScene *fallback = nil;
    // 先从现有窗口拿 windowScene：SpringBoard / ScreenshotServicesService 的 connectedScenes 可能并不完整。
    for (UIWindow *existing in app.windows) {
        UIWindowScene *s = existing.windowScene;
        if (!s || s.screen != UIScreen.mainScreen) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) { scene = s; break; }
        if (!fallback && s.activationState != UISceneActivationStateBackground && s.activationState != UISceneActivationStateUnattached) fallback = s;
    }
    if (!scene) for (UIScene *candidate in app.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *s = (UIWindowScene *)candidate;
        if (s.screen != UIScreen.mainScreen) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) { scene = s; break; }
        if (!fallback && s.activationState != UISceneActivationStateBackground && s.activationState != UISceneActivationStateUnattached) fallback = s;
    }
    if (!scene) scene = fallback;
    if (!scene) {
        // SpringBoard（桌面/锁屏）里窗口的 scene 可能不是 ForegroundActive（甚至 Unattached）：
        // 只要有主屏的 UIWindowScene 就兜底使用，否则桌面上点「文字」根本弹不出输入框。
        for (UIScene *candidate in app.connectedScenes) {
            if (![candidate isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *s = (UIWindowScene *)candidate;
            if (s.screen != UIScreen.mainScreen) continue;
            scene = s;
            break;
        }
        if (!scene) for (UIWindow *existing in app.windows) {
            UIWindowScene *s = existing.windowScene;
            if (s && s.screen == UIScreen.mainScreen) { scene = s; break; }
        }
        if (scene) STDiagLog([NSString stringWithFormat:@"using fallback scene state=%ld", (long)scene.activationState]);
    }
    if (!scene) {
        STDiagLog([NSString stringWithFormat:@"no scene state=%ld scenes=%lu windows=%lu", (long)app.applicationState,
                   (unsigned long)app.connectedScenes.count, (unsigned long)app.windows.count]);
        return;
    }
    gSTForceActiveState = YES;   // 当前键盘宿主（SpringBoard 或 ScreenshotServicesService）必须报告 Active；关闭输入窗时立即复位
    UIWindow *w = [[STTextInputWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 15000;   // 盖过编辑器 (Alert+9000) 与悬浮按键窗口 (Alert+10000)
    w.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    w.rootViewController = root;
    gSTTextInputWindow = w;
    gSTTextInputRoot = root;
    gSTKeyboardDidShowForWindow = NO;
    [w makeKeyAndVisible];
    [w makeKeyWindow];
    gSTTextInputPresentedFlag = YES;
    STPost(ST_TEXTINPUT_PRESENTED);   // 输入 UI 已显示；不代表系统键盘已显示
    STDiagLog([NSString stringWithFormat:@"present state=%ld scene=%ld key=%d level=%.0f", (long)app.applicationState, (long)scene.activationState, w.isKeyWindow, w.windowLevel]);
    STTextInputLogWindows(@"present");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加文字" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"输入文字内容";
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
        textField.returnKeyType = UIReturnKeyDone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *a) {
        STPost(ST_TEXTINPUT_CANCEL);
        dispatch_async(dispatch_get_main_queue(), ^{ STTextInputCloseWindow(); });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *text = alert.textFields.firstObject.text;
        if (text.length) {
            @try { [UIPasteboard generalPasteboard].string = text; } @catch (__unused NSException *e) {}
            STPost(ST_TEXTINPUT_RESULT);
        } else {
            STPost(ST_TEXTINPUT_CANCEL);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ STTextInputCloseWindow(); });
    }]];
    [root presentViewController:alert animated:YES completion:^{
        UITextField *field = alert.textFields.firstObject;
        STDiagLog([NSString stringWithFormat:@"presented field=%@", field ? @"yes" : @"no"]);
        gSTTextInputField = field;
        STTextInputFocusAttempt(field, w, 0);
        // 只有系统键盘真的显示后才 ACK；“弹出了 Alert / firstResponder=YES”不等于键盘已出现。
        if (gSTKeyboardDidShowObserver) [NSNotificationCenter.defaultCenter removeObserver:gSTKeyboardDidShowObserver];
        gSTKeyboardDidShowObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardDidShowNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (gSTTextInputWindow != w || gSTTextInputField != field || !field.isFirstResponder || field.window != w) return;
            gSTKeyboardDidShowForWindow = YES;
            gSTTextInputKeyboardReadyFlag = YES;
            gSTTextInputShownFlag = YES;
            STDiagLog([NSString stringWithFormat:@"keyboard did show host=%@ active=%d key=%d", NSProcessInfo.processInfo.processName, UIApplication.sharedApplication.applicationState == UIApplicationStateActive, w.isKeyWindow]);
            STTextInputLogWindows(@"shown");
            STPost(ST_TEXTINPUT_SHOWN);
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gSTTextInputWindow == w && !gSTTextInputShownFlag) {
                STDiagLog([NSString stringWithFormat:@"keyboard still not shown host=%@ state=%ld key=%d fr=%d", NSProcessInfo.processInfo.processName, (long)UIApplication.sharedApplication.applicationState, w.isKeyWindow, field.isFirstResponder]);
                STTextInputLogWindows(@"not-shown");
            }
        });
    }];
}

static void STTextInputRequestCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    BOOL isSpringBoard = [NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"];
    dispatch_async(dispatch_get_main_queue(), ^{
        // 除正在持有输入窗口的进程外，收到新请求时一律清掉遗留的“强制 Active”，避免后台 App 之后误判自己在前台。
        if (!gSTTextInputWindow) gSTForceActiveState = NO;
        if (isSpringBoard) {
            // 每次新请求让旧的延迟兜底失效；否则用户连续点「文字」会排队弹出一串旧输入框。
            NSUInteger requestGeneration = ++gSTTextInputRequestGeneration;
            // SpringBoard 是兜底宿主：有真实 App 在前台时等它先弹（避免两个输入框）；
            // 桌面/锁屏（SpringBoard 自己在前台）没有 App 会响应，直接自己弹，不必干等。
            gSTTextInputShownFlag = NO;
            gSTTextInputPresentedFlag = NO;
            NSString *front = STTextInputFrontmostBundleID();
            BOOL springBoardFrontmost = [front isEqualToString:@"com.apple.springboard"];
            NSTimeInterval delay = springBoardFrontmost ? 0.05 : 1.2;
            STDiagLog([NSString stringWithFormat:@"springboard request front=%@ delay=%.2f", front ?: @"nil", delay]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (requestGeneration != gSTTextInputRequestGeneration) {
                    STDiagLog([NSString stringWithFormat:@"skip stale springboard fallback gen=%lu current=%lu", (unsigned long)requestGeneration, (unsigned long)gSTTextInputRequestGeneration]);
                    return;
                }
                if (!gSTTextInputPresentedFlag) STPresentTextInputInCurrentApp();
            });
            return;
        }
        if (!STTextInputProcessAllowedToHost()) {
            STDiagLog([NSString stringWithFormat:@"skip disallowed request process=%@ bundle=%@ path=%@", NSProcessInfo.processInfo.processName, NSBundle.mainBundle.bundleIdentifier, NSBundle.mainBundle.bundlePath]);
            return;
        }
        // 上一轮输入框可能因为“屏幕上显示的是别的进程的输入框，用户点的也是别人的按钮”而没被关闭：
        // 此时 gSTTextInputWindow 仍非 nil，若不先清掉，下面 STPresentTextInputInCurrentApp 会直接 return，
        // 本次就没有任何宿主响应（日志 token=3 时 Preferences 收不到 present 就是这个原因）。
        if (gSTTextInputWindow) {
            STDiagLog(@"closing stale input window before new request");
            STTextInputCloseWindow();
        }
        STDiagLog([NSString stringWithFormat:@"request accepted host=%@ state=%ld windows=%lu", NSProcessInfo.processInfo.processName, (long)UIApplication.sharedApplication.applicationState, (unsigned long)UIApplication.sharedApplication.windows.count]);
        STPresentTextInputInCurrentApp();
    });
}

// ---------------------------------------------------------------- 任意 App 内拦截 ntoria:// 链接
// 参考冰蓝 SnapFrame-Lite：Filter 里加入 com.apple.UIKit，tweak 注入到所有加载 UIKit 的 App，
// hook UIApplication / LSApplicationWorkspace 的 openURL：直接吞掉 ntoria:// URL 并通知 SpringBoard 处理，
// 不拉起任何 App、不切换前台，因此“当前画面”保持原样。
static NSString *STURLConfiguredLink(CFStringRef key, NSString *fallback) {
    // 读用户自定义链接；读不到（异常/无偏好）时用默认值。
    @try {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
        if ([v isKindOfClass:NSString.class]) {
            NSString *text = [(NSString *)v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (text.length) return text.lowercaseString;
        }
    } @catch (__unused NSException *e) {}
    return fallback;
}
// 0 = 不是我们的链接；1 = URL套壳；2 = URL编辑；3 = URL历史；4 = URL翻译
static NSInteger STURLMatchKind(NSURL *url) {
    if (![url isKindOfClass:NSURL.class]) return 0;
    NSString *text = url.absoluteString.lowercaseString;
    if (!text.length) return 0;
    NSString *frameLink = STURLConfiguredLink(ST_URL_FRAME_LINK_KEY, @"ntonia://tk");
    NSString *editLink = STURLConfiguredLink(ST_URL_EDIT_LINK_KEY, @"ntonia://bj");
    NSString *historyLink = STURLConfiguredLink(ST_URL_HISTORY_LINK_KEY, @"ntonia://ls");
    NSString *translateLink = STURLConfiguredLink(ST_URL_TRANSLATE_LINK_KEY, @"ntonia://fy");
    // 只做完整精确匹配：自定义 URL 只要有一个字母/数字/符号不对就不触发。
    // （不再接受尾部路径，也不再用 ntoria:// 前缀做兜底匹配）
    if (translateLink.length && [text isEqualToString:translateLink]) return 4;
    if (historyLink.length && [text isEqualToString:historyLink]) return 3;
    if (editLink.length && [text isEqualToString:editLink]) return 2;
    if (frameLink.length && [text isEqualToString:frameLink]) return 1;
    return 0;
}
static BOOL STURLHandleIfNeeded(NSURL *url) {
    NSInteger kind = STURLMatchKind(url);
    if (kind == 0) return NO;
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        kind == 4 ? CFSTR("com.netskao.screenshottools.urltranslate")
        : kind == 3 ? CFSTR("com.netskao.screenshottools.urlhistory")
        : kind == 2 ? CFSTR("com.netskao.screenshottools.urledit")
        : CFSTR("com.netskao.screenshottools.urlframe"), NULL, NULL, YES);
    return YES;
}
static BOOL STURLIsOurs(NSURL *url) {
    return STURLMatchKind(url) != 0;
}

%group URLSchemeHooks
%hook UIApplication
- (void)openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options completionHandler:(void (^)(BOOL success))completion {
    if (STURLHandleIfNeeded(url)) { if (completion) completion(YES); return; }
    %orig;
}
- (BOOL)openURL:(NSURL *)url {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
- (BOOL)canOpenURL:(NSURL *)url {
    if (STURLIsOurs(url)) return YES;
    return %orig;
}
%end
%end

%group URLWorkspaceHooks
%hook LSApplicationWorkspace
- (BOOL)openURL:(NSURL *)url withOptions:(NSDictionary *)options error:(NSError **)error {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
- (BOOL)openURL:(NSURL *)url withOptions:(NSDictionary *)options configuration:(id)configuration error:(NSError **)error {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options error:(NSError **)error {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
%end
%end

%ctor {
    @autoreleasepool {
        if (NSClassFromString(@"UIApplication")) {
            %init(URLSchemeHooks);
            %init(STForcedActiveStateHooks);   // 默认不改变状态；仅输入窗口期间由 gSTForceActiveState 临时报告 Active
        }
        if (NSClassFromString(@"LSApplicationWorkspace")) %init(URLWorkspaceHooks);
        NSString *process = NSProcessInfo.processInfo.processName;
        // 系统守护进程（AccessibilityUIServer 等）不是输入宿主：不监听输入相关 ACK 通知，也不注册请求。
        if (STTextInputProcessAllowedToHost()) {
            STListen(ST_TEXTINPUT_PRESENTED, STTextInputPresentedNotify);
            STListen(ST_TEXTINPUT_SHOWN, STTextInputShownNotify);
        }
        if ([process isEqualToString:@"SpringBoard"]) {
            STInstallScreenshotOverlayObservers();
            STStartRecordingFrameMonitor();
            // 跨进程文字输入已停用：编辑器改为界面内直接输入，不再监听请求。
        } else if ([process isEqualToString:@"replayd"]) {
            STSetupLiveRecordingHooks();
            return;
        } else if (![process isEqualToString:@"ScreenshotServicesService"]) {
            // 普通 App：只注册“跨进程文字输入”请求（前台 App 负责弹出输入框）；
            // 守护进程（/System、/usr 下的可执行文件）直接跳过，免得它们弹出的输入框盖住真实宿主的键盘。
            if (STTextInputProcessAllowedToHost()) {
                // 跨进程文字输入已停用：编辑器改为界面内直接输入，不再监听请求。
            } else {
                STDiagLog([NSString stringWithFormat:@"textinput disabled in %@ bundle=%@", process, NSBundle.mainBundle.bundleIdentifier]);
            }
            return;
        }
        if ([process isEqualToString:@"ScreenshotServicesService"]) {
            // 截图预览前台时由真正显示截图预览的 ScreenshotServicesService 自己弹输入框，键盘归属正确。
            // 跨进程文字输入已停用：编辑器改为界面内直接输入，不再监听请求。
        }
        STSetupHooks();
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { STSetupHooks(); }];
    }
}

