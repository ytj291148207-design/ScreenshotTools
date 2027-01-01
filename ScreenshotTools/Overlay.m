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

BOOL STHideStatusBarForCaptureBegin(STHideStatusBarKind kind) {
    if (!STHideStatusBarEnabled(kind)) return NO;
    if (![NSThread isMainThread]) {
        __block BOOL engaged = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            engaged = STHideStatusBarForCaptureBegin(kind);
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
// 隐藏：联动 start（咱们底部键/状态栏/URL 触发都发这条
// Darwin 通知）起会话期隐藏。状态栏只会进成品首帧顶部，后续
// 帧顶部在拼接安全区内不写入，所以首帧落定后就必须恢复，
// 不能等保存/复制/删除——那三个按键在长截图插件里，保存和
// 删除没有任何完成信号回传咱们，等它们只会让状态栏一直藏着
// （真机已报：保存/复制/删除都点了状态栏还不回来）。复制完成
// 通知/粘贴板守望命中可提前恢复，定时恢复是主路。
static void STHideStatusBarLongSessionBegin(void) {
    if (!STHideStatusBarEnabled(STHideStatusBarKindLong)) return;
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
    // 首帧落定即恢复：start 后长截图立刻抓首帧，5s 足够首帧
    // 抓完（含慢设备/界面加载）；之后帧的顶部不进成品，恢复
    // 不污染长图。原 180s 等完成信号的口径已废——保存/删除
    // 无信号、复制通知长截图未必发，用户点完按键状态栏还藏
    // 着就是这么来的。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(5 * NSEC_PER_SEC)),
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
    else if (CFEqual(name, ST_CHANGED)) {
        // 长截图开关关掉立刻恢复，别等定时。
        if (!STHideStatusBarEnabled(STHideStatusBarKindLong))
            STHideStatusBarLongSessionEnd();
    } else if (CFStringHasPrefix(name, CFSTR("com.apple.springboard.lock")))
        STHideStatusBarLongSessionEnd(); // 锁屏即结束会话隐藏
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
    STListen(ST_CHANGED, STHideStatusBarNotify);
    STListen(CFSTR("com.apple.springboard.lockcomplete"),
             STHideStatusBarNotify);
    STListen(CFSTR("com.apple.springboard.lockstate"),
             STHideStatusBarNotify);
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
                                  @"STHideStatusBarInScreenshot",
                                  @"STHideStatusBarInFrame",
                                  @"STHideStatusBarInLongshot"];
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
static UIImage *STURLCreateScreenImageForKind(STHideStatusBarKind kind) {
    // 状态栏隐藏按类别开关：抓前藏、抓完恢复。
    BOOL hideStatusBar = STHideStatusBarForCaptureBegin(kind);
    UIImage *result = STURLCreateScreenImageInner();
    if (hideStatusBar) STHideStatusBarForCaptureEnd();
    return result;
}
// 框选会话源图（触发/冻结/即时）：截图与套壳共用，任一开就藏。
static UIImage *STURLCreateScreenImage(void) {
    return STURLCreateScreenImageForKind(STHideStatusBarKindSession);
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
    // 先抓屏再弹窗，免得询问弹窗被抓进画面。套壳源图走套壳开关。
    UIImage *image =
        STURLCreateScreenImageForKind(STHideStatusBarKindFrame);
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
    UIImage *image =
        STURLCreateScreenImageForKind(STHideStatusBarKindScreenshot);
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



// ---------------------------------------------------------------- floatingView arc 探针（1.0.4 测试）
// 旧路（排序名单+arcList 塞元素）六轮呼出不显示已剥离。本探针换
// FVExtraTool 路线做最小验证：固定数据源数量 +1、越界格返回自制
// cell，完全不读已选名单、不碰 Swift arcList，绕开两个可疑环节。
// 只加一格探针（红底白星+ST），先证明格子能进弧；显示通了再扩
// 八个工具。工具弧/应用弧靠首格图标 isSymbolImage 判定并缓存，
// 判定/数量/cell/布局属性全写日志（NSLog + frames/arc-probe.log），
// 不显示时一行定断点。滑到探针格松手走 sendEvent 观察触发提示，
// 并吞掉探针格上的 moved/ended 事件，免原生松手派发按越界下标
// 读 arcList 崩 SpringBoard；原生格触摸一律不碰。
@interface STFVProbeCell : UICollectionViewCell
@property(nonatomic, strong) UIImageView *probeIcon;
@property(nonatomic, strong) UILabel *probeLabel;
@end
@implementation STFVProbeCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView.backgroundColor = UIColor.systemRedColor;
        self.contentView.layer.cornerRadius = 12;
        self.contentView.clipsToBounds = YES;
        _probeIcon = [[UIImageView alloc] init];
        _probeIcon.image = [UIImage systemImageNamed:@"star.fill"];
        _probeIcon.tintColor = UIColor.whiteColor;
        _probeIcon.contentMode = UIViewContentModeScaleAspectFit;
        _probeIcon.userInteractionEnabled = NO;
        [self.contentView addSubview:_probeIcon];
        _probeLabel = [[UILabel alloc] init];
        _probeLabel.text = @"ST";
        _probeLabel.font = [UIFont boldSystemFontOfSize:9];
        _probeLabel.textColor = UIColor.whiteColor;
        _probeLabel.textAlignment = NSTextAlignmentCenter;
        _probeLabel.userInteractionEnabled = NO;
        [self.contentView addSubview:_probeLabel];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat side = MIN(b.size.width, b.size.height);
    self.contentView.layer.cornerRadius = side * 0.28;
    self.probeIcon.frame = CGRectMake(b.size.width * 0.22,
        b.size.height * 0.10, b.size.width * 0.56, b.size.height * 0.56);
    self.probeLabel.frame = CGRectMake(0, b.size.height * 0.68,
        b.size.width, b.size.height * 0.28);
}
@end

static const char STFVProbeModeKey;       // 0 未判定 1 工具弧 2 应用弧
static const char STFVProbeNativeKey;     // 原生数量
static const char STFVProbeLoggedKey;     // 已记日志签名
static const char STFVProbeRegisteredKey; // cell 类已注册
static NSString *const STFVProbeCellID = @"STFVProbeCell";
static NSHashTable *gSTFVProbeCVs;        // 弱引用，见过的弧集合视图
static BOOL gSTFVProbeHooksInstalled = NO;

static void STFVProbeLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[ScreenshotTools] floatingView arc probe %@", line);
    @try {
        NSString *dir = @"/var/mobile/Library/Preferences/"
                        @"com.netskao.screenshottools.frames";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:@"arc-probe.log"];
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 256 * 1024)
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
            dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        NSData *data = [[NSString stringWithFormat:@"%@ %@\n", stamp, line]
            dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [data writeToFile:path atomically:YES];
        } else {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        }
    } @catch (__unused NSException *e) {}
}

static NSInteger STFVProbeMode(UICollectionView *cv) {
    NSNumber *mode = objc_getAssociatedObject(cv, &STFVProbeModeKey);
    return mode ? mode.integerValue : 0;
}
static void STFVProbeSetMode(UICollectionView *cv, NSInteger mode) {
    objc_setAssociatedObject(cv, &STFVProbeModeKey, @(mode),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void STFVProbeRegisterCV(UICollectionView *cv) {
    if (!cv) return;
    if (!gSTFVProbeCVs) gSTFVProbeCVs = [NSHashTable weakObjectsHashTable];
    [gSTFVProbeCVs addObject:cv];
    // 注册自制 cell 只挂在弧集合视图上，不全局 hook
    // UICollectionView layoutSubviews（骨架原案副作用太大）。
    if (!objc_getAssociatedObject(cv, &STFVProbeRegisteredKey)) {
        objc_setAssociatedObject(cv, &STFVProbeRegisteredKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [cv registerClass:STFVProbeCell.class
            forCellWithReuseIdentifier:STFVProbeCellID];
    }
}
// 数量对齐：UIKit 缓存数量与期望（原生+1）对不上才 reload+失效
// 布局，免呼出动画/滑选途中反复 reload 冲掉原生选中态。
static void STFVProbeSyncCV(UICollectionView *cv, NSString *why) {
    if (!cv || STFVProbeMode(cv) != 1 || !STMasterEnabled()) return;
    NSNumber *nativeBox = objc_getAssociatedObject(cv, &STFVProbeNativeKey);
    if (!nativeBox) return;
    NSInteger expected = nativeBox.integerValue + 1;
    NSInteger cached = [cv numberOfItemsInSection:0];
    if (cached == expected) return;
    STFVProbeLog(@"sync why=%@ cached=%ld expected=%ld window=%d",
                 why, (long)cached, (long)expected, cv.window != nil);
    [cv.collectionViewLayout invalidateLayout];
    [cv reloadData];
    [cv.collectionViewLayout invalidateLayout];
}
static void STFVProbeSyncAll(NSString *why) {
    for (UICollectionView *cv in gSTFVProbeCVs.allObjects)
        STFVProbeSyncCV(cv, why);
}

typedef NSInteger (*STFVProbeCountIMP)(id, SEL, UICollectionView *, NSInteger);
typedef UICollectionViewCell *(*STFVProbeCellIMP)(id, SEL, UICollectionView *,
                                                  NSIndexPath *);
static STFVProbeCountIMP gSTFVProbeOrigCount = NULL;
static STFVProbeCellIMP gSTFVProbeOrigCell = NULL;

static NSInteger STFVProbeCountHook(id self, SEL _cmd,
                                    UICollectionView *cv, NSInteger section) {
    NSInteger original = gSTFVProbeOrigCount
        ? gSTFVProbeOrigCount(self, _cmd, cv, section) : 0;
    if (section != 0 || !cv) return original;
    STFVProbeRegisterCV(cv);
    objc_setAssociatedObject(cv, &STFVProbeNativeKey, @(original),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSInteger mode = STFVProbeMode(cv);
    NSString *sig = [NSString stringWithFormat:@"count %ld mode %ld",
                     (long)original, (long)mode];
    if (![sig isEqualToString:objc_getAssociatedObject(cv, &STFVProbeLoggedKey)]) {
        objc_setAssociatedObject(cv, &STFVProbeLoggedKey, sig,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        STFVProbeLog(@"count native=%ld mode=%ld cv=%p window=%d",
                     (long)original, (long)mode, cv, cv.window != nil);
    }
    if (mode == 1 && STMasterEnabled()) return original + 1;
    return original;
}

// 首格判定：遍历图标，任一 symbol 图=工具弧；有图全非 symbol=
// 应用弧；没图保持未判定等下一格。itemClassify/levelNum 顺手记
// 日志（KVC 读不到不强求），判定错了下一轮有据可改。
static NSInteger STFVProbeClassifyCell(UICollectionViewCell *cell) {
    BOOL sawImage = NO;
    NSMutableArray<UIView *> *stack =
        [NSMutableArray arrayWithObject:cell.contentView];
    NSInteger guard = 0;
    while (stack.count && guard++ < 64) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([view isKindOfClass:UIImageView.class]) {
            UIImage *image = ((UIImageView *)view).image;
            if (image) {
                sawImage = YES;
                if (image.isSymbolImage) return 1;
            }
        }
        [stack addObjectsFromArray:view.subviews];
    }
    return sawImage ? 2 : 0;
}

static UICollectionViewCell *STFVProbeCellHook(id self, SEL _cmd,
                                               UICollectionView *cv,
                                               NSIndexPath *indexPath) {
    NSInteger mode = STFVProbeMode(cv);
    NSNumber *nativeBox = objc_getAssociatedObject(cv, &STFVProbeNativeKey);
    NSInteger native = nativeBox ? nativeBox.integerValue : NSNotFound;
    // 越界格 = 探针格（仅工具弧、总开关开）。
    if (mode == 1 && STMasterEnabled() && indexPath.section == 0 &&
        native != NSNotFound && indexPath.item >= native) {
        STFVProbeRegisterCV(cv);
        UICollectionViewCell *cell = [cv
            dequeueReusableCellWithReuseIdentifier:STFVProbeCellID
                                      forIndexPath:indexPath];
        STFVProbeLog(@"cell asked item=%ld native=%ld frame=%@",
                     (long)indexPath.item, (long)native,
                     NSStringFromCGRect(cell.frame));
        @try {
            UICollectionViewLayoutAttributes *attrs =
                [cv.collectionViewLayout
                    layoutAttributesForItemAtIndexPath:indexPath];
            STFVProbeLog(@"cell attributes frame=%@ alpha=%.2f hidden=%d",
                         NSStringFromCGRect(attrs.frame),
                         attrs.alpha, attrs.hidden);
        } @catch (__unused NSException *e) {}
        return cell;
    }
    UICollectionViewCell *cell = gSTFVProbeOrigCell
        ? gSTFVProbeOrigCell(self, _cmd, cv, indexPath) : nil;
    if (mode == 0 && indexPath.section == 0 && cell) {
        NSInteger judged = STFVProbeClassifyCell(cell);
        id classify = nil, level = nil;
        @try { classify = [cell valueForKey:@"itemClassify"]; }
        @catch (__unused NSException *e) {}
        @try { level = [self valueForKey:@"levelNum"]; }
        @catch (__unused NSException *e) {}
        STFVProbeLog(@"classify item=%ld judged=%ld cellClass=%@ "
                     @"itemClassify=%@ levelNum=%@",
                     (long)indexPath.item, (long)judged,
                     NSStringFromClass(cell.class), classify, level);
        if (judged != 0) {
            STFVProbeSetMode(cv, judged);
            if (judged == 1) {
                // 判定为工具弧：下一轮 runloop 对齐数量+布局，
                // 本轮先把原生格原样返回不打断它布局。
                __weak UICollectionView *weakCV = cv;
                dispatch_async(dispatch_get_main_queue(), ^{
                    STFVProbeSyncCV(weakCV, @"classified");
                });
            }
        }
    }
    return cell;
}

// 探针格当前是否真在屏幕上（窗口/隐藏/透明链全查），触摸吞没与
// 触发判定共用，免格子残留帧误吞日常触摸。
static STFVProbeCell *STFVProbeVisibleCell(void) {
    for (UICollectionView *cv in gSTFVProbeCVs.allObjects) {
        if (STFVProbeMode(cv) != 1 || !cv.window) continue;
        for (UICollectionViewCell *cell in cv.visibleCells) {
            if (![cell isKindOfClass:STFVProbeCell.class]) continue;
            BOOL visible = YES;
            for (UIView *v = cell; v; v = v.superview) {
                if (v.hidden || v.alpha < 0.05) { visible = NO; break; }
                if (v == cv.window) break;
            }
            if (!visible) continue;
            CGRect frame = [cell convertRect:cell.bounds toView:nil];
            if (CGRectIntersectsRect(frame, cv.window.bounds) &&
                frame.size.width > 8 && frame.size.height > 8)
                return (STFVProbeCell *)cell;
        }
    }
    return nil;
}
static CGPoint gSTFVProbeTouchStart = {0, 0};
static BOOL gSTFVProbeTouchTracking = NO;
// 返回 YES 表示事件已吞（探针格上的 moved/ended），调用方不要再
// 放行原 sendEvent。began 永不吞；松手在探针格内=探针触发。
static BOOL STFVProbeObserveTouch(UITouch *touch, CGPoint point) {
    switch (touch.phase) {
        case UITouchPhaseBegan: {
            gSTFVProbeTouchStart = point;
            gSTFVProbeTouchTracking = YES;
            // 按下悬浮球、弧摊开前对齐一次数量（节流在 SyncCV
            // 的缓存比对里，数量对了零动作）。
            STFVProbeSyncAll(@"touch began");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.6 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                STFVProbeSyncAll(@"touch began +0.6");
            });
            return NO;
        }
        case UITouchPhaseMoved: {
            if (!gSTFVProbeTouchTracking) return NO;
            STFVProbeCell *cell = STFVProbeVisibleCell();
            if (!cell) return NO;
            CGRect frame = [cell convertRect:cell.bounds toView:nil];
            return CGRectContainsPoint(CGRectInset(frame, -6, -6), point);
        }
        case UITouchPhaseEnded:
        case UITouchPhaseCancelled: {
            BOOL tracking = gSTFVProbeTouchTracking;
            gSTFVProbeTouchTracking = NO;
            if (!tracking || touch.phase == UITouchPhaseCancelled)
                return NO;
            STFVProbeCell *cell = STFVProbeVisibleCell();
            if (!cell) return NO;
            CGRect frame = [cell convertRect:cell.bounds toView:nil];
            if (!CGRectContainsPoint(CGRectInset(frame, -10, -10), point))
                return NO;
            STFVProbeLog(@"trigger release point=%@ frame=%@",
                         NSStringFromCGPoint(point),
                         NSStringFromCGRect(frame));
            UIImpactFeedbackGenerator *gen =
                [[UIImpactFeedbackGenerator alloc]
                    initWithStyle:UIImpactFeedbackStyleMedium];
            [gen impactOccurred];
            STShowOverlayToast(@"arc探针触发", YES);
            return YES;
        }
        default:
            return NO;
    }
}

static BOOL STFVProbeMethodDefined(Class cls, SEL sel) {
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned i = 0; i < count; i++)
        if (method_getName(methods[i]) == sel) { found = YES; break; }
    if (methods) free(methods);
    return found;
}
static void STInstallFVArcProbe(void) {
    if (gSTFVProbeHooksInstalled) return;
    Class cls = objc_getClass("_TtC12floatingView16FVArcTerraceItem");
    SEL countSel = @selector(collectionView:numberOfItemsInSection:);
    SEL cellSel = @selector(collectionView:cellForItemAtIndexPath:);
    if (!cls || !STFVProbeMethodDefined(cls, countSel) ||
        !STFVProbeMethodDefined(cls, cellSel)) {
        // floatingView 可能比咱们晚加载：延时重试几次，仍没有
        // 就放弃（没装 floatingView 时探针静默不存在）。
        static NSInteger attempts = 0;
        if (attempts < 5) {
            attempts++;
            STFVProbeLog(@"install retry %ld class=%d",
                         (long)attempts, cls != nil);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(2 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                STInstallFVArcProbe();
            });
        } else {
            STFVProbeLog(@"install gave up class=%d", cls != nil);
        }
        return;
    }
    MSHookMessageEx(cls, countSel, (IMP)STFVProbeCountHook,
                    (IMP *)&gSTFVProbeOrigCount);
    MSHookMessageEx(cls, cellSel, (IMP)STFVProbeCellHook,
                    (IMP *)&gSTFVProbeOrigCell);
    gSTFVProbeHooksInstalled = YES;
    STFVProbeLog(@"hooks installed");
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

// 动作执行：直达各功能入口，不看 URL 开关。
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
            UIImage *image = STURLCreateScreenImageForKind(
                STHideStatusBarKindScreenshot);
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
                // arc 探针先观察：探针格上的 moved/ended 吞掉
                // 不放行（免原生越界派发崩），其余照常。
                if (STFVProbeObserveTouch(touch, point)) return;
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
    BOOL hideStatusBar =
        STHideStatusBarForCaptureBegin(STHideStatusBarKindScreenshot);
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
    STInstallHideStatusBarHooks(); // 截图隐藏状态栏跟踪+长截图会话
    STInstallCustomTriggers(); // 锁屏长按（默认关）
    STInstallStatusBarTrigger(); // 状态栏左右区域手势
    STInstallFVArcProbe(); // floatingView arc 一格探针（1.0.4 测试）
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
