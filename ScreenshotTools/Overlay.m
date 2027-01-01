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
                                  @"STOCRAutoCopy"];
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
// 四手势各自选动作。实现只观察 SpringBoard 收到的触摸事件
// （UIApplication sendEvent: 钩子，原实现照常放行），不加
// 覆盖层吃触摸：点状态栏回顶、下拉通知/控制中心行为不变。
// 默认左侧开（左上角时间长按=标准模式）、右侧关，其余手势
// 动作默认关闭。区域高=状态栏高，宽按设置（40–200pt）。
static BOOL gSTStatusHookInstalled = NO;
static BOOL gSTStatusTracking = NO;
static BOOL gSTStatusFired = NO;
static CGPoint gSTStatusStart = {0, 0};
static CFTimeInterval gSTStatusStartTime = 0;
static NSUInteger gSTStatusGeneration = 0;
static __weak UITouch *gSTStatusTouch = nil;
static NSString *gSTStatusSide = @"left";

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
    NSInteger longAction = STStatusBarAction(
        ST_STATUS_BAR_LONG_ACTION_KEY, 1);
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
            STRunStatusBarAction(STStatusBarAction(
                ST_STATUS_BAR_SWIPE_LEFT_ACTION_KEY, 0), @"swipe left");
        else
            STRunStatusBarAction(STStatusBarAction(
                ST_STATUS_BAR_SWIPE_RIGHT_ACTION_KEY, 0), @"swipe right");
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
        STRunStatusBarAction(STStatusBarAction(
            ST_STATUS_BAR_TAP_ACTION_KEY, 0), @"tap");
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
    STUpdateStatusBarDebugFrame();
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
// 注册入口，弧形工具写死在其 Swift 代码里（拆包实证：FVArcContainerView
// + FVArcItem + FVArcLayout，工具点中内部执行不发通知）。它与咱们同在
// SpringBoard 进程，故在咱们插件里钩 FVArcContainerView 的
// layoutSubviews/didMoveToWindow，在其弧形菜单外圈再加一圈咱们的
// 八个工具按键：ScreenshotTools-长截图/套壳/编辑/全屏翻译/标准模式/
// 即时模式/冻结模式/全屏扫码。不改它的二进制、不重打包；它没装/类名
// 变了就静默跳过，卸载咱们的即消失。它的容器 hitTest 恒 nil
// （反编译实证），按键/手势塞进去吃不到触摸——#421 排序页有、
// 呼出点不动且按键露在屏幕底边。交互改走 sendEvent 全局观察：
// 滑到按键高亮、松手触发，菜单停留点按也触发；菜单没展开
// （弧形格子没摊开）隐藏，排布钳屏幕可见区。触发延后 0.35s
// 等弧形菜单收起，免抓屏带上菜单。
// 几何：收集 FVArcItem 中心做圆拟合得弧心，外圈半径=最外层工具
// 半径+一个按键位，角度铺满现有工具的角度跨度；拟合失败退回底部
// 一排（仍可滑选/点按），不硬塞错位。
//
// 设置排序联动（拆 floatingView 1.6.0-6.1 prefs 实证）：
// SortToolsVC（UITableViewController）字段 allTools/plistKey/
// pendingTools/selectedTools，元素 FVToolsInfo{icon:UIImage?,
// iconName:String, iconTitle:String, iconSubtitle:String} 步长 56。
// arc 页 plistKey 来自 specifier 的 key（包内无 sortArcTools 字
// 符串，#419 按此判断必然失败；运行时 bridge 解码真值并存自家
// 偏好 STFVSsortPlistKey，SpringBoard 按真键读名单），两段
// 「已选择/待选择」，保存
// updateSortList 把 selectedTools 的 iconName 数组写进
// /var/mobile/Library/Preferences/com.be-huge.floating-view-prefs.plist
// 该键并发 Darwin 通知。分区/弧形构建都是按 iconName
// 查它写死的工具字典，未知名字查不到就跳过、不崩。故咱们在设置
// 进程钩 SortToolsVC loadView，把八个工具按已保存名单塞进
// selected/pending（见 STFVInjectSortTools），主人拖动排序保存走
// 它原生逻辑；SpringBoard 外圈按键只显示已选中的咱们工具、按保存
// 顺序排。首次注入八个默认全进「已选择」（STFVSsortDefaulted
// 迁移），呼出即见；迁移后严格按已选显示，全拖回待选择保存
// 就一个不显示。容器显隐/透明度/加子视图也补挂覆盖层，防
// 容器在钩子前已建好、呼出只显隐时覆盖层挂不上。
#import "STMingCuteIcons.h"
#include <sys/stat.h>
#include <stdlib.h>

static NSArray<NSString *> *STFVToolNames(void) {
    return @[@"ScreenshotTools-长截图", @"ScreenshotTools-套壳",
             @"ScreenshotTools-编辑", @"ScreenshotTools-全屏翻译",
             @"ScreenshotTools-标准模式", @"ScreenshotTools-即时模式",
             @"ScreenshotTools-冻结模式", @"ScreenshotTools-全屏扫码"];
}
static NSArray<NSString *> *STFVToolShortNames(void) {
    return @[@"长截图", @"套壳", @"编辑", @"全屏翻译",
             @"标准模式", @"即时模式", @"冻结模式", @"全屏扫码"];
}
static NSArray<NSString *> *STFVToolIconKeys(void) {
    // 标准=框选（fullscreen 四角）、即时=贴图（pin）、冻结=雪花
    // （设置触发模式同口径图标）；其余与底部条/动作条同键。
    return @[@"longshot", @"frame", @"edit", @"translate",
             @"fullscreen", @"pin", @"snowflake", @"qrcode"];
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

static NSString *const STFV_PREFS_PATH =
    @"/var/mobile/Library/Preferences/"
    @"com.be-huge.floating-view-prefs.plist";
static NSString *const STFV_PREFS_DOMAIN =
    @"com.be-huge.floating-view-prefs";

// 读它保存的已选 iconName 名单；键不存在返回 nil（与空名单区分）。
// 真键名由设置进程注入时捕获存自家偏好；还没捕获到时按
// specifier key 口径猜 @"SortToolsVC"（staticTextCell 前缀），
// 再兜底旧猜测 sortArcTools。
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
    [keys addObject:@"SortToolsVC"];
    [keys addObject:@"sortArcTools"];
    NSDictionary *dict =
        [NSDictionary dictionaryWithContentsOfFile:STFV_PREFS_PATH];
    id value = nil;
    for (NSString *key in keys) {
        value = dict[key];
        if (![value isKindOfClass:NSArray.class]) {
            CFTypeRef cf = CFPreferencesCopyAppValue(
                (__bridge CFStringRef)key,
                (__bridge CFStringRef)STFV_PREFS_DOMAIN);
            if (cf) value = CFBridgingRelease(cf);
        }
        if ([value isKindOfClass:NSArray.class]) break;
        value = nil;
    }
    if (![value isKindOfClass:NSArray.class]) return nil;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id item in (NSArray *)value)
        if ([item isKindOfClass:NSString.class]) [names addObject:item];
    return names;
}

// 外圈要显示的咱们工具下标（按保存顺序）；键不存在=八个全显示。
// layoutSubviews 高频调用，按偏好文件 mtime+size 缓存，不反复读盘。
static NSArray<NSNumber *> *STFVSelectedToolIndexes(void) {
    static NSArray<NSNumber *> *cached;
    static time_t cachedMtime;
    static off_t cachedSize = -1;
    struct stat st = {0};
    BOOL hasStat = stat(STFV_PREFS_PATH.UTF8String, &st) == 0;
    struct stat ownSt;
    BOOL hasOwn = stat("/var/mobile/Library/Preferences/"
                       "com.netskao.screenshottools.plist",
                       &ownSt) == 0;
    if (hasOwn) {
        st.st_mtime += ownSt.st_mtime;
        st.st_size += ownSt.st_size;
    }
    if (cached && hasStat && st.st_mtime == cachedMtime &&
        st.st_size == cachedSize)
        return cached;
    NSArray<NSString *> *saved = STFVSavedSortNames();
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray array];
    // 名单里一个咱们的都没有、且还没做过默认已选迁移
    // （STFVSsortDefaulted，排序页首次注入时把八个默认塞进
    // 「已选择」并置位）：八个全显示。#420 只塞待选择+置
    // offered，主人没拖选呼出就一个都不见，故不再认 offered。
    // 迁移后严格按已选，主人全拖回待选择保存就一个不显示。
    BOOL defaulted = NO;
    {
        CFTypeRef cf = CFPreferencesCopyAppValue(
            CFSTR("STFVSsortDefaulted"), ST_DOMAIN);
        if (cf) {
            defaulted = [CFBridgingRelease(cf) boolValue];
        }
    }
    BOOL savedHasOurs = NO;
    if (saved) {
        NSArray<NSString *> *ids0 = STFVToolIDs();
        for (NSString *name in saved)
            if ([ids0 containsObject:name]) {
                savedHasOurs = YES;
                break;
            }
    }
    if (!saved || (!savedHasOurs && !defaulted)) {
        for (NSInteger i = 0; i < 8; i++) [indexes addObject:@(i)];
    } else {
        NSArray<NSString *> *ids = STFVToolIDs();
        for (NSString *name in saved) {
            NSUInteger idx = [ids indexOfObject:name];
            if (idx != NSNotFound &&
                ![indexes containsObject:@(idx)])
                [indexes addObject:@(idx)];
        }
    }
    cached = [indexes copy];
    cachedMtime = hasStat ? st.st_mtime : 0;
    cachedSize = hasStat ? st.st_size : -1;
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

@interface STFVToolOverlay : UIView <UIGestureRecognizerDelegate>
@property(nonatomic, strong) NSMutableArray<UIButton *> *toolButtons;
@property(nonatomic, copy) NSArray<NSNumber *> *toolIndexes;
@property(nonatomic) NSInteger highlightedIndex;
@property(nonatomic, copy) NSString *layoutSignature;
@property(nonatomic) BOOL menuOpen;
@property(nonatomic, strong) NSTimer *pollTimer;
@property(nonatomic) CFTimeInterval pollDeadline;
- (void)relayoutInContainer:(UIView *)container;
- (void)handleObservedTouch:(UITouch *)touch point:(CGPoint)point
                     window:(UIWindow *)window;
- (void)startPolling;
@end

static __weak STFVToolOverlay *gSTFVActiveOverlay = nil;
static void STFVTouchEvent(UITouch *touch, CGPoint point,
                            UIWindow *window) {
    STFVToolOverlay *overlay = gSTFVActiveOverlay;
    if (overlay) [overlay handleObservedTouch:touch
                                        point:point window:window];
}

@implementation STFVToolOverlay

// 容器 hitTest 恒 nil（反编译实证 mov x0,#0）：点按/滑选都收不到，
// 靠 sendEvent 观察。按下悬浮球时菜单还没展开，moved/ended 时
// 先重排（等弧形展开）再判定落点；松手落在咱们按键 44pt 内触发。
- (void)handleObservedTouch:(UITouch *)touch point:(CGPoint)point
                     window:(UIWindow *)window {
    UIView *container = self.superview;
    if (!container || !container.window) return;
    // point 是触摸所在窗口坐标（悬浮球窗口/App 窗口都可能），
    // 先换到容器窗口再换容器坐标。
    CGPoint inWindow = window && window != container.window
        ? [container.window convertPoint:point fromWindow:window]
        : point;
    CGPoint local = [container convertPoint:inWindow
                                   fromView:container.window];
    switch (touch.phase) {
        case UITouchPhaseBegan:
            [self relayoutInContainer:container];
            break;
        case UITouchPhaseMoved: {
            static CFTimeInterval lastMoveLayout = 0;
            CFTimeInterval nowMove = CACurrentMediaTime();
            if (!self.menuOpen || nowMove - lastMoveLayout > 0.1) {
                lastMoveLayout = nowMove;
                [self relayoutInContainer:container];
            }
            if (self.menuOpen)
                [self setHighlightedIndex:[self toolIndexAtPoint:local]];
            break;
        }
        case UITouchPhaseEnded: {
            [self relayoutInContainer:container];
            NSInteger index = self.menuOpen
                ? [self toolIndexAtPoint:local] : -1;
            [self setHighlightedIndex:-1];
            if (index >= 0) STFVToolRun(index);
            // 菜单随松手收起，稍后重排隐藏，免按键残留在底边。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                           (int64_t)(0.45 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (self.superview)
                    [self relayoutInContainer:self.superview];
            });
            break;
        }
        case UITouchPhaseCancelled:
            [self setHighlightedIndex:-1];
            break;
        default: break;
    }
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.userInteractionEnabled = YES;
        self.hidden = YES; // 菜单展开（relayout 判定）才显示
        _highlightedIndex = -1;
        _toolButtons = [NSMutableArray array];
        [self rebuildButtons];
    }
    return self;
}

// 按已选名单（顺序即保存顺序）重建按键；名单没变不重建。
// 一个都没选时无按键、覆盖层不吃触摸。
- (void)rebuildButtons {
    NSArray<NSNumber *> *indexes = STFVSelectedToolIndexes();
    if ([indexes isEqualToArray:self.toolIndexes]) return;
    self.toolIndexes = indexes;
    self.layoutSignature = nil;
    for (UIButton *btn in self.toolButtons) [btn removeFromSuperview];
    [self.toolButtons removeAllObjects];
    [self setHighlightedIndex:-1];
    NSArray<NSString *> *names = STFVToolNames();
    NSArray<NSString *> *shortNames = STFVToolShortNames();
    NSArray<NSString *> *iconKeys = STFVToolIconKeys();
    for (NSNumber *num in indexes) {
        NSInteger i = num.integerValue;
        if (i < 0 || i >= (NSInteger)names.count) continue;
        {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.tag = i;
            btn.accessibilityLabel = names[i];
            btn.accessibilityIdentifier = names[i];
            btn.backgroundColor =
                [UIColor.blackColor colorWithAlphaComponent:0.32];
            btn.layer.borderWidth = 1;
            btn.layer.borderColor =
                [UIColor.whiteColor colorWithAlphaComponent:0.35].CGColor;
            btn.layer.cornerRadius = 24;
            btn.layer.cornerCurve = kCACornerCurveContinuous;
            UIImage *icon = STMingCuteIcon(iconKeys[i]);
            if (!icon && [iconKeys[i] isEqualToString:@"snowflake"])
                icon = [UIImage systemImageNamed:@"snowflake"];
            UIImageView *iv = [[UIImageView alloc] initWithImage:
                [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
            iv.tintColor = UIColor.whiteColor;
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.userInteractionEnabled = NO;
            iv.frame = CGRectMake(12, 7, 24, 24);
            [btn addSubview:iv];
            UILabel *lb = [[UILabel alloc]
                initWithFrame:CGRectMake(-14, 48, 76, 14)];
            lb.text = shortNames[i];
            lb.font = [UIFont systemFontOfSize:9 weight:UIFontWeightMedium];
            lb.textColor = UIColor.whiteColor;
            lb.textAlignment = NSTextAlignmentCenter;
            lb.adjustsFontSizeToFitWidth = YES;
            lb.minimumScaleFactor = 0.7;
            lb.layer.shadowColor = UIColor.blackColor.CGColor;
            lb.layer.shadowOpacity = 0.6;
            lb.layer.shadowRadius = 2;
            lb.layer.shadowOffset = CGSizeZero;
            lb.userInteractionEnabled = NO;
            [btn addSubview:lb];
            [btn addTarget:self action:@selector(toolTapped:)
          forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:btn];
            [_toolButtons addObject:btn];
        }
    }
}

// 覆盖层铺满容器但只吃咱们按键的触摸，其余穿透给 floatingView
// 原工具/App，绝不挡它的滑选。滑选观察 pan 挂在容器上（见
// STFVOverlayForContainer），不靠覆盖层 hitTest。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    for (UIButton *btn in self.toolButtons) {
        CGPoint p = [btn convertPoint:point fromView:self];
        if ([btn pointInside:p withEvent:event]) return btn;
    }
    return nil;
}

- (void)attachPanToContainer:(UIView *)container {
    for (UIGestureRecognizer *gr in container.gestureRecognizers)
        if ([gr isKindOfClass:UIPanGestureRecognizer.class] &&
            gr.delegate == (id)self)
            return;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePan:)];
    pan.delegate = self;
    pan.cancelsTouchesInView = NO;
    [container addGestureRecognizer:pan];
}

- (void)toolTapped:(UIButton *)sender {
    [self setHighlightedIndex:-1];
    STFVToolRun(sender.tag);
}

- (void)setHighlightedIndex:(NSInteger)index {
    if (_highlightedIndex == index) return;
    _highlightedIndex = index;
    for (UIButton *btn in self.toolButtons) {
        BOOL on = btn.tag == index;
        btn.transform = on ? CGAffineTransformMakeScale(1.25, 1.25)
                           : CGAffineTransformIdentity;
        btn.backgroundColor = on
            ? [UIColor.whiteColor colorWithAlphaComponent:0.45]
            : [UIColor.blackColor colorWithAlphaComponent:0.32];
    }
}

- (BOOL)menuVisible {
    UIView *container = self.superview;
    return container && container.window && !container.hidden &&
           container.alpha > 0.05 && !self.hidden && self.alpha > 0.05;
}

- (NSInteger)toolIndexAtPoint:(CGPoint)point {
    NSInteger best = -1;
    CGFloat bestDist = 44;
    for (UIButton *btn in self.toolButtons) {
        CGFloat d = hypot(btn.center.x - point.x, btn.center.y - point.y);
        if (d < bestDist) { bestDist = d; best = btn.tag; }
    }
    return best;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (![self menuVisible]) return;
    CGPoint point = [pan locationInView:self];
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            [self setHighlightedIndex:[self toolIndexAtPoint:point]];
            break;
        case UIGestureRecognizerStateEnded: {
            NSInteger index = [self toolIndexAtPoint:point];
            [self setHighlightedIndex:-1];
            if (index >= 0) STFVToolRun(index);
            break;
        }
        default:
            [self setHighlightedIndex:-1];
            break;
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    return YES; // 与 floatingView 自己的滑选手势并行，不抢不取消
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    // 按下悬浮球时菜单还没打开，此刻按可见性拒收会整段滑选都收不到；
    // 一律接收，handlePan 里再按菜单可见+落点在按键附近判定。
    return YES;
}

// 递归收集 FVArcItem（它的弧形按键）中心，换算到容器坐标。
- (void)collectArcItemsIn:(UIView *)view container:(UIView *)container
                   points:(NSMutableArray<NSValue *> *)points
                    sizes:(NSMutableArray<NSNumber *> *)sizes {
    for (UIView *sub in view.subviews) {
        if (sub == self) continue;
        NSString *cls = NSStringFromClass(sub.class);
        if ([cls containsString:@"FVArcItem"] &&
            ![cls containsString:@"Terrace"] &&
            !sub.hidden && sub.alpha > 0.05 &&
            sub.bounds.size.width > 4) {
            CGPoint center = [sub.superview convertPoint:sub.center
                                                  toView:container];
            [points addObject:[NSValue valueWithCGPoint:center]];
            [sizes addObject:@(MAX(sub.bounds.size.width,
                                   sub.bounds.size.height))];
        }
        [self collectArcItemsIn:sub container:container
                         points:points sizes:sizes];
    }
}

- (void)startPolling {
    self.pollDeadline = CACurrentMediaTime() + 3.0;
    if (self.pollTimer) return;
    __weak STFVToolOverlay *weakSelf = self;
    self.pollTimer = [NSTimer
        scheduledTimerWithTimeInterval:0.2 repeats:YES
                                 block:^(NSTimer *timer) {
        STFVToolOverlay *overlay = weakSelf;
        if (!overlay || !overlay.superview) {
            [timer invalidate];
            return;
        }
        [overlay relayoutInContainer:overlay.superview];
        // 菜单开着持续跟（展开/收起动画无 layout 钩子）；关着
        // 只跟 attach 后 3 秒等展开，超时停表不耗电。
        if (!overlay.menuOpen &&
            CACurrentMediaTime() > overlay.pollDeadline) {
            [timer invalidate];
            overlay.pollTimer = nil;
        }
    }];
}

- (void)relayoutInContainer:(UIView *)container {
    if (!container || container.bounds.size.width < 10) return;
    gSTFVActiveOverlay = self;
    self.frame = container.bounds;
    [self rebuildButtons]; // 设置里改过已选/顺序，下次打开弧形即生效
    if (!self.toolButtons.count) { self.hidden = YES; return; }
    NSMutableArray<NSValue *> *points = [NSMutableArray array];
    NSMutableArray<NSNumber *> *sizes = [NSMutableArray array];
    [self collectArcItemsIn:container container:container
                     points:points sizes:sizes];
    // 容器可能伸出屏幕外（fallback 一排曾贴屏幕底边被裁、菜单
    // 关着也露在设置页底边）：排布只认屏幕可见区，菜单没展开
    // （弧形格子没摊开）直接隐藏。
    CGRect visibleRect = container.bounds;
    if (container.window)
        visibleRect = CGRectIntersection(container.bounds,
            [container convertRect:container.window.bounds
                          fromView:container.window]);
    if (CGRectIsEmpty(visibleRect)) visibleRect = container.bounds;
    CGFloat minPX = 1e9, maxPX = -1e9, minPY = 1e9, maxPY = -1e9;
    for (NSValue *v in points) {
        CGPoint pt = v.CGPointValue;
        minPX = MIN(minPX, pt.x); maxPX = MAX(maxPX, pt.x);
        minPY = MIN(minPY, pt.y); maxPY = MAX(maxPY, pt.y);
    }
    CGFloat spread = points.count
        ? hypot(maxPX - minPX, maxPY - minPY) : 0;
    BOOL open = container.window && !container.hidden &&
        container.alpha > 0.05 && points.count >= 4 && spread > 120;
    self.menuOpen = open;
    self.hidden = !open;
    if (!open) {
        self.layoutSignature = nil; // 下次展开强制重排
        return;
    }
    // 签名未变不重排（layoutSubviews 高频调用，防抖动/死循环）。
    NSMutableString *sig = [NSMutableString stringWithFormat:
        @"%.0fx%.0f|%.0f,%.0f,%.0fx%.0f|",
        container.bounds.size.width, container.bounds.size.height,
        visibleRect.origin.x, visibleRect.origin.y,
        visibleRect.size.width, visibleRect.size.height];
    for (NSValue *v in points) {
        CGPoint p = v.CGPointValue;
        [sig appendFormat:@"%.0f,%.0f;", p.x, p.y];
    }
    if ([sig isEqualToString:self.layoutSignature]) {
        [container bringSubviewToFront:self];
        return;
    }
    self.layoutSignature = sig;

    CGFloat btnSize = 48;
    NSArray<NSNumber *> *sortedSizes =
        [sizes sortedArrayUsingSelector:@selector(compare:)];
    CGFloat itemSize = sortedSizes.count
        ? sortedSizes[sortedSizes.count / 2].doubleValue : 48;
    itemSize = MIN(MAX(itemSize, 36), 64);

    // 圆拟合弧心（代数最小二乘 x²+y²+Dx+Ey+F=0）。
    BOOL fitted = NO;
    CGPoint arcCenter = CGPointZero;
    CGFloat outerRadius = 0;
    if (points.count >= 6) {
        double sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0;
        double sxz = 0, syz = 0, sz = 0;
        NSUInteger n = points.count;
        for (NSValue *v in points) {
            double x = v.CGPointValue.x, y = v.CGPointValue.y;
            double z = x * x + y * y;
            sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y;
            sxz += x * z; syz += y * z; sz += z;
        }
        // 解 [sxx sxy sx; sxy syy sy; sx sy n] * [D E F] = [-sxz -syz -sz]
        double a[3][4] = {{sxx, sxy, sx, -sxz},
                          {sxy, syy, sy, -syz},
                          {sx, sy, (double)n, -sz}};
        BOOL ok = YES;
        for (int col = 0; col < 3 && ok; col++) {
            int pivot = col;
            for (int row = col + 1; row < 3; row++)
                if (fabs(a[row][col]) > fabs(a[pivot][col])) pivot = row;
            if (fabs(a[pivot][col]) < 1e-6) { ok = NO; break; }
            if (pivot != col)
                for (int k = col; k < 4; k++) {
                    double t = a[col][k]; a[col][k] = a[pivot][k];
                    a[pivot][k] = t;
                }
            for (int row = col + 1; row < 3; row++) {
                double f = a[row][col] / a[col][col];
                for (int k = col; k < 4; k++) a[row][k] -= f * a[col][k];
            }
        }
        if (ok) {
            double sol[3] = {0, 0, 0};
            for (int row = 2; row >= 0; row--) {
                double sum = a[row][3];
                for (int k = row + 1; k < 3; k++) sum -= a[row][k] * sol[k];
                sol[row] = sum / a[row][row];
            }
            arcCenter = CGPointMake(-sol[0] / 2, -sol[1] / 2);
            // 弧心应在容器内或近旁，半径合理才采信。
            if (arcCenter.x > visibleRect.origin.x - 120 &&
                arcCenter.y > visibleRect.origin.y - 120 &&
                arcCenter.x < CGRectGetMaxX(visibleRect) + 120 &&
                arcCenter.y < CGRectGetMaxY(visibleRect) + 120) {
                fitted = YES;
                for (NSValue *v in points) {
                    CGPoint p = v.CGPointValue;
                    outerRadius = MAX(outerRadius,
                        hypot(p.x - arcCenter.x, p.y - arcCenter.y));
                }
            }
        }
    }

    NSInteger count = (NSInteger)self.toolButtons.count;
    if (fitted && outerRadius > 40) {
        // 现有工具角度跨度（以中位角展开，避免跨 ±π 断裂）。
        NSMutableArray<NSNumber *> *angles = [NSMutableArray array];
        for (NSValue *v in points) {
            CGPoint p = v.CGPointValue;
            [angles addObject:@(atan2(p.y - arcCenter.y,
                                      p.x - arcCenter.x))];
        }
        NSArray<NSNumber *> *sortedAngles =
            [angles sortedArrayUsingSelector:@selector(compare:)];
        double median = sortedAngles[sortedAngles.count / 2].doubleValue;
        double minA = 1e9, maxA = -1e9;
        for (NSNumber *num in angles) {
            double a = num.doubleValue;
            while (a - median > M_PI) a -= 2 * M_PI;
            while (a - median < -M_PI) a += 2 * M_PI;
            minA = MIN(minA, a); maxA = MAX(maxA, a);
        }
        if (maxA - minA < 0.6) { minA = median - 0.6; maxA = median + 0.6; }
        CGFloat radius = outerRadius + itemSize + 16;
        for (NSInteger i = 0; i < count; i++) {
            double a = count > 1
                ? minA + (maxA - minA) * i / (count - 1) : median;
            CGFloat r = radius;
            CGPoint center = CGPointZero;
            // 出界/压住现有工具就往外推一档，仍出界则钳回界内。
            for (int attempt = 0; attempt < 4; attempt++) {
                center = CGPointMake(arcCenter.x + r * cos(a),
                                     arcCenter.y + r * sin(a));
                BOOL overlap = NO;
                for (NSValue *v in points) {
                    CGPoint p = v.CGPointValue;
                    if (hypot(p.x - center.x, p.y - center.y) <
                        itemSize * 0.9) { overlap = YES; break; }
                }
                if (!overlap) break;
                r += itemSize * 0.7;
            }
            center.x = MIN(MAX(center.x,
                               visibleRect.origin.x + btnSize / 2 + 4),
                           CGRectGetMaxX(visibleRect) - btnSize / 2 - 4);
            center.y = MIN(MAX(center.y,
                               visibleRect.origin.y + btnSize / 2 + 4),
                           CGRectGetMaxY(visibleRect) - btnSize / 2 - 20);
            UIButton *btn = self.toolButtons[i];
            btn.bounds = CGRectMake(0, 0, btnSize, btnSize);
            btn.center = center;
        }
        NSLog(@"[ScreenshotTools] floatingView tools placed arc "
              @"center=%.0f,%.0f r=%.0f items=%lu spread=%.0f "
              @"visible=%.0f,%.0f,%.0fx%.0f",
              arcCenter.x, arcCenter.y, radius,
              (unsigned long)points.count, spread,
              visibleRect.origin.x, visibleRect.origin.y,
              visibleRect.size.width, visibleRect.size.height);
    } else {
        // 拟合失败兜底：可见区底部一排（8×48+间距=426 超屏宽，
        // 按可见宽缩按键；底边留标签位，不贴屏幕底边被裁）。
        CGFloat gap = 6;
        btnSize = MIN(btnSize,
            (visibleRect.size.width - 16 - (count - 1) * gap) / count);
        CGFloat totalW = count * btnSize + (count - 1) * gap;
        CGFloat startX = visibleRect.origin.x +
            (visibleRect.size.width - totalW) / 2;
        CGFloat y = CGRectGetMaxY(visibleRect) - btnSize - 48;
        for (NSInteger i = 0; i < count; i++) {
            UIButton *btn = self.toolButtons[i];
            btn.bounds = CGRectMake(0, 0, btnSize, btnSize);
            btn.center = CGPointMake(startX + btnSize / 2 +
                                         i * (btnSize + gap),
                                     y + btnSize / 2);
        }
        NSLog(@"[ScreenshotTools] floatingView tools fallback row "
              @"items=%lu spread=%.0f visible=%.0f,%.0f,%.0fx%.0f",
              (unsigned long)points.count, spread,
              visibleRect.origin.x, visibleRect.origin.y,
              visibleRect.size.width, visibleRect.size.height);
    }
    [container bringSubviewToFront:self];
}

@end

static void (*STFVOrigLayoutSubviews)(id, SEL);
static void (*STFVOrigDidMoveToWindow)(id, SEL);
static void (*STFVOrigSetHidden)(id, SEL, BOOL);
static void (*STFVOrigSetAlpha)(id, SEL, CGFloat);
static void (*STFVOrigAddSubview)(id, SEL, UIView *);

static STFVToolOverlay *STFVOverlayForContainer(UIView *container) {
    for (UIView *sub in container.subviews)
        if ([sub isKindOfClass:STFVToolOverlay.class]) {
            [(STFVToolOverlay *)sub attachPanToContainer:container];
            return (STFVToolOverlay *)sub;
        }
    STFVToolOverlay *overlay =
        [[STFVToolOverlay alloc] initWithFrame:container.bounds];
    overlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [container addSubview:overlay];
    [overlay attachPanToContainer:container];
    return overlay;
}

static void STFVHookLayoutSubviews(id self, SEL _cmd) {
    STFVOrigLayoutSubviews(self, _cmd);
    @try {
        STFVToolOverlay *overlay = STFVOverlayForContainer((UIView *)self);
        [overlay relayoutInContainer:(UIView *)self];
    } @catch (__unused NSException *e) {}
}
static void STFVHookDidMoveToWindow(id self, SEL _cmd) {
    STFVOrigDidMoveToWindow(self, _cmd);
    @try {
        if (((UIView *)self).window) {
            STFVToolOverlay *overlay =
                STFVOverlayForContainer((UIView *)self);
            overlay.layoutSignature = nil; // 上窗强制重排一次
            [overlay relayoutInContainer:(UIView *)self];
        }
    } @catch (__unused NSException *e) {}
}

// 容器可能在钩子装上前已建好，呼出只是显隐/透明度动画、不再
// layout/上窗（#420 排序页有、呼出没见的另一半原因）：显隐、
// 透明度、加子视图时都补挂覆盖层并重排。
static void STFVAttachAndRelayout(UIView *container) {
    @try {
        STFVToolOverlay *overlay = STFVOverlayForContainer(container);
        [overlay startPolling]; // 等展开动画摊开/收起后隐藏
        [overlay relayoutInContainer:container];
    } @catch (__unused NSException *e) {}
}
static void STFVHookSetHidden(id self, SEL _cmd, BOOL hidden) {
    STFVOrigSetHidden(self, _cmd, hidden);
    if (!hidden) STFVAttachAndRelayout((UIView *)self);
}
static BOOL STFVAttachThrottled(void) {
    static CFTimeInterval last = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 0.3) return YES;
    last = now;
    return NO;
}
static void STFVHookSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    STFVOrigSetAlpha(self, _cmd, alpha);
    if (alpha > 0.05 && !((UIView *)self).hidden &&
        !STFVAttachThrottled())
        STFVAttachAndRelayout((UIView *)self);
}
static void STFVHookAddSubview(id self, SEL _cmd, UIView *view) {
    STFVOrigAddSubview(self, _cmd, view);
    if (![view isKindOfClass:STFVToolOverlay.class] &&
        !STFVAttachThrottled())
        STFVAttachAndRelayout((UIView *)self);
}
static void STFVScanExistingContainers(UIView *view, Class cls) {
    if ([view isKindOfClass:cls]) STFVAttachAndRelayout(view);
    for (UIView *sub in view.subviews)
        STFVScanExistingContainers(sub, cls);
}

// 类自己没重写的方法（FVArcContainerView 的 layoutSubviews/
// didMoveToWindow、SortToolsVC 的 viewWillAppear:，反编译方法表
// 实证）不能直接 MSHookMessageEx：ElleKit/substrate 对继承方法
// 可能挂到父类或挂不上，#419 八个功能两处都没见。自己没实现
// 就 class_addMethod 只加到这个类，原实现取父类的。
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

static void STInstallFloatingViewTools(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = NSClassFromString(@"_TtC12floatingView18FVArcContainerView");
    if (!cls) cls = NSClassFromString(@"floatingView.FVArcContainerView");
    if (!cls) return; // 没装 floatingView：调用方延时重试几轮后放弃
    installed = YES;
    STFVHookMethod(cls, @selector(layoutSubviews),
                   (IMP)STFVHookLayoutSubviews,
                   (IMP *)&STFVOrigLayoutSubviews);
    STFVHookMethod(cls, @selector(didMoveToWindow),
                   (IMP)STFVHookDidMoveToWindow,
                   (IMP *)&STFVOrigDidMoveToWindow);
    STFVHookMethod(cls, @selector(setHidden:),
                   (IMP)STFVHookSetHidden,
                   (IMP *)&STFVOrigSetHidden);
    STFVHookMethod(cls, @selector(setAlpha:),
                   (IMP)STFVHookSetAlpha,
                   (IMP *)&STFVOrigSetAlpha);
    STFVHookMethod(cls, @selector(addSubview:),
                   (IMP)STFVHookAddSubview,
                   (IMP *)&STFVOrigAddSubview);
    // 已建好的容器立刻补挂，不等下一次 layout。
    for (UIWindow *window in UIApplication.sharedApplication.windows)
        STFVScanExistingContainers(window, cls);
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
typedef struct { uint64_t w0, w1; } STSwiftStringWords;
typedef void *(*STSwiftAllocObjectFn)(void *, size_t, size_t);
typedef void (*STSwiftReleaseFn)(void *);
typedef STSwiftStringWords (*STBridgeStringFn)(NSString *);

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

// Swift String 解码走官方 bridge（small/immortal/bridged 全认），
// 手工解码只作 bridge 符号缺失时兜底。bridge 返回不释放（小
// 泄漏换不崩），拷贝一份回来。
typedef NSString *(*STBridgeToObjCFn)(uint64_t, uint64_t);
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
    for (unsigned int i = 0; i < ivarCount; i++) {
        NSString *name = @(ivar_getName(ivars[i]));
        if ([name isEqualToString:@"pendingTools"])
            offPending = ivar_getOffset(ivars[i]);
        else if ([name isEqualToString:@"selectedTools"])
            offSelected = ivar_getOffset(ivars[i]);
        else if ([name isEqualToString:@"plistKey"])
            offPlistKey = ivar_getOffset(ivars[i]);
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
    // 首次迁移（STFVSsortDefaulted 未置位）且已保存名单里一个
    // 咱们的都没有：八个默认全进「已选择」，呼出弧形即见；
    // 主人之后拖回待选择保存才是不显示（迁移标记已置位）。
    NSArray<NSString *> *saved = STFVSavedSortNames();
    BOOL defaulted = NO;
    {
        CFTypeRef cf = CFPreferencesCopyAppValue(
            CFSTR("STFVSsortDefaulted"), ST_DOMAIN);
        if (cf) defaulted = [CFBridgingRelease(cf) boolValue];
    }
    BOOL savedHasOurs = NO;
    for (NSString *name in saved)
        if ([ids containsObject:name]) { savedHasOurs = YES; break; }
    BOOL defaultSelectAll = !defaulted && !savedHasOurs;
    NSMutableArray<NSNumber *> *toSelected = [NSMutableArray array];
    NSMutableArray<NSNumber *> *toPending = [NSMutableArray array];
    if (defaultSelectAll) {
        for (NSUInteger i = 0; i < ids.count; i++)
            if (![present containsObject:ids[i]])
                [toSelected addObject:@(i)];
    } else {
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
    }
    BOOL okSelected = STFVAppendTools(selectedPtr, metadata, toSelected,
                                      allocObject, swiftRelease,
                                      bridgeString);
    BOOL okPending = STFVAppendTools(pendingPtr, metadata, toPending,
                                     allocObject, swiftRelease,
                                     bridgeString);
    if (!okSelected && !okPending) return;
    if (!defaulted)
        CFPreferencesSetAppValue(CFSTR("STFVSsortDefaulted"),
                                 kCFBooleanTrue, ST_DOMAIN);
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
