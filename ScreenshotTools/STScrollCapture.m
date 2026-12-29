#import "STScrollCapture.h"
#import "STShared.h"
#import "STLongScrollStitcher.h"
#import "STWatermark.h"
#import "STAlbumSaver.h"
#import "STFreezeSelect.h"
#import "STFrame.h"
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <string.h>

// 滚动长截图（仅 SpringBoard 进程）
// 控制中心「长截图」模块 → Darwin 通知 ST_SCROLL_START → STScrollCaptureStart()
// 逻辑对齐滚动长截图 1.1.5：60fps 快速采集源直通像素进拼接器
// （STLongScrollStitcher v2：降采样匹配+速度预测+全分辨率精修+硬拼、
// 上下快滑、写入带 25%–75%、预览 570×1140 抽样、首帧可成图），
// DisplayLink 上限 120Hz（监控窗预览刷新，低刷设备自动降），采集仍由
// 1/60 时间门闩锁 60fps 不随预览升帧；系统 UI（控制中心/通知中心/
// 锁屏等）遮挡时跳帧
// 不拼入；监控窗复制/保存/贴图/删除从开始常驻，录制中点复制/保存/贴图
// = 排空待处理帧后成图并立即执行（finishWhenDrained 式）；guide 引导
// 文案随状态动态更新（开始滚动/拼接中高度/画面稳定提示可能到底）；
// 保存走相册 cjt-n.png（按需水印），失败留在完成态可重试；贴图为带
// 「长」角标的悬浮预览；删除随时丢弃退出。

static const NSTimeInterval kSTScrollTickInterval = 1.0 / 60.0;   // 采集锁 60fps，不随预览升帧
static const NSTimeInterval kSTScrollFallbackInterval = 0.12;    // 快速源未就绪时的截图兜底
static const CGFloat kSTScrollPreviewMaxPixelW = 570.0;  // 对齐 1.1.5 预览抽样
static const CGFloat kSTScrollPreviewMaxPixelH = 1140.0;
// 预览刷新节流 1/120（120Hz 屏跟刷新走，低刷设备由 DisplayLink
// 上限自动降）；高度较上次预览增长 >=240px 时不等节流立即补一张。
// 预览内容只在 60fps 采集拼入新帧后变化，实际新图上限随采集，
// 120Hz 只是刷新/呈现节拍，不提高采集帧率。
static const NSTimeInterval kSTScrollPreviewInterval = 1.0 / 120.0;
static const NSUInteger kSTScrollPreviewHeightDelta = 240;
// 成图（含排空）/保存单阶段超时：超时回完成态可重试，删除键始终可用。
static const NSTimeInterval kSTScrollOperationTimeout = 15.0;
// refreshUI 高度分桶：高度每跨 256px 才全量刷新，精确高度由 sizeLabel 直更。
static const NSUInteger kSTScrollRefreshHeightBucket = 256;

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
        // 兜底抓图已移后台（拼接队列）执行：UICreateScreenUIImage 走渲染
        // 服务器不碰视图层级；snapshotView 兜底必须主线程，后台直接放弃
        // 本帧，避免后台操作 UIKit 层级崩溃/卡顿主线程。
        if (![NSThread isMainThread]) return nil;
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
    if (base && self.width > 0 && self.height > 0) {
        // 密采中部：旧版全屏每 64 字节抽 1 像素，小幅变化（打字/小字
        // 刷新/局部动画）易落在采样间隙误判稳定。中部 35%-65% 高度
        // 按 3px x 2 行密采，其余 12px x 4 行；约 23 万采样/帧，
        // 拼接队列内远低于一帧预算，不拖 60fps。
        int midTop = self.height * 35 / 100;
        int midBottom = self.height * 65 / 100;
        for (int y = 0; y < self.height; y++) {
            BOOL dense = y >= midTop && y < midBottom;
            if (dense ? ((y - midTop) % 2 != 0) : (y % 4 != 0)) continue;
            const uint8_t *row = base + (size_t)y * rowBytes;
            int stepX = dense ? 3 : 12;
            hash ^= (uint64_t)(uint32_t)y;
            hash *= 1099511628211ULL;
            for (int x = 0; x < self.width; x += stepX) {
                uint32_t pixel = 0;
                memcpy(&pixel, row + (size_t)x * 4, sizeof(pixel));
                hash ^= (uint64_t)pixel;
                hash *= 1099511628211ULL;
            }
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

@interface STScrollCaptureController : UIViewController
@property(nonatomic, strong) UIView *monitorPanel;
@property(nonatomic, strong) UIImageView *previewView;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *sizeLabel;

@property(nonatomic, strong) UIButton *keepButton;
@property(nonatomic, strong) UIButton *pinButton;
@property(nonatomic, strong) UIButton *deleteButton;
@property(nonatomic, strong) UIView *controlBar;
@property(nonatomic, strong) UIButton *pauseButton;
@property(nonatomic, strong) UIButton *finishButton;
@property(nonatomic, strong) UIButton *cancelButton;
@property(nonatomic, strong) UILabel *hintLabel;
@property(nonatomic, strong) STLongScrollStitcher *stitcher;
@property(nonatomic, strong) UIImage *pendingImage;
@property(nonatomic, strong) UIButton *duplicateButton;
@property(nonatomic, strong) UIButton *frameButton;
// 监控窗套壳预览素材缓存（拼接队列首张预览时加载一次）：
// 已选素材才套壳预览，未选/素材不可用保持裸长图。
@property(nonatomic, strong) UIImage *previewOverlay;
@property(nonatomic) STQuad previewQuad;
@property(nonatomic) BOOL previewOverlayLoaded;
@property(nonatomic) BOOL previewOverlayOK;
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
// guide/稳定判定：首帧高度、是否已真正拼接变高、画面连续无变化起始时刻
@property(nonatomic) NSUInteger firstHeight;
@property(nonatomic) BOOL hasStitched;
@property(nonatomic) CFTimeInterval stableSinceTime;
@property(nonatomic) BOOL systemUIObscured;
// finishWhenDrained：已派发未完成的帧数、排空中待执行的完成动作
// （0 仅完成 1 复制 2 保存 3 贴图）、会话代次（作废旧会话回调）
@property(nonatomic) NSUInteger pendingFrameCount;
@property(nonatomic) BOOL finishPending;
@property(nonatomic) NSInteger finishAction;
@property(nonatomic) NSUInteger sessionGeneration;
@property(nonatomic) CGPoint monitorCenter;
@property(nonatomic) BOOL monitorMoved;
// 预览节流（主线程）：已派发帧数、上次预览对应高度与时刻
@property(nonatomic) NSUInteger dispatchedFrameCount;
@property(nonatomic) NSUInteger lastPreviewHeight;
@property(nonatomic) CFTimeInterval lastPreviewTime;
// refreshUI 状态签名：签名不变跳过全量刷新（图标/文案/布局）
@property(nonatomic) NSUInteger refreshSignature;
@property(nonatomic) BOOL refreshSignatureValid;
// 成图/保存操作代次：超时与迟到回调靠它区分新旧尝试
@property(nonatomic) NSUInteger savingToken;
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
    // 监控窗容器透明：套壳预览壳外透明、不填黑背景（用户定版），
    // 只留标题/预览/按键本身浮在画面上。
    self.monitorPanel.backgroundColor = UIColor.clearColor;
    self.monitorPanel.layer.cornerRadius = 14.0;
    self.monitorPanel.layer.borderWidth = 0.0;
    self.monitorPanel.layer.shadowOpacity = 0.0;
    [self.view addSubview:self.monitorPanel];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(monitorPanned:)];
    [self.monitorPanel addGestureRecognizer:pan];

    self.titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.titleLabel.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold];
    self.titleLabel.textColor = UIColor.whiteColor;
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    self.titleLabel.layer.shadowOpacity = 0.7;
    self.titleLabel.layer.shadowRadius = 3.0;
    self.titleLabel.layer.shadowOffset = CGSizeMake(0, 1);
    self.titleLabel.adjustsFontSizeToFitWidth = YES;
    self.titleLabel.minimumScaleFactor = 0.7;
    [self.monitorPanel addSubview:self.titleLabel];

    self.previewView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.previewView.contentMode = UIViewContentModeScaleAspectFit;
    self.previewView.backgroundColor = UIColor.clearColor; // 壳外透明不填黑
    self.previewView.layer.cornerRadius = 8.0;
    self.previewView.clipsToBounds = YES;
    [self.monitorPanel addSubview:self.previewView];

    self.sizeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightMedium];
    self.sizeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.75];
    self.sizeLabel.textAlignment = NSTextAlignmentCenter;
    self.sizeLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    self.sizeLabel.layer.shadowOpacity = 0.7;
    self.sizeLabel.layer.shadowRadius = 3.0;
    self.sizeLabel.layer.shadowOffset = CGSizeMake(0, 1);
    [self.monitorPanel addSubview:self.sizeLabel];

    self.duplicateButton = [self smallButtonWithTitle:@"复制" tintColor:UIColor.systemBlueColor];
    self.keepButton = [self smallButtonWithTitle:@"保存" tintColor:UIColor.systemGreenColor];
    self.pinButton = [self smallButtonWithTitle:@"贴图" tintColor:UIColor.systemPurpleColor];
    self.frameButton = [self smallButtonWithTitle:@"套壳" tintColor:UIColor.systemIndigoColor];
    self.deleteButton = [self smallButtonWithTitle:@"删除" tintColor:UIColor.systemRedColor];
    [self.monitorPanel addSubview:self.duplicateButton];
    [self.monitorPanel addSubview:self.keepButton];
    [self.monitorPanel addSubview:self.pinButton];
    [self.monitorPanel addSubview:self.frameButton];
    [self.monitorPanel addSubview:self.deleteButton];

    self.controlBar = [[UIView alloc] initWithFrame:CGRectZero];
    // 系统原生次级背景（无毛玻璃模糊），深浅模式自动切换。
    self.controlBar.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.controlBar.layer.cornerRadius = 26.0;
    self.controlBar.layer.borderWidth = 0.5;
    self.controlBar.layer.borderColor = UIColor.separatorColor.CGColor;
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

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    // layer.borderColor 是 CGColor 快照，深浅切换时手动刷新语义色。
    self.controlBar.layer.borderColor = UIColor.separatorColor.CGColor;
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
    button.tintColor = UIColor.labelColor;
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
    CGFloat panelW = 160.0;
    CGFloat previewH = 240.0;
    CGFloat panelH = 24.0 + previewH + 3.0 + 12.0 + 5.0 + 30.0 + 8.0;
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
    {
        CGFloat by = 24.0 + previewH + 3.0 + 12.0 + 5.0;
        CGFloat gap = 4.0;
        CGFloat bw = (panelW - 12.0 - gap * 4.0) / 5.0;
        self.duplicateButton.frame = CGRectMake(6.0, by, bw, 30.0);
        self.keepButton.frame = CGRectMake(6.0 + bw + gap, by, bw, 30.0);
        self.pinButton.frame = CGRectMake(6.0 + (bw + gap) * 2.0, by, bw, 30.0);
        self.frameButton.frame = CGRectMake(6.0 + (bw + gap) * 3.0, by, bw, 30.0);
        self.deleteButton.frame = CGRectMake(6.0 + (bw + gap) * 4.0, by, bw, 30.0);
    }
}

// guide 文案只在变化时写入（tick 每帧 refresh，避免无谓重排）。
- (void)setHintText:(NSString *)text {
    if (![self.hintLabel.text isEqualToString:text])
        self.hintLabel.text = text;
}

- (void)refreshUI {
    if (!self.isViewLoaded) return;
    BOOL final = self.scrollFinalized;
    BOOL ready = self.stitcher.ready;
    BOOL saving = self.scrollSaving;
    // guide 引导文案动态更新（Clippa guide 式）：
    // 开始滚动 -> 拼接中显示高度 -> 画面稳定提示可能到底可点完成。
    // 先算文案分桶，refreshUI 只在状态签名变化时全量更新，不再逐帧
    // 重建暂停图标/重写文案/setNeedsLayout 拖住下一帧采集派发。
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval stableFor = self.stableSinceTime > 0
        ? now - self.stableSinceTime : 0;
    BOOL progressing = self.lastProgressTime > 0 &&
                       now - self.lastProgressTime < 1.5;
    NSInteger hintBucket;
    if (self.finishPending) hintBucket = 0;
    else if (saving) hintBucket = 1;
    else if (final) hintBucket = 2;
    else if (self.scrollPaused) hintBucket = 3;
    else if (self.systemUIObscured) hintBucket = 4;
    else if (!ready) hintBucket = 5;
    else if (self.hasStitched && stableFor >= 2.5) hintBucket = 6;
    else if (self.hasStitched && stableFor >= 1.2) hintBucket = 7;
    else if (progressing && self.hasStitched) hintBucket = 8;
    else if (!self.hasStitched && stableFor >= 2.5) hintBucket = 9;
    else if (!self.hasStitched) hintBucket = 10;
    else hintBucket = 11;
    // 签名覆盖全部 UI 输入：状态位 + 文案分桶 + 高度分桶（精确高度
    // 由 captureTick 直更 sizeLabel，拼接中高度文案随分桶更新）。
    NSUInteger fields[] = {
        final ? 1 : 0, ready ? 1 : 0, saving ? 1 : 0,
        self.scrollPaused ? 1 : 0, self.systemUIObscured ? 1 : 0,
        self.finishPending ? 1 : 0, self.hasStitched ? 1 : 0,
        (NSUInteger)hintBucket,
        self.totalHeight / kSTScrollRefreshHeightBucket,
    };
    NSUInteger signature = 1469598103u;
    for (NSUInteger i = 0; i < sizeof(fields) / sizeof(fields[0]); i++) {
        signature ^= fields[i] + 0x9e3779b9u + (signature << 6) + (signature >> 2);
    }
    if (self.refreshSignatureValid && signature == self.refreshSignature)
        return;
    self.refreshSignature = signature;
    self.refreshSignatureValid = YES;
    // 复制/保存/贴图/删除常驻：有首帧后复制/保存/贴图可用，
    // 删除始终可用（成图/保存卡住时删除即取消，不被 saving 锁死）。
    self.duplicateButton.hidden = NO;
    self.keepButton.hidden = NO;
    self.pinButton.hidden = NO;
    self.frameButton.hidden = NO;
    self.deleteButton.hidden = NO;
    // 排空待处理帧期间复制/保存/贴图仍可改点（只换待执行动作）。
    BOOL actionable = ready && (!saving || self.finishPending);
    self.duplicateButton.enabled = actionable;
    self.keepButton.enabled = actionable;
    self.pinButton.enabled = actionable;
    self.frameButton.enabled = actionable;
    self.deleteButton.enabled = YES;
    self.duplicateButton.alpha = self.duplicateButton.enabled ? 1.0 : 0.4;
    self.keepButton.alpha = self.keepButton.enabled ? 1.0 : 0.4;
    self.pinButton.alpha = self.pinButton.enabled ? 1.0 : 0.4;
    self.frameButton.alpha = self.frameButton.enabled ? 1.0 : 0.4;
    self.deleteButton.alpha = 1.0;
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
    else if (ready) self.titleLabel.text = @"长截图 · 录制中";
    else self.titleLabel.text = @"长截图 · 等待滚动";
    self.sizeLabel.text = [NSString stringWithFormat:@"已截 %lu px", (unsigned long)self.totalHeight];
    switch (hintBucket) {
        case 0: [self setHintText:@"正在排空待处理帧并生成长图…"]; break;
        case 1: [self setHintText:@"正在生成长图…"]; break;
        case 2: [self setHintText:@"点击监控窗选择 复制 / 保存 / 贴图 / 套壳 / 删除"]; break;
        case 3: [self setHintText:@"已暂停 · 点 ▶ 继续 · 点复制/保存/贴图完成"]; break;
        case 4: [self setHintText:@"系统界面遮挡中 · 已暂停拼接，关闭后继续滑动"]; break;
        case 5: [self setHintText:@"开始滚动 · 向上滑动页面截取长图"]; break;
        case 6: [self setHintText:@"画面长时间不变，可能已到底部 · 点 ✓ 完成"]; break;
        case 7: [self setHintText:@"画面已稳定 · 若已到底点 ✓ 完成，否则继续滑动"]; break;
        case 8: [self setHintText:[NSString stringWithFormat:
            @"拼接中 · 已截 %lu px · 继续滑动",
            (unsigned long)self.totalHeight]]; break;
        case 9: [self setHintText:@"画面未变化 · 向上滑动开始拼接"]; break;
        case 10: [self setHintText:@"已就绪 · 向上滑动开始拼接"]; break;
        default: [self setHintText:@"继续滑动截取长图 · 点 ✓ 或复制/保存/贴图完成"]; break;
    }
    // 布局只与完成态（控制条显隐）有关，尺寸变化由系统触发布局。
    if (self.controlBar.hidden != final) [self.view setNeedsLayout];
}

// 成图（含排空）/保存超时看门狗：15 秒未完成回完成态（scrollFinalized
// 保持、scrollSaving 清除），可重试复制/保存/贴图，删除始终可用。
// 不作废 token：迟到完成若未被新尝试/删除取代，仍按原动作收尾。
- (void)scheduleSavingTimeoutWithToken:(NSUInteger)token
                            generation:(NSUInteger)generation
                                isSave:(BOOL)isSave {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(kSTScrollOperationTimeout * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        STScrollCaptureController *strong = weakSelf;
        if (!strong || generation != strong.sessionGeneration ||
            token != strong.savingToken || !strong.scrollSaving) return;
        strong.scrollSaving = NO;
        strong.finishPending = NO;
        STDiagLog(isSave ? @"scroll: save timeout"
                         : @"scroll: render timeout");
        [strong refreshUI];
        STShowOverlayToast(isSave ? @"保存超时，可重试或删除"
                                  : @"长图生成超时，可重试或删除", NO);
    });
}

- (void)beginSession {
    self.stitcher = [STLongScrollStitcher new];
    self.pendingImage = nil;
    self.totalHeight = 0;
    self.firstHeight = 0;
    self.hasStitched = NO;
    self.stableSinceTime = 0;
    self.systemUIObscured = NO;
    self.pendingFrameCount = 0;
    self.finishPending = NO;
    self.finishAction = 0;
    self.sessionGeneration++;
    self.lastProgressTime = 0;
    self.scrollActive = YES;
    self.scrollPaused = NO;
    self.scrollFinalized = NO;
    self.scrollSaving = NO;
    self.frameCapturing = NO;
    self.monitorMoved = NO;
    self.dispatchedFrameCount = 0;
    self.lastPreviewHeight = 0;
    self.lastPreviewTime = 0;
    self.refreshSignatureValid = NO;
    self.previewOverlay = nil;
    self.previewOverlayLoaded = NO;
    self.previewOverlayOK = NO;
    self.savingToken++; // 作废上一会话超时看门狗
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
    [self startTimer]; // 立即启动，控制中心可见时 tick 跳帧，不丢开头
}

- (void)startTimer {
    if (self.displayLink) return;
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(captureTick)];
    // 预览刷新上限 120Hz（120Hz 屏跟满，低刷设备按 maximumFramesPerSecond
    // 自动降）；下限仍 60 保采集节拍不被系统负载拖到 30。采集本身由
    // captureTick 的 1/60 时间门闩锁 60fps，120Hz tick 一半直接早退，
    // 不提高采集/拼接帧率。preferredFrameRateRange 为 iOS 15+ API，
    // respondsToSelector 守卫。
    NSInteger maxFPS = UIScreen.mainScreen.maximumFramesPerSecond;
    if ([self.displayLink respondsToSelector:
            @selector(setPreferredFrameRateRange:)]) {
        float floorFPS = maxFPS >= 60 ? 60.0f : (float)MAX(1, maxFPS);
        float ceilingFPS = (float)MIN(120, MAX(1, maxFPS));
        if (ceilingFPS < floorFPS) ceilingFPS = floorFPS;
        self.displayLink.preferredFrameRateRange =
            CAFrameRateRangeMake(floorFPS, ceilingFPS, ceilingFPS);
    } else {
        self.displayLink.preferredFramesPerSecond =
            MIN(120, (NSInteger)MAX(1, maxFPS));
    }
    [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopTimer {
    [self.displayLink invalidate];
    self.displayLink = nil;
    [self.timer invalidate];
    self.timer = nil;
}

// 系统 UI 遮挡跳帧（systemUIObscured 式，原已有控制中心判定，现扩到
// 通知中心/锁屏 CoverSheet/Siri/多任务/来电横幅等系统窗口）：遮挡期间
// 不采集不拼接，guide 提示暂停，关闭后自动继续、稳定计时重新起算。
static BOOL STScrollSystemUIObscured(void) {
    static NSArray<NSString *> *markers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 键盘（UIRemoteKeyboardWindow 等）/系统截图预览（root VC 类名
        // 含 Screenshot，同 Overlay 判定）/弹窗（系统 Alert、ActionSheet、
        // Popover、ContextMenu、分享面板）一并遮挡跳帧，不拼入长图。
        // 不加 SystemAperture/StatusBar 等常驻窗口，避免永久误判遮挡。
        markers = @[@"ControlCenter", @"CCUI", @"NotificationCenter",
                    @"CoverSheet", @"Siri", @"AppSwitcher",
                    @"IncomingCall", @"NotificationBanner",
                    @"Keyboard", @"Screenshot", @"ScreenShot",
                    @"Alert", @"ActionSheet", @"Popover",
                    @"ContextMenu", @"ActivityView"];
    });
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        if (w == gSTScrollWindow) continue;
        NSString *windowClass = NSStringFromClass([w class]);
        NSString *controllerClass = w.rootViewController
            ? NSStringFromClass([w.rootViewController class]) : @"";
        for (NSString *marker in markers) {
            if ([windowClass containsString:marker] ||
                [controllerClass containsString:marker])
                return YES;
        }
    }
    return NO;
}

- (void)captureTick {
    if (!self.scrollActive || self.scrollPaused || self.scrollFinalized ||
        self.scrollSaving || self.frameCapturing) return;
    CFTimeInterval nowTick = CACurrentMediaTime();
    NSTimeInterval interval = self.fastSource ? kSTScrollTickInterval
                                              : kSTScrollFallbackInterval;
    if (nowTick - self.lastCaptureTime < interval) return;
    BOOL obscured = STScrollSystemUIObscured();
    if (obscured != self.systemUIObscured) {
        self.systemUIObscured = obscured;
        // 遮挡解除后稳定计时重新起算，不因遮挡时长误报「可能到底」。
        if (!obscured) self.stableSinceTime = nowTick;
        [self refreshUI];
    }
    if (obscured) return; // 系统 UI 遮挡跳帧，不把控制中心等拼进去
    self.lastCaptureTime = nowTick;
    // 单帧在途门闩保留：IOSurface 单面复用 + 拼接顺序要求串行；
    // 靠预览节流/refreshUI 签名门把每帧耗时压回 60fps 预算内。
    self.frameCapturing = YES;
    self.pendingFrameCount++;
    self.dispatchedFrameCount++;
    // 预览刷新判定（主线程）：节流 1/120、首张预览、或高度较上次
    // 预览增长 >=240px；到达上限时在拼接队列内强制补一张（见下）。
    // 采集仍 60fps，预览新图实际随拼入帧产生，120Hz 为刷新节拍上限。
    BOOL wantPreview = self.previewView.image == nil ||
        nowTick - self.lastPreviewTime >= kSTScrollPreviewInterval ||
        (self.totalHeight >= self.lastPreviewHeight &&
         self.totalHeight - self.lastPreviewHeight >=
             kSTScrollPreviewHeightDelta);
    if (wantPreview) self.lastPreviewTime = nowTick;
    NSUInteger generation = self.sessionGeneration;
    __weak typeof(self) weakSelf = self;
    STLongScrollStitcher *stitcher = self.stitcher;
    STFastScreenSource *source = self.fastSource;
    dispatch_async(STScrollStitchQueue(), ^{
        @autoreleasepool {
            __block BOOL appended = NO;
            BOOL changed = NO;
            if (source) {
                // 直通像素：IOSurface 锁内直接进拼接器，不绕 UIImage；
                // 返回值即画面是否变化（hash 判定），供稳定/到底提示。
                changed = [source captureChangedWithHandler:
                    ^(const uint8_t *pixels, size_t bytesPerRow, int w, int h) {
                    appended = [stitcher appendPixels:pixels
                                          bytesPerRow:bytesPerRow
                                                width:w height:h];
                }];
            } else {
                // 快速源未就绪兜底：全屏抓图移后台（拼接队列），
                // 不再主线程同步抓图卡住 tick/触摸。
                UIImage *fallback = STScrollScreenImage();
                if (fallback.CGImage) {
                    appended = [stitcher appendImage:fallback];
                    changed = appended; // 兜底源无 hash：以是否拼入近似变化
                }
            }
            BOOL ready = stitcher.ready;
            NSUInteger height = (NSUInteger)MAX(0, stitcher.totalRows);
            BOOL limit = stitcher.reachedLimit;
            UIImage *preview = (appended && (wantPreview || limit))
                ? [stitcher previewImageWithMaxSize:
                       CGSizeMake(kSTScrollPreviewMaxPixelW,
                                  kSTScrollPreviewMaxPixelH)]
                : nil;
            if (preview) {
                // 监控窗预览套壳：已选素材时小图抽样合成拉长拼接壳
                // （壳外透明），与完成套壳一致；未选/素材不可用裸图。
                // 素材只加载一次，安静带扫描在 STFrame 内缓存，
                // 预览节流 1/120 沿用，不拖 60fps 采集（本块在拼接队列）。
                STScrollCaptureController *ctrl = weakSelf;
                if (ctrl && !ctrl.previewOverlayLoaded) {
                    ctrl.previewOverlayLoaded = YES;
                    if (STSelectedFrame()) {
                        STActiveFrame *frame =
                            [STActiveFrame openWithError:NULL];
                        UIImage *overlay = nil;
                        STQuad quad;
                        if (frame &&
                            [frame readOverlayImage:&overlay quad:&quad] &&
                            overlay) {
                            ctrl.previewOverlay = overlay;
                            ctrl.previewQuad = quad;
                            ctrl.previewOverlayOK = YES;
                        }
                    }
                }
                if (ctrl && ctrl.previewOverlayOK) {
                    UIImage *framed = STCompositeLongPreview(
                        preview, ctrl.previewOverlay, ctrl.previewQuad,
                        360.0);
                    if (framed) preview = framed;
                    else ctrl.previewOverlayOK = NO; // 透视素材：后续裸图
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                STScrollCaptureController *strong = weakSelf;
                if (!strong || generation != strong.sessionGeneration) return;
                strong.frameCapturing = NO;
                if (strong.pendingFrameCount > 0) strong.pendingFrameCount--;
                if (!strong.scrollActive) return;
                if (preview) {
                    strong.previewView.image = preview;
                    strong.lastPreviewHeight = height;
                }
                CFTimeInterval now = CACurrentMediaTime();
                if (ready && height > 0) {
                    if (strong.firstHeight == 0) strong.firstHeight = height;
                    if (height > strong.totalHeight)
                        strong.lastProgressTime = now; // 高度真增长才算进展
                    if (height > strong.firstHeight + 16)
                        strong.hasStitched = YES;
                    if (height != strong.totalHeight) {
                        strong.totalHeight = height;
                        // 精确高度直更单个标签，全量 refreshUI 走签名门。
                        if (strong.isViewLoaded)
                            strong.sizeLabel.text = [NSString stringWithFormat:
                                @"已截 %lu px", (unsigned long)height];
                    }
                }
                // 画面稳定计时：变化即清零，连续无变化累计（guide 用）。
                if (changed) strong.stableSinceTime = 0;
                else if (strong.stableSinceTime == 0)
                    strong.stableSinceTime = now;
                [strong refreshUI];
                // finishWhenDrained：待处理帧排空后才成图。
                if (strong.finishPending && strong.pendingFrameCount == 0) {
                    strong.finishPending = NO;
                    [strong renderFinalWithAction:strong.finishAction];
                } else if (limit && !strong.scrollFinalized) {
                    [strong finalizeSession];
                }
            });
        }
    });
}

- (void)pauseTapped {
    if (!self.scrollActive || self.scrollFinalized || self.scrollSaving) return;
    self.scrollPaused = !self.scrollPaused;
    if (!self.scrollPaused) {
        // 恢复后稳定/进展计时重新起算，不因暂停时长误报到底。
        self.lastProgressTime = CACurrentMediaTime();
        self.stableSinceTime = self.lastProgressTime;
    }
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
    [self finalizeWithAction:0];
}

// action: 0 仅完成 1 完成后复制 2 完成后保存 3 完成后贴图 4 完成后套壳
// （录制中点复制/保存/贴图直达；排空中改点只换待执行动作）
- (void)finalizeWithAction:(NSInteger)action {
    if (!self.scrollActive) return;
    if (self.finishPending) {
        if (action != 0) self.finishAction = action;
        return;
    }
    if (self.scrollSaving) return;
    if (self.scrollFinalized) {
        if (self.pendingImage.CGImage) {
            if (action == 1) [self copyPending];
            else if (action == 2) [self keepTapped];
            else if (action == 3) [self pinPending];
            else if (action == 4) [self framePending];
        } else {
            // 上次成图失败/超时留在完成态：再点任一动作重试成图。
            self.scrollSaving = YES;
            self.savingToken++;
            [self scheduleSavingTimeoutWithToken:self.savingToken
                                      generation:self.sessionGeneration
                                          isSave:NO];
            [self refreshUI];
            [self renderFinalWithAction:action];
        }
        return;
    }
    if (!self.stitcher.ready) return;
    self.scrollFinalized = YES;
    self.scrollPaused = NO;
    self.scrollSaving = YES; // 处理中（含排空待处理帧）
    self.savingToken++;
    // 15 秒看门狗覆盖排空+成图全程，卡住回完成态可重试/删除。
    [self scheduleSavingTimeoutWithToken:self.savingToken
                              generation:self.sessionGeneration
                                  isSave:NO];
    [self stopTimer];
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    // finishWhenDrained：还有已派发未拼完的帧时先排空，
    // captureTick 完成回调里 pendingFrameCount 归零后再 renderFinal。
    if (self.pendingFrameCount > 0) {
        self.finishPending = YES;
        self.finishAction = action;
        [self refreshUI];
        return;
    }
    [self refreshUI];
    [self renderFinalWithAction:action];
}

// 排空后成图（调用时 scrollFinalized/scrollSaving 已置位）。
- (void)renderFinalWithAction:(NSInteger)action {
    NSUInteger generation = self.sessionGeneration;
    NSUInteger token = self.savingToken;
    __weak typeof(self) weakSelf = self;
    STLongScrollStitcher *stitcher = self.stitcher;
    dispatch_async(STScrollStitchQueue(), ^{
        @autoreleasepool {
            UIImage *finalImage = [stitcher renderedImage];
            if (finalImage.CGImage && STWatermarkShotEnabled() &&
                STWatermarkLongEnabled() && STWatermarkReady()) {
                UIImage *wm = STWatermarkLoadImage();
                if (wm) {
                    UIImage *marked = STWatermarkApplyToImage(finalImage, wm);
                    if (marked) finalImage = marked;
                }
            }
            // 完成态监控窗预览与套壳成品一致：已选素材时换拉长壳
            // 预览（透明底），未选保持录制中最后一张裸图预览。
            UIImage *finalPreview = nil;
            STScrollCaptureController *ctrl = weakSelf;
            if (finalImage.CGImage && ctrl && ctrl.previewOverlayOK) {
                finalPreview = STCompositeLongPreview(
                    finalImage, ctrl.previewOverlay, ctrl.previewQuad,
                    360.0);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                STScrollCaptureController *strong = weakSelf;
                // 已被重试/删除取代的迟到成图不碰新尝试的 saving 状态；
                // 仅超时未重试时 token 不变，迟到成图仍正常收尾。
                if (!strong || generation != strong.sessionGeneration ||
                    token != strong.savingToken) return;
                strong.scrollSaving = NO;
                if (!finalImage.CGImage) {
                    STDiagLog(@"scroll: render failed");
                    [strong refreshUI];
                    STShowOverlayToast(@"长截图生成失败，请重试", NO);
                    return;
                }
                strong.pendingImage = finalImage;
                if (finalPreview) strong.previewView.image = finalPreview;
                strong.totalHeight = (NSUInteger)MAX(0, stitcher.totalRows);
                STDiagLog([NSString stringWithFormat:
                    @"scroll: finalize height=%lu",
                    (unsigned long)strong.totalHeight]);
                [strong refreshUI];
                if (action == 1) [strong copyPending];
                else if (action == 2) [strong keepTapped];
                else if (action == 3) [strong pinPending];
                else if (action == 4) [strong framePending];
            });
        }
    });
}

- (void)choiceTapped:(UIButton *)sender {
    if (sender == self.duplicateButton) { [self finalizeWithAction:1]; return; }
    if (sender == self.keepButton) { [self finalizeWithAction:2]; return; }
    if (sender == self.pinButton) { [self finalizeWithAction:3]; return; }
    if (sender == self.frameButton) { [self finalizeWithAction:4]; return; }
    if (sender == self.deleteButton) {
        // 删除始终可用：成图/保存卡住时即取消，endSession 作废
        // generation/token，迟到回调不会复活已删会话。
        [self endSession];
        return;
    }
}

- (void)copyPending {
    if (!self.pendingImage.CGImage || self.scrollSaving) return;
    UIPasteboard.generalPasteboard.image = self.pendingImage;
    STDiagLog(@"scroll: copied");
    [self endSession];
    STShowOverlayToast(@"已复制到剪贴板", YES);
}

// 长图悬浮贴图预览（带「长」角标）：结束长截图会话后贴出，
// 拖动/捏合/双击关闭/三击保存并关闭/长按保存·复制与普通贴图一致。
- (void)pinPending {
    if (!self.pendingImage.CGImage || self.scrollSaving) return;
    UIImage *image = self.pendingImage;
    STDiagLog(@"scroll: pinned");
    [self endSession];
    [STPinView pinLongImage:image];
    STShowOverlayToast(@"已贴图 · 双击关闭，长按可保存/复制", YES);
}

// 长图套壳：壳身纵向拉长拼接，去向/水印/历史走普通套壳入口。
- (void)framePending {
    if (!self.pendingImage.CGImage || self.scrollSaving) return;
    UIImage *image = self.pendingImage;
    STDiagLog(@"scroll: frame");
    [self endSession];
    [STPinView frameLongImage:image];
}

- (void)keepTapped {
    if (!self.scrollFinalized || self.scrollSaving ||
        !self.pendingImage.CGImage) return;
    self.scrollSaving = YES;
    self.savingToken++;
    NSUInteger token = self.savingToken;
    NSUInteger generation = self.sessionGeneration;
    // 保存 15 秒看门狗：超时回完成态可重试/改复制贴图/删除。
    [self scheduleSavingTimeoutWithToken:token
                              generation:generation
                                  isSave:YES];
    [self refreshUI];
    __weak typeof(self) weakSelf = self;
    STSaveImageToAlbum(self.pendingImage, @"cjt", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STScrollCaptureController *done = weakSelf;
            // 已被重试/删除取代的迟到保存回调不碰当前状态；
            // 仅超时未重试时 token 不变，迟到结果仍正常收尾。
            if (!done || generation != done.sessionGeneration ||
                token != done.savingToken) return;
            if (success) {
                STDiagLog(@"scroll: saved");
                [done endSession];
                STShowOverlayToast(@"长截图已另存到照片", YES);
            } else {
                done.scrollSaving = NO; // 留在完成态可重试保存/改复制/贴图
                STDiagLog(@"scroll: save failed");
                [done refreshUI];
                STShowOverlayToast(@"保存失败，请重试", NO);
            }
        });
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
    self.sessionGeneration++; // 作废在途帧/成图回调
    self.savingToken++; // 作废超时看门狗/迟到保存回调
    self.scrollActive = NO;
    self.scrollPaused = NO;
    self.scrollFinalized = NO;
    self.scrollSaving = NO;
    self.finishPending = NO;
    self.finishAction = 0;
    self.frameCapturing = NO;
    self.pendingFrameCount = 0;
    self.systemUIObscured = NO;
    self.refreshSignatureValid = NO;
    [self stopTimer];
    self.stitcher = nil;
    self.pendingImage = nil;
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
    if (![NSProcessInfo.processInfo.processName
            isEqualToString:@"SpringBoard"]) return;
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
