#import "STRecord.h"
#import "STWatermark.h"
#import "STShared.h"
#import "STAlbumSaver.h"
#import "STFrame.h"
#import "STIcons.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/message.h>
#import <objc/runtime.h>

// ---------------------------------------------------------------- alert window
static UIWindow *gAlertWindow;
static UIViewController *gAlertRoot;

static UIWindowScene *STActiveScene(void) {
    UIWindowScene *fallback = nil;
    UIWindowScene *anyScene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen) continue;
        if (!anyScene) anyScene = scene;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (!fallback) fallback = scene;
        for (UIWindow *w in scene.windows) {
            NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            if ([cls containsString:@"Screenshot"]) continue;
            if (!w.hidden) return scene;
        }
    }
    return fallback ?: anyScene;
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

static void STShowResultAlert(NSString *title, NSString *message);
typedef void (^STBGMChoiceHandler)(BOOL useBGM, NSURL *bgmURL);

// BGM 选择走系统弹窗（UIAlertController）：每首已导入 BGM 一个选项，
// 「不使用 BGM（保留原声）」即取消语义，点选后先收弹窗窗口再回调，
// 绝不让录屏流程等在一个已消失的提示上。
static void STPresentBGMChooser(NSArray<NSURL *> *bgms, STBGMChoiceHandler handler) {
    NSArray<NSURL *> *tracks = bgms ?: @[];
    NSString *message = tracks.count
        ? [NSString stringWithFormat:@"已导入 BGM（%lu 首）", (unsigned long)tracks.count]
        : @"还没有导入 BGM";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"选择录屏 BGM"
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    for (NSURL *url in tracks) {
        NSString *name = url.lastPathComponent.stringByDeletingPathExtension;
        if (!name.length) name = url.lastPathComponent;
        [alert addAction:[UIAlertAction actionWithTitle:name
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(__unused UIAlertAction *action) {
            dispatch_async(dispatch_get_main_queue(), ^{
                STDismissSystemAlert();
                @try { if (handler) handler(YES, url); }
                @catch (__unused NSException *e) { STShowResultAlert(@"录屏套壳", @"读取 BGM 失败，请换一首音乐。"); }
            });
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"不使用 BGM（保留原声）"
                                               style:UIAlertActionStyleCancel
                                             handler:^(__unused UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STDismissSystemAlert();
            @try { if (handler) handler(NO, nil); }
            @catch (__unused NSException *e) {}
        });
    }]];
    STPresentSystemAlert(alert);
}

static void STShowResultAlert(NSString *title, NSString *message) {
    if (!STNoticeAllowedForText(message.length ? message : title)) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        STDismissSystemAlert();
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

// 区域录屏自建的系统录屏模块实例（没加进控制中心时 principalClass
// 现建）：录屏结束/状态清理前必须保活，模块死了录屏会被系统收掉。
static id gSTRegionRecordModule;

// 区域录屏悬浮层：录的时候只留选区框 + 框上暂停/继续、结束键，
// 动作卡片/底部按键等其它 chrome 已在点录屏时退出框选消失。
// 悬浮层整棵排除抓屏+克隆捕获（disableUpdateMask bit1 截图、
// bit4 录屏/镜像）：主人看得见、点得到，但框和按键不进录屏
// 画面，成品里也不会有。防御式设置，私有键不在也不崩。
static BOOL STSetSystemScreenRecording(BOOL selected);
static STHUDWindow *gRegionOverlayWindow;
static UIButton *gRegionPauseButton;
static UIButton *gRegionEndButton;
static void STExcludeRegionOverlayLayer(CALayer *layer) {
    if (!layer) return;
    SEL sel = NSSelectorFromString(@"disableUpdateMask");
    if ([layer respondsToSelector:sel]) {
        @try {
            NSUInteger mask = [[layer valueForKey:@"disableUpdateMask"]
                unsignedIntegerValue];
            [layer setValue:@(mask | (1 << 1) | (1 << 4))
                     forKey:@"disableUpdateMask"];
        } @catch (__unused NSException *e) {}
    }
    for (CALayer *sub in layer.sublayers)
        STExcludeRegionOverlayLayer(sub);
}
static void STExcludeRegionOverlayFromCapture(UIView *view) {
    if (!view) return;
    STExcludeRegionOverlayLayer(view.layer);
    for (UIView *sub in view.subviews)
        STExcludeRegionOverlayFromCapture(sub);
}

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
@property (nonatomic, strong) UIImage *rasterizedTemplate;
@property (nonatomic, copy) NSURL *chosenBGMURL;
@property (nonatomic) BOOL cancelled;
@property (nonatomic) BOOL recordPromptShown;
@property (nonatomic, strong) NSURL *pendingDCIMURL;
@property (nonatomic, strong) PHAsset *pendingPhotoAsset;
@property (nonatomic, strong) NSDate *originalVideoStartDate;
@property (nonatomic, copy) NSString *originalVideoAssetID;
@property (nonatomic) BOOL bgmChoiceDone;
@property (nonatomic) NSUInteger captureGeneration;
@property (nonatomic) NSUInteger bgmPromptToken;
@property (nonatomic) BOOL recUIShown;
@property (nonatomic) BOOL noFrameBGMOnly;   // 仅“询问 BGM”模式：录屏套壳关闭时不套壳，只处理 BGM
// 区域录屏（系统录屏版）：pending=已锁定选区、已自动触发系统
// 录屏等倒计时结束；active=这段系统录屏已认领，结束只保留选区。
@property (nonatomic) BOOL regionPending;
@property (nonatomic) BOOL regionActive;
@property (nonatomic) BOOL regionFramed;
@property (nonatomic) CGRect regionRectNorm; // 选区/会话 bounds 归一化
@property (nonatomic) CGSize regionBoundsSize;
@property (nonatomic) CGFloat regionRotation;
@property (nonatomic, strong) NSDate *regionArmedDate;
@property (nonatomic) NSUInteger regionGeneration;
// 暂停/继续/结束：系统录屏没有真暂停，暂停=停当前段、继续=起
// 新段，结束把各段拼成一条再走原管线（裁选区/套壳/BGM）。
@property (nonatomic) BOOL regionPaused;       // 已暂停，等继续/结束
@property (nonatomic) BOOL regionPauseStopping;// 暂停已点，当前段停止中
@property (nonatomic) BOOL regionResuming;     // 继续已点，新段启动中
@property (nonatomic) BOOL regionEnding;       // 结束已点，不再接受暂停/继续
@property (nonatomic, strong) NSMutableArray<NSURL *> *regionSegmentURLs;
@property (nonatomic, strong) NSDate *regionFirstStartDate;
@property (nonatomic, strong) NSDate *regionSegmentStartDate;
+ (instancetype)shared;
- (void)captureChanged;
- (void)hudTapped;
- (void)cancelProcessing;
- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM;
- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA;
- (void)releaseFastHoleBuffer;
- (void)st_runExportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA;
- (void)st_finishAudioAndExport:(NSURL *)videoOnlyURL sourceAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM;
- (void)resetRecordingSessionState;
- (void)abortPendingCaptureProcessing;
- (void)finishRecordingAndBeginProcessing;
- (void)ensureRecordUI;
- (void)abortSilentNoRecording;
- (void)finishBGMOnlyCancelled;
- (void)clearRegionState;
- (void)regionPauseResumeTapped;
- (void)regionEndTapped;
- (void)showRegionOverlay;
- (void)hideRegionOverlay;
- (void)updateRegionOverlay;
- (void)collectRegionSegmentWithAttempts:(NSInteger)attempts
                           previousSize:(long long)previousSize
                              sameCount:(NSInteger)sameCount;
- (void)startExportRegionSegments;
@end
// ---------------------------------------------------------------- progress HUD
// Compact liquid-flow progress pill (height ~ text height, dark glass + animated liquid fill).
@interface STHUDProgressView : UIView
@property(nonatomic) float progress;
- (void)stopWaveAnimation;
- (void)setTitleText:(NSString *)text;
@end
@implementation STHUDProgressView {
    UIView *_fillClip;
    CAGradientLayer *_liquid;
    CAGradientLayer *_edgeGlow;
    CAShapeLayer *_edgeMask;
    CAShapeLayer *_fillMask;
    CAShapeLayer *_crestFoam;
    CADisplayLink *_waveDisplayLink;
    CFTimeInterval _waveStartTime;
    UILabel *_titleLabel;
    UILabel *_percentLabel;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.055 alpha:0.90];
        self.layer.cornerRadius = frame.size.height / 2.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0;
        _fillClip = [[UIView alloc] initWithFrame:self.bounds];
        _fillClip.clipsToBounds = NO;
        _fillClip.backgroundColor = UIColor.clearColor;
        _fillMask = [CAShapeLayer layer];
        _fillMask.frame = self.bounds;
        _fillClip.layer.mask = _fillMask;
        [self addSubview:_fillClip];
        _liquid = [CAGradientLayer layer];
        _liquid.frame = CGRectMake(-frame.size.width, 0, frame.size.width * 2.0, frame.size.height);
        _liquid.colors = @[(id)[UIColor colorWithRed:0.025 green:0.10 blue:0.30 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.03 green:0.28 blue:0.78 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.00 green:0.53 blue:0.79 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.00 green:0.72 blue:0.72 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.26 green:0.90 blue:0.83 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.02 green:0.42 blue:0.73 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.025 green:0.10 blue:0.30 alpha:1].CGColor];
        _liquid.locations = @[@0, @0.16, @0.34, @0.48, @0.58, @0.78, @1.0];
        _liquid.startPoint = CGPointMake(0, 0.5);
        _liquid.endPoint = CGPointMake(1, 0.5);
        [_fillClip.layer addSublayer:_liquid];
        CABasicAnimation *flow = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        flow.fromValue = @(0);
        flow.toValue = @(frame.size.width);
        flow.duration = 3.2;
        flow.repeatCount = HUGE_VALF;
        flow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [_liquid addAnimation:flow forKey:@"liquidFlow"];

        _edgeGlow = [CAGradientLayer layer];
        _edgeGlow.colors = @[(id)[UIColor colorWithWhite:1 alpha:0].CGColor,
                             (id)[UIColor colorWithWhite:1 alpha:0.62].CGColor,
                             (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
        _edgeGlow.startPoint = CGPointMake(0, 0.5);
        _edgeGlow.endPoint = CGPointMake(1, 0.5);
        _edgeGlow.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
        _edgeMask = [CAShapeLayer layer];
        _edgeMask.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
        CGFloat eh = frame.size.height;
        UIBezierPath *wave = [UIBezierPath bezierPath];
        [wave moveToPoint:CGPointMake(11, 0)];
        [wave addCurveToPoint:CGPointMake(10, eh * 0.32) controlPoint1:CGPointMake(2, eh * 0.10) controlPoint2:CGPointMake(15, eh * 0.19)];
        [wave addCurveToPoint:CGPointMake(8, eh * 0.68) controlPoint1:CGPointMake(1, eh * 0.43) controlPoint2:CGPointMake(15, eh * 0.53)];
        [wave addCurveToPoint:CGPointMake(10, eh) controlPoint1:CGPointMake(2, eh * 0.83) controlPoint2:CGPointMake(14, eh * 0.92)];
        [wave addLineToPoint:CGPointMake(0, eh)];
        [wave addLineToPoint:CGPointMake(0, 0)];
        [wave closePath];
        _edgeMask.path = wave.CGPath;
        _edgeGlow.mask = _edgeMask;
        [self.layer addSublayer:_edgeGlow];

        _crestFoam = [CAShapeLayer layer];
        _crestFoam.frame = self.bounds;
        _crestFoam.strokeColor = [UIColor colorWithWhite:1 alpha:0.95].CGColor;
        _crestFoam.fillColor = UIColor.clearColor.CGColor;
        _crestFoam.lineWidth = 1.6;
        _crestFoam.lineCap = kCALineCapRound;
        [self.layer addSublayer:_crestFoam];
        _waveStartTime = CACurrentMediaTime();
        _waveDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updateWave:)];
        if (@available(iOS 15.0, *)) _waveDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 30, 30);
        else _waveDisplayLink.preferredFramesPerSecond = 30;
        [_waveDisplayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @(0.55); pulse.toValue = @(1.0); pulse.duration = 0.9;
        pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
        [_edgeGlow addAnimation:pulse forKey:@"edgePulse"];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 120, frame.size.height)];
        _titleLabel.text = @"套壳中 · 点按取消";
        _titleLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
        _titleLabel.textColor = [UIColor colorWithWhite:1 alpha:0.94];
        _titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [self addSubview:_titleLabel];
        _percentLabel = [[UILabel alloc] initWithFrame:CGRectMake(frame.size.width - 64, 0, 52, frame.size.height)];
        _percentLabel.text = @"0%";
        _percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightBold];
        _percentLabel.textColor = UIColor.whiteColor;
        _percentLabel.textAlignment = NSTextAlignmentRight;
        _percentLabel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [self addSubview:_percentLabel];
        [self setProgress:0.0f];
    }
    return self;
}
- (void)dealloc {
    [_waveDisplayLink invalidate];
    _waveDisplayLink = nil;
}
- (void)stopWaveAnimation {
    [_waveDisplayLink invalidate];
    _waveDisplayLink = nil;
}
- (void)setTitleText:(NSString *)text {
    _titleLabel.text = text;
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window == nil) [self stopWaveAnimation];
}
// Liquid "sea surface" geometry: the crest line stands up on its side, so a
// travelling sine wave reads as a rolling water surface crossing the bar.
// Amplitude tapers to 0 at both ends so the fill edge never clips the pill caps,
// and the surface drifts vertically slowly (tide) instead of a rigid wobble.
static CGFloat STLiquidSurfaceX(CGFloat y, CGFloat height, CGFloat amp, CGFloat phase) {
    if (height <= 0.5) return 0.0;
    CGFloat u = MAX(0.0, MIN(1.0, y / height));
    CGFloat taper = sin(u * M_PI);
    taper = taper * taper;
    CGFloat wave = 1.00 * sin(u * M_PI * 2.0 - phase)
                 + 0.34 * sin(u * M_PI * 4.0 - phase * 1.9 + 0.8)
                 + 0.11 * sin(u * M_PI * 7.0 - phase * 3.1 + 1.9);
    return amp * taper * wave / 1.45;
}

- (void)updateWave:(CADisplayLink *)displayLink {
    if (self.hidden || _progress <= 0.01f || _progress >= 0.995f || self.window == nil) return;
    CGFloat height = self.bounds.size.height;
    CGFloat width = self.bounds.size.width;
    CGFloat fillWidth = width * _progress;
    CGFloat radius = MIN(height/2.0, MAX(0.0, fillWidth/2.0));
    if (fillWidth <= radius + 0.5) return;
    CFTimeInterval t = CACurrentMediaTime() - _waveStartTime;
    CGFloat phase = t * 3.4;
    CGFloat amp = MIN(4.8, height * 0.20);
    CGFloat tide = 1.1 * sin(t * 0.85);

    const NSInteger steps = 40;
    UIBezierPath *fillPath=[UIBezierPath bezierPath];
    CGFloat lastX = fillWidth;
    [fillPath moveToPoint:CGPointMake(radius,0)];
    for(NSInteger i=0;i<=steps;i++){
        CGFloat y = height * (CGFloat)i / (CGFloat)steps;
        CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase) + tide;
        x = MAX(radius, x);
        [fillPath addLineToPoint:CGPointMake(x, y)];
        lastX = x;
    }
    [fillPath addLineToPoint:CGPointMake(radius,height)];
    [fillPath addArcWithCenter:CGPointMake(radius,height-radius) radius:radius startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [fillPath addLineToPoint:CGPointMake(0,radius)];
    [fillPath addArcWithCenter:CGPointMake(radius,radius) radius:radius startAngle:M_PI endAngle:M_PI*1.5 clockwise:YES];
    [fillPath closePath];

    // Crest highlight: same surface offset by a thin band, so the glow rides on
    // the wave instead of hanging as a straight bar at the fill edge.
    CGFloat band = 5.0;
    UIBezierPath *edgePath=[UIBezierPath bezierPath];
    for(NSInteger i=0;i<=steps;i++){
        CGFloat y = height * (CGFloat)i / (CGFloat)steps;
        CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase) + tide;
        x = MAX(0.5, x);
        if (i == 0) [edgePath moveToPoint:CGPointMake(x, y)];
        else [edgePath addLineToPoint:CGPointMake(x, y)];
    }
    for(NSInteger i=steps;i>=0;i--){
        CGFloat y = height * (CGFloat)i / (CGFloat)steps;
        CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase) + tide - band * 2.0;
        [edgePath addLineToPoint:CGPointMake(MAX(0.0, x), y)];
    }
    [edgePath closePath];

    // Foam specks breaking on the crest, following the same wave.
    UIBezierPath *foamPath=[UIBezierPath bezierPath];
    for (NSInteger k = 0; k < 3; k++) {
        CGFloat y0 = height * (0.24 + 0.24 * (CGFloat)k) + 2.6 * sin(t * 1.7 + (CGFloat)k * 1.3);
        CGFloat y1 = MIN(height - 2.0, y0 + 3.4);
        CGFloat x0 = fillWidth + STLiquidSurfaceX(y0, height, amp, phase) + tide - 5.2;
        CGFloat x1 = fillWidth + STLiquidSurfaceX(y1, height, amp, phase) + tide - 5.2;
        [foamPath moveToPoint:CGPointMake(MAX(1.0,x0), y0)];
        [foamPath addLineToPoint:CGPointMake(MAX(1.0,x1), y1)];
    }

    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _fillMask.path=fillPath.CGPath;
    _edgeMask.path=edgePath.CGPath;
    _edgeGlow.frame=CGRectMake(0, 0, width, height);
    CGFloat head = MAX(lastX, 12.0) / MAX(width, 1.0);
    _edgeGlow.startPoint = CGPointMake(MAX(0.0, head - 0.10), 0.5);
    _edgeGlow.endPoint = CGPointMake(MIN(1.0, head + 0.02), 0.5);
    [_edgeGlow setLocations:@[@0.0, @0.80, @1.0]];
    _crestFoam.path = foamPath.CGPath;
    _crestFoam.opacity = 0.26 + 0.16 * (0.5 + 0.5 * sin(t * 2.3));
    [CATransaction commit];
}

- (void)setProgress:(float)progress {
    progress = MIN(1.0f, MAX(0.0f, progress));
    _progress = progress;
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    CGFloat fillWidth = MAX(0.0, width * progress);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fillClip.frame = self.bounds;
    _fillMask.frame = self.bounds;
    UIBezierPath *maskPath = [UIBezierPath bezierPath];
    CGFloat radius = MIN(height / 2.0, MAX(0.0, fillWidth / 2.0));
    if (fillWidth <= radius + 0.5) {
        [maskPath appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, fillWidth, height) cornerRadius:radius]];
    } else {
        CGFloat phase = (CACurrentMediaTime() - _waveStartTime) * 3.4;
        CGFloat amp = MIN(4.8, height * 0.20);
        const NSInteger steps = 24;
        [maskPath moveToPoint:CGPointMake(radius, 0)];
        for (NSInteger i = 0; i <= steps; i++) {
            CGFloat y = height * (CGFloat)i / (CGFloat)steps;
            CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase);
            [maskPath addLineToPoint:CGPointMake(MAX(radius, x), y)];
        }
        [maskPath addLineToPoint:CGPointMake(radius, height)];
        [maskPath addArcWithCenter:CGPointMake(radius, height-radius) radius:radius startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
        [maskPath addLineToPoint:CGPointMake(0, radius)];
        [maskPath addArcWithCenter:CGPointMake(radius, radius) radius:radius startAngle:M_PI endAngle:M_PI*1.5 clockwise:YES];
        [maskPath closePath];
    }
    _fillMask.path = maskPath.CGPath;
    if(self.window && progress>0.01f && progress<0.995f) [self updateWave:nil];
    _edgeGlow.hidden = progress < 0.025f || progress > 0.995f;
    _crestFoam.hidden = _edgeGlow.hidden;
    _percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)lroundf(progress * 100.0f)];
    [CATransaction commit];
}
@end

static STHUDWindow *gHUDWindow;
static STHUDProgressView *gHUDView;

static void STHideHUD(void) {
    gHUDWindow.hitBox = nil;
    [gHUDView stopWaveAnimation];          // 停掉 CADisplayLink，释放 HUD 视图
    gHUDWindow.rootViewController = nil;
    gHUDWindow.hidden = YES;
    gHUDWindow = nil;
    gHUDView = nil;
}

static void STUpdateHUD(float progress) {
    if (!gHUDView) return;
    gHUDView.progress = MIN(1.0f, MAX(0.0f, progress));
}
static void STSetHUDTitle(NSString *title) {
    if (!title.length) return;
    if (gHUDView && [gHUDView respondsToSelector:@selector(setTitleText:)]) [gHUDView setTitleText:title];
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
    CGSize size = CGSizeMake(200, 32);
    STHUDProgressView *hud = [[STHUDProgressView alloc] initWithFrame:CGRectMake((screen.size.width - size.width) / 2.0, statusTop + 8, size.width, size.height)];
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

// ---------------------------------------------------------------- manager

// Recorder-side method declarations (implemented inside the class below).
@interface STRecordManager (STRecordPipeline)
- (void)setRecordStatus:(NSString *)text;
- (void)scanDCIMWithAttempts:(NSInteger)attempts previousSize:(long long)previousSize sameCount:(NSInteger)sameCount;
- (void)findRecentVideoWithAttempts:(NSInteger)attempts;
- (void)startExportWithURL:(NSURL *)url;
- (void)startExportWithAsset:(PHAsset *)asset;
- (void)processAssetURL:(NSURL *)fileURL useBGM:(BOOL)useBGM;
- (void)processAsset:(AVAsset *)asset useBGM:(BOOL)useBGM;
- (BOOL)hasUsableFrame:(NSString **)message;
- (void)promptAudioBeforeScan;
- (void)resumeAfterBGMChoice;
- (void)failWithMessage:(NSString *)message;
- (void)notifyMessage:(NSString *)message;
- (void)presentAudioChooser:(void (^)(BOOL useBGM, NSURL *bgmURL))choice;
@end

// ---------------------------------------------------------------- original recording cleanup
static NSSet<NSString *> *STLocalOutputAlbumAssetIDs(void) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    @try {
        PHFetchOptions *options = [PHFetchOptions new];
        options.predicate = [NSPredicate predicateWithFormat:@"title == %@", @"截屏工具"];
        PHFetchResult<PHAssetCollection *> *albums = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum subtype:PHAssetCollectionSubtypeAny options:options];
        for (PHAssetCollection *album in albums) {
            PHFetchResult<PHAsset *> *assets = [PHAsset fetchAssetsInAssetCollection:album options:nil];
            for (PHAsset *asset in assets) if (asset.localIdentifier.length) [ids addObject:asset.localIdentifier];
        }
    } @catch (__unused NSException *e) {}
    return ids;
}
static BOOL STVideoAssetIsOurOutput(PHAsset *asset) {
    NSArray<PHAssetResource *> *resources = [PHAssetResource assetResourcesForAsset:asset];
    for (PHAssetResource *resource in resources) {
        NSString *name = resource.originalFilename ?: @"";
        if ([name hasPrefix:@"lptk-"] || [name hasPrefix:@"qylp-"]) return YES;
    }
    return NO;
}

@implementation STRecordManager

+ (instancetype)shared {
    static STRecordManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [STRecordManager new]; });
    return manager;
}

// ---------------------------------------------------------------- record pipeline
// Flow: recording stops -> status pill "正在处理" -> poll DCIM (cheap, one stat per
// folder) until the file is stable -> BGM card (opens immediately) -> export.
// The user picks BGM while the file is still being written, so the choice never
// waits for the photo library; the picked track is applied to every snapshot.

- (void)setRecordStatus:(NSString *)text {
    // The recording pipeline already shows the liquid progress pill (STHUDProgressView)
    // with percentage + "点按取消". Posting ST_REC_STATUS here used to make the
    // SpringBoard overlay show its own spinner status pill at the same time, i.e.
    // two progress indicators on screen. Keep only the liquid HUD pill.
    (void)text;
}

- (void)clearRegionState {
    [self hideRegionOverlay];
    // gSTRegionRecordModule 不清：它是 hook 缓存/遍历找到的真
    // 实例（或验过能触发的自建实例），留着下次区域录屏直接
    // 拨，不用每次重新找；模块保活也防录屏被系统收掉。
    self.regionPending = NO;
    self.regionActive = NO;
    self.regionFramed = NO;
    self.regionPaused = NO;
    self.regionPauseStopping = NO;
    self.regionResuming = NO;
    self.regionEnding = NO;
    self.regionSegmentURLs = nil;
    self.regionFirstStartDate = nil;
    self.regionSegmentStartDate = nil;
    self.regionRectNorm = CGRectZero;
    self.regionBoundsSize = CGSizeZero;
    self.regionRotation = 0;
    self.regionArmedDate = nil;
    self.regionGeneration++;
}

- (void)resetRecordingSessionState {
    // 系统录屏真开始：认领预先锁定的区域选区；没预锁的普通录屏
    // 清掉任何残留区域状态，绝不把上一段的选区套到这一段。
    if (self.regionPending) {
        self.regionPending = NO;
        self.regionActive = YES;
    } else if (!self.regionActive) {
        [self clearRegionState];
    }
    // regionActive 已认领时是录屏中途 isCaptured 闪断后恢复，
    // 选区状态原样保留，绝不能清掉把成品变回全屏。
    self.recordStartDate = [NSDate date];
    if (self.regionActive) {
        if (!self.regionFirstStartDate)
            self.regionFirstStartDate = self.recordStartDate;
        self.regionSegmentStartDate = self.recordStartDate;
        [self updateRegionOverlay];
    }
    self.originalVideoStartDate = nil;
    self.originalVideoAssetID = nil;
    self.baselineVideoID = nil;
    self.cancelled = NO;
    self.waitingVideo = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    self.noFrameBGMOnly = NO;
    self.bgmPromptToken++;
    for (NSString *marker in STLiveMarkerPaths()) {
        [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
    }
    // A record-time BGM decision must never leak into the next session.
    CFPreferencesSetAppValue(ST_REC_BGM_CHOICE_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}

// A capture that ends because another app was launched / the recording picked an
// app can briefly flip isCaptured to NO and back to YES mid-recording. If that
// blip were treated as the end of the recording, the HUD + BGM card would start
// while still recording and then sit at the progress pill forever waiting for a
// track. Any post-process that started before the capture really ended is
// aborted as soon as isCaptured becomes YES again.
- (void)abortPendingCaptureProcessing {
    if (!self.waitingVideo || self.processing) return;
    self.waitingVideo = NO;
    self.bgmPromptToken++;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    STDismissSystemAlert();
    STHideHUD();
    [self setRecordStatus:@""];
}

- (void)finishRecordingAndBeginProcessing {
    // 结束就是真结束：先撤选区框/按键，之后才可能出现 BGM
    // 选择界面——此时系统录屏已停，BGM 界面绝不进录屏。
    if (self.regionActive) [self hideRegionOverlay];
    BOOL liveFramed = NO;
    for (NSString *marker in STLiveMarkerPaths()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:marker]) {
            liveFramed = YES;
            [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
        }
    }
    // 区域录屏不吃 live 套壳标记：画面已套壳也还要裁选区。
    if (liveFramed && !self.regionActive) {
        self.waitingVideo = NO;
        return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 录屏套壳关闭时，只要「询问 BGM」还开着且有 BGM 素材，录屏结束后仍然弹出 BGM 选择（只处理 BGM，不套壳）。
    // 区域录屏强制处理：两个开关都关也要裁选区（BGM 询问仍按开关）。
    BOOL recFramed = STEnabled(ST_REC_KEY);
    BOOL askBGM = STEnabled(ST_REC_ASK_KEY) && STBGMURLs().count > 0;
    if ((self.regionActive || recFramed || askBGM) && !self.processing) {
        [self beginFastPostProcess];
    }
}


// ---------------------------------------------------------------- region overlay
// 录的时候只留选区框：框 + 框上「暂停/继续」「结束」两键。
// 暂停停当前段、继续起新段（系统录屏无真暂停，3 秒倒计时照旧），
// 结束真结束：先撤框、停录屏，停稳后才拼段处理/BGM 选择。
- (void)hideRegionOverlay {
    gRegionPauseButton = nil;
    gRegionEndButton = nil;
    if (!gRegionOverlayWindow) return;
    gRegionOverlayWindow.hitBox = nil;
    gRegionOverlayWindow.rootViewController = nil;
    gRegionOverlayWindow.hidden = YES;
    gRegionOverlayWindow = nil;
}

- (void)showRegionOverlay {
    [self hideRegionOverlay];
    UIWindowScene *scene = STActiveScene();
    CGRect screen = UIScreen.mainScreen.bounds;
    gRegionOverlayWindow = scene
        ? [[STHUDWindow alloc] initWithWindowScene:scene]
        : [[STHUDWindow alloc] initWithFrame:screen];
    gRegionOverlayWindow.frame = screen;
    gRegionOverlayWindow.windowLevel = UIWindowLevelAlert + 14000;
    gRegionOverlayWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    root.view.frame = gRegionOverlayWindow.bounds;

    CGRect norm = CGRectStandardize(self.regionRectNorm);
    CGRect frame = CGRectMake(norm.origin.x * screen.size.width,
                              norm.origin.y * screen.size.height,
                              norm.size.width * screen.size.width,
                              norm.size.height * screen.size.height);
    frame = CGRectIntersection(frame, screen);
    UIView *box = [[UIView alloc] initWithFrame:frame];
    box.backgroundColor = UIColor.clearColor;
    box.userInteractionEnabled = NO;
    box.layer.borderColor = UIColor.systemRedColor.CGColor;
    box.layer.borderWidth = 2.0;
    box.layer.cornerRadius = 3.0;
    [root.view addSubview:box];

    // 按键条贴选区框上边外侧居中；贴顶放不下就压进框内顶部。
    CGFloat pillW = 168, pillH = 38;
    CGFloat pillX = MIN(MAX(CGRectGetMidX(frame) - pillW / 2.0, 8),
                        MAX(8, screen.size.width - pillW - 8));
    CGFloat pillY = CGRectGetMinY(frame) - pillH - 8;
    if (pillY < 8) pillY = CGRectGetMinY(frame) + 8;
    UIView *pill = [[UIView alloc]
        initWithFrame:CGRectMake(pillX, pillY, pillW, pillH)];
    pill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.82];
    pill.layer.cornerRadius = pillH / 2.0;
    pill.layer.masksToBounds = YES;

    UIButton *pause = [UIButton buttonWithType:UIButtonTypeSystem];
    pause.frame = CGRectMake(4, 3, 78, pillH - 6);
    pause.titleLabel.font =
        [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [pause setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [pause setTitleColor:[UIColor colorWithWhite:1 alpha:0.4]
                forState:UIControlStateDisabled];
    [pause addTarget:self action:@selector(regionPauseResumeTapped)
    forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:pause];
    gRegionPauseButton = pause;

    UIView *divider = [[UIView alloc]
        initWithFrame:CGRectMake(pillW / 2.0 - 0.5, 9, 1, pillH - 18)];
    divider.backgroundColor = [UIColor colorWithWhite:1 alpha:0.3];
    [pill addSubview:divider];

    UIButton *end = [UIButton buttonWithType:UIButtonTypeSystem];
    end.frame = CGRectMake(pillW / 2.0 + 2, 3, 78, pillH - 6);
    end.titleLabel.font =
        [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [end setTitle:@"结束" forState:UIControlStateNormal];
    [end setTitleColor:UIColor.systemRedColor
              forState:UIControlStateNormal];
    [end setTitleColor:[UIColor colorWithWhite:1 alpha:0.4]
              forState:UIControlStateDisabled];
    [end addTarget:self action:@selector(regionEndTapped)
  forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:end];
    gRegionEndButton = end;

    [root.view addSubview:pill];
    gRegionOverlayWindow.rootViewController = root;
    gRegionOverlayWindow.hitBox = pill;
    gRegionOverlayWindow.hidden = NO;
    gRegionOverlayWindow.userInteractionEnabled = YES;
    STExcludeRegionOverlayFromCapture(gRegionOverlayWindow);
    [self updateRegionOverlay];
}

- (void)updateRegionOverlay {
    if (!gRegionOverlayWindow) return;
    BOOL busy = self.regionPauseStopping || self.regionResuming;
    [gRegionPauseButton setTitle:self.regionPaused ? @"继续" : @"暂停"
                        forState:UIControlStateNormal];
    // 倒计时/停段/起段中暂停键不可点，免状态机打架；结束随时可点。
    gRegionPauseButton.enabled =
        !busy && !self.regionEnding &&
        (self.regionActive || self.regionPaused);
    gRegionEndButton.enabled = !self.regionEnding;
}

- (void)regionPauseResumeTapped {
    if (self.regionEnding || self.regionPauseStopping ||
        self.regionResuming) return;
    if (!self.regionPaused) {
        // 暂停 = 停当前段。先置状态再拨开关，captureChanged
        // 停稳后只收段不处理；拨不动明说、状态回滚。
        if (!UIScreen.mainScreen.isCaptured) return;
        self.regionPauseStopping = YES;
        [self updateRegionOverlay];
        if (!STSetSystemScreenRecording(NO)) {
            self.regionPauseStopping = NO;
            [self updateRegionOverlay];
            STShowOverlayToast(@"暂停失败，录屏还在继续", NO);
            return;
        }
        NSUInteger generation = self.regionGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.regionPauseStopping &&
                self.regionGeneration == generation &&
                UIScreen.mainScreen.isCaptured) {
                self.regionPauseStopping = NO;
                self.recording = YES;
                [self updateRegionOverlay];
                STShowOverlayToast(@"暂停失败，录屏还在继续", NO);
            }
        });
        return;
    }
    // 继续 = 起新段（3 秒倒计时），框和按键全程排除录制画面。
    self.regionResuming = YES;
    [self updateRegionOverlay];
    if (!STSetSystemScreenRecording(YES)) {
        self.regionResuming = NO;
        [self updateRegionOverlay];
        STShowOverlayToast(@"继续录屏失败，请重试", NO);
        return;
    }
    NSUInteger generation = self.regionGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.regionResuming &&
            self.regionGeneration == generation &&
            !UIScreen.mainScreen.isCaptured) {
            self.regionResuming = NO;
            [self updateRegionOverlay];
            STShowOverlayToast(@"继续录屏失败，已保持暂停", NO);
        }
    });
}

- (void)regionEndTapped {
    if (self.regionEnding) return;
    if (!self.regionActive && !self.regionPending &&
        !self.regionPaused) return;
    self.regionEnding = YES;
    // 结束真结束：先撤选区框/按键，再停系统录屏；BGM 选择只在
    // 录屏停稳后的处理阶段出现，绝不录到选 BGM 界面。
    [self hideRegionOverlay];
    if (self.regionPending && !UIScreen.mainScreen.isCaptured) {
        // 还在倒计时就结束：拨掉开关取消本次录屏，不处理。
        STSetSystemScreenRecording(NO);
        [self clearRegionState];
        STShowOverlayToast(@"已取消区域录屏", YES);
        return;
    }
    if (self.regionResuming && !UIScreen.mainScreen.isCaptured) {
        // 继续倒计时中结束：先拨掉开关取消新段，免它 3 秒后
        // 自己开始把 BGM 选择界面录进去。
        STSetSystemScreenRecording(NO);
        self.regionResuming = NO;
    }
    if (self.regionPaused && !self.regionPauseStopping &&
        !UIScreen.mainScreen.isCaptured) {
        // 暂停中结束：各段已收齐，直接拼段处理。
        if (self.regionSegmentURLs.count) {
            [self finishRecordingAndBeginProcessing];
        } else {
            [self clearRegionState];
            STShowResultAlert(@"区域录屏",
                @"没有录到可用片段，区域录屏未保存，请重试。");
        }
        return;
    }
    if (UIScreen.mainScreen.isCaptured) {
        if (!STSetSystemScreenRecording(NO)) {
            // 拨不动不假装结束：框回来、明说，让主人系统方式停。
            self.regionEnding = NO;
            [self showRegionOverlay];
            STShowOverlayToast(@"结束失败，请用系统方式停止录屏", NO);
        }
        // 停稳后 captureChanged 走 finishRecordingAndBeginProcessing；
        // 暂停停段中点的结束则收完最后一段再拼（见 collect）。
        return;
    }
    // 没在录也没暂停（异常态）：有段就处理，没段明说。
    if (self.regionSegmentURLs.count)
        [self finishRecordingAndBeginProcessing];
    else {
        [self clearRegionState];
        STShowResultAlert(@"区域录屏",
            @"没有录到可用片段，区域录屏未保存，请重试。");
    }
}

// 暂停停段后收文件：等 DCIM 文件大小稳定，追加进段列表。
// 不出 HUD、不弹 BGM，选区框留着；结束中途点的则收完直接处理。
- (void)collectRegionSegmentWithAttempts:(NSInteger)attempts
                           previousSize:(long long)previousSize
                              sameCount:(NSInteger)sameCount {
    if (!self.regionPauseStopping) return;
    long long size = 0;
    NSURL *url = [self newestDCIMRecordingWithSize:&size];
    if (url && size > 20000) {
        NSInteger streak = (size == previousSize) ? sameCount + 1 : 0;
        if (streak >= 2) {
            if (!self.regionSegmentURLs)
                self.regionSegmentURLs = [NSMutableArray array];
            [self.regionSegmentURLs addObject:url];
            self.regionPauseStopping = NO;
            if (self.regionEnding) {
                [self hideRegionOverlay];
                [self finishRecordingAndBeginProcessing];
            } else {
                self.regionPaused = YES;
                [self updateRegionOverlay];
            }
            return;
        }
        if (attempts > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.18 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self collectRegionSegmentWithAttempts:attempts - 1
                                          previousSize:size
                                             sameCount:streak];
            });
            return;
        }
    } else if (attempts > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.18 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self collectRegionSegmentWithAttempts:attempts - 1
                                      previousSize:-1 sameCount:0];
        });
        return;
    }
    // 没等到这一段文件：明说，保持暂停可继续/结束（已有段不丢）。
    self.regionPauseStopping = NO;
    if (self.regionEnding) {
        [self hideRegionOverlay];
        if (self.regionSegmentURLs.count)
            [self finishRecordingAndBeginProcessing];
        else {
            [self clearRegionState];
            STShowResultAlert(@"区域录屏",
                @"没有等到系统录屏文件，区域录屏未保存，请重试。");
        }
    } else {
        self.regionPaused = YES;
        [self updateRegionOverlay];
        STShowOverlayToast(@"这一段没等到文件，已保持暂停", NO);
    }
}

// 各段拼成一条资产再走原管线：裁选区/套壳/BGM/原声口径不变，
// 暂停期间的时间不进成品。
- (void)startExportRegionSegments {
    if (self.cancelled || self.processing) return;
    if (!self.regionSegmentURLs.count) {
        [self failWithMessage:@"没有录到可用片段，区域录屏未保存，请重试。"];
        return;
    }
    self.waitingVideo = NO;
    if (!self.originalVideoStartDate)
        self.originalVideoStartDate = self.regionFirstStartDate
            ?: self.recordStartDate
            ?: [NSDate dateWithTimeIntervalSinceNow:-120];
    AVAsset *source = nil;
    if (self.regionSegmentURLs.count == 1) {
        source = [AVURLAsset URLAssetWithURL:self.regionSegmentURLs.firstObject
                                     options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    } else {
        AVMutableComposition *composition = [AVMutableComposition composition];
        AVMutableCompositionTrack *vTrack = [composition
            addMutableTrackWithMediaType:AVMediaTypeVideo
                        preferredTrackID:kCMPersistentTrackID_Invalid];
        AVMutableCompositionTrack *aTrack = [composition
            addMutableTrackWithMediaType:AVMediaTypeAudio
                        preferredTrackID:kCMPersistentTrackID_Invalid];
        CMTime cursor = kCMTimeZero;
        for (NSURL *url in self.regionSegmentURLs) {
            AVURLAsset *segment = [AVURLAsset URLAssetWithURL:url
                options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
            AVAssetTrack *video =
                [[segment tracksWithMediaType:AVMediaTypeVideo] firstObject];
            if (!video || CMTimeGetSeconds(segment.duration) <= 0.05)
                continue;
            NSError *error = nil;
            CMTimeRange range = CMTimeRangeMake(kCMTimeZero,
                                                segment.duration);
            if (![vTrack insertTimeRange:range ofTrack:video
                                  atTime:cursor error:&error])
                continue;
            AVAssetTrack *audio =
                [[segment tracksWithMediaType:AVMediaTypeAudio] firstObject];
            if (audio) {
                // 原声跟视频段同起点拼；没原声的段留静音空档，
                // 不让后面的声音提前错位。
                [aTrack insertTimeRange:range ofTrack:audio
                                 atTime:cursor error:nil];
            }
            if (cursor.value == 0)
                vTrack.preferredTransform = video.preferredTransform;
            cursor = CMTimeAdd(cursor, segment.duration);
        }
        if (CMTimeGetSeconds(cursor) <= 0.05) {
            [self failWithMessage:@"没有录到可用片段，区域录屏未保存，请重试。"];
            return;
        }
        source = composition;
    }
    self.processing = YES;
    BOOL useBGM = self.chosenBGMURL != nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self.processing || self.cancelled) return;
        @try { [self exportAsset:source useBGM:useBGM]; }
        @catch (__unused NSException *e) {
            [self failWithMessage:@"区域录屏处理失败，请重试。"];
        }
    });
}

- (void)captureChanged {
    BOOL captured = UIScreen.mainScreen.isCaptured;
    if (captured) {
        if (self.regionResuming) {
            // 继续的新段真开始了：不走整段重置（会清 BGM 决定/
            // 段列表语义），只记本段开始时间、按键变回「暂停」。
            [self abortPendingCaptureProcessing];
            self.regionResuming = NO;
            self.regionPaused = NO;
            self.recording = YES;
            self.recordStartDate = [NSDate date];
            self.regionSegmentStartDate = self.recordStartDate;
            if (!self.regionFirstStartDate)
                self.regionFirstStartDate = self.recordStartDate;
            [self updateRegionOverlay];
            self.captureGeneration++;
            return;
        }
        // Capture came back: a provisional "recording ended" was a transient blip
        // during an app-picker hand-off. Abort its pending UI first.
        if (!self.recording) {
            [self abortPendingCaptureProcessing];
            self.recording = YES;
            [self resetRecordingSessionState];
        } else {
            [self abortPendingCaptureProcessing];
        }
        self.captureGeneration++;
        return;
    }
    if (self.recording) {
        self.recording = NO;
        NSUInteger generation = ++self.captureGeneration;
        // Wait a beat before treating the capture as finished; app-specific
        // recordings (选择 App 录屏) can blink isCaptured during hand-off.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != self.captureGeneration) return;
            if (UIScreen.mainScreen.isCaptured) {
                self.recording = YES;
                return;
            }
            if (self.regionPauseStopping ||
                (self.regionActive &&
                 (self.regionEnding || self.regionSegmentURLs.count))) {
                // 暂停停段：只收这一段文件，不进处理、不弹 BGM，
                // 选区框留着等继续/结束。结束停段（含暂停中途点
                // 结束、系统方式停且已有暂停段）：收完最后一段
                // 再拼段处理，绝不漏最后一段。
                if (!self.regionPauseStopping) {
                    self.regionEnding = YES;
                    self.regionPauseStopping = YES;
                    [self hideRegionOverlay];
                }
                [self collectRegionSegmentWithAttempts:80
                                          previousSize:-1 sameCount:0];
                return;
            }
            [self finishRecordingAndBeginProcessing];
        });
    }
}

- (void)hudTapped {
    [self cancelProcessing];
}

- (void)cancelProcessing {
    BOOL wasRegion = self.regionActive || self.regionPending;
    [self clearRegionState];
    self.cancelled = YES;
    self.bgmPromptToken++;
    self.recUIShown = NO;
    self.noFrameBGMOnly = NO;
    [self releaseFastHoleBuffer];
    self.processing = NO;
    self.waitingVideo = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    [self.exportSession cancelExport];
    self.exportSession = nil;
    @try { [self.videoReader cancelReading]; } @catch (__unused NSException *e) {}
    self.videoReader = nil;
    @try { [self.audioReader cancelReading]; } @catch (__unused NSException *e) {}
    self.audioReader = nil;
    if (self.videoWriter && self.videoWriter.status == AVAssetWriterStatusWriting) {
        @try { [self.videoWriter cancelWriting]; } @catch (__unused NSException *e) {}
    }
    self.videoWriter = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (self.tempVideoURL) { [fm removeItemAtURL:self.tempVideoURL error:nil]; self.tempVideoURL = nil; }
    if (self.tempFinalURL) { [fm removeItemAtURL:self.tempFinalURL error:nil]; self.tempFinalURL = nil; }
    STDismissSystemAlert();
    STHideHUD();
    STShowOverlayToast(wasRegion ? @"已取消区域录屏处理" : @"已取消套壳", YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.processing && !self.waitingVideo) [self releaseFastHoleBuffer];
    });
}

- (BOOL)hasUsableFrame:(NSString **)message {
    // 区域录屏不套壳不查素材；套壳查区域已选（未选回退全屏选定）。
    if (self.regionActive && !self.regionFramed) return YES;
    STActiveFrame *active = self.regionActive
        ? [STActiveFrame openRegionWithError:NULL]
        : [STActiveFrame openWithError:NULL];
    if (!active) { STSetSelectedFrame(ST_BUILTIN_ID, NULL);
        active = self.regionActive ? [STActiveFrame openRegionWithError:NULL]
                                   : [STActiveFrame openWithError:NULL]; }
    UIImage *shell = nil;
    STQuad quad;
    if (active && [active readOverlayImage:&shell quad:&quad]) return YES;
    if (message) *message = @"请先在「套壳选择」中选用一套自定义素材。";
    return NO;
}

- (void)beginPostProcess {
    if (self.processing || self.waitingVideo) return;
    NSString *problem = nil;
    if (![self hasUsableFrame:&problem]) { STShowResultAlert(@"录屏套壳", problem); return; }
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
    STShowHUD();
    STUpdateHUD(0.02f);
    [self findRecentVideoWithAttempts:60];
}

- (void)beginFastPostProcess {
    if (self.processing || self.waitingVideo) return;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    BOOL recFramed = STEnabled(ST_REC_KEY);
    BOOL askBGM = STEnabled(ST_REC_ASK_KEY) && STBGMURLs().count > 0;
    BOOL region = self.regionActive;
    if (!region && !recFramed && !askBGM) return;
    // 区域录屏永远要裁选区，绝不走仅 BGM 的保留原声直通。
    self.noFrameBGMOnly = !region && !recFramed;
    if (region ? self.regionFramed : recFramed) {
        NSString *problem = nil;
        if (![self hasUsableFrame:&problem]) {
            if (region) [self clearRegionState];
            STShowResultAlert(region ? @"区域录屏" : @"录屏套壳", problem);
            return;
        }
    }
    self.waitingVideo = YES;
    self.processing = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    // 套了壳/区域录屏：按「询问 BGM」开关决定是否询问；
    // 没套壳（仅 BGM 模式）：必然询问。
    BOOL needAsk = region ? askBGM : (recFramed ? askBGM : YES);
    self.bgmChoiceDone = !needAsk;
    if (!needAsk) self.chosenBGMURL = nil;
    if (region && self.regionSegmentURLs.count) {
        // 暂停/继续拼段：各段文件已收齐且系统录屏已停，这时
        // 才出 HUD/BGM 选择，BGM 界面不可能被录进去。
        [self hideRegionOverlay];
        [self ensureRecordUI];
        if (self.bgmChoiceDone) [self startExportRegionSegments];
        return;
    }
    // Scan quietly first. A normal screen recording leaves a video in DCIM as
    // soon as it starts, so it is found within a fraction of a second after the
    // stop. A "直播屏幕"/broadcast to another app (Picsew and friends) never
    // creates a recording file: without this guard the HUD and BGM card would
    // appear and wait forever for a file that does not exist.
    [self scanDCIMWithAttempts:80 previousSize:-1 sameCount:0];
}

- (void)ensureRecordUI {
    if (self.recUIShown) return;
    self.recUIShown = YES;
    [self setRecordStatus:@"准备处理录屏"];
    STShowHUD();
    STUpdateHUD(0.02f);
    if (self.regionActive) STSetHUDTitle(@"处理区域录屏中 · 点按取消");
    else if (self.noFrameBGMOnly) STSetHUDTitle(@"处理 BGM 中 · 点按取消");
    if (!self.bgmChoiceDone) [self promptAudioBeforeScan];
}

- (void)abortSilentNoRecording {
    if (!self.waitingVideo || self.processing) return;
    BOOL wasRegion = self.regionActive;
    self.waitingVideo = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    self.bgmPromptToken++;
    STDismissSystemAlert();
    STHideHUD();
    [self setRecordStatus:@""];
    NSLog(@"[ScreenshotTools] no recording file found after capture ended; skip framing (app broadcast?)");
    // 区域录屏是用户明确发起的：没等到系统录屏文件必须明说，
    // 不能像直播/广播那样静默收尾装没事。
    if (wasRegion) {
        [self clearRegionState];
        STShowResultAlert(@"区域录屏",
            @"没有等到系统录屏文件，区域录屏未保存，请重试。");
    }
}

- (void)promptAudioBeforeScan {
    if (!STEnabled(ST_REC_ASK_KEY)) return;
    NSArray<NSURL *> *bgms = STBGMURLs();
    if (!bgms.count) return;
    NSUInteger token = ++self.bgmPromptToken;
    __weak typeof(self) weakSelf = self;
    [self presentAudioChooser:^(BOOL useBGM, NSURL *bgmURL) {
        STRecordManager *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.bgmPromptToken != token) return;
        strongSelf.bgmPromptToken++;
        strongSelf.chosenBGMURL = useBGM ? bgmURL : nil;
        strongSelf.bgmChoiceDone = YES;
        CFPreferencesSetAppValue(ST_REC_BGM_CHOICE_KEY, (__bridge CFPropertyListRef)@(YES), ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        [strongSelf resumeAfterBGMChoice];
    }];
    // Never let a missed/invisible chooser (e.g. recording stopped inside another
    // app) freeze the progress pill forever: fall back to the original audio.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        STRecordManager *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.bgmPromptToken != token) return;
        strongSelf.bgmPromptToken++;
        strongSelf.chosenBGMURL = nil;
        strongSelf.bgmChoiceDone = YES;
        STDismissSystemAlert();
        [strongSelf resumeAfterBGMChoice];
    });
}

- (void)resumeAfterBGMChoice {
    if (self.cancelled) return;
    if (self.pendingDCIMURL) {
        NSURL *url = self.pendingDCIMURL;
        self.pendingDCIMURL = nil;
        [self startExportWithURL:url];
        return;
    }
    if (self.pendingPhotoAsset) {
        PHAsset *asset = self.pendingPhotoAsset;
        self.pendingPhotoAsset = nil;
        [self startExportWithAsset:asset];
        return;
    }
    if (self.regionActive && self.regionSegmentURLs.count) {
        [self startExportRegionSegments];
        return;
    }
    // The scan is still running; it will see bgmChoiceDone when the file settles.
    [self setRecordStatus:self.chosenBGMURL ? @"已选好背景音乐，等待录屏写入" : @"保留原声，等待录屏写入"];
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
                BOOL collectedTop = NO;
                for (NSURL *u in self.regionSegmentURLs)
                    if ([u.path isEqualToString:full]) collectedTop = YES;
                if (collectedTop) continue;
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
                    BOOL collected = NO;
                    for (NSURL *u in self.regionSegmentURLs)
                        if ([u.path isEqualToString:subFull]) collected = YES;
                    if (collected) continue;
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

- (void)scanDCIMWithAttempts:(NSInteger)attempts previousSize:(long long)previousSize sameCount:(NSInteger)sameCount {
    if (self.cancelled || !self.waitingVideo) return;
    long long size = 0;
    NSURL *url = [self newestDCIMRecordingWithSize:&size];
    if (url && size > 20000) {
        // Wait for the size to stop growing for three consecutive polls; a
        // single equal-size sample is not enough because writes can pause.
        NSInteger streak = (size == previousSize) ? sameCount + 1 : 0;
        if (streak >= 2) {
            NSLog(@"[ScreenshotTools][Perf] dcimStable size=%lld wait=%.2fs", size,
                  self.recordStartDate ? -[self.recordStartDate timeIntervalSinceNow] : -1);
            [self ensureRecordUI];
            if (!self.bgmChoiceDone) {
                // File is ready but the BGM card is still up: hold the URL and
                // export as soon as the user answers.
                self.pendingDCIMURL = url;
                [self setRecordStatus:@"等待选择 BGM"];
                return;
            }
            [self startExportWithURL:url];
            return;
        }
        if (attempts > 0) {
            if (self.recUIShown) [self setRecordStatus:@"正在写入录屏文件"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self scanDCIMWithAttempts:attempts - 1 previousSize:size sameCount:streak];
            });
            return;
        }
    } else if (attempts > 0) {
        if (attempts % 40 == 0 && self.recUIShown) [self setRecordStatus:@"等待录屏保存"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self scanDCIMWithAttempts:attempts - 1 previousSize:-1 sameCount:0];
        });
        return;
    }
    // DCIM gave nothing: quickly check the Photos library, otherwise give up silently.
    [self findRecentVideoWithAttempts:10];
}

- (void)startExportWithURL:(NSURL *)url {
    if (self.cancelled) return;
    if (!self.bgmChoiceDone) { self.pendingDCIMURL = url; return; }
    if (!self.originalVideoStartDate) self.originalVideoStartDate = self.recordStartDate ?: [NSDate dateWithTimeIntervalSinceNow:-120];
    self.waitingVideo = NO;
    [self setRecordStatus:@"开始套壳"];
    [self processAssetURL:url useBGM:(self.chosenBGMURL != nil)];
}

- (void)presentAudioChooser:(void (^)(BOOL useBGM, NSURL *bgmURL))choice {
    STPresentBGMChooser(STBGMURLs(),choice);
}

- (void)finishBGMOnlyCancelled {
    // 仅 BGM 模式下选择了「保留原声」：不做任何处理，安静收尾。
    self.waitingVideo = NO;
    self.processing = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    self.noFrameBGMOnly = NO;
    [self clearRegionState];
    self.bgmChoiceDone = NO;
    self.chosenBGMURL = nil;
    self.bgmPromptToken++;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    STDismissSystemAlert();
    STHideHUD();
    [self setRecordStatus:@""];
}

- (void)processAssetURL:(NSURL *)fileURL useBGM:(BOOL)useBGM {
    NSLog(@"[ScreenshotTools][Perf] userAudioChoice useBGM=%@", useBGM ? @"YES" : @"NO");
    if (self.noFrameBGMOnly) {
        // 仅 BGM 模式：保留原声 = 什么都不做；选了 BGM = 只把 BGM 混进原视频，不套壳。
        if (!useBGM) { [self finishBGMOnlyCancelled]; return; }
        if (self.processing) return;
        self.processing = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.processing || self.cancelled) return;
            @try {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
                STUpdateHUD(0.05f);
                [self st_finishAudioAndExport:fileURL sourceAsset:asset useBGM:YES];
            } @catch (NSException *e) {
                NSLog(@"[ScreenshotTools] processAssetURL exception: %@", e.reason);
                [self failWithMessage:@"BGM 处理失败，请重试。"];
            }
        });
        return;
    }
    if (self.processing) return;
    self.processing = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.processing || self.cancelled) return;
        @try {
            CFTimeInterval assetStart = CACurrentMediaTime();
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
            NSLog(@"[ScreenshotTools][Perf] createURLAsset=%.3fs file=%@", CACurrentMediaTime()-assetStart, fileURL.lastPathComponent);
            [self exportAsset:asset useBGM:useBGM];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] processAssetURL exception: %@", e.reason);
            [self failWithMessage:@"录屏套壳处理失败，请重试。"];
        }
    });
}

- (void)findRecentVideoWithAttempts:(NSInteger)attempts {
    if (self.cancelled || !self.waitingVideo) return;
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit = 1;
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options];
    PHAsset *asset = result.firstObject;
    BOOL fresh = NO;
    if (asset && asset.creationDate) {
        if (self.baselineVideoID && [asset.localIdentifier isEqualToString:self.baselineVideoID]) fresh = NO;
        else if (self.recordStartDate) fresh = [asset.creationDate compare:[self.recordStartDate dateByAddingTimeInterval:-3]] != NSOrderedAscending;
        else fresh = (-[asset.creationDate timeIntervalSinceNow] <= 600);
    }
    if (fresh) {
        self.originalVideoStartDate = self.recordStartDate ?: [NSDate dateWithTimeIntervalSinceNow:-60];
        if (asset.localIdentifier.length) self.originalVideoAssetID = asset.localIdentifier;
        self.recordStartDate = nil;
        self.baselineVideoID = nil;
        [self ensureRecordUI];
        if (!self.bgmChoiceDone) {
            self.pendingPhotoAsset = asset;
            [self setRecordStatus:@"等待选择 BGM"];
            return;
        }
        self.waitingVideo = NO;
        [self startExportWithAsset:asset];
        return;
    }
    if (attempts > 0) {
        if (self.recUIShown) [self setRecordStatus:@"等待系统保存录屏"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self findRecentVideoWithAttempts:attempts - 1];
        });
    } else {
        // No real recording showed up: likely an app broadcast. Do not leave a
        // stuck progress pill or an error alert behind.
        [self abortSilentNoRecording];
    }
}

- (void)startExportWithAsset:(PHAsset *)asset {
    if (self.cancelled) return;
    if (!self.bgmChoiceDone) { self.pendingPhotoAsset = asset; return; }
    self.waitingVideo = NO;
    PHVideoRequestOptions *options = [PHVideoRequestOptions new];
    options.networkAccessAllowed = NO;
    options.version = PHVideoRequestOptionsVersionCurrent;
    options.deliveryMode = PHVideoRequestOptionsDeliveryModeHighQualityFormat;
    __weak typeof(self) weakSelf = self;
    [[PHImageManager defaultManager] requestAVAssetForVideo:asset options:options resultHandler:^(AVAsset *video, AVAudioMix *audioMix, NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!video) { [weakSelf failWithMessage:@"无法读取录屏视频。"]; return; }
            [weakSelf processAsset:video useBGM:(weakSelf.chosenBGMURL != nil)];
        });
    }];
}

- (void)processAsset:(AVAsset *)asset useBGM:(BOOL)useBGM {
    if (self.noFrameBGMOnly) {
        if (!useBGM) { [self finishBGMOnlyCancelled]; return; }
        if (self.processing) return;
        self.processing = YES;
        if ([asset isKindOfClass:AVURLAsset.class] && ((AVURLAsset *)asset).URL) {
            STUpdateHUD(0.05f);
            [self st_finishAudioAndExport:((AVURLAsset *)asset).URL sourceAsset:asset useBGM:YES];
            return;
        }
        // 没有文件 URL：先 passthrough 导出到临时文件，再合并 BGM。
        NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"STRecBGM_%@.mp4", NSUUID.UUID.UUIDString]];
        NSURL *tmpURL = [NSURL fileURLWithPath:tmpPath];
        [[NSFileManager defaultManager] removeItemAtURL:tmpURL error:nil];
        AVAssetExportSession *passthrough = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetPassthrough];
        if (!passthrough) { self.processing = NO; [self finishBGMOnlyCancelled]; return; }
        passthrough.outputURL = tmpURL;
        passthrough.outputFileType = AVFileTypeMPEG4;
        __weak typeof(self) weakSelf = self;
        [passthrough exportAsynchronouslyWithCompletionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                STRecordManager *strongSelf = weakSelf;
                if (!strongSelf) return;
                if (passthrough.status == AVAssetExportSessionStatusCompleted) {
                    [strongSelf st_finishAudioAndExport:tmpURL sourceAsset:asset useBGM:YES];
                } else {
                    strongSelf.processing = NO;
                    strongSelf.noFrameBGMOnly = NO;
                    STHideHUD();
                    [strongSelf failWithMessage:@"无法读取录屏视频。"];
                }
            });
        }];
        return;
    }
    if (self.processing) return;
    self.processing = YES;
    @try { [self exportAsset:asset useBGM:useBGM]; }
    @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] processAsset exception: %@", e.reason);
        [self failWithMessage:@"录屏套壳处理失败，请重试。"];
    }
}

- (void)failWithMessage:(NSString *)message {
    if (self.cancelled) return;
    if (self.regionActive) {
        // 区域录屏失败明说且不删全屏原录屏（成品没保存成功，
        // 原视频是唯一一份，留给用户自己裁）。
        NSString *text = message ?: @"区域录屏处理失败，请重试。";
        text = [text stringByReplacingOccurrencesOfString:@"录屏套壳"
                                               withString:@"区域录屏"];
        text = [text stringByReplacingOccurrencesOfString:@"套壳素材"
                                               withString:@"区域套壳素材"];
        [self clearRegionState];
        self.rasterizedTemplate = nil;
        [self releaseFastHoleBuffer];
        self.processing = NO;
        self.exportSession = nil;
        STHideHUD();
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { STShowResultAlert(@"区域录屏", text); }
            @catch (__unused NSException *e) {}
        });
        return;
    }
    self.rasterizedTemplate = nil;
    [self releaseFastHoleBuffer];
    self.processing = NO;
    self.exportSession = nil;
    STHideHUD();
    [self notifyMessage:message];
}

- (void)notifyMessage:(NSString *)message {
    [self setRecordStatus:@""];
    // Plain UIAlertController while the record HUD/overlay windows are still
    // around crashed into safe mode after a BGM export; present from a clean
    // turn of the runloop and never let it take the process down.
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { STShowResultAlert(@"录屏套壳", message); }
        @catch (__unused NSException *e) { NSLog(@"[ScreenshotTools] notify failed: %@", message); }
    });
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
    // 录屏套壳 lptk-n.mp4、区域录屏 qylp-n.mp4，都进「截屏工具」相簿。
    BOOL wasRegion = self.regionActive;
    STSaveVideoToAlbum(url, wasRegion ? @"qylp" : @"lptk", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            STHideHUD();
            self.processing = NO;
            self.exportSession = nil;
            self.rasterizedTemplate = nil;
            [self releaseFastHoleBuffer];
            NSLog(@"[ScreenshotTools][Perf] photoSave completion success=%@", success ? @"YES" : @"NO");
            if (success) {
                STShowOverlayToast(wasRegion
                    ? @"区域录屏已保存到照片（只保留选区）"
                    : @"录屏套壳完成，已保存到照片", YES);
                // 区域录屏只保留选区：成品保存成功后全屏原录屏
                // 必删，不看「不保留原视频」开关；失败上面 fail
                // 路径不清原视频。
                [self deleteOriginalRecordingForce:wasRegion];
                if (wasRegion) [self clearRegionState];
            } else [self failWithMessage:@"保存视频失败，请重试。"];
        });
    });
}

- (void)deleteOriginalRecordingForce:(BOOL)force {
    if (!force && !STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO)) return;
    // 拼段区域录屏：每段全屏原片都要删，按文件名认领（同步
    // 捕获，clearRegionState 之后延迟块里还拿得到）。
    NSMutableSet<NSString *> *segmentNames = [NSMutableSet set];
    if (force) {
        for (NSURL *u in self.regionSegmentURLs)
            if (u.lastPathComponent.length)
                [segmentNames addObject:u.lastPathComponent];
    }
    NSString *savedID = [self.originalVideoAssetID copy];
    NSDate *start = [self.originalVideoStartDate copy] ?: [NSDate dateWithTimeIntervalSinceNow:-600];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSMutableArray<PHAsset *> *targets = [NSMutableArray array];
        @try {
            if (savedID.length) {
                PHFetchResult<PHAsset *> *res = [PHAsset fetchAssetsWithLocalIdentifiers:@[savedID] options:nil];
                for (PHAsset *asset in res) if (asset.mediaType == PHAssetMediaTypeVideo) [targets addObject:asset];
            }
            if (segmentNames.count) {
                PHFetchOptions *segOptions = [PHFetchOptions new];
                segOptions.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
                segOptions.fetchLimit = 60;
                PHFetchResult<PHAsset *> *segRes = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:segOptions];
                for (PHAsset *asset in segRes) {
                    for (PHAssetResource *resource in
                         [PHAssetResource assetResourcesForAsset:asset]) {
                        if ([segmentNames containsObject:
                             resource.originalFilename ?: @""]) {
                            [targets addObject:asset];
                            break;
                        }
                    }
                }
            }
            if (!targets.count) {
                // DCIM 路径没有拿到 PHAsset：按录制开始时间找最新的一段视频（排除我们的 lptk-/qylp- 输出）。
                NSSet<NSString *> *outputIDs = STLocalOutputAlbumAssetIDs();
                PHFetchOptions *options = [PHFetchOptions new];
                options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
                options.fetchLimit = 30;
                PHFetchResult<PHAsset *> *res = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options];
                NSDate *cutoff = [start dateByAddingTimeInterval:-5.0];
                for (PHAsset *asset in res) {
                    if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) break;
                    if (!asset.localIdentifier.length) continue;
                    if ([outputIDs containsObject:asset.localIdentifier]) continue;
                    if (STVideoAssetIsOurOutput(asset)) continue;
                    [targets addObject:asset];
                    break;
                }
            }
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] original recording lookup failed: %@", e.reason);
        }
        if (!targets.count) {
            NSLog(@"[ScreenshotTools] original recording video not found for deletion");
            return;
        }
        @try {
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetChangeRequest deleteAssets:targets];
            } completionHandler:^(BOOL ok, NSError *error) {
                NSLog(@"[ScreenshotTools] original recording video delete ok=%@ err=%@", ok ? @"YES" : @"NO", error.localizedDescription ?: @"");
            }];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] original recording delete exception: %@", e.reason);
        }
    });
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:NO];
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA {
    @try {
        [self st_runExportAsset:sourceAsset useBGM:useBGM forceBGRA:forceBGRA];
    } @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] export exception: %@ %@", e.name, e.reason);
        [self failWithMessage:@"录屏套壳处理失败，请重试。"];
    }
}

- (void)st_runExportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA {
    self.cancelled = NO;
    [self releaseFastHoleBuffer];
    self.exportStartTime = CACurrentMediaTime();
    self.readerStartTime = CACurrentMediaTime(); self.videoDoneTime = 0; self.audioDoneTime = 0;
    self.failDetail = nil;
    // 区域录屏与录屏套壳共用本管线：系统录屏全屏原片逐帧先裁
    // 选区，套壳时裁后内容 aspect-fit 进区域素材屏幕区（不拉伸），
    // 不套壳时成品就是选区本身。音频/BGM/原声口径完全一致。
    BOOL regionMode = self.regionActive;
    BOOL framedMode = !regionMode || self.regionFramed;
    AVAssetTrack *sourceVideo = [[sourceAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!sourceVideo) {
        [self failWithMessage:@"录屏中没有视频轨道。"];
        return;
    }
    double sourceSeconds = CMTimeGetSeconds(sourceAsset.duration);
    if (!isfinite(sourceSeconds) || sourceSeconds <= 0.05) {
        [self failWithMessage:@"录屏视频时长无效，无法套壳。"];
        return;
    }
    // 横屏录屏：按 preferredTransform 算显示尺寸/方向，壳随横屏旋转，
    // 逐帧先转正再贴合；旧版忽略 transform 且 scaleX/scaleY 独立缩放，
    // 横屏画面会被压进竖屏屏幕区变形（甚至侧躺）。
    CGAffineTransform preferred = sourceVideo.preferredTransform;
    CGSize displaySize = CGRectApplyAffineTransform(
        CGRectMake(0, 0, sourceVideo.naturalSize.width,
                   sourceVideo.naturalSize.height), preferred).size;
    displaySize = CGSizeMake(fabs(displaySize.width), fabs(displaySize.height));
    if (displaySize.width < 16 || displaySize.height < 16) {
        [self failWithMessage:@"录屏视频尺寸无效。"];
        return;
    }
    int sourceOrientation = 1;
    if (preferred.a == 0 && preferred.b == 1 &&
        preferred.c == -1 && preferred.d == 0) sourceOrientation = 6;
    else if (preferred.a == 0 && preferred.b == -1 &&
             preferred.c == 1 && preferred.d == 0) sourceOrientation = 8;
    else if (preferred.a == -1 && preferred.b == 0 &&
             preferred.c == 0 && preferred.d == -1) sourceOrientation = 3;
    // 选区映射到显示像素（左上原点）：归一化选区按显示尺寸等比
    // 落位，录屏分辨率与会话 bounds 不同也不偏。会话横竖与视频
    // 横竖不一致（选完转屏再录）时把归一化矩形旋 90° 对齐内容。
    CGRect cropDisplay = CGRectMake(0, 0, displaySize.width, displaySize.height);
    if (regionMode) {
        CGRect norm = CGRectStandardize(self.regionRectNorm);
        BOOL sessionLandscape = self.regionBoundsSize.width >
            self.regionBoundsSize.height;
        BOOL displayLandscape = displaySize.width > displaySize.height;
        if (sessionLandscape != displayLandscape &&
            self.regionBoundsSize.width > 0) {
            // 顺时针会话（rotation>0）内容相对视频转 -90°，逆时针反之。
            norm = self.regionRotation > 0
                ? CGRectMake(norm.origin.y, 1.0 - CGRectGetMaxX(norm),
                             norm.size.height, norm.size.width)
                : CGRectMake(1.0 - CGRectGetMaxY(norm), norm.origin.x,
                             norm.size.height, norm.size.width);
        }
        cropDisplay = CGRectMake(norm.origin.x * displaySize.width,
                                 norm.origin.y * displaySize.height,
                                 norm.size.width * displaySize.width,
                                 norm.size.height * displaySize.height);
        cropDisplay = CGRectIntersection(cropDisplay,
            CGRectMake(0, 0, displaySize.width, displaySize.height));
        if (cropDisplay.size.width < 16 || cropDisplay.size.height < 16) {
            [self failWithMessage:@"选区太小，无法生成区域录屏。"];
            return;
        }
    }
    UIImage *shell = nil;
    STQuad quad;
    memset(&quad, 0, sizeof(quad));
    CGFloat shellW = 0, shellH = 0;
    CGFloat scale = 1.0;
    size_t outW = 0, outH = 0;
    if (framedMode) {
        STActiveFrame *active = regionMode
            ? [STActiveFrame openRegionWithError:NULL]
            : [STActiveFrame openWithError:NULL];
        if (!active) { STSetSelectedFrame(ST_BUILTIN_ID, NULL);
            active = regionMode ? [STActiveFrame openRegionWithError:NULL]
                                : [STActiveFrame openWithError:NULL]; }
        if (!active || ![active readOverlayImage:&shell quad:&quad]) {
            [self failWithMessage:@"套壳素材不可用，无法处理录屏。"];
            return;
        }
        // 全屏套壳壳随整屏横竖转；区域套壳壳随选区内容横竖转
        // （同区域图片套壳 STCompositeInternal 口径）。
        CGFloat contentAspect = regionMode
            ? cropDisplay.size.width / cropDisplay.size.height
            : displaySize.width / displaySize.height;
        BOOL clockwise = regionMode
            ? self.regionRotation > 0
            : (sourceOrientation == 6 ||
               (sourceOrientation == 1 &&
                UIDevice.currentDevice.orientation ==
                    UIDeviceOrientationLandscapeRight));
        STRotateShellForAspect(contentAspect, &shell, &quad, clockwise);
        shellW = shell.size.width; shellH = shell.size.height;
        if (shellW <= 0 || shellH <= 0) {
            [self failWithMessage:@"套壳素材尺寸无效。"];
            return;
        }
        // Same canvas as screenshot framing: template PNG dimensions,
        // uniformly scaled down only if too large for H.264.
        scale = MIN(1.0, 1920.0 / MAX(shellW, shellH));
        outW = (size_t)lround(shellW * scale);
        outH = (size_t)lround(shellH * scale);
    } else {
        // 不套壳：成品就是选区原生像素（长边超 1920 等比缩）。
        scale = MIN(1.0, 1920.0 / MAX(cropDisplay.size.width,
                                      cropDisplay.size.height));
        outW = (size_t)lround(cropDisplay.size.width * scale);
        outH = (size_t)lround(cropDisplay.size.height * scale);
    }
    if (outW & 1) outW--;
    if (outH & 1) outH--;
    if (outW < 16 || outH < 16) { [self failWithMessage:@"套壳素材尺寸无效。"]; return; }

    NSString *tempDir = NSTemporaryDirectory();
    NSURL *videoOnlyURL = [NSURL fileURLWithPath:[tempDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STRecVideo_%@.mp4", NSUUID.UUID.UUIDString]]];
    [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:sourceAsset error:&error];
    if (!reader) { [self failWithMessage:@"无法读取录屏视频。"]; return; }
    // Same decode path as SnapFrame-Lite: ask AVAssetReader for IOSurface/Metal-backed
    // BGRA frames so CIImage can consume the decoded frame directly on the GPU without
    // an extra YUV->RGB pass. If the enhanced settings fail, retry with plain BGRA.
    NSDictionary *readerSettings;
    if (forceBGRA) {
        readerSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    } else {
        readerSettings = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES
        };
    }
    AVAssetReaderTrackOutput *videoOut = [[AVAssetReaderTrackOutput alloc] initWithTrack:sourceVideo outputSettings:readerSettings];
    videoOut.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:videoOut]) { [self failWithMessage:@"无法读取录屏视频轨道。"]; return; }
    [reader addOutput:videoOut];
    self.videoReader = reader;
    self.tempVideoURL = videoOnlyURL;

    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:videoOnlyURL fileType:AVFileTypeMPEG4 error:&error];
    if (!writer) { [self failWithMessage:@"无法创建录屏套壳文件。"]; return; }
    double sourceFPS = sourceVideo.nominalFrameRate;
    double minFrameFPS = 0.0;
    double frameDur = CMTimeGetSeconds(sourceVideo.minFrameDuration);
    if (frameDur > 0.0001) minFrameFPS = 1.0 / frameDur;
    if (sourceFPS < 15.0 && minFrameFPS >= 15.0 && minFrameFPS <= 120.0) sourceFPS=minFrameFPS;
    if (sourceFPS < 15.0 || sourceFPS > 120.0) sourceFPS=30.0;
    int expectedFPS=MAX(15,MIN(120,(int)lround(sourceFPS)));
    // Normalize to fixed 30/60fps to prevent VFR/phone editor timestamps from
    // advertising a very low average rate in Photos. Preserve every decoded frame
    // by sampling onto a deterministic output timeline.
    int outputFPS=expectedFPS>=50?60:30;
    // Bitrate: follow the source rate with headroom; higher caps so re-encoding
    // doesn't visibly degrade the recording (was capped at 12 Mbps).
    double estimatedRate = sourceVideo.estimatedDataRate;
    double bitrateCap = (MIN(outW, outH) >= 1080) ? 30000000.0 : 10000000.0;
    double targetRate = estimatedRate > 0.0 ? MIN(MAX(estimatedRate * 1.10, 6000000.0), bitrateCap) : bitrateCap;
    long long averageBitRate = (long long)MAX(2000000.0, targetRate);
    NSDictionary *compression = @{
        AVVideoAverageBitRateKey: @(averageBitRate),
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
        AVVideoMaxKeyFrameIntervalKey: @(MAX(30, expectedFPS * 2)),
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
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferPoolMinimumBufferCountKey: @4
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:videoIn sourcePixelBufferAttributes:bufferAttrs];
    if (![writer canAddInput:videoIn]) { [self failWithMessage:@"无法写入录屏套壳视频。"]; return; }
    [writer addInput:videoIn];
    if ([videoIn respondsToSelector:NSSelectorFromString(@"setPerformsMultiPassEncodingIfSupported:")]) {
        @try { [videoIn setValue:@NO forKey:@"performsMultiPassEncodingIfSupported"]; } @catch (__unused NSException *e) {}
    }
    self.videoWriter = writer;

    // Fast path: when using the original audio only, pass compressed audio samples
    // directly through AVAssetReader -> AVAssetWriter (no PCM decode/AAC re-encode).
    NSURL *audioBgmURL = useBGM ? (self.chosenBGMURL ?: STBGMFileURL()) : nil;
    AVURLAsset *audioBgmAsset = (useBGM && audioBgmURL) ? [AVURLAsset URLAssetWithURL:audioBgmURL options:nil] : nil;
    AVAssetTrack *audioBgmTrack = [[audioBgmAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    double bgmSeconds = audioBgmAsset ? CMTimeGetSeconds(audioBgmAsset.duration) : 0.0;
    BOOL bgmDurationValid = isfinite(bgmSeconds) && bgmSeconds > 0.2;
    BOOL bgmFileValid = audioBgmURL && [[NSFileManager defaultManager] isReadableFileAtPath:audioBgmURL.path];
    BOOL audioBgmActive = (useBGM && bgmFileValid && audioBgmTrack && bgmDurationValid);
    BOOL audioKeepOriginal = !audioBgmActive || !STFlag(ST_REC_BGM_MUTE_KEY, NO);
    // BGM mixing is deferred to a separate AVAssetExportSession stage after the
    // video render finishes. Mixing inside the AVAssetWriter pass meant two
    // requestMediaData blocks touching a writer that can fail mid-way; any
    // exception there aborted SpringBoard. This keeps the proven video-only
    // writer path untouched for BGM recordings.
    BOOL deferAudioToExportSession = audioBgmActive;
    AVAssetTrack *sourceAudio = [[sourceAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    AVAssetReader *audioReader = nil;
    AVAssetReaderAudioMixOutput *audioOut = nil;
    AVAssetReaderTrackOutput *audioPassthroughOut = nil;
    AVAssetWriterInput *audioIn = nil;
    BOOL hasAudio = NO;
    BOOL audioPassthrough = NO;

    if (!deferAudioToExportSession && !audioBgmActive && audioKeepOriginal && sourceAudio) {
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
    if (!deferAudioToExportSession && !audioPassthrough && ((audioKeepOriginal && sourceAudio) || audioBgmActive)) {
        @try {
        AVMutableComposition *audioComp = [AVMutableComposition composition];
        NSMutableArray<AVAudioMixInputParameters *> *mixParams = [NSMutableArray array];
        if (audioKeepOriginal && sourceAudio) {
            AVMutableCompositionTrack *track = [audioComp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            if (track) {
                [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceAudio atTime:kCMTimeZero error:&error];
                AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                [params setVolume:1.0f atTime:kCMTimeZero];
                [mixParams addObject:params];
            }
        }
        if (audioBgmActive) {
            AVMutableCompositionTrack *track = [audioComp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            if (track) {
                CMTime total = sourceAsset.duration, cursor = kCMTimeZero;
                int segments = 0;
                while (CMTimeCompare(cursor, total) < 0 && segments < 240) {
                    CMTime remaining = CMTimeSubtract(total, cursor);
                    CMTime segment = CMTimeMinimum(audioBgmAsset.duration, remaining);
                    double seconds = CMTimeGetSeconds(segment);
                    if (!isfinite(seconds) || seconds <= 0.02) break;
                    [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, segment) ofTrack:audioBgmTrack atTime:cursor error:&error];
                    cursor = CMTimeAdd(cursor, segment);
                    segments++;
                }
                AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                [params setVolume:1.0f atTime:kCMTimeZero];
                [mixParams addObject:params];
            }
        }
        AVAssetReader *aReader = audioComp.tracks.count ? [[AVAssetReader alloc] initWithAsset:audioComp error:&error] : nil;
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
            } @catch (__unused NSException *audioException) {
            if (audioIn) { @try { [audioIn markAsFinished]; } @catch (__unused NSException *e2) {} audioIn = nil; }
            audioReader = nil; audioOut = nil; hasAudio = NO;
        }
}
    self.audioReader = audioReader;
    self.audioPassthroughUsed = audioPassthrough;

    @try {
        if (![reader startReading]) { [self failWithMessage:@"无法开始读取录屏视频。"]; return; }
        if (![writer startWriting]) { @try { [reader cancelReading]; } @catch (__unused NSException *e1) {} [self failWithMessage:@"无法开始写入录屏套壳视频。"]; return; }
        [writer startSessionAtSourceTime:kCMTimeZero];
    } @catch (NSException *startException) {
        NSLog(@"[ScreenshotTools] start exception: %@", startException.reason);
        [self failWithMessage:@"无法开始写入录屏套壳视频。"];
        return;
    }

    static CIContext *ciContext;
    static CGColorSpaceRef srgbSpace;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        srgbSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!srgbSpace) srgbSpace = CGColorSpaceCreateDeviceRGB();
        NSDictionary *ciOptions = @{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO,
            kCIContextWorkingColorSpace: (__bridge id)srgbSpace,
            kCIContextOutputColorSpace: (__bridge id)srgbSpace
        };
        id<MTLDevice> metalDevice = MTLCreateSystemDefaultDevice();
        ciContext = metalDevice
            ? [CIContext contextWithMTLDevice:metalDevice options:ciOptions]
            : [CIContext contextWithOptions:ciOptions];
    });
    // Rasterize the static shell once at output size (SnapFrame-Lite does the same via
    // UIGraphicsImageRenderer). Wrapping a huge shell PNG in a per-frame CIImage scale
    // transform forces Core Image to re-evaluate the large source every frame.
    UIImage *templateImage = nil;
    if (framedMode) {
        UIGraphicsImageRendererFormat *templateFormat = [UIGraphicsImageRendererFormat defaultFormat];
        templateFormat.scale = 1;
        templateFormat.opaque = NO;
        templateFormat.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *templateRenderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH) format:templateFormat];
        templateImage = [templateRenderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
            CGContextSetInterpolationQuality(rendererContext.CGContext, kCGInterpolationHigh);
            [shell drawInRect:CGRectMake(0, 0, outW, outH)];
        }];
    }
    self.rasterizedTemplate = templateImage;
    CIImage *shellImage = templateImage ? [CIImage imageWithCGImage:templateImage.CGImage] : nil;
    if (framedMode && !shellImage) { [self failWithMessage:@"套壳素材不可用，无法处理录屏。"]; return; }
    // 擦除蒙版与截图套壳同一张（STFrameEraseMask，自适应半透壳）：
    // 视频方框贴满屏幕区后先盖蒙版再盖壳，圆角外/壳外的原图方角
    // 被压黑，半透明长截图素材录屏不再漏四角。视频无 alpha 通道，
    // 蒙版（黑、alpha=擦除量）直接 source-over 盖视频，最终不透明
    // 画面与截图路 destination-out 后落黑底等价。蒙版只算一次、
    // 按输出尺寸栅格化一次，逐帧只多一层全画布合成。
    // 无开口/壳外判不出（不透明方壳）蒙版为 nil，保持原合成。
    CIImage *eraseMaskImage = nil;
    UIImage *eraseMask = framedMode ? STFrameEraseMask(shell, quad) : nil;
    if (eraseMask.CGImage) {
        UIGraphicsImageRendererFormat *maskFormat = [UIGraphicsImageRendererFormat defaultFormat];
        maskFormat.scale = 1;
        maskFormat.opaque = NO;
        maskFormat.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *maskRenderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH) format:maskFormat];
        UIImage *maskTemplate = [maskRenderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
            CGContextSetInterpolationQuality(rendererContext.CGContext, kCGInterpolationHigh);
            [eraseMask drawInRect:CGRectMake(0, 0, outW, outH)];
        }];
        if (maskTemplate.CGImage)
            eraseMaskImage = [CIImage imageWithCGImage:maskTemplate.CGImage];
    }
    // Optional watermark: either composited onto each source frame before it is
    // placed inside the phone screen, or over the whole rendered canvas after framing.
    UIImage *watermarkImage = (STWatermarkRecEnabled() && STWatermarkReady()) ? STWatermarkLoadImage() : nil;
    BOOL watermarkAfterFrame = STWatermarkModeValue() == STWatermarkModeAfterFrame;
    // Precompute the screen hole in output pixels (top-left origin) and in Core Image coordinates (bottom-left).
    double qminX = quad.p[0].x, qmaxX = quad.p[0].x, qminY = quad.p[0].y, qmaxY = quad.p[0].y;
    for (int i = 1; i < 4; i++) {
        qminX = fmin(qminX, quad.p[i].x); qmaxX = fmax(qmaxX, quad.p[i].x);
        qminY = fmin(qminY, quad.p[i].y); qmaxY = fmax(qmaxY, quad.p[i].y);
    }
    double tolQ = fmax(4.0, 0.02 * fmax(outW, outH));
    BOOL rectangular = fabs(quad.p[0].x - qminX) * scale < tolQ && fabs(quad.p[0].y - qminY) * scale < tolQ &&
                       fabs(quad.p[1].x - qmaxX) * scale < tolQ && fabs(quad.p[1].y - qminY) * scale < tolQ &&
                       fabs(quad.p[2].x - qmaxX) * scale < tolQ && fabs(quad.p[2].y - qmaxY) * scale < tolQ &&
                       fabs(quad.p[3].x - qminX) * scale < tolQ && fabs(quad.p[3].y - qmaxY) * scale < tolQ;
    CGFloat holeX = (CGFloat)(qminX * scale), holeW = (CGFloat)((qmaxX - qminX) * scale);
    CGFloat holeH = (CGFloat)((qmaxY - qminY) * scale);
    CGFloat holeCIY = (CGFloat)outH - (CGFloat)(qmaxY * scale);
    if (framedMode && (holeW < 8 || holeH < 8)) rectangular = NO;
    if (regionMode) {
        // 内容落位：套壳时选区 aspect-fit 居中进屏幕区（空白黑底、
        // 不拉伸，同区域图片套壳）；不套壳内容铺满成品画布。
        // 区域套壳一律矩形落位（透视 quad 取包围盒，同区域合成
        // 先 aspect-fit 再贴合的近似，选区外内容绝不进成品）。
        rectangular = YES;
        if (framedMode) {
            CGFloat fit = MIN(holeW / cropDisplay.size.width,
                              holeH / cropDisplay.size.height);
            CGFloat contentW = cropDisplay.size.width * fit;
            CGFloat contentH = cropDisplay.size.height * fit;
            holeX += (holeW - contentW) / 2.0;
            holeCIY += (holeH - contentH) / 2.0;
            holeW = contentW;
            holeH = contentH;
        } else {
            holeX = 0; holeCIY = 0;
            holeW = (CGFloat)outW; holeH = (CGFloat)outH;
        }
    }
    STQuad quadCopy = quad;
    CGColorSpaceRef colorSpace = srgbSpace;
    double duration = CMTimeGetSeconds(sourceAsset.duration);
    if (duration <= 0.01) duration = 1;

    STShowHUD();
    if (regionMode) STSetHUDTitle(@"处理区域录屏中 · 点按取消");
    STUpdateHUD(0);
    dispatch_queue_t finishQueue = dispatch_queue_create("com.netskao.screenshottools.recfinish", DISPATCH_QUEUE_SERIAL);
    __block NSUInteger processedFrameCount = 0;
    __block NSUInteger encodedFrameCount = 0;
    __block int64_t lastOutputFrameIndex = -1;
    __block CVPixelBufferRef heldOutputBuffer = NULL;
    __block double videoReadSeconds = 0;
    __block double videoWorkSeconds = 0;
    __block double audioReadSeconds = 0;
    __block double audioWorkSeconds = 0;
    __block NSInteger pendingInputs = hasAudio ? 2 : 1;
    __block BOOL finishStarted = NO;
    __block BOOL attemptAborted = NO;
    __block BOOL writerAborted = NO;
    // AVAssetWriterInput raises an ObjC exception when a pixel buffer is appended
    // after the writer was cancelled/finished (prepareToEndSession). Inside a
    // dispatch block that exception terminates the whole process — this is what
    // aborted SpringBoard. Every append goes through these guarded helpers.
    __block BOOL (^appendLoupeFrame)(CVPixelBufferRef, int64_t) = ^BOOL(CVPixelBufferRef buf, int64_t index) {
        if (writerAborted || self.cancelled) return NO;
        if (writer.status != AVAssetWriterStatusWriting) { writerAborted = YES; return NO; }
        @try {
            return [adaptor appendPixelBuffer:buf withPresentationTime:CMTimeMake(index, outputFPS)];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] appendPixelBuffer exception: %@", e.reason);
            writerAborted = YES;
            self.failDetail = [NSString stringWithFormat:@"writer-abort: %@", e.reason ?: @"-"];
            return NO;
        }
    };
    __block BOOL (^appendLoupeAudio)(CMSampleBufferRef) = ^BOOL(CMSampleBufferRef sbuf) {
        if (writerAborted || self.cancelled) return NO;
        if (writer.status != AVAssetWriterStatusWriting) { writerAborted = YES; return NO; }
        @try {
            return [audioIn appendSampleBuffer:sbuf];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] appendSampleBuffer exception: %@", e.reason);
            writerAborted = YES;
            self.failDetail = [NSString stringWithFormat:@"writer-abort: %@", e.reason ?: @"-"];
            return NO;
        }
    };
    void (^safeMarkFinished)(AVAssetWriterInput *) = ^(AVAssetWriterInput *input) {
        if (!input) return;
        @try { [input markAsFinished]; } @catch (NSException *e) { NSLog(@"[ScreenshotTools] markAsFinished exception: %@", e.reason); }
    };
    void (^safeCancelWriting)(void) = ^{
        @try { [writer cancelWriting]; } @catch (NSException *e) { NSLog(@"[ScreenshotTools] cancelWriting exception: %@", e.reason); }
    };
    void (^safeCancelReader)(AVAssetReader *target) = ^(AVAssetReader *target) {
        if (!target) return;
        @try { [target cancelReading]; } @catch (NSException *e) { NSLog(@"[ScreenshotTools] cancelReading exception: %@", e.reason); }
    };
    CMSampleBufferRef (^safeCopyVideoSample)(void) = ^CMSampleBufferRef(void) {
        @try { return [videoOut copyNextSampleBuffer]; }
        @catch (NSException *e) { NSLog(@"[ScreenshotTools] video copyNextSampleBuffer exception: %@", e.reason); return NULL; }
    };
    CMSampleBufferRef (^safeCopyAudioSample)(void) = ^CMSampleBufferRef(void) {
        @try {
            return audioPassthrough ? [audioPassthroughOut copyNextSampleBuffer] : [audioOut copyNextSampleBuffer];
        } @catch (NSException *e) { NSLog(@"[ScreenshotTools] audio copyNextSampleBuffer exception: %@", e.reason); return NULL; }
    };
    void (^finishWriterIfReady)(void) = ^{
        dispatch_async(finishQueue, ^{
            if (attemptAborted) return;
            pendingInputs -= 1;
            if (pendingInputs > 0 || finishStarted) return;
            finishStarted = YES;
            if (writer.status != AVAssetWriterStatusWriting) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    [self failWithMessage:@"录屏套壳视频渲染失败。"];
                });
                return;
            }
            @try {
            [writer finishWritingWithCompletionHandler:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    CFTimeInterval completedAt = CACurrentMediaTime();
                    NSLog(@"[ScreenshotTools][Perf] total=%.2fs video=%.2fs audio=%.2fs readV=%.2fs workV=%.2fs readA=%.2fs workA=%.2fs inputFrames=%lu outputFrames=%lu processFPS=%.1f outputFPS=%.2f sourceFPS=%.2f audioPass=%@ output=%zux%zu",
                          completedAt - self.exportStartTime,
                          self.videoDoneTime > 0 && self.readerStartTime > 0 ? self.videoDoneTime - self.readerStartTime : -1,
                          self.audioDoneTime > 0 && self.readerStartTime > 0 ? self.audioDoneTime - self.readerStartTime : -1,
                          videoReadSeconds, videoWorkSeconds, audioReadSeconds, audioWorkSeconds,
                          (unsigned long)processedFrameCount, (unsigned long)encodedFrameCount,
                          (self.videoDoneTime > self.readerStartTime) ? processedFrameCount / (self.videoDoneTime-self.readerStartTime) : 0,
                          outputFPS, sourceFPS, audioPassthrough ? @"YES" : @"NO", outW, outH);
                    if (writer.status != AVAssetWriterStatusCompleted) {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:@"录屏套壳视频渲染失败。"];
                        return;
                    }
                    if (deferAudioToExportSession) {
                        [self finishAudioAndExport:videoOnlyURL sourceAsset:sourceAsset useBGM:useBGM];
                    } else {
                        [self saveVideoAtURL:videoOnlyURL];
                    }
                });
            }];
            } @catch (NSException *finishException) {
                NSLog(@"[ScreenshotTools] finishWriting exception: %@", finishException.reason);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    [self failWithMessage:@"录屏套壳视频渲染失败。"];
                });
            }
        });
    };

    dispatch_queue_t videoQueue = dispatch_queue_create("com.netskao.screenshottools.recvideo", DISPATCH_QUEUE_SERIAL);
    __block BOOL videoFinished = NO;
    __block BOOL videoDraining = NO;
    __block int64_t tailEndIndex = -1;
    __block CVPixelBufferRef pendingOutputBuffer = NULL;
    __block int64_t pendingOutputIndex = -1;
    __block CFTimeInterval lastHUD = 0;
    __block CMTime firstVideoPTS = kCMTimeInvalid;
    __block CMTime lastVideoPTS = kCMTimeInvalid;
    [videoIn requestMediaDataWhenReadyOnQueue:videoQueue usingBlock:^{
        while (videoIn.isReadyForMoreMediaData && !videoFinished) {
            @autoreleasepool {

            if (self.cancelled || writerAborted) {
                videoFinished = YES;
                if (pendingOutputBuffer) { CVPixelBufferRelease(pendingOutputBuffer); pendingOutputBuffer = NULL; }
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                safeMarkFinished(videoIn);
                return;
            }
            BOOL hardFail = NO;

            // A rendered frame may still be waiting for the encoder to become ready
            // again. appendPixelBuffer: must only be called while the input reports
            // isReadyForMoreMediaData == YES; calling it while the encoder queue is
            // full returns NO with writer.status still Writing (which is exactly the
            // "writer=1 err=-" failure seen on-device).
            if (pendingOutputBuffer && pendingOutputIndex <= lastOutputFrameIndex) {
                // Frame lands inside an already-covered CFR tick: drop it.
                CVPixelBufferRelease(pendingOutputBuffer);
                pendingOutputBuffer = NULL;
            }
            if (pendingOutputBuffer) {
                if (heldOutputBuffer && pendingOutputIndex - lastOutputFrameIndex > (int64_t)(outputFPS * 2.0)) {
                    pendingOutputIndex = lastOutputFrameIndex + 1;
                }
                while (heldOutputBuffer && lastOutputFrameIndex + 1 < pendingOutputIndex) {
                    if (!videoIn.isReadyForMoreMediaData) break;
                    int64_t nextIndex = lastOutputFrameIndex + 1;
                    if (!appendLoupeFrame(heldOutputBuffer, nextIndex)) {
                        if (!videoIn.isReadyForMoreMediaData) break;
                        hardFail = YES; break;
                    }
                    lastOutputFrameIndex = nextIndex; encodedFrameCount++;
                }
                if (!hardFail && pendingOutputBuffer && (!heldOutputBuffer || lastOutputFrameIndex + 1 == pendingOutputIndex) && videoIn.isReadyForMoreMediaData) {
                    if (appendLoupeFrame(pendingOutputBuffer, pendingOutputIndex)) {
                        CVPixelBufferRetain(pendingOutputBuffer);
                        if (heldOutputBuffer) CVPixelBufferRelease(heldOutputBuffer);
                        heldOutputBuffer = pendingOutputBuffer;
                        lastOutputFrameIndex = pendingOutputIndex; encodedFrameCount++;
                        CVPixelBufferRelease(pendingOutputBuffer);
                        pendingOutputBuffer = NULL;
                    } else if (videoIn.isReadyForMoreMediaData) {
                        hardFail = YES;
                    }
                }
                if (!hardFail && pendingOutputBuffer) {
                    if (!videoIn.isReadyForMoreMediaData) break;   // encoder busy: wait for the next callback
                    continue;                                        // ready again: retry the pending frame first
                }
            }
            if (hardFail) {
                if (self.failDetail.length == 0) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                if (pendingOutputBuffer) { CVPixelBufferRelease(pendingOutputBuffer); pendingOutputBuffer = NULL; }
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                videoFinished = YES;
                attemptAborted = YES;
                writerAborted = YES;
                safeCancelReader(reader);
                safeCancelWriting();
                self.videoReader = nil;
                self.videoWriter = nil;
                self.audioReader = nil;
                NSString *detail = self.failDetail ?: @"";
                BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled) return;
                    if (retryWithBGRA) {
                        NSLog(@"[ScreenshotTools][Perf] GPU BGRA render failed (%@), retry plain BGRA", detail);
                        [self releaseFastHoleBuffer];
                        [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                    } else {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                    }
                });
                break;
            }

            // The reader gave us no more samples; pad the held frame to the end
            // duration, but only in slices while the encoder is ready.
            if (videoDraining) {
                NSUInteger guardCount = 0;
                NSUInteger guardLimit = (NSUInteger)(outputFPS * 2);
                while (lastOutputFrameIndex < tailEndIndex && guardCount++ < guardLimit) {
                    if (!videoIn.isReadyForMoreMediaData) break;
                    int64_t nextIndex = lastOutputFrameIndex + 1;
                    if (!appendLoupeFrame(heldOutputBuffer, nextIndex)) {
                        if (!videoIn.isReadyForMoreMediaData) break;
                        hardFail = YES; break;
                    }
                    lastOutputFrameIndex = nextIndex; encodedFrameCount++;
                }
                if (hardFail) {
                    if (self.failDetail.length == 0) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                    if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                    videoFinished = YES;
                    attemptAborted = YES;
                    writerAborted = YES;
                    safeCancelReader(reader);
                    safeCancelWriting();
                    self.videoReader = nil; self.videoWriter = nil; self.audioReader = nil;
                    NSString *detail = self.failDetail ?: @"";
                    BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self.cancelled) return;
                        if (retryWithBGRA) {
                            [self releaseFastHoleBuffer];
                            [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                        } else {
                            [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                            [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                        }
                    });
                    break;
                }
                if (lastOutputFrameIndex < tailEndIndex && guardCount < guardLimit) break; // encoder busy: resume on next callback
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                self.videoDoneTime = CACurrentMediaTime();
                videoFinished = YES;
                safeMarkFinished(videoIn);
                finishWriterIfReady();
                break;
            }

            CFTimeInterval videoReadStart = CACurrentMediaTime();
            CMSampleBufferRef sample = safeCopyVideoSample();
            videoReadSeconds += CACurrentMediaTime() - videoReadStart;
            if (!sample) {
                CMTime assetDuration = sourceAsset.duration;
                double seconds = CMTimeGetSeconds(assetDuration);
                int64_t endIndex = isfinite(seconds) && seconds > 0 ? (int64_t)ceil(seconds * outputFPS) - 1 : lastOutputFrameIndex;
                if (endIndex < lastOutputFrameIndex) endIndex = lastOutputFrameIndex;
                tailEndIndex = endIndex;
                videoDraining = YES;
                continue;
            }
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
            if (!CMTIME_IS_VALID(pts)) pts = processedFrameCount == 0 ? kCMTimeZero : CMTimeAdd(lastVideoPTS, sourceVideo.minFrameDuration);
            if (!CMTIME_IS_VALID(firstVideoPTS)) firstVideoPTS = pts;
            pts = CMTimeSubtract(pts, firstVideoPTS);
            if (CMTIME_IS_VALID(lastVideoPTS) && CMTimeCompare(pts,lastVideoPTS) <= 0) {
                CMTime step = sourceVideo.minFrameDuration;
                if (!CMTIME_IS_VALID(step) || CMTimeGetSeconds(step) <= 0) step = CMTimeMake(1, expectedFPS);
                pts = CMTimeAdd(lastVideoPTS, step);
            }
            lastVideoPTS = pts;
            double ptsSeconds = CMTimeGetSeconds(pts);
            CFTimeInterval videoWorkStart = CACurrentMediaTime();
            CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sample);
            CVPixelBufferRef outputBuffer = NULL;
            BOOL rendered = NO;
            int64_t targetIndex = 0;
            if (pixelBuffer && adaptor.pixelBufferPool) {
                if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool, &outputBuffer) == kCVReturnSuccess && outputBuffer) {
                    CGRect canvas = CGRectMake(0, 0, outW, outH);
                    CIImage *source = [CIImage imageWithCVPixelBuffer:pixelBuffer options:@{kCIImageColorSpace: (__bridge id)colorSpace}];
                    if (sourceOrientation != 1)
                        source = [source imageByApplyingOrientation:sourceOrientation];
                    CGRect extent = source.extent;
                    if (extent.size.width > 0 && extent.size.height > 0) {
                        // 区域录屏先裁选区：cropDisplay 是显示像素
                        // 左上原点，CI 是左下原点，y 翻一次；按帧
                        // 实际 extent 等比换算（解码尺寸与显示尺寸
                        // 不一致也不偏）。全屏套壳裁整帧行为不变。
                        CGRect cropCI = extent;
                        if (regionMode) {
                            CGFloat kx = extent.size.width / displaySize.width;
                            CGFloat ky = extent.size.height / displaySize.height;
                            cropCI = CGRectMake(
                                extent.origin.x + cropDisplay.origin.x * kx,
                                extent.origin.y + (displaySize.height -
                                    CGRectGetMaxY(cropDisplay)) * ky,
                                cropDisplay.size.width * kx,
                                cropDisplay.size.height * ky);
                            cropCI = CGRectIntersection(cropCI, extent);
                        }
                        CGFloat sw = cropCI.size.width, sh = cropCI.size.height;
                        CGFloat scaleX = holeW / sw, scaleY = holeH / sh;
                        CIImage *cropped = [source imageByCroppingToRect:cropCI];
                        CIImage *normalized = [cropped
                            imageByApplyingTransform:
                                CGAffineTransformMakeTranslation(
                                    -cropCI.origin.x, -cropCI.origin.y)];
                        if (watermarkImage && !watermarkAfterFrame) {
                            CIImage *combined = STWatermarkCompositeCIImage(normalized, watermarkImage);
                            if (combined) normalized = combined;
                        }
                        CIImage *render = nil;
                        CIImage *background = nil;
                        if (rectangular) {
                            CIImage *scaled = [normalized imageByApplyingTransform:CGAffineTransformMakeScale(scaleX, scaleY)];
                            if (scaled) {
                                CIImage *placed = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(holeX, holeCIY)];
                                background = [placed imageByCroppingToRect:canvas];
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
                            if (warp.outputImage)
                                background = [warp.outputImage imageByCroppingToRect:canvas];
                        }
                        if (background) {
                            // 先蒙版压掉开口外/壳外的视频方角，再盖壳；
                            // 壳后水印（watermarkAfterFrame）在下面另叠，
                            // 不受蒙版影响。不套壳区域录屏 background
                            // 本身就是成品（只有选区）。
                            if (eraseMaskImage)
                                background = [eraseMaskImage imageByCompositingOverImage:background];
                            render = shellImage
                                ? [shellImage imageByCompositingOverImage:background]
                                : background;
                        }
                        if (render && watermarkImage && watermarkAfterFrame) {
                            CIImage *combined = STWatermarkCompositeCIImage(render, watermarkImage);
                            if (combined) render = combined;
                        }
                        if (render) {
                            [ciContext render:render toCVPixelBuffer:outputBuffer bounds:canvas colorSpace:colorSpace];
                            double sec = CMTimeGetSeconds(pts);
                            targetIndex = isfinite(sec) && sec > 0 ? (int64_t)llround(sec * outputFPS) : 0;
                            if (targetIndex < 0) targetIndex = 0;
                            rendered = YES;
                        }
                    }
                }
            }
            CFRelease(sample);
            videoWorkSeconds += CACurrentMediaTime() - videoWorkStart;
            if (!rendered) {
                if (outputBuffer) CVPixelBufferRelease(outputBuffer);
                self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                videoFinished = YES;
                attemptAborted = YES;
                writerAborted = YES;
                safeCancelReader(reader);
                safeCancelWriting();
                self.videoReader = nil; self.videoWriter = nil; self.audioReader = nil;
                NSString *detail = self.failDetail ?: @"";
                BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled) return;
                    if (retryWithBGRA) {
                        [self releaseFastHoleBuffer];
                        [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                    } else {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                    }
                });
                break;
            }
            // Hand the buffer to the state machine at the top of the loop; it will
            // be appended once videoIn reports ready again.
            pendingOutputBuffer = outputBuffer;
            pendingOutputIndex = targetIndex;
            processedFrameCount++;
            CFTimeInterval now = CACurrentMediaTime();
            if (now - lastHUD > 0.1) {
                lastHUD = now;
                float progress = (float)MIN(1.0, ptsSeconds / duration) * 0.96f;
                dispatch_async(dispatch_get_main_queue(), ^{ STUpdateHUD(progress); });
            }
        
            }
        }
    }];
    if (hasAudio && audioIn && (audioOut || audioPassthroughOut)) {
        dispatch_queue_t audioQueue = dispatch_queue_create("com.netskao.screenshottools.recaudio", DISPATCH_QUEUE_SERIAL);
        __block BOOL audioFinished = NO;
        [audioIn requestMediaDataWhenReadyOnQueue:audioQueue usingBlock:^{
            while (audioIn.isReadyForMoreMediaData && !audioFinished) {
                if (self.cancelled || attemptAborted || writerAborted) { audioFinished = YES; safeMarkFinished(audioIn); return; }
                CFTimeInterval audioReadStart = CACurrentMediaTime();
                CMSampleBufferRef sample = safeCopyAudioSample();
                audioReadSeconds += CACurrentMediaTime() - audioReadStart;
                if (!sample) {
                    audioFinished = YES;
                    self.audioDoneTime = CACurrentMediaTime();
                    safeMarkFinished(audioIn);
                    finishWriterIfReady();
                    break;
                }
                CFTimeInterval audioWorkStart = CACurrentMediaTime();
                BOOL ok = appendLoupeAudio(sample);
                CFRelease(sample);
                audioWorkSeconds += CACurrentMediaTime() - audioWorkStart;
                if (!ok) {
                    audioFinished = YES;
                    safeMarkFinished(audioIn);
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
    @try {
        [self st_finishAudioAndExport:videoOnlyURL sourceAsset:sourceAsset useBGM:useBGM];
    } @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] audio export exception: %@ %@", e.name, e.reason);
        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
        [self failWithMessage:@"录屏套壳音频合成失败，请重试。"];
    }
}

- (void)st_finishAudioAndExport:(NSURL *)videoOnlyURL sourceAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    if (self.cancelled) return;
    AVURLAsset *videoAsset = [AVURLAsset URLAssetWithURL:videoOnlyURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *videoTrackSrc = [[videoAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!videoTrackSrc) { [self failWithMessage:@"录屏套壳视频生成失败。"]; return; }
    NSURL *bgmURL = self.chosenBGMURL ?: STBGMFileURL();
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
        [NSString stringWithFormat:@"STRecFrame_%@.mp4", NSUUID.UUID.UUIDString]];
    NSURL *finalURL = [NSURL fileURLWithPath:finalPath];
    [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
    self.tempFinalURL = finalURL;
    // 只有需要真正混音（多条音轨）才重新编码；单音轨（仅原声或仅 BGM）直接 passthrough，避免视频被二次压缩。
    NSString *preset = (audioMix || audioTracks > 1) ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough;
    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition presetName:preset];
    if (!exportSession) { [self failWithMessage:@"无法创建录屏套壳导出任务。"]; return; }
    exportSession.outputURL = finalURL;
    exportSession.outputFileType = AVFileTypeMPEG4;
    exportSession.shouldOptimizeForNetworkUse = NO;
    if (audioMix) exportSession.audioMix = audioMix;
    self.exportSession = exportSession;
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *timer) {
        float base = self.noFrameBGMOnly ? 0.05f : 0.72f;
        STUpdateHUD(base + (float)exportSession.progress * (1.0f - base));
    }];
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                if (self.cancelled) return;
                [self.progressTimer invalidate];
                self.progressTimer = nil;
                // 仅 BGM 模式传入的是原始录屏文件，不能删；临时副本（在 tmp 目录）才删。
                BOOL isTempCopy = [videoOnlyURL.path hasPrefix:NSTemporaryDirectory()];
                if (!self.noFrameBGMOnly || isTempCopy) [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                if (exportSession.status == AVAssetExportSessionStatusCompleted) {
                    STUpdateHUD(1.0f);
                    [self saveVideoAtURL:finalURL];
                } else {
                    [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
                    [self failWithMessage:[NSString stringWithFormat:@"录屏套壳导出失败（%ld）。", (long)exportSession.status]];
                }
            } @catch (NSException *e) {
                NSLog(@"[ScreenshotTools] export completion exception: %@", e.reason);
                [self failWithMessage:@"录屏套壳导出失败，请重试。"];
            }
        });
    }];
}
@end

// 自动开始系统录屏（不拉控制中心、不用用户再点）：直接触发系统
// 录屏 CC 模块（com.apple.replaykit.controlcenter.screencapture）
// 的开关，跟在控制中心点它同一条路（3 秒倒计时、状态栏红点、
// 停止方式、落相册全是系统的）。优先用控制中心已有的模块实例；
// 用户没把录屏加进控制中心时现加载 ReplayKitModule.bundle 的
// principalClass 建一个并保活到录屏结束。防御式调用：类/方法不在
// 返回 NO，调用方明说失败，绝不退回拉控制中心让用户自己点。
static id STCallObject(id target, SEL sel) {
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}
static id STCallObjectArg(id target, SEL sel, id arg) {
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
}
// 对一个候选对象拨开关到指定态：已是目标态（倒计时中开/已停
// 关）也算已触发。暂停/继续/结束都走这条，跟控制中心点录屏
// 同一开关。
static BOOL STSetRecordCandidate(id candidate, BOOL selected, BOOL verify) {
    if (!candidate) return NO;
    SEL setSel = NSSelectorFromString(@"setSelected:");
    if (![candidate respondsToSelector:setSel])
        setSel = NSSelectorFromString(@"_setSelected:");
    SEL isSel = NSSelectorFromString(@"isSelected");
    BOOL hasState = [candidate respondsToSelector:isSel];
    if ([candidate respondsToSelector:setSel]) {
        if (hasState &&
            ((BOOL (*)(id, SEL))objc_msgSend)(candidate, isSel) == selected)
            return YES;
        ((void (*)(id, SEL, BOOL))objc_msgSend)(candidate, setSel, selected);
        // 自建实例必须验状态真翻过去：旧版 plain init 建的模块
        // 内部管理器是空的，setSelected: 响应了却什么都不发生，
        // 还报成功，最后 12 秒超时「自动开始失败」。验不过就
        // 换下一个候选/类，不假装触发了。真实例（控制中心已有/
        // hook 缓存）不验，免倒计时状态口径不同误判再拨回去。
        if (verify && hasState &&
            ((BOOL (*)(id, SEL))objc_msgSend)(candidate, isSel) != selected)
            return NO;
        return YES;
    }
    for (NSString *name in @[@"toggleSelected", @"toggle"]) {
        SEL sel = NSSelectorFromString(name);
        if ([candidate respondsToSelector:sel]) {
            if (hasState &&
                ((BOOL (*)(id, SEL))objc_msgSend)(candidate, isSel) == selected)
                return YES;
            ((void (*)(id, SEL))objc_msgSend)(candidate, sel);
            if (verify && hasState &&
                ((BOOL (*)(id, SEL))objc_msgSend)(candidate, isSel) != selected)
                return NO;
            return YES;
        }
    }
    return NO;
}
// 实例 -> 候选链：内容模块优先，视图控制器垫底（它可能只改 UI）。
static BOOL STSetRecordInstanceVerify(id instance, BOOL selected, BOOL verify) {
    if (!instance) return NO;
    NSMutableArray *candidates = [NSMutableArray array];
    for (NSString *name in @[@"contentModule", @"module",
                             @"contentViewController", @"viewController"]) {
        id obj = STCallObject(instance, NSSelectorFromString(name));
        if (obj && ![candidates containsObject:obj])
            [candidates addObject:obj];
    }
    if (![candidates containsObject:instance])
        [candidates addObject:instance];
    // 非 VC 的先拨：模块本体 setSelected: 才是真触发录屏的那下。
    for (id candidate in candidates) {
        if ([candidate isKindOfClass:UIViewController.class]) continue;
        if (STSetRecordCandidate(candidate, selected, verify)) return YES;
    }
    for (id candidate in candidates) {
        if (![candidate isKindOfClass:UIViewController.class]) continue;
        if (STSetRecordCandidate(candidate, selected, verify)) return YES;
    }
    return NO;
}
static BOOL STSetRecordInstance(id instance, BOOL selected) {
    return STSetRecordInstanceVerify(instance, selected, NO);
}
static BOOL STClassNameIsRecordModule(Class cls) {
    NSString *name = NSStringFromClass(cls);
    return [name containsString:@"ReplayKit"] ||
           [name containsString:@"RecordScreen"] ||
           [name containsString:@"ScreenCapture"] ||
           [name containsString:@"ScreenRecording"];
}
static BOOL STObjectIsRecordModule(id obj) {
    if (!obj) return NO;
    NSString *identifier =
        @"com.apple.replaykit.controlcenter.screencapture";
    for (NSString *name in @[@"moduleIdentifier", @"identifier"]) {
        id value = STCallObject(obj, NSSelectorFromString(name));
        if ([value isKindOfClass:NSString.class] &&
            [value isEqualToString:identifier])
            return YES;
    }
    return STClassNameIsRecordModule([obj class]) &&
        [obj respondsToSelector:NSSelectorFromString(@"setSelected:")];
}
// 运行时遍历找真实例：instanceForModuleIdentifier: 是 CCSupport
// 给 CCUIModuleInstanceManager 加的分类方法，系统本身没有——
// 旧版靠它取实例，没装 CCSupport 永远取不到，只能 plain init
// 自建空模块假触发。改从 SBControlCenterController 出发遍历
// ivar 图（跳过 UIView/CALayer 子树防爆炸，visited 防环），
// 按 identifier / 类名认录屏模块实例。
static id STFindRecordModule(id root, NSMutableSet *visited,
                             NSInteger depth) {
    if (!root || depth < 0 || visited.count > 4000) return nil;
    NSValue *key = [NSValue valueWithPointer:(__bridge void *)root];
    if ([visited containsObject:key]) return nil;
    [visited addObject:key];
    if (STObjectIsRecordModule(root)) return root;
    if ([root isKindOfClass:NSDictionary.class]) {
        id byID = root[@"com.apple.replaykit.controlcenter.screencapture"];
        if (byID) return byID;
        for (id value in [root allValues]) {
            id found = STFindRecordModule(value, visited, depth - 1);
            if (found) return found;
        }
        return nil;
    }
    if ([root isKindOfClass:NSArray.class] ||
        [root isKindOfClass:NSSet.class]) {
        for (id value in root) {
            id found = STFindRecordModule(value, visited, depth - 1);
            if (found) return found;
        }
        return nil;
    }
    if ([root isKindOfClass:NSString.class] ||
        [root isKindOfClass:NSNumber.class] ||
        [root isKindOfClass:NSData.class] ||
        [root isKindOfClass:NSDate.class] ||
        [root isKindOfClass:UIView.class] ||
        [root isKindOfClass:CALayer.class])
        return nil;
    for (Class cls = [root class]; cls && cls != NSObject.class;
         cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            const char *ivarName = ivar_getName(ivars[i]);
            if (ivarName && (strstr(ivarName, "view") ||
                             strstr(ivarName, "View") ||
                             strstr(ivarName, "layer") ||
                             strstr(ivarName, "Layer")))
                continue;
            id value = nil;
            @try { value = object_getIvar(root, ivars[i]); }
            @catch (__unused NSException *e) {}
            if (!value) continue;
            id found = STFindRecordModule(value, visited, depth - 1);
            if (found) { free(ivars); return found; }
        }
        free(ivars);
    }
    return nil;
}
static id STExistingRecordModuleInstance(void) {
    NSString *identifier =
        @"com.apple.replaykit.controlcenter.screencapture";
    NSMutableArray *roots = [NSMutableArray array];
    Class ccCls = NSClassFromString(@"SBControlCenterController");
    id controller = STCallObject(ccCls, @selector(sharedInstance));
    if (controller) [roots addObject:controller];
    Class managerCls = NSClassFromString(@"CCUIModuleInstanceManager");
    for (NSString *name in @[@"sharedInstance", @"sharedManager",
                             @"defaultManager"]) {
        id manager = STCallObject(managerCls,
                                  NSSelectorFromString(name));
        if (manager && ![roots containsObject:manager])
            [roots addObject:manager];
    }
    Class uiCls = NSClassFromString(@"SBUIController");
    id ui = STCallObject(uiCls, @selector(sharedInstance));
    if (ui && ![roots containsObject:ui]) [roots addObject:ui];
    // 装了 CCSupport 时分类方法直接可用，先试（便宜）。
    for (id root in roots) {
        for (NSString *name in @[@"instanceForModuleIdentifier:",
                                 @"moduleInstanceForModuleIdentifier:",
                                 @"instanceForIdentifier:"]) {
            id instance = STCallObjectArg(root,
                                          NSSelectorFromString(name),
                                          identifier);
            if (instance) return instance;
        }
    }
    NSMutableSet *visited = [NSMutableSet set];
    for (id root in roots) {
        id found = STFindRecordModule(root, visited, 6);
        if (found) return found;
    }
    return nil;
}
// hook 缓存真实例：用户手动在控制中心点过一次录屏，模块的
// setSelected: 就被我们记下实例，之后自动开始直接拨它，
// 不再靠遍历猜。只 swizzle 录屏模块类自己实现的那份
// setSelected:（继承自 CCUIToggleModule 的不碰，免污染
// 所有开关模块）。
static IMP gSTRecordSetSelectedOrig;
static void STRecordSetSelectedHook(id self, SEL _cmd, BOOL selected) {
    if (STClassNameIsRecordModule([self class]))
        gSTRegionRecordModule = self;
    if (gSTRecordSetSelectedOrig)
        ((void (*)(id, SEL, BOOL))gSTRecordSetSelectedOrig)(
            self, _cmd, selected);
}
static void STInstallRecordModuleHook(void) {
    static BOOL installed;
    if (installed) return;
    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:
            @"/System/Library/ControlCenter/Bundles/ReplayKitModule.bundle"];
        if (bundle) [bundle load];
        NSMutableArray *classes = [NSMutableArray array];
        if (bundle.principalClass) [classes addObject:bundle.principalClass];
        for (NSString *name in @[@"RPControlCenterContentModule",
                                 @"RPControlCenterModule",
                                 @"ReplayKitControlCenterModule",
                                 @"CCUIRecordScreenModule",
                                 @"RPRecordScreenModule"]) {
            Class cls = NSClassFromString(name);
            if (cls && ![classes containsObject:cls])
                [classes addObject:cls];
        }
        for (Class cls in classes) {
            if (!STClassNameIsRecordModule(cls)) continue;
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            for (unsigned int i = 0; i < count; i++) {
                if (method_getName(methods[i]) !=
                    NSSelectorFromString(@"setSelected:"))
                    continue;
                gSTRecordSetSelectedOrig =
                    method_getImplementation(methods[i]);
                method_setImplementation(methods[i],
                    (IMP)STRecordSetSelectedHook);
                installed = YES;
                break;
            }
            free(methods);
            if (installed) break;
        }
    } @catch (__unused NSException *e) {}
}
static BOOL STSetSystemScreenRecording(BOOL selected) {
    @try {
        STInstallRecordModuleHook();
        // 已缓存/自建模块优先：暂停/继续/结束拨的必须是启动那一个。
        if (gSTRegionRecordModule &&
            STSetRecordInstance(gSTRegionRecordModule, selected))
            return YES;
        id existing = STExistingRecordModuleInstance();
        if (existing && STSetRecordInstance(existing, selected)) {
            gSTRegionRecordModule = existing;
            return YES;
        }
        if (!selected) return NO;
        // 没加进控制中心：现建模块实例并保活（clearRegionState
        // 释放）。带 identifier 的初始化优先，plain init 垫底；
        // 建一个验一个，状态没真翻过去就换下一个类，不假成功。
        NSBundle *bundle = [NSBundle bundleWithPath:
            @"/System/Library/ControlCenter/Bundles/ReplayKitModule.bundle"];
        if (!bundle || ![bundle load]) return NO;
        NSMutableArray *classes = [NSMutableArray array];
        if (bundle.principalClass) [classes addObject:bundle.principalClass];
        for (NSString *name in @[@"RPControlCenterContentModule",
                                 @"RPControlCenterModule",
                                 @"ReplayKitControlCenterModule",
                                 @"CCUIRecordScreenModule",
                                 @"RPRecordScreenModule"]) {
            Class cls = NSClassFromString(name);
            if (cls && ![classes containsObject:cls])
                [classes addObject:cls];
        }
        NSString *identifier =
            @"com.apple.replaykit.controlcenter.screencapture";
        for (Class cls in classes) {
            for (NSString *initName in @[@"initWithModuleIdentifier:",
                                         @"initWithIdentifier:",
                                         @"init"]) {
                SEL initSel = NSSelectorFromString(initName);
                if (![cls instancesRespondToSelector:initSel]) continue;
                id module = [cls alloc];
                module = [initName isEqualToString:@"init"]
                    ? [module init]
                    : ((id (*)(id, SEL, id))objc_msgSend)(
                          module, initSel, identifier);
                if (!module) continue;
                if (STSetRecordInstanceVerify(module, selected, YES)) {
                    gSTRegionRecordModule = module;
                    return YES;
                }
            }
        }
        gSTRegionRecordModule = nil;
        return NO;
    } @catch (__unused NSException *e) {
        if (selected) gSTRegionRecordModule = nil;
        return NO;
    }
}

BOOL STArmRegionSystemRecording(CGRect rect, CGSize boundsSize,
                                CGFloat rotation, BOOL framed,
                                NSString **message) {
    STRecordManager *manager = STRecordManager.shared;
    if (manager.processing || manager.waitingVideo) {
        if (message) *message = @"正在处理上一段录屏，稍后再试";
        return NO;
    }
    if (manager.regionPending || manager.regionActive) {
        if (message) *message = @"已有一段区域录屏在等待/进行中";
        return NO;
    }
    CGRect clamped = CGRectIntersection(CGRectStandardize(rect),
        CGRectMake(0, 0, boundsSize.width, boundsSize.height));
    if (boundsSize.width <= 0 || boundsSize.height <= 0 ||
        clamped.size.width < 16 || clamped.size.height < 16) {
        if (message) *message = @"选区太小，无法区域录屏";
        return NO;
    }
    manager.regionRectNorm = CGRectMake(
        clamped.origin.x / boundsSize.width,
        clamped.origin.y / boundsSize.height,
        clamped.size.width / boundsSize.width,
        clamped.size.height / boundsSize.height);
    manager.regionBoundsSize = boundsSize;
    manager.regionRotation = rotation;
    manager.regionFramed = framed;
    manager.regionPaused = NO;
    manager.regionPauseStopping = NO;
    manager.regionResuming = NO;
    manager.regionEnding = NO;
    manager.regionSegmentURLs = [NSMutableArray array];
    manager.regionFirstStartDate = nil;
    manager.regionSegmentStartDate = nil;
    manager.regionArmedDate = [NSDate date];
    // 只留选区框：框选层/动作卡片/底部按键已退出消失，这里
    // 只上选区框 + 暂停/结束键（排除录制画面，不进成品）。
    [manager showRegionOverlay];
    NSUInteger generation = ++manager.regionGeneration;
    if (UIScreen.mainScreen.isCaptured) {
        // 已在系统录屏中：认领当前这段，停止后只保留选区。
        manager.regionActive = YES;
        manager.regionFirstStartDate = [NSDate date];
        manager.regionSegmentStartDate = manager.regionFirstStartDate;
        [manager updateRegionOverlay];
        if (message) *message = framed
            ? @"已锁定选区（套壳），停止系统录屏后只保留选区"
            : @"已锁定选区，停止系统录屏后只保留选区";
        return YES;
    }
    manager.regionPending = YES;
    // 自动触发后系统有 3 秒倒计时才真开始；12 秒还没开始就是
    // 触发没生效，取消锁定并明说，不让选区悬着误裁后面的录屏。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (manager.regionPending &&
            manager.regionGeneration == generation) {
            [manager clearRegionState];
            STShowOverlayToast(@"区域录屏自动开始失败，已取消", NO);
        }
    });
    if (!STSetSystemScreenRecording(YES)) {
        [manager clearRegionState];
        if (message) *message = @"系统录屏自动开始失败，请重试";
        return NO;
    }
    if (message) *message = framed
        ? @"区域录屏启动中（套壳），停止系统录屏后只保留选区"
        : @"区域录屏启动中，停止系统录屏后只保留选区";
    return YES;
}

void STStartRecordingFrameMonitor(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenCapturedDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        [STRecordManager.shared captureChanged];
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        [STRecordManager.shared captureChanged];
        // 提前 hook 录屏模块 setSelected: 缓存真实例。延迟几秒
        // 等桌面起来再加载模块 bundle，不在构造/启动期抢跑；
        // 区域录屏触发时也会再装一次兜底。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(5.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STInstallRecordModuleHook();
        });
    });
}
