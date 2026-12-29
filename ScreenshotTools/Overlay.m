#import "STShared.h"
#import "STRecord.h"
#import "STScrollCapture.h"
#import "STEditor.h"
#import "STFreezeSelect.h"
#import "STIcons.h"
#import "STFrame.h"
#import "STWatermark.h"
#import "STAlbumSaver.h"
#import <Photos/Photos.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <string.h>

@interface STOverlayController : UIViewController
@property(nonatomic, strong) UIButton *frameButton;
@property(nonatomic, strong) UIButton *editButton;
@property(nonatomic, strong) UIButton *longButton;
@property(nonatomic, strong) UIView *statusPill;
@property(nonatomic, strong) UIImageView *statusIcon;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic, strong) UIActivityIndicatorView *statusSpinner;
@property(nonatomic) CGFloat statusPillWidth;
@property(nonatomic) BOOL active;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL wasActive;
@property(nonatomic) NSUInteger lifetime;
@property(nonatomic) NSUInteger operation;
@property(nonatomic) NSUInteger toastGeneration;
@property(nonatomic) CFTimeInterval busySince;
@property(nonatomic,copy) NSString *bgSignature;
@property(nonatomic) CFTimeInterval suppressUntil;
@property(nonatomic) CGFloat appliedButtonScale;
- (void)update;
- (void)receive:(NSString *)message;
- (void)toastResult:(NSString *)message ok:(BOOL)ok;
- (void)clearStatus;
@end

// Only the controls take touches; do not make the overlay a key window.
@interface STOverlayWindow : UIWindow
@end
@implementation STOverlayWindow
- (BOOL)canBecomeKeyWindow { return NO; }   // 不抢键盘焦点（避免影响编辑器文字输入）
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    STOverlayController *controller = (STOverlayController *)self.rootViewController;
    if ([view isDescendantOfView:controller.frameButton] || [view isDescendantOfView:controller.editButton] ||
        [view isDescendantOfView:controller.longButton]) return view;
    return nil;
}
@end

static STOverlayWindow *window;
static STOverlayController *controller;

// 结果提示全走系统弹窗（UIAlertController）：套壳成功
// 经 ST_URL_FRAME 进来的 URL 套壳）/失败/自动删除结果都一样，不再用
// 自绘状态胶囊。状态胶囊只保留「处理中…」这类进行中 HUD。
static BOOL gSTResultAlertUp;
static CFTimeInterval gSTResultAlertTime;
static BOOL gSTPendingFrameDeletePrompt;
static void STShowFrameDeletePrompt(void);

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

// 标准/即时/冻结触发：立即隐藏系统预览（无动画），避免抓屏抓到淡出中的缩略图。
static void STDismissSystemScreenshotPreviewWindowImmediately(void) {
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)candidate).windows) {
            NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            if (![cls containsString:@"Screenshot"] || w.hidden) continue;
            w.hidden = YES;
        }
    }
}
static void STDismissSystemScreenshotPreviewWindow(void) {
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)candidate).windows) {
            NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            if (![cls containsString:@"Screenshot"] || w.hidden) continue;
            [UIView animateWithDuration:0.22 animations:^{ w.alpha = 0; } completion:^(BOOL finished) {
                w.hidden = YES;
                w.alpha = 1;
            }];
        }
    }
}

@implementation STOverlayController
- (void)applyConfigurationToButton:(UIButton *)button title:(NSString *)title icon:(NSString *)icon scale:(CGFloat)scale {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.title = title;
    style.image = STIconNamedSized(icon, 15.0 * scale) ?: [UIImage systemImageNamed:@"circle"];
    style.imagePadding = 5 * scale;
    style.contentInsets = NSDirectionalEdgeInsetsMake(6 * scale, 10 * scale, 6 * scale, 10 * scale);
    style.baseForegroundColor = STOverlayButtonTextColor();
    style.baseBackgroundColor = STOverlayButtonBackgroundColor();
    // 按键图标使用 Solar Bold Duotone 彩色双色调（与设置页/按键排序页配色一致）。
    UIColor *iconTint = nil;
    if ([icon isEqualToString:@"frame"]) iconTint = UIColor.systemIndigoColor;
    else if ([icon isEqualToString:@"mkEditCrop"]) iconTint = UIColor.systemOrangeColor;
    else if ([icon isEqualToString:@"long"]) iconTint = UIColor.systemTealColor;
    else if ([icon isEqualToString:@"pair"]) iconTint = UIColor.systemPurpleColor;
    if (iconTint && @available(iOS 15.0, *)) {
        style.imageColorTransformer = ^UIColor *(UIColor *color) { return iconTint; };
    }
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:14 * scale weight:UIImageSymbolWeightSemibold];
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont systemFontOfSize:13 * scale * STOverlayButtonTextScale() weight:UIFontWeightSemibold];
        return updated;
    };
    button.configuration = style;
}
- (UIButton *)button:(NSString *)title icon:(NSString *)icon identifier:(NSString *)identifier {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [self applyConfigurationToButton:button title:title icon:icon scale:STOverlayButtonScale()];
    button.accessibilityIdentifier = [@"com.netskao.screenshottools." stringByAppendingString:identifier];
    button.accessibilityLabel = [title stringByAppendingString:@"并另存到照片"];
    button.accessibilityHint = @"点击后处理当前截图";
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.75;
    button.layer.shadowColor = UIColor.blackColor.CGColor;
    button.layer.shadowOpacity = 0.18;
    button.layer.shadowRadius = 8;
    button.layer.shadowOffset = CGSizeMake(0, 3);
    [button addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.frameButton = [self button:@"套壳" icon:@"frame" identifier:@"deviceframe"];
    self.editButton = [self button:@"编辑" icon:@"mkEditCrop" identifier:@"edit"];
    self.longButton = [self button:@"长截图" icon:@"long" identifier:@"longscreenshot"];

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
    [self refreshButtonBackgrounds];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    self.bgSignature = nil;
    // layer.borderColor 存的是 CGColor 快照，深浅切换时手动刷新语义色。
    self.statusPill.layer.borderColor = UIColor.separatorColor.CGColor;
    [self refreshButtonBackgrounds];
}
- (NSArray<UIButton *> *)orderedButtons {
    NSDictionary<NSString *, UIButton *> *map = @{@"frame": self.frameButton, @"edit": self.editButton,
                                                   @"long": self.longButton};
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ORDER_KEY, ST_DOMAIN));
    NSArray *order = [stored isKindOfClass:NSArray.class] ? stored : nil;
    NSMutableArray<UIButton *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id key in order) {
        if (![key isKindOfClass:NSString.class] || !map[key] || [seen containsObject:key]) continue;
        [result addObject:map[key]]; [seen addObject:key];
    }
    for (NSString *key in @[@"frame", @"edit", @"long"]) {
        if (![seen containsObject:key]) [result addObject:map[key]];
    }
    return result;
}
- (void)refreshButtonBackgrounds {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id hex = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_BG_KEY, ST_DOMAIN));
    CGFloat alpha = STFloatValue(ST_OVERLAY_ALPHA_KEY, 0.84);
    CGFloat scale = STOverlayButtonScale();
    NSString *sig = [NSString stringWithFormat:@"%@|%.3f|%ld|%.2f", [hex isKindOfClass:NSString.class] ? hex : @"auto", alpha,
                     (long)self.traitCollection.userInterfaceStyle, scale];
    if ([sig isEqualToString:self.bgSignature]) return;
    BOOL scaleChanged = fabs(scale - self.appliedButtonScale) > 0.001;
    self.bgSignature = sig;
    self.appliedButtonScale = scale;
    NSArray<NSString *> *titles = @[@"套壳", @"编辑", @"长截图"];
    NSArray<NSString *> *icons = @[@"frame", @"mkEditCrop", @"long"];
    NSArray<UIButton *> *buttons = @[self.frameButton, self.editButton, self.longButton];
    for (NSUInteger i = 0; i < buttons.count; i++) {
        UIButton *button = buttons[i];
        if (scaleChanged) [self applyConfigurationToButton:button title:titles[i] icon:icons[i] scale:scale];
    }
    if (scaleChanged) [self.view setNeedsLayout];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat scale = STOverlayButtonScale();
    CGFloat height = 38.0 * scale;
    NSArray<UIButton *> *ordered = [self orderedButtons];
    NSUInteger visibleCount = 0;
    for (UIButton *button in ordered) if (!button.hidden) visibleCount++;
    // 按键横排（类似 Clippa 的底部悬浮条）：所有可见按键排成一行，从左到右按用户自定义顺序。
    CGFloat gap = 6.0;
    CGFloat maxRowW = MAX(0.0, CGRectGetWidth(area) - 16.0);
    CGFloat width = MIN(104.0 * scale, visibleCount > 0 ? (maxRowW - gap * (visibleCount - 1)) / (CGFloat)visibleCount : 104.0 * scale);
    width = MAX(48.0, width);
    CGFloat rowW = visibleCount > 0 ? width * visibleCount + gap * (visibleCount - 1) : 0.0;
    CGFloat xFrac = MAX(0.0, MIN(1.0, STFloatValue(ST_OVERLAY_X_KEY, 0.42)));
    CGFloat yFrac = MAX(-0.5, MIN(1.0, STFloatValue(ST_OVERLAY_Y_KEY, 0.0)));
    CGFloat availW = MAX(0.0, CGRectGetWidth(area) - rowW - 16.0);
    CGFloat rowX = CGRectGetMinX(area) + 8 + xFrac * availW;
    CGFloat yMax = CGRectGetMaxY(area) - height - 12;            // 0%：安全区底部上方
    CGFloat yMin = CGRectGetMinY(area) + 8;                      // 100%：安全区顶部下方
    CGFloat yBottom = CGRectGetMaxY(self.view.bounds) - height;  // -50%：按键底部贴到屏幕最底端
    CGFloat y = yMax;
    if (visibleCount > 0) {
        if (yFrac >= 0.0) {
            y = yMax - yFrac * MAX(0.0, yMax - yMin);
        } else {
            // 负值：在 0% 基础上继续向下，-50% 正好到达屏幕最底端（可进入底部安全区/Home 条）
            y = yMax + (-yFrac / 0.5) * MAX(0.0, yBottom - yMax);
        }
        y = MAX(yMin, MIN(MAX(yMax, yBottom), y));
    }
    CGFloat x = rowX;
    for (UIButton *button in ordered) {
        if (button.hidden) continue;
        button.frame = CGRectMake(x, y, width, height);
        x += width + gap;
    }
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
- (void)animateButtonsIn {
    [self.view layoutIfNeeded];
    NSArray<UIButton *> *ordered = [self orderedButtons];
    NSInteger style = STOverlayAnimationStyleValue();
    NSUInteger index = 0;
    for (UIButton *button in ordered) {
        if (button.hidden) continue;
        NSTimeInterval delay = 0.10 * index;
        NSTimeInterval duration = 0.34;
        UIViewAnimationOptions options = UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState;
        CGFloat damping = 0.62;
        CGFloat velocity = 0.90;
        if (style == STOverlayAnimationFadeUp) {
            button.transform = CGAffineTransformMakeTranslation(0, 16);
            button.alpha = 0.0;
            duration = 0.24; delay = 0.07 * index;
            [UIView animateWithDuration:duration delay:delay options:options animations:^{
                button.transform = CGAffineTransformIdentity; button.alpha = 1.0;
            } completion:nil];
        } else if (style == STOverlayAnimationScalePop) {
            button.transform = CGAffineTransformMakeScale(0.55, 0.55);
            button.alpha = 0.0;
            duration = 0.42; delay = 0.10 * index;
            [UIView animateWithDuration:duration delay:delay usingSpringWithDamping:0.58 initialSpringVelocity:0.82 options:options animations:^{
                button.transform = CGAffineTransformIdentity; button.alpha = 1.0;
            } completion:nil];
        } else if (style == STOverlayAnimationWave) {
            button.transform = CGAffineTransformMakeTranslation(42, 0);
            button.alpha = 0.0;
            duration = 0.38; delay = 0.14 * index;
            [UIView animateWithDuration:duration delay:delay usingSpringWithDamping:0.72 initialSpringVelocity:1.0 options:options animations:^{
                button.transform = CGAffineTransformIdentity; button.alpha = 1.0;
            } completion:nil];
        } else {
            button.transform = CGAffineTransformMakeTranslation(34, 0);
            button.alpha = 0.0;
            [UIView animateWithDuration:duration delay:delay usingSpringWithDamping:damping initialSpringVelocity:velocity options:options animations:^{
                button.transform = CGAffineTransformIdentity; button.alpha = 1.0;
            } completion:nil];
        }
        index++;
    }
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
    self.frameButton.hidden = !self.active || !STEnabled(ST_FRAME_KEY);
    self.editButton.hidden = !self.active || !STEnabled(ST_EDIT_KEY);
    self.longButton.hidden = !self.active || !STEnabled(ST_LONG_KEY);
    self.frameButton.enabled = self.editButton.enabled = self.longButton.enabled = !self.busy;
    [self refreshButtonBackgrounds];
    [self.view setNeedsLayout];
    BOOL anyVisible = self.frameButton.hidden && self.editButton.hidden && self.longButton.hidden && self.statusPill.hidden;
    BOOL shouldHide = anyVisible;
    if (self.active && !self.wasActive && !shouldHide) {
        self.wasActive = YES;
        [self animateButtonsIn];
    } else if (!self.active) {
        self.wasActive = NO;
    }
    if (shouldHide) {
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
- (void)pressed:(UIButton *)button {
    if (self.busy || !self.active || button.hidden) return;
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    self.busy = YES;
    self.busySince = CACurrentMediaTime();
    NSUInteger op = ++self.operation;
    self.suppressUntil = CACurrentMediaTime() + 1.5;
    self.active = NO;
    self.statusPill.hidden = YES;
    self.statusPill.alpha = 0.0;
    [self.view setNeedsLayout];
    // Buttons vanish immediately on tap; no 7s linger and no waiting for auto-hide.
    for (UIButton *b in @[self.frameButton, self.editButton, self.longButton]) {
        b.hidden = YES;
        b.transform = CGAffineTransformIdentity;
        b.alpha = 1.0;
    }
    window.alpha = 0.0;
    window.hidden = YES;
    // Keep the screenshot model attached while the screenshot-service action
    // reads its backing image. The preview is dismissed after save completion.
    STPost(button == self.frameButton ? ST_FRAME : button == self.longButton ? ST_LONG : ST_EDIT);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.busy && self.operation == op) [self receive:@"截图服务未响应，请检查相册"];
    });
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
        // 套壳成功弹窗后紧跟的「是否删除原图」询问排队到点确定之后，
        // 免得询问弹窗把成功弹窗顶掉、成功文字看不见。
        if (gSTPendingFrameDeletePrompt) {
            gSTPendingFrameDeletePrompt = NO;
            STShowFrameDeletePrompt();
        }
    }]];
    gSTResultAlertUp = YES;
    gSTResultAlertTime = CACurrentMediaTime();
    STPresentSystemAlert(alert);
    [self update];
}
- (void)receive:(NSString *)message {
    if (!self.busy) return;
    self.busy = NO;
    ++self.toastGeneration;
    [self showSystemResult:message ok:[message containsString:@"已"]];
}
// Asynchronous follow-up (auto delete result / URL-CC frame result) that
// arrives without an in-flight overlay operation. Same system alert.
- (void)toastResult:(NSString *)message ok:(BOOL)ok {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.busy) return;
        ++self.toastGeneration;
        [self showSystemResult:message ok:ok];
    });
}
@end

static UIWindow *STFindScreenshotPreviewWindow(void) {
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)candidate).windows) {
            if (w.hidden || w.alpha < 0.05) continue;
            NSString *vcCls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            NSString *winCls = NSStringFromClass(w.class);
            if ([vcCls containsString:@"Screenshot"] || [winCls containsString:@"Screenshot"]) return w;
        }
    }
    return nil;
}
static uint64_t STHashLayerTree(CALayer *layer, uint64_t hash) {
    if (!layer) return hash;
    CALayer *presentation = (CALayer *)layer.presentationLayer;
    CALayer *sample = presentation ?: layer;
    CGRect b = sample.bounds;
    CGPoint p = sample.position;
    CATransform3D t = sample.transform;
    CGFloat values[] = {b.origin.x,b.origin.y,b.size.width,b.size.height,p.x,p.y,t.m11,t.m22,t.m41,t.m42,sample.opacity};
    for (NSUInteger i=0;i<sizeof(values)/sizeof(values[0]);i++) {
        int64_t q = (int64_t)llround(values[i]*2.0);
        hash ^= (uint64_t)q + 0x9e3779b97f4a7c15ULL + (hash<<6) + (hash>>2);
    }
    for (CALayer *child in layer.sublayers) hash = STHashLayerTree(child,hash);
    return hash;
}
static uint64_t STPreviewAnimationSignature(UIWindow *preview) {
    if (!preview) return 0;
    uint64_t hash = 1469598103934665603ULL;
    hash = STHashLayerTree(preview.layer,hash);
    hash ^= preview.subviews.count + 0x9e3779b97f4a7c15ULL + (hash<<6) + (hash>>2);
    return hash;
}
static void STShowStatePresent(void);
static NSInteger gShowAttemptsLeft = 0;
static CFTimeInterval gCaptureArmedUntil = 0;
static NSUInteger gShowGeneration = 0;
static CFTimeInterval gLastScheduledShow = 0;
static void STWaitForPreviewSettle(uint64_t previousSignature, NSInteger stableSamples, NSInteger attempts) {
    NSUInteger generation = gShowGeneration;
    if (controller && CACurrentMediaTime() < controller.suppressUntil) return;
    if (CACurrentMediaTime() > gCaptureArmedUntil) return;
    UIWindow *preview = STFindScreenshotPreviewWindow();
    if (!preview) {
        if (attempts > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.06*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
            if (generation==gShowGeneration) STWaitForPreviewSettle(0,0,attempts-1);
        });
        return;
    }
    uint64_t signature = STPreviewAnimationSignature(preview);
    NSInteger stable = signature == previousSignature ? stableSamples+1 : 0;
    if (stable >= 2 || attempts <= 0) {
        if (generation==gShowGeneration && STFindScreenshotPreviewWindow()) STShowStatePresent();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.06*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        if (generation==gShowGeneration) STWaitForPreviewSettle(signature,stable,attempts-1);
    });
}
static void STShowAttempt(void) { STWaitForPreviewSettle(0,0,60); }
static void STShow(void);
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
static void STShowStatePresent(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (!STEnabled(ST_FRAME_KEY) && !STEnabled(ST_LONG_KEY) && !STEnabled(ST_EDIT_KEY)) return;
    STEnsureOverlayWindow();
    controller.active = YES;
    [controller update];
    NSUInteger life = ++controller.lifetime;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 7*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (controller.lifetime == life) { controller.active = NO; [controller update]; }
    });
}
static void STShow(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (now - gLastScheduledShow < 0.22) return;
    gLastScheduledShow = now;
    gShowGeneration++;
    gShowAttemptsLeft = 20;
    STShowAttempt();
}

static void STOpenEditorFromPasteboard(NSInteger attempts) {
    UIImage *image = nil;
    NSString *transferPath = STEditorTransferPaths().firstObject;
    if (transferPath.length) {
        image = [UIImage imageWithContentsOfFile:transferPath];
        if (image) [[NSFileManager defaultManager] removeItemAtPath:transferPath error:nil];
    }
    if (!image) image = UIPasteboard.generalPasteboard.image;
    if (!image) {
        NSData *data = [UIPasteboard.generalPasteboard dataForPasteboardType:@"public.png"];
        if (data.length) image = [UIImage imageWithData:data];
    }
    if (!image && attempts > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            STOpenEditorFromPasteboard(attempts - 1);
        });
        return;
    }
    if (!image) {
        for (NSString *path in STEditorTransferPaths()) {
            if ([path isEqualToString:transferPath]) continue;
            image = [UIImage imageWithContentsOfFile:path];
            if (image) break;
        }
    }
    if (image) STShowEditorInWindow(image);
    else STPost(ST_SHOW);
}

// ---------------------------------------------------------------- auto delete originals
// The framed result is always written into the "截屏工具" album. The system
// screenshot is never in that album, so album membership + the Photos
// PhotoScreenshot subtype identify the real source. The previous logic trusted
// originalFilename prefixes and otherwise fell back to "the newest image",
// which could select the just-saved tk-n.png instead of the screenshot.
static NSString *const kSTOutputAlbumTitle = @"截屏工具";

static BOOL STAssetIsOurSavedOutput(PHAsset *asset) {
    NSArray<PHAssetResource *> *resources = [PHAssetResource assetResourcesForAsset:asset];
    for (PHAssetResource *resource in resources) {
        NSString *name = resource.originalFilename ?: @"";
        for (NSString *prefix in @[@"tk-", @"pt-", @"cjt-", @"lptk-"]) if ([name hasPrefix:prefix]) return YES;
    }
    return NO;
}
// Every image/video this tweak writes goes into this album, so its members are
// never candidates for the original screenshot.
static NSSet<NSString *> *STOutputAlbumAssetIDs(void) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    @try {
        PHFetchOptions *options = [PHFetchOptions new];
        options.predicate = [NSPredicate predicateWithFormat:@"title == %@", kSTOutputAlbumTitle];
        PHFetchResult<PHAssetCollection *> *albums = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum subtype:PHAssetCollectionSubtypeAny options:options];
        for (PHAssetCollection *album in albums) {
            PHFetchResult<PHAsset *> *assets = [PHAsset fetchAssetsInAssetCollection:album options:nil];
            for (PHAsset *asset in assets) if (asset.localIdentifier.length) [ids addObject:asset.localIdentifier];
        }
    } @catch (__unused NSException *e) {}
    return ids;
}
// The system "截屏" smart album contains only real screenshots.
static NSArray<NSString *> *STScreenshotSmartAlbumIDs(void) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    @try {
        PHFetchOptions *options = [PHFetchOptions new];
        options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
        options.fetchLimit = 24;
        PHFetchResult<PHAssetCollection *> *albums = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum subtype:PHAssetCollectionSubtypeSmartAlbumScreenshots options:nil];
        for (PHAssetCollection *album in albums) {
            PHFetchResult<PHAsset *> *assets = [PHAsset fetchAssetsInAssetCollection:album options:options];
            for (PHAsset *asset in assets) if (asset.localIdentifier.length) [ids addObject:asset.localIdentifier];
            if (ids.count) break;
        }
    } @catch (__unused NSException *e) {}
    return ids;
}
// A usable source must be recent, still in the library and not one of our outputs.
static BOOL STAssetIsRecentSource(PHAsset *asset, NSSet<NSString *> *outputIDs, NSDate *cutoff) {
    if (!asset || !asset.localIdentifier.length) return NO;
    if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) return NO;
    if ([outputIDs containsObject:asset.localIdentifier]) return NO;
    if (STAssetIsOurSavedOutput(asset)) return NO;
    return YES;
}
// 取最近的、最多 want 张原截图（系统「截屏」相簿优先，排除我们保存的输出）。
static NSArray<NSString *> *STFetchRecentScreenshotAssetIDs(NSInteger want) {
    if (want < 1) want = 1;
    @try {
        NSMutableArray<NSString *> *found = [NSMutableArray array];
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-900.0];
        NSSet<NSString *> *outputIDs = STOutputAlbumAssetIDs();
        // 1) 系统「截屏」智能相簿（只有真截图）。
        for (NSString *identifier in STScreenshotSmartAlbumIDs()) {
            if ([found containsObject:identifier]) continue;
            PHFetchResult<PHAsset *> *known = [PHAsset fetchAssetsWithLocalIdentifiers:@[identifier] options:nil];
            PHAsset *asset = known.firstObject;
            if (STAssetIsRecentSource(asset, outputIDs, cutoff)) {
                [found addObject:asset.localIdentifier];
                if ((NSInteger)found.count >= want) return [found copy];
            }
        }
        // 2) 最近图片里带 PhotoScreenshot 标记的。
        PHFetchOptions *options = [PHFetchOptions new];
        options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
        options.fetchLimit = 40;
        PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
        for (PHAsset *asset in result) {
            if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) break;
            if (!STAssetIsRecentSource(asset, outputIDs, cutoff)) continue;
            if ((asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) == 0) continue;
            if ([found containsObject:asset.localIdentifier]) continue;
            [found addObject:asset.localIdentifier];
            if ((NSInteger)found.count >= want) return [found copy];
        }
        // 3) 指纹解析记录过的 ID（只用来补足数量）。
        if ((NSInteger)found.count < want) {
            NSArray<NSString *> *recorded = STReadSourceAssetIdentifiers();
            if (recorded.count) {
                PHFetchResult<PHAsset *> *known = [PHAsset fetchAssetsWithLocalIdentifiers:recorded options:nil];
                for (PHAsset *asset in known) {
                    if ([found containsObject:asset.localIdentifier]) continue;
                    if (STAssetIsRecentSource(asset, outputIDs, cutoff)) {
                        [found addObject:asset.localIdentifier];
                        if ((NSInteger)found.count >= want) break;
                    }
                }
            }
        }
        // Never fall back to "some recent image": deleting a photo that is not a
        // screenshot is worse than keeping the original.
        return [found copy];
    } @catch (NSException *exception) {
        NSLog(@"[ScreenshotTools] source scan failed: %@", exception.reason);
    }
    return @[];
}
static NSArray<NSString *> *STFetchNewestScreenshotAssetIDs(void) {
    return STFetchRecentScreenshotAssetIDs(1);
}

static PHAuthorizationStatus STPhotosReadWriteStatus(void) {
    @try { return [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite]; }
    @catch (__unused NSException *e) { return PHAuthorizationStatusDenied; }
}
// If PhotoKit never asked this process for photo access, request it - but only
// when the main bundle actually carries the usage string (calling the request
// without it makes TCC terminate the process).
static void STRequestPhotosReadWriteIfNeeded(void) {
    if (STPhotosReadWriteStatus() != PHAuthorizationStatusNotDetermined) return;
    id description = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"];
    if (![description isKindOfClass:NSString.class] || ![(NSString *)description length]) return;
    @try {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen) {
            NSLog(@"[ScreenshotTools] photos read-write authorization=%ld", (long)chosen);
        }];
    } @catch (__unused NSException *e) {}
}
static NSString *STShortAutoDeleteError(NSString *message, PHAuthorizationStatus status) {
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        if ([message rangeOfString:@"权限"].location != NSNotFound) return message;
        return [NSString stringWithFormat:@"无相册权限(%ld)", (long)status];
    }
    if ([message rangeOfString:@"只找到"].location != NSNotFound) return @"找不到原截图资产";
    if (!message.length) return @"删除失败";
    return message.length > 20 ? [[message substringToIndex:20] stringByAppendingString:@"…"] : message;
}
static void STShowAutoDeleteResult(BOOL ok, NSInteger count, NSString *message) {
    NSLog(@"[ScreenshotTools] auto-delete result ok=%@ count=%ld detail=%@", ok ? @"YES" : @"NO", (long)count, message ?: @"");
    CFPreferencesSetAppValue(CFSTR("STLastAutoDeleteResult"), (__bridge CFPropertyListRef)(ok ? @"OK" : (message ?: @"failed")), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *text = ok
        ? (count > 1 ? [NSString stringWithFormat:@"已自动删除 %ld 张原图", (long)count] : @"已自动删除原图")
        : [NSString stringWithFormat:@"原图未删：%@", message.length ? message : @"未知原因"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (controller) [controller toastResult:text ok:ok];
    });
}
static void STAutoDeleteAttempt(NSInteger retries, NSString *lastError, NSInteger want) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSArray<NSString *> *assetIDs = STFetchRecentScreenshotAssetIDs(want);
            NSLog(@"[ScreenshotTools] auto-delete attempt left=%ld found=%lu want=%ld lastErr=%@", (long)retries, (unsigned long)assetIDs.count, (long)want, lastError ?: @"");
            if ((NSInteger)assetIDs.count >= want) {
                STWriteSourceAssetIdentifiers(assetIDs);
                STDeleteSourceAssetIdentifiers(assetIDs, ^(BOOL ok, NSString *message) {
                    NSLog(@"[ScreenshotTools] auto-delete originals ok=%@ msg=%@", ok ? @"YES" : @"NO", message ?: @"");
                    if (ok) {
                        STShowAutoDeleteResult(YES, want, nil);
                    } else if (retries > 0) {
                        STAutoDeleteAttempt(retries - 1, message ?: lastError, want);
                    } else {
                        STShowAutoDeleteResult(NO, want, STShortAutoDeleteError(message ?: lastError, STPhotosReadWriteStatus()));
                    }
                });
                return;
            }
            if (retries > 0) { STAutoDeleteAttempt(retries - 1, lastError, want); return; }
            PHAuthorizationStatus status = STPhotosReadWriteStatus();
            NSString *reason;
            if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
                reason = want > 1 ? [NSString stringWithFormat:@"只找到 %lu/%ld 张原截图", (unsigned long)assetIDs.count, (long)want] : @"未找到原截图";
            } else {
                reason = [NSString stringWithFormat:@"无相册权限(%ld)", (long)status];
            }
            STShowAutoDeleteResult(NO, want, reason);
        }
    });
}
static void STAutoDeleteOriginals(NSInteger count, NSInteger retries) {
    STAutoDeleteAttempt(retries, nil, count < 1 ? 1 : count);
}
static void STAutoDeleteRetry(NSInteger retries) {
    STAutoDeleteOriginals(1, retries);
}

// SpringBoard 可以正常读 CFPreferences；把截图服务用到的开关镜像到共享
// frames 目录（截图服务沙盒可读），供其沙盒读不到偏好时兜底。
static void STWriteSharedFlagsMirror(void) {
    NSArray<NSString *> *keys = @[@"STPluginEnabled", @"STDeviceFrameEnabled", @"STSideBySideEnabled",
                                  @"STLongScreenshotEnabled", @"STImageEditEnabled", @"STPairFrameEnabled",
                                  @"STFrameNoKeepOriginal", @"STPairNoKeepOriginal", @"STRecNoKeepOriginalVideo", @"STAskDeleteOriginalEnabled",
                                  @"STAskDeleteFrameOriginal", @"STAskDeletePairOriginal",
                                  @"STAskDeleteLongOriginal", @"STAskDeleteEditOriginal",
                                  @"STRecFrameEnabled", @"STRecAskBGMEnabled", @"STRecBGMMuteOriginal",
                                  @"STWatermarkEnabled", @"STWatermarkMode", @"STWatermarkBlendMode",
                                  @"STWatermarkOpacity", @"STWatermarkBlurRadius",
                                  @"STWatermarkShotEnabled", @"STWatermarkFrameEnabled", @"STWatermarkPairEnabled",
                                  @"STWatermarkLongEnabled", @"STWatermarkRecEnabled"];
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
    // 水印分功能开关：把解析后的开/关状态同步成共享目录里的标记文件（截图服务只认文件）。
    CFStringRef wmKeys[] = {ST_WATERMARK_SHOT_KEY, ST_WATERMARK_FRAME_KEY, ST_WATERMARK_PAIR_KEY, ST_WATERMARK_LONG_KEY, ST_WATERMARK_REC_KEY};
    for (size_t i = 0; i < sizeof(wmKeys) / sizeof(wmKeys[0]); i++) {
        STWatermarkWriteMarker(wmKeys[i], STWatermarkFeatureOption(wmKeys[i]));
    }
}

// 套壳保存成功：由 SpringBoard 弹「是否删除这张原截图？」询问。
// 截图服务进程里的 UIWindow 在本机弹不出来（present 成功但不可见），所以完全交给 SpringBoard。
static void STShowDeleteOriginalPrompt(NSInteger count) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSString *message = count == 1 ? @"是否删除这张原截图？"
                : [NSString stringWithFormat:@"是否删除本次使用的 %ld 张原截图？", (long)count];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图已保存"
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
                STDismissSystemAlert();
                STClearSourceFingerprints();
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                STDismissSystemAlert();
                STAutoDeleteOriginals(count, 12);
            }]];
            STPresentSystemAlert(alert);
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] delete prompt exception: %@", e.reason);
        }
    });
}
static void STShowFrameDeletePrompt(void) { STShowDeleteOriginalPrompt(1); }

// 拼接 / 长截图 保存完成（张数来自通知名后缀）：
// 对应功能的「询问删除原图」开 → 弹询问；否则对应「不保留原图」开 → 静默删除。
static void STHandleMultiSaved(BOOL pair, NSInteger count) {
    if (!STMasterEnabled() || count < 1) return;
    BOOL ask = pair ? STAskDeleteOption(ST_ASK_DELETE_PAIR_KEY) : STAskDeleteOption(ST_ASK_DELETE_LONG_KEY);
    BOOL noKeep = pair && STFlag(ST_PAIR_NO_KEEP_ORIGINAL_KEY, NO);
    if (ask) {
        STShowDeleteOriginalPrompt(count);
    } else if (noKeep) {
        STAutoDeleteOriginals(count, 12);
    }
}

// 套壳保存成功：SpringBoard 里读到的开关最可靠。
// 「套壳询问删除原图」开 → 弹询问；否则「套壳后不保留原图」开 → 静默删除原图。
static void STHandleFrameSaved(void) {
    if (!STMasterEnabled()) return;
    if (STAskDeleteOption(ST_ASK_DELETE_FRAME_KEY)) {
        // 成功系统弹窗刚弹（同一次保存事件）：询问排队到点确定之后。
        if (gSTResultAlertUp &&
            CACurrentMediaTime() - gSTResultAlertTime < 1.0) {
            gSTPendingFrameDeletePrompt = YES;
            return;
        }
        gSTResultAlertUp = NO;
        STShowFrameDeletePrompt();
        return;
    }
    if (STFlag(ST_FRAME_NO_KEEP_ORIGINAL_KEY, NO)) {
        STAutoDeleteRetry(12);
    }
}

// ---------------------------------------------------------------- URL 套壳 / URL 编辑
// 由 ntoria:// 链接触发（任意 App 内的 UIApplication / LSApplicationWorkspace openURL hook 发出 Darwin 通知）。
// 截图预览还在屏上时等同点悬浮「套壳 / 编辑」按键；否则直接抓取当前屏幕画面（UICreateScreenUIImage，同冰蓝 SnapFrame 的做法）。
static UIImage *STURLCreateScreenImage(void) {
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

// URL 套壳去向与框选套壳一致（STFrameResultDestinationValue 三档：
// 相册/粘贴板/询问弹窗）。询问模式先抓屏、再弹窗、后台合成并行，
// 点选早于合成完成记下选择、合成一好立即交付；取消丢弃成品。
// 以下状态只在主线程读写。
static NSUInteger gURLFrameGeneration;
static NSInteger gURLFramePendingChoice = -1;   // -1 未选 0 相册 1 粘贴板 2 取消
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
    if (choice == 1) {
        if (pngData.length)
            [UIPasteboard.generalPasteboard setData:pngData
                                  forPasteboardType:@"public.png"];
        else
            UIPasteboard.generalPasteboard.image = output;
        STShowURLToast(@"URL套壳：已复制到粘贴板", YES);
        return;
    }
    STSaveImageToAlbum(output, @"tk", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!success) { STShowURLToast(@"保存失败，请重试", NO); return; }
            STShowURLToast(builtin ? @"URL套壳：已套壳当前画面（内置）" : @"URL套壳：已套壳当前画面", YES);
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
    if (controller.active) { STPost(ST_FRAME); return; }   // 截图预览正在显示：直接走正常套壳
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
            // 询问模式弹窗期间预编码 PNG，点粘贴板直接交付。
            NSData *png = (output && dest == STFrameResultAsk)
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
                if (dest == STFrameResultPasteboard) {
                    STURLFrameDeliver(output, nil, 1, builtin);
                } else if (dest == STFrameResultAsk) {
                    NSInteger choice = gURLFramePendingChoice;
                    if (choice == 0 || choice == 1) {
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

static void STRunURLEditAction(void) {
    NSInteger triggerMode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
    if (triggerMode >= 1) {
        UIImage *shot = STURLCreateScreenImage();
        if (!shot || !shot.CGImage) { STShowURLToast(@"无法获取当前画面", NO); return; }
        [STFreezeSelectController beginWithImage:shot mode:triggerMode];
        return;
    }
    if (controller.active) { STPost(ST_EDIT); return; }    // 截图预览正在显示：直接走正常编辑
    UIImage *image = STURLCreateScreenImage();
    if (!image || !image.CGImage) { STShowURLToast(@"无法获取当前画面", NO); return; }
    STShowEditorInWindowCaptured(image);   // 抓屏图片：没有相册原图可删
}

// ---------------------------------------------------------------- 截屏入口源头拦截
// 标准/即时/冻结模式：hook SpringBoard 截屏入口，不调用原实现，
// 系统截图预览/快门动画/相册保存根本不发生，自己抓屏直接进框选。
// triggerMode=0 或插件禁用时完全走原实现，原生截图行为不变。
// 入口找不到/签名不符时不装 hook 并 NSLog，安全降级为原生截图。
extern void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old);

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
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSInteger triggerMode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
    if (!STMasterEnabled() || triggerMode < 1) return NO;
    CFTimeInterval now = CACurrentMediaTime();
    // 同一次手势可能先后命中两个入口（外层调内层）：0.8s 内只处理一次。
    if (now - gSTLastInterceptTime < 0.8) return YES;
    gSTLastInterceptTime = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([STFreezeSelectController isCropActive]) {
            // 会话中再次触发 = 取消框选（toggle），不叠层。
            [STFreezeSelectController cancelCrop];
            return;
        }
        // 稍等手势 UI（辅助触控菜单等）收起再抓屏，画面干净；
        // 系统快门闪光不会发生（原实现未调用），无需等闪光。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STURLCreateScreenImage();
            if (shot && shot.CGImage) {
                [STFreezeSelectController beginWithImage:shot mode:triggerMode];
            } else {
                STShowURLToast(@"无法获取当前画面", NO);
            }
        });
    });
    return YES;
}

// ---------------------------------------------------------------- 自定义触发
// 手势（左/右下角上滑）/ 锁屏键长按 / 音量键长按·双击，全部默认关。
// 触发动作与截屏入口拦截一致：按当前触发模式进框选（原生模式时用
// 标准模式），会话中再触发 = 取消框选；锁屏时不触发。实体键路径与
// 滚动长截图/自救神器同款真机验证值：音量+ 102、音量- 103、锁屏 104，
// 音量走 SBVolumeControl handleVolumeButtonWithType:down:，锁屏走
// SpringBoard _handlePhysicalButtonEvent: 的 press phase（force 恒 0）。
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

static void STTriggerCustomScreenshot(NSString *source) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CFPreferencesAppSynchronize(ST_DOMAIN);
        if (!STMasterEnabled() || STCustomTriggerDeviceLocked()) return;
        CFTimeInterval now = CACurrentMediaTime();
        if (now - gSTCustomTriggerLast < 0.8) return; // 多路同按去重
        gSTCustomTriggerLast = now;
        if ([STFreezeSelectController isCropActive]) {
            [STFreezeSelectController cancelCrop]; // 会话中再触发 = 取消
            return;
        }
        NSInteger mode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
        if (mode < 1 || mode > 3) mode = 1; // 原生模式下自定义触发用标准模式
        NSLog(@"[ScreenshotTools] custom trigger: %@", source);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STURLCreateScreenImage();
            if (shot && shot.CGImage)
                [STFreezeSelectController beginWithImage:shot mode:mode];
            else
                STShowURLToast(@"无法获取当前画面", NO);
        });
    });
}

// ---- 手势：左/右下角上滑到自定义高度震动，松手仍在位置点才触发 ----
// 位置点 = 上滑距离落在目标高度 ±18pt 内；震动后继续上滑或下滑离开
// 位置点再松手不触发（回到位置点松手仍可触发）。角落热区 56×48pt
// 会占用该角落的点按（窗口只命中两角、其余触摸穿透）。
@interface STCornerTriggerWindow : UIWindow
@property(nonatomic, strong) UIView *leftZone;
@property(nonatomic, strong) UIView *rightZone;
@end
@implementation STCornerTriggerWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.leftZone && CGRectContainsPoint(self.leftZone.frame, point))
        return self.leftZone;
    if (self.rightZone && CGRectContainsPoint(self.rightZone.frame, point))
        return self.rightZone;
    return nil; // 角落以外全部穿透到下面 App
}
@end

@interface STCornerTriggerTarget : NSObject
@property(nonatomic, weak) UIPanGestureRecognizer *activePan;
@property(nonatomic) CGFloat targetHeight;
@property(nonatomic) BOOL inZone;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
@end
@implementation STCornerTriggerTarget
- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (!STMasterEnabled() || !STGestureTriggerEnabled()) {
        self.activePan = nil;
        self.inZone = NO;
        return;
    }
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            self.activePan = pan;
            self.targetHeight = STGestureTriggerHeight();
            self.inZone = NO;
            break;
        case UIGestureRecognizerStateChanged: {
            if (self.activePan != pan) return;
            CGPoint translation = [pan translationInView:pan.view.window];
            CGFloat distance = -translation.y; // 上滑距离
            BOOL zone = fabs(translation.x) <= 80.0 &&
                distance >= self.targetHeight - 18.0 &&
                distance <= self.targetHeight + 18.0;
            if (zone && !self.inZone) {
                UIImpactFeedbackGenerator *feedback =
                    [[UIImpactFeedbackGenerator alloc]
                        initWithStyle:UIImpactFeedbackStyleMedium];
                [feedback prepare];
                [feedback impactOccurred]; // 到位置点震动
            }
            self.inZone = zone;
            break;
        }
        case UIGestureRecognizerStateEnded:
            if (self.activePan == pan && self.inZone)
                STTriggerCustomScreenshot(@"corner swipe");
            self.activePan = nil;
            self.inZone = NO;
            break;
        default: // Cancelled / Failed：不触发
            self.activePan = nil;
            self.inZone = NO;
            break;
    }
}
@end

static STCornerTriggerWindow *gSTCornerWindow = nil;
static STCornerTriggerTarget *gSTCornerTarget = nil;

static void STUpdateCornerTriggerWindow(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (!STMasterEnabled() || !STGestureTriggerEnabled()) {
        gSTCornerWindow.hidden = YES;
        return;
    }
    UIWindowScene *scene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *s = (UIWindowScene *)candidate;
        if (s.screen != UIScreen.mainScreen ||
            s.activationState != UISceneActivationStateForegroundActive) continue;
        scene = s;
        if (s.keyWindow) break;
    }
    if (gSTCornerWindow &&
        (!gSTCornerWindow.windowScene ||
         gSTCornerWindow.windowScene.activationState ==
             UISceneActivationStateUnattached)) {
        gSTCornerWindow.hidden = YES;
        gSTCornerWindow = nil;
    }
    if (!gSTCornerWindow) {
        gSTCornerWindow = scene
            ? [[STCornerTriggerWindow alloc] initWithWindowScene:scene]
            : [[STCornerTriggerWindow alloc]
                  initWithFrame:UIScreen.mainScreen.bounds];
        gSTCornerWindow.backgroundColor = UIColor.clearColor;
        gSTCornerWindow.opaque = NO;
        // 低于框选窗（Alert+12000），高于悬浮按键窗（Alert+10000）。
        gSTCornerWindow.windowLevel = UIWindowLevelAlert + 11000;
        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        gSTCornerWindow.rootViewController = root;
        if (!gSTCornerTarget) gSTCornerTarget = [STCornerTriggerTarget new];
        for (NSInteger side = 0; side < 2; side++) {
            UIView *zone = [UIView new];
            zone.backgroundColor = UIColor.clearColor;
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
                initWithTarget:gSTCornerTarget
                        action:@selector(handlePan:)];
            pan.maximumNumberOfTouches = 1;
            [zone addGestureRecognizer:pan];
            [root.view addSubview:zone];
            if (side == 0) gSTCornerWindow.leftZone = zone;
            else gSTCornerWindow.rightZone = zone;
        }
    }
    CGRect bounds = scene ? scene.coordinateSpace.bounds
                          : UIScreen.mainScreen.bounds;
    gSTCornerWindow.frame = bounds;
    CGFloat zoneW = 56.0, zoneH = 48.0;
    gSTCornerWindow.leftZone.frame =
        CGRectMake(0, bounds.size.height - zoneH, zoneW, zoneH);
    gSTCornerWindow.rightZone.frame =
        CGRectMake(bounds.size.width - zoneW,
                   bounds.size.height - zoneH, zoneW, zoneH);
    gSTCornerWindow.leftZone.autoresizingMask =
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleRightMargin;
    gSTCornerWindow.rightZone.autoresizingMask =
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleLeftMargin;
    STExcludeFromSnapshotRecursive(gSTCornerWindow);
    gSTCornerWindow.hidden = NO;
}

// ---- 实体键：锁屏长按 / 音量长按·双击 ----
static const long long kSTVolumeUpType = 102;
static const long long kSTVolumeDownType = 103;
static const long long kSTPowerButtonType = 104;

typedef void (*STVolumeButtonIMP)(id, SEL, long long, BOOL);
typedef BOOL (*STPhysicalButtonIMP)(id, SEL, id);
static STVolumeButtonIMP gSTOrigVolumeButton = NULL;
static STPhysicalButtonIMP gSTOrigPhysicalButton = NULL;
static BOOL gSTVolumeHookInstalled = NO;
static BOOL gSTPhysicalHookInstalled = NO;

// 锁屏键状态
static BOOL gSTLockDown = NO;
static BOOL gSTLockLongArmed = NO;
static NSUInteger gSTLockGeneration = 0;
// 音量键状态（SBVolumeControl 主路径：待判定按压先扣住不调音量，
// 判定为普通单按才回放 down/up；长按/双击命中则吞掉不调音量）
static __weak id gSTVolumeControlSelf = nil;
static BOOL gSTVolumeHeld[2] = {NO, NO}; // 102/103 物理按下中
static BOOL gSTVolPending = NO;          // 有一按待判定
static long long gSTVolPendingType = 0;  // 待判定按压的键（改选后回放不串键）
static BOOL gSTVolFirstUpSeen = NO;      // 待判定按压已松开（等双击）
static BOOL gSTVolTriggered = NO;        // 已触发长按/双击，吞松开
static BOOL gSTVolReplayedDown = NO;     // 已回放 down，松开要放行
static CFTimeInterval gSTVolFirstDownTime = 0;
static NSUInteger gSTVolGeneration = 0;
// 音量 fallback（SBVolumeControl hook 不可用时只检测不吞键，音量照常变）
static BOOL gSTFallbackVolPending = NO;
static BOOL gSTFallbackVolDown = NO;
static BOOL gSTFallbackVolFirstUpSeen = NO;
static BOOL gSTFallbackVolTriggered = NO;
static CFTimeInterval gSTFallbackVolFirstDownTime = 0;
static NSUInteger gSTFallbackVolGeneration = 0;

static long long STSelectedVolumeType(void) {
    return STVolumeTriggerButton() == 1 ? kSTVolumeDownType
                                         : kSTVolumeUpType;
}
static BOOL STVolumeTriggerActive(void) {
    return STMasterEnabled() &&
        (STVolumeLongTriggerEnabled() || STVolumeDoubleTriggerEnabled());
}

// 结束待判定按压：replay=YES 且未触发时把扣住的 down（及已见的 up）
// 回放给系统，普通单按音量照常走一格；仍按住时回放 down 后松开放行。
static void STFlushVolumePending(BOOL replay) {
    if (!gSTVolPending) return;
    BOOL shouldReplay = replay && !gSTVolTriggered &&
        gSTOrigVolumeButton && gSTVolumeControlSelf;
    BOOL upSeen = gSTVolFirstUpSeen;
    long long type = gSTVolPendingType;
    gSTVolPending = NO;
    gSTVolPendingType = 0;
    gSTVolFirstUpSeen = NO;
    gSTVolTriggered = NO;
    gSTVolGeneration++;
    if (shouldReplay) {
        gSTOrigVolumeButton(gSTVolumeControlSelf,
            sel_registerName("handleVolumeButtonWithType:down:"),
            type, YES);
        if (upSeen)
            gSTOrigVolumeButton(gSTVolumeControlSelf,
                sel_registerName("handleVolumeButtonWithType:down:"),
                type, NO);
        else
            gSTVolReplayedDown = YES;
    }
}

static void STCancelLockLong(void) {
    gSTLockLongArmed = NO;
    gSTLockGeneration++;
}

// 设置变化：手势窗显隐刷新；待判定音量按压回放防吞键；锁屏计时作废。
static void STCustomTriggersSettingsChanged(void) {
    STFlushVolumePending(YES);
    STCancelLockLong();
    STUpdateCornerTriggerWindow();
}

static void STVolumeButtonHook(id self, SEL _cmd, long long type, BOOL isDown) {
    STVolumeButtonIMP orig = gSTOrigVolumeButton;
    if (!orig) return;
    gSTVolumeControlSelf = self;
    if (type != kSTVolumeUpType && type != kSTVolumeDownType) {
        orig(self, _cmd, type, isDown);
        return;
    }
    NSInteger idx = type == kSTVolumeUpType ? 0 : 1;
    BOOL wasHeld = gSTVolumeHeld[idx];
    gSTVolumeHeld[idx] = isDown;
    if (isDown && gSTLockDown) STCancelLockLong(); // 电源+音量截图组合不误触
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (type != STSelectedVolumeType() || !STVolumeTriggerActive()) {
        if (isDown) STFlushVolumePending(YES); // 另一颗键/已关闭：先放行待判定
        else if (type == STSelectedVolumeType()) gSTVolReplayedDown = NO;
        orig(self, _cmd, type, isDown);
        return;
    }
    // 以下为选中的音量键且长按/双击至少开一项：按压先扣住判定。
    if (isDown) {
        if (wasHeld) return; // 重复 down（连发）吞掉，判定只看首按
        CFTimeInterval now = CACurrentMediaTime();
        if (gSTVolPending && gSTVolFirstUpSeen) {
            if (STVolumeDoubleTriggerEnabled() &&
                now - gSTVolFirstDownTime <= STVolumeDoubleInterval()) {
                gSTVolTriggered = YES;
                gSTVolFirstUpSeen = NO;
                gSTVolGeneration++;
                STTriggerCustomScreenshot(@"volume double");
                return; // 第二按吞掉，不调音量
            }
            STFlushVolumePending(YES); // 超间隔：上一按按普通单按回放
        }
        gSTVolPending = YES;
        gSTVolPendingType = type;
        gSTVolFirstUpSeen = NO;
        gSTVolTriggered = NO;
        gSTVolReplayedDown = NO;
        gSTVolFirstDownTime = now;
        NSUInteger generation = ++gSTVolGeneration;
        if (STVolumeDoubleTriggerEnabled()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(STVolumeDoubleInterval() * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (!gSTVolPending || gSTVolGeneration != generation ||
                    gSTVolTriggered) return;
                if (gSTVolFirstUpSeen) {
                    STFlushVolumePending(YES); // 单按确认，回放一格音量
                } else if (!STVolumeLongTriggerEnabled()) {
                    STFlushVolumePending(YES); // 只开双击：按住超间隔放行连发
                }
                // 双开且仍按住：等长按计时或松开再判定
            });
        }
        if (STVolumeLongTriggerEnabled()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(STVolumeLongDuration() * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (!gSTVolPending || gSTVolGeneration != generation ||
                    gSTVolTriggered || gSTVolFirstUpSeen) return;
                gSTVolTriggered = YES;
                gSTVolGeneration++;
                STTriggerCustomScreenshot(@"volume long press");
            });
        }
        return; // down 扣住
    }
    // 松开
    if (gSTVolTriggered) {
        gSTVolPending = NO;
        gSTVolPendingType = 0;
        gSTVolTriggered = NO;
        gSTVolFirstUpSeen = NO;
        gSTVolGeneration++;
        return; // 已触发，吞松开不调音量
    }
    if (gSTVolPending) {
        gSTVolFirstUpSeen = YES;
        if (!STVolumeDoubleTriggerEnabled() ||
            CACurrentMediaTime() - gSTVolFirstDownTime >
                STVolumeDoubleInterval())
            STFlushVolumePending(YES); // 不等双击/已超间隔：普通单按回放
        // 否则等双击间隔到期或第二按
        return;
    }
    if (gSTVolReplayedDown) gSTVolReplayedDown = NO;
    orig(self, _cmd, type, isDown);
}

// fallback 音量检测（无 SBVolumeControl hook 时）：不吞键，只认长按/双击。
static void STFallbackVolumeEvent(long long type, BOOL isDown) {
    if (type != STSelectedVolumeType() || !STVolumeTriggerActive()) {
        if (isDown) {
            gSTFallbackVolPending = NO;
            gSTFallbackVolGeneration++;
        }
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (isDown) {
        if (gSTFallbackVolDown) return;
        gSTFallbackVolDown = YES;
        if (gSTFallbackVolPending && gSTFallbackVolFirstUpSeen &&
            STVolumeDoubleTriggerEnabled() &&
            now - gSTFallbackVolFirstDownTime <= STVolumeDoubleInterval()) {
            gSTFallbackVolTriggered = YES;
            gSTFallbackVolFirstUpSeen = NO;
            gSTFallbackVolGeneration++;
            STTriggerCustomScreenshot(@"volume double (fallback)");
            return;
        }
        gSTFallbackVolPending = YES;
        gSTFallbackVolFirstUpSeen = NO;
        gSTFallbackVolTriggered = NO;
        gSTFallbackVolFirstDownTime = now;
        NSUInteger generation = ++gSTFallbackVolGeneration;
        if (STVolumeLongTriggerEnabled()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(STVolumeLongDuration() * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (!gSTFallbackVolPending ||
                    gSTFallbackVolGeneration != generation ||
                    gSTFallbackVolTriggered || !gSTFallbackVolDown) return;
                gSTFallbackVolTriggered = YES;
                STTriggerCustomScreenshot(@"volume long press (fallback)");
            });
        }
    } else {
        gSTFallbackVolDown = NO;
        if (gSTFallbackVolTriggered) {
            gSTFallbackVolPending = NO;
            gSTFallbackVolTriggered = NO;
            gSTFallbackVolGeneration++;
        } else if (gSTFallbackVolPending) {
            gSTFallbackVolFirstUpSeen = YES;
            if (!STVolumeDoubleTriggerEnabled())
                gSTFallbackVolPending = NO;
        }
    }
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
                        CFPreferencesAppSynchronize(ST_DOMAIN);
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
                                STTriggerCustomScreenshot(@"lock long press");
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
                    if (!gSTVolumeHookInstalled)
                        STFallbackVolumeEvent(pressType, isDown);
                }
            }
        }
    } @catch (__unused NSException *e) {}
    // 原实现照常放行：短按锁屏/Siri/音量行为不变（音量主路径的吞键
    // 只发生在 SBVolumeControl 层，这里不拦）。
    if (gSTOrigPhysicalButton)
        return gSTOrigPhysicalButton(self, _cmd, event);
    return NO;
}

static BOOL STCustomTriggerSignatureOK(Method method, BOOL volume) {
    if (!method) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return NO;
    unsigned args = method_getNumberOfArguments(method);
    char argType[8] = {0};
    if (volume) {
        if (encoding[0] != 'v' || args != 4) return NO;
        method_getArgumentType(method, 2, argType, sizeof(argType));
        if (!strchr("qQlLiI", argType[0])) return NO;
        method_getArgumentType(method, 3, argType, sizeof(argType));
        return argType[0] == 'B' || argType[0] == 'c';
    }
    if (!strchr("vBc", encoding[0]) || args != 3) return NO;
    method_getArgumentType(method, 2, argType, sizeof(argType));
    return argType[0] == '@';
}

static void STInstallCustomTriggerHooks(void) {
    if (!gSTVolumeHookInstalled) {
        Class volumeClass = objc_getClass("SBVolumeControl");
        Method method = volumeClass ? class_getInstanceMethod(volumeClass,
            sel_registerName("handleVolumeButtonWithType:down:")) : NULL;
        if (STCustomTriggerSignatureOK(method, YES)) {
            gSTOrigVolumeButton =
                (STVolumeButtonIMP)method_getImplementation(method);
            method_setImplementation(method, (IMP)STVolumeButtonHook);
            gSTVolumeHookInstalled = YES;
            NSLog(@"[ScreenshotTools] volume trigger hook installed");
        }
    }
    if (!gSTPhysicalHookInstalled) {
        Class sbClass = objc_getClass("SpringBoard");
        Method method = sbClass ? class_getInstanceMethod(sbClass,
            sel_registerName("_handlePhysicalButtonEvent:")) : NULL;
        if (STCustomTriggerSignatureOK(method, NO)) {
            gSTOrigPhysicalButton =
                (STPhysicalButtonIMP)method_getImplementation(method);
            method_setImplementation(method, (IMP)STPhysicalButtonHook);
            gSTPhysicalHookInstalled = YES;
            NSLog(@"[ScreenshotTools] physical button trigger hook installed");
        }
    }
    if (!gSTVolumeHookInstalled || !gSTPhysicalHookInstalled) {
        // 类未注册/签名不符：延迟重试几次，仍不行就降级（手势照常，
        // 音量走 physical fallback 或不可用），绝不崩 SpringBoard。
        static NSInteger attempts = 0;
        if (attempts < 3) {
            attempts++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                STInstallCustomTriggerHooks();
            });
        } else {
            NSLog(@"[ScreenshotTools] custom trigger hooks incomplete "
                  @"volume=%d physical=%d",
                  gSTVolumeHookInstalled, gSTPhysicalHookInstalled);
        }
    }
}

static void STInstallCustomTriggers(void) {
    STInstallCustomTriggerHooks();
    STUpdateCornerTriggerWindow();
    static BOOL observing = NO;
    if (!observing) {
        observing = YES;
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *note) {
                STUpdateCornerTriggerWindow();
            }];
    }
}

static void STHookTakeScreenshot(id self, SEL _cmd) {
    if (STHandleScreenshotIntercept()) return;
    if (STOrigTakeScreenshot) STOrigTakeScreenshot(self, _cmd);
}

static void STHookTakeScreenshotAndEdit(id self, SEL _cmd, BOOL edit) {
    if (STHandleScreenshotIntercept()) return;
    if (STOrigTakeScreenshotAndEdit) STOrigTakeScreenshotAndEdit(self, _cmd, edit);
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

static void STNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    NSDictionary *payload = info ? [(__bridge NSDictionary *)info copy] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        // 截图服务的水印诊断（通知名带数据，SpringBoard 存进 CFPreferences 供设置页显示）
        if ([event hasPrefix:@"com.netskao.screenshottools.wmd."]) {
            NSArray<NSString *> *p = [[event substringFromIndex:@"com.netskao.screenshottools.wmd.".length] componentsSeparatedByString:@"."];
            if (p.count >= 11) {
                NSString *diag = [NSString stringWithFormat:@"shot=%@ frame=%@ pair=%@ long=%@ allowed=%@ ready=%@ img=%@ mode=%@ blend=%@ op=%@%% blur=%@%%",
                                  p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8], p[9], p[10]];
                CFPreferencesSetAppValue(CFSTR("STWatermarkLastDiag"), (__bridge CFPropertyListRef)diag, ST_DOMAIN);
                CFPreferencesAppSynchronize(ST_DOMAIN);
            }
            return;
        }
        // 拼接/长截图 保存完成事件（通知名里带类型和张数）：
        // com.netskao.screenshottools.saved.pair.N / saved.long.N
        if ([event hasPrefix:@"com.netskao.screenshottools.saved.pair."] || [event hasPrefix:@"com.netskao.screenshottools.saved.long."]) {
            BOOL pair = [event rangeOfString:@".saved.pair."].location != NSNotFound;
            NSInteger cnt = [[event pathExtension] integerValue];
            STHandleMultiSaved(pair, cnt);
            return;
        }
        CFStringRef key = (__bridge CFStringRef)event;
        NSUInteger sourceCount = [payload[@"count"] unsignedIntegerValue];
        NSMutableArray<NSData *> *sourceFingerprints = [NSMutableArray array];
        for(id item in payload[@"fingerprints"]) if([item isKindOfClass:NSString.class]) {
            NSData *d=[[NSData alloc] initWithBase64EncodedString:item options:0];
            if(d.length) [sourceFingerprints addObject:d];
        }
        if (CFEqual(key, ST_CAPTURE)) {
            CFTimeInterval now = CACurrentMediaTime();
            BOOL newCapture = now > gCaptureArmedUntil || now - gLastScheduledShow > 1.0;
            gCaptureArmedUntil = now + 10.0;
            // 上一次操作若已超过 8 秒仍处于 busy（例如弹窗没弹出来），自动复位，避免后续点击全部被忽略。
            if (newCapture && controller.busy && controller.busySince > 0 && now - controller.busySince > 8.0) {
                controller.busy = NO;
                [controller clearStatus];
            }
            if (newCapture) {
                CFPreferencesAppSynchronize(ST_DOMAIN);
                NSInteger triggerMode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
                if (triggerMode >= 1) {
                    // 标准/即时/冻结已在截屏入口源头拦截，正常不会走到这里。
                    // 走到这里说明入口 hook 未命中：保持原生截图预览不变
                    // （安全降级），不再事后删相册、不叠加框选。
                    NSLog(@"[ScreenshotTools] system screenshot reached preview in triggerMode=%ld; intercept hook may have missed", (long)triggerMode);
                    return;
                }
                STShow();
            }
        }
        else if (CFEqual(key, ST_SHOW)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            if ((NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0) >= 1) return;   // 标准/即时/冻结：不显示旧横排按键
            CFTimeInterval now = CACurrentMediaTime();
            if (gCaptureArmedUntil > now && (now - gLastScheduledShow) < 0.5) return;
            STShow();
        }
        else if (CFEqual(key, ST_HIDE)) {
            gCaptureArmedUntil = 0;
            gShowGeneration++;
            controller.active = NO;
            if (!controller.busy) [controller clearStatus];
            [controller update];
        }
        else if (CFEqual(key, ST_CHANGED)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STWriteSharedFlagsMirror();
            STCustomTriggersSettingsChanged();
            [controller update];
        }
        else if (CFEqual(key, ST_EDIT_SHOW)) {
            controller.active = NO; controller.busy = NO; controller.suppressUntil = 0;
            [controller clearStatus];
            [controller update];
            STDismissSystemScreenshotPreviewWindow();
            STOpenEditorFromPasteboard(8);
        }
        else if (CFEqual(key, ST_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"已另存到照片"]; STHandleFrameSaved(); }
        else if (CFEqual(key, ST_PAIR_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"拼图已另存到照片"]; }
        else if (CFEqual(key, ST_LONG_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"长截图已另存到照片"]; }
        else if (CFEqual(key, ST_NO_OVERLAP)) [controller receive:@"未找到重叠区，请滑动少一点重截"];
        else if (CFEqual(key, ST_NEED_TWO)) [controller receive:@"请连续截两张再拼图"];
        else if (CFEqual(key, ST_NO_IMAGE)) [controller receive:@"未读到原图，请重新截图"];
        else if (CFEqual(key, ST_NO_ACCESS)) [controller receive:@"截图服务没有照片写入权限"];
        else if (CFEqual(key, ST_BUSY)) [controller receive:@"上一张仍在处理中"];
        else if (CFEqual(key, ST_CUSTOM_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"自定义套壳已保存"]; STHandleFrameSaved(); }
        else if (CFEqual(key, ST_BUILTIN_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"内置套壳已保存"]; STHandleFrameSaved(); }
        else if (CFEqual(key, ST_NO_FRAME)) [controller receive:@"请到设置中重新点选套壳素材"];
        else if (CFEqual(key, ST_FRAME_DENIED)) [controller receive:@"截图服务无法打开共享素材"];
        else if (CFEqual(key, ST_BAD_FRAME)) [controller receive:@"套壳素材无法读取或合成，请重新选择"];
        else if (CFEqual(key, ST_FAILED)) [controller receive:@"处理或保存失败，请重试"];
        else if (CFEqual(key, ST_ASK_DELETE_FRAME)) STShowFrameDeletePrompt();
        else if (CFEqual(key, ST_ASK_DELETE)) {
            // 稍等保存提示/预览收起后再弹 SpringBoard 侧的删除询问。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                STAskDeleteScreenshotsWithInfo(0, nil);
            });
        }
        else if (CFEqual(key, ST_PREPARE_AUTO_DELETE)) {
            // Resolve the selected original against PhotoKit before the result is
            // saved. Thumbnail requests are synchronous, so keep them off the main
            // thread (a blocked SpringBoard main queue delayed the delete retries).
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                STResolveSourceAssetIdentifiersFromFingerprints(4);
            });
        }
        else if (CFEqual(key, ST_AUTO_DELETE)) {
            // The source screenshot is committed to Photos only after the
            // screenshot preview is dismissed; allow the full lifecycle to settle.
            STRequestPhotosReadWriteIfNeeded();
            STAutoDeleteRetry(12);
        }
        else if (CFEqual(key, ST_REC_STATUS)) {
            controller.active = NO;
            [controller showStatusText:@"录屏套壳处理中…" icon:@"record" tint:nil busy:YES];
            [controller update];
        }
        else if (CFEqual(key, ST_REC_STATUS_CLEAR)) {
            // Recording flow finished: drop the processing pill without
            // touching the overlay's busy flag used by the screenshot actions.
            [controller clearStatus];
            [controller update];
        }
        else if (CFEqual(key, ST_URL_FRAME)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            if (STMasterEnabled() && STFlag(ST_URL_FRAME_KEY, NO)) STRunURLFrameAction();
        }
        else if (CFEqual(key, ST_URL_EDIT)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            if (STMasterEnabled() && STFlag(ST_URL_EDIT_KEY, NO)) STRunURLEditAction();
        }
        else if (CFEqual(key, ST_URL_HISTORY)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            if (STMasterEnabled() && STFlag(ST_URL_HISTORY_KEY, NO))
                [STFreezeSelectController showHistory];
        }
        else if (CFEqual(key, ST_URL_TRANSLATE)) {
            CFPreferencesAppSynchronize(ST_DOMAIN);
            if (STMasterEnabled() && STFlag(ST_URL_TRANSLATE_KEY, NO))
                [STPinView showFullscreenTranslate];
        }
    });
}
void STInstallScreenshotOverlayObservers(void) {
    STInstallScreenshotInterceptHooks(); // 仅 SpringBoard 调用本函数
    STInstallCustomTriggers(); // 手势/锁屏长按/音量长按·双击（默认全关）
    STRegisterHelloKbAIButtons(); // 键盘侠截图工具栏注册「贴图」（未装静默跳过）
    CFStringRef names[] = {ST_REC_STATUS, ST_REC_STATUS_CLEAR, ST_ASK_DELETE, ST_ASK_DELETE_FRAME, ST_AUTO_DELETE, ST_PREPARE_AUTO_DELETE, ST_CAPTURE, ST_SHOW, ST_HIDE, ST_CHANGED, ST_EDIT_SHOW, ST_SAVED, ST_LONG_SAVED, ST_NO_OVERLAP, ST_NEED_TWO, ST_NO_IMAGE, ST_NO_ACCESS, ST_BUSY, ST_FAILED, ST_BAD_FRAME, ST_NO_FRAME, ST_FRAME_DENIED, ST_CUSTOM_SAVED, ST_BUILTIN_SAVED, ST_PAIR_SAVED, ST_URL_FRAME, ST_URL_EDIT, ST_URL_HISTORY, ST_URL_TRANSLATE};
    for (size_t i = 0; i < sizeof(names)/sizeof(names[0]); i++) STListen(names[i], STNotify);
    // 拼接/长截图 张数事件（2..12 张）
    static NSMutableArray<NSString *> *countEventNames = nil;
    if (!countEventNames) countEventNames = [NSMutableArray array];
    for (NSInteger n = 2; n <= 12; n++) {
        for (NSString *kind in @[@"pair", @"long"]) {
            NSString *name = [NSString stringWithFormat:@"com.netskao.screenshottools.saved.%@.%ld", kind, (long)n];
            [countEventNames addObject:name];
            STListen((__bridge CFStringRef)name, STNotify);
        }
    }
    STWriteSharedFlagsMirror();
}
