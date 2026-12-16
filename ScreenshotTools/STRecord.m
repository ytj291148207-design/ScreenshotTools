#import "STRecord.h"
#import "STShared.h"
#import "STFrame.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>

typedef struct { int32_t y, x0, x1; } STHoleOverlaySpan;

// ---------------------------------------------------------------- alert window
static UIWindow *gAlertWindow;
static UIViewController *gAlertRoot;

static UIWindowScene *STActiveScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen || scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (!fallback) fallback = scene;
        for (UIWindow *w in scene.windows) {
            NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            if ([cls containsString:@"Screenshot"]) continue;
            if (!w.hidden) return scene;
        }
    }
    return fallback;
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
    [gAlertWindow makeKeyAndVisible];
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
            if (!success) STShowResultAlert(@"无法删除原图", @"删除请求失败，原图仍保留。");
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

@interface STHUDWindow : UIWindow
@property (nonatomic, weak) UIView *hitBox;
@end
@implementation STHUDWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    if (self.hitBox && view && (view == self.hitBox || [view isDescendantOfView:self.hitBox])) return view;
    return nil;
}
@end

@interface STRecordManager : NSObject
@property (nonatomic) BOOL recording;
@property (nonatomic) BOOL processing;
@property (nonatomic) BOOL waitingVideo;
@property (nonatomic,strong) NSDate *recordStartDate;
@property (nonatomic,copy) NSString *baselineVideoID;
@property (nonatomic, strong) AVAssetExportSession *exportSession;
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, copy) NSString *failDetail;
@property (nonatomic) BOOL audioPassthroughUsed;
@property (nonatomic) CFTimeInterval exportStartTime;
@property (nonatomic) CFTimeInterval readerStartTime;
@property (nonatomic) CFTimeInterval videoDoneTime;
@property (nonatomic) CFTimeInterval audioDoneTime;
@property (nonatomic, strong) AVAssetReader *videoReader;
@property (nonatomic, strong) AVAssetWriter *videoWriter;
@property (nonatomic, strong) AVAssetReader *audioReader;
@property (nonatomic, strong) NSURL *tempVideoURL;
@property (nonatomic, strong) NSURL *tempFinalURL;
@property (nonatomic) CVPixelBufferRef fastHoleBuffer;
@property (nonatomic) BOOL cancelled;
+ (instancetype)shared;
- (void)captureChanged;
- (void)hudTapped;
- (void)cancelProcessing;
- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM;
- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA;
- (void)releaseFastHoleBuffer;
@end
// ---------------------------------------------------------------- progress HUD
@interface STHUDProgressView : UIView
@property(nonatomic) STRecHUDStyle style;
@property(nonatomic) float progress;
@property(nonatomic,strong) CAShapeLayer *ringFill;
@property(nonatomic,strong) CAGradientLayer *capsuleFill;
@property(nonatomic,strong) UILabel *percentLabel;
@property(nonatomic,strong) UILabel *mainLabel;
@property(nonatomic,strong) UIView *barFill;
@property(nonatomic,strong) NSMutableArray<UIView *> *segments;
@property(nonatomic) CGFloat barTrackWidth;
+ (CGSize)sizeForStyle:(STRecHUDStyle)style;
- (instancetype)initWithStyle:(STRecHUDStyle)style;
@end

@implementation STHUDProgressView

+ (CGSize)sizeForStyle:(STRecHUDStyle)style {
    switch (style) {
        case STRecHUDStyleRing: return CGSizeMake(84, 84);
        case STRecHUDStyleCapsule: return CGSizeMake(236, 46);
        case STRecHUDStyleCard: return CGSizeMake(188, 58);
        case STRecHUDStyleSegments: return CGSizeMake(224, 44);
        case STRecHUDStyleSquare: return CGSizeMake(88, 88);
    }
    return CGSizeMake(236, 46);
}

- (instancetype)initWithStyle:(STRecHUDStyle)style {
    CGSize size = [STHUDProgressView sizeForStyle:style];
    if ((self = [super initWithFrame:CGRectMake(0, 0, size.width, size.height)])) {
        _style = style;
        _segments = [NSMutableArray array];
        self.userInteractionEnabled = YES;
        [self buildStyle];
        [self setProgress:0.0f];
    }
    return self;
}

- (void)buildStyle {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.16;
    self.layer.shadowRadius = 8;
    self.layer.shadowOffset = CGSizeMake(0, 3);

    if (self.style == STRecHUDStyleRing) {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.88];
        self.layer.cornerRadius = 42;
        UIBezierPath *ringPath = [UIBezierPath bezierPathWithArcCenter:CGPointMake(42, 42) radius:36 startAngle:-M_PI_2 endAngle:M_PI * 1.5 clockwise:YES];
        CAShapeLayer *track = [CAShapeLayer layer];
        track.frame = self.bounds;
        track.path = ringPath.CGPath;
        track.fillColor = UIColor.clearColor.CGColor;
        track.strokeColor = [UIColor colorWithWhite:0 alpha:0.10].CGColor;
        track.lineWidth = 5;
        track.lineCap = kCALineCapRound;
        [self.layer addSublayer:track];
        self.ringFill = [CAShapeLayer layer];
        self.ringFill.frame = self.bounds;
        self.ringFill.path = ringPath.CGPath;
        self.ringFill.fillColor = UIColor.clearColor.CGColor;
        self.ringFill.strokeColor = UIColor.systemBlueColor.CGColor;
        self.ringFill.lineWidth = 5;
        self.ringFill.lineCap = kCALineCapRound;
        self.ringFill.strokeEnd = 0;
        [self.layer addSublayer:self.ringFill];
        self.percentLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 24, w, 24)];
        self.percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightBold];
        self.percentLabel.textColor = UIColor.labelColor;
        self.percentLabel.textAlignment = NSTextAlignmentCenter;
        [self addSubview:self.percentLabel];
        UILabel *caption = [[UILabel alloc] initWithFrame:CGRectMake(0, 47, w, 12)];
        caption.text = @"套壳中 · 点按取消";
        caption.font = [UIFont systemFontOfSize:9 weight:UIFontWeightMedium];
        caption.textColor = UIColor.secondaryLabelColor;
        caption.textAlignment = NSTextAlignmentCenter;
        [self addSubview:caption];
        return;
    }

    if (self.style == STRecHUDStyleCapsule) {
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.88];
        self.layer.cornerRadius = h / 2.0;
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
        self.clipsToBounds = YES;
        self.capsuleFill = [CAGradientLayer layer];
        self.capsuleFill.frame = CGRectZero;
        self.capsuleFill.colors = @[(id)UIColor.systemBlueColor.CGColor,
                                    (id)[UIColor colorWithRed:0.20 green:0.78 blue:1.0 alpha:1].CGColor];
        self.capsuleFill.startPoint = CGPointMake(0, 0.5);
        self.capsuleFill.endPoint = CGPointMake(1, 0.5);
        [self.layer addSublayer:self.capsuleFill];
        self.mainLabel = [[UILabel alloc] initWithFrame:self.bounds];
        self.mainLabel.textAlignment = NSTextAlignmentCenter;
        self.mainLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
        self.mainLabel.textColor = UIColor.whiteColor;
        [self addSubview:self.mainLabel];
        return;
    }

    if (self.style == STRecHUDStyleCard) {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.93];
        self.layer.cornerRadius = 18;
        self.mainLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 108, 20)];
        self.mainLabel.text = @"套壳中 · 点按取消";
        self.mainLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
        self.mainLabel.textColor = UIColor.secondaryLabelColor;
        [self addSubview:self.mainLabel];
        self.percentLabel = [[UILabel alloc] initWithFrame:CGRectMake(w - 66, 5, 54, 26)];
        self.percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightBold];
        self.percentLabel.textColor = UIColor.labelColor;
        self.percentLabel.textAlignment = NSTextAlignmentRight;
        [self addSubview:self.percentLabel];
        self.barTrackWidth = w - 28;
        UIView *track = [[UIView alloc] initWithFrame:CGRectMake(14, 38, self.barTrackWidth, 6)];
        track.backgroundColor = [UIColor colorWithWhite:0 alpha:0.10];
        track.layer.cornerRadius = 3;
        [self addSubview:track];
        self.barFill = [[UIView alloc] initWithFrame:CGRectMake(14, 38, 0, 6)];
        self.barFill.backgroundColor = UIColor.systemBlueColor;
        self.barFill.layer.cornerRadius = 3;
        [self addSubview:self.barFill];
        return;
    }

    if (self.style == STRecHUDStyleSegments) {
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.88];
        self.layer.cornerRadius = h / 2.0;
        self.layer.borderWidth = 0.5;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
        self.clipsToBounds = YES;
        self.percentLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 44, h)];
        self.percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightBold];
        self.percentLabel.textColor = UIColor.whiteColor;
        [self addSubview:self.percentLabel];
        NSInteger count = 16;
        CGFloat gap = 2.5;
        CGFloat startX = 62;
        CGFloat segW = (w - startX - 12 - gap * (count - 1)) / count;
        for (NSInteger i = 0; i < count; i++) {
            UIView *segment = [[UIView alloc] initWithFrame:CGRectMake(startX + i * (segW + gap), (h - 10) / 2.0, segW, 10)];
            segment.layer.cornerRadius = 3.5;
            segment.backgroundColor = [UIColor colorWithWhite:1 alpha:0.22];
            [self addSubview:segment];
            [self.segments addObject:segment];
        }
        return;
    }

    // STRecHUDStyleSquare
    self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
    self.layer.cornerRadius = 24;
    self.percentLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 14, w, 34)];
    self.percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:24 weight:UIFontWeightBold];
    self.percentLabel.textColor = UIColor.labelColor;
    self.percentLabel.textAlignment = NSTextAlignmentCenter;
    [self addSubview:self.percentLabel];
    UILabel *caption = [[UILabel alloc] initWithFrame:CGRectMake(0, 50, w, 12)];
    caption.text = @"套壳中 · 点按取消";
    caption.font = [UIFont systemFontOfSize:8 weight:UIFontWeightMedium];
    caption.textColor = UIColor.secondaryLabelColor;
    caption.textAlignment = NSTextAlignmentCenter;
    [self addSubview:caption];
    self.barTrackWidth = 44;
    UIView *track = [[UIView alloc] initWithFrame:CGRectMake((w - 44) / 2.0, 70, 44, 4)];
    track.backgroundColor = [UIColor colorWithWhite:0 alpha:0.10];
    track.layer.cornerRadius = 2;
    [self addSubview:track];
    self.barFill = [[UIView alloc] initWithFrame:CGRectMake((w - 44) / 2.0, 70, 0, 4)];
    self.barFill.backgroundColor = UIColor.systemBlueColor;
    self.barFill.layer.cornerRadius = 2;
    [self addSubview:self.barFill];
}

- (void)setProgress:(float)progress {
    progress = MIN(1.0f, MAX(0.0f, progress));
    _progress = progress;
    NSInteger percent = (NSInteger)lroundf(progress * 100.0f);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    switch (self.style) {
        case STRecHUDStyleRing:
            self.ringFill.strokeEnd = progress;
            self.percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
            break;
        case STRecHUDStyleCapsule:
            self.capsuleFill.frame = CGRectMake(0, 0, self.bounds.size.width * progress, self.bounds.size.height);
            self.mainLabel.text = [NSString stringWithFormat:@"套壳中 %ld%% · 点按取消", (long)percent];
            break;
        case STRecHUDStyleCard:
            self.barFill.frame = CGRectMake(14, 38, self.barTrackWidth * progress, 6);
            self.percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
            break;
        case STRecHUDStyleSegments: {
            self.percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
            NSInteger filled = (NSInteger)llround((double)progress * (double)self.segments.count);
            [self.segments enumerateObjectsUsingBlock:^(UIView *segment, NSUInteger idx, BOOL *stop) {
                segment.backgroundColor = ((NSInteger)idx < filled) ? UIColor.systemBlueColor : [UIColor colorWithWhite:1 alpha:0.22];
            }];
            break;
        }
        case STRecHUDStyleSquare:
            self.barFill.frame = CGRectMake((self.bounds.size.width - 44) / 2.0, 70, self.barTrackWidth * progress, 4);
            self.percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
            break;
    }
    [CATransaction commit];
}

@end

static STHUDWindow *gHUDWindow;
static STHUDProgressView *gHUDView;

static void STHideHUD(void) {
    gHUDWindow.hitBox = nil;
    gHUDWindow.hidden = YES;
    gHUDWindow = nil;
    gHUDView = nil;
}

static void STUpdateHUD(float progress) {
    if (!gHUDView) return;
    gHUDView.progress = MIN(1.0f, MAX(0.0f, progress));
}

static void STShowHUD(void) {
    STHideHUD();
    UIWindowScene *scene = STActiveScene();
    CGRect screen = UIScreen.mainScreen.bounds;
    gHUDWindow = scene ? [[STHUDWindow alloc] initWithWindowScene:scene] : [[STHUDWindow alloc] initWithFrame:screen];
    gHUDWindow.frame = screen;
    gHUDWindow.windowLevel = UIWindowLevelAlert + 15000;
    gHUDWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    CGFloat statusTop = 54;
    if (scene && scene.statusBarManager) statusTop = MAX(scene.statusBarManager.statusBarFrame.size.height, 24);

    STRecHUDStyle style = (STRecHUDStyle)STRecHUDStyleValue();
    STHUDProgressView *hud = [[STHUDProgressView alloc] initWithStyle:style];
    CGSize size = [STHUDProgressView sizeForStyle:style];
    CGFloat topExtra = style == STRecHUDStyleRing ? 12 : 8;
    hud.frame = CGRectMake((screen.size.width - size.width) / 2.0, statusTop + topExtra, size.width, size.height);
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[STRecordManager shared] action:@selector(hudTapped)];
    [hud addGestureRecognizer:tap];
    [root.view addSubview:hud];
    gHUDView = hud;
    gHUDWindow.rootViewController = root;
    gHUDWindow.hitBox = hud;
    gHUDWindow.hidden = NO;
    gHUDWindow.userInteractionEnabled = YES;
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
        // Post-processing only: remember when recording starts and the newest
        // existing video so we can detect the new recording arriving in Photos.
        self.recording = YES;
        self.recordStartDate = [NSDate date];
        self.baselineVideoID = nil;
        for (NSString *marker in STLiveMarkerPaths()) {
            [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
        }
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
        if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            PHFetchOptions *options = [PHFetchOptions new];
            options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
            options.fetchLimit = 1;
            PHAsset *latest = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options].firstObject;
            self.baselineVideoID = latest.localIdentifier;
        }
    } else if (!captured && self.recording) {
        self.recording = NO;
        [self hideFrameWindow];
        BOOL liveFramed = NO;
        for (NSString *marker in STLiveMarkerPaths()) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:marker]) {
                liveFramed = YES;
                [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
            }
        }
        if (liveFramed) {
            self.waitingVideo = NO;
            return;
        }
        CFPreferencesAppSynchronize(ST_DOMAIN);
        if (STEnabled(ST_REC_KEY) && !self.processing) {
            [self beginFastPostProcess];
        }
    }
}

- (void)hudTapped {
    [self cancelProcessing];
}

- (void)cancelProcessing {
    if (!self.processing && !self.waitingVideo && !self.exportSession) { STHideHUD(); return; }
    self.cancelled = YES;
    self.processing = NO;
    self.waitingVideo = NO;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    [self.exportSession cancelExport];
    self.exportSession = nil;
    [self.videoReader cancelReading];
    self.videoReader = nil;
    [self.audioReader cancelReading];
    self.audioReader = nil;
    if (self.videoWriter && self.videoWriter.status == AVAssetWriterStatusWriting) [self.videoWriter cancelWriting];
    self.videoWriter = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (self.tempVideoURL) { [fm removeItemAtURL:self.tempVideoURL error:nil]; self.tempVideoURL = nil; }
    if (self.tempFinalURL) { [fm removeItemAtURL:self.tempFinalURL error:nil]; self.tempFinalURL = nil; }
    STHideHUD();
    STShowResultAlert(@"录屏套壳", @"已取消套壳。");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.processing && !self.waitingVideo) [self releaseFastHoleBuffer];
    });
}

- (void)failWithMessage:(NSString *)message {
    if (self.cancelled) return;
    [self releaseFastHoleBuffer];
    self.processing = NO;
    self.exportSession = nil;
    STHideHUD();
    STShowResultAlert(@"录屏套壳", message);
}

- (void)beginPostProcess {
    if (self.processing || self.waitingVideo) return;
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
    self.waitingVideo = YES;
    [self findRecentVideoWithAttempts:12];
}

- (void)beginFastPostProcess {
    if (self.processing || self.waitingVideo) return;
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    UIImage *checkShell = nil;
    STQuad checkQuad;
    if (!active || ![active readOverlayImage:&checkShell quad:&checkQuad]) {
        STShowResultAlert(@"录屏套壳", @"请先在「套壳选择」中选用一套自定义素材。");
        return;
    }
    self.waitingVideo = YES;
    [self scanDCIMWithAttempts:10 previousSize:-1];
}

- (NSURL *)newestDCIMRecordingWithSize:(long long *)outSize {
    NSDate *since = self.recordStartDate ? [self.recordStartDate dateByAddingTimeInterval:-3] : [NSDate dateWithTimeIntervalSinceNow:-180];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *best = nil;
    NSDate *bestDate = nil;
    long long bestSize = 0;
    NSArray<NSString *> *roots = @[@"/var/mobile/Media/DCIM", @"/var/mobile/Media/Photos"];
    for (NSString *root in roots) {
        NSArray<NSString *> *top = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *name in top) {
            if (name.length == 0 || [name hasPrefix:@"."]) continue;
            NSString *full = [root stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if (!attrs) continue;
            BOOL isDir = [attrs[NSFileType] isEqualToString:NSFileTypeDirectory];
            if (isDir) {
                // Creating a recording updates its immediate DCIM/Photos folder's mtime.
                NSDate *dirMod = attrs[NSFileModificationDate];
                if (!dirMod || [dirMod compare:since] == NSOrderedAscending) continue;
                NSArray<NSString *> *subs = [fm contentsOfDirectoryAtPath:full error:nil];
                for (NSString *sub in subs) {
                    if (sub.length == 0 || [sub hasPrefix:@"."]) continue;
                    NSString *ext = sub.pathExtension.lowercaseString;
                    if (![ext isEqualToString:@"mov"] && ![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"m4v"]) continue;
                    NSString *subFull = [full stringByAppendingPathComponent:sub];
                    NSDictionary *a = [fm attributesOfItemAtPath:subFull error:nil];
                    if (!a) continue;
                    long long size = [a[NSFileSize] longLongValue];
                    if (size < 20000) continue;
                    NSDate *mod = a[NSFileModificationDate];
                    if (!mod || [mod compare:since] == NSOrderedAscending) continue;
                    if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
                        best = [NSURL fileURLWithPath:subFull]; bestDate = mod; bestSize = size;
                    }
                }
            } else {
                NSString *ext = name.pathExtension.lowercaseString;
                if (![ext isEqualToString:@"mov"] && ![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"m4v"]) continue;
                long long size = [attrs[NSFileSize] longLongValue];
                if (size < 20000) continue;
                NSDate *mod = attrs[NSFileModificationDate];
                if (!mod || [mod compare:since] == NSOrderedAscending) continue;
                if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
                    best = [NSURL fileURLWithPath:full]; bestDate = mod; bestSize = size;
                }
            }
        }
    }
    if (outSize) *outSize = bestSize;
    return best;
}

- (void)scanDCIMWithAttempts:(NSInteger)attempts previousSize:(long long)previousSize {
    long long size = 0;
    NSURL *url = [self newestDCIMRecordingWithSize:&size];
    BOOL stable = url && size > 20000 && (previousSize < 0 || size == previousSize);
    if (stable) {
        NSLog(@"[ScreenshotTools][Perf] dcimStable size=%lld wait=%.2fs", size,
              self.recordStartDate ? -[self.recordStartDate timeIntervalSinceNow] : -1);
        self.waitingVideo = NO;
        [self promptAudioForURL:url];
        return;
    }
    if (attempts > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self scanDCIMWithAttempts:attempts - 1 previousSize:(url ? size : previousSize)];
        });
    } else {
        self.waitingVideo = NO;
        [self beginPostProcess];
    }
}

- (void)promptAudioForURL:(NSURL *)fileURL {
    NSURL *bgmURL = STBGMFileURL();
    if (STEnabled(ST_REC_ASK_KEY) && bgmURL) {
        NSString *name = bgmURL.lastPathComponent;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"录屏套壳"
            message:@"请选择音频：使用 BGM 还是保留原视频音频？"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"使用 BGM（%@）", name] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            STDismissSystemAlert();
            [self processAssetURL:fileURL useBGM:YES];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"使用原视频音频" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            STDismissSystemAlert();
            [self processAssetURL:fileURL useBGM:NO];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
            STDismissSystemAlert();
        }]];
        STPresentSystemAlert(alert);
    } else {
        [self processAssetURL:fileURL useBGM:NO];
    }
}

- (void)processAssetURL:(NSURL *)fileURL useBGM:(BOOL)useBGM {
    NSLog(@"[ScreenshotTools][Perf] userAudioChoice useBGM=%@", useBGM ? @"YES" : @"NO");
    if (self.processing) return;
    self.processing = YES;
    CFTimeInterval assetStart = CACurrentMediaTime();
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    NSLog(@"[ScreenshotTools][Perf] createURLAsset=%.3fs file=%@", CACurrentMediaTime()-assetStart, fileURL.lastPathComponent);
    [self exportAsset:asset useBGM:useBGM];
}

- (void)findRecentVideoWithAttempts:(NSInteger)attempts {
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit = 1;
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options];
    PHAsset *asset = result.firstObject;
    BOOL fresh = NO;
    if (asset && asset.creationDate) {
        if (self.baselineVideoID && [asset.localIdentifier isEqualToString:self.baselineVideoID]) {
            fresh = NO;
        } else if (self.recordStartDate) {
            fresh = [asset.creationDate compare:[self.recordStartDate dateByAddingTimeInterval:-3]] != NSOrderedAscending;
        } else {
            fresh = (-[asset.creationDate timeIntervalSinceNow] <= 600);
        }
    }
    if (fresh) {
        self.waitingVideo = NO;
        self.recordStartDate = nil;
        self.baselineVideoID = nil;
        [self promptAudioForAsset:asset];
        return;
    }
    if (attempts > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self findRecentVideoWithAttempts:attempts - 1];
        });
    } else {
        self.waitingVideo = NO;
        [self failWithMessage:@"未找到刚录制的屏幕视频，请稍后再试。"];
    }
}

- (void)promptAudioForAsset:(PHAsset *)asset {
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

- (void)releaseFastHoleBuffer {
    if (self.fastHoleBuffer) {
        CVPixelBufferRelease(self.fastHoleBuffer);
        self.fastHoleBuffer = NULL;
    }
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
            [self releaseFastHoleBuffer];
            NSLog(@"[ScreenshotTools][Perf] photoSave completion success=%@", success ? @"YES" : @"NO");
            if (success) [self notifyMessage:@"录屏套壳完成，已保存到照片。"];
            else [self failWithMessage:@"保存视频失败，请重试。"];
        });
    }];
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:NO];
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA {
    self.cancelled = NO;
    [self releaseFastHoleBuffer];
    self.exportStartTime = CACurrentMediaTime();
    self.readerStartTime = 0; self.videoDoneTime = 0; self.audioDoneTime = 0;
    self.failDetail = nil;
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
    CGFloat shellW = shell.size.width, shellH = shell.size.height;
    if (shellW <= 0 || shellH <= 0) {
        [self failWithMessage:@"套壳素材尺寸无效。"];
        return;
    }
    // Same canvas as screenshot framing: template PNG dimensions, uniformly
    // scaled down only if too large for H.264.
    CGFloat scale = MIN(1.0, 1920.0 / MAX(shellW, shellH));
    size_t outW = (size_t)lround(shellW * scale), outH = (size_t)lround(shellH * scale);
    if (outW & 1) outW--;
    if (outH & 1) outH--;
    if (outW < 16 || outH < 16) { [self failWithMessage:@"套壳素材尺寸无效。"]; return; }

    NSString *tempDir = NSTemporaryDirectory();
    NSURL *videoOnlyURL = [NSURL fileURLWithPath:[tempDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STRecVideo_%@.mov", NSUUID.UUID.UUIDString]]];
    [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:sourceAsset error:&error];
    if (!reader) { [self failWithMessage:@"无法读取录屏视频。"]; return; }
    // Prefer native 8-bit NV12 decode (no per-frame BGRA conversion; Core Image converts on GPU).
    // If the native pipeline fails, the frame loop retries once with BGRA for compatibility.
    NSDictionary *readerSettings = forceBGRA
        ? @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}
        : @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    AVAssetReaderTrackOutput *videoOut = [[AVAssetReaderTrackOutput alloc] initWithTrack:sourceVideo outputSettings:readerSettings];
    videoOut.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:videoOut]) { [self failWithMessage:@"无法读取录屏视频轨道。"]; return; }
    [reader addOutput:videoOut];
    self.videoReader = reader;
    self.tempVideoURL = videoOnlyURL;

    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:videoOnlyURL fileType:AVFileTypeQuickTimeMovie error:&error];
    if (!writer) { [self failWithMessage:@"无法创建录屏套壳文件。"]; return; }
    double sourceFPS = sourceVideo.nominalFrameRate;
    if (sourceFPS <= 1.0) {
        double frameDur = CMTimeGetSeconds(sourceVideo.minFrameDuration);
        sourceFPS = frameDur > 0.0001 ? 1.0 / frameDur : 30.0;
    }
    int expectedFPS = MAX(1, (int)lround(sourceFPS));
    NSDictionary *compression = @{
        AVVideoAverageBitRateKey: @(MAX(1500000LL, (long long)outW * (long long)outH * 4)),
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
        AVVideoMaxKeyFrameIntervalKey: @(MAX(30, expectedFPS)),
        AVVideoExpectedSourceFrameRateKey: @(expectedFPS)
    };
    NSDictionary *writerSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(outW),
        AVVideoHeightKey: @(outH),
        AVVideoCompressionPropertiesKey: compression
    };
    AVAssetWriterInput *videoIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:writerSettings];
    videoIn.expectsMediaDataInRealTime = NO;
    NSDictionary *bufferAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(outW),
        (id)kCVPixelBufferHeightKey: @(outH),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:videoIn sourcePixelBufferAttributes:bufferAttrs];
    if (![writer canAddInput:videoIn]) { [self failWithMessage:@"无法写入录屏套壳视频。"]; return; }
    [writer addInput:videoIn];
    self.videoWriter = writer;

    // Fast path: when using the original audio only, pass compressed audio samples
    // directly through AVAssetReader -> AVAssetWriter (no PCM decode/AAC re-encode).
    NSURL *audioBgmURL = STBGMFileURL();
    AVURLAsset *audioBgmAsset = (useBGM && audioBgmURL) ? [AVURLAsset URLAssetWithURL:audioBgmURL options:nil] : nil;
    AVAssetTrack *audioBgmTrack = [[audioBgmAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    BOOL audioBgmActive = (useBGM && audioBgmTrack && CMTimeGetSeconds(audioBgmAsset.duration) > 0.05);
    BOOL audioKeepOriginal = !audioBgmActive || !STFlag(ST_REC_BGM_MUTE_KEY, NO);
    AVAssetTrack *sourceAudio = [[sourceAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    AVAssetReader *audioReader = nil;
    AVAssetReaderAudioMixOutput *audioOut = nil;
    AVAssetReaderTrackOutput *audioPassthroughOut = nil;
    AVAssetWriterInput *audioIn = nil;
    BOOL hasAudio = NO;
    BOOL audioPassthrough = NO;

    if (!audioBgmActive && audioKeepOriginal && sourceAudio) {
        NSArray *descriptions = sourceAudio.formatDescriptions;
        CMFormatDescriptionRef formatHint = descriptions.count ? (__bridge CMFormatDescriptionRef)descriptions.firstObject : NULL;
        AVAssetReaderTrackOutput *passOut = [[AVAssetReaderTrackOutput alloc] initWithTrack:sourceAudio outputSettings:nil];
        passOut.alwaysCopiesSampleData = NO;
        if ([reader canAddOutput:passOut] && formatHint) {
            AVAssetWriterInput *passIn = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:nil sourceFormatHint:formatHint];
            passIn.expectsMediaDataInRealTime = NO;
            if ([writer canAddInput:passIn]) {
                [reader addOutput:passOut];
                [writer addInput:passIn];
                audioPassthroughOut = passOut;
                audioIn = passIn;
                hasAudio = YES;
                audioPassthrough = YES;
            }
        }
    }

    // BGM needs mixing, so decode only this branch to PCM and encode AAC once in the same writer.
    if (!audioPassthrough && ((audioKeepOriginal && sourceAudio) || audioBgmActive)) {
        AVMutableComposition *audioComp = [AVMutableComposition composition];
        NSMutableArray<AVAudioMixInputParameters *> *mixParams = [NSMutableArray array];
        if (audioKeepOriginal && sourceAudio) {
            AVMutableCompositionTrack *track = [audioComp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceAudio atTime:kCMTimeZero error:&error];
            AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
            [params setVolume:1.0f atTime:kCMTimeZero];
            [mixParams addObject:params];
        }
        if (audioBgmActive) {
            AVMutableCompositionTrack *track = [audioComp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            CMTime total = sourceAsset.duration, cursor = kCMTimeZero;
            while (CMTimeCompare(cursor, total) < 0) {
                CMTime remaining = CMTimeSubtract(total, cursor);
                CMTime segment = CMTimeMinimum(audioBgmAsset.duration, remaining);
                if (CMTimeGetSeconds(segment) <= 0.02) break;
                [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, segment) ofTrack:audioBgmTrack atTime:cursor error:&error];
                cursor = CMTimeAdd(cursor, segment);
            }
            AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
            [params setVolume:1.0f atTime:kCMTimeZero];
            [mixParams addObject:params];
        }
        AVAssetReader *aReader = [[AVAssetReader alloc] initWithAsset:audioComp error:&error];
        if (aReader) {
            NSDictionary *pcmSettings = @{
                (id)AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @2,
                AVLinearPCMBitDepthKey: @16,
                AVLinearPCMIsFloatKey: @NO,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsNonInterleaved: @NO
            };
            AVAssetReaderAudioMixOutput *aOut = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:audioComp.tracks audioSettings:pcmSettings];
            AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
            audioMix.inputParameters = mixParams;
            aOut.audioMix = audioMix;
            if ([aReader canAddOutput:aOut]) {
                [aReader addOutput:aOut];
                if ([aReader startReading]) { audioReader = aReader; audioOut = aOut; hasAudio = YES; }
            }
        }
        if (hasAudio) {
            NSDictionary *aacSettings = @{
                (id)AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @2,
                AVEncoderBitRateKey: @128000
            };
            audioIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aacSettings];
            audioIn.expectsMediaDataInRealTime = NO;
            if ([writer canAddInput:audioIn]) [writer addInput:audioIn];
            else { audioIn = nil; hasAudio = NO; audioReader = nil; audioOut = nil; }
        }
    }
    self.audioReader = audioReader;
    self.audioPassthroughUsed = audioPassthrough;

    if (![reader startReading]) { [self failWithMessage:@"无法开始读取录屏视频。"]; return; }
    if (![writer startWriting]) { [reader cancelReading]; [self failWithMessage:@"无法开始写入录屏套壳视频。"]; return; }
    [writer startSessionAtSourceTime:kCMTimeZero];

    static CIContext *ciContext;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ciContext = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}];
    });
    CIImage *shellImage = [CIImage imageWithCGImage:shell.CGImage];
    if (scale != 1.0) shellImage = [shellImage imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    // Precompute the screen hole in output pixels (top-left origin) and in Core Image coordinates (bottom-left).
    double qminX = quad.p[0].x, qmaxX = quad.p[0].x, qminY = quad.p[0].y, qmaxY = quad.p[0].y;
    for (int i = 1; i < 4; i++) {
        qminX = fmin(qminX, quad.p[i].x); qmaxX = fmax(qmaxX, quad.p[i].x);
        qminY = fmin(qminY, quad.p[i].y); qmaxY = fmax(qmaxY, quad.p[i].y);
    }
    double tolQ = fmax(2.0, 0.01 * fmax(outW, outH));
    BOOL rectangular = fabs(quad.p[0].x - qminX) * scale < tolQ && fabs(quad.p[0].y - qminY) * scale < tolQ &&
                       fabs(quad.p[1].x - qmaxX) * scale < tolQ && fabs(quad.p[1].y - qminY) * scale < tolQ &&
                       fabs(quad.p[2].x - qmaxX) * scale < tolQ && fabs(quad.p[2].y - qmaxY) * scale < tolQ &&
                       fabs(quad.p[3].x - qminX) * scale < tolQ && fabs(quad.p[3].y - qmaxY) * scale < tolQ;
    CGFloat holeX = (CGFloat)(qminX * scale), holeW = (CGFloat)((qmaxX - qminX) * scale);
    CGFloat holeH = (CGFloat)((qmaxY - qminY) * scale);
    CGFloat holeCIY = (CGFloat)outH - (CGFloat)(qmaxY * scale);
    if (holeW < 8 || holeH < 8) rectangular = NO;
    STQuad quadCopy = quad;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    double duration = CMTimeGetSeconds(sourceAsset.duration);
    if (duration <= 0.01) duration = 1;

    // Fast rectangular path: rasterize the static shell canvas once. Per frame we only copy it,
    // render the scaled video into the screen hole, and blend the few shell corner/border pixels
    // that overlap the hole. This avoids running a full-canvas composite through Core Image per frame.
    NSData *holeShellData = nil;
    NSData *overlaySpansData = nil;
    BOOL useHoleRender = NO;
    if (rectangular) {
        CVPixelBufferRef shellBuffer = NULL;
        NSDictionary *shellAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(outW),
            (id)kCVPixelBufferHeightKey: @(outH),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        if (CVPixelBufferCreate(kCFAllocatorDefault, outW, outH, kCVPixelFormatType_32BGRA,
                                (__bridge CFDictionaryRef)shellAttrs, &shellBuffer) == kCVReturnSuccess && shellBuffer) {
            [ciContext render:shellImage toCVPixelBuffer:shellBuffer bounds:CGRectMake(0, 0, outW, outH) colorSpace:colorSpace];
            CVPixelBufferLockBaseAddress(shellBuffer, kCVPixelBufferLock_ReadOnly);
            const uint8_t *srcBase = CVPixelBufferGetBaseAddress(shellBuffer);
            size_t srcBpr = CVPixelBufferGetBytesPerRow(shellBuffer);
            if (srcBase) {
                size_t rowBytes = (size_t)outW * 4;
                NSMutableData *data = [NSMutableData dataWithLength:rowBytes * outH];
                uint8_t *dstBase = data.mutableBytes;
                for (size_t y = 0; y < outH; y++) memcpy(dstBase + y * rowBytes, srcBase + y * srcBpr, rowBytes);
                holeShellData = data;

                useHoleRender = YES;
            }
            CVPixelBufferUnlockBaseAddress(shellBuffer, kCVPixelBufferLock_ReadOnly);
        }
        if (shellBuffer) CVPixelBufferRelease(shellBuffer);
    }
    int fastHolePX = 0, fastHolePY = 0, fastHolePW = 0, fastHolePH = 0;
    if (useHoleRender) {
        fastHolePX = MAX(0, MIN((int)outW - 1, (int)lround(holeX)));
        fastHolePY = MAX(0, MIN((int)outH - 1, (int)lround((CGFloat)outH - holeCIY - holeH)));
        fastHolePW = MAX(1, MIN((int)outW - fastHolePX, (int)lround(holeW)));
        fastHolePH = MAX(1, MIN((int)outH - fastHolePY, (int)lround(holeH)));
        NSMutableData *spans = [NSMutableData data];
        const uint8_t *dstBase = holeShellData.bytes;
        size_t rowBytes = (size_t)outW * 4;
        int hx1 = fastHolePX + fastHolePW - 1, hy1 = fastHolePY + fastHolePH - 1;
        for (int y = fastHolePY; y <= hy1; y++) {
            const uint8_t *row = dstBase + (size_t)y * rowBytes;
            int start = -1;
            for (int x = fastHolePX; x <= hx1; x++) {
                uint8_t a = row[(size_t)x * 4 + 3];
                if (a > 0) { if (start < 0) start = x; }
                else if (start >= 0) {
                    STHoleOverlaySpan sp = { y, start, x - 1 };
                    [spans appendBytes:&sp length:sizeof(sp)];
                    start = -1;
                }
            }
            if (start >= 0) {
                STHoleOverlaySpan sp = { y, start, hx1 };
                [spans appendBytes:&sp length:sizeof(sp)];
            }
        }
        overlaySpansData = spans;
    }

    STShowHUD();
    STUpdateHUD(0);
    dispatch_queue_t finishQueue = dispatch_queue_create("com.netskao.screenshottools.recfinish", DISPATCH_QUEUE_SERIAL);
    __block NSUInteger processedFrameCount = 0;
    __block double videoReadSeconds = 0;
    __block double videoWorkSeconds = 0;
    __block double audioReadSeconds = 0;
    __block double audioWorkSeconds = 0;
    __block NSInteger pendingInputs = hasAudio ? 2 : 1;
    __block BOOL finishStarted = NO;
    __block BOOL attemptAborted = NO;
    void (^finishWriterIfReady)(void) = ^{
        dispatch_async(finishQueue, ^{
            if (attemptAborted) return;
            pendingInputs -= 1;
            if (pendingInputs > 0 || finishStarted) return;
            finishStarted = YES;
            [writer finishWritingWithCompletionHandler:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    CFTimeInterval completedAt = CACurrentMediaTime();
                    NSLog(@"[ScreenshotTools][Perf] total=%.2fs video=%.2fs audio=%.2fs readV=%.2fs workV=%.2fs readA=%.2fs workA=%.2fs frames=%lu fps=%.1f audioPass=%@ output=%zux%zu",
                          completedAt - self.exportStartTime,
                          self.videoDoneTime > 0 && self.readerStartTime > 0 ? self.videoDoneTime - self.readerStartTime : -1,
                          self.audioDoneTime > 0 && self.readerStartTime > 0 ? self.audioDoneTime - self.readerStartTime : -1,
                          videoReadSeconds, videoWorkSeconds, audioReadSeconds, audioWorkSeconds,
                          (unsigned long)processedFrameCount,
                          (self.videoDoneTime > self.readerStartTime) ? processedFrameCount / (self.videoDoneTime-self.readerStartTime) : 0,
                          audioPassthrough ? @"YES" : @"NO", outW, outH);
                    if (writer.status != AVAssetWriterStatusCompleted) {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:@"录屏套壳视频渲染失败。"];
                        return;
                    }
                    [self saveVideoAtURL:videoOnlyURL];
                });
            }];
        });
    };

    dispatch_queue_t videoQueue = dispatch_queue_create("com.netskao.screenshottools.recvideo", DISPATCH_QUEUE_SERIAL);
    __block BOOL videoFinished = NO;
    __block CFTimeInterval lastHUD = 0;
    [videoIn requestMediaDataWhenReadyOnQueue:videoQueue usingBlock:^{
        while (videoIn.isReadyForMoreMediaData && !videoFinished) {
            if (self.cancelled) { videoFinished = YES; [videoIn markAsFinished]; return; }
            CFTimeInterval videoReadStart = CACurrentMediaTime();
            CMSampleBufferRef sample = [videoOut copyNextSampleBuffer];
            videoReadSeconds += CACurrentMediaTime() - videoReadStart;
            if (!sample) {
                videoFinished = YES;
                self.videoDoneTime = CACurrentMediaTime();
                [videoIn markAsFinished];
                finishWriterIfReady();
                break;
            }
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
            double ptsSeconds = CMTimeGetSeconds(pts);
            CFTimeInterval videoWorkStart = CACurrentMediaTime();
            CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sample);
            CVPixelBufferRef outputBuffer = NULL;
            BOOL wrote = NO;
            if (pixelBuffer && adaptor.pixelBufferPool) {
                if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool, &outputBuffer) == kCVReturnSuccess && outputBuffer) {
                    CGRect canvas = CGRectMake(0, 0, outW, outH);
                    CIImage *source = [CIImage imageWithCVPixelBuffer:pixelBuffer options:@{kCIImageColorSpace: [NSNull null]}];
                    CGRect extent = source.extent;
                    if (extent.size.width > 0 && extent.size.height > 0) {
                        CGFloat sw = extent.size.width, sh = extent.size.height;
                        CGFloat scaleX = holeW / sw, scaleY = holeH / sh;
                        CIImage *normalized = (extent.origin.x == 0 && extent.origin.y == 0)
                            ? source
                            : [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
                        if (useHoleRender && holeShellData && overlaySpansData) {
                            // Copy the pre-rendered shell into the output buffer.
                            const uint8_t *shellBytes = holeShellData.bytes;
                            size_t rowBytes = (size_t)outW * 4;
                            CVPixelBufferLockBaseAddress(outputBuffer, 0);
                            uint8_t *dstBase = CVPixelBufferGetBaseAddress(outputBuffer);
                            size_t dstBpr = CVPixelBufferGetBytesPerRow(outputBuffer);
                            if (dstBase) {
                                for (size_t y = 0; y < outH; y++) memcpy(dstBase + y * dstBpr, shellBytes + y * rowBytes, rowBytes);
                            }
                            CVPixelBufferUnlockBaseAddress(outputBuffer, 0);
                            // Render only the scaled video frame directly into the hole area of the output buffer.
                            CIImage *scaled = [normalized imageByApplyingTransform:CGAffineTransformMakeScale(scaleX, scaleY)];
                            CIImage *placed = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(holeX, holeCIY)];
                            [ciContext render:placed toCVPixelBuffer:outputBuffer bounds:CGRectMake(holeX, holeCIY, holeW, holeH) colorSpace:colorSpace];
                            // Restore shell pixels that overlap the hole (rounded corners, bezel).
                            if (overlaySpansData.length > 0) {
                                CVPixelBufferLockBaseAddress(outputBuffer, 0);
                                dstBase = CVPixelBufferGetBaseAddress(outputBuffer);
                                dstBpr = CVPixelBufferGetBytesPerRow(outputBuffer);
                                if (dstBase) {
                                    const STHoleOverlaySpan *spans = overlaySpansData.bytes;
                                    size_t spanCount = overlaySpansData.length / sizeof(STHoleOverlaySpan);
                                    for (size_t i = 0; i < spanCount; i++) {
                                        int y = spans[i].y;
                                        if (y < 0 || y >= (int)outH) continue;
                                        uint8_t *row = dstBase + (size_t)y * dstBpr;
                                        const uint8_t *srow = shellBytes + (size_t)y * rowBytes;
                                        for (int x = spans[i].x0; x <= spans[i].x1; x++) {
                                            const uint8_t *sp = srow + (size_t)x * 4;
                                            uint8_t a = sp[3];
                                            if (!a) continue;
                                            uint8_t *dp = row + (size_t)x * 4;
                                            unsigned inv = 255u - a;
                                            dp[0] = (uint8_t)(sp[0] + (dp[0] * inv + 127u) / 255u);
                                            dp[1] = (uint8_t)(sp[1] + (dp[1] * inv + 127u) / 255u);
                                            dp[2] = (uint8_t)(sp[2] + (dp[2] * inv + 127u) / 255u);
                                            dp[3] = 255;
                                        }
                                    }
                                }
                                CVPixelBufferUnlockBaseAddress(outputBuffer, 0);
                            }
                            wrote = [adaptor appendPixelBuffer:outputBuffer withPresentationTime:pts];
                            if (!wrote) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                        } else {
                            CIImage *render = nil;
                            if (rectangular) {
                                CIImage *scaled = [normalized imageByApplyingTransform:CGAffineTransformMakeScale(scaleX, scaleY)];
                                if (scaled) {
                                    CIImage *placed = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(holeX, holeCIY)];
                                    render = [shellImage imageByCompositingOverImage:[placed imageByCroppingToRect:canvas]];
                                }
                            } else {
                                CIFilter *warp = [CIFilter filterWithName:@"CIPerspectiveTransform"];
                                [warp setValue:normalized forKey:kCIInputImageKey];
                                NSArray<NSString *> *keys = @[@"inputTopLeft", @"inputTopRight", @"inputBottomRight", @"inputBottomLeft"];
                                for (int i = 0; i < 4; i++) {
                                    CGFloat x = quadCopy.p[i].x * scale;
                                    CGFloat y = (shellH - quadCopy.p[i].y) * scale;
                                    [warp setValue:[CIVector vectorWithX:x Y:y] forKey:keys[i]];
                                }
                                CIImage *background = warp.outputImage;
                                if (background) render = [shellImage imageByCompositingOverImage:[background imageByCroppingToRect:canvas]];
                            }
                            if (render) {
                                [ciContext render:render toCVPixelBuffer:outputBuffer bounds:canvas colorSpace:colorSpace];
                                wrote = [adaptor appendPixelBuffer:outputBuffer withPresentationTime:pts];
                                if (!wrote) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                            }
                        }
                    }
                    CVPixelBufferRelease(outputBuffer);
                }
            }
            CFRelease(sample);
            videoWorkSeconds += CACurrentMediaTime() - videoWorkStart;
            if (!wrote) {
                videoFinished = YES;
                attemptAborted = YES;
                [reader cancelReading];
                [writer cancelWriting];
                self.videoReader = nil;
                self.videoWriter = nil;
                self.audioReader = nil;
                NSString *detail = self.failDetail ?: @"";
                BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled) return;
                    if (retryWithBGRA) {
                        NSLog(@"[ScreenshotTools][Perf] native NV12 render failed (%@), retry BGRA", detail);
                        [self releaseFastHoleBuffer];
                        [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                    } else {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                    }
                });
                break;
            }
            processedFrameCount++;
            CFTimeInterval now = CACurrentMediaTime();
            if (now - lastHUD > 0.1) {
                lastHUD = now;
                float progress = (float)MIN(1.0, ptsSeconds / duration) * 0.96f;
                dispatch_async(dispatch_get_main_queue(), ^{ STUpdateHUD(progress); });
            }
        }
    }];
    if (hasAudio && audioIn && (audioOut || audioPassthroughOut)) {
        dispatch_queue_t audioQueue = dispatch_queue_create("com.netskao.screenshottools.recaudio", DISPATCH_QUEUE_SERIAL);
        __block BOOL audioFinished = NO;
        [audioIn requestMediaDataWhenReadyOnQueue:audioQueue usingBlock:^{
            while (audioIn.isReadyForMoreMediaData && !audioFinished) {
                if (self.cancelled || attemptAborted) { audioFinished = YES; [audioIn markAsFinished]; return; }
                CFTimeInterval audioReadStart = CACurrentMediaTime();
                CMSampleBufferRef sample = audioPassthrough ? [audioPassthroughOut copyNextSampleBuffer] : [audioOut copyNextSampleBuffer];
                audioReadSeconds += CACurrentMediaTime() - audioReadStart;
                if (!sample) {
                    audioFinished = YES;
                    self.audioDoneTime = CACurrentMediaTime();
                    [audioIn markAsFinished];
                    finishWriterIfReady();
                    break;
                }
                CFTimeInterval audioWorkStart = CACurrentMediaTime();
                BOOL ok = [audioIn appendSampleBuffer:sample];
                CFRelease(sample);
                audioWorkSeconds += CACurrentMediaTime() - audioWorkStart;
                if (!ok) {
                    audioFinished = YES;
                    [audioIn markAsFinished];
                    finishWriterIfReady();
                    break;
                }
            }
        }];
    }
    // colorSpace is retained by the block usage above; release after copy in block? keep alive via static leak-safe
    // (tiny one-off color space; harmless to leak per export)
}

- (void)finishAudioAndExport:(NSURL *)videoOnlyURL sourceAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    if (self.cancelled) return;
    AVURLAsset *videoAsset = [AVURLAsset URLAssetWithURL:videoOnlyURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *videoTrackSrc = [[videoAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!videoTrackSrc) { [self failWithMessage:@"录屏套壳视频生成失败。"]; return; }
    NSURL *bgmURL = STBGMFileURL();
    AVURLAsset *bgmAsset = (useBGM && bgmURL) ? [AVURLAsset URLAssetWithURL:bgmURL options:nil] : nil;
    AVAssetTrack *bgmAudio = [[bgmAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    BOOL bgmActive = (useBGM && bgmAudio && CMTimeGetSeconds(bgmAsset.duration) > 0.05);
    BOOL keepOriginal = !bgmActive || !STFlag(ST_REC_BGM_MUTE_KEY, NO);
    AVAssetTrack *sourceAudio = [[sourceAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!bgmActive && !sourceAudio) {
        // No audio at all: the rendered video is final.
        [self saveVideoAtURL:videoOnlyURL];
        return;
    }
    NSError *error = nil;
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *vTrack = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![vTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, videoAsset.duration) ofTrack:videoTrackSrc atTime:kCMTimeZero error:&error]) {
        [self failWithMessage:@"无法合成录屏套壳视频。"];
        return;
    }
    NSInteger audioTracks = 0;
    if (keepOriginal && sourceAudio) {
        AVMutableCompositionTrack *aTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        if ([aTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceAudio atTime:kCMTimeZero error:&error]) audioTracks++;
    }
    if (bgmActive) {
        AVMutableCompositionTrack *bTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        CMTime total = composition.duration, cursor = kCMTimeZero;
        while (CMTimeCompare(cursor, total) < 0) {
            CMTime remaining = CMTimeSubtract(total, cursor);
            CMTime segment = CMTimeMinimum(bgmAsset.duration, remaining);
            if (CMTimeGetSeconds(segment) <= 0.02) break;
            if ([bTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, segment) ofTrack:bgmAudio atTime:cursor error:&error]) audioTracks++;
            cursor = CMTimeAdd(cursor, segment);
        }
    }
    NSMutableArray<AVAudioMixInputParameters *> *mixParams = [NSMutableArray array];
    for (AVCompositionTrack *track in composition.tracks) {
        if (![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
        [params setVolume:1.0f atTime:kCMTimeZero];
        [mixParams addObject:params];
    }
    AVMutableAudioMix *audioMix = nil;
    if (mixParams.count > 1) {
        audioMix = [AVMutableAudioMix audioMix];
        audioMix.inputParameters = mixParams;
    }
    NSString *finalPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STRecFrame_%@.mov", NSUUID.UUID.UUIDString]];
    NSURL *finalURL = [NSURL fileURLWithPath:finalPath];
    [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
    self.tempFinalURL = finalURL;
    NSString *preset = (audioMix || audioTracks > 1) ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough;
    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition presetName:preset];
    if (!exportSession) { [self failWithMessage:@"无法创建录屏套壳导出任务。"]; return; }
    exportSession.outputURL = finalURL;
    exportSession.outputFileType = AVFileTypeQuickTimeMovie;
    exportSession.shouldOptimizeForNetworkUse = NO;
    if (audioMix) exportSession.audioMix = audioMix;
    self.exportSession = exportSession;
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *timer) {
        STUpdateHUD(0.72f + (float)exportSession.progress * 0.28f);
    }];
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.cancelled) return;
            [self.progressTimer invalidate];
            self.progressTimer = nil;
            [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
            if (exportSession.status == AVAssetExportSessionStatusCompleted) {
                STUpdateHUD(1.0f);
                [self saveVideoAtURL:finalURL];
            } else {
                [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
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
