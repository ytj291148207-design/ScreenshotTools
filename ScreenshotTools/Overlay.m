#import "STShared.h"
#import "STRecord.h"
#import "STEditor.h"

@interface STOverlayController : UIViewController
@property(nonatomic, strong) UIButton *frameButton;
@property(nonatomic, strong) UIButton *editButton;
@property(nonatomic, strong) UIButton *longButton;
@property(nonatomic, strong) UIButton *pairButton;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic) BOOL active;
@property(nonatomic) BOOL busy;
@property(nonatomic) NSUInteger lifetime;
@property(nonatomic) NSUInteger operation;
@property(nonatomic,copy) NSString *bgSignature;
- (void)update;
- (void)receive:(NSString *)message;
@end

// Only the two controls take touches; do not make the overlay a key window.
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
- (UIButton *)button:(NSString *)title icon:(NSString *)icon identifier:(NSString *)identifier {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.title = title;
    style.image = [UIImage systemImageNamed:icon];
    style.imagePadding = 4;
    style.contentInsets = NSDirectionalEdgeInsetsMake(5, 9, 5, 9);
    style.baseForegroundColor = UIColor.labelColor;
    style.baseBackgroundColor = STOverlayButtonBackgroundColor();
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightMedium];
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        return updated;
    };
    UIButton *button = [UIButton buttonWithConfiguration:style primaryAction:nil];
    button.accessibilityIdentifier = [@"com.netskao.screenshottools." stringByAppendingString:identifier];
    button.accessibilityLabel = [title stringByAppendingString:@"并另存到照片"];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.75;
    button.layer.shadowColor = UIColor.blackColor.CGColor;
    button.layer.shadowOpacity = 0.14;
    button.layer.shadowRadius = 5;
    button.layer.shadowOffset = CGSizeMake(0, 2);
    [button addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.frameButton = [self button:@"套壳" icon:@"iphone" identifier:@"deviceframe"];
    self.editButton = [self button:@"编辑" icon:@"slider.horizontal.3" identifier:@"edit"];
    self.longButton = [self button:@"长截图" icon:@"square.stack" identifier:@"longscreenshot"];
    self.pairButton = [self button:@"左右拼图" icon:@"rectangle.split.2x1" identifier:@"sidebyside"];
    self.status = [UILabel new];
    self.status.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.status.textColor = UIColor.whiteColor;
    self.status.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.9];
    self.status.textAlignment = NSTextAlignmentCenter;
    self.status.layer.cornerRadius = 17;
    self.status.clipsToBounds = YES;
    self.status.hidden = YES;
    self.status.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:self.status];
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
    NSString *sig = [NSString stringWithFormat:@"%@|%.3f", [hex isKindOfClass:NSString.class] ? hex : @"auto", alpha];
    if ([sig isEqualToString:self.bgSignature]) return;
    self.bgSignature = sig;
    UIColor *bg = STOverlayButtonBackgroundColor();
    for (UIButton *button in @[self.frameButton, self.editButton, self.longButton, self.pairButton]) {
        UIButtonConfiguration *cfg = button.configuration;
        if (!cfg) continue;
        cfg.baseBackgroundColor = bg;
        button.configuration = cfg;
    }
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat width = MIN(104, CGRectGetWidth(area)-16);
    NSArray<UIButton *> *ordered = [self orderedButtons];
    NSUInteger visibleCount = 0;
    for (UIButton *button in ordered) if (!button.hidden) visibleCount++;
    CGFloat xFrac = MAX(0.0, MIN(1.0, STFloatValue(ST_OVERLAY_X_KEY, 0.42)));
    CGFloat yFrac = MAX(0.0, MIN(1.0, STFloatValue(ST_OVERLAY_Y_KEY, 0.0)));
    CGFloat availW = MAX(0.0, CGRectGetWidth(area) - width - 16);
    CGFloat x = CGRectGetMinX(area) + 8 + xFrac * availW;
    CGFloat stackSpan = visibleCount > 1 ? 42.0 * (visibleCount - 1) : 0;
    CGFloat yMax = CGRectGetMaxY(area) - 48;
    CGFloat yMin = CGRectGetMinY(area) + 8 + stackSpan;
    CGFloat y = yMax;
    if (visibleCount > 0) {
        y = yMax - yFrac * MAX(0.0, yMax - yMin);
        y = MAX(yMin, MIN(yMax, y));
    }
    // Stored order is top -> bottom; place from bottom up so hidden buttons collapse.
    for (UIButton *button in ordered.reverseObjectEnumerator) {
        if (button.hidden) continue;
        button.frame = CGRectMake(x,y,width,36);
        y -= 42;
    }
    CGFloat statusWidth = MIN(240, CGRectGetWidth(area)-24);
    self.status.frame = CGRectMake(CGRectGetMidX(self.view.bounds)-statusWidth/2, CGRectGetMinY(area)+6, statusWidth, 34);
}
- (void)update {
    self.frameButton.hidden = !self.active || !STEnabled(ST_FRAME_KEY);
    self.editButton.hidden = !self.active || !STEnabled(ST_EDIT_KEY);
    self.longButton.hidden = !self.active || !STEnabled(ST_LONG_KEY);
    self.pairButton.hidden = !self.active || !STEnabled(ST_PAIR_KEY);
    self.frameButton.enabled = self.editButton.enabled = self.longButton.enabled = self.pairButton.enabled = !self.busy;
    [self refreshButtonBackgrounds];
    [self.view setNeedsLayout];
    BOOL shouldHide = self.frameButton.hidden && self.editButton.hidden && self.longButton.hidden && self.pairButton.hidden && self.status.hidden;
    if (shouldHide) {
        if (!window.hidden && window.alpha > 0.01) {
            [UIView animateWithDuration:0.18 animations:^{ window.alpha = 0; } completion:^(BOOL finished) {
                if (window.alpha < 0.01) window.hidden = YES;
            }];
        } else if (window.alpha <= 0.01) {
            window.hidden = YES;
        }
    } else {
        BOOL wasHidden = window.hidden;
        window.hidden = NO;
        if (wasHidden) {
            window.alpha = 0;
            [UIView animateWithDuration:0.18 animations:^{ window.alpha = 1; }];
        } else if (window.alpha < 0.99) {
            [UIView animateWithDuration:0.18 animations:^{ window.alpha = 1; }];
        }
    }
}
- (void)pressed:(UIButton *)button {
    if (self.busy || !self.active || button.hidden) return;
    self.busy = YES;
    NSUInteger op = ++self.operation;
    self.status.text = @"处理中…";
    self.status.hidden = NO;
    BOOL isEdit = (button == self.editButton);
    self.active = NO;
    [self update];
    if (!isEdit) STDismissSystemScreenshotPreviewWindow();
    STPost(button == self.frameButton ? ST_FRAME : button == self.pairButton ? ST_PAIR : button == self.longButton ? ST_LONG : ST_EDIT);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 9*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.busy && self.operation == op) [self receive:@"截图服务未响应，请检查相册"];
    });
}
- (void)receive:(NSString *)message {
    if (!self.busy) return;
    self.busy = NO;
    NSUInteger op = self.operation;
    self.status.text = message;
    self.status.hidden = NO;
    [self update];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.operation == op) { self.status.hidden = YES; [self update]; }
    });
}
@end

static void STShow(void) {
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
static void STOpenEditorFromPasteboard(NSInteger attempts) {
    UIImage *image = UIPasteboard.generalPasteboard.image;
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
            image = [UIImage imageWithContentsOfFile:path];
            if (image) break;
        }
    }
    if (image) STShowEditorInWindow(image);
    else STPost(ST_SHOW);
}

static void STNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        CFStringRef key = (__bridge CFStringRef)event;
        if (CFEqual(key, ST_SHOW)) STShow();
        else if (CFEqual(key, ST_HIDE)) { controller.active = NO; controller.busy = NO; controller.status.hidden = YES; [controller update]; }
        else if (CFEqual(key, ST_CHANGED)) { CFPreferencesAppSynchronize(ST_DOMAIN); [controller update]; }
        else if (CFEqual(key, ST_EDIT_SHOW)) {
            controller.active = NO; controller.busy = NO; controller.status.hidden = YES;
            [controller update];
            STOpenEditorFromPasteboard(8);
        }
        else if (CFEqual(key, ST_SAVED)) [controller receive:@"已另存到照片"];
        else if (CFEqual(key, ST_LONG_SAVED)) {
            [controller receive:@"长截图已另存到照片"];
            CFPreferencesAppSynchronize(ST_DOMAIN);
            NSNumber *count = CFBridgingRelease(CFPreferencesCopyAppValue(ST_LONG_COUNT_KEY, ST_DOMAIN));
            NSUInteger n = [count isKindOfClass:NSNumber.class] ? count.unsignedIntegerValue : 0;
            if (n < 2) {
                NSData *data = [NSData dataWithContentsOfFile:@"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/lastlong.txt"];
                NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
                NSInteger parsed = text.integerValue;
                if (parsed >= 2) n = (NSUInteger)parsed;
            }
            if (n < 2) n = 2;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                STAskDeleteScreenshots(n);
            });
        }
        else if (CFEqual(key, ST_NO_OVERLAP)) [controller receive:@"未找到重叠区，请滑动少一点重截"];
        else if (CFEqual(key, ST_NEED_TWO)) [controller receive:@"请连续截两张再拼图"];
        else if (CFEqual(key, ST_NO_IMAGE)) [controller receive:@"未读到原图，请重新截图"];
        else if (CFEqual(key, ST_NO_ACCESS)) [controller receive:@"截图服务没有照片写入权限"];
        else if (CFEqual(key, ST_BUSY)) [controller receive:@"上一张仍在处理中"];
        else if (CFEqual(key, ST_CUSTOM_SAVED)) [controller receive:@"自定义套壳已保存"];
        else if (CFEqual(key, ST_BUILTIN_SAVED)) [controller receive:@"内置套壳已保存"];
        else if (CFEqual(key, ST_NO_FRAME)) [controller receive:@"请到设置中重新点选套壳素材"];
        else if (CFEqual(key, ST_FRAME_DENIED)) [controller receive:@"截图服务无法打开共享素材"];
        else if (CFEqual(key, ST_BAD_FRAME)) [controller receive:@"套壳素材无法读取或合成，请重新选择"];
        else if (CFEqual(key, ST_FAILED)) [controller receive:@"处理或保存失败，请重试"];
    });
}
void STInstallScreenshotOverlayObservers(void) {
    CFStringRef names[] = {ST_SHOW, ST_HIDE, ST_CHANGED, ST_EDIT_SHOW, ST_SAVED, ST_LONG_SAVED, ST_NO_OVERLAP, ST_NEED_TWO, ST_NO_IMAGE, ST_NO_ACCESS, ST_BUSY, ST_FAILED, ST_BAD_FRAME, ST_NO_FRAME, ST_FRAME_DENIED, ST_CUSTOM_SAVED, ST_BUILTIN_SAVED};
    for (size_t i = 0; i < sizeof(names)/sizeof(names[0]); i++) STListen(names[i], STNotify);
}
