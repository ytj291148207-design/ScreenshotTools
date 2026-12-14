#import "STRecord.h"
#import "STShared.h"
#import "STFrame.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>

// ---------------------------------------------------------------- alert window
static UIWindow *gAlertWindow;
static UIViewController *gAlertRoot;

static UIWindowScene *STActiveScene(void) {
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen || scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (scene.keyWindow) return scene;
    }
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen == UIScreen.mainScreen && scene.activationState == UISceneActivationStateForegroundActive) return scene;
    }
    return nil;
}

void STDismissSystemAlert(void) {
    if (!gAlertWindow) return;
    UIWindow *window = gAlertWindow;
    gAlertWindow = nil;
    gAlertRoot = nil;
    [window.rootViewController dismissViewControllerAnimated:NO completion:nil];
    window.hidden = YES;
}

void STPresentSystemAlert(UIAlertController *alert) {
    STDismissSystemAlert();
    UIWindowScene *scene = STActiveScene();
    gAlertWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    if (scene) gAlertWindow.frame = scene.coordinateSpace.bounds;
    gAlertWindow.windowLevel = UIWindowLevelAlert + 20000;
    gAlertWindow.backgroundColor = UIColor.clearColor;
    gAlertRoot = [UIViewController new];
    gAlertRoot.view.backgroundColor = UIColor.clearColor;
    gAlertRoot.view.frame = gAlertWindow.bounds;
    gAlertWindow.rootViewController = gAlertRoot;
    gAlertWindow.hidden = NO;
    [gAlertRoot presentViewController:alert animated:YES completion:nil];
}

static void STShowResultAlert(NSString *title, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        STDismissSystemAlert();
    }]];
    STPresentSystemAlert(alert);
}

// ---------------------------------------------------------------- delete originals
static void STDeleteRecentScreenshots(NSUInteger count) {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusNotDetermined &&
        [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) STDeleteRecentScreenshots(count);
                else STShowResultAlert(@"无法删除原图", @"需要相册读写权限，当前未授权，原图仍保留。");
            });
        }];
        return;
    }
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        STShowResultAlert(@"无法删除原图", @"需要相册读写权限，当前未授权，原图仍保留。");
        return;
    }
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSMutableArray<PHAsset *> *targets = [NSMutableArray array];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-600];
    for (PHAsset *asset in result) {
        if (targets.count >= count) break;
        if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) break;
        if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) [targets addObject:asset];
    }
    if (targets.count < count) {
        STShowResultAlert(@"无法删除原图", [NSString stringWithFormat:@"最近只找到 %lu 张截图，已取消删除。", (unsigned long)targets.count]);
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest deleteAssets:targets];
    } completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (success) STShowResultAlert(@"已删除原图", [NSString stringWithFormat:@"已删除 %lu 张原截图。", (unsigned long)targets.count]);
            else STShowResultAlert(@"无法删除原图", @"删除请求失败，原图仍保留。");
        });
    }];
}

void STAskDeleteScreenshots(NSUInteger count) {
    if (count < 2) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"长截图已保存"
        message:[NSString stringWithFormat:@"是否删除用到的 %lu 张原截图？", (unsigned long)count]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        STDismissSystemAlert();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        STDismissSystemAlert();
        STDeleteRecentScreenshots(count);
    }]];
    STPresentSystemAlert(alert);
}

// ---------------------------------------------------------------- progress HUD
static UIWindow *gHUDWindow;
static UIProgressView *gHUDProgress;
static UILabel *gHUDLabel;

static void STHideHUD(void) {
    gHUDWindow.hidden = YES;
    gHUDWindow = nil;
    gHUDProgress = nil;
    gHUDLabel = nil;
}

static void STUpdateHUD(float progress) {
    if (!gHUDProgress) return;
    gHUDProgress.progress = progress;
    gHUDLabel.text = [NSString stringWithFormat:@"录屏套壳中… %d%%", (int)(progress * 100.0f)];
}

static void STShowHUD(void) {
    STHideHUD();
    UIWindowScene *scene = STActiveScene();
    CGRect screen = UIScreen.mainScreen.bounds;
    gHUDWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:screen];
    gHUDWindow.frame = screen;
    gHUDWindow.windowLevel = UIWindowLevelAlert + 15000;
    gHUDWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 240, 62)];
    box.center = CGPointMake(screen.size.width / 2.0, screen.size.height * 0.72);
    box.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.86];
    box.layer.cornerRadius = 16;
    gHUDLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 9, 216, 20)];
    gHUDLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    gHUDLabel.textColor = UIColor.whiteColor;
    gHUDLabel.text = @"录屏套壳中… 0%";
    gHUDLabel.textAlignment = NSTextAlignmentCenter;
    gHUDProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
    gHUDProgress.frame = CGRectMake(12, 36, 216, 4);
    gHUDProgress.progress = 0;
    gHUDProgress.progressTintColor = UIColor.systemBlueColor;
    [box addSubview:gHUDLabel];
    [box addSubview:gHUDProgress];
    [root.view addSubview:box];
    gHUDWindow.rootViewController = root;
    gHUDWindow.hidden = NO;
    STExcludeFromSnapshotRecursive(gHUDWindow);
}

// ---------------------------------------------------------------- frame window
@interface STRecFrameWindow : UIWindow
@end
@implementation STRecFrameWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
@end

static UIWindow *gFrameWindow;

// ---------------------------------------------------------------- manager
@interface STRecordManager : NSObject
@property (nonatomic) BOOL recording;
@property (nonatomic) BOOL processing;
@property (nonatomic, strong) AVAssetExportSession *exportSession;
@property (nonatomic, strong) NSTimer *progressTimer;
+ (instancetype)shared;
- (void)captureChanged;
@end

@implementation STRecordManager
+ (instancetype)shared {
    static STRecordManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [STRecordManager new]; });
    return manager;
}

- (void)hideFrameWindow {
    gFrameWindow.hidden = YES;
    gFrameWindow = nil;
}

- (void)showFrameWindow {
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    UIImage *shell = nil;
    STQuad quad;
    if (!active || ![active readOverlayImage:&shell quad:&quad]) return;
    UIWindowScene *scene = STActiveScene();
    STRecFrameWindow *window = scene ? [[STRecFrameWindow alloc] initWithWindowScene:scene] : [[STRecFrameWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    window.backgroundColor = UIColor.clearColor;
    window.windowLevel = UIWindowLevelAlert + 5000;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    // Use the CFG quad's bounding box to align the shell's screen hole to the display.
    CGFloat minX = quad.p[0].x, maxX = quad.p[0].x, minY = quad.p[0].y, maxY = quad.p[0].y;
    for (int i = 1; i < 4; i++) {
        minX = MIN(minX, quad.p[i].x); maxX = MAX(maxX, quad.p[i].x);
        minY = MIN(minY, quad.p[i].y); maxY = MAX(maxY, quad.p[i].y);
    }
    CGFloat quadW = MAX(maxX - minX, 1.0), quadH = MAX(maxY - minY, 1.0);
    CGFloat shellW = shell.size.width, shellH = shell.size.height;
    CGRect bounds = window.bounds;
    CGFloat sx = bounds.size.width / quadW, sy = bounds.size.height / quadH;
    root.view.clipsToBounds = YES;
    UIImageView *imageView = [[UIImageView alloc] initWithImage:shell];
    imageView.contentMode = UIViewContentModeScaleToFill;
    imageView.frame = CGRectMake(-minX * sx, -minY * sy, shellW * sx, shellH * sy);
    [root.view addSubview:imageView];
    window.rootViewController = root;
    window.hidden = NO;
    // Hide from screenshots but keep visible in screen recordings.
    STExcludeFromSnapshotRecursive(window);
    gFrameWindow = window;
}

- (void)captureChanged {
    BOOL captured = UIScreen.mainScreen.isCaptured;
    if (captured && !self.recording) {
        // Post-processing only: never draw the frame over the live screen.
        self.recording = YES;
    } else if (!captured && self.recording) {
        self.recording = NO;
        [self hideFrameWindow];
        CFPreferencesAppSynchronize(ST_DOMAIN);
        if (STEnabled(ST_REC_KEY) && !self.processing) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self beginPostProcess];
            });
        }
    }
}

- (void)failWithMessage:(NSString *)message {
    self.processing = NO;
    self.exportSession = nil;
    STHideHUD();
    STShowResultAlert(@"录屏套壳", message);
}

- (void)beginPostProcess {
    if (self.processing) return;
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    UIImage *checkShell = nil;
    STQuad checkQuad;
    if (!active || ![active readOverlayImage:&checkShell quad:&checkQuad]) {
        STShowResultAlert(@"录屏套壳", @"请先在「套壳选择」中选用一套自定义素材。");
        return;
    }
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusNotDetermined) {
        NSString *usage = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"];
        if (usage.length) {
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) [self beginPostProcess];
                    else [self failWithMessage:@"没有相册读取权限，无法处理录屏。"];
                });
            }];
        } else {
            [self failWithMessage:@"没有相册读取权限，无法读取刚录制的视频。"];
        }
        return;
    }
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        [self failWithMessage:@"没有相册读取权限，无法读取刚录制的视频。"];
        return;
    }
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit = 1;
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options];
    PHAsset *asset = result.firstObject;
    if (!asset || !asset.creationDate || -[asset.creationDate timeIntervalSinceNow] > 300) {
        [self failWithMessage:@"未找到刚录制的屏幕视频。"];
        return;
    }
    NSURL *bgmURL = STBGMFileURL();
    if (STEnabled(ST_REC_ASK_KEY) && bgmURL) {
        NSString *name = bgmURL.lastPathComponent;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"录屏套壳"
            message:@"请选择音频：使用 BGM 还是保留原视频音频？"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"使用 BGM（%@）", name] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            STDismissSystemAlert();
            [self processAsset:asset useBGM:YES];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"使用原视频音频" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            STDismissSystemAlert();
            [self processAsset:asset useBGM:NO];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
            STDismissSystemAlert();
        }]];
        STPresentSystemAlert(alert);
    } else {
        [self processAsset:asset useBGM:NO];
    }
}

- (void)processAsset:(PHAsset *)asset useBGM:(BOOL)useBGM {
    if (self.processing) return;
    self.processing = YES;
    PHVideoRequestOptions *options = [PHVideoRequestOptions new];
    options.networkAccessAllowed = NO;
    options.version = PHVideoRequestOptionsVersionCurrent;
    options.deliveryMode = PHVideoRequestOptionsDeliveryModeHighQualityFormat;
    [[PHImageManager defaultManager] requestAVAssetForVideo:asset options:options resultHandler:^(AVAsset *asset, AVAudioMix *audioMix, NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!asset) { [self failWithMessage:@"无法读取录屏视频。"]; return; }
            [self exportAsset:asset useBGM:useBGM];
        });
    }];
}

- (void)notifyMessage:(NSString *)message {
    STShowResultAlert(@"录屏套壳", message);
}

- (void)saveVideoAtURL:(NSURL *)url {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        [self writeVideoAtURL:url];
        return;
    }
    if (status == PHAuthorizationStatusNotDetermined &&
        [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) [self writeVideoAtURL:url];
                else {
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                    [self failWithMessage:@"没有照片写入权限，无法保存视频。"];
                }
            });
        }];
        return;
    }
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    [self failWithMessage:@"没有照片写入权限，无法保存视频。"];
}

- (void)writeVideoAtURL:(NSURL *)url {
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            STHideHUD();
            self.processing = NO;
            self.exportSession = nil;
            if (success) [self notifyMessage:@"录屏套壳完成，已保存到照片。"];
            else [self failWithMessage:@"保存视频失败，请重试。"];
        });
    }];
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    UIImage *shell = nil;
    STQuad quad;
    if (!active || ![active readOverlayImage:&shell quad:&quad]) {
        [self failWithMessage:@"套壳素材不可用，无法处理录屏。"];
        return;
    }
    AVAssetTrack *sourceVideo = [[sourceAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!sourceVideo) {
        [self failWithMessage:@"录屏中没有视频轨道。"];
        return;
    }
    NSError *error = nil;
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *videoTrack = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![videoTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceVideo atTime:kCMTimeZero error:&error]) {
        [self failWithMessage:@"无法载入录屏视频。"];
        return;
    }
    videoTrack.preferredTransform = sourceVideo.preferredTransform;

    NSURL *bgmURL = STBGMFileURL();
    AVURLAsset *bgmAsset = (useBGM && bgmURL) ? [AVURLAsset URLAssetWithURL:bgmURL options:nil] : nil;
    AVAssetTrack *bgmAudio = [[bgmAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    BOOL bgmActive = (useBGM && bgmAudio && CMTimeGetSeconds(bgmAsset.duration) > 0.05);
    BOOL keepOriginal = !bgmActive || !STFlag(ST_REC_BGM_MUTE_KEY, NO);
    AVAssetTrack *sourceAudio = [[sourceAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (sourceAudio && keepOriginal) {
        AVMutableCompositionTrack *originalAudioTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        [originalAudioTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceAudio atTime:kCMTimeZero error:&error];
    }
    if (bgmActive) {
        AVMutableCompositionTrack *bgmTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        CMTime total = composition.duration;
        CMTime cursor = kCMTimeZero;
        while (CMTimeCompare(cursor, total) < 0) {
            CMTime remaining = CMTimeSubtract(total, cursor);
            CMTime segment = CMTimeMinimum(bgmAsset.duration, remaining);
            if (CMTimeGetSeconds(segment) <= 0.02) break;
            [bgmTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, segment) ofTrack:bgmAudio atTime:cursor error:&error];
            cursor = CMTimeAdd(cursor, segment);
        }
    }
    NSMutableArray<AVAudioMixInputParameters *> *mixParameters = [NSMutableArray array];
    for (AVCompositionTrack *track in composition.tracks) {
        if (![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
        [params setVolume:1.0f atTime:kCMTimeZero];
        [mixParameters addObject:params];
    }
    AVMutableAudioMix *audioMix = nil;
    if (mixParameters.count) {
        audioMix = [AVMutableAudioMix audioMix];
        audioMix.inputParameters = mixParameters;
    }

    static CIContext *ciContext;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ciContext = [CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}];
    });
    CIImage *shellImage = [CIImage imageWithCGImage:shell.CGImage];
    CGSize shellSize = shellImage.extent.size;
    STQuad quadCopy = quad;
    AVVideoComposition *videoComposition = [AVVideoComposition videoCompositionWithAsset:composition
        applyingCIFiltersWithHandler:^(AVAsynchronousCIImageFilteringRequest *request) {
        CIImage *source = request.sourceImage;
        CGRect extent = source.extent;
        CGFloat vw = extent.size.width, vh = extent.size.height;
        if (vw <= 0 || vh <= 0 || shellSize.width <= 0 || shellSize.height <= 0) {
            [request finishWithImage:source context:nil];
            return;
        }
        // Work in the video's own coordinate space so AVVideoComposition's
        // render size matches: scale the shell and CFG quad to the video frame.
        CIImage *normalized = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
        CIFilter *warp = [CIFilter filterWithName:@"CIPerspectiveTransform"];
        [warp setValue:normalized forKey:kCIInputImageKey];
        NSArray<NSString *> *keys = @[@"inputTopLeft", @"inputTopRight", @"inputBottomRight", @"inputBottomLeft"];
        for (int i = 0; i < 4; i++) {
            CGFloat x = quadCopy.p[i].x / shellSize.width * vw;
            CGFloat y = vh - quadCopy.p[i].y / shellSize.height * vh;
            [warp setValue:[CIVector vectorWithX:x Y:y] forKey:keys[i]];
        }
        CIImage *background = warp.outputImage;
        if (!background) {
            [request finishWithImage:source context:nil];
            return;
        }
        CIImage *shellScaled = [shellImage imageByApplyingTransform:CGAffineTransformMakeScale(vw / shellSize.width, vh / shellSize.height)];
        CGRect canvas = CGRectMake(0, 0, vw, vh);
        CIImage *render = [shellScaled imageByCompositingOverImage:[background imageByCroppingToRect:canvas]];
        if (!render) {
            [request finishWithImage:source context:nil];
            return;
        }
        [request finishWithImage:render context:ciContext];
    }];

    NSString *tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STRecFrame_%@.mov", NSUUID.UUID.UUIDString]];
    NSURL *outputURL = [NSURL fileURLWithPath:tempPath];
    [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetHighestQuality];
    if (!exportSession) {
        [self failWithMessage:@"无法创建视频导出任务。"];
        return;
    }
    exportSession.outputURL = outputURL;
    exportSession.outputFileType = AVFileTypeQuickTimeMovie;
    exportSession.shouldOptimizeForNetworkUse = NO;
    exportSession.videoComposition = videoComposition;
    if (audioMix) exportSession.audioMix = audioMix;
    self.exportSession = exportSession;

    STShowHUD();
    STUpdateHUD(0);
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {
        STUpdateHUD(exportSession.progress);
    }];
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.progressTimer invalidate];
            self.progressTimer = nil;
            STUpdateHUD(1.0f);
            if (exportSession.status == AVAssetExportSessionStatusCompleted) {
                [self saveVideoAtURL:outputURL];
            } else {
                [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
                [self failWithMessage:[NSString stringWithFormat:@"录屏套壳导出失败（%ld）。", (long)exportSession.status]];
            }
        });
    }];
}
@end

void STStartRecordingFrameMonitor(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenCapturedDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        [STRecordManager.shared captureChanged];
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        [STRecordManager.shared captureChanged];
    });
}
