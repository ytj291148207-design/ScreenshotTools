#import <UIKit/UIKit.h>
#import <ControlCenterUIKit/CCUIContentModule-Protocol.h>
#import <ControlCenterUIKit/CCUIContentModuleContentViewController-Protocol.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import "../STIcons.h"

// 控制中心模块：不再有「截图拼图」开关，替换为「套壳」与「编辑」两个独立模块（同一个 bundle 内两个类，
// 由两个 Info.plist 入口分别加载）。点按后给当前画面套壳 / 进入编辑（与 URL套壳 / URL编辑、悬浮按键同一条链路）。

static CFStringRef const kSTDomain = CFSTR("com.netskao.screenshottools");
static NSString *const kSTActionFrame = @"com.netskao.screenshottools.urlframe";
static NSString *const kSTActionEdit  = @"com.netskao.screenshottools.urledit";

@interface CCUIButtonModuleViewController : UIViewController <CCUIContentModuleContentViewController>
@property (nonatomic, getter=isSelected) BOOL selected;
@property (nonatomic, retain) UIImage *glyphImage;
@property (nonatomic, retain) UIImage *selectedGlyphImage;
@property (nonatomic, retain) UIColor *glyphColor;
@property (nonatomic, retain) UIColor *selectedGlyphColor;
- (void)buttonTapped:(id)button forEvent:(id)event;
@end

static UIImage *STCCGlyph(NSString *iconName, NSString *bundleIconName, UIColor *tint) {
    UIImage *icon = STIconNamedSized(iconName, 44.0);
    if (!icon) {
        NSBundle *bundle = [NSBundle bundleForClass:NSClassFromString(@"STScreenshotToolsCCModule")];
        UIImage *file = bundle ? [UIImage imageNamed:bundleIconName inBundle:bundle compatibleWithTraitCollection:nil] : nil;
        if (file) icon = [file imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    if (!icon) icon = [UIImage systemImageNamed:@"rectangle.split.2x1" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:36 weight:UIImageSymbolWeightSemibold]];
    if (!icon) return nil;
    // 彩色双色调：Solar Bold Duotone 是 alpha 模板图，用图标自身的透明度层次叠上模块配色。
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = UIScreen.mainScreen.scale;
    fmt.opaque = NO;
    CGSize size = icon.size;
    UIImage *colored = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        [icon drawInRect:CGRectMake(0, 0, size.width, size.height)];
        CGContextSetBlendMode(cg, kCGBlendModeSourceIn);
        CGContextSetFillColorWithColor(cg, tint.CGColor);
        CGContextFillRect(cg, CGRectMake(0, 0, size.width, size.height));
    }];
    return [colored imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static void STCCHaptic(void) {
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [gen impactOccurred];
}

// 点按：发 Darwin 通知，由 SpringBoard 里的插件抓当前画面后套壳 / 进编辑（与 URL套壳/URL编辑 同一处理）。
static void STCCPerform(NSString *notification) {
    CFPreferencesAppSynchronize(kSTDomain);
    BOOL master = YES;
    id masterValue = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("STPluginEnabled"), kSTDomain));
    if ([masterValue isKindOfClass:NSNumber.class]) master = [masterValue boolValue];
    if (!master) return;
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)notification, NULL, NULL, YES);
}

@interface STCCFrameButtonController : CCUIButtonModuleViewController
@end
@implementation STCCFrameButtonController
- (void)viewDidLoad {
    [super viewDidLoad];
    UIImage *glyph = STCCGlyph(@"frame", @"cc_frame", UIColor.systemIndigoColor);
    self.glyphImage = glyph;
    self.selectedGlyphImage = glyph;
    self.glyphColor = UIColor.whiteColor;
    self.selectedGlyphColor = UIColor.whiteColor;
    self.selected = NO;
}
- (void)buttonTapped:(id)button forEvent:(id)event {
    STCCHaptic();
    self.selected = YES;
    STCCPerform(kSTActionFrame);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.selected = NO;
    });
}
- (BOOL)shouldBeginTransitionToExpandedContentModule { return NO; }
@end

@interface STCCEditButtonController : CCUIButtonModuleViewController
@end
@implementation STCCEditButtonController
- (void)viewDidLoad {
    [super viewDidLoad];
    UIImage *glyph = STCCGlyph(@"mkEditCrop", @"cc_edit", UIColor.systemOrangeColor);
    self.glyphImage = glyph;
    self.selectedGlyphImage = glyph;
    self.glyphColor = UIColor.whiteColor;
    self.selectedGlyphColor = UIColor.whiteColor;
    self.selected = NO;
}
- (void)buttonTapped:(id)button forEvent:(id)event {
    STCCHaptic();
    self.selected = YES;
    STCCPerform(kSTActionEdit);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.selected = NO;
    });
}
- (BOOL)shouldBeginTransitionToExpandedContentModule { return NO; }
@end

@interface STScreenshotToolsCCModule : NSObject <CCUIContentModule>
@end
@implementation STScreenshotToolsCCModule
- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController {
    static STCCFrameButtonController *controller;
    if (!controller) controller = [STCCFrameButtonController new];
    return controller;
}
- (UIViewController *)backgroundViewController { return nil; }
@end

@interface STScreenshotToolsEditCCModule : NSObject <CCUIContentModule>
@end
@implementation STScreenshotToolsEditCCModule
- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController {
    static STCCEditButtonController *controller;
    if (!controller) controller = [STCCEditButtonController new];
    return controller;
}
- (UIViewController *)backgroundViewController { return nil; }
@end
