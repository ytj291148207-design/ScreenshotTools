#import "STShared.h"
#import "STRecord.h"
#import "STEditor.h"
#import "STIcons.h"
#import <Photos/Photos.h>

@interface STOverlayController : UIViewController
@property(nonatomic, strong) UIButton *frameButton;
@property(nonatomic, strong) UIButton *editButton;
@property(nonatomic, strong) UIButton *longButton;
@property(nonatomic, strong) UIButton *pairButton;
@property(nonatomic, strong) UIView *statusPill;
@property(nonatomic, strong) UIVisualEffectView *statusBlur;
@property(nonatomic, strong) UIImageView *statusIcon;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic, strong) UIActivityIndicatorView *statusSpinner;
@property(nonatomic) CGFloat statusPillWidth;
@property(nonatomic) BOOL active;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL wasActive;
@property(nonatomic) NSUInteger lifetime;
@property(nonatomic) NSUInteger operation;
@property(nonatomic,copy) NSString *bgSignature;
@property(nonatomic) CFTimeInterval suppressUntil;
@property(nonatomic) CGFloat appliedButtonScale;
- (void)update;
- (void)receive:(NSString *)message;
- (void)clearStatus;
@end

// Only the controls take touches; do not make the overlay a key window.
@interface STOverlayWindow : UIWindow
@end
@implementation STOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    STOverlayController *controller = (STOverlayController *)self.rootViewController;
    if ([view isDescendantOfView:controller.frameButton] || [view isDescendantOfView:controller.editButton] ||
        [view isDescendantOfView:controller.longButton] || [view isDescendantOfView:controller.pairButton]) return view;
    return nil;
}
@end

static STOverlayWindow *window;
static STOverlayController *controller;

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
    style.baseForegroundColor = UIColor.labelColor;
    style.baseBackgroundColor = STOverlayButtonBackgroundColor();
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:14 * scale weight:UIImageSymbolWeightSemibold];
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont systemFontOfSize:13 * scale weight:UIFontWeightSemibold];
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
    self.editButton = [self button:@"编辑" icon:@"edit" identifier:@"edit"];
    self.longButton = [self button:@"长截图" icon:@"long" identifier:@"longscreenshot"];
    self.pairButton = [self button:@"左右拼图" icon:@"pair" identifier:@"sidebyside"];

    // Animated status pill (spinner / success / error).
    self.statusPill = [[UIView alloc] init];
    self.statusPill.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.86];
    self.statusPill.layer.cornerRadius = 19;
    self.statusPill.layer.borderWidth = 0.5;
    self.statusPill.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    self.statusPill.layer.shadowColor = UIColor.blackColor.CGColor;
    self.statusPill.layer.shadowOpacity = 0.24;
    self.statusPill.layer.shadowRadius = 10;
    self.statusPill.layer.shadowOffset = CGSizeMake(0, 4);
    self.statusPill.clipsToBounds = YES;
    self.statusBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    self.statusBlur.userInteractionEnabled = NO;
    [self.statusPill addSubview:self.statusBlur];

    self.statusIcon = [[UIImageView alloc] init];
    self.statusIcon.contentMode = UIViewContentModeScaleAspectFit;
    [self.statusPill addSubview:self.statusIcon];
    self.statusSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.statusSpinner.color = UIColor.whiteColor;
    self.statusSpinner.hidesWhenStopped = YES;
    [self.statusPill addSubview:self.statusSpinner];
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.statusLabel.textColor = UIColor.whiteColor;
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
    [self refreshButtonBackgrounds];
}
- (NSArray<UIButton *> *)orderedButtons {
    NSDictionary<NSString *, UIButton *> *map = @{@"frame": self.frameButton, @"edit": self.editButton,
                                                   @"long": self.longButton, @"pair": self.pairButton};
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ORDER_KEY, ST_DOMAIN));
    NSArray *order = [stored isKindOfClass:NSArray.class] ? stored : nil;
    NSMutableArray<UIButton *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id key in order) {
        if (![key isKindOfClass:NSString.class] || !map[key] || [seen containsObject:key]) continue;
        [result addObject:map[key]]; [seen addObject:key];
    }
    for (NSString *key in @[@"frame", @"edit", @"long", @"pair"]) {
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
    NSArray<NSString *> *titles = @[@"套壳", @"编辑", @"长截图", @"左右拼图"];
    NSArray<NSString *> *icons = @[@"frame", @"edit", @"long", @"pair"];
    NSArray<UIButton *> *buttons = @[self.frameButton, self.editButton, self.longButton, self.pairButton];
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
    CGFloat width = MIN(108.0 * scale, CGRectGetWidth(area) - 16);
    NSArray<UIButton *> *ordered = [self orderedButtons];
    NSUInteger visibleCount = 0;
    for (UIButton *button in ordered) if (!button.hidden) visibleCount++;
    CGFloat xFrac = MAX(0.0, MIN(1.0, STFloatValue(ST_OVERLAY_X_KEY, 0.42)));
    CGFloat yFrac = MAX(0.0, MIN(1.0, STFloatValue(ST_OVERLAY_Y_KEY, 0.0)));
    CGFloat availW = MAX(0.0, CGRectGetWidth(area) - width - 16);
    CGFloat x = CGRectGetMinX(area) + 8 + xFrac * availW;
    CGFloat step = height + 6.0;
    CGFloat stackSpan = visibleCount > 1 ? step * (visibleCount - 1) : 0;
    CGFloat yMax = CGRectGetMaxY(area) - height - 12;
    CGFloat yMin = CGRectGetMinY(area) + 8 + stackSpan;
    CGFloat y = yMax;
    if (visibleCount > 0) {
        y = yMax - yFrac * MAX(0.0, yMax - yMin);
        y = MAX(yMin, MIN(yMax, y));
    }
    // Stored order is top -> bottom; place from bottom up so hidden buttons collapse.
    for (UIButton *button in ordered.reverseObjectEnumerator) {
        if (button.hidden) continue;
        button.frame = CGRectMake(x, y, width, height);
        y -= step;
    }
    CGFloat pillWidth = self.statusPillWidth > 0 ? self.statusPillWidth : 132;
    pillWidth = MIN(pillWidth, CGRectGetWidth(area) - 24);
    CGFloat pillHeight = 38;
    self.statusPill.frame = CGRectMake(CGRectGetMidX(self.view.bounds) - pillWidth / 2.0,
                                       CGRectGetMinY(area) + 6, pillWidth, pillHeight);
    self.statusBlur.frame = self.statusPill.bounds;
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
        self.statusIcon.tintColor = tint ?: UIColor.whiteColor;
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
    self.pairButton.hidden = !self.active || !STEnabled(ST_PAIR_KEY);
    self.frameButton.enabled = self.editButton.enabled = self.longButton.enabled = self.pairButton.enabled = !self.busy;
    [self refreshButtonBackgrounds];
    [self.view setNeedsLayout];
    BOOL anyVisible = self.frameButton.hidden && self.editButton.hidden && self.longButton.hidden && self.pairButton.hidden && self.statusPill.hidden;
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
    NSUInteger op = ++self.operation;
    self.suppressUntil = CACurrentMediaTime() + 1.5;
    self.active = NO;
    self.statusPill.hidden = YES;
    self.statusPill.alpha = 0.0;
    [self.view setNeedsLayout];
    // Buttons vanish immediately on tap; no 7s linger and no waiting for auto-hide.
    for (UIButton *b in @[self.frameButton, self.editButton, self.longButton, self.pairButton]) {
        b.hidden = YES;
        b.transform = CGAffineTransformIdentity;
        b.alpha = 1.0;
    }
    window.alpha = 0.0;
    window.hidden = YES;
    // Keep the screenshot model attached while the screenshot-service action
    // reads its backing image. The preview is dismissed after save completion.
    STPost(button == self.frameButton ? ST_FRAME : button == self.pairButton ? ST_PAIR : button == self.longButton ? ST_LONG : ST_EDIT);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 9*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.busy && self.operation == op) [self receive:@"截图服务未响应，请检查相册"];
    });
}
- (void)receive:(NSString *)message {
    if (!self.busy) return;
    self.busy = NO;
    NSUInteger op = self.operation;
    BOOL success = [message containsString:@"已"];
    [self showStatusText:message
                    icon:success ? @"check" : @"warning"
                    tint:success ? UIColor.systemGreenColor : UIColor.systemOrangeColor
                    busy:NO];
    UINotificationFeedbackGenerator *feedback = [[UINotificationFeedbackGenerator alloc] init];
    [feedback notificationOccurred:success ? UINotificationFeedbackTypeSuccess : UINotificationFeedbackTypeError];
    [self update];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1600 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self.operation == op && !self.busy) {
            self.statusPill.hidden = YES;
            self.statusPill.alpha = 0;
            [self update];
        }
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
static void STShowStatePresent(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (!STEnabled(ST_PAIR_KEY) && !STEnabled(ST_FRAME_KEY) && !STEnabled(ST_LONG_KEY) && !STEnabled(ST_EDIT_KEY)) return;
    if (!window || (window.windowScene && window.windowScene.activationState == UISceneActivationStateUnattached)) {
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

// SnapFrame-Lite's reliable path: observe/fetch the newest PhotoKit screenshot,
// retain its localIdentifier, then delete that exact asset. Do not compare the
// framed output pixels against arbitrary album thumbnails.
static NSArray<NSString *> *STFetchNewestScreenshotAssetIDs(void) {
    PHFetchOptions *options=[PHFetchOptions new];
    options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit=20;
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-600.0];
    for(PHAsset *asset in result){
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        // Only track genuine screenshot assets. Do not guess the latest image,
        // because it can be the newly saved framed output.
        if((asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) != 0 && asset.localIdentifier.length) return @[asset.localIdentifier];
    }
    return @[];
}
static void STAutoDeleteRetry(NSInteger retries) {
    NSLog(@"[ScreenshotTools] auto-delete retry remaining=%ld", (long)retries);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSArray<NSString *> *assetIDs = STReadSourceAssetIdentifiers();
        NSArray<NSData *> *fingerprints = STReadSourceFingerprints();
        NSLog(@"[ScreenshotTools] auto-delete source IDs=%lu fingerprints=%lu", (unsigned long)assetIDs.count, (unsigned long)fingerprints.count);
        if (!assetIDs.count && fingerprints.count) {
            // The system only commits the preview screenshot to Photos when its
            // preview closes. Resolve the saved source pixels after dismissal,
            // not only before the generated frame asset is written.
            STResolveSourceAssetIdentifiersFromFingerprints(1);
            assetIDs = STReadSourceAssetIdentifiers();
        }
        if (assetIDs.count) {
            STDeleteSourceAssetIdentifiers(assetIDs, ^(BOOL ok, NSString *message) {
                NSLog(@"[ScreenshotTools] exact source asset delete ok=%@ msg=%@", ok ? @"YES" : @"NO", message ?: @"");
                if (ok) return;
                if (retries > 0) { STAutoDeleteRetry(retries - 1); return; }
                if (fingerprints.count) STDeleteSourceFingerprints(fingerprints, ^(BOOL fpOK, NSString *fpMessage) {
                    NSLog(@"[ScreenshotTools] fingerprint fallback ok=%@ msg=%@", fpOK ? @"YES" : @"NO", fpMessage ?: @"");
                });
            });
        } else if (fingerprints.count && retries > 0) {
            STAutoDeleteRetry(retries - 1);
        } else if (fingerprints.count) {
            STDeleteSourceFingerprints(fingerprints, ^(BOOL ok, NSString *message) {
                NSLog(@"[ScreenshotTools] final fingerprint delete ok=%@ msg=%@", ok ? @"YES" : @"NO", message ?: @"");
            });
        } else {
            NSLog(@"[ScreenshotTools] no source identity; refusing broad album deletion");
        }
    });
}
static void STCaptureScreenshotAssetIDRetry(NSInteger attempts) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSArray<NSString *> *ids=STFetchNewestScreenshotAssetIDs();
        if(ids.count) {
            STWriteSourceAssetIdentifiers(ids);
            NSLog(@"[ScreenshotTools] screenshot session source localID=%@", ids.firstObject);
        } else if(attempts>0) {
            STCaptureScreenshotAssetIDRetry(attempts-1);
        } else {
            NSLog(@"[ScreenshotTools] no PhotoKit screenshot asset found during preview capture");
        }
    });
}

static void STNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    NSDictionary *payload = info ? [(__bridge NSDictionary *)info copy] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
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
            if (newCapture) STShow();
            if (newCapture) STCaptureScreenshotAssetIDRetry(4);
        }
        else if (CFEqual(key, ST_SHOW)) {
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
        else if (CFEqual(key, ST_CHANGED)) { CFPreferencesAppSynchronize(ST_DOMAIN); [controller update]; }
        else if (CFEqual(key, ST_EDIT_SHOW)) {
            controller.active = NO; controller.busy = NO; controller.suppressUntil = 0;
            [controller clearStatus];
            [controller update];
            STDismissSystemScreenshotPreviewWindow();
            STOpenEditorFromPasteboard(8);
        }
        else if (CFEqual(key, ST_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"已另存到照片"]; }
        else if (CFEqual(key, ST_PAIR_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"左右拼图已另存到照片"]; }
        else if (CFEqual(key, ST_LONG_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"长截图已另存到照片"]; }
        else if (CFEqual(key, ST_NO_OVERLAP)) [controller receive:@"未找到重叠区，请滑动少一点重截"];
        else if (CFEqual(key, ST_NEED_TWO)) [controller receive:@"请连续截两张再拼图"];
        else if (CFEqual(key, ST_NO_IMAGE)) [controller receive:@"未读到原图，请重新截图"];
        else if (CFEqual(key, ST_NO_ACCESS)) [controller receive:@"截图服务没有照片写入权限"];
        else if (CFEqual(key, ST_BUSY)) [controller receive:@"上一张仍在处理中"];
        else if (CFEqual(key, ST_CUSTOM_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"自定义套壳已保存"]; }
        else if (CFEqual(key, ST_BUILTIN_SAVED)) { STDismissSystemScreenshotPreviewWindow(); [controller receive:@"内置套壳已保存"]; }
        else if (CFEqual(key, ST_NO_FRAME)) [controller receive:@"请到设置中重新点选套壳素材"];
        else if (CFEqual(key, ST_FRAME_DENIED)) [controller receive:@"截图服务无法打开共享素材"];
        else if (CFEqual(key, ST_BAD_FRAME)) [controller receive:@"套壳素材无法读取或合成，请重新选择"];
        else if (CFEqual(key, ST_FAILED)) [controller receive:@"处理或保存失败，请重试"];
        else if (CFEqual(key, ST_ASK_DELETE)) STAskDeleteScreenshotsWithInfo(0, nil);
        else if (CFEqual(key, ST_PREPARE_AUTO_DELETE)) {
            // Resolve the selected original against PhotoKit before the result is saved.
            STResolveSourceAssetIdentifiersFromFingerprints(8);
        }
        else if (CFEqual(key, ST_AUTO_DELETE)) {
            // The source screenshot is committed to Photos only after the
            // screenshot preview is dismissed; allow the full lifecycle to settle.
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
    });
}
void STInstallScreenshotOverlayObservers(void) {
    CFStringRef names[] = {ST_REC_STATUS, ST_REC_STATUS_CLEAR, ST_ASK_DELETE, ST_AUTO_DELETE, ST_PREPARE_AUTO_DELETE, ST_CAPTURE, ST_SHOW, ST_HIDE, ST_CHANGED, ST_EDIT_SHOW, ST_SAVED, ST_LONG_SAVED, ST_NO_OVERLAP, ST_NEED_TWO, ST_NO_IMAGE, ST_NO_ACCESS, ST_BUSY, ST_FAILED, ST_BAD_FRAME, ST_NO_FRAME, ST_FRAME_DENIED, ST_CUSTOM_SAVED, ST_BUILTIN_SAVED, ST_PAIR_SAVED};
    for (size_t i = 0; i < sizeof(names)/sizeof(names[0]); i++) STListen(names[i], STNotify);
}
