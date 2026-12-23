#import <UIKit/UIKit.h>
#import <ControlCenterUIKit/CCUIContentModule-Protocol.h>
#import <ControlCenterUIKit/CCUIContentModuleContentViewController-Protocol.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import "../STIcons.h"
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

// 控制中心模块：「套壳」与「编辑」两个独立模块（ScreenshotToolsCCFrame.bundle / ScreenshotToolsCCEdit.bundle）。
// 点按 → 立即收起控制中心 → 通知 SpringBoard 里的插件抓取“当前画面”后套壳 / 进编辑（与 URL套壳/URL编辑 同一链路）。
// 图标：Solar Bold Duotone，画在固定 48pt 画布正中间，大小由 设置 → 控制中心图标 的滑杆控制（0.5x–1.5x）。

static CFStringRef const kSTDomain = CFSTR("com.netskao.screenshottools");
static NSString *const kSTActionFrame = @"com.netskao.screenshottools.urlframe";
static NSString *const kSTActionEdit  = @"com.netskao.screenshottools.urledit";
static NSString *const kSTActionScroll = @"com.netskao.screenshottools.scroll.start";
static CFStringRef const kSTFrameScaleKey = CFSTR("STCCFrameGlyphScale");
static CFStringRef const kSTEditScaleKey  = CFSTR("STCCEditGlyphScale");
static CFStringRef const kSTLongScaleKey  = CFSTR("STCCLongGlyphScale");

@interface CCUIButtonModuleViewController : UIViewController <CCUIContentModuleContentViewController>
@property (nonatomic, getter=isSelected) BOOL selected;
@property (nonatomic, retain) UIImage *glyphImage;
@property (nonatomic, retain) UIImage *selectedGlyphImage;
@property (nonatomic, retain) UIColor *glyphColor;
@property (nonatomic, retain) UIColor *selectedGlyphColor;
- (void)buttonTapped:(id)button forEvent:(id)event;
@end

static CGFloat STCCGlyphScale(CFStringRef key) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(key, kSTDomain));
    CGFloat s = [v isKindOfClass:NSNumber.class] ? [v doubleValue] : 1.0;
    if (s <= 0.01) s = 1.0;
    return MAX(0.5, MIN(1.5, s));
}

static UIImage *STCCGlyph(NSString *iconName, NSString *bundleIconName, UIColor *tint, CFStringRef scaleKey) {
    CGFloat scale = STCCGlyphScale(scaleKey);
    CGFloat canvasSide = 48.0;
    CGFloat glyphSide = MAX(8.0, MIN(canvasSide, 28.0 * scale));
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = UIScreen.mainScreen.scale;
    fmt.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(canvasSide, canvasSide) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        UIImage *icon = STIconNamedSized(iconName, glyphSide);
        if (!icon) {
            NSBundle *bundle = [NSBundle bundleForClass:NSClassFromString(@"STScreenshotToolsCCModule")];
            UIImage *file = bundle ? [UIImage imageNamed:bundleIconName inBundle:bundle compatibleWithTraitCollection:nil] : nil;
            if (file) icon = [file imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        }
        if (!icon) return;
        // 居中绘制在固定画布上（调节大小不会偏移）
        CGRect rect = CGRectMake((canvasSide - glyphSide) / 2.0, (canvasSide - glyphSide) / 2.0, glyphSide, glyphSide);
        [icon drawInRect:rect];
        // 用图标自身的透明度层次叠上模块配色（Solar Bold Duotone 双色保留）
        CGContextSetBlendMode(cg, kCGBlendModeSourceIn);
        CGContextSetFillColorWithColor(cg, tint.CGColor);
        CGContextFillRect(cg, CGRectMake(0, 0, canvasSide, canvasSide));
    }];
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

// 让控制中心立即收起：点按后先收控制中心、再抓当前画面，避免把控制中心界面本身当成“当前画面”。
static void STCCDismissControlCenter(void (^completion)(void)) {
    __block BOOL finished = NO;
    void (^finish)(void) = ^{
        if (finished) return;
        finished = YES;
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(); });
    };
    Class ccClass = NSClassFromString(@"SBControlCenterController");
    id cc = nil;
    if (ccClass) {
        for (NSString *name in @[@"sharedInstanceIfExists", @"sharedInstance", @"sharedInstanceIfNecessary"]) {
            SEL sel = NSSelectorFromString(name);
            if ([ccClass respondsToSelector:sel]) {
                cc = ((id (*)(id, SEL))objc_msgSend)(ccClass, sel);
                if (cc) break;
            }
        }
    }
    BOOL called = NO;
    if (cc) {
        SEL withCompletion = NSSelectorFromString(@"dismissAnimated:completion:");
        SEL simple = NSSelectorFromString(@"dismissAnimated:");
        if ([cc respondsToSelector:withCompletion]) {
            ((void (*)(id, SEL, BOOL, id))objc_msgSend)(cc, withCompletion, YES, ^{ finish(); });
            called = YES;
        } else if ([cc respondsToSelector:simple]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, simple, YES);
            called = YES;
        }
    }
    // 收起动画兜底：调用过 dismissed 最长等 0.6s，没有可用的收起接口则 0.35s 后继续
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((called ? 0.6 : 0.35) * NSEC_PER_SEC)), dispatch_get_main_queue(), finish);
}

@interface STCCFrameButtonController : CCUIButtonModuleViewController
@end
@implementation STCCFrameButtonController
- (void)applyGlyph {
    UIImage *glyph = STCCGlyph(@"frame", @"cc_frame", UIColor.systemIndigoColor, kSTFrameScaleKey);
    self.glyphImage = glyph;
    self.selectedGlyphImage = glyph;
    self.glyphColor = UIColor.whiteColor;
    self.selectedGlyphColor = UIColor.whiteColor;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.selected = NO;
    [self applyGlyph];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self applyGlyph];   // 每次打开控制中心都按最新大小设置刷新图标
}
- (void)buttonTapped:(id)button forEvent:(id)event {
    STCCHaptic();
    self.selected = YES;
    STCCDismissControlCenter(^{ STCCPerform(kSTActionFrame); });
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.selected = NO;
    });
}
- (BOOL)shouldBeginTransitionToExpandedContentModule { return NO; }
@end

@interface STCCEditButtonController : CCUIButtonModuleViewController
@end
@implementation STCCEditButtonController
- (void)applyGlyph {
    UIImage *glyph = STCCGlyph(@"mkEditCrop", @"cc_edit", UIColor.systemOrangeColor, kSTEditScaleKey);
    self.glyphImage = glyph;
    self.selectedGlyphImage = glyph;
    self.glyphColor = UIColor.whiteColor;
    self.selectedGlyphColor = UIColor.whiteColor;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.selected = NO;
    [self applyGlyph];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self applyGlyph];
}
- (void)buttonTapped:(id)button forEvent:(id)event {
    STCCHaptic();
    self.selected = YES;
    STCCDismissControlCenter(^{ STCCPerform(kSTActionEdit); });
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.selected = NO;
    });
}
- (BOOL)shouldBeginTransitionToExpandedContentModule { return NO; }
@end

// 控制中心「长截图」模块：点按收起控制中心 → 开始滚动长截图（ST_SCROLL_START）。
@interface STCCLongButtonController : CCUIButtonModuleViewController
@end
@implementation STCCLongButtonController
- (void)applyGlyph {
    UIImage *glyph = STCCGlyph(@"long", @"cc_long", UIColor.systemTealColor, kSTLongScaleKey);
    self.glyphImage = glyph;
    self.selectedGlyphImage = glyph;
    self.glyphColor = UIColor.whiteColor;
    self.selectedGlyphColor = UIColor.whiteColor;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.selected = NO;
    [self applyGlyph];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self applyGlyph];
}
- (void)buttonTapped:(id)button forEvent:(id)event {
    STCCHaptic();
    self.selected = YES;
    STCCDismissControlCenter(^{ STCCPerform(kSTActionScroll); });
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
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

@interface STScreenshotToolsLongCCModule : NSObject <CCUIContentModule>
@end
@implementation STScreenshotToolsLongCCModule
- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController {
    static STCCLongButtonController *controller;
    if (!controller) controller = [STCCLongButtonController new];
    return controller;
}
- (UIViewController *)backgroundViewController { return nil; }
@end

// ---------------------------------------------------------------- 设置 → 控制中心 → 套壳/编辑 的图标大小页面
// 通过 CCSupport 的 CCSPreferencesRootListController 机制挂到 设置-控制中心 列表行右侧的「>」。
@interface STCCGlyphPrefsController : PSListController
@end
@implementation STCCGlyphPrefsController
- (NSString *)st_moduleTitle {
    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    return name.length ? [name stringByAppendingString:@"图标"] : @"控制中心图标";
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self st_moduleTitle];
}
- (PSSpecifier *)st_sliderSpecifierNamed:(NSString *)name key:(CFStringRef)key {
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:name target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSSliderCell edit:nil];
    [spec setProperty:(__bridge NSString *)key forKey:@"key"];
    [spec setProperty:@0.5 forKey:@"min"];
    [spec setProperty:@1.5 forKey:@"max"];
    [spec setProperty:@1.0 forKey:@"default"];
    return spec;
}
- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray array];
        PSSpecifier *group = [PSSpecifier emptyGroupSpecifier];
        [group setProperty:@"调节控制中心里「套壳」「编辑」「长截图」模块的图标大小（50% – 150%）。图标始终居中绘制，重新打开控制中心后生效。" forKey:@"footerText"];
        [specs addObject:group];
        NSString *bundleID = [[NSBundle bundleForClass:self.class] bundleIdentifier] ?: @"";
        if ([bundleID containsString:@".edit"]) {
            [specs addObject:[self st_sliderSpecifierNamed:@"编辑图标大小" key:CFSTR("STCCEditGlyphScale")]];
        } else if ([bundleID containsString:@".long"]) {
            [specs addObject:[self st_sliderSpecifierNamed:@"长截图图标大小" key:CFSTR("STCCLongGlyphScale")]];
        } else {
            [specs addObject:[self st_sliderSpecifierNamed:@"套壳图标大小" key:CFSTR("STCCFrameGlyphScale")]];
        }
        _specifiers = specs;
    }
    return _specifiers;
}
- (id)readPreferenceValue:(PSSpecifier *)spec {
    CFStringRef key = (__bridge CFStringRef)[spec propertyForKey:@"key"];
    CFPreferencesAppSynchronize(CFSTR("com.netskao.screenshottools"));
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(key, CFSTR("com.netskao.screenshottools")));
    return [v isKindOfClass:NSNumber.class] && [v doubleValue] > 0.01 ? v : @1.0;
}
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)spec {
    CFStringRef key = (__bridge CFStringRef)[spec propertyForKey:@"key"];
    double v = [value doubleValue];
    if (v < 0.5) v = 0.5;
    if (v > 1.5) v = 1.5;
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(v), CFSTR("com.netskao.screenshottools"));
    CFPreferencesAppSynchronize(CFSTR("com.netskao.screenshottools"));
}
@end
