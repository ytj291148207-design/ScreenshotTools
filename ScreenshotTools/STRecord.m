#import "STRecord.h"
#import "STShared.h"
#import "STFrame.h"
#import "STIcons.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>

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

static void STShowResultAlert(NSString *title, NSString *message);
typedef void (^STBGMChoiceHandler)(BOOL useBGM, NSURL *bgmURL);
@interface STBGMChooserController : UITableViewController
@property(nonatomic,copy) NSArray<NSURL *> *bgms;
@property(nonatomic,copy) STBGMChoiceHandler choice;
@end
@implementation STBGMChooserController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择录屏 BGM";
    self.tableView.rowHeight = 54;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.alwaysBounceVertical = NO;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(cancel)];
}
- (void)cancel {
    self.choice = nil;
    dispatch_async(dispatch_get_main_queue(), ^{ STDismissSystemAlert(); });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section == 0 ? self.bgms.count : 1; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? [NSString stringWithFormat:@"已导入 BGM（%lu 首）", (unsigned long)self.bgms.count] : @"其他选择";
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"ScreenshotToolsBGMChoice";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    if (indexPath.section == 0) {
        NSURL *url = self.bgms[indexPath.row];
        cell.textLabel.text = url.lastPathComponent;
        cell.detailTextLabel.text = @"使用这首音乐";
        cell.imageView.image = STIconNamedSized(@"music", 24.0);
        cell.imageView.tintColor = UIColor.systemBlueColor;
    } else {
        cell.textLabel.text = @"保留原视频音频";
        cell.detailTextLabel.text = @"不叠加背景音乐";
        cell.imageView.image = STIconNamedSized(@"volumeoff", 24.0);
        cell.imageView.tintColor = UIColor.secondaryLabelColor;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    STBGMChoiceHandler handler = self.choice;
    NSURL *url = indexPath.section == 0 ? self.bgms[indexPath.row] : nil;
    BOOL useBGM = indexPath.section == 0;
    self.choice = nil;
    // Dismiss on the next runloop so this controller remains alive for the
    // remainder of UIKit's didSelectRow callback (avoids use-after-free crash).
    dispatch_async(dispatch_get_main_queue(), ^{
        STDismissSystemAlert();
        @try { if (handler) handler(useBGM,url); }
        @catch (__unused NSException *e) { STShowResultAlert(@"录屏套壳", @"读取 BGM 失败，请换一首音乐。"); }
    });
}
@end

static void STPresentBGMChooser(NSArray<NSURL *> *bgms, STBGMChoiceHandler handler) {
    STDismissSystemAlert();
    @try {
    STBGMChooserController *list = [[STBGMChooserController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    list.bgms = bgms ?: @[];
    list.choice = handler;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:list];
    UIWindowScene *scene = STActiveScene();
    CGRect screen = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    gAlertWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:screen];
    gAlertWindow.frame = screen;
    gAlertWindow.windowLevel = UIWindowLevelAlert + 20000;
    gAlertWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    root.view.frame = screen;
    gAlertRoot = root;
    gAlertWindow.rootViewController = root;
    UIControl *dimmer = [[UIControl alloc] initWithFrame:root.view.bounds];
    dimmer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dimmer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.34];
    [dimmer addTarget:list action:@selector(cancel) forControlEvents:UIControlEventTouchUpInside];
    [root.view addSubview:dimmer];

    CGFloat width = MIN(520.0, screen.size.width - 28.0);
    CGFloat maxHeight = screen.size.height - 120.0;
    CGFloat navigationBarHeight = 44.0;
    // Compute table height from the exact row/header counts instead of relying
    // on a possibly-zero contentSize before the table has entered the hierarchy.
    CGFloat headerH = 30.0;
    CGFloat rowsH = 54.0 * (CGFloat)(list.bgms.count + 1);
    CGFloat sectionsH = headerH * 2.0 + 12.0;
    CGFloat contentH = rowsH + sectionsH;
    CGFloat height = MIN(maxHeight, navigationBarHeight + contentH);
    height = MAX(height, 170.0);
    list.tableView.frame = CGRectMake(0, 0, width, MAX(120.0, height - navigationBarHeight));
    list.tableView.alwaysBounceVertical = (navigationBarHeight + contentH > maxHeight + 0.5);

    navigation.view.frame = CGRectMake((screen.size.width - width) / 2.0,
                                       (screen.size.height - height) / 2.0,
                                       width, height);
    navigation.view.layer.cornerRadius = 18.0;
    navigation.view.layer.cornerCurve = kCACornerCurveContinuous;
    navigation.view.clipsToBounds = YES;
    navigation.view.layer.shadowColor = UIColor.blackColor.CGColor;
    navigation.view.layer.shadowOpacity = 0.25;
    navigation.view.layer.shadowRadius = 24.0;
    navigation.view.layer.shadowOffset = CGSizeMake(0, 8);
    [root.view addSubview:navigation.view];
    [root addChildViewController:navigation];
    [navigation didMoveToParentViewController:root];
    [gAlertWindow makeKeyAndVisible];
    } @catch (__unused NSException *e) {
        STDismissSystemAlert();
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择录屏 BGM" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        NSInteger limit = MIN((NSInteger)bgms.count, 24);
        for (NSInteger i = 0; i < limit; i++) {
            NSURL *url = bgms[(NSUInteger)i];
            [sheet addAction:[UIAlertAction actionWithTitle:url.lastPathComponent style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { if (handler) handler(YES,url); }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"使用原视频音频" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { if (handler) handler(NO,nil); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        STPresentSystemAlert(sheet);
    }
}

static void STShowResultAlert(NSString *title, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        STDismissSystemAlert();
    }]];
    STPresentSystemAlert(alert);
}

// ---------------------------------------------------------------- delete originals
static NSUInteger STStoredSourceCount(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value=CFBridgingRelease(CFPreferencesCopyAppValue(ST_SOURCE_COUNT_KEY, ST_DOMAIN));
    NSUInteger n=[value isKindOfClass:NSNumber.class]?[value unsignedIntegerValue]:0;
    if(n==0){
        NSString *countPath=[[STSourceFingerprintPath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"last_source_count.txt"];
        NSString *text=[NSString stringWithContentsOfFile:countPath encoding:NSUTF8StringEncoding error:nil];
        n=(NSUInteger)text.integerValue;
    }
    return n;
}

static void STDeleteRecentScreenshotAssets(NSUInteger count, void (^completion)(BOOL ok, NSString *message)) {
    if(count==0){ if(completion)completion(NO,@"没有可删除的截图。"); return; }
    PHAuthorizationStatus status=[PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if(status!=PHAuthorizationStatusAuthorized&&status!=PHAuthorizationStatusLimited){
        if(completion)completion(NO,@"需要相册读写权限，原图仍保留。"); return;
    }
    PHFetchOptions *options=[PHFetchOptions new];
    options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit=(NSUInteger)MAX((NSInteger)count*4,(NSInteger)12);
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSMutableArray<PHAsset *> *targets=[NSMutableArray array];
    NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-1800];
    for(PHAsset *asset in result){
        if(targets.count>=count) break;
        if(!(asset.mediaSubtypes&PHAssetMediaSubtypePhotoScreenshot)) continue;
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        [targets addObject:asset];
    }
    if(targets.count<count){ if(completion)completion(NO,[NSString stringWithFormat:@"只找到 %lu 张最近截图，未删除。",(unsigned long)targets.count]); return; }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest deleteAssets:targets];
    } completionHandler:^(BOOL success,NSError *error){
        dispatch_async(dispatch_get_main_queue(),^{
            if(success){ STClearSourceFingerprints(); if(completion)completion(YES,@""); }
            else if(completion)completion(NO,@"删除请求失败，原图仍保留。");
        });
    }];
}

void STDeleteSourceFingerprints(NSArray<NSData *> *fingerprints, void (^completion)(BOOL ok, NSString *message)) {
    if (!fingerprints.count) {
        NSUInteger fallback=STStoredSourceCount();
        if(fallback>=1) STDeleteRecentScreenshotAssets(fallback,completion);
        else if(completion) completion(NO,@"没有记录到本次截图的来源图片。");
        return;
    }
    PHAuthorizationStatus status=[PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if(status==PHAuthorizationStatusNotDetermined && [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"] length]){
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen){
            dispatch_async(dispatch_get_main_queue(),^{ if(chosen==PHAuthorizationStatusAuthorized||chosen==PHAuthorizationStatusLimited) STDeleteSourceFingerprints(fingerprints,completion); else if(completion)completion(NO,@"需要相册读写权限，原图仍保留。"); });
        }]; return;
    }
    if(status!=PHAuthorizationStatusAuthorized&&status!=PHAuthorizationStatusLimited){
        NSUInteger fallback=STStoredSourceCount();
        if(fallback>=1) STDeleteRecentScreenshotAssets(fallback,completion);
        else if(completion)completion(NO,@"需要相册读写权限，原图仍保留。");
        return;
    }
    PHFetchOptions *options=[PHFetchOptions new]; options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSMutableArray<PHAsset *> *targets=[NSMutableArray array]; NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-1800];
    for(PHAsset *asset in result){
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        if(!(asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot)) continue;
        PHImageRequestOptions *req=[PHImageRequestOptions new]; req.networkAccessAllowed=NO; req.synchronous=YES;
        req.deliveryMode=PHImageRequestOptionsDeliveryModeFastFormat;
        __block UIImage *image=nil;
        [[PHImageManager defaultManager] requestImageForAsset:asset targetSize:CGSizeMake(160,160) contentMode:PHImageContentModeAspectFit options:req resultHandler:^(UIImage *r,NSDictionary *info){ image=r; }];
        NSData *fingerprint=STSourceFingerprint(image);
        BOOL matched=NO;
        for(NSData *expected in fingerprints) if(STFingerprintsMatch(fingerprint,expected)){ matched=YES; break; }
        if(matched) [targets addObject:asset];
        if(targets.count>=fingerprints.count) break;
    }
    if(targets.count<fingerprints.count){
        // Photos may hand back a different rendition; fall back to the exact
        // number of recent screenshot assets rather than leaving the user stuck.
        NSUInteger fallback=STStoredSourceCount();
        if(fallback>=1){ STDeleteRecentScreenshotAssets(fallback,completion); return; }
        if(completion)completion(NO,[NSString stringWithFormat:@"只匹配到 %lu/%lu 张本次原截图，未删除任何照片。",(unsigned long)targets.count,(unsigned long)fingerprints.count]);
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{ [PHAssetChangeRequest deleteAssets:targets]; } completionHandler:^(BOOL success,NSError *error){
        dispatch_async(dispatch_get_main_queue(),^{ if(success){ STClearSourceFingerprints(); if(completion)completion(YES,@""); } else if(completion)completion(NO,@"删除请求失败，原图仍保留。"); });
    }];
}

void STAskDeleteScreenshotsWithInfo(NSUInteger count, NSArray<NSData *> *fingerprints) {
    NSUInteger sourceCount=MAX(count,fingerprints.count);
    if(sourceCount<2) return;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"截图已保存" message:[NSString stringWithFormat:@"是否删除本次使用的 %lu 张原截图？",(unsigned long)sourceCount] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a){ STDismissSystemAlert(); STClearSourceFingerprints(); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a){
        STDismissSystemAlert();
        STDeleteSourceFingerprints(fingerprints ?: @[], ^(BOOL ok, NSString *message) {
            if(!ok) STShowResultAlert(@"无法删除原图", message);
        });
    }]];
    STPresentSystemAlert(alert);
}
void STAskDeleteScreenshots(NSUInteger count) {
    STAskDeleteScreenshotsWithInfo(count, STReadSourceFingerprints());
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
@property (nonatomic, strong) UIImage *rasterizedTemplate;
@property (nonatomic, copy) NSURL *chosenBGMURL;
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
// Compact liquid-flow progress pill (height ~ text height, dark glass + animated liquid fill).
@interface STHUDProgressView : UIView
@property(nonatomic) float progress;
@end
@implementation STHUDProgressView {
    UIView *_fillClip;
    CAGradientLayer *_liquid;
    CAGradientLayer *_edgeGlow;
    CAShapeLayer *_edgeMask;
    CAShapeLayer *_fillMask;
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
        _edgeGlow.frame = CGRectMake(0, 0, 18, frame.size.height);
        _edgeMask = [CAShapeLayer layer];
        _edgeMask.frame = CGRectMake(0, 0, 18, frame.size.height);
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
        _waveStartTime = CACurrentMediaTime();
        _waveDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updateWave:)];
        if (@available(iOS 15.0, *)) _waveDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 30, 30);
        else _waveDisplayLink.preferredFramesPerSecond = 30;
        [_waveDisplayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        CABasicAnimation *wobble = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        wobble.fromValue = @(-2.5); wobble.toValue = @(2.5); wobble.duration = 0.8;
        wobble.autoreverses = YES; wobble.repeatCount = HUGE_VALF;
        wobble.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_edgeGlow addAnimation:wobble forKey:@"edgeWobble"];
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
- (void)updateWave:(CADisplayLink *)displayLink {
    if (self.hidden || _progress <= 0.01f || _progress >= 0.995f || self.window == nil) return;
    CGFloat height = self.bounds.size.height;
    CGFloat width = self.bounds.size.width;
    CGFloat fillWidth = width * _progress;
    CGFloat phase = (CACurrentMediaTime() - _waveStartTime) * 4.4;
    CGFloat radius = MIN(height/2.0,MAX(0.0,fillWidth/2.0));
    if (fillWidth <= radius + 0.5) return;

    UIBezierPath *fillPath=[UIBezierPath bezierPath];
    [fillPath moveToPoint:CGPointMake(radius,0)];
    [fillPath addLineToPoint:CGPointMake(fillWidth,0)];
    for(NSInteger i=1;i<=40;i++){
        CGFloat t=(CGFloat)i/40.0, y=height*t;
        CGFloat x=fillWidth+6.2*sin(t*M_PI*2.0-phase)+2.6*sin(t*M_PI*3.6-phase*0.62)+1.1*sin(t*M_PI*6.2+phase*0.4);
        [fillPath addLineToPoint:CGPointMake(MAX(radius,x),y)];
    }
    [fillPath addLineToPoint:CGPointMake(radius,height)];
    [fillPath addArcWithCenter:CGPointMake(radius,height-radius) radius:radius startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [fillPath addLineToPoint:CGPointMake(0,radius)];
    [fillPath addArcWithCenter:CGPointMake(radius,radius) radius:radius startAngle:M_PI endAngle:M_PI*1.5 clockwise:YES];
    [fillPath closePath];

    UIBezierPath *edgePath=[UIBezierPath bezierPath];
    [edgePath moveToPoint:CGPointMake(9+1.6*sin(phase),0)];
    for(NSInteger i=1;i<=40;i++){
        CGFloat t=(CGFloat)i/40.0, y=height*t;
        CGFloat x=9+6.2*sin(t*M_PI*2.0-phase)+2.6*sin(t*M_PI*3.6-phase*0.62)+1.1*sin(t*M_PI*6.2+phase*0.4);
        [edgePath addLineToPoint:CGPointMake(x,y)];
    }
    [edgePath addLineToPoint:CGPointMake(0,height)];
    [edgePath addLineToPoint:CGPointMake(0,0)];
    [edgePath closePath];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _fillMask.path=fillPath.CGPath;
    _edgeMask.path=edgePath.CGPath;
    _edgeGlow.frame=CGRectMake(fillWidth-9,0,18,height);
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
        [maskPath moveToPoint:CGPointMake(radius, 0)];
        [maskPath addLineToPoint:CGPointMake(fillWidth, 0)];
        for (NSInteger i = 1; i <= 16; i++) {
            CGFloat t = (CGFloat)i / 16.0;
            CGFloat y = height * t;
            CGFloat x = fillWidth + 3.2 * sin(t * M_PI * 2.6) + 1.4 * sin(t * M_PI * 5.2);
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
    _edgeGlow.frame = CGRectMake(fillWidth - 9.0, 0, 18.0, height);
    _edgeGlow.hidden = progress < 0.025f || progress > 0.995f;
    _percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)lroundf(progress * 100.0f)];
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
    [self releaseFastHoleBuffer];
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
    self.rasterizedTemplate = nil;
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
    STShowHUD();
    STUpdateHUD(0.02f);
    [self findRecentVideoWithAttempts:90];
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
    STShowHUD();
    STUpdateHUD(0.02f);
    // Long recordings can take tens of seconds to be written into Photos.
    // Poll DCIM first, then fall back to the Photos library.
    [self scanDCIMWithAttempts:120 previousSize:-1];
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
    // A single equal-size poll is not enough; file writes can pause mid-recording.
    BOOL stable = url && size > 20000 && previousSize == size && attempts <= 4;
    if (stable) {
        NSLog(@"[ScreenshotTools][Perf] dcimStable size=%lld wait=%.2fs", size,
              self.recordStartDate ? -[self.recordStartDate timeIntervalSinceNow] : -1);
        self.waitingVideo = NO;
        [self promptAudioForURL:url];
        return;
    }
    if (attempts > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self scanDCIMWithAttempts:attempts - 1 previousSize:(url ? size : previousSize)];
        });
    } else {
        self.waitingVideo = NO;
        [self beginPostProcess];
    }
}

- (void)presentAudioChooser:(void (^)(BOOL useBGM, NSURL *bgmURL))choice {
    STPresentBGMChooser(STBGMURLs(),choice);
}
- (void)promptAudioForURL:(NSURL *)fileURL {
    NSArray<NSURL *> *bgms = STBGMURLs();
    if (STEnabled(ST_REC_ASK_KEY) && bgms.count) {
        __weak typeof(self) weakSelf = self;
        [self presentAudioChooser:^(BOOL useBGM, NSURL *bgmURL) {
            weakSelf.chosenBGMURL = useBGM ? bgmURL : nil;
            [weakSelf processAssetURL:fileURL useBGM:useBGM];
        }];
    } else {
        self.chosenBGMURL = nil;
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
        [self failWithMessage:@"系统尚未把录屏保存到照片，请稍后重试。"];
    }
}

- (void)promptAudioForAsset:(PHAsset *)asset {
    NSArray<NSURL *> *bgms = STBGMURLs();
    if (STEnabled(ST_REC_ASK_KEY) && bgms.count) {
        __weak typeof(self) weakSelf = self;
        [self presentAudioChooser:^(BOOL useBGM, NSURL *bgmURL) {
            weakSelf.chosenBGMURL = useBGM ? bgmURL : nil;
            [weakSelf processAsset:asset useBGM:useBGM];
        }];
    } else {
        self.chosenBGMURL = nil;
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
            self.rasterizedTemplate = nil;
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
    self.readerStartTime = CACurrentMediaTime(); self.videoDoneTime = 0; self.audioDoneTime = 0;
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
    double sourceSeconds = CMTimeGetSeconds(sourceAsset.duration);
    if (!isfinite(sourceSeconds) || sourceSeconds <= 0.05) {
        [self failWithMessage:@"录屏视频时长无效，无法套壳。"];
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

    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:videoOnlyURL fileType:AVFileTypeQuickTimeMovie error:&error];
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
    // SnapFrame-Lite style bitrate: ~source rate * 1.05, capped by resolution tier.
    double estimatedRate = sourceVideo.estimatedDataRate;
    double bitrateCap = (MIN(outW, outH) >= 1080) ? 12000000.0 : 4000000.0;
    double targetRate = estimatedRate > 0.0 ? MIN(estimatedRate * 1.05, bitrateCap) : bitrateCap;
    long long averageBitRate = (long long)MAX(1500000.0, targetRate);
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
            if (audioIn) { [audioIn markAsFinished]; audioIn = nil; }
            audioReader = nil; audioOut = nil; hasAudio = NO;
        }
}
    self.audioReader = audioReader;
    self.audioPassthroughUsed = audioPassthrough;

    if (![reader startReading]) { [self failWithMessage:@"无法开始读取录屏视频。"]; return; }
    if (![writer startWriting]) { [reader cancelReading]; [self failWithMessage:@"无法开始写入录屏套壳视频。"]; return; }
    [writer startSessionAtSourceTime:kCMTimeZero];

    static CIContext *ciContext;
    static CGColorSpaceRef srgbSpace;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        srgbSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!srgbSpace) srgbSpace = CGColorSpaceCreateDeviceRGB();
        NSDictionary *ciOptions = @{
            kCIContextUseSoftwareRenderer: @NO,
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
    {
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
    if (!shellImage) { [self failWithMessage:@"套壳素材不可用，无法处理录屏。"]; return; }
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
    if (holeW < 8 || holeH < 8) rectangular = NO;
    STQuad quadCopy = quad;
    CGColorSpaceRef colorSpace = srgbSpace;
    double duration = CMTimeGetSeconds(sourceAsset.duration);
    if (duration <= 0.01) duration = 1;

    STShowHUD();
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
                    [self saveVideoAtURL:videoOnlyURL];
                });
            }];
        });
    };

    dispatch_queue_t videoQueue = dispatch_queue_create("com.netskao.screenshottools.recvideo", DISPATCH_QUEUE_SERIAL);
    __block BOOL videoFinished = NO;
    __block CFTimeInterval lastHUD = 0;
    __block CMTime firstVideoPTS = kCMTimeInvalid;
    __block CMTime lastVideoPTS = kCMTimeInvalid;
    [videoIn requestMediaDataWhenReadyOnQueue:videoQueue usingBlock:^{
        while (videoIn.isReadyForMoreMediaData && !videoFinished) {
            if (self.cancelled) { videoFinished = YES; [videoIn markAsFinished]; return; }
            CFTimeInterval videoReadStart = CACurrentMediaTime();
            CMSampleBufferRef sample = [videoOut copyNextSampleBuffer];
            videoReadSeconds += CACurrentMediaTime() - videoReadStart;
            if (!sample) {
                videoFinished = YES;
                if (heldOutputBuffer) {
                    CMTime assetDuration = sourceAsset.duration;
                    double seconds = CMTimeGetSeconds(assetDuration);
                    int64_t endIndex = isfinite(seconds) && seconds > 0 ? (int64_t)ceil(seconds * outputFPS) - 1 : lastOutputFrameIndex;
                    NSUInteger guardCount = 0;
                    while (lastOutputFrameIndex < endIndex && guardCount++ < (NSUInteger)(outputFPS * 2)) {
                        int64_t nextIndex = lastOutputFrameIndex + 1;
                        if (![adaptor appendPixelBuffer:heldOutputBuffer withPresentationTime:CMTimeMake(nextIndex, outputFPS)]) break;
                        lastOutputFrameIndex = nextIndex; encodedFrameCount++;
                    }
                    CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL;
                }
                self.videoDoneTime = CACurrentMediaTime();
                [videoIn markAsFinished];
                finishWriterIfReady();
                break;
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
            BOOL wrote = NO;
            if (pixelBuffer && adaptor.pixelBufferPool) {
                if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool, &outputBuffer) == kCVReturnSuccess && outputBuffer) {
                    CGRect canvas = CGRectMake(0, 0, outW, outH);
                    CIImage *source = [CIImage imageWithCVPixelBuffer:pixelBuffer options:@{kCIImageColorSpace: (__bridge id)colorSpace}];
                    CGRect extent = source.extent;
                    if (extent.size.width > 0 && extent.size.height > 0) {
                        CGFloat sw = extent.size.width, sh = extent.size.height;
                        CGFloat scaleX = holeW / sw, scaleY = holeH / sh;
                        CIImage *normalized = (extent.origin.x == 0 && extent.origin.y == 0)
                            ? source
                            : [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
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
                            double sec = CMTimeGetSeconds(pts);
                            int64_t targetIndex = isfinite(sec) && sec > 0 ? (int64_t)llround(sec * outputFPS) : 0;
                            if (targetIndex < 0) targetIndex = 0;
                            if (!heldOutputBuffer) {
                                wrote = [adaptor appendPixelBuffer:outputBuffer withPresentationTime:CMTimeMake(targetIndex, outputFPS)];
                                if (wrote) {
                                    CVPixelBufferRetain(outputBuffer); heldOutputBuffer = outputBuffer;
                                    lastOutputFrameIndex = targetIndex; encodedFrameCount++;
                                }
                            } else if (targetIndex > lastOutputFrameIndex) {
                                // Fill ordinary VFR gaps; if an editor pause created a
                                // large discontinuity, jump to the current PTS rather than
                                // synthesizing seconds of frozen frames.
                                if (targetIndex - lastOutputFrameIndex > outputFPS * 2) {
                                    // Rebase after a very long gap, keeping the timestamps monotonic.
                                    targetIndex = lastOutputFrameIndex + 1;
                                }
                                while (lastOutputFrameIndex + 1 < targetIndex) {
                                    int64_t nextIndex = lastOutputFrameIndex + 1;
                                    if (![adaptor appendPixelBuffer:heldOutputBuffer withPresentationTime:CMTimeMake(nextIndex, outputFPS)]) { wrote = NO; break; }
                                    lastOutputFrameIndex = nextIndex; encodedFrameCount++; wrote = YES;
                                }
                                if (lastOutputFrameIndex + 1 == targetIndex) {
                                    if ([adaptor appendPixelBuffer:outputBuffer withPresentationTime:CMTimeMake(targetIndex, outputFPS)]) {
                                        CVPixelBufferRetain(outputBuffer);
                                        CVPixelBufferRelease(heldOutputBuffer);
                                        heldOutputBuffer = outputBuffer;
                                        lastOutputFrameIndex = targetIndex; encodedFrameCount++; wrote = YES;
                                    } else wrote = NO;
                                }
                            } else {
                                // Source frame lands inside an already-covered CFR tick.
                                wrote = YES;
                            }
                            if (!wrote) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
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
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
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
