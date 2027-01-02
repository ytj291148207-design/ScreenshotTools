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

// 解除抓屏排除（清 bit 1，保留其它位）：底部「截图」键选区中
// 整屏入镜保留选区框，截图前对框选层调用；要藏的动作卡片/
// 底部按键随后由框选层物理隐藏+重新排除（特殊功能开关）。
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
static CFTimeInterval gSTHideStatusBarLongBeganAt; // 会话开始时刻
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
    gSTHideStatusBarLongBeganAt = CACurrentMediaTime();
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

// 长截图预览按键（保存/复制/删除）在它插件里无信号回传：
// 会话期观察点按，点按松手即刻恢复状态栏（夕熙定：选择按键
// 后立马恢复），不等 5s 定时。滚动是滑动不是点按，不误恢复；
// 会话开始 1s 内不认（首帧还没抓完的误点不提前放行），
// 状态栏区域内的点按不认。
static CGPoint gSTLongTapStart = {0, 0};
static CFTimeInterval gSTLongTapBeganAt = 0;
static BOOL gSTLongTapTracking = NO;
static void STHideStatusBarLongObserveTouch(UITouch *touch, CGPoint point) {
    if (!gSTHideStatusBarLongSession) { gSTLongTapTracking = NO; return; }
    switch (touch.phase) {
        case UITouchPhaseBegan:
            gSTLongTapStart = point;
            gSTLongTapBeganAt = CACurrentMediaTime();
            gSTLongTapTracking = YES;
            break;
        case UITouchPhaseEnded: {
            if (!gSTLongTapTracking) break;
            gSTLongTapTracking = NO;
            CFTimeInterval now = CACurrentMediaTime();
            BOOL isTap = now - gSTLongTapBeganAt < 0.45 &&
                hypot(point.x - gSTLongTapStart.x,
                      point.y - gSTLongTapStart.y) < 14;
            if (isTap && point.y > 60 &&
                now - gSTHideStatusBarLongBeganAt > 1.0)
                STHideStatusBarLongSessionEnd();
            break;
        }
        case UITouchPhaseCancelled:
            gSTLongTapTracking = NO;
            break;
        default: break;
    }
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
    NSArray<NSString *> *keys = @[@"STPluginEnabled", @"STRecNoKeepOriginalVideo",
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



// ---------------------------------------------------------------- floatingView arc 八工具（1.0.4）
// 排序页：设置进程钩 SortToolsVC，八个 ScreenshotTools-* 工具
// 塞进 arc工具栏排序（默认待选择，拖进已选择保存后才进弧）。
// 呼出弧：读数据源 arcList 本体（元素 +8 iconName、+48
// 分类标记）判定工具弧与咱们格子位置——原生已含 st_* 时
// 把空白原生格换成自制 cell（裸图标、未开启色、无背景），
// 原生过滤掉时才在工具弧末尾补格。滑选松手走 sendEvent
// 逐指观察触发（不吞事件）：滑到咱们格即粘性选中放大
// 变开启色，漂出弧外不丢、滑到原生格才让位，松手/取消
// 同门触发、无时间过期，菜单被 HID 先收靠选中记忆；
// 原生格触摸不碰，弧展开时不 reload
// 原生格（免全变开启色）。排序注入泄漏安全（不释放旧
// buffer/新 buffer 多留引用），免返回析构崩。诊断日志
// frames/arc-tools.log。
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

static void STFVLog(NSString *format, ...);

// 从保存值里抽 iconName 名单。实证格式是 [String]（保存函数
// 把 selectedTools 的 iconName 组成 [String] 写进 plist）；
// 字典/字符串/Data 只作格式兜底。抽不出返回 nil，空数组
// 返回空名单（与「键不存在」区分）。
static NSArray<NSString *> *STFVNamesFromSavedValue(id value) {
    if ([value isKindOfClass:NSData.class]) {
        id parsed = [NSPropertyListSerialization
            propertyListWithData:value options:0 format:nil error:nil];
        if (!parsed)
            parsed = [NSJSONSerialization JSONObjectWithData:value
                                                     options:0
                                                       error:nil];
        if (parsed) return STFVNamesFromSavedValue(parsed);
        NSString *text = [[NSString alloc] initWithData:value
                                               encoding:NSUTF8StringEncoding];
        if (!text) return nil;
        NSMutableArray<NSString *> *found = [NSMutableArray array];
        for (NSString *toolID in STFVToolIDs())
            if ([text containsString:toolID]) [found addObject:toolID];
        return found.count ? found : nil;
    }
    if ([value isKindOfClass:NSString.class]) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSString *part in [(NSString *)value
                 componentsSeparatedByCharactersInSet:
                     [NSCharacterSet characterSetWithCharactersInString:
                                          @",; \n\t"]])
            if (part.length) [names addObject:part];
        return names;
    }
    if (![value isKindOfClass:NSArray.class]) return nil;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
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
        if (name.length) [names addObject:name];
    }
    return names;
}

// 读它保存的已选 iconName 名单；键不存在返回 nil（与空名单区分）。
// 反编译实证（floatingViewPrefs 保存函数）：它把 [String] 用
// NSPropertyListSerialization 写成二进制 plist **直写文件**
// /var/mobile/Library/Preferences/com.be-huge.floating-view-
// prefs.plist，键 sortArcTools，不走 CFPreferences。所以
// 文件是权威值，CFPreferences 只作文件读不到时兜底——旧版
// 先读 CF，cfprefsd 缓存的旧名单会盖掉刚保存的新名单，
// 添加保存了呼出也不显示。权威键（捕获键/sortArcTools）
// 只要在文件里是名单就直接认，绝不与其它键打分竞争：
// 旧版按「认得出条目数」全键打分，别的名单（待选择/三屏/
// 控制台，含一堆原生符号名）分数更高时会抢走真已选名单。
static NSArray<NSString *> *STFVSavedSortNames(void) {
    // 0.5s TTL：arc count 高频调用也要按最新保存名单判工具弧，
    // 不能每次都读 plist 文件+CFPreferences。
    static NSArray<NSString *> *ttlCache;
    static CFTimeInterval ttlAt = 0;
    static BOOL ttlValid = NO;
    CFTimeInterval ttlNow = CACurrentMediaTime();
    if (ttlValid && ttlNow - ttlAt < 0.5) return ttlCache;
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    CFTypeRef captured = CFPreferencesCopyAppValue(
        CFSTR("STFVSsortPlistKey"), ST_DOMAIN);
    if (captured) {
        id key = CFBridgingRelease(captured);
        if ([key isKindOfClass:NSString.class] &&
            [key length] &&
            ![keys containsObject:key])
            [keys addObject:key];
    }
    if (![keys containsObject:@"sortArcTools"])
        [keys addObject:@"sortArcTools"];
    [keys addObject:@"SortToolsVC"];
    NSDictionary *dict =
        [NSDictionary dictionaryWithContentsOfFile:STFV_PREFS_PATH];
    NSArray<NSString *> *result = nil;
    NSString *source = nil;
    for (NSString *key in keys) {
        result = STFVNamesFromSavedValue(dict[key]);
        if (result) { source = [key stringByAppendingString:@"(file)"]; break; }
    }
    if (!result) {
        for (NSString *key in keys) {
            CFTypeRef cf = CFPreferencesCopyAppValue(
                (__bridge CFStringRef)key,
                (__bridge CFStringRef)STFV_PREFS_DOMAIN);
            if (!cf) continue;
            result = STFVNamesFromSavedValue(CFBridgingRelease(cf));
            if (result) {
                source = [key stringByAppendingString:@"(cf)"];
                break;
            }
        }
    }
    if (!result && dict.count) {
        // 权威键全缺失才兜底扫全文件，且只按咱们 st_* 标识/
        // 工具名计分（原生符号名不计，免别的名单抢走）。
        NSMutableSet<NSString *> *ours = [NSMutableSet set];
        [ours addObjectsFromArray:STFVToolIDs()];
        [ours addObjectsFromArray:STFVToolNames()];
        NSInteger bestScore = 0;
        for (NSString *key in dict.allKeys) {
            NSArray<NSString *> *names =
                STFVNamesFromSavedValue(dict[key]);
            if (!names) continue;
            NSInteger score = 0;
            for (NSString *name in names)
                if ([ours containsObject:name]) score++;
            if (score > bestScore) {
                bestScore = score;
                result = names;
                source = [key stringByAppendingString:@"(scan)"];
            }
        }
    }
    static NSString *lastSig;
    NSString *sig = [NSString stringWithFormat:@"%@|%@",
                     source ?: @"none",
                     [result componentsJoinedByString:@","] ?: @"nil"];
    if (![sig isEqualToString:lastSig]) {
        lastSig = [sig copy];
        STFVLog(@"saved names source=%@ names=%@",
                source ?: @"none",
                result ? [result componentsJoinedByString:@","] : @"(nil)");
    }
    ttlCache = [result copy];
    ttlAt = ttlNow;
    ttlValid = YES;
    return result;
}

// 要进弧形的咱们工具下标（按保存顺序）；未保存/未选=不显示。
// 数据源高频调用，只做 0.25s TTL 缓存；TTL 到期重读偏好
// 文件（它保存直写文件，见 STFVSavedSortNames）。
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
    if (!STMasterEnabled()) {
        STFVLog(@"trigger blocked master off tool=%ld", (long)index);
        return;
    }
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
    if (((s.w0 >> 48) == 0x1000 || (s.w0 >> 48) == 0xD000) &&
        (s.w1 >> 63)) { // immortal 字面量（反编译实证两种判别字）
        NSUInteger len = s.w0 & 0xFFFFFFFFULL;
        const char *ptr =
            (const char *)((s.w1 & 0x7FFFFFFFFFFFFFFFULL) + 0x20);
        if (!len || len > 128 || !ptr) return nil;
        for (NSUInteger i = 0; i < len; i++)
            if ((uint8_t)ptr[i] < 0x20) return nil;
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
    // capWord 低位是 elementTypeIsBridgedVerbatim 标记、不是
    // 损坏位：空数组单例 _swiftEmptyArrayStorage 的 capWord
    // 恒为 1（count=0/capacity=0/标记=1），旧版见奇数就拒，
    // pending/selected/arcList 任一为空时整包静默放弃——
    // 排序页一格不塞、呼出弧解析不出，都是「没效果」。
    // 容量只看 capWord>>1，标记位不参与判定。
    if (count > 500 || (capWord >> 1) < count ||
        (capWord >> 1) > 1000)
        return NO;
    if (countOut) *countOut = count;
    return YES;
}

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

// ivar 可能定义在父类（arcList/pendingTools 等若在基类上，
// 只查本类 class_copyIvarList 永远找不到、整条链静默死）。
// 沿父类链找，偏移是绝对偏移、子类实例照样能用。
static ptrdiff_t STFVFindIvarOffset(Class cls, const char *name) {
    for (Class c = cls; c && c != NSObject.class;
         c = class_getSuperclass(c)) {
        unsigned int ivarCount = 0;
        Ivar *ivars = class_copyIvarList(c, &ivarCount);
        ptrdiff_t found = -1;
        for (unsigned int i = 0; i < ivarCount; i++) {
            if (strcmp(ivar_getName(ivars[i]), name) == 0) {
                found = ivar_getOffset(ivars[i]);
                break;
            }
        }
        if (ivars) free(ivars);
        if (found > 0) return found;
    }
    return -1;
}

// 咱们工具没有开/关状态，图标色跟原生「未开启」色一致
// （它偏好 arcTools_notIsOn_color，默认 #999999），不带
// 背景圆底——原生格就是裸图标，主人反馈带背景突兀。
static UIColor *STFVNotIsOnColor(void) {
    static UIColor *cached;
    static CFAbsoluteTime cachedAt;
    if (cached && CFAbsoluteTimeGetCurrent() - cachedAt < 5)
        return cached;
    // 原生未选中格是半透明的（真机照片：原生图标淡、咱们
    // 全不透明看着颜色加深一圈）。颜色照抄偏好，alpha 压
    // 到 0.55 跟原生未选中态同透明度；选中态仍全不透明。
    UIColor *color = [UIColor colorWithRed:0.6 green:0.6
                                      blue:0.6 alpha:0.55];
    NSDictionary *dict =
        [NSDictionary dictionaryWithContentsOfFile:STFV_PREFS_PATH];
    id value = dict[@"arcTools_notIsOn_color"];
    if ([value isKindOfClass:NSString.class]) {
        NSString *hex = [(NSString *)value
            stringByTrimmingCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:
                    @"# "]];
        unsigned int rgb = 0;
        if (hex.length == 6 &&
            [[NSScanner scannerWithString:hex] scanHexInt:&rgb])
            color = [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                    green:((rgb >> 8) & 0xFF) / 255.0
                                     blue:(rgb & 0xFF) / 255.0
                                    alpha:0.55];
    }
    cached = color;
    cachedAt = CFAbsoluteTimeGetCurrent();
    return cached;
}

// 选中态颜色跟原生「开启」色一致：优先读它偏好
// arcTools_IsOn_color（与 notIsOn 同口径命名），读不到用
// 系统蓝——真机原生开启格就是蓝色。只在选中变化时读一次
// 文件，不进 moved 高频路径。
static UIColor *STFVIsOnColor(void) {
    NSDictionary *dict =
        [NSDictionary dictionaryWithContentsOfFile:STFV_PREFS_PATH];
    id value = dict[@"arcTools_IsOn_color"];
    if ([value isKindOfClass:NSString.class]) {
        NSString *hex = [(NSString *)value
            stringByTrimmingCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:
                    @"# "]];
        unsigned int rgb = 0;
        if (hex.length == 6 &&
            [[NSScanner scannerWithString:hex] scanHexInt:&rgb])
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0
                                   alpha:1.0];
    }
    return UIColor.systemBlueColor;
}

// 后台预缓存：八工具 SF Symbol 图提前在 utility 队列解好存字典，
// 呼出弧出格直接取，不在展开瞬间现解。安装后/prefs 变化时跑。
// 2027-01-02 05:36 .ips：%ctor 安装即派 utility 队列调
// systemImageNamed，它内部经 UITraitCollection 碰
// UIScreen.mainScreen，UIApplicationMain 未完成直接断言崩
// SpringBoard（同状态栏红框/HelloKbAI 陷阱）。夕熙定版：
// 等 DidFinishLaunching（桌面起来）后 15 秒再开始预缓存，
// 不抢启动；通知错过（启动后注入）时从首次调用起 15 秒兜底。
static NSMutableDictionary<NSString *, UIImage *> *gSTFVSymbolCache;
static NSObject *STFVSymbolCacheLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
// 原生配置查实（floatingView 1.6.0 主 dylib 与 prefs
// bundle 两二进制）：只有裸 systemImageNamed:，无
// systemImageNamed:withConfiguration:、无
// configurationWithPointSize/Weight/Scale、无
// preferredSymbolConfiguration——原生不设 pointSize/
// weight/scale，全走系统默认（regular/medium/默认字号）。
// 咱们八个符号（rectangle.stack/pencil.tip.crop.circle
// 等）同默认下笔画本身比原生 airplane 等粗一圈，完全
// 照抄裸图就是真机照片里的粗样。为跟原生一样细，只把
// weight 降到 Light，pointSize/scale 不设保持默认，
// 图标固有尺寸与格子框都不变。排序页与呼出弧共用这一
// 路，免两处粗细不一致。
static UIImage *STFVLightSymbolImage(NSString *name) {
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration
            configurationWithWeight:UIImageSymbolWeightLight];
    UIImage *img = [UIImage systemImageNamed:name
                           withConfiguration:config];
    // 强制 template：排序页原生格子 tint/透明度原样套到
    // 咱们图标上，跟原生行同色同深浅，不自带固有色。
    return [img imageWithRenderingMode:
                UIImageRenderingModeAlwaysTemplate];
}
static UIImage *STFVSymbolImage(NSString *name) {
    @synchronized (STFVSymbolCacheLock()) {
        UIImage *img = gSTFVSymbolCache[name];
        if (img) return img;
    }
    UIImage *img = STFVLightSymbolImage(name);
    if (!img) return nil;
    img = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    @synchronized (STFVSymbolCacheLock()) {
        if (!gSTFVSymbolCache)
            gSTFVSymbolCache = [NSMutableDictionary dictionary];
        gSTFVSymbolCache[name] = img;
    }
    return img;
}
static BOOL gSTFVLaunchReady = NO;   // 桌面起来通知已到
static BOOL gSTFVPrecacheAllowed = NO; // 通知后 15 秒已到，可预缓存
static void STFVPrecacheBackground(void) {
    if (!gSTFVPrecacheAllowed) {
        static BOOL waiting = NO;
        @synchronized (STFVSymbolCacheLock()) {
            if (waiting) return;
            waiting = YES;
        }
        __block id observer = nil;
        observer = [NSNotificationCenter.defaultCenter
            addObserverForName:
                UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            [NSNotificationCenter.defaultCenter
                removeObserver:observer];
            if (gSTFVLaunchReady) return;
            gSTFVLaunchReady = YES;
            // 桌面起来 15 秒后再开始，不抢启动。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(15.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                gSTFVPrecacheAllowed = YES;
                STFVPrecacheBackground();
            });
        }];
        // 兜底：启动后注入错过通知，首次调用起 15 秒直接开始；
        // 通知已到时不抢跑，等通知后 15 秒那一路。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(15.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter
                removeObserver:observer];
            if (gSTFVLaunchReady || gSTFVPrecacheAllowed) return;
            gSTFVLaunchReady = YES;
            gSTFVPrecacheAllowed = YES;
            STFVPrecacheBackground();
        });
        return;
    }
    static BOOL inFlight = NO;
    @synchronized (STFVSymbolCacheLock()) {
        if (inFlight) return;
        inFlight = YES;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (NSString *name in STFVToolSymbolNames())
            (void)STFVSymbolImage(name);
        (void)STFVNotIsOnColor();
        @synchronized (STFVSymbolCacheLock()) { inFlight = NO; }
    });
}
@interface STFVToolCell : UICollectionViewCell
@property(nonatomic, strong) UIImageView *toolIcon;
@property(nonatomic) NSInteger toolIndex;
@property(nonatomic) BOOL arcSelected;
- (void)setArcSelected:(BOOL)selected animated:(BOOL)animated;
@end
@implementation STFVToolCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _toolIndex = -1;
        self.backgroundColor = UIColor.clearColor;
        self.contentView.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = NO;
        self.contentView.clipsToBounds = NO;
        _toolIcon = [[UIImageView alloc] init];
        _toolIcon.tintColor = STFVNotIsOnColor();
        _toolIcon.contentMode = UIViewContentModeScaleAspectFit;
        _toolIcon.userInteractionEnabled = NO;
        // 不带阴影：原生格无阴影，咱们带黑影看着颜色更深。
        [self.contentView addSubview:_toolIcon];
    }
    return self;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    self.toolIndex = -1;
    _arcSelected = NO;
    self.transform = CGAffineTransformIdentity;
    self.toolIcon.tintColor = STFVNotIsOnColor();
    self.alpha = 1;
    self.hidden = NO;
    self.toolIcon.image = nil;
}
// 选中态跟原生一致：图标放大 + 换开启色，滑到即变、滑走
// 即恢复，主人不用猜松手会不会触发。moved 高频重申同一
// 状态时只直设不重启动画；布局若把 transform 冲掉，下一
// 个 moved 也能补回。
- (void)setArcSelected:(BOOL)selected animated:(BOOL)animated {
    CGAffineTransform transform = selected
        ? CGAffineTransformMakeScale(1.25, 1.25)
        : CGAffineTransformIdentity;
    if (_arcSelected == selected) {
        // 状态没变只补 transform（布局冲掉时），不读偏好
        // 文件、不打断正在跑的放大动画。
        if (!CGAffineTransformEqualToTransform(self.transform,
                                               transform) &&
            self.layer.animationKeys.count == 0)
            self.transform = transform;
        return;
    }
    _arcSelected = selected;
    UIColor *tint = selected ? STFVIsOnColor()
                             : STFVNotIsOnColor();
    if (animated) {
        [UIView animateWithDuration:0.15 animations:^{
            self.transform = transform;
            self.toolIcon.tintColor = tint;
        }];
    } else {
        self.transform = transform;
        self.toolIcon.tintColor = tint;
    }
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    if (b.size.width < 1 || b.size.height < 1) b = self.bounds;
    if (b.size.width < 1 || b.size.height < 1) return;
    // 与原生 FVArcItem 同口径（1.6.0 反编译实证）：它的
    // imageView 四边 top/bottom/leading/trailing 以
    // constraintEqualToAnchor:（无 constant）贴满 contentView，
    // contentMode=1（ScaleAspectFit），图是裸
    // systemImageNamed:（两二进制无 UIImageSymbolConfiguration
    // 相关 selector，不设 pointSize/weight/scale）。咱们同
    // 格子（同一 collectionView/layout itemSize）、同
    // aspectFit、pointSize/scale 同默认，只 weight 降 Light
    // 抵符号本身笔画粗（见 STFVLightSymbolImage），图标框
    // 必须满格，glyph 占格比例才与原生一致；此前缩到格子
    // 72% 线性小了 28%，真机看明显小一圈。
    // aspectFit 保证不溢出格子，各符号自带内边距与原生同机制。
    self.toolIcon.frame = b;
}
- (void)configureToolIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)STFVToolNames().count) {
        self.toolIndex = -1;
        self.toolIcon.image = nil;
        return;
    }
    self.toolIndex = index;
    _arcSelected = NO;
    self.transform = CGAffineTransformIdentity;
    self.hidden = NO;
    if (self.alpha < 0.05) self.alpha = 1;
    self.toolIcon.tintColor = STFVNotIsOnColor();
    self.accessibilityLabel = STFVToolNames()[(NSUInteger)index];
    UIImage *img = STFVSymbolImage(
        STFVToolSymbolNames()[(NSUInteger)index]);
    if (!img) img = STFVSymbolImage(@"qrcode.viewfinder");
    if (!img) img = STFVSymbolImage(@"camera");
    self.toolIcon.image = img;
    [self setNeedsLayout];
}
@end

static const char STFVModeKey;
static const char STFVNativeKey;
static const char STFVLoggedKey;
static const char STFVRegisteredKey;
static const char STFVArcInfoKey;
static const char STFVNativeOursKey;
static NSString *const STFVToolCellID = @"STFVToolCell";
static NSHashTable *gSTFVCVs;
static BOOL gSTFVHooksInstalled = NO;

static void STFVLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[ScreenshotTools] floatingView arc %@", line);
    @try {
        NSString *dir = @"/var/mobile/Library/Preferences/"
                        @"com.netskao.screenshottools.frames";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:@"arc-tools.log"];
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 256 * 1024)
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
            dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        NSData *data = [[NSString stringWithFormat:@"%@ %@\n", stamp, line]
            dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) [data writeToFile:path atomically:YES];
        else { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
    } @catch (__unused NSException *e) {}
}
// 同一签名只记一次：numberOfRows 高频回调里报放弃原因不刷屏。
static void STFVLogOnce(NSString *sig, NSString *format, ...) {
    static NSMutableSet<NSString *> *seen;
    if (!seen) seen = [NSMutableSet set];
    if ([seen containsObject:sig]) return;
    [seen addObject:sig];
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format
                                            arguments:args];
    va_end(args);
    STFVLog(@"%@", line);
}
static NSInteger STFVMode(UICollectionView *cv) {
    NSNumber *mode = objc_getAssociatedObject(cv, &STFVModeKey);
    return mode ? mode.integerValue : 0;
}
static void STFVSetMode(UICollectionView *cv, NSInteger mode) {
    objc_setAssociatedObject(cv, &STFVModeKey, @(mode),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void STFVRegisterCV(UICollectionView *cv) {
    if (!cv) return;
    if (!gSTFVCVs) gSTFVCVs = [NSHashTable weakObjectsHashTable];
    [gSTFVCVs addObject:cv];
    // 不再给 CV 刷未开启灰 tint：2027-01-03 群友 14PM
    // iOS 16.5 反馈 arc 图标全变灰——原生格模板图继承
    // CV tint，咱们无条件刷灰把原生彩色/开启色全压灰。
    // reload 后原生格偶发全蓝是旧问题，宁可留它也不能
    // 把人家整个 arc 刷灰；咱们格子自带 tint 不受影响。
    if (!objc_getAssociatedObject(cv, &STFVRegisteredKey)) {
        objc_setAssociatedObject(cv, &STFVRegisteredKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [cv registerClass:STFVToolCell.class
            forCellWithReuseIdentifier:STFVToolCellID];
    }
}
// 读数据源 arcList 本体判定工具弧/咱们格子（反编译实证：
// numberOfItems 返回 arcList.count；元素步长 56，+8 iconName
// Swift String，+48 分类标记字节 1=工具 0=应用；原生 cell
// 工具支走 systemImageNamed(iconName)，st_* 不是 SF Symbol
// 名必然空白、派发按名查不到也必然没功能）。所以原生
// arcList 已含 st_* 时不加格、不改 count，直接把那几格
// 换成自制 cell；原生把 st_* 过滤掉时才在工具弧末尾补格。
// 旧版靠首格图标 isSymbolImage 判定一次并缓存到 CV：同一
// CV 先开应用弧就永远判成应用弧，工具弧再开也不显示。
static NSDictionary *STFVParseArcList(id dataSource,
                                      NSInteger nativeCount) {
    static Class arcListClasses[4];
    static ptrdiff_t arcListOffsets[4];
    static NSInteger arcListCacheCount = 0;
    ptrdiff_t arcListOffset = -1;
    BOOL arcListCached = NO;
    Class dsClass = [dataSource class];
    for (NSInteger i = 0; i < arcListCacheCount; i++)
        if (arcListClasses[i] == dsClass) {
            arcListOffset = arcListOffsets[i];
            arcListCached = YES;
        }
    if (!arcListCached && arcListCacheCount < 4) {
        arcListOffset = STFVFindIvarOffset(dsClass, "arcList");
        arcListClasses[arcListCacheCount] = dsClass;
        arcListOffsets[arcListCacheCount] = arcListOffset;
        arcListCacheCount++;
        STFVLog(@"arcList ivar class=%@ super=%@ offset=%ld",
                NSStringFromClass(dsClass),
                NSStringFromClass(class_getSuperclass(dsClass)),
                (long)arcListOffset);
    }
    if (arcListOffset <= 0 || arcListOffset > 4096) return nil;
    void *buffer = *(void **)((uint8_t *)(__bridge void *)dataSource +
                              arcListOffset);
    uint64_t count = 0;
    if (!STFVArraySanity(buffer, &count)) return nil;
    if (nativeCount >= 0 && (NSInteger)count != nativeCount)
        return nil;
    // count 高频被问：按 buffer+count+元素名/标记字哈希缓存，
    // 内容没变不重复 bridge 解码。
    static void *cachedBuffer;
    static uint64_t cachedHash;
    static NSDictionary *cachedInfo;
    NSArray<NSString *> *savedNames = STFVSavedSortNames();
    uint64_t hash = count + 0x9e3779b97f4a7c15ULL +
        (uint64_t)[[savedNames componentsJoinedByString:@","]
                       hash];
    for (uint64_t i = 0; i < count; i++) {
        uint8_t *elem = (uint8_t *)buffer + 0x20 + i * 56;
        hash ^= *(uint64_t *)(elem + 8) + 0x9e3779b97f4a7c15ULL +
                (hash << 6) + (hash >> 2);
        hash ^= *(uint64_t *)(elem + 16) + elem[48];
    }
    if (buffer == cachedBuffer && hash == cachedHash && cachedInfo)
        return cachedInfo;
    NSArray<NSString *> *ids = STFVToolIDs();
    NSArray<NSString *> *names = STFVToolNames();
    NSMutableDictionary<NSNumber *, NSNumber *> *ours =
        [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *seen = [NSMutableArray array];
    BOOL toolArc = NO;
    BOOL savedHit = NO;
    NSMutableString *classifyBytes = [NSMutableString string];
    NSInteger decoded = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint8_t *elem = (uint8_t *)buffer + 0x20 + i * 56;
        NSString *iconName = STFVDecodeSwiftString(
            *(STSwiftStringWords *)(elem + 8));
        uint8_t classify = elem[48];
        if (classify == 1) toolArc = YES;
        if (classifyBytes.length < 48)
            [classifyBytes appendFormat:@"%u,", classify];
        if (!iconName) continue;
        if ([savedNames containsObject:iconName]) savedHit = YES;
        decoded++;
        if (seen.count < 24) [seen addObject:iconName];
        NSUInteger idx = [ids indexOfObject:iconName];
        if (idx == NSNotFound) idx = [names indexOfObject:iconName];
        if (idx != NSNotFound) ours[@(i)] = @(idx);
    }
    // 大半元素解不出名 = 步长/偏移假设不对，整包放弃，
    // 绝不拿错位数据换格子。分类字节出现 0/1 以外的值
    // 同样是布局对不上（别的 iOS/floatingView 版本步长
    // 不同），整包放弃走透传，不污染原生弧。
    if (count > 0 && decoded * 2 < (NSInteger)count) return nil;
    for (uint64_t i = 0; i < count; i++) {
        uint8_t *elem = (uint8_t *)buffer + 0x20 + i * 56;
        if (elem[48] > 1) return nil;
    }
    // 工具弧判定不只认 +48 分类字节：咱们格子已在弧里、或
    // 弧里有主人保存名单里的名字（原生把 st_* 过滤掉时弧里
    // 只剩原生已选工具），都必然是工具弧。旧版只认分类字节，
    // 字节口径一旦对不上就把工具弧判成应用弧、补格恒为 0。
    if (ours.count > 0 || savedHit) toolArc = YES;
    NSDictionary *info = @{@"toolArc": @(toolArc),
                           @"ours": [ours copy],
                           @"classify": [classifyBytes copy],
                           @"names": [seen componentsJoinedByString:@","]};
    cachedBuffer = buffer;
    cachedHash = hash;
    cachedInfo = info;
    return info;
}
static void STFVSyncCV(UICollectionView *cv, NSString *why,
                       BOOL force) {
    if (!cv || STFVMode(cv) != 1 || !STMasterEnabled()) return;
    NSNumber *nativeBox = objc_getAssociatedObject(cv, &STFVNativeKey);
    if (!nativeBox) return;
    NSNumber *nativeOurs =
        objc_getAssociatedObject(cv, &STFVNativeOursKey);
    // 原生已含咱们格子时 count 不变，只在 prefs 变化时强制
    // reload 一次把空白原生格换成自制格；原生过滤掉时才补格。
    NSInteger extras = nativeOurs.boolValue
        ? 0 : (NSInteger)STFVSelectedToolIndexes().count;
    NSInteger expected = nativeBox.integerValue + extras;
    NSInteger cached = [cv numberOfItemsInSection:0];
    if (cached == expected) return;
    // 弧展开/滑动中绝不 reloadData：原生格被整批重建后
    // bgColorView 与开/关上色状态来不及恢复，真机表现就是
    // 原生图标全变开启色（蓝）、裸 glyph 变大。数量对不上
    // 时延后到弧收起再同步；下一次呼出 count 钩本就返回
    // 正确总数，不靠这次 reload 也能显示。
    if (cv.window && cv.visibleCells.count > 0) {
        STFVLog(@"sync deferred why=%@ cached=%ld expected=%ld "
                @"visible=%lu", why, (long)cached, (long)expected,
                (unsigned long)cv.visibleCells.count);
        __weak UICollectionView *weakCV = cv;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.9 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                STFVSyncCV(weakCV, @"deferred", NO);
            });
        return;
    }
    STFVLog(@"sync why=%@ cached=%ld expected=%ld force=%d window=%d",
            why, (long)cached, (long)expected, force, cv.window != nil);
    [cv.collectionViewLayout invalidateLayout];
    [cv reloadData];
    [cv.collectionViewLayout invalidateLayout];
}
static void STFVSyncAll(NSString *why) {
    // 不再 force reload：数量对得上就不碰原生格（force 是
    // 保存后 prefs 变化时整批重建原生格、全蓝的嫌疑环）。
    for (UICollectionView *cv in gSTFVCVs.allObjects)
        STFVSyncCV(cv, why, NO);
}
typedef NSInteger (*STFVCountIMP)(id, SEL, UICollectionView *, NSInteger);
typedef UICollectionViewCell *(*STFVCellIMP)(id, SEL, UICollectionView *,
                                              NSIndexPath *);
static STFVCountIMP gSTFVOrigCount = NULL;
static STFVCellIMP gSTFVOrigCell = NULL;
static NSInteger STFVCountHook(id self, SEL _cmd,
                               UICollectionView *cv, NSInteger section) {
    NSInteger original = gSTFVOrigCount
        ? gSTFVOrigCount(self, _cmd, cv, section) : 0;
    if (section != 0 || !cv) return original;
    // 没选咱们任何工具时纯透传：不注册 CV、不解析
    // arcList、不加格。群友 16.5 反馈「arc 不添加你的
    // 工具也呼不出来」——钩子无条件介入本身就是嫌疑，
    // 没选就必须跟没装咱们一样。已选名单走 0.25s TTL
    // 缓存，高频调用不读文件。
    if (STFVSelectedToolIndexes().count == 0) return original;
    STFVRegisterCV(cv);
    objc_setAssociatedObject(cv, &STFVNativeKey, @(original),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSDictionary *info = STFVParseArcList(self, original);
    NSInteger extras = 0;
    NSInteger mode = STFVMode(cv);
    if (info) {
        BOOL toolArc = [info[@"toolArc"] boolValue];
        NSDictionary *ours = info[@"ours"];
        // 空 arcList 判不出工具/应用，保留上次判定免误杀补格；
        // 但保存名单里只有咱们工具（原生已选全被主人摘掉、
        // st_* 又被原生过滤）时空弧必然是工具弧，不补格就
        // 永远没图标。保存名单含原生名时空弧不抢判。
        if (original > 0) mode = toolArc ? 1 : 2;
        else if (mode == 1) toolArc = YES;
        else if (STFVSelectedToolIndexes().count > 0) {
            NSArray<NSString *> *saved = STFVSavedSortNames();
            BOOL onlyOurs = saved.count > 0;
            for (NSString *name in saved)
                if (![STFVToolIDs() containsObject:name] &&
                    ![STFVToolNames() containsObject:name])
                    onlyOurs = NO;
            if (onlyOurs) { toolArc = YES; mode = 1; }
        }
        STFVSetMode(cv, mode);
        objc_setAssociatedObject(cv, &STFVArcInfoKey, info,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(cv, &STFVNativeOursKey,
                                 @(ours.count > 0),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (toolArc && ours.count == 0 && STMasterEnabled())
            extras = (NSInteger)STFVSelectedToolIndexes().count;
    }
    // 解析失败绝不靠旧 mode 残留加格：同一 CV 先开工具弧
    // 再开应用弧，mode=1 残留会给应用弧尾部加空格子
    // （视频里一排灰圈），原生 cellForItem 越界只能给
    // 空白灰格。解析不过就原样返回，宁可咱们工具不显示
    // 也不污染原生弧。
    NSString *sig = [NSString stringWithFormat:
        @"count %ld mode %ld extras %ld info %@",
        (long)original, (long)mode, (long)extras,
        info ? info[@"names"] : @"(unparsed)"];
    if (![sig isEqualToString:objc_getAssociatedObject(cv, &STFVLoggedKey)]) {
        objc_setAssociatedObject(cv, &STFVLoggedKey, sig,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        STFVLog(@"count native=%ld mode=%ld extras=%ld oursNative=%@ "
                @"classify=%@ names=%@ cv=%p window=%d master=%d",
                (long)original, (long)mode, (long)extras,
                info ? info[@"ours"] : @"(unparsed)",
                info ? info[@"classify"] : @"(unparsed)",
                info ? info[@"names"] : @"(unparsed)",
                cv, cv.window != nil, STMasterEnabled());
    }
    return original + extras;
}
static NSInteger STFVClassifyCell(UICollectionViewCell *cell) {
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
static STFVToolCell *STFVDequeueToolCell(UICollectionView *cv,
                                         NSIndexPath *indexPath,
                                         NSInteger toolIndex,
                                         NSInteger native) {
    STFVRegisterCV(cv);
    STFVToolCell *cell = [cv
        dequeueReusableCellWithReuseIdentifier:STFVToolCellID
                                  forIndexPath:indexPath];
    [cell configureToolIndex:toolIndex];
    static NSString *lastCellSig;
    NSString *sig = [NSString stringWithFormat:@"%ld/%ld/%ld",
                     (long)indexPath.item, (long)native,
                     (long)toolIndex];
    if (![sig isEqualToString:lastCellSig]) {
        lastCellSig = [sig copy];
        STFVLog(@"cell item=%ld native=%ld tool=%ld frame=%@",
                (long)indexPath.item, (long)native, (long)toolIndex,
                NSStringFromCGRect(cell.frame));
    }
    return cell;
}
static UICollectionViewCell *STFVCellHook(id self, SEL _cmd,
                                          UICollectionView *cv,
                                          NSIndexPath *indexPath) {
    NSNumber *nativeBox = objc_getAssociatedObject(cv, &STFVNativeKey);
    NSInteger native = nativeBox ? nativeBox.integerValue : NSNotFound;
    if (indexPath.section == 0 && STMasterEnabled() &&
        native != NSNotFound) {
        NSDictionary *info = STFVParseArcList(self, native);
        if (!info)
            info = objc_getAssociatedObject(cv, &STFVArcInfoKey);
        NSNumber *toolBox = info ? info[@"ours"][@(indexPath.item)]
                                 : nil;
        if (toolBox && indexPath.item < native)
            return STFVDequeueToolCell(cv, indexPath,
                                       toolBox.integerValue, native);
        if (info && [info[@"toolArc"] boolValue] &&
            indexPath.item >= native &&
            [info[@"ours"] count] == 0) {
            NSArray<NSNumber *> *selected = STFVSelectedToolIndexes();
            NSInteger slot = indexPath.item - native;
            if (slot < (NSInteger)selected.count)
                return STFVDequeueToolCell(
                    cv, indexPath,
                    selected[(NSUInteger)slot].integerValue, native);
        }
    }
    UICollectionViewCell *cell = gSTFVOrigCell
        ? gSTFVOrigCell(self, _cmd, cv, indexPath) : nil;
    // arcList 解析失败才走旧的图标判定，且每次都判（不缓存
    // 一次定终身）：判成工具弧后补格，判成应用弧就撤补格。
    if (indexPath.section == 0 && cell &&
        STFVSelectedToolIndexes().count > 0 &&
        !objc_getAssociatedObject(cv, &STFVArcInfoKey)) {
        NSInteger judged = STFVClassifyCell(cell);
        if (judged != 0 && judged != STFVMode(cv)) {
            STFVLog(@"classify item=%ld judged=%ld cellClass=%@",
                    (long)indexPath.item, (long)judged,
                    NSStringFromClass(cell.class));
            STFVSetMode(cv, judged);
            __weak UICollectionView *weakCV = cv;
            dispatch_async(dispatch_get_main_queue(), ^{
                STFVSyncCV(weakCV, @"classified", NO);
            });
        }
    }
    return cell;
}
// 原生滑选走 HID 事件层（反编译实证），与 sendEvent 平行：
// 它按扇区选最近的格、选中震动、松手同步收菜单派发，
// 咱们 ended 再查 visibleCells 经常查不到格。旧版靠 moved
// 命中记忆 + ended 1.5s/<90pt 触发，真机「滑到震动、松手
// 没启动」就是三道门叠出来的：moved 一滑出格子+14pt 就
// 清记忆（原生扇区比格子大，震动后手指漂出/冲出弧外很
// 常见）、静止按住超过 1.5s 没 moved 事件记忆过期、
// UIKit 给 cancelled 而不是 ended 时直接丢弃。改成原生
// 口径：选中是粘性的——滑到最近格（咱们的）即选中放大
// 变色，漂到弧外空区不丢，只有明确滑到别的格（原生格
// 明显更近）或拉远到取消区才解除；松手/取消用同一道门
// 触发，不设时间过期（手指还按着选中就还有效），菜单被
// HID 先收掉时用选中记忆触发。moved/ended 一律不吞（吞
// 也拦不住 HID，只会断 UIKit 触摸链），原生派发对自制
// cell cast 失败直接返回、st_* 名查不到 case 也直接
// 返回，放行安全。判定全程认触摸对象：第二根手指不抢、
// 不清选中；began 漏掉（多指事件被旧门挡下等）时 moved
// 直接接管，不再整段手势瞎掉。
static __weak UITouch *gSTFVSelectionTouch;
static NSInteger gSTFVSelectedTool = -1;
static CGPoint gSTFVSelectedCenter = {0, 0};
static __weak STFVToolCell *gSTFVSelectedCell;
static NSMutableDictionary<NSValue *, NSValue *> *gSTFVLastPoints;
static CFTimeInterval gSTFVSelectedAt = 0;

// 收集含咱们格子的弧里全部可见格（原生格作竞争者：滑到
// 原生工具时它明显更近，咱们必须让位不误触）。point 与
// 格框统一屏幕坐标，跨 window 不差 origin。菜单已收
// （格子隐藏/alpha 掉）时返回空，调用方靠选中记忆。
static NSArray<NSDictionary *> *STFVVisibleArcCells(void) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (UICollectionView *cv in gSTFVCVs.allObjects) {
        if (!cv.window) continue;
        NSMutableArray<NSDictionary *> *entries =
            [NSMutableArray array];
        BOOL hasOurs = NO;
        for (UICollectionViewCell *cell in cv.visibleCells) {
            BOOL visible = YES;
            for (UIView *v = cell; v; v = v.superview) {
                if (v.hidden || v.alpha < 0.05) {
                    visible = NO; break;
                }
                if (v == cv.window) break;
            }
            if (!visible) continue;
            CGRect frame = cv.window.screen
                ? [cell convertRect:cell.bounds
                  toCoordinateSpace:cv.window.screen.coordinateSpace]
                : [cell convertRect:cell.bounds toView:nil];
            if (frame.size.width <= 8 || frame.size.height <= 8)
                continue;
            NSInteger tool = -1;
            if ([cell isKindOfClass:STFVToolCell.class]) {
                tool = ((STFVToolCell *)cell).toolIndex;
                if (tool < 0) continue;
                hasOurs = YES;
            }
            [entries addObject:@{
                @"cell": cell,
                @"tool": @(tool),
                @"center": [NSValue valueWithCGPoint:
                    CGPointMake(CGRectGetMidX(frame),
                                CGRectGetMidY(frame))],
                @"frame": [NSValue valueWithCGRect:frame],
            }];
        }
        if (hasOurs) [out addObjectsFromArray:entries];
    }
    return out;
}
static CGFloat STFVPointDist(CGPoint a, CGPoint b) {
    return hypot(a.x - b.x, a.y - b.y);
}
static CGFloat STFVSegmentDist(CGPoint p, CGPoint a, CGPoint b) {
    CGFloat dx = b.x - a.x, dy = b.y - a.y;
    CGFloat len2 = dx * dx + dy * dy;
    CGFloat t = len2 > 0
        ? ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2 : 0;
    t = MAX(0, MIN(1, t));
    return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy));
}
static void STFVApplySelectionVisual(STFVToolCell *keep) {
    for (UICollectionView *cv in gSTFVCVs.allObjects)
        for (UICollectionViewCell *cell in cv.visibleCells)
            if ([cell isKindOfClass:STFVToolCell.class])
                [(STFVToolCell *)cell
                    setArcSelected:(cell == keep) animated:YES];
    if (keep) [keep setArcSelected:YES animated:YES];
}
static void STFVSelectTool(NSInteger tool, CGPoint center,
                           STFVToolCell *cell, UITouch *touch,
                           NSString *why) {
    if (tool != gSTFVSelectedTool) {
        gSTFVSelectedAt = CACurrentMediaTime();
        STFVLog(@"touch select tool=%ld via=%@",
                (long)tool, why);
    }
    gSTFVSelectedTool = tool;
    gSTFVSelectedCenter = center;
    gSTFVSelectedCell = cell;
    gSTFVSelectionTouch = touch;
    STFVApplySelectionVisual(cell);
}
static void STFVClearSelection(NSString *why) {
    // 没选中时不扫 visibleCells：began 对 SpringBoard 每
    // 次点按都走这里，高频路径只做常数判断。
    if (gSTFVSelectedTool < 0 && !gSTFVSelectedCell) return;
    if (gSTFVSelectedTool >= 0)
        STFVLog(@"touch deselect tool=%ld why=%@",
                (long)gSTFVSelectedTool, why);
    gSTFVSelectedTool = -1;
    gSTFVSelectedCell = nil;
    gSTFVSelectionTouch = nil;
    STFVApplySelectionVisual(nil);
}
// 按当前触点更新选中。stickyLimit：已选中时漂出多远还
// 算选中（moved 118，松手放宽到 140 容冲出弧外抬手；
// 取消 118）。返回更新后是否选中咱们的工具。
static BOOL STFVEvaluateSelection(CGPoint point,
                                  CGPoint prevPoint,
                                  BOOL hasPrev,
                                  CGFloat stickyLimit,
                                  CGFloat enterRadius,
                                  UITouch *touch,
                                  NSString *why) {
    NSArray<NSDictionary *> *entries = STFVVisibleArcCells();
    if (entries.count == 0)
        return gSTFVSelectedTool >= 0; // 菜单已收，靠记忆
    NSDictionary *nearestOurs = nil, *nearestOther = nil;
    NSDictionary *segNearestOurs = nil;
    NSDictionary *selectedEntry = nil;
    CGFloat distOurs = CGFLOAT_MAX, distOther = CGFLOAT_MAX;
    CGFloat segOurs = CGFLOAT_MAX, segOther = CGFLOAT_MAX;
    BOOL segOK = hasPrev &&
        STFVPointDist(point, prevPoint) <= 160;
    for (NSDictionary *entry in entries) {
        CGPoint center = [entry[@"center"] CGPointValue];
        CGFloat dist = STFVPointDist(point, center);
        CGFloat seg = segOK
            ? STFVSegmentDist(center, prevPoint, point)
            : CGFLOAT_MAX;
        NSInteger tool = [entry[@"tool"] integerValue];
        if (tool >= 0) {
            if (dist < distOurs) {
                distOurs = dist; nearestOurs = entry;
            }
            if (seg < segOurs) {
                segOurs = seg; segNearestOurs = entry;
            }
            if (tool == gSTFVSelectedTool)
                selectedEntry = entry;
        } else {
            if (dist < distOther) {
                distOther = dist; nearestOther = entry;
            }
            if (seg < segOther) segOther = seg;
        }
    }
    // 进入：咱们是最近格且进了扇区（中心 62pt 内或格框
    // 外扩 18pt 内），或快速滑过时轨迹段擦过咱们格心
    // 44pt 内（moved 事件稀疏、终点已冲出弧外也算滑到）。
    // 原生格明显更近时不抢，扇区边界不误触原生工具。
    BOOL entered = NO;
    if (nearestOurs && distOurs <= distOther + 2) {
        CGRect frame = [nearestOurs[@"frame"] CGRectValue];
        entered = distOurs <= enterRadius ||
            CGRectContainsPoint(CGRectInset(frame, -18, -18),
                                point);
    }
    NSDictionary *enterEntry = entered ? nearestOurs : nil;
    if (!entered && segNearestOurs && segOK &&
        segOurs <= 44 && segOurs <= segOther + 2 &&
        distOurs <= stickyLimit &&
        !(distOther < 40 && distOther < distOurs - 8))
        enterEntry = segNearestOurs;
    if (enterEntry) {
        STFVSelectTool([enterEntry[@"tool"] integerValue],
                       [enterEntry[@"center"] CGPointValue],
                       enterEntry[@"cell"], touch, why);
        return YES;
    }
    if (gSTFVSelectedTool < 0) return NO;
    // 粘性保持：漂到空区/弧外不丢选中，只有原生格明显
    // 更近（真滑到原生工具上）或拉远过取消区才解除。
    CGPoint center = selectedEntry
        ? [selectedEntry[@"center"] CGPointValue]
        : gSTFVSelectedCenter;
    CGFloat distSelected = STFVPointDist(point, center);
    if (nearestOther && distOther < distSelected - 8) {
        STFVClearSelection(@"native nearer");
        return NO;
    }
    if (distSelected > stickyLimit) {
        STFVClearSelection(@"pulled away");
        return NO;
    }
    gSTFVSelectedCenter = center;
    gSTFVSelectionTouch = touch;
    if (selectedEntry)
        gSTFVSelectedCell = selectedEntry[@"cell"];
    STFVApplySelectionVisual(gSTFVSelectedCell);
    return YES;
}
static NSValue *STFVTouchKey(UITouch *touch) {
    return [NSValue valueWithNonretainedObject:touch];
}
static void STFVFinishTouch(UITouch *touch, CGPoint point,
                            BOOL pointReliable, BOOL cancelled) {
    NSValue *lastBox = gSTFVLastPoints[STFVTouchKey(touch)];
    BOOL hasLast = lastBox != nil;
    CGPoint lastPoint = hasLast ? lastBox.CGPointValue
                                : gSTFVSelectedCenter;
    // 坐标不可靠（松手时 touch.window 已没了，point 是
    // 窗口坐标冒充屏幕坐标）就用这根手指最后一个可靠
    // 触点：抬手位置离它只有几 pt，拿错坐标系判距离
    // 必误杀。
    CGPoint release = pointReliable ? point : lastPoint;
    if (pointReliable)
        // 松手终点判定进入半径收紧到 48：点按悬浮球开关
        // 菜单不许顺带选中弧上工具；已选中靠粘性 140 容
        // 冲出弧外抬手，快速滑过靠轨迹段判定。
        STFVEvaluateSelection(release, lastPoint, hasLast,
                              cancelled ? 118 : 140, 48, touch,
                              cancelled ? @"cancelled"
                                        : @"ended");
    NSInteger tool = gSTFVSelectedTool;
    CGFloat dist = tool >= 0
        ? STFVPointDist(release, gSTFVSelectedCenter) : -1;
    BOOL fire = tool >= 0 && dist <= (cancelled ? 118 : 140);
    if (tool >= 0 || STFVVisibleArcCells().count > 0)
        STFVLog(@"touch finish phase=%@ tool=%ld fire=%d "
                @"dist=%.0f held=%.2fs point=%@ reliable=%d",
                cancelled ? @"cancelled" : @"ended",
                (long)tool, fire, dist,
                tool >= 0
                    ? CACurrentMediaTime() - gSTFVSelectedAt : 0,
                NSStringFromCGPoint(release), pointReliable);
    STFVClearSelection(@"finish");
    [gSTFVLastPoints removeObjectForKey:STFVTouchKey(touch)];
    if (!fire) return;
    UIImpactFeedbackGenerator *gen =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium];
    [gen impactOccurred];
    STFVToolRun(tool);
}
static BOOL STFVObserveTouch(UITouch *touch, CGPoint point,
                             BOOL pointReliable) {
    if (!gSTFVLastPoints)
        gSTFVLastPoints = [NSMutableDictionary dictionary];
    switch (touch.phase) {
        case UITouchPhaseBegan: {
            // began 不判选中：按在悬浮球上呼出菜单不许顺带
            // 选中弧上工具，滑到才选、点按工具靠 ended 终
            // 点判定。选中主人手指已消失（ended 漏掉）时
            // 旧选中作废，免粘到下一段手势误触发。
            if (gSTFVSelectedTool >= 0 && !gSTFVSelectionTouch)
                STFVClearSelection(@"stale owner");
            if (pointReliable)
                gSTFVLastPoints[STFVTouchKey(touch)] =
                    [NSValue valueWithCGPoint:point];
            return NO;
        }
        case UITouchPhaseMoved:
        case UITouchPhaseStationary: {
            // 选中归属别的手指时不干扰；没选中时任何手指
            // 滑到咱们格都可选中（掌根先按住、滑选手指后
            // 到也不瞎）。began 漏掉的手指 moved 直接接管。
            if (gSTFVSelectionTouch &&
                gSTFVSelectionTouch != touch)
                return NO;
            if (!pointReliable) return NO; // 坏坐标不清选中
            NSValue *lastBox =
                gSTFVLastPoints[STFVTouchKey(touch)];
            STFVEvaluateSelection(
                point,
                lastBox ? lastBox.CGPointValue : point,
                lastBox != nil, 118, 62, touch, @"moved");
            gSTFVLastPoints[STFVTouchKey(touch)] =
                [NSValue valueWithCGPoint:point];
            return NO;
        }
        case UITouchPhaseEnded:
        case UITouchPhaseCancelled: {
            if (gSTFVSelectionTouch &&
                gSTFVSelectionTouch != touch) {
                [gSTFVLastPoints
                    removeObjectForKey:STFVTouchKey(touch)];
                return NO; // 别的手指抬起不触发不清选中
            }
            if (gSTFVSelectedTool < 0 &&
                touch.phase == UITouchPhaseCancelled) {
                [gSTFVLastPoints
                    removeObjectForKey:STFVTouchKey(touch)];
                return NO;
            }
            // 没选中也走 finish 终点判定：began/moved 全漏
            // 的点按、快速滑放，终点/轨迹在咱们格就触发。
            STFVFinishTouch(touch, point, pointReliable,
                            touch.phase ==
                                UITouchPhaseCancelled);
            return NO;
        }
        default:
            return NO;
    }
}
static void STFVPrefsChanged(CFNotificationCenterRef center, void *observer,
                             CFStringRef name, const void *object,
                             CFDictionaryRef info) {
    STFVPrecacheBackground();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(1.0 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        STFVSyncAll(@"prefs changed");
    });
}
static BOOL STFVMethodDefined(Class cls, SEL sel) {
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned i = 0; i < count; i++)
        if (method_getName(methods[i]) == sel) { found = YES; break; }
    if (methods) free(methods);
    return found;
}
static void STInstallFVArcTools(void) {
    if (gSTFVHooksInstalled) return;
    Class cls = objc_getClass("_TtC12floatingView16FVArcTerraceItem");
    if (!cls) cls = NSClassFromString(@"floatingView.FVArcTerraceItem");
    SEL countSel = @selector(collectionView:numberOfItemsInSection:);
    SEL cellSel = @selector(collectionView:cellForItemAtIndexPath:);
    // 不再要求两个数据源方法必须定义在本类：定义在父类
    // （如 FVTerraceItem 基类）时旧版重试 5 次后永久放弃，
    // 呼出弧永远没钩、没图标且日志只有一句 gave up。
    // STFVHookMethod 对继承方法在子类上加覆盖，不动父类，
    // 应用弧等其它 terrace 不受影响。
    BOOL hasCount = cls &&
        class_getInstanceMethod(cls, countSel) != NULL;
    BOOL hasCell = cls &&
        class_getInstanceMethod(cls, cellSel) != NULL;
    if (!cls || !hasCount || !hasCell) {
        static NSInteger attempts = 0;
        static BOOL observing = NO;
        attempts++;
        STFVLogOnce([NSString stringWithFormat:@"arc wait %@ %d %d",
                     cls ? NSStringFromClass(cls) : @"(nil)",
                     hasCount, hasCell],
                    @"arc install wait attempt=%ld class=%@ "
                    @"super=%@ count=%d cell=%d",
                    (long)attempts,
                    cls ? NSStringFromClass(cls) : @"(nil)",
                    cls ? NSStringFromClass(
                              class_getSuperclass(cls))
                        : @"(nil)",
                    hasCount, hasCell);
        // floatingView 可能晚于咱们加载（注入顺序/延迟加载）：
        // bundle 加载监听常驻 + 延时重试拉长，不再 10 秒放弃。
        if (!observing) {
            observing = YES;
            [NSNotificationCenter.defaultCenter
                addObserverForName:NSBundleDidLoadNotification
                object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
                    STInstallFVArcTools();
                }];
        }
        if (attempts <= 8) {
            NSTimeInterval delay = attempts < 3 ? 2 : 10;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(delay * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                STInstallFVArcTools();
            });
        }
        return;
    }
    static BOOL countHooked = NO, cellHooked = NO;
    if (!countHooked)
        countHooked = STFVHookMethod(cls, countSel,
                                     (IMP)STFVCountHook,
                                     (IMP *)&gSTFVOrigCount);
    if (!cellHooked)
        cellHooked = STFVHookMethod(cls, cellSel,
                                    (IMP)STFVCellHook,
                                    (IMP *)&gSTFVOrigCell);
    STFVLog(@"arc hooks class=%@ super=%@ countOwn=%d cellOwn=%d "
            @"hooked=%d/%d orig=%p/%p",
            NSStringFromClass(cls),
            NSStringFromClass(class_getSuperclass(cls)),
            STFVMethodDefined(cls, countSel),
            STFVMethodDefined(cls, cellSel),
            countHooked, cellHooked,
            (void *)gSTFVOrigCount, (void *)gSTFVOrigCell);
    STFVPrecacheBackground(); // 后台预缓存八工具图标
    if (!countHooked || !cellHooked) return; // 下次 bundle 加载再试
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        STFVPrefsChanged,
        CFSTR("com.be-huge.floating-view-prefs-didChange"),
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    gSTFVHooksInstalled = YES;
    STFVLog(@"hooks installed");
}

// SortToolsVC 的 pendingTools/selectedTools 是 Swift [FVToolsInfo]，
// 元素步长 56：+0 icon(UIImage?) +8 iconName +24 iconTitle
// +40 iconSubtitle（后三者 Swift String 16 字节，w1 是 bridge
// object 字，retain/release 都对 w1 做，小字符串/immortal 由
// 运行时按判别位自动跳过——反编译实证它自己就这么 retain
// sortArcTools 的 w1）。数组 buffer：+0 metadata +8 refcount
// +16 count +24 capacity<<1，元素自 +32。
// 追加：swift_allocObject 新 buffer（metadata 借现有非空
// 数组的）、capacity<<1、旧元素逐个 retain 拷贝。所有权
// 泄漏安全（见 STFVAppendTools 内注释）：旧 buffer 不释放、
// 新 buffer 多留一引用，返回析构不碰咱们拼的数组。
// 新元素 icon +1、iconName 走 small string、title/subtitle
// 走 Foundation bridge 转 Swift String（+1）。
static STSwiftReleaseFn STFVBridgeRetainFn(void) {
    static STSwiftReleaseFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (STSwiftReleaseFn)dlsym(RTLD_DEFAULT,
                                     "swift_bridgeObjectRetain");
    });
    return fn;
}
static void STFVRetainToolElement(uint8_t *elem) {
    if (*(void **)elem) CFRetain(*(void **)elem);
    STSwiftReleaseFn retain = STFVBridgeRetainFn();
    if (!retain) return;
    retain((void *)((STSwiftStringWords *)(elem + 8))->w1);
    retain((void *)((STSwiftStringWords *)(elem + 24))->w1);
    retain((void *)((STSwiftStringWords *)(elem + 40))->w1);
}
static BOOL STFVAppendTools(void **arrayPtr, void *metadata,
                            NSArray<NSNumber *> *toolIndexes,
                            STSwiftAllocObjectFn allocObject,
                            STSwiftReleaseFn swiftRelease,
                            STBridgeStringFn bridgeString) {
    if (!toolIndexes.count) return YES;
    void *old = *arrayPtr;
    uint64_t count = 0;
    if (!STFVArraySanity(old, &count) || !metadata) return NO;
    if (count > 0 && !STFVBridgeRetainFn()) return NO;
    uint64_t newCap = count + toolIndexes.count + 4;
    void *fresh = allocObject(metadata, 0x20 + newCap * 56, 7);
    if (!fresh) return NO;
    memset((uint8_t *)fresh + 0x20, 0, newCap * 56);
    uint64_t *words = fresh;
    words[2] = count + toolIndexes.count;
    words[3] = newCap << 1;
    // 泄漏安全口径（2027-01-02 返回闪退 .ips：SortToolsVC
    // dealloc→.cxx_destruct→swift_release_dealloc 坏地址）：
    // 手工拼 Swift 数组 buffer 的所有权只要有一环对不上，
    // 崩的都是返回析构那一刻。宁可泄漏几 KB：旧元素一律
    // retain 拷贝（不偷唯一引用）、旧 buffer 不释放、新
    // buffer 再多留一引用——析构永不跑到咱们拼的 buffer
    // 与元素上，返回不崩。每次进排序页最多泄漏两份数组。
    memmove((uint8_t *)fresh + 0x20, (uint8_t *)old + 0x20,
            count * 56);
    for (uint64_t e = 0; e < count; e++)
        STFVRetainToolElement((uint8_t *)fresh + 0x20 + e * 56);
    NSArray<NSString *> *ids = STFVToolIDs();
    NSArray<NSString *> *names = STFVToolNames();
    NSArray<NSString *> *subtitles = STFVToolSubtitles();
    NSArray<NSString *> *symbols = STFVToolSymbolNames();
    for (NSUInteger k = 0; k < toolIndexes.count; k++) {
        NSInteger i = toolIndexes[k].integerValue;
        if (i < 0 || i >= (NSInteger)ids.count) continue;
        uint8_t *elem =
            (uint8_t *)fresh + 0x20 + (count + k) * 56;
        UIImage *icon = STFVLightSymbolImage(symbols[i]);
        if (!icon) icon = STFVLightSymbolImage(@"qrcode.viewfinder");
        *(void **)(elem + 0) =
            icon ? (__bridge_retained void *)icon : NULL;
        *(STSwiftStringWords *)(elem + 8) = STFVSmallString(ids[i]);
        *(STSwiftStringWords *)(elem + 24) = bridgeString(names[i]);
        *(STSwiftStringWords *)(elem + 40) = bridgeString(subtitles[i]);
    }
    // 旧 buffer 不释放（泄漏，见上）；新 buffer 多留一引用，
    // VC 析构/它换数组时引用只减不归零，咱们拼的 buffer
    // 与元素永不进析构。swiftRelease 参数保留兼容签名。
    (void)swiftRelease;
    if (STFVBridgeRetainFn()) STFVBridgeRetainFn()(fresh);
    *arrayPtr = fresh;
    return YES;
}
// 补齐一个 st_* 元素的 icon/title/subtitle（占位元素三者
// 为空/nil）。返回是否动过。
static BOOL STFVRepairToolElement(uint8_t *elem, NSUInteger idx,
                                  STBridgeStringFn bridgeString) {
    BOOL repaired = NO;
    if (!*(void **)elem) {
        UIImage *icon = STFVLightSymbolImage(
            STFVToolSymbolNames()[idx]);
        if (!icon)
            icon = STFVLightSymbolImage(@"qrcode.viewfinder");
        if (icon) {
            *(void **)elem = (__bridge_retained void *)icon;
            repaired = YES;
        }
    }
    NSString *title = STFVDecodeSwiftString(
        *(STSwiftStringWords *)(elem + 24));
    // 旧空字符串不释放（泄漏安全口径同 append：宁泄漏
    // 不让析构/释放碰咱们改过的字段）。
    if (!title.length) {
        *(STSwiftStringWords *)(elem + 24) =
            bridgeString(STFVToolNames()[idx]);
        repaired = YES;
    }
    NSString *subtitle = STFVDecodeSwiftString(
        *(STSwiftStringWords *)(elem + 40));
    if (!subtitle.length) {
        *(STSwiftStringWords *)(elem + 40) =
            bridgeString(STFVToolSubtitles()[idx]);
        repaired = YES;
    }
    return repaired;
}

static const char STFVSavingKey;
static BOOL STFVSortOffsets(id vc, ptrdiff_t *offPending,
                            ptrdiff_t *offSelected,
                            ptrdiff_t *offPlistKey) {
    static Class cachedClass = nil;
    static ptrdiff_t cached[3] = {-1, -1, -1};
    if (cachedClass != [vc class]) {
        cachedClass = [vc class];
        cached[0] = STFVFindIvarOffset(cachedClass, "pendingTools");
        cached[1] = STFVFindIvarOffset(cachedClass, "selectedTools");
        cached[2] = STFVFindIvarOffset(cachedClass, "plistKey");
        STFVLog(@"sort ivars class=%@ super=%@ pending=%ld "
                @"selected=%ld plistKey=%ld",
                NSStringFromClass(cachedClass),
                NSStringFromClass(class_getSuperclass(cachedClass)),
                (long)cached[0], (long)cached[1], (long)cached[2]);
    }
    *offPending = cached[0];
    *offSelected = cached[1];
    *offPlistKey = cached[2];
    return *offPending > 0 && *offSelected > 0 &&
           *offPlistKey > 0 && *offPending <= 4096 &&
           *offSelected <= 4096 && *offPlistKey <= 4096;
}
static void STFVInjectSortToolsInner(id vc, BOOL reload) {
    // 保存后 3 秒内不注入：它保存走后台队列读 selectedTools，
    // 主线程同时改数组（补占位/append）是竞态崩溃环。
    NSNumber *savingAt = objc_getAssociatedObject(vc, &STFVSavingKey);
    if (savingAt &&
        CACurrentMediaTime() - savingAt.doubleValue < 3)
        return;
    ptrdiff_t offPending, offSelected, offPlistKey;
    if (!STFVSortOffsets(vc, &offPending, &offSelected, &offPlistKey)) {
        STFVLogOnce(@"sort offsets",
                    @"sort inject abort offsets class=%@",
                    NSStringFromClass([vc class]));
        return;
    }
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
        STFVLogOnce([NSString stringWithFormat:@"sort skip %@|%@",
                     title, plistKeyStr],
                    @"sort skip not arc page title=%@ plistKey=%@",
                    title, plistKeyStr);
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
        !STFVArraySanity(*selectedPtr, &selectedCount)) {
        STFVLogOnce(@"sort sanity",
                    @"sort inject abort sanity pending=%p "
                    @"selected=%p title=%@ plistKey=%@",
                    *pendingPtr, *selectedPtr, title, plistKeyStr);
        return;
    }
    // metadata 借非空数组的；两边都空（它工具没加载）放弃。
    void *metadata = pendingCount ? *(void **)*pendingPtr
                     : selectedCount ? *(void **)*selectedPtr : NULL;
    if (!metadata || ((uintptr_t)metadata & 0x7)) {
        STFVLogOnce([NSString stringWithFormat:@"sort meta %llu/%llu",
                     (unsigned long long)pendingCount,
                     (unsigned long long)selectedCount],
                    @"sort inject abort metadata=%p pending=%llu "
                    @"selected=%llu",
                    metadata, (unsigned long long)pendingCount,
                    (unsigned long long)selectedCount);
        return;
    }
    // 校验全部现有元素长得像 FVToolsInfo 再动手：icon 为 nil
    // 或 UIImage、iconName 能解出。任一不符整包放弃，绝不
    // 拿错位步长改它的数组（改坏了保存/释放才崩，最难查）。
    {
        void *buffers[2] = {*pendingPtr, *selectedPtr};
        uint64_t counts[2] = {pendingCount, selectedCount};
        uint64_t total = pendingCount + selectedCount;
        uint64_t decoded = 0;
        for (int b = 0; b < 2; b++) {
            for (uint64_t e = 0; e < counts[b]; e++) {
                uint8_t *elem = (uint8_t *)buffers[b] + 0x20 + e * 56;
                id icon = (__bridge id)*(void **)elem;
                if (icon && ![icon isKindOfClass:UIImage.class]) {
                    STFVLog(@"sort inject abort bad icon b=%d e=%llu",
                            b, (unsigned long long)e);
                    return;
                }
                if (STFVDecodeSwiftString(
                        *(STSwiftStringWords *)(elem + 8)))
                    decoded++;
            }
        }
        // 单个原生名解不出不整包放弃（旧版一坏全弃、八个
        // 永远不塞）；大半解不出才判步长/偏移不对。
        if (total > 0 && decoded * 2 < total) {
            STFVLog(@"sort inject abort decoded=%llu/%llu",
                    (unsigned long long)decoded,
                    (unsigned long long)total);
            return;
        }
    }
    STSwiftAllocObjectFn allocObject = (STSwiftAllocObjectFn)dlsym(
        RTLD_DEFAULT, "swift_allocObject");
    STSwiftReleaseFn swiftRelease = (STSwiftReleaseFn)dlsym(
        RTLD_DEFAULT, "swift_release");
    STBridgeStringFn bridgeString = (STBridgeStringFn)dlsym(
        RTLD_DEFAULT,
        "$sSS10FoundationE36_unconditionallyBridgeFromObjectiveC"
        "ySSSo8NSStringCSgFZ");
    if (!allocObject || !swiftRelease || !bridgeString) {
        STFVLogOnce(@"sort symbols",
                    @"sort inject abort symbols alloc=%p "
                    @"release=%p bridge=%p",
                    (void *)allocObject, (void *)swiftRelease,
                    (void *)bridgeString);
        return;
    }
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
    // 写死名单里，造的是 icon=nil、title/subtitle 空的占位
    // 元素（反编译实证：icon=systemImageNamed(iconName)、
    // title/subtitle 查字典缺省空）。原地补齐空字段。
    // 不再往 allTools 塞：arc 页 allTools 是空单例且本页
    // 从不读它（行数/cell/拖动/保存只读 pending/selected，
    // 反编译实证），塞了只多一份要释放的元素、多一环崩溃面。
    {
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
                if (STFVRepairToolElement(elem, idx, bridgeString))
                    repaired = YES;
            }
        }
        if (repaired) {
            STFVLog(@"sort placeholders repaired pending=%llu "
                    @"selected=%llu",
                    (unsigned long long)pendingCount,
                    (unsigned long long)selectedCount);
            if (reload && [vc respondsToSelector:@selector(tableView)])
                [[vc tableView] reloadData];
        }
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
    STFVLog(@"sort injected toSelected=%lu toPending=%lu "
            @"pending=%llu selected=%llu ok=%d/%d",
            (unsigned long)toSelected.count,
            (unsigned long)toPending.count,
            (unsigned long long)pendingCount,
            (unsigned long long)selectedCount,
            okSelected, okPending);
}

static void STFVInjectSortTools(id vc, BOOL reload) {
    static BOOL injecting = NO;
    if (injecting) return; // reloadData 回调行数时防重入改数组
    injecting = YES;
    @try { STFVInjectSortToolsInner(vc, reload); }
    @finally { injecting = NO; }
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

// 保存入口 updateSortList（反编译实证：保存按钮 action 就是
// 它；它异步到后台队列读 selectedTools 的 iconName 组成
// [String]、直写 plist 文件、发 Darwin 通知、回主线程弹
// 「保存成功」）。主人反馈点保存直接退回桌面：保存前在
// 主线程把 pending/selected 规范化成干净的唯一引用 buffer、
// 补齐 st_* 占位字段、记下将要保存的名单，并让注入在
// 保存后 3 秒内静默，逐环堵死「咱们 append 动过的
// capacity/refcount/共享状态被它异步读崩」与主线程竞态。
static void STFVPrepareSortSave(id vc) {
    ptrdiff_t offPending, offSelected, offPlistKey;
    if (!STFVSortOffsets(vc, &offPending, &offSelected, &offPlistKey))
        return;
    uint8_t *base = (__bridge void *)vc;
    NSString *plistKeyStr = STFVDecodeSwiftString(
        *(STSwiftStringWords *)(base + offPlistKey));
    NSString *title = [vc respondsToSelector:@selector(title)]
        ? [vc title] : nil;
    BOOL isArcPage =
        [title.lowercaseString containsString:@"arc"] ||
        [plistKeyStr.lowercaseString containsString:@"arc"] ||
        [plistKeyStr isEqualToString:@"SortToolsVC"];
    if (!isArcPage) {
        STFVLogOnce([NSString stringWithFormat:@"save skip %@|%@",
                     title, plistKeyStr],
                    @"save prepare skip title=%@ plistKey=%@",
                    title, plistKeyStr);
        return;
    }
    objc_setAssociatedObject(vc, &STFVSavingKey,
                             @(CACurrentMediaTime()),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void **pendingPtr = (void **)(base + offPending);
    void **selectedPtr = (void **)(base + offSelected);
    uint64_t pendingCount = 0, selectedCount = 0;
    if (!STFVArraySanity(*pendingPtr, &pendingCount) ||
        !STFVArraySanity(*selectedPtr, &selectedCount)) {
        STFVLog(@"save prepare abort sanity pending=%p selected=%p",
                *pendingPtr, *selectedPtr);
        return;
    }
    void *metadata = pendingCount ? *(void **)*pendingPtr
                     : selectedCount ? *(void **)*selectedPtr : NULL;
    STSwiftAllocObjectFn allocObject = (STSwiftAllocObjectFn)dlsym(
        RTLD_DEFAULT, "swift_allocObject");
    STBridgeStringFn bridgeString = (STBridgeStringFn)dlsym(
        RTLD_DEFAULT,
        "$sSS10FoundationE36_unconditionallyBridgeFromObjectiveC"
        "ySSSo8NSStringCSgFZ");
    if (!metadata || ((uintptr_t)metadata & 0x7) ||
        !allocObject || !bridgeString) {
        STFVLog(@"save prepare abort metadata=%p alloc=%p bridge=%p",
                metadata, (void *)allocObject, (void *)bridgeString);
        return;
    }
    // 全元素校验，不过就不规范化（原样交给它保存，至少
    // 原生工具名单不被咱们拦下），只记日志定位。
    void *buffers[2] = {*pendingPtr, *selectedPtr};
    uint64_t counts[2] = {pendingCount, selectedCount};
    for (int b = 0; b < 2; b++) {
        for (uint64_t e = 0; e < counts[b]; e++) {
            uint8_t *elem = (uint8_t *)buffers[b] + 0x20 + e * 56;
            id icon = (__bridge id)*(void **)elem;
            if ((icon && ![icon isKindOfClass:UIImage.class]) ||
                !STFVDecodeSwiftString(
                    *(STSwiftStringWords *)(elem + 8))) {
                STFVLog(@"save prepare abort bad element b=%d e=%llu",
                        b, (unsigned long long)e);
                return;
            }
        }
    }
    NSArray<NSString *> *ids = STFVToolIDs();
    for (int b = 0; b < 2; b++) {
        for (uint64_t e = 0; e < counts[b]; e++) {
            uint8_t *elem = (uint8_t *)buffers[b] + 0x20 + e * 56;
            NSString *iconName = STFVDecodeSwiftString(
                *(STSwiftStringWords *)(elem + 8));
            NSUInteger idx = iconName
                ? [ids indexOfObject:iconName] : NSNotFound;
            if (idx != NSNotFound)
                STFVRepairToolElement(elem, idx, bridgeString);
        }
    }
    // 保存前不再规范化换 buffer：换 buffer 本身就是返回
    // 析构崩的嫌疑环（见 append 泄漏安全口径）。数组原样
    // 交给它异步保存，注入静默 3 秒防竞态已足够。
    (void)metadata;
    (void)allocObject;
    NSMutableArray<NSString *> *selectedNames = [NSMutableArray array];
    uint64_t finalCount = 0;
    if (STFVArraySanity(*selectedPtr, &finalCount)) {
        for (uint64_t e = 0; e < finalCount; e++) {
            uint8_t *elem = (uint8_t *)*selectedPtr + 0x20 + e * 56;
            NSString *iconName = STFVDecodeSwiftString(
                *(STSwiftStringWords *)(elem + 8));
            [selectedNames addObject:iconName ?: @"(bad)"];
        }
    }
    STFVLog(@"save prepare plistKey=%@ pending=%llu selected=%llu "
            @"names=%@",
            plistKeyStr, (unsigned long long)pendingCount,
            (unsigned long long)selectedCount,
            [selectedNames componentsJoinedByString:@","]);
}
static void (*STFVOrigSortUpdate)(id, SEL);
static void STFVHookSortUpdate(id self, SEL _cmd) {
    @try { STFVPrepareSortSave(self); }
    @catch (NSException *e) {
        STFVLog(@"save prepare exception %@", e);
    }
    STFVOrigSortUpdate(self, _cmd);
    STFVLog(@"save updateSortList dispatched");
}

void STInstallFloatingViewSortTools(void) {
    static BOOL installed = NO;
    static BOOL observing = NO;
    static BOOL entryLogged = NO;
    if (installed) return;
    // 注入范围实证：ScreenshotTools.plist filter 含
    // com.apple.UIKit，dylib 进所有 UIKit 进程（含设置
    // Preferences）；Settings bundle 不链接 Overlay.m，
    // 排序钩只靠这条注入。%ctor 早期 mainBundle 可能还没
    // 就绪，bundle id 与进程名任一命中即认设置进程，
    // 旧版只认 bundle id、且静默返回，日志里查不到断在哪。
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    NSString *process = NSProcessInfo.processInfo.processName;
    BOOL isPreferences =
        [bundleID isEqualToString:@"com.apple.Preferences"] ||
        [process isEqualToString:@"Preferences"];
    if (!isPreferences) return;
    if (!entryLogged) {
        entryLogged = YES;
        STFVLog(@"sort installer entry process=%@ bundle=%@",
                process, bundleID);
    }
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
        STFVLogOnce(@"sort class wait",
                    @"sort installer waiting SortToolsVC class");
        return;
    }
    // 不再要求必须是 UITableViewController 子类：它若是
    // UIViewController+自带 tableView（注入代码本就用
    // respondsToSelector 探 tableView），旧版在此静默
    // 返回、永不装钩，排序页永远没八个。只要求是
    // UIViewController 且行数方法存在；父类链写进日志定案。
    BOOL isVC = [cls isSubclassOfClass:UIViewController.class];
    BOOL hasRows = class_getInstanceMethod(
        cls, @selector(tableView:numberOfRowsInSection:)) != NULL;
    STFVLogOnce([NSString stringWithFormat:@"sort class %@",
                 NSStringFromClass(cls)],
                @"sort class=%@ super=%@ isVC=%d isTableVC=%d "
                @"hasRows=%d hasUpdate=%d",
                NSStringFromClass(cls),
                NSStringFromClass(class_getSuperclass(cls)),
                isVC,
                [cls isSubclassOfClass:UITableViewController.class],
                hasRows,
                class_getInstanceMethod(
                    cls, @selector(updateSortList)) != NULL);
    if (!isVC || !hasRows) return;
    static BOOL loadHooked = NO, appearHooked = NO;
    static BOOL rowsHooked = NO, updateHooked = NO;
    if (!loadHooked)
        loadHooked = STFVHookMethod(cls, @selector(loadView),
                                    (IMP)STFVHookSortLoadView,
                                    (IMP *)&STFVOrigSortLoadView);
    if (!appearHooked)
        appearHooked = STFVHookMethod(
            cls, @selector(viewWillAppear:),
            (IMP)STFVHookSortViewWillAppear,
            (IMP *)&STFVOrigSortViewWillAppear);
    if (!rowsHooked)
        rowsHooked = STFVHookMethod(
            cls, @selector(tableView:numberOfRowsInSection:),
            (IMP)STFVHookSortNumberOfRows,
            (IMP *)&STFVOrigSortNumberOfRows);
    if (!updateHooked)
        updateHooked = STFVHookMethod(
            cls, @selector(updateSortList),
            (IMP)STFVHookSortUpdate,
            (IMP *)&STFVOrigSortUpdate);
    STFVLog(@"sort tools hooked load=%d appear=%d rows=%d "
            @"update=%d origUpdate=%p",
            loadHooked, appearHooked, rowsHooked, updateHooked,
            (void *)STFVOrigSortUpdate);
    // 行数钩是注入主路（异步填充后靠它补塞）：装上才算
    // installed；没装上保留重试机会，旧版先置 installed
    // 再装钩、结果不查，失败也永不重试。
    if (rowsHooked) installed = YES;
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
            // arc 观察逐指喂：旧版只认单指事件，事件里混进
            // 第二指（掌根/另一指残留）时整段滑选被挡在门
            // 外，原生 HID 照样震动、咱们松手没记忆不触发。
            // 观察内部认触摸对象，第二指不抢不清；一律不
            // 吞，原实现照常放行。touch.window 为 nil 时
            // locationInView: 给的是窗口坐标不是屏幕坐标，
            // 标不可靠，arc 侧改用最后可靠触点判松手。
            for (UITouch *fvTouch in touches) {
                UIWindow *fvWindow = fvTouch.window;
                CGPoint fvPoint = [fvTouch
                    locationInView:fvWindow];
                BOOL fvReliable = fvWindow != nil;
                if (fvWindow && fvWindow.screen)
                    fvPoint = [fvWindow
                        convertPoint:fvPoint
                        toCoordinateSpace:
                            fvWindow.screen.coordinateSpace];
                STFVObserveTouch(fvTouch, fvPoint, fvReliable);
            }
            if (touches.count == 1) {
                UITouch *touch = touches.anyObject;
                UIWindow *touchWindow = touch.window;
                CGPoint point = [touch locationInView:touchWindow];
                CGFloat width = touchWindow.bounds.size.width;
                if (width < 1) width = UIScreen.mainScreen.bounds.size.width;
                STHideStatusBarLongObserveTouch(touch, point);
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
    STInstallFVArcTools(); // floatingView arc 八工具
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
