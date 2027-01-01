#import "STShared.h"
#import "STRecord.h"
#import "STEditor.h"
#import "STFreezeSelect.h"
#import "STIcons.h"
#import "STFrame.h"
#import "STWatermark.h"
#import "STAlbumSaver.h"
#import <objc/runtime.h>
#import <objc/message.h>
extern CFNotificationCenterRef CFNotificationCenterGetDistributedCenter(void);
#include <dlfcn.h>
#include <string.h>

@interface STOverlayController : UIViewController
@property(nonatomic, strong) UIView *statusPill;
@property(nonatomic, strong) UIImageView *statusIcon;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic, strong) UIActivityIndicatorView *statusSpinner;
@property(nonatomic) CGFloat statusPillWidth;
@property(nonatomic) NSUInteger toastGeneration;
- (void)update;
- (void)toastResult:(NSString *)message ok:(BOOL)ok;
- (void)clearStatus;
- (void)showStatusText:(NSString *)text icon:(NSString *)symbol tint:(UIColor *)tint busy:(BOOL)busy;
@end

// 状态胶囊不吃触摸；不抢键盘焦点（避免影响编辑器文字输入）。
@interface STOverlayWindow : UIWindow
@end
@implementation STOverlayWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
@end

// 状态栏区域调试红框的根控制器：旋转/尺寸变化时重排红框。
static void STLayoutStatusBarDebugFrame(void);
@interface STStatusDebugController : UIViewController
@end
@implementation STStatusDebugController
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    STLayoutStatusBarDebugFrame();
}
@end

static STOverlayWindow *window;
static STOverlayController *controller;

// 成功提示走顶部状态胶囊自动消失、不用点确定（夕熙定）；
 // 失败提示仍走系统弹窗明说。
static BOOL gSTResultAlertUp;
static CFTimeInterval gSTResultAlertTime;

// iOS 18+ CALayer private bitmask: bit 1 hides from snapshots (screenshots),
// bit 4 hides from cloned captures (screen recording/mirroring). Use only the
// snapshot bit so buttons stay visible in screen recordings for demos.
void STExcludeFromSnapshotRecursive(UIView *view) {
    static NSString *const key = @"disableUpdateMask";
    SEL selector = NSSelectorFromString(key);
    if (view.layer && [view.layer respondsToSelector:selector]) {
        @try { [view.layer setValue:@(1 << 1) forKey:key]; }
        @catch (__unused NSException *exception) {}
    }
    for (UIView *subview in view.subviews) STExcludeFromSnapshotRecursive(subview);
}

// 解除抓屏排除（清 bit 1，保留其它位）：底部「截图」键要把当前屏幕
// 原样入镜（红框/手柄/双条），截图前对框选层调用。
static void STIncludeLayerInSnapshotRecursive(CALayer *layer) {
    static NSString *const key = @"disableUpdateMask";
    SEL selector = NSSelectorFromString(key);
    if (layer && [layer respondsToSelector:selector]) {
        @try {
            NSUInteger mask = [[layer valueForKey:key] unsignedIntegerValue];
            [layer setValue:@(mask & ~(NSUInteger)(1 << 1)) forKey:key];
        } @catch (__unused NSException *exception) {}
    }
    // 选区边框/手柄/压暗是 CAShapeLayer 子层（非 subview），必须一并清，
    // 否则按键入镜但红框仍被抓屏排除（用户实测拉框截图纯净图即此因）。
    for (CALayer *sub in layer.sublayers) STIncludeLayerInSnapshotRecursive(sub);
}

void STIncludeInSnapshotRecursive(UIView *view) {
    STIncludeLayerInSnapshotRecursive(view.layer);
    for (UIView *subview in view.subviews) STIncludeInSnapshotRecursive(subview);
}


// ---------------------------------------------------------------- 截图隐藏状态栏
// 口径照 ScreenshotNoStatusBar（iosdump）：跟踪 _UIStatusBar /
// STUIStatusBar 视图（didMoveToWindow/layoutSubviews 登记弱引用），
// 抓屏瞬间 hidden=YES+alpha=0、CATransaction flush 落定后才抓，
// 抓完恢复原 alpha/hidden。咱们源头拦截系统截图、自己抓屏，
// 它那套只钩 SBScreenshotManager 的路子在咱们这没效果（群里
// 反馈），所以隐藏点落在咱们每个抓屏入口 + 原生截图放行路。
extern void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old);
static NSHashTable *gSTStatusBars; // 弱引用，状态栏视图集合
static NSInteger gSTHideStatusBarDepth; // 抓屏嵌套计数
static BOOL gSTHideStatusBarLongSession; // 长截图会话期隐藏
static NSUInteger gSTHideStatusBarLongGeneration;
static const char STStatusBarSavedAlphaKey;
static const char STStatusBarSavedHiddenKey;

static void STRegisterStatusBarView(UIView *view) {
    if (!view) return;
    if (!gSTStatusBars)
        gSTStatusBars = [NSHashTable weakObjectsHashTable];
    [gSTStatusBars addObject:view];
    // 长截图会话期新建/重建的状态栏也要立刻藏，免中途冒出来。
    if ((gSTHideStatusBarDepth > 0 || gSTHideStatusBarLongSession) &&
        !objc_getAssociatedObject(view, &STStatusBarSavedAlphaKey)) {
        objc_setAssociatedObject(view, &STStatusBarSavedAlphaKey,
                                 @(view.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, &STStatusBarSavedHiddenKey,
                                 @(view.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = YES;
        view.alpha = 0;
    }
}

static void STCollectStatusBarsInView(UIView *view, NSMutableArray *out) {
    NSString *name = NSStringFromClass(view.class);
    if ([name isEqualToString:@"_UIStatusBar"] ||
        [name isEqualToString:@"STUIStatusBar"]) {
        [out addObject:view];
        STRegisterStatusBarView(view);
    }
    for (UIView *sub in view.subviews)
        STCollectStatusBarsInView(sub, out);
}

static NSArray<UIView *> *STCurrentStatusBars(void) {
    NSMutableArray *bars = [NSMutableArray array];
    for (UIView *bar in gSTStatusBars.allObjects)
        if (bar.window) [bars addObject:bar];
    if (!bars.count) {
        // 跟踪钩装之前就存在的状态栏：扫一遍 SpringBoard 窗口树兜底。
        for (UIWindow *win in UIApplication.sharedApplication.windows)
            STCollectStatusBarsInView(win, bars);
    }
    return bars;
}

static void STApplyStatusBarHidden(void) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView *bar in STCurrentStatusBars()) {
        if (!objc_getAssociatedObject(bar, &STStatusBarSavedAlphaKey)) {
            objc_setAssociatedObject(bar, &STStatusBarSavedAlphaKey,
                                     @(bar.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(bar, &STStatusBarSavedHiddenKey,
                                     @(bar.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        bar.hidden = YES;
        bar.alpha = 0;
    }
    [CATransaction commit];
    [CATransaction flush]; // 落定后再抓，免抓到隐藏前一帧
    // flush 只是把提交送进渲染服务，同步抓屏（动作按键复制/保存
    // 走 STCaptureScreenNow）仍可能抓到提交前一帧，状态栏还在。
    // 等约两帧让渲染服务合成完再抓；不用 runloop 自旋免重入，
    // 34ms 延迟换成品干净。
    usleep(34000);
}

static void STRestoreStatusBarsIfIdle(void) {
    if (gSTHideStatusBarDepth > 0 || gSTHideStatusBarLongSession) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView *bar in gSTStatusBars.allObjects) {
        NSNumber *alpha = objc_getAssociatedObject(bar, &STStatusBarSavedAlphaKey);
        NSNumber *hidden = objc_getAssociatedObject(bar, &STStatusBarSavedHiddenKey);
        if (!alpha) continue;
        bar.alpha = alpha.doubleValue;
        bar.hidden = hidden.boolValue;
        objc_setAssociatedObject(bar, &STStatusBarSavedAlphaKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bar, &STStatusBarSavedHiddenKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [CATransaction commit];
    [CATransaction flush];
}

BOOL STHideStatusBarForCaptureBegin(void) {
    if (!STHideStatusBarInScreenshotEnabled()) return NO;
    if (![NSThread isMainThread]) {
        __block BOOL engaged = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            engaged = STHideStatusBarForCaptureBegin();
        });
        return engaged;
    }
    gSTHideStatusBarDepth++;
    if (gSTHideStatusBarDepth == 1 && !gSTHideStatusBarLongSession)
        STApplyStatusBarHidden();
    return YES;
}

void STHideStatusBarForCaptureEnd(void) {
    if (![NSThread isMainThread]) {
        dispatch_sync(dispatch_get_main_queue(), ^{
            STHideStatusBarForCaptureEnd();
        });
        return;
    }
    if (gSTHideStatusBarDepth > 0) gSTHideStatusBarDepth--;
    STRestoreStatusBarsIfIdle();
}

// 长截图是另一插件连续抓帧（CARenderServerSnapshot），没法逐帧
// 隐藏：联动 start（咱们底部键/floatingView/URL 触发都发这条
// Darwin 通知）起会话期隐藏，复制完成通知/粘贴板守望命中/超时
// 恢复。状态栏在滚动期间屏幕上也不可见，成品首帧干净。
static void STHideStatusBarLongSessionBegin(void) {
    if (!STHideStatusBarInScreenshotEnabled()) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STHideStatusBarLongSessionBegin();
        });
        return;
    }
    BOOL wasActive = gSTHideStatusBarLongSession;
    gSTHideStatusBarLongSession = YES;
    NSUInteger generation = ++gSTHideStatusBarLongGeneration;
    if (!wasActive && gSTHideStatusBarDepth == 0)
        STApplyStatusBarHidden();
    // 超时兜底恢复：取消长截图没完成通知时不让状态栏一直没。
    // 180s 够一轮滚动采集；状态栏只在成品首帧出现，之后帧的
    // 顶部是滚动内容，恢复晚了也不进成品。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(180 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation == gSTHideStatusBarLongGeneration)
            STHideStatusBarLongSessionEnd();
    });
}

void STHideStatusBarLongSessionEnd(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STHideStatusBarLongSessionEnd();
        });
        return;
    }
    if (!gSTHideStatusBarLongSession) return;
    gSTHideStatusBarLongSession = NO;
    gSTHideStatusBarLongGeneration++;
    STRestoreStatusBarsIfIdle();
}

static void STHideStatusBarNotify(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object,
                                  CFDictionaryRef userInfo) {
    if (CFEqual(name, ST_SCROLLSHOT_COPIED))
        STHideStatusBarLongSessionEnd();
    else // ST_SCROLLSHOT_START / 长截图 URL 触发
        STHideStatusBarLongSessionBegin();
}

// 状态栏视图跟踪钩：类自己没重写的方法走 class_addMethod +
// 父类 IMP 兜底，不能直接 MSHookMessageEx 挂继承方法。
static NSMutableDictionary *gSTStatusBarOrigIMPs;
static IMP STStatusBarOrigIMP(id self, SEL _cmd) {
    NSString *key = [NSString stringWithFormat:@"%@|%@",
                     NSStringFromClass([self class]),
                     NSStringFromSelector(_cmd)];
    NSValue *value = gSTStatusBarOrigIMPs[key];
    return value ? (IMP)value.pointerValue : NULL;
}
static void STHookStatusBarDidMoveToWindow(id self, SEL _cmd) {
    STRegisterStatusBarView((UIView *)self);
    IMP orig = STStatusBarOrigIMP(self, _cmd);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
}
static void STHookStatusBarLayoutSubviews(id self, SEL _cmd) {
    STRegisterStatusBarView((UIView *)self);
    IMP orig = STStatusBarOrigIMP(self, _cmd);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
}
static void STInstallHideStatusBarHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    if (!gSTStatusBarOrigIMPs) gSTStatusBarOrigIMPs = [NSMutableDictionary dictionary];
    // SystemStatusUI 可能未加载，STUIStatusBar 类找不到就先 dlopen。
    dlopen("/System/Library/PrivateFrameworks/SystemStatusUI.framework/SystemStatusUI",
           RTLD_LAZY);
    struct { const char *cls; SEL sel; IMP hook; } hooks[] = {
        {"_UIStatusBar", @selector(didMoveToWindow), (IMP)STHookStatusBarDidMoveToWindow},
        {"_UIStatusBar", @selector(layoutSubviews), (IMP)STHookStatusBarLayoutSubviews},
        {"STUIStatusBar", @selector(didMoveToWindow), (IMP)STHookStatusBarDidMoveToWindow},
        {"STUIStatusBar", @selector(layoutSubviews), (IMP)STHookStatusBarLayoutSubviews},
    };
    for (size_t i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        Class cls = objc_getClass(hooks[i].cls);
        if (!cls) continue;
        SEL sel = hooks[i].sel;
        NSString *key = [NSString stringWithFormat:@"%s|%@",
                         hooks[i].cls, NSStringFromSelector(sel)];
        Method own = NULL;
        unsigned count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned j = 0; j < count; j++)
            if (method_getName(methods[j]) == sel) { own = methods[j]; break; }
        if (methods) free(methods);
        if (own) {
            IMP orig = NULL;
            MSHookMessageEx(cls, sel, hooks[i].hook, &orig);
            if (orig)
                gSTStatusBarOrigIMPs[key] = [NSValue valueWithPointer:(void *)orig];
        } else {
            Class superCls = class_getSuperclass(cls);
            IMP superIMP = superCls
                ? class_getMethodImplementation(superCls, sel) : NULL;
            if (superIMP)
                gSTStatusBarOrigIMPs[key] =
                    [NSValue valueWithPointer:(void *)superIMP];
            const char *types = superCls
                ? method_getTypeEncoding(class_getInstanceMethod(superCls, sel))
                : "v@:";
            class_addMethod(cls, sel, hooks[i].hook, types ?: "v@:");
        }
    }
    // 长截图联动 start/复制完成 + 长截图自己的 URL 触发通知。
    STListen(ST_SCROLLSHOT_START, STHideStatusBarNotify);
    STListen(ST_SCROLLSHOT_COPIED, STHideStatusBarNotify);
    STListen(CFSTR("com.ntonia.scrollshotcc.urlstart"), STHideStatusBarNotify);
    NSLog(@"[ScreenshotTools] hide status bar in screenshot hooks installed");
}

@implementation STOverlayController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    // Animated status pill (spinner / success / error).
    self.statusPill = [[UIView alloc] init];
    // 系统原生次级背景（无毛玻璃模糊），深浅模式自动切换。
    self.statusPill.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.statusPill.layer.cornerRadius = 19;
    self.statusPill.layer.borderWidth = 0.5;
    self.statusPill.layer.borderColor = UIColor.separatorColor.CGColor;
    self.statusPill.layer.shadowColor = UIColor.blackColor.CGColor;
    self.statusPill.layer.shadowOpacity = 0.24;
    self.statusPill.layer.shadowRadius = 10;
    self.statusPill.layer.shadowOffset = CGSizeMake(0, 4);
    self.statusPill.clipsToBounds = YES;
    self.statusIcon = [[UIImageView alloc] init];
    self.statusIcon.contentMode = UIViewContentModeScaleAspectFit;
    [self.statusPill addSubview:self.statusIcon];
    self.statusSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.statusSpinner.color = UIColor.labelColor;
    self.statusSpinner.hidesWhenStopped = YES;
    [self.statusPill addSubview:self.statusSpinner];
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.statusLabel.textColor = UIColor.labelColor;
    self.statusLabel.adjustsFontSizeToFitWidth = YES;
    self.statusLabel.minimumScaleFactor = 0.8;
    [self.statusPill addSubview:self.statusLabel];

    self.statusPill.hidden = YES;
    self.statusPill.alpha = 0.0;
    self.statusPill.userInteractionEnabled = NO;
    [self.view addSubview:self.statusPill];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    // layer.borderColor 存的是 CGColor 快照，深浅切换时手动刷新语义色。
    self.statusPill.layer.borderColor = UIColor.separatorColor.CGColor;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat pillWidth = self.statusPillWidth > 0 ? self.statusPillWidth : 132;
    pillWidth = MIN(pillWidth, CGRectGetWidth(area) - 24);
    CGFloat pillHeight = 38;
    self.statusPill.frame = CGRectMake(CGRectGetMidX(self.view.bounds) - pillWidth / 2.0,
                                       CGRectGetMinY(area) + 6, pillWidth, pillHeight);
    self.statusSpinner.frame = CGRectMake(12, (pillHeight - 20) / 2.0, 20, 20);
    self.statusIcon.frame = CGRectMake(12, (pillHeight - 18) / 2.0, 18, 18);
    CGFloat labelX = 12 + 20 + 7;
    self.statusLabel.frame = CGRectMake(labelX, 0, pillWidth - labelX - 12, pillHeight);
}

- (void)showStatusText:(NSString *)text icon:(NSString *)symbol tint:(UIColor *)tint busy:(BOOL)busy {
    self.statusLabel.text = text;
    CGSize textSize = [text sizeWithAttributes:@{NSFontAttributeName: self.statusLabel.font}];
    CGFloat width = MAX(108, textSize.width + (busy ? 12 + 20 : 12 + 18) + 7 + 14);
    self.statusPillWidth = MIN(width, 300);
    self.statusSpinner.hidden = !busy;
    self.statusIcon.hidden = busy;
    if (busy) {
        [self.statusSpinner startAnimating];
    } else {
        [self.statusSpinner stopAnimating];
        self.statusIcon.image = STIconNamedSized(symbol, 18.0) ?: [UIImage systemImageNamed:symbol];
        self.statusIcon.tintColor = tint ?: UIColor.labelColor;
    }
    self.statusPill.hidden = NO;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    if (self.statusPill.alpha < 0.99) {
        self.statusPill.transform = CGAffineTransformMakeTranslation(0, -8);
        self.statusPill.transform = CGAffineTransformScale(self.statusPill.transform, 0.94, 0.94);
        [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.55
                            options:UIViewAnimationOptionAllowUserInteraction animations:^{
            self.statusPill.transform = CGAffineTransformIdentity;
            self.statusPill.alpha = 1.0;
        } completion:nil];
    }
}
- (void)clearStatus {
    [self.statusSpinner stopAnimating];
    self.statusPill.hidden = YES;
    self.statusPill.alpha = 0.0;
    self.statusPill.transform = CGAffineTransformIdentity;
    [self.view setNeedsLayout];
}
- (void)update {
    [self.view setNeedsLayout];
    if (self.statusPill.hidden) {
        if (!window.hidden && window.alpha > 0.01) {
            [UIView animateWithDuration:0.22 animations:^{ window.alpha = 0; } completion:^(BOOL finished) {
                if (window.alpha < 0.01) window.hidden = YES;
            }];
        } else if (window.alpha <= 0.01) {
            window.hidden = YES;
        }
    } else {
        BOOL wasHidden = window.hidden;
        window.hidden = NO;
        if (wasHidden) window.alpha = 1.0;
        if (!wasHidden && window.alpha < 0.99) {
            [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4
                                options:UIViewAnimationOptionAllowUserInteraction animations:^{
                window.alpha = 1;
            } completion:nil];
        }
    }
}
- (void)showSystemResult:(NSString *)message ok:(BOOL)ok {
    if (!message.length) return;
    [self clearStatus];
    UINotificationFeedbackGenerator *feedback = [[UINotificationFeedbackGenerator alloc] init];
    [feedback notificationOccurred:ok ? UINotificationFeedbackTypeSuccess
                                      : UINotificationFeedbackTypeError];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:message
                         message:nil
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        gSTResultAlertUp = NO;
        STDismissSystemAlert();
    }]];
    gSTResultAlertUp = YES;
    gSTResultAlertTime = CACurrentMediaTime();
    STPresentSystemAlert(alert);
    [self update];
}
// 成功：顶部胶囊只显示、自动消失，不用点确定（夕熙定）。
// 失败：仍系统弹窗明说，免错过失败原因。
- (void)toastResult:(NSString *)message ok:(BOOL)ok {
    if (!STNoticeAllowedForText(message)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger generation = ++self.toastGeneration;
        if (!ok) {
            [self showSystemResult:message ok:ok];
            return;
        }
        if (!message.length) return;
        UINotificationFeedbackGenerator *feedback =
            [[UINotificationFeedbackGenerator alloc] init];
        [feedback notificationOccurred:
            UINotificationFeedbackTypeSuccess];
        [self showStatusText:message icon:@"check"
                        tint:UIColor.systemGreenColor busy:NO];
        [self update];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(1.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STOverlayController *strong = weakSelf;
            if (!strong || strong.toastGeneration != generation)
                return;
            [strong clearStatus];
            [strong update];
        });
    });
}
@end

static void STEnsureOverlayWindow(void) {
    if (window && !(window.windowScene && window.windowScene.activationState == UISceneActivationStateUnattached)) return;
    UIWindowScene *scene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *s = (UIWindowScene *)candidate;
        if (s.screen != UIScreen.mainScreen || s.activationState != UISceneActivationStateForegroundActive) continue;
        scene = s;
        if (s.keyWindow) break;
    }
    window = scene ? [[STOverlayWindow alloc] initWithWindowScene:scene] : [[STOverlayWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    window.backgroundColor = UIColor.clearColor;
    window.opaque = NO;
    window.windowLevel = UIWindowLevelAlert + 10000;
    controller = [STOverlayController new];
    window.rootViewController = controller;
    [controller loadViewIfNeeded];
    STExcludeFromSnapshotRecursive(window);
}

// SpringBoard 把开关镜像到共享 frames 目录，供读不到 CFPreferences 的进程兜底。
static void STWriteSharedFlagsMirror(void) {
    NSArray<NSString *> *keys = @[@"STPluginEnabled", @"STFrameNoKeepOriginal", @"STRecNoKeepOriginalVideo",
                                  @"STAskDeleteEditOriginal",
                                  @"STRecFrameEnabled", @"STRecAskBGMEnabled", @"STRecBGMMuteOriginal",
                                  @"STWatermarkEnabled", @"STWatermarkMode", @"STWatermarkBlendMode",
                                  @"STWatermarkOpacity", @"STWatermarkBlurRadius",
                                  @"STWatermarkShotEnabled", @"STWatermarkFrameEnabled",
                                  @"STWatermarkLongEnabled", @"STWatermarkRecEnabled",
                                  @"STNotice_copy", @"STNotice_save",
                                  @"STNotice_frame", @"STNotice_delete",
                                  @"STNotice_fallback", @"STNotice_failure",
                                  @"STNotice_ocr", @"STNotice_translate",
                                  @"STNotice_other", @"STHistoryRetainCount",
                                  @"STOCRAutoCopy",
                                  @"STHideStatusBarInScreenshot"];
    NSMutableDictionary *flags = [NSMutableDictionary dictionary];
    CFPreferencesAppSynchronize(ST_DOMAIN);
    for (NSString *key in keys) {
        id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, ST_DOMAIN));
        if ([value isKindOfClass:NSNumber.class]) flags[key] = value;
    }
    NSString *dir = STSharedSupportFolder();
    if (!dir.length) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"shared_flags.plist"];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:flags format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (data.length) [data writeToFile:path atomically:YES];
    // 水印分功能开关：同步成共享目录里的标记文件。
    CFStringRef wmKeys[] = {ST_WATERMARK_SHOT_KEY, ST_WATERMARK_FRAME_KEY, ST_WATERMARK_LONG_KEY, ST_WATERMARK_REC_KEY};
    for (size_t i = 0; i < sizeof(wmKeys) / sizeof(wmKeys[0]); i++) {
        STWatermarkWriteMarker(wmKeys[i], STWatermarkFeatureOption(wmKeys[i]));
    }
}

// ---------------------------------------------------------------- URL 套壳 / URL 编辑
// 由 ntoria:// 链接触发（任意 App 内的 UIApplication / LSApplicationWorkspace openURL hook 发出 Darwin 通知）。
// 直接抓取当前屏幕画面（UICreateScreenUIImage，同冰蓝 SnapFrame 的做法）。
static UIImage *STURLCreateScreenImageInner(void);
static UIImage *STURLCreateScreenImage(void) {
    // 截图隐藏状态栏：抓前藏、抓完恢复（套壳/编辑/冻结/即时源图）。
    BOOL hideStatusBar = STHideStatusBarForCaptureBegin();
    UIImage *result = STURLCreateScreenImageInner();
    if (hideStatusBar) STHideStatusBarForCaptureEnd();
    return result;
}
static UIImage *STURLCreateScreenImageInner(void) {
    static UIImage *(*createScreenImage)(void) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Clippa 同款：先试私有 _UICreateScreenUIImageWithRotation（拿到未旋转全屏像素），
        // 再退回 UICreateScreenUIImage。
        void *sym = dlsym(RTLD_DEFAULT, "_UICreateScreenUIImageWithRotation");
        if (!sym) sym = dlsym(RTLD_DEFAULT, "UICreateScreenUIImage");
        void *uikit = dlopen("/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY);
        if (!sym && uikit) sym = dlsym(uikit, "_UICreateScreenUIImageWithRotation");
        if (!sym && uikit) sym = dlsym(uikit, "UICreateScreenUIImage");
        createScreenImage = (UIImage *(*)(void))sym;
    });
    UIImage *image = nil;
    if (createScreenImage) {
        @try { image = createScreenImage(); } @catch (__unused NSException *e) {}
    }
    if (!image || !image.CGImage) {
        // 兜底：用 UIScreen 快照视图离屏渲染当前画面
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

static void STShowURLToast(NSString *text, BOOL ok) {
    STEnsureOverlayWindow();
    [controller toastResult:text ok:ok];
}

// 供其它模块（如滚动长截图）复用顶部状态胶囊提示。
void STShowOverlayToast(NSString *text, BOOL ok) {
    dispatch_async(dispatch_get_main_queue(), ^{
        STShowURLToast(text, ok);
    });
}

// URL 套壳去向与框选套壳一致（STFrameResultDestinationValue 四档：
// 相册/粘贴板/相册与粘贴板/询问弹窗）。询问模式先抓屏、再弹窗、后台合成并行，
// 点选早于合成完成记下选择、合成一好立即交付；取消丢弃成品。
// 以下状态只在主线程读写。
static NSUInteger gURLFrameGeneration;
static NSInteger gURLFramePendingChoice = -1;   // -1 未选 0 相册 1 粘贴板 2 取消 3 相册与粘贴板
static UIImage *gURLFrameReadyImage;
static NSData *gURLFrameReadyPNG;
static BOOL gURLFrameReadyBuiltin;
static BOOL gURLFrameAskSheetUp;

static void STURLFrameDeliver(UIImage *output, NSData *pngData,
                              NSInteger choice, BOOL builtin) {
    gURLFrameReadyImage = nil;
    gURLFrameReadyPNG = nil;
    gURLFramePendingChoice = -1;
    gURLFrameAskSheetUp = NO;
    // URL 套壳成品进历史（与框选套壳同口径）：纯复制记 copy，
    // 相册/相册与粘贴板记 save 只记一条；取消不进交付不记。
    // pngData 与粘贴板/相册共用一次编码。
    [STFreezeSelectController recordHistoryImage:output
                                           kind:choice == 1 ? @"copy" : @"save"
                                        pngData:pngData];
    if (choice == 1 || choice == 3) {
        if (pngData.length)
            [UIPasteboard.generalPasteboard setData:pngData
                                  forPasteboardType:@"public.png"];
        else
            UIPasteboard.generalPasteboard.image = output;
        if (choice == 1) {
            STShowURLToast(@"已套壳复制到粘贴板", YES);
            return;
        }
        // choice 3：粘贴板已复制，继续存相册。
    }
    STSaveImageToAlbum(output, @"tk", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!success) {
                STShowURLToast(choice == 3
                    ? @"已复制到粘贴板，保存相册失败，请重试"
                    : @"保存失败，请重试", NO);
                return;
            }
            STShowURLToast(choice == 3
                ? @"已套壳保存到相册并复制到粘贴板"
                : @"已套壳保存到相册", YES);
            (void)builtin;
        });
    });
}

static void STURLFrameAskChose(NSInteger choice, NSUInteger generation) {
    if (generation != gURLFrameGeneration) return;
    gURLFrameAskSheetUp = NO;
    gURLFramePendingChoice = choice;
    if (choice == 2) {   // 取消：成品已就绪直接丢弃，未就绪等合成完丢弃
        gURLFrameReadyImage = nil;
        gURLFrameReadyPNG = nil;
        return;
    }
    if (gURLFrameReadyImage)
        STURLFrameDeliver(gURLFrameReadyImage, gURLFrameReadyPNG,
                          choice, gURLFrameReadyBuiltin);
    // 未就绪：选择已记下，合成完成回调里直接交付，不再弹窗。
}

static void STRunURLFrameAction(void) {
    // 先抓屏再弹窗，免得询问弹窗被抓进画面。
    UIImage *image = STURLCreateScreenImage();
    if (!image || !image.CGImage) { STShowURLToast(@"无法获取当前画面", NO); return; }
    NSInteger dest = STFrameResultDestinationValue();
    NSUInteger generation = ++gURLFrameGeneration;
    gURLFramePendingChoice = -1;
    gURLFrameReadyImage = nil;
    gURLFrameReadyPNG = nil;
    gURLFrameAskSheetUp = NO;
    if (dest == STFrameResultAsk) {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"套壳完成" message:@"成品去向"
            preferredStyle:UIAlertControllerStyleAlert];
        [sheet addAction:[UIAlertAction actionWithTitle:@"保存到相册"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) { STURLFrameAskChose(0, generation); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制到粘贴板"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) { STURLFrameAskChose(1, generation); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"相册与粘贴板"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) { STURLFrameAskChose(3, generation); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel
          handler:^(UIAlertAction *a) { STURLFrameAskChose(2, generation); }]];
        gURLFrameAskSheetUp = YES;
        STPresentSystemAlert(sheet);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            STActiveFrame *selection = [STActiveFrame openWithError:NULL];
            if (!selection) { STSetSelectedFrame(ST_BUILTIN_ID, NULL); selection = [STActiveFrame openWithError:NULL]; }
            UIImage *current = image;
            UIImage *watermarkImage = (STWatermarkShotEnabled() && STWatermarkFrameEnabled() && STWatermarkReady()) ? STWatermarkLoadImage() : nil;
            BOOL watermarkAfter = STWatermarkModeValue() == STWatermarkModeAfterFrame;
            if (watermarkImage && !watermarkAfter) current = STWatermarkApplyToImage(current, watermarkImage) ?: current;
            UIImage *output = nil;
            if (selection.kind == STFrameCustom) output = [selection applyOnce:current];
            else if (selection.kind == STFrameBuiltin) output = STApplyBuiltinDeviceFrame(current);
            if (output && watermarkImage && watermarkAfter) output = STWatermarkApplyToImage(output, watermarkImage) ?: output;
            BOOL builtin = selection.kind == STFrameBuiltin;
            // 涉及粘贴板的去向（粘贴板/相册与粘贴板/询问）预编码 PNG，
            // 交付直接赋现成数据保透明；纯相册不编码。
            NSData *png = (output && dest != STFrameResultAlbum)
                ? UIImagePNGRepresentation(output) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != gURLFrameGeneration) return;
                if (!output) {
                    BOOL cancelled = gURLFramePendingChoice == 2;
                    BOOL sheetUp = gURLFrameAskSheetUp;
                    gURLFrameAskSheetUp = NO;
                    gURLFramePendingChoice = -1;
                    if (cancelled) return;   // 用户已取消，不再打扰
                    if (sheetUp) STDismissSystemAlert();
                    STShowURLToast(@"套壳失败：素材不可用", NO);
                    return;
                }
                if (dest == STFrameResultPasteboard ||
                    dest == STFrameResultAlbumAndPasteboard) {
                    STURLFrameDeliver(output, png,
                        dest == STFrameResultPasteboard ? 1 : 3, builtin);
                } else if (dest == STFrameResultAsk) {
                    NSInteger choice = gURLFramePendingChoice;
                    if (choice == 0 || choice == 1 || choice == 3) {
                        STURLFrameDeliver(output, png, choice, builtin);
                    } else if (choice == 2) {
                        gURLFramePendingChoice = -1;   // 已取消，丢弃
                    } else {
                        // 弹窗还在：成品+PNG 就绪，点选即交付。
                        gURLFrameReadyImage = output;
                        gURLFrameReadyPNG = png;
                        gURLFrameReadyBuiltin = builtin;
                    }
                } else {
                    STURLFrameDeliver(output, nil, 0, builtin);
                }
            });
        }
    });
}

// URL标准/即时/冻结模式：不看当前触发模式，直接按指定模式进框选
// （1 标准实时框选、2 即时拉框松手贴图、3 冻结定格框选；同截屏拦截/锁屏长按路径）。
// 会话中再打开任一链接 = 取消框选（toggle，不叠层），与其它触发一致。
static void STRunURLCropModeAction(NSInteger mode) {
    if ([STFreezeSelectController isCropActive]) {
        [STFreezeSelectController cancelCrop];
        return;
    }
    // 标准模式背景不显示、动作时重抓，无需等呼出界面收起，
    // 立即出框选（对齐 Snapper 触发即出）；冻结/即时定格图
    // 要干净，只等一帧多让菜单开始收起（原固定 0.08s 五帧，
    // 是触发不顺的主感来源）。
    if (mode == 1) {
        // 标准先上屏后抓兜底图，同步直达不排队（dispatch_after 0
        // 也白等一轮 runloop，真机晚 Snapper 约 6 帧）。
        [STFreezeSelectController beginStandardCrop];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.03 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([STFreezeSelectController isCropActive]) return;
        UIImage *shot = STURLCreateScreenImage();
        if (shot && shot.CGImage)
            [STFreezeSelectController beginWithImage:shot mode:mode];
        else
            STShowURLToast(@"无法获取当前画面", NO);
    });
}

static void STRunURLEditAction(void) {
    NSInteger triggerMode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
    if (triggerMode == 1) {
        [STFreezeSelectController beginStandardCrop];
        return;
    }
    if (triggerMode > 1) {
        UIImage *shot = STURLCreateScreenImage();
        if (!shot || !shot.CGImage) { STShowURLToast(@"无法获取当前画面", NO); return; }
        [STFreezeSelectController beginWithImage:shot mode:triggerMode];
        return;
    }
    UIImage *image = STURLCreateScreenImage();
    if (!image || !image.CGImage) { STShowURLToast(@"无法获取当前画面", NO); return; }
    STShowEditorInWindowCaptured(image);   // 抓屏图片：没有相册原图可删
}

// ---------------------------------------------------------------- 截屏入口源头拦截
// 标准/即时/冻结模式：hook SpringBoard 截屏入口，不调用原实现，
// 系统截图预览/快门动画/相册保存根本不发生，自己抓屏直接进框选。
// triggerMode=0 或插件禁用时完全走原实现，原生截图行为不变。
// 入口找不到/签名不符时不装 hook 并 NSLog，安全降级为原生截图。

static void (*STOrigTakeScreenshot)(id, SEL);
static void (*STOrigTakeScreenshotAndEdit)(id, SEL, BOOL);
static CFTimeInterval gSTLastInterceptTime = 0;

// 底部条「截图」键的一次性 bypass：置标记后主动调用系统原版截屏入口，
// hook 见标记放行原实现（闪光+预览+进相册）而不是拦截进框选。
// 标记 2s 内未被消费自动过期清除，防残留吞掉下一次手势截屏；
// 消费后 0.8s 内同一次调用链的第二个入口（外层调内层）同样放行，
// 之后恢复拦截。防重入：标记未消费时重复调用直接返回 NO。
static BOOL gSTScreenshotBypassArmed = NO;
static CFTimeInterval gSTScreenshotBypassExpiry = 0;
static CFTimeInterval gSTScreenshotBypassChainUntil = 0;

// 返回 YES 表示本次入口调用是底部条主动触发的系统截图，放行原实现。
static BOOL STConsumeScreenshotBypass(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (gSTScreenshotBypassArmed) {
        gSTScreenshotBypassArmed = NO; // 一次性：见标记即清除
        if (now <= gSTScreenshotBypassExpiry) {
            gSTScreenshotBypassChainUntil = now + 0.8;
            gSTLastInterceptTime = now; // 链外紧随的手势不叠加框选
            return YES;
        }
        // 已过期：标记作废，按普通手势截屏处理。
    }
    return now <= gSTScreenshotBypassChainUntil;
}

static BOOL STMethodSignatureMatches(Method method, BOOL oneBoolArg);

// 底部条「截图」键入口（STFreezeSelect 调用）：置一次性 bypass 后调
// SpringBoard 原版截屏入口，与原生按键截图完全一致（带预览）。
// 优先 _takeScreenshotAndEdit:NO（截图后左下预览缩略图，不进标记编辑），退 takeScreenshot。
// 返回 NO 表示入口不可用/重入，调用方 toast 兜底。
BOOL STPerformSystemScreenshotWithPreview(void) {
    if (![NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"])
        return NO;
    CFTimeInterval now = CACurrentMediaTime();
    if (gSTScreenshotBypassArmed && now <= gSTScreenshotBypassExpiry)
        return NO; // 上一次还没被消费，防连点重入
    id springBoard = UIApplication.sharedApplication;
    // iOS 15/16/17 入口名多候选：带 BOOL 的优先（NO=预览不进编辑），
    // 无参次之；签名不符一律跳过，找不到返回 NO 不崩。
    SEL editSel = NULL, plainSel = NULL;
    for (NSString *name in @[@"_takeScreenshotAndEdit:", @"takeScreenshotAndEdit:"]) {
        SEL sel = NSSelectorFromString(name);
        if ([springBoard respondsToSelector:sel] &&
            STMethodSignatureMatches(class_getInstanceMethod([springBoard class], sel), YES)) {
            editSel = sel; break;
        }
    }
    if (!editSel) {
        for (NSString *name in @[@"takeScreenshot", @"_takeScreenshot"]) {
            SEL sel = NSSelectorFromString(name);
            if ([springBoard respondsToSelector:sel] &&
                STMethodSignatureMatches(class_getInstanceMethod([springBoard class], sel), NO)) {
                plainSel = sel; break;
            }
        }
    }
    BOOL useEdit = editSel != NULL;
    BOOL usePlain = plainSel != NULL;
    if (!useEdit && !usePlain) return NO;
    gSTScreenshotBypassArmed = YES;
    gSTScreenshotBypassExpiry = now + 2.0; // 超时未消费自动清除（见上）
    @try {
        // 走 objc_msgSend 命中 hook，hook 见 bypass 放行原实现；
        // triggerMode=0 时 hook 本就放行，行为同样是原生截图。
        if (useEdit)
            ((void (*)(id, SEL, BOOL))objc_msgSend)(springBoard, editSel, NO);
        else
            ((void (*)(id, SEL))objc_msgSend)(springBoard, plainSel);
    } @catch (__unused NSException *e) {
        gSTScreenshotBypassArmed = NO;
        return NO;
    }
    return YES;
}

// 返回 YES 表示已拦截（调用方不要再走原实现）。
static BOOL STHandleScreenshotIntercept(void) {
    if (STConsumeScreenshotBypass()) return NO; // 底部条系统截图：放行原实现
    STSyncPreferences(); // 节流同步，截屏手势热路径不跨进程堵主线程
    NSInteger triggerMode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
    if (!STMasterEnabled() || triggerMode < 1) return NO;
    CFTimeInterval now = CACurrentMediaTime();
    // 同一次手势可能先后命中两个入口（外层调内层）：0.8s 内只处理一次。
    if (now - gSTLastInterceptTime < 0.8) return YES;
    gSTLastInterceptTime = now;
    void (^run)(void) = ^{
        if ([STFreezeSelectController isCropActive]) {
            // 会话中再次触发 = 取消框选（toggle），不叠层。
            [STFreezeSelectController cancelCrop];
            return;
        }
        // 标准模式立即出（背景不显示、动作时重抓）；冻结/即时
        // 只等 0.03s 让手势 UI 开始收起。系统快门闪光不会
        // 发生（原实现未调用），无需等闪光。
        if (triggerMode == 1) {
            [STFreezeSelectController beginStandardCrop];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.03 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STURLCreateScreenImage();
            if (shot && shot.CGImage) {
                [STFreezeSelectController beginWithImage:shot mode:triggerMode];
            } else {
                STShowURLToast(@"无法获取当前画面", NO);
            }
        });
    };
    // 截屏入口 hook 在主线程：同步直达省一帧排队。
    if ([NSThread isMainThread]) run();
    else dispatch_async(dispatch_get_main_queue(), run);
    return YES;
}

// ---------------------------------------------------------------- 自定义触发
// 锁屏键长按，默认关。
// 触发动作：按锁屏键组里独立选择的模式进框选（标准/即时/冻结，
// 默认标准，不跟随触发模式，触发模式为 iOS 原生也照样触发），
// 会话中再触发 = 取消框选；锁屏时不触发。实体键路径与
// 滚动长截图/自救神器同款真机验证值：音量+ 102、音量- 103、锁屏 104，
// 锁屏走 SpringBoard _handlePhysicalButtonEvent: 的 press phase
// （force 恒 0）；音量键只跟踪按下状态，防电源+音量截图组合误触。
static CFTimeInterval gSTCustomTriggerLast = 0;

static BOOL STCustomTriggerDeviceLocked(void) {
    Class lockClass = objc_getClass("SBLockScreenManager");
    if (!lockClass) return NO;
    id manager = nil;
    SEL sharedIfExists = sel_registerName("sharedInstanceIfExists");
    SEL shared = sel_registerName("sharedInstance");
    if ([(id)lockClass respondsToSelector:sharedIfExists])
        manager = ((id (*)(id, SEL))objc_msgSend)((id)lockClass, sharedIfExists);
    else if ([(id)lockClass respondsToSelector:shared])
        manager = ((id (*)(id, SEL))objc_msgSend)((id)lockClass, shared);
    if (!manager) return NO;
    SEL lockedSel = sel_registerName("isUILocked");
    if (![manager respondsToSelector:lockedSel])
        lockedSel = sel_registerName("isLocked");
    if ([manager respondsToSelector:lockedSel])
        return ((BOOL (*)(id, SEL))objc_msgSend)(manager, lockedSel);
    return NO;
}

static void STTriggerCustomScreenshotMode(NSString *source, NSInteger mode) {
    void (^run)(void) = ^{
        STSyncPreferences();
        if (!STMasterEnabled() || STCustomTriggerDeviceLocked()) return;
        CFTimeInterval now = CACurrentMediaTime();
        if (now - gSTCustomTriggerLast < 0.8) return; // 多路同按去重
        gSTCustomTriggerLast = now;
        if ([STFreezeSelectController isCropActive]) {
            [STFreezeSelectController cancelCrop]; // 会话中再触发 = 取消
            return;
        }
        NSLog(@"[ScreenshotTools] custom trigger: %@", source);
        if (mode == 1) {
            [STFreezeSelectController beginStandardCrop];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.03 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STURLCreateScreenImage();
            if (shot && shot.CGImage)
                [STFreezeSelectController beginWithImage:shot mode:mode];
            else
                STShowURLToast(@"无法获取当前画面", NO);
        });
    };
    if ([NSThread isMainThread]) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}

// ---- 实体键：锁屏长按 ----
static const long long kSTVolumeUpType = 102;
static const long long kSTVolumeDownType = 103;
static const long long kSTPowerButtonType = 104;

typedef BOOL (*STPhysicalButtonIMP)(id, SEL, id);
static STPhysicalButtonIMP gSTOrigPhysicalButton = NULL;
static BOOL gSTPhysicalHookInstalled = NO;

// 锁屏键状态
static BOOL gSTLockDown = NO;
static BOOL gSTLockLongArmed = NO;
static NSUInteger gSTLockGeneration = 0;
// 音量键按下状态（仅防电源+音量截图组合误触锁屏长按）
static BOOL gSTVolumeHeld[2] = {NO, NO}; // 102/103 物理按下中

static void STCancelLockLong(void) {
    gSTLockLongArmed = NO;
    gSTLockGeneration++;
}

// 设置变化：锁屏计时作废。
static void STUpdateStatusBarDebugFrame(void);
static void STCancelStatusBarGesture(void);
static void STCustomTriggersSettingsChanged(void) {
    STCancelLockLong();
    STCancelStatusBarGesture();
    STUpdateStatusBarDebugFrame();
}

static BOOL STPhysicalButtonHook(id self, SEL _cmd, id event) {
    @try {
        if ([event respondsToSelector:@selector(allPresses)]) {
            NSSet *presses = ((NSSet *(*)(id, SEL))objc_msgSend)(
                event, sel_registerName("allPresses"));
            for (id press in presses) {
                NSInteger pressType = ((NSInteger (*)(id, SEL))objc_msgSend)(
                    press, sel_registerName("type"));
                // 实体键 press.force 恒 0，phase 才是按下/松开：
                // 0 Began 按下，3 Ended / 4 Cancelled 松开，
                // 1 Changed / 2 Stationary 重复事件忽略防状态复活。
                NSInteger phase = ((NSInteger (*)(id, SEL))objc_msgSend)(
                    press, sel_registerName("phase"));
                if (phase != 0 && phase < 3) continue;
                BOOL isDown = phase == 0;
                if (pressType == kSTPowerButtonType) {
                    if (isDown) {
                        if (gSTLockDown) continue;
                        gSTLockDown = YES;
                        // 每次按锁屏键都跨进程同步会拖慢锁屏本身；
                        // 节流同步足够（设置改完到按键通常已过节流窗）。
                        STSyncPreferences();
                        // 音量键同按（系统截图组合）不启动锁屏长按计时。
                        if (STMasterEnabled() &&
                            STLockLongTriggerEnabled() &&
                            !gSTVolumeHeld[0] && !gSTVolumeHeld[1]) {
                            gSTLockLongArmed = YES;
                            NSUInteger generation = ++gSTLockGeneration;
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                (int64_t)(STLockLongDuration() * NSEC_PER_SEC)),
                                dispatch_get_main_queue(), ^{
                                if (!gSTLockDown || !gSTLockLongArmed ||
                                    gSTLockGeneration != generation) return;
                                gSTLockLongArmed = NO;
                                STTriggerCustomScreenshotMode(@"lock long press", STLockLongMode());
                            });
                        }
                    } else {
                        gSTLockDown = NO;
                        STCancelLockLong();
                    }
                } else if (pressType == kSTVolumeUpType ||
                           pressType == kSTVolumeDownType) {
                    NSInteger idx = pressType == kSTVolumeUpType ? 0 : 1;
                    gSTVolumeHeld[idx] = isDown;
                    if (isDown && gSTLockDown) STCancelLockLong();
                }
            }
        }
    } @catch (__unused NSException *e) {}
    // 原实现照常放行：短按锁屏/Siri/音量行为不变。
    if (gSTOrigPhysicalButton)
        return gSTOrigPhysicalButton(self, _cmd, event);
    return NO;
}

static BOOL STCustomTriggerSignatureOK(Method method) {
    if (!method) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return NO;
    if (!strchr("vBc", encoding[0]) ||
        method_getNumberOfArguments(method) != 3) return NO;
    char argType[8] = {0};
    method_getArgumentType(method, 2, argType, sizeof(argType));
    return argType[0] == '@';
}

static void STInstallCustomTriggers(void) {
    if (gSTPhysicalHookInstalled) return;
    Class sbClass = objc_getClass("SpringBoard");
    Method method = sbClass ? class_getInstanceMethod(sbClass,
        sel_registerName("_handlePhysicalButtonEvent:")) : NULL;
    if (STCustomTriggerSignatureOK(method)) {
        gSTOrigPhysicalButton =
            (STPhysicalButtonIMP)method_getImplementation(method);
        method_setImplementation(method, (IMP)STPhysicalButtonHook);
        gSTPhysicalHookInstalled = YES;
        NSLog(@"[ScreenshotTools] physical button trigger hook installed");
        return;
    }
    // 类未注册/签名不符：延迟重试几次，仍不行就降级，绝不崩 SpringBoard。
    static NSInteger attempts = 0;
    if (attempts < 3) {
        attempts++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STInstallCustomTriggers();
        });
    } else {
        NSLog(@"[ScreenshotTools] physical button trigger hook unavailable");
    }
}


// ---- 状态栏左右区域：点击/长按/左滑/右滑 ----
// 触发模式页「状态栏」组自定义：左右区域开关+宽度、调试红框、
// 左右各自独立选四手势动作。实现只观察 SpringBoard 的触摸事件
// （UIApplication sendEvent: 钩子，原实现照常放行），不加
// 覆盖层吃触摸：点状态栏回顶、下拉通知/控制中心行为不变。
// 默认左右全关；打开区域后长按=标准模式，其余手势
// 动作默认关闭。区域高=状态栏高，宽按设置（40–200pt）。
static BOOL gSTStatusHookInstalled = NO;
static BOOL gSTStatusTracking = NO;
static BOOL gSTStatusFired = NO;
static CGPoint gSTStatusStart = {0, 0};
static CFTimeInterval gSTStatusStartTime = 0;
static NSUInteger gSTStatusGeneration = 0;
static __weak UITouch *gSTStatusTouch = nil;
static NSString *gSTStatusSide = @"left";
static NSInteger gSTStatusSideIndex = 0; // 0 左 / 1 右
// 调试红框就绪门：安装点在 %ctor（dyld 初始化期），此时碰
// UIScreen.mainScreen 会断言 abort SpringBoard 进安全模式
// （2027-01-01 23:08 .ips：STInstallScreenshotOverlayObservers
// → STInstallStatusBarTrigger → STUpdateStatusBarDebugFrame
// → +[UIScreen mainScreen]；红框开着装新包注销即崩）。
// 启动完成通知/5 秒兜底置 YES 后才允许更新红框。
static BOOL gSTStatusDebugReady = NO;

static void STCancelStatusBarGesture(void) {
    gSTStatusTracking = NO;
    gSTStatusTouch = nil;
    gSTStatusGeneration++;
}

static CGFloat STStatusBarRegionHeight(void) {
    CGFloat height = 0;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen) continue;
        height = MAX(height,
            scene.statusBarManager.statusBarFrame.size.height);
    }
    if (height < 20) height = 54; // 灵动岛机型兜底
    return MIN(height, 60);
}

// 动作执行：与 floatingView 工具同口径直达，不看 URL 开关。
static void STRunStatusBarAction(NSInteger action, NSString *gesture) {
    if (action <= 0) return;
    STSyncPreferences();
    if (!STMasterEnabled() || STCustomTriggerDeviceLocked()) return;
    NSString *source = [NSString stringWithFormat:
        @"status bar %@ %@", gSTStatusSide, gesture];
    switch (action) {
        case 1: case 2: case 3:
            STTriggerCustomScreenshotMode(source, action);
            break;
        case 4: STRunURLFrameAction(); break;
        case 5: {
            UIImage *image = STURLCreateScreenImage();
            if (!image || !image.CGImage) {
                STShowURLToast(@"无法获取当前画面", NO);
                return;
            }
            STShowEditorInWindowCaptured(image);
            break;
        }
        case 6: [STFreezeSelectController showHistory]; break;
        case 7: [STPinView showFullscreenTranslate]; break;
        case 8: [STPinView showFullscreenScan]; break;
        case 9: [STPinView startLongCapture]; break;
        default: break;
    }
    NSLog(@"[ScreenshotTools] %@ action %ld", source, (long)action);
}

// 返回 0 左 / 1 右 / -1 不在已开区域。point 为窗口坐标。
static NSInteger STStatusBarSideForPoint(CGPoint point, CGFloat width) {
    if (point.y < 0 || point.y > STStatusBarRegionHeight()) return -1;
    if (STStatusBarLeftEnabled() && point.x <= STStatusBarLeftWidth())
        return 0;
    if (STStatusBarRightEnabled() &&
        point.x >= width - STStatusBarRightWidth())
        return 1;
    return -1;
}

static void STStatusBarTouchBegan(UITouch *touch, CGPoint point,
                                  CGFloat width) {
    STCancelStatusBarGesture();
    STSyncPreferences();
    if (!STMasterEnabled()) return;
    NSInteger side = STStatusBarSideForPoint(point, width);
    if (side < 0) return;
    gSTStatusTracking = YES;
    gSTStatusFired = NO;
    gSTStatusTouch = touch;
    gSTStatusStart = point;
    gSTStatusStartTime = CACurrentMediaTime();
    gSTStatusSide = side == 0 ? @"left" : @"right";
    gSTStatusSideIndex = side;
    NSInteger longAction = STStatusBarSideAction(side, 1);
    if (longAction <= 0) return;
    NSUInteger generation = ++gSTStatusGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(STStatusBarDuration() * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!gSTStatusTracking || gSTStatusFired ||
            gSTStatusGeneration != generation) return;
        gSTStatusFired = YES;
        STRunStatusBarAction(longAction, @"long press");
    });
}

static void STStatusBarTouchMoved(UITouch *touch, CGPoint point) {
    if (!gSTStatusTracking || touch != gSTStatusTouch ||
        gSTStatusFired) return;
    CGFloat dx = point.x - gSTStatusStart.x;
    CGFloat dy = point.y - gSTStatusStart.y;
    // 下拉通知/控制中心：纵向移动先取消，不误触左右滑。
    if (fabs(dy) > 24 && fabs(dy) > fabs(dx)) {
        STCancelStatusBarGesture();
        return;
    }
    if (fabs(dx) >= 40 && fabs(dx) > fabs(dy) * 1.5) {
        gSTStatusFired = YES;
        gSTStatusGeneration++; // 作废长按计时
        if (dx < 0)
            STRunStatusBarAction(STStatusBarSideAction(
                gSTStatusSideIndex, 2), @"swipe left");
        else
            STRunStatusBarAction(STStatusBarSideAction(
                gSTStatusSideIndex, 3), @"swipe right");
    }
}

static void STStatusBarTouchEnded(UITouch *touch, CGPoint point,
                                  BOOL cancelled) {
    if (!gSTStatusTracking || touch != gSTStatusTouch) return;
    BOOL fired = gSTStatusFired;
    CGFloat dx = point.x - gSTStatusStart.x;
    CGFloat dy = point.y - gSTStatusStart.y;
    CFTimeInterval held = CACurrentMediaTime() - gSTStatusStartTime;
    STCancelStatusBarGesture();
    if (cancelled || fired) return;
    if (held < 0.3 && hypot(dx, dy) < 12)
        STRunStatusBarAction(STStatusBarSideAction(
            gSTStatusSideIndex, 0), @"tap");
}

// floatingView 弧形工具触摸观察（定义在下方 FV 段）：它的容器
// hitTest 恒 nil，塞进去的按键/手势永远吃不到触摸，只能在
// sendEvent 里观察滑选/点按落点。
static void STFVTouchEvent(UITouch *touch, CGPoint point, UIWindow *window);
typedef void (*STSendEventIMP)(id, SEL, UIEvent *);
static STSendEventIMP gSTOrigSendEvent = NULL;

static void STSendEventHook(id self, SEL _cmd, UIEvent *event) {
    @try {
        if (event.type == UIEventTypeTouches) {
            NSSet<UITouch *> *touches = event.allTouches;
            if (touches.count == 1) {
                UITouch *touch = touches.anyObject;
                UIWindow *touchWindow = touch.window;
                CGPoint point = [touch locationInView:touchWindow];
                CGFloat width = touchWindow.bounds.size.width;
                if (width < 1) width = UIScreen.mainScreen.bounds.size.width;
                STFVTouchEvent(touch, point, touchWindow);
                switch (touch.phase) {
                    case UITouchPhaseBegan:
                        STStatusBarTouchBegan(touch, point, width);
                        break;
                    case UITouchPhaseMoved:
                        STStatusBarTouchMoved(touch, point);
                        break;
                    case UITouchPhaseEnded:
                        STStatusBarTouchEnded(touch, point, NO);
                        break;
                    case UITouchPhaseCancelled:
                        STStatusBarTouchEnded(touch, point, YES);
                        break;
                    default: break;
                }
            } else if (touches.count > 1) {
                STCancelStatusBarGesture(); // 多指不触发
            }
        }
    } @catch (__unused NSException *e) {}
    if (gSTOrigSendEvent) gSTOrigSendEvent(self, _cmd, event);
}

static void STInstallStatusBarTrigger(void) {
    if (gSTStatusHookInstalled) return;
    Method method = class_getInstanceMethod(UIApplication.class,
                                            @selector(sendEvent:));
    if (!method) return;
    gSTOrigSendEvent = (STSendEventIMP)method_getImplementation(method);
    MSHookMessageEx(UIApplication.class, @selector(sendEvent:),
                    (IMP)STSendEventHook, (IMP *)&gSTOrigSendEvent);
    gSTStatusHookInstalled = YES;
    NSLog(@"[ScreenshotTools] status bar trigger hook installed");
    // 红框更新延后到启动完成（同 STRegisterHelloKbAIButtons
    // 口径）：%ctor 同步更新会碰 UIScreen.mainScreen 断言崩
    // SpringBoard。5 秒兜底覆盖通知错过/启动后注入；更新
    // 本身幂等，设置变化路径在就绪后直达不受影响。
    __block id observer = nil;
    observer = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        gSTStatusDebugReady = YES;
        STUpdateStatusBarDebugFrame();
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        gSTStatusDebugReady = YES;
        STUpdateStatusBarDebugFrame();
    });
}

// ---- 调试红框：左右区域范围，红边+淡红底+左右字，不吃触摸 ----
static STOverlayWindow *gSTStatusDebugWindow = nil;
static UIView *gSTStatusDebugLeft = nil;
static UIView *gSTStatusDebugRight = nil;

static UIView *STStatusDebugBox(NSString *title) {
    UIView *box = [UIView new];
    box.backgroundColor = [UIColor.systemRedColor
        colorWithAlphaComponent:0.10];
    box.layer.borderColor = UIColor.systemRedColor.CGColor;
    box.layer.borderWidth = 2;
    box.userInteractionEnabled = NO;
    UILabel *label = [UILabel new];
    label.text = title;
    label.font = [UIFont boldSystemFontOfSize:11];
    label.textColor = UIColor.systemRedColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                             UIViewAutoresizingFlexibleHeight;
    [box addSubview:label];
    return box;
}

static void STLayoutStatusBarDebugFrame(void) {
    if (!gSTStatusDebugWindow || !gSTStatusDebugLeft ||
        !gSTStatusDebugRight) return;
    CGSize size = gSTStatusDebugWindow.bounds.size;
    CGFloat height = STStatusBarRegionHeight();
    gSTStatusDebugLeft.frame = CGRectMake(
        0, 0, STStatusBarLeftWidth(), height);
    gSTStatusDebugRight.frame = CGRectMake(
        size.width - STStatusBarRightWidth(), 0,
        STStatusBarRightWidth(), height);
    gSTStatusDebugLeft.hidden = !STStatusBarLeftEnabled();
    gSTStatusDebugRight.hidden = !STStatusBarRightEnabled();
    for (UIView *box in @[gSTStatusDebugLeft, gSTStatusDebugRight])
        box.subviews.firstObject.frame = box.bounds;
}

static void STUpdateStatusBarDebugFrame(void) {
    // 启动初期就绪门未开：不碰 UIScreen.mainScreen，延后调度
    // 到点会按最新偏好补一次（见 STInstallStatusBarTrigger）。
    if (!gSTStatusDebugReady) return;
    STSyncPreferences();
    if (!STStatusBarDebugFrame()) {
        gSTStatusDebugWindow.hidden = YES;
        return;
    }
    if (!gSTStatusDebugWindow) {
        UIWindowScene *scene = nil;
        for (UIScene *candidate in
             UIApplication.sharedApplication.connectedScenes) {
            if (![candidate isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *s = (UIWindowScene *)candidate;
            if (s.screen == UIScreen.mainScreen) { scene = s; break; }
        }
        gSTStatusDebugWindow = scene
            ? [[STOverlayWindow alloc] initWithWindowScene:scene]
            : [[STOverlayWindow alloc]
                  initWithFrame:UIScreen.mainScreen.bounds];
        gSTStatusDebugWindow.backgroundColor = UIColor.clearColor;
        gSTStatusDebugWindow.opaque = NO;
        gSTStatusDebugWindow.windowLevel = UIWindowLevelStatusBar + 100;
        STStatusDebugController *root = [STStatusDebugController new];
        root.view.backgroundColor = UIColor.clearColor;
        root.view.userInteractionEnabled = NO;
        gSTStatusDebugWindow.rootViewController = root;
        gSTStatusDebugLeft = STStatusDebugBox(@"左");
        gSTStatusDebugRight = STStatusDebugBox(@"右");
        [root.view addSubview:gSTStatusDebugLeft];
        [root.view addSubview:gSTStatusDebugRight];
    }
    gSTStatusDebugWindow.frame = UIScreen.mainScreen.bounds;
    gSTStatusDebugWindow.hidden = NO;
    STLayoutStatusBarDebugFrame();
}

// 原生截图放行路（触发模式原生/底部截图键相册去向）：截图隐藏
// 状态栏开时先藏再调原实现，系统抓屏异步完成，延后恢复。
static void STCallNativeScreenshot(void (^call)(void)) {
    BOOL hideStatusBar = STHideStatusBarForCaptureBegin();
    call();
    if (hideStatusBar) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STHideStatusBarForCaptureEnd();
        });
    }
}
static void STHookTakeScreenshot(id self, SEL _cmd) {
    if (STHandleScreenshotIntercept()) return;
    if (STOrigTakeScreenshot)
        STCallNativeScreenshot(^{ STOrigTakeScreenshot(self, _cmd); });
}

static void STHookTakeScreenshotAndEdit(id self, SEL _cmd, BOOL edit) {
    if (STHandleScreenshotIntercept()) return;
    if (STOrigTakeScreenshotAndEdit)
        STCallNativeScreenshot(^{ STOrigTakeScreenshotAndEdit(self, _cmd, edit); });
}

// 签名校验：返回类型 void；takeScreenshot 无参；
// _takeScreenshotAndEdit: 一个 BOOL/char 参数。不符不装 hook。
static BOOL STMethodSignatureMatches(Method method, BOOL oneBoolArg) {
    if (!method) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding || encoding[0] != 'v') return NO;
    unsigned args = method_getNumberOfArguments(method);
    if (!oneBoolArg) return args == 2;
    if (args != 3) return NO;
    char argType[8] = {0};
    method_getArgumentType(method, 2, argType, sizeof(argType));
    return argType[0] == 'B' || argType[0] == 'c';
}

static void STInstallScreenshotInterceptHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    Class springBoard = NSClassFromString(@"SpringBoard");
    if (!springBoard) {
        NSLog(@"[ScreenshotTools] screenshot intercept: SpringBoard class not found, native screenshot unchanged");
        return;
    }
    // iOS 15/16/17 多候选入口：逐个签名校验后才 hook，找不到/不符
    // 只跳过并 NSLog，绝不崩；同类入口只装第一个命中的，避免原
    // 实现指针互相覆盖。0.8s 去重处理外层调内层的双命中。
    BOOL plainOK = NO, editOK = NO;
    for (NSString *name in @[@"takeScreenshot", @"_takeScreenshot"]) {
        SEL sel = NSSelectorFromString(name);
        if (STMethodSignatureMatches(class_getInstanceMethod(springBoard, sel), NO)) {
            MSHookMessageEx(springBoard, sel, (IMP)STHookTakeScreenshot,
                            (IMP *)&STOrigTakeScreenshot);
            plainOK = YES;
            NSLog(@"[ScreenshotTools] screenshot intercept hook installed: %@", name);
            break;
        }
    }
    for (NSString *name in @[@"_takeScreenshotAndEdit:", @"takeScreenshotAndEdit:"]) {
        SEL sel = NSSelectorFromString(name);
        if (STMethodSignatureMatches(class_getInstanceMethod(springBoard, sel), YES)) {
            MSHookMessageEx(springBoard, sel, (IMP)STHookTakeScreenshotAndEdit,
                            (IMP *)&STOrigTakeScreenshotAndEdit);
            editOK = YES;
            NSLog(@"[ScreenshotTools] screenshot intercept hook installed: %@", name);
            break;
        }
    }
    if (!plainOK && !editOK)
        NSLog(@"[ScreenshotTools] screenshot intercept: no entry matched on this iOS, native screenshot unchanged");
}

// URL 触发统一入口：SpringBoard 内拦截直达（Tweak.xm）与 Darwin
// 通知（其它进程）都走这里。偏好只走节流同步（0.25s 内一次），
// 不再每次触发都 CFPreferencesAppSynchronize 跨进程同步堵主线程
// ——别的插件呼出冻结 URL 迟迟不出现，链路上每一点同步阻塞都
// 要去掉。同一 kind 0.8s 内去重：多条打开路由（UIApplication/
// LS/FB）或系统路由回落重复命中同一链接时只处理一次，免第二次
// 命中把刚进的框选 toggle 取消掉；0.8s 后再触发照常 toggle。
void STHandleURLKind(NSInteger kind) {
    if (kind < 1 || kind > 7) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STHandleURLKind(kind);
        });
        return;
    }
    static CFTimeInterval lastHandled[8] = {0};
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lastHandled[kind] < 0.8) return;
    lastHandled[kind] = now;
    STSyncPreferences();
    if (!STMasterEnabled()) return;
    switch (kind) {
        case 1:
            if (STFlag(ST_URL_FRAME_KEY, NO)) STRunURLFrameAction();
            break;
        case 2:
            if (STFlag(ST_URL_EDIT_KEY, NO)) STRunURLEditAction();
            break;
        case 3:
            if (STFlag(ST_URL_HISTORY_KEY, NO))
                [STFreezeSelectController showHistory];
            break;
        case 4:
            if (STFlag(ST_URL_TRANSLATE_KEY, NO))
                [STPinView showFullscreenTranslate];
            break;
        case 5:
            if (STFlag(ST_URL_STANDARD_KEY, NO))
                STRunURLCropModeAction(1);
            break;
        case 6:
            if (STFlag(ST_URL_INSTANT_KEY, NO))
                STRunURLCropModeAction(2);
            break;
        case 7:
            if (STFlag(ST_URL_FREEZE_KEY, NO))
                STRunURLCropModeAction(3);
            break;
    }
}


// ---------------------------------------------------------------- floatingView 弧形工具塞入
// floatingView（com.be-huge.floating-view）没有自定义工具/URL/通知
// 注册入口，弧形工具写死在其 Swift 代码里。它与咱们同在
// SpringBoard 进程，故在咱们插件里钩弧数据源
// FVArcTerraceItem，把主人已选的咱们工具作为真元素追加进工具弧
// 的 arcList，呼出时就在弧形里显示（主人定版进弧形、只图标，
// 不要底部一排）：ScreenshotTools-长截图/套壳/编辑/全屏翻译/
// 标准模式/即时模式/冻结模式/全屏扫码。不改它的二进制、不
// 重打包；它没装/类名变了就静默跳过，卸载咱们的即消失。
//
// 为什么追加 arcList 而不是数据源数量 +N 返回自制 cell
// （FVExtraTool 骨架路）：FVArcLayout.prepareLayout 按
// collectionView numberOfItemsInSection: 算角度步长
// (endAngle-startAngle)/(count-1) 生成 attributesList（反编译
// 0x51e78 实证），数量变大自动沿弧排开；但它滑选松手的派发
// 若按 selectedIndexPath 下标读 arcList，+N 的越界格会越界
// 崩。追加真元素后下标在界内，它的滑选高亮也认咱们格子。
// arcList 元素步长 56（cellForItem 0x53c20 实证）：
// +0 icon(UIImage?) +8 iconName(String，工具支走
// systemImageNamed(iconName)) +24 appBundleId(String)
// +40 size(Double) +48 isImg(Bool，1=工具支/0=应用支)。
// iconName 用与它原生工具不重名的 SF Symbol（扫码用
// barcode.viewfinder，避开它原生的 qrcode.viewfinder），
// 它按 iconName 派发时查不到咱们的，默认不动作；触发走
// sendEvent 全局观察：松手时最近的可见格子是咱们的才触发，
// 最近的是原生格子就不抢。触发延后 0.35s 等弧形菜单收起，
// 免抓屏带上菜单。
//
// 设置排序联动（拆 floatingView 1.6.0-6.1 prefs 实证）：
// SortToolsVC 字段 allTools/plistKey/pendingTools/selectedTools，
// 元素 FVToolsInfo 步长 56。arc 页 plistKey 真值 sortArcTools，
// 保存把 selectedTools 的 iconName 数组写进它的 prefs 并发
// Darwin 通知。咱们在设置进程钩 SortToolsVC 把八个工具塞进
// selected/pending（见 STFVInjectSortTools）；SpringBoard 只把
// 已选中的咱们工具追加进弧形、按保存顺序排在原生工具之后。
// 八个默认全进「待选择」，主人拖到「已选择」并保存后才显示。
#import "STMingCuteIcons.h"
#include <sys/stat.h>
#include <stdlib.h>
#include <unistd.h>

static NSArray<NSString *> *STFVToolNames(void) {
    return @[@"ScreenshotTools-长截图", @"ScreenshotTools-套壳",
             @"ScreenshotTools-编辑", @"ScreenshotTools-全屏翻译",
             @"ScreenshotTools-标准模式", @"ScreenshotTools-即时模式",
             @"ScreenshotTools-冻结模式", @"ScreenshotTools-全屏扫码"];
}
// 排序页 iconName（持久 ID，进已选名单；≤15 字节可走
// Swift small string 编码，见 STFVSmallString）。
static NSArray<NSString *> *STFVToolIDs(void) {
    return @[@"st_longshot", @"st_frame", @"st_edit", @"st_translate",
             @"st_standard", @"st_instant", @"st_freeze", @"st_scan"];
}
// 排序页副标题（它原生工具副标题口径：说明触发什么）。
static NSArray<NSString *> *STFVToolSubtitles(void) {
    return @[@"触发滚动长截图", @"当前画面套壳", @"全屏编辑当前画面",
             @"全屏翻译当前画面", @"标准模式框选截图",
             @"即时模式框选贴图", @"冻结模式框选截图",
             @"全屏扫码识别"];
}
// 排序页图标（SF Symbol，它原生工具同口径；iOS 15 起都有）。
static NSArray<NSString *> *STFVToolSymbolNames(void) {
    return @[@"rectangle.stack", @"iphone",
             @"pencil.tip.crop.circle", @"character.book.closed",
             @"crop", @"pin", @"snowflake", @"qrcode.viewfinder"];
}
// 弧形里只图标：arcList 元素 iconName 即 SF Symbol 名，必须
// 与它原生工具符号不重名，免它派发时误执行原生工具（扫码
// 原生是 qrcode.viewfinder，咱们用 barcode.viewfinder）。
static NSArray<NSString *> *STFVArcSymbolNames(void) {
    return @[@"rectangle.stack", @"iphone",
             @"pencil.tip.crop.circle", @"character.book.closed",
             @"crop", @"pin", @"snowflake", @"barcode.viewfinder"];
}

static NSString *const STFV_PREFS_PATH =
    @"/var/mobile/Library/Preferences/"
    @"com.be-huge.floating-view-prefs.plist";
static NSString *const STFV_PREFS_DOMAIN =
    @"com.be-huge.floating-view-prefs";

// 读它保存的已选 iconName 名单；键不存在返回 nil（与空名单区分）。
// 真键名由设置进程注入时捕获存自家偏好；还没捕获到时按
// sortArcTools（反编译 small string 立即数实证）再兜底
// SortToolsVC。
static NSArray<NSString *> *STFVSavedSortNames(void) {
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    CFTypeRef captured = CFPreferencesCopyAppValue(
        CFSTR("STFVSsortPlistKey"), ST_DOMAIN);
    if (captured) {
        id key = CFBridgingRelease(captured);
        if ([key isKindOfClass:NSString.class] &&
            [key length])
            [keys addObject:key];
    }
    [keys addObject:@"sortArcTools"];
    [keys addObject:@"SortToolsVC"];
    NSDictionary *dict =
        [NSDictionary dictionaryWithContentsOfFile:STFV_PREFS_PATH];
    // 候选键逐个读、按「认得出的条目数」打分取最高：
    // 捕获键若指向别的名单（待选择/三屏页），先读到数组就
    // break 会把真已选名单挡在后面，添加了呼出也不显示。
    // 认得出 = 咱们 st_* 标识/工具名/符号名，或它原生符号名。
    NSMutableSet<NSString *> *known = [NSMutableSet set];
    [known addObjectsFromArray:STFVToolIDs()];
    [known addObjectsFromArray:STFVToolNames()];
    [known addObjectsFromArray:STFVToolSymbolNames()];
    [known addObjectsFromArray:@[
        @"rectangle.on.rectangle", @"airplane", @"magnifyingglass",
        @"network", @"sidebar.squares.right", @"flashlight.on.fill",
        @"wifi", @"lock.iphone", @"qrcode.viewfinder", @"power"]];
    // 保存格式兜底：条目可能是字符串，也可能是带 iconName 的
    // 字典；键名也可能与捕获/猜测都不一致。递归抽字符串、
    // 并把偏好文件里所有键都纳入候选，按认得出条目数打分，
    // 免添加了保存了、呼出却读不到名单不显示。
    for (NSString *key in dict.allKeys)
        if (![keys containsObject:key]) [keys addObject:key];
    NSArray<NSString *> *best = nil;
    NSInteger bestScore = -1;
    for (NSString *key in keys) {
        // 先走 CFPreferences（cfprefsd 权威值）：它刚保存完文件
        // 可能还没落盘，直读文件会读到旧名单，呼出就不显示。
        id value = nil;
        CFTypeRef cf = CFPreferencesCopyAppValue(
            (__bridge CFStringRef)key,
            (__bridge CFStringRef)STFV_PREFS_DOMAIN);
        if (cf) value = CFBridgingRelease(cf);
        if (!value) value = dict[key];
        if (![value isKindOfClass:NSArray.class]) continue;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSInteger score = 0;
        for (id item in (NSArray *)value) {
            NSString *name = nil;
            if ([item isKindOfClass:NSString.class]) name = item;
            else if ([item isKindOfClass:NSDictionary.class]) {
                for (NSString *field in @[@"iconName", @"name",
                                          @"id", @"title"]) {
                    id v = item[field];
                    if ([v isKindOfClass:NSString.class]) {
                        name = v; break;
                    }
                }
            }
            if (!name) continue;
            [names addObject:name];
            if ([known containsObject:name]) score++;
        }
        if (score > bestScore) {
            bestScore = score;
            best = names;
        }
    }
    return best;
}

// 要进弧形的咱们工具下标（按保存顺序）；未保存/未选=不显示。
// 数据源高频调用，只做 0.25s TTL 缓存。不能按偏好文件
// mtime 缓存：它保存走 cfprefsd，文件落盘可滞后，文件戳没变时
// 旧空名单会被一直命中——排序页已添加保存、立刻呼出不显示
// （#424 真机照片）。TTL 到期重读 CFPreferences 权威值。
static NSArray<NSNumber *> *STFVSelectedToolIndexes(void) {
    static NSArray<NSNumber *> *cached;
    static CFTimeInterval cachedAt = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (cached && now - cachedAt < 0.25) return cached;
    NSArray<NSString *> *saved = STFVSavedSortNames();
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray array];
    // 默认待选择：只有主人拖进「已选择」并保存的工具才显示；
    // 键不存在、名单为空或一个咱们的都没有时，弧形里不加。
    if (saved) {
        // 保存口径多认：st_* 标识、ScreenshotTools-* 工具名、
        // 排序页符号名任一命中都算已选，免它保存字段与咱们
        // 假设不一致时整批不显示（扫码符号与原生重名，靠
        // 标识/工具名认，符号口径只认其余七个不重名的）。
        NSArray<NSString *> *ids = STFVToolIDs();
        NSArray<NSString *> *names = STFVToolNames();
        NSArray<NSString *> *symbols = STFVToolSymbolNames();
        for (NSString *name in saved) {
            NSUInteger idx = [ids indexOfObject:name];
            if (idx == NSNotFound)
                idx = [names indexOfObject:name];
            if (idx == NSNotFound &&
                ![name isEqualToString:@"qrcode.viewfinder"])
                idx = [symbols indexOfObject:name];
            if (idx != NSNotFound &&
                ![indexes containsObject:@(idx)])
                [indexes addObject:@(idx)];
        }
    }
    cached = [indexes copy];
    cachedAt = now;
    return cached;
}

static void STFVToolRun(NSInteger index) {
    static CFTimeInterval lastRun = 0;
    static NSInteger lastIndex = -1;
    CFTimeInterval nowRun = CACurrentMediaTime();
    if (index == lastIndex && nowRun - lastRun < 0.8) return;
    lastIndex = index; lastRun = nowRun;
    STSyncPreferences();
    if (!STMasterEnabled()) return;
    // 等弧形菜单收起再动作，免套壳/编辑/翻译/扫码抓到菜单画面。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!STMasterEnabled()) return;
        switch (index) {
            case 0: [STPinView startLongCapture]; break;
            case 1: STRunURLFrameAction(); break;
            case 2: {
                // 编辑直达全屏编辑（不看触发模式，与 URL 编辑区分）。
                UIImage *image = STURLCreateScreenImage();
                if (!image || !image.CGImage) {
                    [STFreezeSelectController showToast:@"无法获取当前画面"];
                    return;
                }
                STShowEditorInWindowCaptured(image);
                break;
            }
            case 3: [STPinView showFullscreenTranslate]; break;
            case 4: STRunURLCropModeAction(1); break;
            case 5: STRunURLCropModeAction(2); break;
            case 6: STRunURLCropModeAction(3); break;
            case 7: [STPinView showFullscreenScan]; break;
            default: break;
        }
    });
}

// ---- Swift String / 数组 buffer 工具（排序注入共用）----
// Swift String 解码走官方 bridge（small/immortal/bridged 全认），
// 手工解码只作 bridge 符号缺失时兜底。bridge 返回不释放（小
// 泄漏换不崩），拷贝一份回来。
typedef struct { uint64_t w0, w1; } STSwiftStringWords;
typedef void *(*STSwiftAllocObjectFn)(void *, size_t, size_t);
typedef void (*STSwiftReleaseFn)(void *);
typedef STSwiftStringWords (*STBridgeStringFn)(NSString *);
typedef NSString *(*STBridgeToObjCFn)(uint64_t, uint64_t);

static STSwiftStringWords STFVSmallString(NSString *s) {
    STSwiftStringWords out = {0, 0};
    const char *utf8 = s.UTF8String;
    size_t len = strlen(utf8);
    if (len > 15) len = 15;
    uint8_t bytes[16] = {0};
    memcpy(bytes, utf8, len);
    memcpy(&out.w0, bytes, 8);
    memcpy(&out.w1, bytes + 8, 7);
    out.w1 |= (0xEULL << 60) | ((uint64_t)len << 56);
    return out;
}

static NSString *STFVDecodeSwiftString(STSwiftStringWords s) {
    static STBridgeToObjCFn bridgeToObjC;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bridgeToObjC = (STBridgeToObjCFn)dlsym(
            RTLD_DEFAULT,
            "$sSS10FoundationE19_bridgeToObjectiveCSo8NSStringCyF");
    });
    if (bridgeToObjC) {
        @try {
            NSString *str = bridgeToObjC(s.w0, s.w1);
            if ([str isKindOfClass:NSString.class])
                return [str copy];
        } @catch (__unused NSException *e) {}
        return nil;
    }
    if ((s.w1 >> 60) == 0xE) { // small string
        NSUInteger len = (s.w1 >> 56) & 0xF;
        if (len > 15) return nil;
        uint8_t bytes[16] = {0};
        memcpy(bytes, &s.w0, 8);
        uint64_t tail = s.w1 & 0x00FFFFFFFFFFFFFFULL;
        memcpy(bytes + 8, &tail, 7);
        return [[NSString alloc] initWithBytes:bytes length:len
                                      encoding:NSUTF8StringEncoding];
    }
    if ((s.w0 >> 48) == 0x1000 && (s.w1 >> 63)) { // immortal 字面量
        NSUInteger len = s.w0 & 0xFFFFFFFFFFFFULL;
        const char *ptr =
            (const char *)((s.w1 & 0x7FFFFFFFFFFFFFFFULL) + 0x20);
        if (!len || len > 128 || !ptr) return nil;
        for (NSUInteger i = 0; i < len; i++)
            if (ptr[i] < 0x20 || ptr[i] > 0x7E) return nil;
        return [[NSString alloc] initWithBytes:ptr length:len
                                      encoding:NSUTF8StringEncoding];
    }
    return nil;
}

static BOOL STFVArraySanity(void *buffer, uint64_t *countOut) {
    if (!buffer || ((uintptr_t)buffer & 0x7)) return NO;
    uint64_t *words = buffer;
    uint64_t count = words[2];
    uint64_t capWord = words[3];
    if (count > 500 || (capWord & 1) || (capWord >> 1) < count ||
        (capWord >> 1) > 1000)
        return NO;
    if (countOut) *countOut = count;
    return YES;
}

// ---- 弧形格子登记 + 滑选松手触发 ----
// 容器 hitTest 恒 nil（反编译 0x591a8 mov x0,#0），格子点按
// 手势吃不到触摸；触发靠 sendEvent 观察落点。cellForItem
// 登记每个格子（弱引用）及工具下标（原生=-1），松手时找
// 最近的真可见格子：是咱们的才触发，是原生的不抢。
static const void *kSTFVCellToolIndexKey = &kSTFVCellToolIndexKey;
static NSHashTable<UICollectionViewCell *> *STFVCellRegistry(void) {
    static NSHashTable<UICollectionViewCell *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

static BOOL STFVViewReallyVisible(UIView *view) {
    for (UIView *v = view; v && ![v isKindOfClass:UIWindow.class];
         v = v.superview)
        if (v.hidden || v.alpha <= 0.05) return NO;
    return view.window != nil;
}

// 落点最近的真可见格子；point 为触摸所在窗口坐标。
static UICollectionViewCell *STFVNearestCell(CGPoint point,
                                             UIWindow *window,
                                             CGFloat *distOut) {
    UICollectionViewCell *best = nil;
    CGFloat bestDist = 1e9;
    for (UICollectionViewCell *cell in STFVCellRegistry().allObjects) {
        if (!STFVViewReallyVisible(cell)) continue;
        CGPoint center = [cell.superview convertPoint:cell.center
                                               toView:cell.window];
        if (!CGRectContainsPoint(
                CGRectInset(cell.window.bounds, -20, -20), center))
            continue;
        CGPoint p = window && window != cell.window
            ? [cell.window convertPoint:point fromWindow:window]
            : point;
        CGFloat d = hypot(center.x - p.x, center.y - p.y);
        if (d < bestDist) { bestDist = d; best = cell; }
    }
    if (distOut) *distOut = bestDist;
    return best;
}

static void STFVResetCellScales(void) {
    for (UICollectionViewCell *cell in STFVCellRegistry().allObjects) {
        NSNumber *boxed = objc_getAssociatedObject(
            cell, kSTFVCellToolIndexKey);
        if (boxed && boxed.integerValue >= 0 &&
            !CGAffineTransformIsIdentity(cell.transform))
            cell.transform = CGAffineTransformIdentity;
    }
}

static void STFVSyncAllTerraces(void);
static void STFVTouchEvent(UITouch *touch, CGPoint point,
                            UIWindow *window) {
    switch (touch.phase) {
        case UITouchPhaseBegan:
            // 呼出多半只动画预建格子、不再问数据源，同步钩
            // 没机会跑（#427 添加了呼出不显示）：按下悬浮球
            // 这一刻主动同步所有工具弧并 reload 对齐，弧摊开
            // 前咱们格子就在。节流在同步函数内。
            STFVSyncAllTerraces();
            // 弧摊开动画中 reload 可能被吞：摊开后补两轮同步
            // （节流 0.5s，延后轮次绕开节流窗口）。
            for (NSNumber *delay in @[@0.55, @1.1]) {
                dispatch_after(dispatch_time(
                    DISPATCH_TIME_NOW,
                    (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    STFVSyncAllTerraces();
                });
            }
            break;
        case UITouchPhaseMoved: {
            static CFTimeInterval lastMove = 0;
            CFTimeInterval nowMove = CACurrentMediaTime();
            if (nowMove - lastMove < 0.05) return;
            lastMove = nowMove;
            CGFloat dist = 1e9;
            UICollectionViewCell *cell =
                STFVNearestCell(point, window, &dist);
            NSNumber *boxed = cell ? objc_getAssociatedObject(
                cell, kSTFVCellToolIndexKey) : nil;
            STFVResetCellScales();
            // 滑到咱们格子上放大高亮（它原生高亮若也放大，
            // 两边同口径不冲突；松手/滑走复位）。
            if (cell && boxed.integerValue >= 0 && dist < 56)
                cell.transform =
                    CGAffineTransformMakeScale(1.25, 1.25);
            break;
        }
        case UITouchPhaseEnded: {
            CGFloat dist = 1e9;
            UICollectionViewCell *cell =
                STFVNearestCell(point, window, &dist);
            NSNumber *boxed = cell ? objc_getAssociatedObject(
                cell, kSTFVCellToolIndexKey) : nil;
            STFVResetCellScales();
            if (cell && boxed.integerValue >= 0 && dist < 56) {
                NSLog(@"[ScreenshotTools] floatingView arc tool "
                      @"trigger index=%ld dist=%.0f",
                      (long)boxed.integerValue, dist);
                STFVToolRun(boxed.integerValue);
            }
            break;
        }
        case UITouchPhaseCancelled:
            STFVResetCellScales();
            break;
        default: break;
    }
}

// ---- 往工具弧 arcList 追加咱们元素 ----
// 每个工具弧 terrace 都塞（隐藏层塞了不露面）；应用弧
// （元素 isImg 全 0）不碰。arcList 被它重建（呼出刷新）时
// 咱们元素不在里面，下一次数据源查询即补回；已选名单变了
// 就重建 arcList（原生元素原样保留、咱们的按新名单追加）。

static ptrdiff_t STFVIvarOffset(Class cls, NSString *name) {
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    ptrdiff_t off = -1;
    for (unsigned int i = 0; i < count; i++)
        if ([@(ivar_getName(ivars[i])) isEqualToString:name])
            off = ivar_getOffset(ivars[i]);
    free(ivars);
    return off;
}

// 释放一个咱们元素的持有字段（icon + 两个 String）；
// small/immortal string 无堆对象不释放，bridged 才释放 w1。
static void STFVReleaseArcElement(uint8_t *elem) {
    id icon = (__bridge id)*(void **)(elem + 0);
    if (icon) CFRelease((__bridge CFTypeRef)icon);
    STSwiftReleaseFn bridgeRelease = (STSwiftReleaseFn)dlsym(
        RTLD_DEFAULT, "swift_bridgeObjectRelease");
    if (!bridgeRelease) return;
    for (int off = 8; off <= 24; off += 16) {
        STSwiftStringWords s = *(STSwiftStringWords *)(elem + off);
        if (s.w1 && (s.w1 >> 60) != 0xE && !(s.w1 >> 63))
            bridgeRelease((void *)s.w1);
    }
}

// 确保 terrace 的 arcList = 原生元素 + 已选咱们工具。
// 返回是否工具弧（应用弧/空列表/校验不过返回 NO，不改动）。
static BOOL STFVSyncArcList(id terrace) {
    Class cls = [terrace class];
    static ptrdiff_t offArcList = -2, offLevel = -2;
    if (offArcList == -2) {
        offArcList = STFVIvarOffset(cls, @"arcList");
        offLevel = STFVIvarOffset(cls, @"levelNum");
    }
    if (offArcList <= 0 || offArcList > 4096) return NO;
    uint8_t *base = (__bridge void *)terrace;
    void **listPtr = (void **)(base + offArcList);
    uint64_t count = 0;
    if (!STFVArraySanity(*listPtr, &count) || !count) return NO;
    void *metadata = *(void **)*listPtr;
    if (!metadata || ((uintptr_t)metadata & 0x7)) return NO;
    NSArray<NSString *> *arcSymbols = STFVArcSymbolNames();
    // 分拣原生/咱们元素；原生全是应用（isImg=0）则不是工具弧。
    NSMutableArray<NSNumber *> *nativeIdx = [NSMutableArray array];
    NSMutableArray<NSNumber *> *ourIdx = [NSMutableArray array];
    BOOL hasNativeTool = NO;
    double nativeSize = 0;
    for (uint64_t e = 0; e < count; e++) {
        uint8_t *elem = (uint8_t *)*listPtr + 0x20 + e * 56;
        NSString *iconName = STFVDecodeSwiftString(
            *(STSwiftStringWords *)(elem + 8));
        NSUInteger idx = iconName
            ? [arcSymbols indexOfObject:iconName] : NSNotFound;
        BOOL isImg = elem[48] != 0;
        if (idx != NSNotFound && isImg) {
            [ourIdx addObject:@(idx)];
        } else {
            [nativeIdx addObject:@(e)];
            if (isImg) {
                hasNativeTool = YES;
                double sz = *(double *)(elem + 40);
                if (sz > 0 && sz < 500) nativeSize = sz;
            }
        }
    }
    if (!hasNativeTool) return NO;
    // 每个工具弧都塞，不再只认第一个被问到的 terrace：
    // 它预建多层工具弧（level 1~3），隐藏层先被问数量时
    // 旧逻辑把名额锁给隐藏层，主人看见的那层永远不显示
    // （#426 添加了呼出不显示）。隐藏层塞了也不露面。
    NSArray<NSNumber *> *desired = STFVSelectedToolIndexes();
    long long levelNow = offLevel > 0 && offLevel <= 4096
        ? *(long long *)(base + offLevel) : -1;
    static CFTimeInterval lastDiag = 0;
    CFTimeInterval nowDiag = CACurrentMediaTime();
    if (nowDiag - lastDiag > 2) {
        lastDiag = nowDiag;
        NSLog(@"[ScreenshotTools] floatingView arc sync "
              @"level=%lld native=%lu ours=%lu desired=%lu",
              levelNow, (unsigned long)nativeIdx.count,
              (unsigned long)ourIdx.count,
              (unsigned long)desired.count);
    }
    if ([ourIdx isEqualToArray:desired]) return YES;
    STSwiftAllocObjectFn allocObject = (STSwiftAllocObjectFn)dlsym(
        RTLD_DEFAULT, "swift_allocObject");
    STSwiftReleaseFn swiftRelease = (STSwiftReleaseFn)dlsym(
        RTLD_DEFAULT, "swift_release");
    STBridgeStringFn bridgeString = (STBridgeStringFn)dlsym(
        RTLD_DEFAULT,
        "$sSS10FoundationE36_unconditionallyBridgeFromObjectiveC"
        "ySSSo8NSStringCSgFZ");
    if (!allocObject || !swiftRelease || !bridgeString) return YES;
    uint64_t newCount = nativeIdx.count + desired.count;
    uint64_t newCap = newCount + 4;
    void *fresh = allocObject(metadata, 0x20 + newCap * 56, 7);
    if (!fresh) return YES;
    uint64_t *words = fresh;
    words[2] = newCount;
    words[3] = newCap << 1;
    uint64_t w = 0;
    for (NSNumber *num in nativeIdx) {
        memmove((uint8_t *)fresh + 0x20 + w * 56,
                (uint8_t *)*listPtr + 0x20 +
                    num.unsignedLongLongValue * 56, 56);
        w++;
    }
    for (NSNumber *num in desired) {
        NSInteger i = num.integerValue;
        uint8_t *elem = (uint8_t *)fresh + 0x20 + w * 56;
        memset(elem, 0, 56);
        UIImage *icon = [UIImage systemImageNamed:arcSymbols[i]];
        if (!icon)
            icon = [UIImage systemImageNamed:@"barcode.viewfinder"];
        *(void **)(elem + 0) =
            icon ? (__bridge_retained void *)icon : NULL;
        *(STSwiftStringWords *)(elem + 8) =
            bridgeString(arcSymbols[i]);
        *(STSwiftStringWords *)(elem + 24) = STFVSmallString(@"");
        *(double *)(elem + 40) = nativeSize;
        elem[48] = 1; // isImg：工具支，systemImageNamed(iconName)
        w++;
    }
    // 旧 buffer 里咱们元素的所有权不转移，逐个释放；
    // 原生元素整包转移，旧壳 count 置 0 后只释放自身。
    for (uint64_t e = 0; e < count; e++) {
        uint8_t *elem = (uint8_t *)*listPtr + 0x20 + e * 56;
        NSString *iconName = STFVDecodeSwiftString(
            *(STSwiftStringWords *)(elem + 8));
        if (iconName && [arcSymbols containsObject:iconName] &&
            elem[48])
            STFVReleaseArcElement(elem);
    }
    ((uint64_t *)*listPtr)[2] = 0;
    swiftRelease(*listPtr);
    *listPtr = fresh;
    long long level = offLevel > 0 && offLevel <= 4096
        ? *(long long *)(base + offLevel) : -1;
    NSLog(@"[ScreenshotTools] floatingView arc in-arc "
          @"native=%lu ours=%lu level=%lld",
          (unsigned long)nativeIdx.count,
          (unsigned long)desired.count, level);
    return YES;
}

// ---- 主动同步：不等数据源被问 ----
// 呼出弧形时它只动画预建格子（容器 transform/alpha），
// collectionView 不 reload 就不问 numberOfItems，terrace 帧
// 不变也不走 layoutSubviews——三个同步钩一个都不触发，
// arcList 里永远只有原生工具（#427 排序页已添加、呼出不
// 显示）。改主动找 terrace 实例同步：触摸按下、它偏好
// didChange、装钩后各扫一轮，同步后与 collectionView 缓存
// 数量对不上就 reloadData 对齐。实例弱注册表缓存，扫过
// 一次后只认注册表，全死光才重扫，免每次触摸遍历窗口树。
static NSHashTable *STFVTerraceRegistry(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

static void STFVCollectTerraces(UIView *view, Class cls,
                                NSMutableArray *out) {
    if ([view isKindOfClass:cls]) [out addObject:view];
    // terrace 本身可能不在视图树里（只把它的 collectionView
    // 挂进容器）：从 collectionView 的 dataSource 反找，
    // 免扫不到实例、同步永远没对象、呼出不显示。
    if ([view isKindOfClass:UICollectionView.class]) {
        id ds = ((UICollectionView *)view).dataSource;
        if ([ds isKindOfClass:cls] && ![out containsObject:ds])
            [out addObject:ds];
    }
    for (UIView *sub in view.subviews)
        STFVCollectTerraces(sub, cls, out);
}

static void STFVSyncAllTerraces(void) {
    static CFTimeInterval lastSync = 0;
    CFTimeInterval nowSync = CACurrentMediaTime();
    if (nowSync - lastSync < 0.5) return;
    lastSync = nowSync;
    @try {
        Class cls = NSClassFromString(
            @"_TtC12floatingView16FVArcTerraceItem");
        if (!cls)
            cls = NSClassFromString(
                @"floatingView.FVArcTerraceItem");
        if (!cls) return;
        NSMutableArray *terraces = [NSMutableArray array];
        for (id terrace in STFVTerraceRegistry().allObjects)
            if ([terrace isKindOfClass:cls])
                [terraces addObject:terrace];
        if (!terraces.count) {
            for (UIWindow *window in
                 UIApplication.sharedApplication.windows)
                STFVCollectTerraces(window, cls, terraces);
            for (id terrace in terraces)
                [STFVTerraceRegistry() addObject:terrace];
        }
        if (!terraces.count) return;
        // 注册表里的实例可能已失效/不是当前呼出那层：先试同步，
        // 一个都没同步成才重扫窗口树补新实例。
        BOOL anySync = NO;
        for (id terrace in terraces)
            if (STFVSyncArcList(terrace)) anySync = YES;
        if (!anySync) {
            NSMutableArray *found = [NSMutableArray array];
            for (UIWindow *window in
                 UIApplication.sharedApplication.windows)
                STFVCollectTerraces(window, cls, found);
            for (id terrace in found) {
                [STFVTerraceRegistry() addObject:terrace];
                if (![terraces containsObject:terrace])
                    [terraces addObject:terrace];
            }
        }
        ptrdiff_t offCV = STFVIvarOffset(cls, @"collectionView");
        ptrdiff_t offList = STFVIvarOffset(cls, @"arcList");
        NSUInteger synced = 0;
        for (id terrace in terraces) {
            if (!STFVSyncArcList(terrace)) continue;
            synced++;
            if (offCV <= 0 || offCV > 4096 ||
                offList <= 0 || offList > 4096)
                continue;
            id cv = *(id __unsafe_unretained *)
                ((__bridge void *)terrace + offCV);
            void *list = *(void **)
                ((__bridge void *)terrace + offList);
            uint64_t count = 0;
            if (![cv isKindOfClass:UICollectionView.class] ||
                !STFVArraySanity(list, &count))
                continue;
            UICollectionView *collection = cv;
            // 不只数量对不上才 reload：布局 attributes 可能按
            // 原生数量缓存，数量对上也不排咱们格子。同步成功
            // 就强制 reload+失效布局（同步本身有 0.5s 节流）。
            if ([collection numberOfSections] > 0) {
                [collection reloadData];
                [collection.collectionViewLayout
                    invalidateLayout];
            }
            (void)count;
        }
        static CFTimeInterval lastDiag = 0;
        if (nowSync - lastDiag > 2) {
            lastDiag = nowSync;
            NSLog(@"[ScreenshotTools] floatingView arc "
                  @"sync-all terraces=%lu synced=%lu desired=%lu",
                  (unsigned long)terraces.count,
                  (unsigned long)synced,
                  (unsigned long)STFVSelectedToolIndexes().count);
        }
    } @catch (__unused NSException *e) {}
}

static void STFVPrefsChanged(CFNotificationCenterRef center,
                             void *observer, CFStringRef name,
                             const void *object,
                             CFDictionaryRef info) {
    // 它保存排序后发 didChange 并重建 arcList（只认原生）；
    // 延后半秒等它重建完再主动同步补回咱们的。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STFVSyncAllTerraces();
    });
}

// 类自己没重写的方法不能直接 MSHookMessageEx：ElleKit/substrate
// 对继承方法可能挂到父类或挂不上。自己没实现就 class_addMethod
// 只加到这个类，原实现取父类的。
static BOOL STFVHookMethod(Class cls, SEL sel, IMP hook, IMP *orig) {
    if (!cls || !sel || !hook) return NO;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL own = NO;
    for (unsigned int i = 0; i < count; i++)
        if (method_getName(methods[i]) == sel) own = YES;
    free(methods);
    if (own) {
        MSHookMessageEx(cls, sel, hook, orig);
        return YES;
    }
    Method inherited = class_getInstanceMethod(cls, sel);
    if (!inherited) return NO;
    if (orig) *orig = method_getImplementation(inherited);
    return class_addMethod(cls, sel, hook,
                           method_getTypeEncoding(inherited));
}

// 弧数据源两钩（反编译 imp 0x53c04/0x53f44）：数量查询前先
// 同步 arcList（追加咱们元素），原实现返回的即含咱们的数量，
// 布局按此沿弧排开；格子查询走原实现（真 FVArcItem、只
// 图标），咱们只登记格子下标供松手落点判定。
static NSInteger (*STFVOrigTerraceCount)(id, SEL, id, NSInteger);
static id (*STFVOrigTerraceCell)(id, SEL, id, id);
static NSInteger STFVHookTerraceCount(id self, SEL _cmd,
                                      id collectionView,
                                      NSInteger section) {
    if (section == 0) {
        @try {
            [STFVTerraceRegistry() addObject:self];
            STFVSyncArcList(self);
        } @catch (__unused NSException *e) {}
    }
    return STFVOrigTerraceCount(self, _cmd, collectionView, section);
}
static id STFVHookTerraceCell(id self, SEL _cmd,
                              id collectionView, id indexPath) {
    id cell = STFVOrigTerraceCell(self, _cmd, collectionView,
                                  indexPath);
    @try {
        if ([cell isKindOfClass:UICollectionViewCell.class]) {
            // 按 arcList 同位置元素认咱们格子（iconName 符号名）。
            NSInteger toolIndex = -1;
            Class cls = [self class];
            ptrdiff_t off = STFVIvarOffset(cls, @"arcList");
            if (off > 0 && off <= 4096) {
                void *list = *(void **)((__bridge void *)self + off);
                uint64_t count = 0;
                NSInteger item = [(NSIndexPath *)indexPath item];
                if (STFVArraySanity(list, &count) && item >= 0 &&
                    (uint64_t)item < count) {
                    uint8_t *elem =
                        (uint8_t *)list + 0x20 + item * 56;
                    NSString *iconName = STFVDecodeSwiftString(
                        *(STSwiftStringWords *)(elem + 8));
                    NSUInteger idx = iconName
                        ? [STFVArcSymbolNames()
                              indexOfObject:iconName]
                        : NSNotFound;
                    if (idx != NSNotFound && elem[48])
                        toolIndex = (NSInteger)idx;
                }
            }
            objc_setAssociatedObject(cell, kSTFVCellToolIndexKey,
                                     @(toolIndex),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (toolIndex >= 0)
                ((UICollectionViewCell *)cell).accessibilityLabel =
                    STFVToolNames()[toolIndex];
            [STFVCellRegistry() addObject:cell];
        }
    } @catch (__unused NSException *e) {}
    return cell;
}
// 呼出时它可能先 reload（数量按原生算好）再重建 arcList，
// 之后不再问数量，咱们追加了也排不进布局。layoutSubviews
// 是呼出必经：同步 arcList 后若与 collectionView 缓存数量
// 对不上，异步 reload 一次对齐（reload 后数量一致不循环）。
static void (*STFVOrigTerraceLayout)(id, SEL);
static void STFVHookTerraceLayout(id self, SEL _cmd) {
    if (STFVOrigTerraceLayout)
        STFVOrigTerraceLayout(self, _cmd);
    @try {
        if (!STFVSyncArcList(self)) return;
        ptrdiff_t offCV = STFVIvarOffset([self class],
                                         @"collectionView");
        ptrdiff_t offList = STFVIvarOffset([self class],
                                           @"arcList");
        if (offCV <= 0 || offCV > 4096 ||
            offList <= 0 || offList > 4096)
            return;
        id cv = *(id __unsafe_unretained *)
            ((__bridge void *)self + offCV);
        void *list = *(void **)((__bridge void *)self + offList);
        uint64_t count = 0;
        if (![cv isKindOfClass:UICollectionView.class] ||
            !STFVArraySanity(list, &count))
            return;
        UICollectionView *collection = cv;
        if ([collection numberOfSections] > 0 &&
            [collection numberOfItemsInSection:0] !=
                (NSInteger)count) {
            __weak UICollectionView *weakCV = collection;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakCV reloadData];
            });
        }
    } @catch (__unused NSException *e) {}
}

static void STInstallFloatingViewTools(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class terraceCls =
        NSClassFromString(@"_TtC12floatingView16FVArcTerraceItem");
    if (!terraceCls)
        terraceCls =
            NSClassFromString(@"floatingView.FVArcTerraceItem");
    if (!terraceCls) return; // 没装 floatingView：调用方延时重试
    installed = YES;
    STFVHookMethod(terraceCls,
        @selector(collectionView:numberOfItemsInSection:),
        (IMP)STFVHookTerraceCount,
        (IMP *)&STFVOrigTerraceCount);
    STFVHookMethod(terraceCls,
        @selector(collectionView:cellForItemAtIndexPath:),
        (IMP)STFVHookTerraceCell,
        (IMP *)&STFVOrigTerraceCell);
    STFVHookMethod(terraceCls, @selector(layoutSubviews),
        (IMP)STFVHookTerraceLayout,
        (IMP *)&STFVOrigTerraceLayout);
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        STFVPrefsChanged,
        CFSTR("com.be-huge.floating-view-prefs-didChange"),
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    // terrace 可能在装钩前就预建好：延后扫一轮主动同步。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STFVSyncAllTerraces();
    });
    NSLog(@"[ScreenshotTools] floatingView arc tools hooked");
}

// ---- 设置进程：把八个工具塞进 floatingView「arc工具栏排序」----
// SortToolsVC 的 pendingTools/selectedTools 是 Swift [FVToolsInfo]，
// 元素步长 56：+0 icon(UIImage?) +8 iconName +24 iconTitle
// +40 iconSubtitle（后三者 Swift String 16 字节）。数组 buffer：
// +0 metadata +8 refcount +16 count +24 capacity<<1，元素自 +32。
// 追加照它自己的扩容口径：swift_allocObject 新 buffer（metadata
// 借现有非空数组的）、memmove 旧元素、旧 buffer count 置 0 后
// swift_release（不逐个释放元素，所有权整包转移）。新元素 icon
// +1、iconName 走 small string、title/subtitle 走 Foundation
// bridge 转 Swift String（+1）。任一校验不过就整包放弃不改，
// 设置页照它原样显示，绝不硬塞错位。
static BOOL STFVAppendTools(void **arrayPtr, void *metadata,
                            NSArray<NSNumber *> *toolIndexes,
                            STSwiftAllocObjectFn allocObject,
                            STSwiftReleaseFn swiftRelease,
                            STBridgeStringFn bridgeString) {
    if (!toolIndexes.count) return YES;
    void *old = *arrayPtr;
    uint64_t count = 0;
    if (!STFVArraySanity(old, &count) || !metadata) return NO;
    uint64_t newCap = count + toolIndexes.count + 4;
    void *fresh = allocObject(metadata, 0x20 + newCap * 56, 7);
    if (!fresh) return NO;
    uint64_t *words = fresh;
    words[2] = count + toolIndexes.count;
    words[3] = newCap << 1;
    memmove((uint8_t *)fresh + 0x20, (uint8_t *)old + 0x20,
            count * 56);
    NSArray<NSString *> *ids = STFVToolIDs();
    NSArray<NSString *> *names = STFVToolNames();
    NSArray<NSString *> *subtitles = STFVToolSubtitles();
    NSArray<NSString *> *symbols = STFVToolSymbolNames();
    for (NSUInteger k = 0; k < toolIndexes.count; k++) {
        NSInteger i = toolIndexes[k].integerValue;
        uint8_t *elem =
            (uint8_t *)fresh + 0x20 + (count + k) * 56;
        UIImage *icon = [UIImage systemImageNamed:symbols[i]];
        if (!icon) icon = [UIImage systemImageNamed:@"qrcode.viewfinder"];
        *(void **)(elem + 0) =
            icon ? (__bridge_retained void *)icon : NULL;
        *(STSwiftStringWords *)(elem + 8) = STFVSmallString(ids[i]);
        *(STSwiftStringWords *)(elem + 24) = bridgeString(names[i]);
        *(STSwiftStringWords *)(elem + 40) = bridgeString(subtitles[i]);
    }
    ((uint64_t *)old)[2] = 0; // 元素所有权整包转走，旧壳只释放自身
    swiftRelease(old);
    *arrayPtr = fresh;
    return YES;
}

static void STFVInjectSortTools(id vc, BOOL reload) {
    Class cls = [vc class];
    unsigned int ivarCount = 0;
    Ivar *ivars = class_copyIvarList(cls, &ivarCount);
    if (!ivars) return;
    ptrdiff_t offPending = -1, offSelected = -1, offPlistKey = -1;
    ptrdiff_t offAll = -1;
    for (unsigned int i = 0; i < ivarCount; i++) {
        NSString *name = @(ivar_getName(ivars[i]));
        if ([name isEqualToString:@"pendingTools"])
            offPending = ivar_getOffset(ivars[i]);
        else if ([name isEqualToString:@"selectedTools"])
            offSelected = ivar_getOffset(ivars[i]);
        else if ([name isEqualToString:@"plistKey"])
            offPlistKey = ivar_getOffset(ivars[i]);
        else if ([name isEqualToString:@"allTools"])
            offAll = ivar_getOffset(ivars[i]);
    }
    free(ivars);
    // Swift ivar 偏移含父类 UITableViewController 尺寸，可超
    // 512（#419 上限 512 可能直接误杀）；放宽到 4096 仍防野值。
    if (offPending <= 0 || offSelected <= 0 || offPlistKey <= 0 ||
        offPending > 4096 || offSelected > 4096 ||
        offPlistKey > 4096)
        return;
    uint8_t *base = (__bridge void *)vc;
    STSwiftStringWords plistKey =
        *(STSwiftStringWords *)(base + offPlistKey);
    NSString *plistKeyStr = STFVDecodeSwiftString(plistKey);
    NSString *title = [vc respondsToSelector:@selector(title)]
        ? [vc title] : nil;
    // 只进 arc 工具排序页（标题 arc工具栏排序）；三屏工具栏
    // 排序同类不同页不塞。plistKey 真值捕获存自家偏好，
    // SpringBoard 按真键读已选名单。
    BOOL isArcPage =
        [title.lowercaseString containsString:@"arc"] ||
        [plistKeyStr.lowercaseString containsString:@"arc"] ||
        [plistKeyStr isEqualToString:@"SortToolsVC"];
    if (!isArcPage) {
        static BOOL loggedSkip = NO;
        if (!loggedSkip) {
            loggedSkip = YES;
            NSLog(@"[ScreenshotTools] floatingView sort skip "
                  @"title=%@ plistKey=%@", title, plistKeyStr);
        }
        return;
    }
    if (plistKeyStr.length) {
        static NSString *capturedKey;
        if (![capturedKey isEqualToString:plistKeyStr]) {
            capturedKey = [plistKeyStr copy];
            CFPreferencesSetAppValue(
                CFSTR("STFVSsortPlistKey"),
                (__bridge CFStringRef)plistKeyStr, ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
        }
    }
    void **pendingPtr = (void **)(base + offPending);
    void **selectedPtr = (void **)(base + offSelected);
    uint64_t pendingCount = 0, selectedCount = 0;
    if (!STFVArraySanity(*pendingPtr, &pendingCount) ||
        !STFVArraySanity(*selectedPtr, &selectedCount))
        return;
    // metadata 借非空数组的；两边都空（它工具没加载）放弃。
    void *metadata = pendingCount ? *(void **)*pendingPtr
                     : selectedCount ? *(void **)*selectedPtr : NULL;
    if (!metadata || ((uintptr_t)metadata & 0x7)) return;
    // 校验首个现有元素长得像 FVToolsInfo 再动手。
    if (pendingCount) {
        uint8_t *elem = (uint8_t *)*pendingPtr + 0x20;
        id icon = (__bridge id)*(void **)elem;
        if (icon && ![icon isKindOfClass:UIImage.class]) return;
        if (!STFVDecodeSwiftString(
                *(STSwiftStringWords *)(elem + 8)))
            return;
    }
    STSwiftAllocObjectFn allocObject = (STSwiftAllocObjectFn)dlsym(
        RTLD_DEFAULT, "swift_allocObject");
    STSwiftReleaseFn swiftRelease = (STSwiftReleaseFn)dlsym(
        RTLD_DEFAULT, "swift_release");
    STBridgeStringFn bridgeString = (STBridgeStringFn)dlsym(
        RTLD_DEFAULT,
        "$sSS10FoundationE36_unconditionallyBridgeFromObjectiveC"
        "ySSSo8NSStringCSgFZ");
    if (!allocObject || !swiftRelease || !bridgeString) return;
    // 已塞过的不重复塞（loadView 重入/页面重建）。
    NSArray<NSString *> *ids = STFVToolIDs();
    NSMutableSet<NSString *> *present = [NSMutableSet set];
    void *buffers[2] = {*pendingPtr, *selectedPtr};
    uint64_t counts[2] = {pendingCount, selectedCount};
    for (int b = 0; b < 2; b++) {
        for (uint64_t e = 0; e < counts[b]; e++) {
            uint8_t *elem = (uint8_t *)buffers[b] + 0x20 + e * 56;
            NSString *iconName = STFVDecodeSwiftString(
                *(STSwiftStringWords *)(elem + 8));
            if (iconName && [ids containsObject:iconName])
                [present addObject:iconName];
        }
    }
    // 空占位修复：它按已保存名单重建 selected 时，st_* 不在
    // allTools 写死名单里，造的是 icon=nil、title/subtitle 空
    // 的占位元素（cell 直读字段，反编译实证无字典查表）——
    // 照片里八行只有拖动手柄就是这么来的。只认 iconName 的
    // 「已塞过」检测会跳过占位，名称图标永远不显示。原地
    // 补齐空字段；allTools 也塞一份，之后重建查得到全信息。
    {
        NSArray<NSString *> *names = STFVToolNames();
        NSArray<NSString *> *subtitles = STFVToolSubtitles();
        NSArray<NSString *> *symbols = STFVToolSymbolNames();
        STSwiftReleaseFn bridgeRelease = (STSwiftReleaseFn)dlsym(
            RTLD_DEFAULT, "swift_bridgeObjectRelease");
        BOOL repaired = NO;
        for (int b = 0; b < 2; b++) {
            for (uint64_t e = 0; e < counts[b]; e++) {
                uint8_t *elem =
                    (uint8_t *)buffers[b] + 0x20 + e * 56;
                NSString *iconName = STFVDecodeSwiftString(
                    *(STSwiftStringWords *)(elem + 8));
                NSUInteger idx = iconName
                    ? [ids indexOfObject:iconName] : NSNotFound;
                if (idx == NSNotFound) continue;
                if (!*(void **)elem) {
                    UIImage *icon =
                        [UIImage systemImageNamed:symbols[idx]];
                    if (!icon)
                        icon = [UIImage
                            systemImageNamed:@"qrcode.viewfinder"];
                    if (icon) {
                        *(void **)elem =
                            (__bridge_retained void *)icon;
                        repaired = YES;
                    }
                }
                NSString *title = STFVDecodeSwiftString(
                    *(STSwiftStringWords *)(elem + 24));
                if (!title.length) {
                    STSwiftStringWords oldTitle =
                        *(STSwiftStringWords *)(elem + 24);
                    *(STSwiftStringWords *)(elem + 24) =
                        bridgeString(names[idx]);
                    if (bridgeRelease && oldTitle.w1)
                        bridgeRelease((void *)oldTitle.w1);
                    repaired = YES;
                }
                NSString *subtitle = STFVDecodeSwiftString(
                    *(STSwiftStringWords *)(elem + 40));
                if (!subtitle.length) {
                    STSwiftStringWords oldSub =
                        *(STSwiftStringWords *)(elem + 40);
                    *(STSwiftStringWords *)(elem + 40) =
                        bridgeString(subtitles[idx]);
                    if (bridgeRelease && oldSub.w1)
                        bridgeRelease((void *)oldSub.w1);
                    repaired = YES;
                }
            }
        }
        if (offAll > 0 && offAll <= 4096) {
            void **allPtr = (void **)(base + offAll);
            uint64_t allCount = 0;
            if (STFVArraySanity(*allPtr, &allCount)) {
                NSMutableSet<NSString *> *inAll =
                    [NSMutableSet set];
                for (uint64_t e = 0; e < allCount; e++) {
                    uint8_t *elem =
                        (uint8_t *)*allPtr + 0x20 + e * 56;
                    NSString *iconName = STFVDecodeSwiftString(
                        *(STSwiftStringWords *)(elem + 8));
                    if (iconName && [ids containsObject:iconName])
                        [inAll addObject:iconName];
                }
                NSMutableArray<NSNumber *> *toAll =
                    [NSMutableArray array];
                for (NSUInteger i = 0; i < ids.count; i++)
                    if (![inAll containsObject:ids[i]])
                        [toAll addObject:@(i)];
                if (toAll.count)
                    STFVAppendTools(allPtr, metadata, toAll,
                                    allocObject, swiftRelease,
                                    bridgeString);
            }
        }
        if (repaired && reload &&
            [vc respondsToSelector:@selector(tableView)])
            [[vc tableView] reloadData];
    }
    if (present.count == ids.count) {
        static BOOL offeredWritten;
        if (!offeredWritten) {
            offeredWritten = YES;
            CFPreferencesSetAppValue(CFSTR("STFVSsortOffered"),
                                     kCFBooleanTrue, ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
        }
        return;
    }
    // 已保存名单里的进「已选择」（按保存顺序），其余进「待选择」。
    // 默认待选择：首次注入不替主人选，主人拖选并保存后才显示。
    NSArray<NSString *> *saved = STFVSavedSortNames();
    NSMutableArray<NSNumber *> *toSelected = [NSMutableArray array];
    NSMutableArray<NSNumber *> *toPending = [NSMutableArray array];
    for (NSString *name in saved) {
        NSUInteger idx = [ids indexOfObject:name];
        if (idx != NSNotFound && ![present containsObject:name] &&
            ![toSelected containsObject:@(idx)])
            [toSelected addObject:@(idx)];
    }
    for (NSUInteger i = 0; i < ids.count; i++)
        if (![present containsObject:ids[i]] &&
            ![toSelected containsObject:@(i)])
            [toPending addObject:@(i)];
    BOOL okSelected = STFVAppendTools(selectedPtr, metadata, toSelected,
                                      allocObject, swiftRelease,
                                      bridgeString);
    BOOL okPending = STFVAppendTools(pendingPtr, metadata, toPending,
                                     allocObject, swiftRelease,
                                     bridgeString);
    if (!okSelected && !okPending) return;
    CFPreferencesSetAppValue(CFSTR("STFVSsortOffered"),
                             kCFBooleanTrue, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (reload && [vc respondsToSelector:@selector(tableView)]) {
        UITableView *table = [vc tableView];
        [table reloadData];
    }
    NSLog(@"[ScreenshotTools] floatingView sort tools injected "
          @"selected=%lu pending=%lu",
          (unsigned long)toSelected.count,
          (unsigned long)toPending.count);
}

static void (*STFVOrigSortLoadView)(id, SEL);
static void STFVHookSortLoadView(id self, SEL _cmd) {
    STFVOrigSortLoadView(self, _cmd);
    @try { STFVInjectSortTools(self, YES); }
    @catch (__unused NSException *e) {}
}
static void (*STFVOrigSortViewWillAppear)(id, SEL, BOOL);
static void STFVHookSortViewWillAppear(id self, SEL _cmd,
                                       BOOL animated) {
    STFVOrigSortViewWillAppear(self, _cmd, animated);
    @try { STFVInjectSortTools(self, YES); }
    @catch (__unused NSException *e) {}
}
// 它的 loadView 异步（后台拼名单、回主线程 reload）填充
// pending/selected，loadView 后立刻塞会被异步结果整包覆盖
// （#419 排序页没见八个的主因）。数据源每次被问行数前都
// 检查补塞（已塞过直接返回），异步覆盖后下一次 reload 的
// 行数查询即补回；此处不 reload 防递归。
static NSInteger (*STFVOrigSortNumberOfRows)(id, SEL, id, NSInteger);
static NSInteger STFVHookSortNumberOfRows(id self, SEL _cmd,
                                          id tableView,
                                          NSInteger section) {
    @try { STFVInjectSortTools(self, NO); }
    @catch (__unused NSException *e) {}
    return STFVOrigSortNumberOfRows(self, _cmd, tableView, section);
}

void STInstallFloatingViewSortTools(void) {
    static BOOL installed = NO;
    static BOOL observing = NO;
    if (installed) return;
    if (![NSBundle.mainBundle.bundleIdentifier
            isEqualToString:@"com.apple.Preferences"])
        return;
    Class cls = NSClassFromString(
        @"_TtC17floatingViewPrefs11SortToolsVC");
    if (!cls)
        cls = NSClassFromString(@"floatingViewPrefs.SortToolsVC");
    if (!cls) {
        // 它的 prefs bundle 要等主人点进 floatingView 设置才加载；
        // 监听 bundle 加载 + 延时重试，类一出现就装钩。
        if (!observing) {
            observing = YES;
            [NSNotificationCenter.defaultCenter
                addObserverForName:NSBundleDidLoadNotification
                object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
                    STInstallFloatingViewSortTools();
                }];
            for (NSNumber *delay in @[@1, @2, @5, @10, @20, @40]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        STInstallFloatingViewSortTools();
                    });
            }
        }
        return;
    }
    if (![cls isSubclassOfClass:UITableViewController.class]) return;
    installed = YES;
    STFVHookMethod(cls, @selector(loadView),
                   (IMP)STFVHookSortLoadView,
                   (IMP *)&STFVOrigSortLoadView);
    STFVHookMethod(cls, @selector(viewWillAppear:),
                   (IMP)STFVHookSortViewWillAppear,
                   (IMP *)&STFVOrigSortViewWillAppear);
    STFVHookMethod(cls,
                   @selector(tableView:numberOfRowsInSection:),
                   (IMP)STFVHookSortNumberOfRows,
                   (IMP *)&STFVOrigSortNumberOfRows);
    NSLog(@"[ScreenshotTools] floatingView sort tools hooked");
}

static void STNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    void (^run)(void) = ^{
        CFStringRef key = (__bridge CFStringRef)event;
        if (CFEqual(key, ST_CHANGED)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STWriteSharedFlagsMirror();
            STCustomTriggersSettingsChanged();
            [controller update];
        }
        else if (CFEqual(key, ST_REC_STATUS)) {
            [controller showStatusText:@"录屏套壳处理中…" icon:@"record" tint:nil busy:YES];
            [controller update];
        }
        else if (CFEqual(key, ST_REC_STATUS_CLEAR)) {
            [controller clearStatus];
            [controller update];
        }
        else if (CFEqual(key, ST_URL_FRAME)) STHandleURLKind(1);
        else if (CFEqual(key, ST_URL_EDIT)) STHandleURLKind(2);
        else if (CFEqual(key, ST_URL_HISTORY)) STHandleURLKind(3);
        else if (CFEqual(key, ST_URL_TRANSLATE)) STHandleURLKind(4);
        else if (CFEqual(key, ST_URL_STANDARD)) STHandleURLKind(5);
        else if (CFEqual(key, ST_URL_INSTANT)) STHandleURLKind(6);
        else if (CFEqual(key, ST_URL_FREEZE)) STHandleURLKind(7);
    };
    // Darwin 回调本就在主 runloop：URL 呼出同步直达省一帧
    // 排队（照 Snapper 通知即呼出），非主线程才派发。
    if ([NSThread isMainThread]) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}
// 鱿鱼手势内置 Snapper3 动作：真机实证它发通知前先查
// Snapper3 是否安装，没装直接 toast「"Snapper3" not installed」
// 根本不发通知——只听通知接不住。检测口径无源码，按常见三路
// 全伪装：①文件（Makefile 打包时在 DynamicLibraries 放
// Snapper3.dylib/.plist 占位、PreferenceBundles 放
// Snapper3Preferences.bundle 占位（无 PreferenceLoader 入口，
// 设置不冒行）；占位 dylib 为空文件且 filter 不匹配进程，
// substrate 不会加载，不会双份注入）；②类（下方运行时注册
// Snapper3PluginManager/SnapperWindow 空壳类，真 Snapper3
// 已装时类已存在则跳过不抢）；③通知（本段监听
// com.jontelang.snapper3.*，CC 模块同口径）。
// 主人不装 Snapper3，本插件直接接这些入口呼出自己：
// open/force.open=标准、instant/forceinstant.open=即时、
// freeze/forcefreeze.open=冻结、history=历史、
// open.last/openlast=打开上一个、close.all=关闭全部贴图、
// closecrop=取消框选。分布式与 Darwin 两路都听，0.8s 去重
// 防双路重复触发把刚进的框选 toggle 掉。不看 URL 链接开关
// （鱿鱼动作即明确触发），只认插件总开关。
static id STSnapperPluginManagerShared(id self, SEL _cmd) {
    static id shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[self alloc] init]; });
    return shared;
}
static void STSnapperRegisterPluginNoop(id self, SEL _cmd, id plugin) {}
static id STSnapperPluginsEmpty(id self, SEL _cmd) { return @[]; }
static void STInstallSnapperPresenceClasses(void) {
    // 类检测伪装：只在真类不存在时注册空壳。PluginManager
    // 带 sharedInstance/registerPlugin:/plugins 三个公开口径
    // 方法，别的插件往里注册插件时静默吞掉不崩。
    if (!objc_getClass("Snapper3PluginManager")) {
        Class cls = objc_allocateClassPair(NSObject.class,
                                           "Snapper3PluginManager", 0);
        if (cls) {
            class_addMethod(object_getClass(cls),
                            sel_registerName("sharedInstance"),
                            (IMP)STSnapperPluginManagerShared, "@@:");
            class_addMethod(cls, sel_registerName("registerPlugin:"),
                            (IMP)STSnapperRegisterPluginNoop, "v@:@");
            class_addMethod(cls, sel_registerName("plugins"),
                            (IMP)STSnapperPluginsEmpty, "@@:");
            class_addMethod(cls, sel_registerName("clear"),
                            (IMP)STSnapperRegisterPluginNoop, "v@:");
            class_addMethod(cls, sel_registerName("sortPlugins"),
                            (IMP)STSnapperRegisterPluginNoop, "v@:");
            objc_registerClassPair(cls);
        }
    }
    if (!objc_getClass("SnapperWindow")) {
        Class cls = objc_allocateClassPair(UIWindow.class,
                                           "SnapperWindow", 0);
        if (cls) objc_registerClassPair(cls);
    }
    // 偏好域检测伪装：com.jontelang.snapper3preferences 域
    // 不存在时写一个标记键让域文件落盘；真 Snapper3 设置
    // 已在时只多一个无害键，不动它任何设置。
    CFStringRef snapDomain = CFSTR("com.jontelang.snapper3preferences");
    CFTypeRef stubMark = CFPreferencesCopyAppValue(
        CFSTR("STPresenceStub"), snapDomain);
    if (stubMark) CFRelease(stubMark);
    else {
        CFPreferencesSetAppValue(CFSTR("STPresenceStub"),
                                 kCFBooleanTrue, snapDomain);
        CFPreferencesAppSynchronize(snapDomain);
    }
}
static void STSnapperNotify(CFNotificationCenterRef center, void *observer,
                            CFStringRef name, const void *object,
                            CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    void (^run)(void) = ^{
        static CFTimeInterval lastSnapper = 0;
        CFTimeInterval now = CACurrentMediaTime();
        if (now - lastSnapper < 0.8) return;
        lastSnapper = now;
        STSyncPreferences();
        if (!STMasterEnabled()) return;
        if ([event hasSuffix:@".instant"] ||
            [event hasSuffix:@"forceinstant.open"])
            STRunURLCropModeAction(2);
        else if ([event hasSuffix:@".freeze"] ||
                 [event hasSuffix:@"forcefreeze.open"])
            STRunURLCropModeAction(3);
        else if ([event hasSuffix:@".history"])
            [STFreezeSelectController showHistory];
        else if ([event hasSuffix:@".open.last"] ||
                 [event hasSuffix:@".openlast"])
            [STPinView openLastSnap];
        else if ([event hasSuffix:@".close.all"])
            [STPinView closeAllPins];
        else if ([event hasSuffix:@".closecrop"])
            [STFreezeSelectController cancelCrop];
        else
            STRunURLCropModeAction(1);
    };
    // 分布式/Darwin 回调本就在主 runloop：同步直达省一帧排队，
    // 非主线程才派发。
    if ([NSThread isMainThread]) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}
void STInstallScreenshotOverlayObservers(void) {
    STInstallScreenshotInterceptHooks(); // 仅 SpringBoard 调用本函数
    // floatingView 弧形工具塞入：它 dylib 可能比咱们晚加载，
    // 延时重试几轮，类一直不在（没装）就静默放弃。
    STInstallFloatingViewTools();
    for (NSNumber *delay in @[@2, @5, @10, @20]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                       (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STInstallFloatingViewTools();
        });
    }
    STInstallHideStatusBarHooks(); // 截图隐藏状态栏跟踪+长截图会话
    STInstallCustomTriggers(); // 锁屏长按（默认关）
    STInstallStatusBarTrigger(); // 状态栏左右区域手势
    STRegisterHelloKbAIButtons(); // 键盘侠截图工具栏注册「贴图」（未装静默跳过）
    CFStringRef names[] = {ST_REC_STATUS, ST_REC_STATUS_CLEAR, ST_CHANGED, ST_URL_FRAME, ST_URL_EDIT, ST_URL_HISTORY, ST_URL_TRANSLATE, ST_URL_STANDARD, ST_URL_INSTANT, ST_URL_FREEZE};
    for (size_t i = 0; i < sizeof(names)/sizeof(names[0]); i++) STListen(names[i], STNotify);
    STInstallSnapperPresenceClasses(); // 鱿鱼类检测伪装（真类在则跳过）
    CFStringRef snapper[] = {
        CFSTR("com.jontelang.snapper3.open"),
        CFSTR("com.jontelang.snapper3.instant"),
        CFSTR("com.jontelang.snapper3.freeze"),
        CFSTR("com.jontelang.snapper3.force.open"),
        CFSTR("com.jontelang.snapper3.forceinstant.open"),
        CFSTR("com.jontelang.snapper3.forcefreeze.open"),
        CFSTR("com.jontelang.snapper3.history"),
        CFSTR("com.jontelang.snapper3.open.last"),
        CFSTR("com.jontelang.snapper3.openlast"),
        CFSTR("com.jontelang.snapper3.close.all"),
        CFSTR("com.jontelang.snapper3.closecrop"),
    };
    for (size_t i = 0; i < sizeof(snapper)/sizeof(snapper[0]); i++) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDistributedCenter(), NULL,
            STSnapperNotify, snapper[i], NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        STListen(snapper[i], STSnapperNotify);
    }
    STWriteSharedFlagsMirror();
}
