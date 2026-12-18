#import "STShared.h"
#import "STFrame.h"
#import "STLongStitch.h"
#import "STRecord.h"
#import "STEditor.h"
#import "STLiveRecord.h"
#import <CoreMedia/CoreMedia.h>
#import <Photos/Photos.h>
#include <errno.h>
#include <stdlib.h>

static NSArray *gSTSavedPasteboardItems;

static void STEditClosedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gSTSavedPasteboardItems) {
            [UIPasteboard generalPasteboard].items = gSTSavedPasteboardItems;
            gSTSavedPasteboardItems = nil;
        }
    });
}

@interface SSSScreenshot : NSObject
@property (nonatomic, readonly) UIImage *backingImage;
- (void)requestImageInTransition:(BOOL)transition withBlock:(void (^)(id value))block;
@end
// ---- delete-original prompt helper -------------------------------------------
// The presenter (preview controller) keeps a hidden child VC holding the alert.
// If the preview window never shows up, the report shim posts ST_ASK_DELETE so
// SpringBoard can fall back to its own presenter.
static BOOL gDeletePromptShown = NO;
static UIAlertController *gDeletePromptAlert = nil;
static UIViewController *gDeletePromptHost = nil;
static UIAlertController *gDeletePromptPending = nil;
static UIViewController *gDeletePromptPendingHost = nil;

static BOOL STDeleteHelperHandled(void) { return gDeletePromptShown; }

static void STDismissDeletePromptShim(void) {
    UIAlertController *alert = gDeletePromptAlert;
    UIViewController *host = gDeletePromptHost;
    gDeletePromptAlert = nil;
    gDeletePromptHost = nil;
    if (!alert) return;
    gDeletePromptShown = NO;
    @try {
        if (alert.presentingViewController || host.presentedViewController == alert) {
            [alert dismissViewControllerAnimated:YES completion:nil];
        }
        (void)host;
    } @catch (__unused NSException *e) {}
}

// Attach the pending prompt as a hidden child of the preview controller's root
// view (no window, no visible layout), so it shows up right after the preview
// controller stops presenting itself.
static void STShowPendingDeletePrompt(void) {
    if (gDeletePromptAlert || !gDeletePromptPending) return;
    UIAlertController *alert = gDeletePromptPending;
    UIViewController *host = gDeletePromptPendingHost;
    gDeletePromptPending = nil;
    gDeletePromptPendingHost = nil;
    if (!host || !host.isViewLoaded || !host.view.window) return;
    @try {
        [host addChildViewController:alert];
        alert.view.frame = CGRectMake(0, 0, 1, 1);
        alert.view.alpha = 0.001;
        [host.view addSubview:alert.view];
        [alert didMoveToParentViewController:host];
        gDeletePromptAlert = alert;
        gDeletePromptHost = host;
        gDeletePromptShown = YES;
    } @catch (__unused NSException *e) {
        NSLog(@"[ScreenshotTools] delete prompt attach failed: %@", e.reason);
    }
}

// ---- delete-original prompt window -------------------------------------------
// A tiny transparent window inside ScreenshotServicesService carries the alert.
// It avoids every fragile path (preview-controller presentation timing, SpringBoard
// alert windows, cross-process hops), which is why the prompt kept going missing.
static UIWindow *gDeletePromptWindow = nil;

@interface STDeletePromptRootController : UIViewController
@end
@implementation STDeletePromptRootController
@end

static UIWindowScene *STServiceActiveScene(void) {
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        if (((UIWindowScene *)candidate).activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)candidate;
    }
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if ([candidate isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)candidate;
    }
    return nil;
}

static void STPresentDeleteWindowPrompt(NSUInteger job, CFStringRef savedKey, NSArray<NSData *> *fingerprints) {
    if (!fingerprints.count) return;
    STCloseDeletePromptWindow();
    UIWindowScene *scene = STServiceActiveScene();
    if (!scene) return;
    CGRect bounds = scene.coordinateSpace.bounds;
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.frame = bounds;
    window.windowLevel = UIWindowLevelAlert + 1000;
    window.backgroundColor = UIColor.clearColor;
    STDeletePromptRootController *root = [[STDeletePromptRootController alloc] init];
    root.view.backgroundColor = UIColor.clearColor;
    root.view.frame = bounds;
    window.rootViewController = root;
    gDeletePromptWindow = window;
    [window makeKeyAndVisible];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图已保存"
                                                                   message:[NSString stringWithFormat:@"是否删除本次使用的 %lu 张原截图？", (unsigned long)fingerprints.count]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    void (^close)(void) = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            STCloseDeletePromptWindow();
        });
    };
    [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        STClearSourceFingerprints();
        close();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        STDeleteSourceFingerprints(fingerprints, ^(BOOL ok, NSString *message) {
            if (!ok) NSLog(@"[ScreenshotTools] delete originals failed: %@", message);
        });
        close();
    }]];
    @try {
        [root presentViewController:alert animated:YES completion:nil];
    } @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] delete prompt present failed: %@", e.reason);
        STCloseDeletePromptWindow();
    }
    (void)job; (void)savedKey;
}

static void STCloseDeletePromptWindow(void);

static void STCloseDeletePromptWindow(void) {
    UIWindow *window = gDeletePromptWindow;
    gDeletePromptWindow = nil;
    if (!window) return;
    @try {
        [window.rootViewController dismissViewControllerAnimated:NO completion:nil];
        window.hidden = YES;
    } @catch (__unused NSException *e) {}
}

@interface SSSScreenshotsViewController : UIViewController
@property (nonatomic, readonly) NSArray<SSSScreenshot *> *visibleScreenshots;
@property (nonatomic, readonly) SSSScreenshot *currentScreenshot;
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion;
- (void)viewDidDisappear:(BOOL)animated;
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
@end

static UIImage *STOriginal(id value) {
    if ([value isKindOfClass:NSData.class]) value = [UIImage imageWithData:value scale:1];
    if ([value isKindOfClass:UIImage.class] && [(UIImage *)value CGImage]) return value;
    if (value && [value respondsToSelector:NSSelectorFromString(@"backingImage")]) {
        @try { id inner = [value valueForKey:@"backingImage"]; return STOriginal(inner); } @catch (__unused NSException *e) {}
    }
    return nil;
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
    CFStringRef key = frame ? ST_FRAME_KEY : action == 1 ? ST_PAIR_KEY : action == 2 ? ST_LONG_KEY : ST_EDIT_KEY;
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
        if (!selection) {
            NSLog(@"[ScreenshotTools] Cannot open active frame: %ld", (long)error.code);
            STPost(error.code == ENOENT ? ST_NO_FRAME : error.code == EBADMSG ? ST_BAD_FRAME : ST_FRAME_DENIED);
            return;
        }
    }
    self.busy = YES;
    STClearSourceFingerprints();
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
            // Keep the captured preview images in memory; do not consult the photo library.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    if (action == 3) {
                        STWriteSourceFingerprints(@[images[0]]);
                        self.sourceImagesForDelete = nil;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            self.busy = NO;
                            [self presentEditorWithImage:images[0]];
                        });
                        return;
                    }
                    UIImage *output = nil;
                    NSUInteger usedShots = 0;
                    NSUInteger usedStart = 0;
                    if (action == 1) {
                        NSArray<UIImage *> *pairImages = images;
                        if (STEnabled(ST_PAIR_FRAME_KEY)) {
                            NSMutableArray<UIImage *> *framed = [NSMutableArray arrayWithCapacity:images.count];
                            CFStringRef frameError = nil;
                            for (UIImage *shotImage in images) {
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
                    }
                    else if (action == 2) {
                        STResetLongStitchState();
                        NSUInteger count = images.count;
                        UIImage *acc = images.firstObject;
                        for (NSUInteger i = 1; i < count && acc; i++) {
                            acc = STStitchLongScreenshot(acc, images[i]);
                        }
                        if (acc && count >= 2) { output=acc; usedShots=count; usedStart=0; }
                    }
                    else if (selection.kind == STFrameCustom) output = [selection applyOnce:images[0]];
                    else if (selection.kind == STFrameBuiltin) output = [self deviceFrame:images[0]];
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
                                STClearSourceFingerprints();
                            }
                            [self save:output job:job];
                        }
                    });
                }
            });
        });
    }
}
- (void)promptDeleteOriginals:(NSUInteger)job savedKey:(CFStringRef)savedKey {
    NSArray<NSData *> *fingerprints = STReadSourceFingerprints();
    STPost(savedKey);   // close out the overlay status first
    if (fingerprints.count < 2) return;
    // The preview controller may already be disappearing when we get here, so
    // never rely on presenting onto it. A small transparent window owned by this
    // service carries the alert; it needs no SpringBoard cooperation or hooks.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        STPresentDeleteWindowPrompt(job, savedKey, fingerprints);
    });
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
    // Persist the exact source set (64x64 fingerprints) BEFORE the save starts,
    // so SpringBoard never has to wait on a cross-process hand-off; the payload
    // below is only a hint for older builds.
    BOOL needsDeleteInfo = self.sourceImagesForDelete.count>=2 && (self.action==1 || self.action==2);
    if (needsDeleteInfo) STWriteSourceFingerprints(self.sourceImagesForDelete);
    void (^finish)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!success) NSLog(@"[ScreenshotTools] PhotoKit %@ %ld", error.domain, (long)error.code);
            BOOL deletePrompt = success && needsDeleteInfo;
            self.sourceImagesForDelete=nil;
            CFStringRef saved = self.action == 2 ? ST_LONG_SAVED :
                                self.action == 1 ? ST_PAIR_SAVED :
                                self.frameKind == STFrameCustom ? ST_CUSTOM_SAVED :
                                self.frameKind == STFrameBuiltin ? ST_BUILTIN_SAVED : ST_SAVED;
            if(deletePrompt){
                // Stay inside this (screenshot-service) process and put the alert on
                // our own preview controller: no extra window, no cross-process hop,
                // so SpringBoard cannot end up in safe mode.
                self.busy = NO;
                STPost(ST_HIDE);
                STPost(saved);   // clear the overlay's "busy" pill first
                [self promptDeleteOriginals:job savedKey:saved];
                return;
            }
            [self finish:job result:success ? saved : ST_FAILED];
        });
    };
    NSData *pngData = image ? UIImagePNGRepresentation(image) : nil;
    NSString *pngPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ST_%@.png", NSUUID.UUID.UUIDString]];
    if (pngData.length && [pngData writeToFile:pngPath atomically:YES]) {
        NSURL *fileURL = [NSURL fileURLWithPath:pngPath];
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:fileURL];
        } completionHandler:^(BOOL success, NSError *error) {
            [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
            finish(success, error);
        }];
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromImage:image];
    } completionHandler:finish];
}
@end

static void STAction(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSInteger action = CFEqual(name, ST_FRAME) ? 0 : CFEqual(name, ST_PAIR) ? 1 : CFEqual(name, ST_LONG) ? 2 : 3;
    // Resolve the tap immediately; STBind keeps the newest model refreshed asynchronously.
    dispatch_async(dispatch_get_main_queue(), ^{ [[STScreenshotManager shared] performAction:action]; });
}

%group ScreenshotDeletePromptHooks
%hook SSSScreenshotsViewController
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    // Last resort if the service could not own a window: let SpringBoard present.
    if (gDeletePromptPending) STShowPendingDeletePrompt();
}
%end
%end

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
        STListen(ST_PAIR, STAction);
        STListen(ST_LONG, STAction);
        STListen(ST_EDIT, STAction);
        STListen(ST_EDIT_CLOSED, STEditClosedCallback);
        %init(ScreenshotEditorHooks);
        %init(ScreenshotDeletePromptHooks);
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

%ctor {
    @autoreleasepool {
        NSString *process = NSProcessInfo.processInfo.processName;
        if ([process isEqualToString:@"SpringBoard"]) {
            STInstallScreenshotOverlayObservers();
            STStartRecordingFrameMonitor();
        } else if ([process isEqualToString:@"replayd"]) {
            STSetupLiveRecordingHooks();
            return;
        } else if (![process isEqualToString:@"ScreenshotServicesService"]) return;
        STSetupHooks();
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { STSetupHooks(); }];
    }
}

