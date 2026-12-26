#import "STScrollCapture.h"
#import "STShared.h"
#import "STLongStitch.h"
#import "STWatermark.h"
#import "STAlbumSaver.h"
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>

// 滚动长截图（仅 SpringBoard 进程）
// 控制中心「长截图」模块 → Darwin 通知 ST_SCROLL_START → STScrollCaptureStart()
// 定时（0.28s）调用 UICreateScreenUIImage 抓取当前画面 → 后台队列用 STScrollStitcher 按滚动偏移增量拼接
// → 左下方小监控窗实时显示已拼接的长图预览（STExcludeFromSnapshotRecursive 从抓屏中排除）
// 停止滑动约 2 秒（或点 ✓）→ 完成，监控窗显示「继续 / 保留 / 删除」
// 保留 → 渲染整张长图（按需加水印）→ 保存到相册 cjt-n.png → toast「长截图已另存到照片」
// 删除 → 丢弃；取消 ✕ → 丢弃并退出。

static const NSTimeInterval kSTScrollTickInterval = 1.0 / 60.0;   // 60fps 采集+预览
static const NSTimeInterval kSTScrollFallbackInterval = 0.12;    // 快速源未就绪时的截图兜底
static const NSTimeInterval kSTScrollAutoFinishIdle = 2.0;
static const CGFloat kSTScrollPreviewMaxPixelW = 240.0;
static const CGFloat kSTScrollPreviewMaxPixelH = 450.0;

static dispatch_queue_t STScrollStitchQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.ntonia.screenshottools.scrollstitch", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static UIImage *STScrollScreenImage(void) {
    static UIImage *(*createScreenImage)(void) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *sym = dlsym(RTLD_DEFAULT, "UICreateScreenUIImage");
        if (!sym) {
            void *uikit = dlopen("/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY);
            if (uikit) sym = dlsym(uikit, "UICreateScreenUIImage");
        }
        createScreenImage = (UIImage *(*)(void))sym;
    });
    UIImage *image = nil;
    if (createScreenImage) { @try { image = createScreenImage(); } @catch (__unused NSException *e) {} }
    if (!image || !image.CGImage) {
        UIView *snap = [UIScreen.mainScreen snapshotViewAfterScreenUpdates:NO];
        if (snap) {
            UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
            fmt.scale = UIScreen.mainScreen.scale;
            fmt.opaque = YES;
            image = [[[UIGraphicsImageRenderer alloc] initWithSize:UIScreen.mainScreen.bounds.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                [snap drawViewHierarchyInRect:snap.bounds afterScreenUpdates:YES];
            }];
        }
    }
    return image;
}

static UIWindowScene *STScrollActiveScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) return scene;
        if (!fallback) fallback = scene;
    }
    return fallback;
}

// ------------------------------------------------ 60fps 快速采集源
// CARenderServerSnapshot + IOSurface（与滚动长截图 CC 版同款）：
// UICreateScreenUIImage 全分辨率抓屏太重，撑不到 60fps；快速源直接把
// 渲染服务器画面写进 IOSurface，排除监控窗自己的 context。
typedef void *(*STIOSurfaceCreateFn)(CFDictionaryRef);
typedef int (*STIOSurfaceLockFn)(void *, uint32_t, void *);
typedef int (*STIOSurfaceUnlockFn)(void *, uint32_t, void *);
typedef void *(*STIOSurfaceGetBaseAddressFn)(void *);
typedef size_t (*STIOSurfaceGetBytesPerRowFn)(void *);
typedef int (*STCARenderServerSnapshotFn)(uint32_t, CFDictionaryRef);

static STIOSurfaceCreateFn gSTIOSurfaceCreate;
static STIOSurfaceLockFn gSTIOSurfaceLock;
static STIOSurfaceUnlockFn gSTIOSurfaceUnlock;
static STIOSurfaceGetBaseAddressFn gSTIOSurfaceBase;
static STIOSurfaceGetBytesPerRowFn gSTIOSurfaceRowBytes;
static STCARenderServerSnapshotFn gSTSnapshot;

static CFStringRef STDlsymCFString(void *handle, const char *name) {
    void *p = dlsym(handle ? handle : RTLD_DEFAULT, name);
    return p ? *(CFStringRef *)p : NULL;
}

@interface STFastScreenSource : NSObject
@property(nonatomic) int width;
@property(nonatomic) int height;
@property(nonatomic,strong) NSDictionary *options;
@property(nonatomic) uint64_t lastHash;
@property(nonatomic) BOOL hasHash;
@property(nonatomic) void *surface;
- (instancetype)initWithSize:(CGSize)points scale:(CGFloat)scale excludedContexts:(NSArray<NSNumber *> *)contexts;
- (BOOL)captureChangedWithHandler:(void (^)(const uint8_t *pixels, size_t bytesPerRow, int width, int height))handler;
@end

@implementation STFastScreenSource
- (instancetype)initWithSize:(CGSize)points scale:(CGFloat)scale excludedContexts:(NSArray<NSNumber *> *)contexts {
    self = [super init];
    if (!self) return nil;
    static dispatch_once_t onceToken;
    static void *qc = NULL;
    static void *io = NULL;
    dispatch_once(&onceToken, ^{
        qc = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY | RTLD_GLOBAL);
        io = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY | RTLD_GLOBAL);
        gSTSnapshot = (STCARenderServerSnapshotFn)dlsym(qc ? qc : RTLD_DEFAULT, "CARenderServerSnapshot");
        gSTIOSurfaceCreate = (STIOSurfaceCreateFn)dlsym(io ? io : RTLD_DEFAULT, "IOSurfaceCreate");
        gSTIOSurfaceLock = (STIOSurfaceLockFn)dlsym(io ? io : RTLD_DEFAULT, "IOSurfaceLock");
        gSTIOSurfaceUnlock = (STIOSurfaceUnlockFn)dlsym(io ? io : RTLD_DEFAULT, "IOSurfaceUnlock");
        gSTIOSurfaceBase = (STIOSurfaceGetBaseAddressFn)dlsym(io ? io : RTLD_DEFAULT, "IOSurfaceGetBaseAddress");
        gSTIOSurfaceRowBytes = (STIOSurfaceGetBytesPerRowFn)dlsym(io ? io : RTLD_DEFAULT, "IOSurfaceGetBytesPerRow");
    });
    if (!gSTSnapshot || !gSTIOSurfaceCreate || !gSTIOSurfaceLock || !gSTIOSurfaceUnlock || !gSTIOSurfaceBase || !gSTIOSurfaceRowBytes) return nil;
    int w = (int)llround(points.width * scale);
    int h = (int)llround(points.height * scale);
    if (w < 64 || h < 64) return nil;
    CFStringRef kWidth = STDlsymCFString(io, "kIOSurfaceWidth");
    CFStringRef kHeight = STDlsymCFString(io, "kIOSurfaceHeight");
    CFStringRef kBytesPerElement = STDlsymCFString(io, "kIOSurfaceBytesPerElement");
    CFStringRef kBytesPerRow = STDlsymCFString(io, "kIOSurfaceBytesPerRow");
    CFStringRef kAllocSize = STDlsymCFString(io, "kIOSurfaceAllocSize");
    CFStringRef kPixelFormat = STDlsymCFString(io, "kIOSurfacePixelFormat");
    if (!kWidth || !kHeight || !kBytesPerElement || !kBytesPerRow || !kAllocSize || !kPixelFormat) return nil;
    size_t rowBytes = (size_t)w * 4;
    rowBytes = (rowBytes + 63) & ~63ull;
    NSDictionary *props = @{
        (__bridge NSString *)kWidth: @(w),
        (__bridge NSString *)kHeight: @(h),
        (__bridge NSString *)kBytesPerElement: @(4),
        (__bridge NSString *)kBytesPerRow: @(rowBytes),
        (__bridge NSString *)kAllocSize: @(rowBytes * (size_t)h),
        (__bridge NSString *)kPixelFormat: @(0x42475241u),
    };
    void *surface = gSTIOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surface) return nil;
    CFStringRef kMode = STDlsymCFString(qc, "kCASnapshotMode");
    CFStringRef kModeExclude = STDlsymCFString(qc, "kCASnapshotModeExcludeContextList");
    CFStringRef kContextList = STDlsymCFString(qc, "kCASnapshotContextList");
    CFStringRef kContextId = STDlsymCFString(qc, "kCASnapshotContextId");
    CFStringRef kDisplayName = STDlsymCFString(qc, "kCASnapshotDisplayName");
    CFStringRef kDestination = STDlsymCFString(qc, "kCASnapshotDestination");
    CFStringRef kSizeWidth = STDlsymCFString(qc, "kCASnapshotSizeWidth");
    CFStringRef kSizeHeight = STDlsymCFString(qc, "kCASnapshotSizeHeight");
    if (!kMode || !kModeExclude || !kContextList || !kContextId || !kDisplayName || !kDestination || !kSizeWidth || !kSizeHeight) {
        CFRelease((CFTypeRef)surface);
        return nil;
    }
    NSMutableArray *list = [NSMutableArray array];
    for (NSNumber *number in contexts) {
        if (number.unsignedIntValue == 0) continue;
        [list addObject:@{ (__bridge NSString *)kContextId: number }];
    }
    self.options = @{
        (__bridge NSString *)kMode: (__bridge NSString *)kModeExclude,
        (__bridge NSString *)kContextList: list,
        (__bridge NSString *)kDisplayName: @"LCD",
        (__bridge NSString *)kDestination: (__bridge id)(CFTypeRef)surface,
        (__bridge NSString *)kSizeWidth: @(w),
        (__bridge NSString *)kSizeHeight: @(h),
    };
    if (!self.options) { CFRelease((CFTypeRef)surface); return nil; }
    self.surface = surface;
    self.width = w;
    self.height = h;
    return self;
}
- (void)dealloc {
    if (_surface) CFRelease((CFTypeRef)_surface);
}
- (BOOL)captureChangedWithHandler:(void (^)(const uint8_t *, size_t, int, int))handler {
    if (!self.surface || !self.options) return NO;
    if (!gSTSnapshot(0, (__bridge CFDictionaryRef)self.options)) return NO;
    if (gSTIOSurfaceLock(self.surface, 1, NULL) != 0) return NO;
    const uint8_t *base = (const uint8_t *)gSTIOSurfaceBase(self.surface);
    size_t rowBytes = gSTIOSurfaceRowBytes(self.surface);
    uint64_t hash = 1469598103934665603ULL;
    if (base) {
        for (size_t i = 0; i + 4 <= rowBytes * (size_t)self.height; i += 64) {
            hash ^= (uint64_t)(base[i] | ((uint64_t)base[i + 1] << 8) | ((uint64_t)base[i + 2] << 16));
            hash *= 1099511628211ULL;
        }
    }
    BOOL changed = !self.hasHash || hash != self.lastHash;
    if (changed && base) {
        self.lastHash = hash;
        self.hasHash = YES;
        handler(base, rowBytes, self.width, self.height);
    }
    gSTIOSurfaceUnlock(self.surface, 1, NULL);
    return changed;
}
@end

// BGRA 像素 → UIImage（拷贝一份，IOSurface 锁释放后仍可用）。
static UIImage *STImageFromBGRAPixels(const uint8_t *pixels, size_t bytesPerRow, int width, int height) {
    if (!pixels || width < 8 || height < 8) return nil;
    NSData *data = [NSData dataWithBytes:pixels length:bytesPerRow * (size_t)height];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    if (!provider) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGImageRef cg = CGImageCreate((size_t)width, (size_t)height, 8, 32, bytesPerRow, space,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little,
        provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    if (!cg) return nil;
    UIImage *image = [UIImage imageWithCGImage:cg scale:1 orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return image;
}

@interface STScrollCaptureController : UIViewController
@property(nonatomic, strong) UIView *monitorPanel;
@property(nonatomic, strong) UIImageView *previewView;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *sizeLabel;
@property(nonatomic, strong) UIButton *resumeButton;
@property(nonatomic, strong) UIButton *keepButton;
@property(nonatomic, strong) UIButton *deleteButton;
@property(nonatomic, strong) UIView *controlBar;
@property(nonatomic, strong) UIButton *pauseButton;
@property(nonatomic, strong) UIButton *finishButton;
@property(nonatomic, strong) UIButton *cancelButton;
@property(nonatomic, strong) UILabel *hintLabel;
@property(nonatomic, strong) STScrollStitcher *stitcher;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) CADisplayLink *displayLink;
@property(nonatomic, strong) STFastScreenSource *fastSource;
@property(nonatomic) CFTimeInterval lastCaptureTime;
@property(nonatomic) BOOL scrollActive;
@property(nonatomic) BOOL scrollPaused;
@property(nonatomic) BOOL scrollFinalized;
@property(nonatomic) BOOL scrollSaving;
@property(nonatomic) BOOL frameCapturing;
@property(nonatomic) CFTimeInterval lastProgressTime;
@property(nonatomic) NSUInteger totalHeight;
@property(nonatomic) CGPoint monitorCenter;
@property(nonatomic) BOOL monitorMoved;
- (void)beginSession;
- (void)endSession;
@end

// 只让监控窗与底部控制条接收触摸，其余区域全部穿透到下面的 App。
@interface STScrollCaptureWindow : UIWindow
@end
@implementation STScrollCaptureWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    if (!view) return nil;
    STScrollCaptureController *root = (STScrollCaptureController *)self.rootViewController;
    if (![root isKindOfClass:STScrollCaptureController.class]) return nil;
    if ([view isDescendantOfView:root.monitorPanel] || [view isDescendantOfView:root.controlBar]) return view;
    return nil;
}
@end

static STScrollCaptureWindow *gSTScrollWindow = nil;
static STScrollCaptureController *gSTScrollController = nil;

@implementation STScrollCaptureController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    self.monitorPanel = [[UIView alloc] initWithFrame:CGRectZero];
    self.monitorPanel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.86];
    self.monitorPanel.layer.cornerRadius = 14.0;
    self.monitorPanel.layer.borderWidth = 1.0;
    self.monitorPanel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    self.monitorPanel.layer.shadowColor = UIColor.blackColor.CGColor;
    self.monitorPanel.layer.shadowOpacity = 0.35;
    self.monitorPanel.layer.shadowRadius = 10.0;
    self.monitorPanel.layer.shadowOffset = CGSizeMake(0, 4);
    [self.view addSubview:self.monitorPanel];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(monitorPanned:)];
    [self.monitorPanel addGestureRecognizer:pan];

    self.titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.titleLabel.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold];
    self.titleLabel.textColor = UIColor.whiteColor;
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.adjustsFontSizeToFitWidth = YES;
    self.titleLabel.minimumScaleFactor = 0.7;
    [self.monitorPanel addSubview:self.titleLabel];

    self.previewView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.previewView.contentMode = UIViewContentModeScaleAspectFit;
    self.previewView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.65];
    self.previewView.layer.cornerRadius = 8.0;
    self.previewView.clipsToBounds = YES;
    [self.monitorPanel addSubview:self.previewView];

    self.sizeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightMedium];
    self.sizeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.75];
    self.sizeLabel.textAlignment = NSTextAlignmentCenter;
    [self.monitorPanel addSubview:self.sizeLabel];

    self.resumeButton = [self smallButtonWithTitle:@"继续" tintColor:UIColor.systemBlueColor];
    self.keepButton = [self smallButtonWithTitle:@"保留" tintColor:UIColor.systemGreenColor];
    self.deleteButton = [self smallButtonWithTitle:@"删除" tintColor:UIColor.systemRedColor];
    [self.monitorPanel addSubview:self.resumeButton];
    [self.monitorPanel addSubview:self.keepButton];
    [self.monitorPanel addSubview:self.deleteButton];

    self.controlBar = [[UIView alloc] initWithFrame:CGRectZero];
    self.controlBar.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.86];
    self.controlBar.layer.cornerRadius = 26.0;
    self.controlBar.layer.borderWidth = 0.5;
    self.controlBar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    self.controlBar.layer.shadowColor = UIColor.blackColor.CGColor;
    self.controlBar.layer.shadowOpacity = 0.28;
    self.controlBar.layer.shadowRadius = 10.0;
    self.controlBar.layer.shadowOffset = CGSizeMake(0, 4);
    [self.view addSubview:self.controlBar];

    self.pauseButton = [self barButtonWithSymbol:@"pause.fill" action:@selector(pauseTapped)];
    self.finishButton = [self barButtonWithSymbol:@"checkmark" action:@selector(finishTapped)];
    self.cancelButton = [self barButtonWithSymbol:@"xmark" action:@selector(cancelTapped)];
    [self.controlBar addSubview:self.pauseButton];
    [self.controlBar addSubview:self.finishButton];
    [self.controlBar addSubview:self.cancelButton];

    self.hintLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.hintLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    self.hintLabel.textColor = UIColor.whiteColor;
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    self.hintLabel.layer.shadowOpacity = 0.7;
    self.hintLabel.layer.shadowRadius = 4.0;
    self.hintLabel.layer.shadowOffset = CGSizeMake(0, 1);
    self.hintLabel.adjustsFontSizeToFitWidth = YES;
    self.hintLabel.minimumScaleFactor = 0.75;
    [self.view addSubview:self.hintLabel];
}

- (UIButton *)smallButtonWithTitle:(NSString *)title tintColor:(UIColor *)tint {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    [button setTitleColor:tint forState:UIControlStateNormal];
    button.tintColor = tint;
    button.backgroundColor = [tint colorWithAlphaComponent:0.16];
    button.layer.cornerRadius = 7.0;
    button.layer.borderWidth = 0.6;
    button.layer.borderColor = [tint colorWithAlphaComponent:0.45].CGColor;
    [button addTarget:self action:@selector(choiceTapped:) forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIButton *)barButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *image = [UIImage systemImageNamed:symbol withConfiguration:
                      [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold]];
    [button setImage:image forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    BOOL final = self.scrollFinalized;

    // 底部控制条 + 提示文字（完成时隐藏控制条）
    CGFloat barW = 172.0, barH = 52.0;
    CGFloat hintH = 18.0;
    CGFloat hintY = CGRectGetHeight(bounds) - safe.bottom - 10.0 - hintH;
    self.hintLabel.frame = CGRectMake(20.0, hintY, MAX(0.0, CGRectGetWidth(bounds) - 40.0), hintH);
    self.controlBar.hidden = final;
    self.controlBar.bounds = CGRectMake(0, 0, barW, barH);
    self.controlBar.center = CGPointMake(CGRectGetMidX(bounds), hintY - 8.0 - barH / 2.0);
    CGFloat btnSide = 46.0, btnY = (barH - btnSide) / 2.0;
    self.pauseButton.frame = CGRectMake(7.0, btnY, btnSide, btnSide);
    self.finishButton.frame = CGRectMake(63.0, btnY, btnSide, btnSide);
    self.cancelButton.frame = CGRectMake(119.0, btnY, btnSide, btnSide);

    // 监控窗
    CGFloat panelW = 104.0;
    CGFloat previewH = 150.0;
    CGFloat panelH = final ? 232.0 : 196.0;
    CGPoint center;
    CGFloat minX = panelW / 2.0 + 2.0, maxX = MAX(minX, CGRectGetWidth(bounds) - panelW / 2.0 - 2.0);
    CGFloat minY = safe.top + panelH / 2.0 + 2.0, maxY = MAX(minY, CGRectGetHeight(bounds) - safe.bottom - panelH / 2.0 - 2.0);
    if (self.monitorMoved) {
        center = self.monitorCenter;
    } else {
        center = CGPointMake(12.0 + panelW / 2.0, CGRectGetMinY(self.controlBar.frame) - 10.0 - panelH / 2.0);
    }
    center.x = MAX(minX, MIN(maxX, center.x));
    center.y = MAX(minY, MIN(maxY, center.y));
    self.monitorCenter = center;
    self.monitorPanel.bounds = CGRectMake(0, 0, panelW, panelH);
    self.monitorPanel.center = center;

    self.titleLabel.frame = CGRectMake(6.0, 6.0, panelW - 12.0, 14.0);
    self.previewView.frame = CGRectMake(10.0, 24.0, panelW - 20.0, previewH);
    self.sizeLabel.frame = CGRectMake(6.0, 24.0 + previewH + 3.0, panelW - 12.0, 12.0);
    if (final) {
        CGFloat by = 24.0 + previewH + 3.0 + 12.0 + 5.0;
        CGFloat gap = 3.0;
        CGFloat bw = (panelW - 12.0 - gap * 2.0) / 3.0;
        self.resumeButton.frame = CGRectMake(6.0, by, bw, 26.0);
        self.keepButton.frame = CGRectMake(6.0 + bw + gap, by, bw, 26.0);
        self.deleteButton.frame = CGRectMake(6.0 + (bw + gap) * 2.0, by, bw, 26.0);
    }
}

- (void)refreshUI {
    if (!self.isViewLoaded) return;
    BOOL final = self.scrollFinalized;
    BOOL ready = self.stitcher.ready;
    BOOL saving = self.scrollSaving;
    self.resumeButton.hidden = !final;
    self.keepButton.hidden = !final;
    self.deleteButton.hidden = !final;
    self.resumeButton.enabled = final && !saving;
    self.keepButton.enabled = final && !saving;
    self.deleteButton.enabled = final && !saving;
    if (self.scrollPaused) {
        [self.pauseButton setImage:[UIImage systemImageNamed:@"play.fill" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    } else {
        [self.pauseButton setImage:[UIImage systemImageNamed:@"pause.fill" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    }
    self.finishButton.enabled = ready && !saving;
    self.finishButton.alpha = self.finishButton.enabled ? 1.0 : 0.35;
    if (saving) self.titleLabel.text = @"长截图 · 保存中";
    else if (final) self.titleLabel.text = @"长截图 · 已完成";
    else if (self.scrollPaused) self.titleLabel.text = @"长截图 · 已暂停";
    else if (ready) self.titleLabel.text = @"长截图 · 滚动中";
    else self.titleLabel.text = @"长截图 · 等待滚动";
    self.sizeLabel.text = [NSString stringWithFormat:@"已截 %lu px", (unsigned long)self.totalHeight];
    if (saving) self.hintLabel.text = @"正在生成并保存…";
    else if (final) self.hintLabel.text = @"点击监控窗选择 继续 / 保留 / 删除";
    else if (self.scrollPaused) self.hintLabel.text = @"已暂停 · 点 ▶ 继续 · 点 ✓ 完成";
    else if (ready) self.hintLabel.text = @"滑动页面截取长图 · 停止 2 秒自动完成";
    else self.hintLabel.text = @"向上滑动页面开始截取";
    [self.view setNeedsLayout];
}

- (void)beginSession {
    self.stitcher = [STScrollStitcher new];
    self.totalHeight = 0;
    self.lastProgressTime = 0;
    self.scrollActive = YES;
    self.scrollPaused = NO;
    self.scrollFinalized = NO;
    self.scrollSaving = NO;
    self.frameCapturing = NO;
    self.monitorMoved = NO;
    [self refreshUI];
    STDiagLog(@"scroll: begin");
    self.fastSource = nil;
    {
        NSMutableArray<NSNumber *> *contexts = [NSMutableArray array];
        @try {
            id context = [gSTScrollWindow.layer valueForKey:@"context"];
            NSNumber *contextId = [context valueForKey:@"contextId"];
            if ([contextId isKindOfClass:NSNumber.class] && contextId.unsignedIntValue) [contexts addObject:contextId];
        } @catch (__unused NSException *e) {}
        CGSize size = UIScreen.mainScreen.bounds.size;
        CGFloat scale = UIScreen.mainScreen.scale;
        __weak typeof(self) weakSelf2 = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            STFastScreenSource *source = [[STFastScreenSource alloc] initWithSize:size scale:scale excludedContexts:contexts];
            dispatch_async(dispatch_get_main_queue(), ^{
                STScrollCaptureController *strong = weakSelf2;
                if (!strong || !strong.scrollActive) return;
                strong.fastSource = source;
                STDiagLog(source ? @"scroll: 60fps fast source ready" : @"scroll: fast source unavailable, fallback capture");
            });
        });
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        STScrollCaptureController *strong = weakSelf;
        if (!strong || !strong.scrollActive) return;
        [strong startTimer];
    });
}

- (void)startTimer {
    if (self.displayLink) return;
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(captureTick)];
    if (@available(iOS 15.0, *)) {
        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(30.0, 60.0, 60.0);
    } else {
        self.displayLink.preferredFramesPerSecond = 60;
    }
    [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopTimer {
    [self.displayLink invalidate];
    self.displayLink = nil;
    [self.timer invalidate];
    self.timer = nil;
}

- (void)captureTick {
    if (!self.scrollActive || self.scrollPaused || self.scrollFinalized || self.scrollSaving || self.frameCapturing) return;
    if (self.stitcher.ready && self.lastProgressTime > 0 &&
        CACurrentMediaTime() - self.lastProgressTime >= kSTScrollAutoFinishIdle) {
        [self finalizeSession];
        return;
    }
    CFTimeInterval nowTick = CACurrentMediaTime();
    NSTimeInterval interval = self.fastSource ? kSTScrollTickInterval : kSTScrollFallbackInterval;
    if (nowTick - self.lastCaptureTime < interval) return;
    self.lastCaptureTime = nowTick;
    self.frameCapturing = YES;
    __weak typeof(self) weakSelf = self;
    STScrollStitcher *stitcher = self.stitcher;
    STFastScreenSource *source = self.fastSource;
    dispatch_async(STScrollStitchQueue(), ^{
        @autoreleasepool {
            __block UIImage *frame = nil;
            if (source) {
                [source captureChangedWithHandler:^(const uint8_t *pixels, size_t bytesPerRow, int w, int h) {
                    frame = STImageFromBGRAPixels(pixels, bytesPerRow, w, h);
                }];
                if (!frame) {
                    // 画面没变化：不拼帧，只复位门闩。
                    dispatch_async(dispatch_get_main_queue(), ^{
                        STScrollCaptureController *strong = weakSelf;
                        if (strong) strong.frameCapturing = NO;
                    });
                    return;
                }
            } else {
                __block UIImage *fallback = nil;
                dispatch_sync(dispatch_get_main_queue(), ^{ fallback = STScrollScreenImage(); });
                frame = fallback;
                if (!frame || !frame.CGImage) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        STScrollCaptureController *strong = weakSelf;
                        if (strong) strong.frameCapturing = NO;
                    });
                    return;
                }
            }
            BOOL appended = [stitcher appendFrame:frame];
            BOOL ready = stitcher.ready;
            NSUInteger height = stitcher.pixelHeight;
            BOOL limit = stitcher.reachedLimit;
            UIImage *preview = [stitcher previewImageFittingSize:CGSizeMake(kSTScrollPreviewMaxPixelW, kSTScrollPreviewMaxPixelH)];
            dispatch_async(dispatch_get_main_queue(), ^{
                STScrollCaptureController *strong = weakSelf;
                if (!strong) return;
                strong.frameCapturing = NO;
                if (!strong.scrollActive || strong.scrollFinalized) return;
                if (preview) strong.previewView.image = preview;
                if (ready) {
                    strong.totalHeight = height;
                    if (appended) strong.lastProgressTime = CACurrentMediaTime();
                    STDiagLog([NSString stringWithFormat:@"scroll: frame appended=%d height=%lu", appended, (unsigned long)height]);
                }
                [strong refreshUI];
                if (limit) [strong finalizeSession];
            });
        }
    });
}

- (void)pauseTapped {
    if (!self.scrollActive || self.scrollFinalized || self.scrollSaving) return;
    self.scrollPaused = !self.scrollPaused;
    if (!self.scrollPaused) self.lastProgressTime = CACurrentMediaTime();
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    [self refreshUI];
}

- (void)finishTapped {
    if (!self.scrollActive || self.scrollFinalized || self.scrollSaving) return;
    if (!self.stitcher.ready) return;
    [self finalizeSession];
}

- (void)finalizeSession {
    if (!self.scrollActive || self.scrollFinalized) return;
    if (!self.stitcher.ready) return;
    self.scrollFinalized = YES;
    self.scrollPaused = NO;
    [self stopTimer];
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    STDiagLog([NSString stringWithFormat:@"scroll: finalize height=%lu", (unsigned long)self.stitcher.pixelHeight]);
    [self refreshUI];
}

- (void)choiceTapped:(UIButton *)sender {
    if (sender == self.resumeButton) {
        if (!self.scrollFinalized || self.scrollSaving) return;
        self.scrollFinalized = NO;
        self.lastProgressTime = CACurrentMediaTime();
        [self startTimer];
        [self refreshUI];
        return;
    }
    if (sender == self.keepButton) { [self keepTapped]; return; }
    if (sender == self.deleteButton) { [self endSession]; return; }
}

- (void)keepTapped {
    if (!self.scrollFinalized || self.scrollSaving) return;
    self.scrollSaving = YES;
    [self refreshUI];
    __weak typeof(self) weakSelf = self;
    STScrollStitcher *stitcher = self.stitcher;
    dispatch_async(STScrollStitchQueue(), ^{
        @autoreleasepool {
            UIImage *finalImage = [stitcher renderedImage];
            if (finalImage.CGImage && STWatermarkShotEnabled() && STWatermarkLongEnabled() && STWatermarkReady()) {
                UIImage *wm = STWatermarkLoadImage();
                if (wm) {
                    UIImage *marked = STWatermarkApplyToImage(finalImage, wm);
                    if (marked) finalImage = marked;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                STScrollCaptureController *strong = weakSelf;
                if (!strong) return;
                if (!finalImage || !finalImage.CGImage) {
                    strong.scrollSaving = NO;
                    STDiagLog(@"scroll: render failed");
                    [strong refreshUI];
                    STShowOverlayToast(@"长截图生成失败，请重试", NO);
                    return;
                }
                STSaveImageToAlbum(finalImage, @"cjt", ^(BOOL success, NSError *error) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        STScrollCaptureController *done = weakSelf;
                        if (!done) return;
                        if (success) {
                            STDiagLog(@"scroll: saved");
                            [done endSession];
                            STShowOverlayToast(@"长截图已另存到照片", YES);
                        } else {
                            done.scrollSaving = NO;
                            STDiagLog(@"scroll: save failed");
                            [done refreshUI];
                            STShowOverlayToast(@"保存失败，请重试", NO);
                        }
                    });
                });
            });
        }
    });
}

- (void)cancelTapped {
    if (self.scrollSaving) return;
    [self endSession];
}

- (void)monitorPanned:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self.view];
    [pan setTranslation:CGPointZero inView:self.view];
    self.monitorMoved = YES;
    self.monitorCenter = CGPointMake(self.monitorPanel.center.x + t.x, self.monitorPanel.center.y + t.y);
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)endSession {
    BOOL wasActive = self.scrollActive;
    self.scrollActive = NO;
    self.scrollPaused = NO;
    self.scrollFinalized = NO;
    self.scrollSaving = NO;
    [self stopTimer];
    self.stitcher = nil;
    self.previewView.image = nil;
    if (wasActive) STDiagLog(@"scroll: end");
    STScrollCaptureWindow *window = gSTScrollWindow;
    gSTScrollWindow = nil;
    gSTScrollController = nil;
    if (window) {
        window.hidden = YES;
        window.rootViewController = nil;
    }
}
@end

void STScrollCaptureStart(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ STScrollCaptureStart(); });
        return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (!STMasterEnabled()) return;
    if (gSTScrollWindow) return;   // 已在滚动长截图会话中
    UIWindowScene *scene = STScrollActiveScene();
    STScrollCaptureController *controller = [STScrollCaptureController new];
    [controller loadViewIfNeeded];
    STScrollCaptureWindow *window = scene ? [[STScrollCaptureWindow alloc] initWithWindowScene:scene]
                                          : [[STScrollCaptureWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    window.backgroundColor = UIColor.clearColor;
    window.windowLevel = UIWindowLevelAlert + 11000;
    window.rootViewController = controller;
    gSTScrollWindow = window;
    gSTScrollController = controller;
    window.hidden = NO;
    STExcludeFromSnapshotRecursive(window);
    [controller beginSession];
}
