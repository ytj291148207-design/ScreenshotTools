// Snapper 式框选 + 贴图（原创实现，行为参考 Snapper 3 的交互模型）。
//
// 核心模型：单一常驻窗口 STSnapWindow 内含贴图容器层 + 框选层。
// pointInside 只在框选进行中 / 点中贴图 / 面板显示中时返回 YES，
// 其余触摸穿透到下面的 App —— 贴图浮在屏幕上不挡操作。
//
// 模式：1 标准 = 透明层看实时画面，确认/动作时隐藏整窗重新抓屏裁剪；
//       2 即时 = 定格框选，每次自己拉框、松手贴图（不直贴上次选区）；
//       3 冻结 = 传入截图作定格背景框选。
// 框选：每次重新框（不恢复上次位置），拖动拉新框、框内移动、边/角缩放、
//       框外拖动重新框；点框内贴图、点关闭键取消（点框外不取消）、双击全屏；
//       动作条跟随选区（下方优先），带分支线连接。
// 贴图：保持选区原始大小与中心，多张共存，拖动/捏合/双击关闭/
//       三击保存并关闭/长按菜单/甩到极限边缘出关闭图标。
// 套壳成品保存成功后另以适配尺寸（宽≤62%、高≤55%）弹簧弹出悬浮贴图；
// 长图结果可经监控窗「贴图」以适配尺寸贴出并带「长」角标。
// 另含历史（上限 50）、OCR 与扫码（Vision）、Darwin 通知入口。

#import "STFreezeSelect.h"
#import "STShared.h"
#import "STAlbumSaver.h"
#import "STEditor.h"
#import "STFrame.h"
#import "STMingCuteIcons.h"
#import "STScrollCapture.h"
#import "STTextServices.h"
#import <Vision/Vision.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <errno.h>

typedef NS_ENUM(NSInteger, STSnapMode) {
    STSnapStandard = 1, STSnapInstant = 2, STSnapFreeze = 3
};
typedef NS_ENUM(NSInteger, STSnapAction) {
    STActionPin = 0, STActionCopy, STActionSave, STActionShare,
    STActionEdit, STActionFrame, STActionOCR, STActionScan, STActionHistory,
    STActionCloseCrop, STActionURL, STActionTranslate,
    STActionToggleShadow = 100, STActionClosePin, STActionCloseAllPins,
    STActionSaveAndClosePin,
    // 底部常驻条专用（不纳入设置按键选择，tag 不与 0-9 的 mask 位冲突）
    STActionLongCapture = 200, STActionScreenshotFull,
    STActionURLFrame, STActionURLEdit // 底部条 URL 键：点按套壳 / 长按编辑
};
typedef NS_ENUM(NSUInteger, STDragEdge) {
    STDragNone = 0, STDragMove, STDragNew,
    STDragLeft = 1 << 2, STDragRight = 1 << 3,
    STDragTop = 1 << 4, STDragBottom = 1 << 5
};

static NSString *const STLastRectKey = @"STLastSelectionRect";
static const CGFloat STMinSelection = 20.0;
static const NSUInteger STHistoryLimit = 50;
static const char STOCRTextKey;
static const char STOCRTranslatedKey;

// ------------------------------------------------ 工具函数

static UIImage *STCaptureScreenNow(void) {
    // 与触发抓屏（Overlay STURLCreateScreenImage）用同一入口：
    // 先 _UICreateScreenUIImageWithRotation，再退 UICreateScreenUIImage。
    // 此前只用 UICreateScreenUIImage，标准模式隐藏整窗后在 SpringBoard
    // 里返回纯黑图，编辑/套壳/保存全黑（run #264 真机视频）。
    static UIImage *(*fn)(void) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sym = dlsym(RTLD_DEFAULT, "_UICreateScreenUIImageWithRotation");
        if (!sym) sym = dlsym(RTLD_DEFAULT, "UICreateScreenUIImage");
        void *uikit = dlopen("/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY);
        if (!sym && uikit) sym = dlsym(uikit, "_UICreateScreenUIImageWithRotation");
        if (!sym && uikit) sym = dlsym(uikit, "UICreateScreenUIImage");
        fn = (UIImage *(*)(void))sym;
    });
    UIImage *image = nil;
    if (fn) { @try { image = fn(); } @catch (__unused NSException *e) {} }
    return image;
}

// 黑图检测：缩小采样算平均亮度与最大值。抓屏失败常返回整幅纯黑，
// 与真实暗色画面区分：纯黑时最大值也接近 0。
static BOOL STImageIsMostlyBlack(UIImage *image) {
    if (!image.CGImage) return YES;
    const size_t w = 32, h = 32;
    uint8_t px[w * h * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image.CGImage);
    CGContextRelease(ctx);
    double sum = 0; unsigned maxV = 0;
    for (size_t i = 0; i < w * h; i++) {
        unsigned lum = (px[i*4] * 299u + px[i*4+1] * 587u + px[i*4+2] * 114u) / 1000u;
        sum += lum; if (lum > maxV) maxV = lum;
    }
    return (sum / (w * h)) < 6.0 && maxV < 24;
}

// rect 为窗口坐标（点），boundsSize 为窗口尺寸；按像素比例裁剪并钳制边界。
static UIImage *STCropImage(UIImage *image, CGRect rect, CGSize boundsSize) {
    if (!image.CGImage || boundsSize.width < 1 || boundsSize.height < 1) return nil;
    if (rect.size.width < 1 || rect.size.height < 1) return nil;
    CGFloat pw = (CGFloat)CGImageGetWidth(image.CGImage);
    CGFloat ph = (CGFloat)CGImageGetHeight(image.CGImage);
    if (pw < 1 || ph < 1) return nil;
    CGRect px = CGRectMake(rect.origin.x / boundsSize.width * pw,
                           rect.origin.y / boundsSize.height * ph,
                           rect.size.width / boundsSize.width * pw,
                           rect.size.height / boundsSize.height * ph);
    // 向内取整：选区边框/手柄画在 rect 边缘上，向外取整会把边框像素裁进图里。
    CGFloat x0 = ceil(px.origin.x), y0 = ceil(px.origin.y);
    CGFloat x1 = floor(px.origin.x + px.size.width);
    CGFloat y1 = floor(px.origin.y + px.size.height);
    px = CGRectIntersection(CGRectMake(x0, y0, x1 - x0, y1 - y0),
                            CGRectMake(0, 0, pw, ph));
    if (px.size.width < 1 || px.size.height < 1) return nil;
    CGImageRef cropped = CGImageCreateWithImageInRect(image.CGImage, px);
    if (!cropped) return nil;
    CGFloat cropScale = pw / boundsSize.width;
    UIImage *sub = [UIImage imageWithCGImage:cropped
                                       scale:cropScale
                                 orientation:UIImageOrientationUp];
    CGImageRelease(cropped);
    // 必须把裁图重绘成独立位图：抓屏图是 IOSurface 后备，子图直接给
    // UIImageView 显示（贴图/编辑）会黑屏/只剩顶部一条，而复制/保存
    // 编码时强制渲染所以正常（run #268 冻结贴图/编辑黑图）。
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = cropScale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:sub.size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [sub drawInRect:CGRectMake(0, 0, sub.size.width, sub.size.height)];
    }];
}

// 把抓屏图归一化为 boundsSize（点）x 屏幕 scale、方向 Up 的图，
// 保证冻结背景 1:1 对齐、裁剪坐标换算一致（私有抓屏接口可能带旋转/像素尺寸）。
static UIImage *STNormalizedScreenImage(UIImage *image, CGSize boundsSize) {
    if (!image.CGImage || boundsSize.width < 1 || boundsSize.height < 1) return image;
    CGFloat scale = UIScreen.mainScreen.scale;
    CGFloat pw = (CGFloat)CGImageGetWidth(image.CGImage);
    CGFloat ph = (CGFloat)CGImageGetHeight(image.CGImage);
    (void)pw; (void)ph;
    // 不走早返回：抓屏图是 IOSurface 后备，原样保留会让后续裁图子图
    // 在 UIImageView 里显示黑屏；统一重绘成独立位图再裁。
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = scale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:boundsSize format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        // drawInRect 按 imageOrientation 摆正；尺寸不一致时等比填满（居中裁切）。
        CGSize size = image.size;
        CGFloat r = MAX(boundsSize.width / MAX(1, size.width),
                        boundsSize.height / MAX(1, size.height));
        CGSize drawn = CGSizeMake(size.width * r, size.height * r);
        [image drawInRect:CGRectMake((boundsSize.width - drawn.width) / 2,
                                     (boundsSize.height - drawn.height) / 2,
                                     drawn.width, drawn.height)];
    }];
}

static void STStoreSelection(CGRect rect) {
    if (rect.size.width < STMinSelection || rect.size.height < STMinSelection) return;
    [[NSUserDefaults standardUserDefaults] setObject:NSStringFromCGRect(rect)
                                              forKey:STLastRectKey];
}

static CGImagePropertyOrientation STVisionOrientation(UIImageOrientation o) {
    switch (o) {
        case UIImageOrientationUp: return kCGImagePropertyOrientationUp;
        case UIImageOrientationDown: return kCGImagePropertyOrientationDown;
        case UIImageOrientationLeft: return kCGImagePropertyOrientationLeft;
        case UIImageOrientationRight: return kCGImagePropertyOrientationRight;
        case UIImageOrientationUpMirrored: return kCGImagePropertyOrientationUpMirrored;
        case UIImageOrientationDownMirrored: return kCGImagePropertyOrientationDownMirrored;
        case UIImageOrientationLeftMirrored: return kCGImagePropertyOrientationLeftMirrored;
        case UIImageOrientationRightMirrored: return kCGImagePropertyOrientationRightMirrored;
    }
    return kCGImagePropertyOrientationUp;
}

// ------------------------------------------------ 穿透容器 / 窗口

// hitTest 只返回子视图命中的结果，自身不吃触摸。
@interface STPassthroughView : UIView
@end
@implementation STPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@class STSnapPinView;
@interface STSnapWindow : UIWindow
@property(nonatomic) BOOL cropActive;
@property(nonatomic) BOOL panelActive;
@property(nonatomic, weak) UIView *pinContainer;
@property(nonatomic, weak) UIView *cropView;
@property(nonatomic, weak) UIView *panelView;
@end
@implementation STSnapWindow
- (BOOL)_canAffectStatusBarAppearance { return NO; }
// 框选/面板期间触摸必须全部被本窗口消费，绝不漏到下层 App：
// hitTest 直接落到框选层/面板（其子控件优先），不依赖 passthrough 容器判定。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!CGRectContainsPoint(self.bounds, point)) return nil;
    if (self.panelActive && self.panelView) {
        CGPoint p = [self convertPoint:point toView:self.panelView];
        return [self.panelView hitTest:p withEvent:event] ?: self.panelView;
    }
    if (self.cropActive && self.cropView) {
        CGPoint p = [self convertPoint:point toView:self.cropView];
        return [self.cropView hitTest:p withEvent:event] ?: self.cropView;
    }
    return [super hitTest:point withEvent:event];
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (!CGRectContainsPoint(self.bounds, point)) return NO;
    if (self.cropActive || self.panelActive) return YES;
    if (self.rootViewController.presentedViewController) return YES;
    for (UIView *pin in self.pinContainer.subviews) {
        if (!pin.hidden && pin.alpha > 0.01 && CGRectContainsPoint(pin.frame, point))
            return YES;
    }
    return NO; // 其余区域穿透到下面的 App
}
@end

// ------------------------------------------------ 贴图视图（声明）

@interface STSnapPinView : UIView
@property(nonatomic, strong, readonly) UIImage *image;
@property(nonatomic) BOOL shadowOn;
// 左上角标（如长图的「长」）：仅贴图显示层，保存/复制的原图不带角标。
@property(nonatomic, copy, nullable) NSString *badgeText;
@property(nonatomic, copy) void (^onAction)(NSInteger action, STSnapPinView *pin);
@property(nonatomic, copy) void (^onFling)(STSnapPinView *pin, CGPoint velocity);
- (instancetype)initWithImage:(UIImage *)image frame:(CGRect)frame;
@end

// ------------------------------------------------ 框选层（声明）

@interface STCropView : UIView
@property(nonatomic, readonly) CGRect selectionRect;
@property(nonatomic, readonly) BOOL hasSelection;
@property(nonatomic, copy) void (^onConfirm)(CGRect rect);
@property(nonatomic, copy) void (^onAction)(NSInteger action, CGRect rect);
@property(nonatomic, copy) void (^onCancel)(void);
- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image
                         mode:(STSnapMode)mode instant:(BOOL)instant;
- (void)presentAnimated;
// 历史/OCR 面板打开时隐藏底部常驻条，面板关闭后恢复。
- (void)setBottomBarHidden:(BOOL)hidden;
@end

// ------------------------------------------------ 框选层实现

@implementation STCropView {
    UIImage *_image;
    STSnapMode _mode;
    BOOL _instant;
    CGRect _sel;
    BOOL _hasSel;
    CGRect _dragRect;
    CGPoint _dragStart;
    STDragEdge _edge;
    BOOL _dragging;
    BOOL _touchInside;
    BOOL _hasSelBefore;
    BOOL _ignoreTouch;
    NSUInteger _snapMask;
    NSTimeInterval _lastTapTime;
    CGPoint _lastTapPoint;
    dispatch_block_t _pendingTap;
    UIImageView *_bg;
    CAShapeLayer *_dim, *_borderDark, *_border, *_handles, *_handlesCore, *_guides, *_branch;
    CAShapeLayer *_borderGlow, *_handlesGlow; // 发光辉光层（框色，设置开关）
    UIView *_bar;                     // 动作卡片（顶行尺寸/历史/关闭 + 工具行）
    UIView *_cardClip;                // 卡片内裁剪层（圆角裁剪，_bar 本身留阴影）
    UILabel *_cardSizeLabel;          // 顶行左：选区像素尺寸（实时）
    UIButton *_cardHistoryButton;     // 顶行右：历史（设置开关控制）
    UIButton *_cardCloseButton;       // 顶行右：关闭 ✕（设置开关控制）
    UIView *_cardDivider;
    UIScrollView *_barScroll;
    NSUInteger _barButtonCount;       // 工具行按键数（不含顶行历史/关闭）
    UIView *_bottomBar;               // 底部常驻功能条（标准/冻结）
    NSUInteger _bottomBarButtonCount; // 实际显示的底部键数（设置开关后 1..6）
    BOOL _bottomBarPanelHidden;
    NSTimeInterval _urlLongPressTime; // URL 键长按已触发时刻，吞掉随后的点按
    CADisplayLink *_buttonGlowLink;   // 按键文字炫彩发光流动动画（会话结束停）
    CGFloat _buttonGlowPhase;
    BOOL _buttonGlowOn;
    NSInteger _buttonGlowTier; // 九档炫光（0 关，见 STShared）
}

- (CGRect)selectionRect { return _hasSel ? _sel : CGRectZero; }
- (BOOL)hasSelection { return _hasSel; }

- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image
                         mode:(STSnapMode)mode instant:(BOOL)instant {
    if ((self = [super initWithFrame:frame])) {
        _image = image; _mode = mode; _instant = instant;
        // alpha 0.01 的底色保证合成器把触摸路由给本窗口（run #268 经验）；
        // 触发后整屏先压暗（见 updateLayers），触摸层保留不回归。
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.01];
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        // 标准模式无背景（看实时画面）；冻结/即时定格传入截图。
        _bg = [[UIImageView alloc] initWithImage:image];
        _bg.frame = self.bounds;
        _bg.contentMode = UIViewContentModeScaleToFill; // sessionImage 已归一化为窗口尺寸
        _bg.userInteractionEnabled = NO;
        _bg.hidden = (mode == STSnapStandard);
        _bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_bg];

        _dim = [CAShapeLayer layer];
        _dim.fillRule = kCAFillRuleEvenOdd;
        _dim.fillColor = [UIColor colorWithWhite:0 alpha:0.35].CGColor;
        [self.layer addSublayer:_dim];

        _guides = [CAShapeLayer layer];
        _guides.strokeColor = UIColor.clearColor.CGColor; // 框色由 applyAppearance 设置
        _guides.lineWidth = 0.5;
        _guides.hidden = YES;
        [self.layer addSublayer:_guides];

        _borderDark = [CAShapeLayer layer];
        _borderDark.fillColor = UIColor.clearColor.CGColor;
        _borderDark.strokeColor = [UIColor colorWithWhite:0 alpha:0.4].CGColor;
        _borderDark.lineWidth = 3.0;
        [self.layer addSublayer:_borderDark];

        // 发光层在边框/圆点之下：同路径宽描边 + shadow 辉光，颜色跟随框色，
        // applyAppearance 按设置开关显隐。shadowPath 随 updateLayers 同步。
        _borderGlow = [CAShapeLayer layer];
        _borderGlow.fillColor = UIColor.clearColor.CGColor;
        _borderGlow.lineWidth = 5.0;
        _borderGlow.shadowOffset = CGSizeZero;
        _borderGlow.shadowRadius = 7.0;
        _borderGlow.shadowOpacity = 0.95;
        [self.layer addSublayer:_borderGlow];

        _handlesGlow = [CAShapeLayer layer];
        _handlesGlow.fillColor = UIColor.clearColor.CGColor;
        _handlesGlow.lineWidth = 4.0;
        _handlesGlow.shadowOffset = CGSizeZero;
        _handlesGlow.shadowRadius = 6.0;
        _handlesGlow.shadowOpacity = 0.95;
        [self.layer addSublayer:_handlesGlow];

        _border = [CAShapeLayer layer];
        _border.fillColor = UIColor.clearColor.CGColor;
        _border.strokeColor = UIColor.clearColor.CGColor; // 框色由 applyAppearance 设置
        _border.lineWidth = 1.5;
        [self.layer addSublayer:_border];

        _handles = [CAShapeLayer layer];
        _handles.fillColor = UIColor.clearColor.CGColor; // 实体框色小圆点，applyAppearance 设置
        _handles.strokeColor = UIColor.clearColor.CGColor;
        _handles.lineWidth = 0;
        [self.layer addSublayer:_handles];

        _handlesCore = [CAShapeLayer layer]; // 圆点中心小白点
        _handlesCore.fillColor = UIColor.whiteColor.CGColor;
        _handlesCore.strokeColor = UIColor.clearColor.CGColor;
        _handlesCore.lineWidth = 0;
        [self.layer addSublayer:_handlesCore];

        _branch = [CAShapeLayer layer];
        _branch.fillColor = UIColor.clearColor.CGColor; // 卡片式不再画分支线，保留图层兼容旧路径
        _branch.strokeColor = UIColor.clearColor.CGColor;
        _branch.lineWidth = 1.5;
        _branch.hidden = YES;
        [self.layer addSublayer:_branch];

        [self buildBar];
        [self buildBottomBar];
        [self applyAppearance];

        // 每次触发都重新框选：不恢复上次选区位置。初始无选区，
        // 底部常驻条先出现，任意位置拖动拉新框，松手定框后动作条才出现。
        // 三模式都不预置/恢复上次选区（用户要求，覆盖 Snapper keepRect）。
        _hasSel = NO;
        _sel = CGRectZero;
        [self updateLayers];
        [self layoutBarAnimated:NO];
    }
    return self;
}

// 动作卡片（参考样式）：圆角大卡片，顶行左选区像素尺寸、右历史+关闭✕，
// 分割线下图标+文字工具行（超出宽度横向滚动）。历史/关闭从工具行移到顶行，
// 仍受设置「动作条按键选择」开关控制；工具行按设置顺序显示其余按键。
static const CGFloat STCardHeaderH = 44.0;
static const CGFloat STCardToolsH = 62.0;
static const CGFloat STCardButtonW = 54.0;

- (UIButton *)cardHeaderButtonWithIcon:(NSString *)icon title:(NSString *)title
                                action:(NSInteger)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.tag = action;
    UIImageView *iv = [[UIImageView alloc]
        initWithImage:[STMingCuteIcon(icon) imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.userInteractionEnabled = NO;
    [btn addSubview:iv];
    if (title.length) {
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectZero];
        lb.text = title;
        lb.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
    }
    [btn addTarget:self action:@selector(actionTapped:)
  forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)buildBar {
    [_bar removeFromSuperview]; // 幂等：重建前清旧卡片，防按钮叠加双影
    _bar = nil; _barScroll = nil;
    _cardSizeLabel = nil; _cardHistoryButton = nil;
    _cardCloseButton = nil; _cardDivider = nil;
    _bar = [[UIView alloc] initWithFrame:CGRectZero];
    _bar.layer.cornerRadius = 24;
    _bar.layer.cornerCurve = kCACornerCurveContinuous;
    _bar.layer.shadowColor = UIColor.blackColor.CGColor;
    _bar.layer.shadowOpacity = 0.18;
    _bar.layer.shadowRadius = 16;
    _bar.layer.shadowOffset = CGSizeMake(0, 4);
    _bar.hidden = YES;
    _cardClip = [[UIView alloc] initWithFrame:CGRectZero];
    _cardClip.layer.cornerRadius = 24;
    _cardClip.layer.cornerCurve = kCACornerCurveContinuous;
    _cardClip.clipsToBounds = YES;
    [_bar addSubview:_cardClip];

    _cardSizeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _cardSizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    _cardSizeLabel.userInteractionEnabled = NO;
    [_cardClip addSubview:_cardSizeLabel];

    NSUInteger hiddenMask = STActionBarHiddenMask();
    if (!(hiddenMask & (1u << STActionHistory))) {
        _cardHistoryButton = [self cardHeaderButtonWithIcon:@"history"
                                                      title:@"历史" action:STActionHistory];
        [_cardClip addSubview:_cardHistoryButton];
    }
    if (!(hiddenMask & (1u << STActionCloseCrop))) {
        _cardCloseButton = [self cardHeaderButtonWithIcon:@"close"
                                                    title:nil action:STActionCloseCrop];
        _cardCloseButton.accessibilityLabel = @"关闭";
        [_cardClip addSubview:_cardCloseButton];
    }
    _cardDivider = [[UIView alloc] initWithFrame:CGRectZero];
    _cardDivider.userInteractionEnabled = NO;
    [_cardClip addSubview:_cardDivider];

    _barScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _barScroll.showsHorizontalScrollIndicator = NO;
    _barScroll.alwaysBounceHorizontal = YES;
    [_cardClip addSubview:_barScroll];

    NSArray<NSString *> *titles = @[@"贴图", @"复制", @"保存", @"分享", @"编辑",
                                    @"套壳", @"OCR", @"扫码", @"历史", @"关闭",
                                    @"URL", @"翻译"];
    NSArray<NSString *> *icons = @[@"pin", @"copy", @"save", @"share", @"edit",
                                   @"frame", @"ocr", @"qrcode", @"history", @"close",
                                   @"link", @"translate"];
    // 设置页「动作条按键选择」：按保存的顺序建键，隐藏的按键不建；
    // 历史/关闭已在顶行，工具行跳过（全关时 mask 回退全显）。
    NSUInteger slot = 0;
    for (NSNumber *actionNumber in STActionBarOrder()) {
        NSUInteger i = (NSUInteger)actionNumber.integerValue;
        if (i >= titles.count || (hiddenMask & (1u << i))) continue;
        if (i == STActionHistory || i == STActionCloseCrop) continue;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = (NSInteger)i; // tag = STSnapAction，过滤后仍对应原动作
        btn.frame = CGRectMake(slot * STCardButtonW, 0, STCardButtonW, STCardToolsH);
        slot++;
        UIImageView *iv = [[UIImageView alloc]
            initWithImage:[STMingCuteIcon(icons[i])
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        iv.frame = CGRectMake((STCardButtonW - 26) / 2.0, 8, 26, 26);
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [btn addSubview:iv];
        UILabel *lb = [[UILabel alloc]
            initWithFrame:CGRectMake(0, STCardToolsH - 22, STCardButtonW, 16)];
        lb.text = titles[i];
        lb.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        lb.textAlignment = NSTextAlignmentCenter;
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
        [btn addTarget:self action:@selector(actionTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        if (i == STActionURL) { // 长按 URL = URL 编辑（同底部条）
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(bottomBarURLLongPressed:)];
            lp.minimumPressDuration = 0.45;
            [btn addGestureRecognizer:lp];
        }
        [_barScroll addSubview:btn];
    }
    _barButtonCount = slot;
    _barScroll.contentSize = CGSizeMake(slot * STCardButtonW, STCardToolsH);
    [self addSubview:_bar];
}


// 按键文字炫彩发光（外观开关，默认关）：动作卡片+底部条按键文字呈
// 流动渐变图案色 + 同色辉光，图标同步色相辉光。DisplayLink 轻微
// 流动（约 8 秒一圈），会话结束（removeFromSuperview）即停。
- (NSArray<UIButton *> *)buttonGlowTargets {
    NSMutableArray<UIButton *> *targets = [NSMutableArray array];
    if (_cardHistoryButton) [targets addObject:_cardHistoryButton];
    for (UIView *v in _barScroll.subviews)
        if ([v isKindOfClass:UIButton.class]) [targets addObject:(UIButton *)v];
    for (UIView *v in _bottomBar.subviews)
        if ([v isKindOfClass:UIButton.class]) [targets addObject:(UIButton *)v];
    return targets;
}
// 炫光图标渲染：渐变色按图标 alpha 蒙版直接渲染成图（AlwaysOriginal）。
// 旧版把图案色作 template tintColor，真机只渲染成近白色（图标发白
// 无色即此因）；阴影同理改实色。原图存 associated object 供恢复。
static const char STGlowOriginalImageKey;
- (UIImage *)buttonGlowIconImage:(UIImage *)original
                            tier:(NSInteger)tier phase:(CGFloat)phase {
    if (!original.CGImage) return original;
    NSInteger step = (NSInteger)floor(fmod(fmod(phase, 1.0) + 1.0, 1.0) * 24.0);
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key = [NSString stringWithFormat:@"%p-%ld-%ld",
                     (void *)original.CGImage, (long)tier, (long)step];
    UIImage *hit = cache[key];
    if (hit) return hit;
    if (cache.count > 600) [cache removeAllObjects];
    CGSize size = CGSizeMake(26, 26);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 3.0; fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    CGFloat basePhase = step / 24.0;
    UIImage *img = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        // 横向流动渐变（9 档锚点色带，相位偏移）
        NSMutableArray *colors = [NSMutableArray array];
        for (int i = 0; i <= 9; i++)
            [colors addObject:(id)STButtonGlowTierColor(tier,
                basePhase + i / 9.0).CGColor];
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space,
            (__bridge CFArrayRef)colors, NULL);
        CGContextDrawLinearGradient(cg, gradient,
            CGPointMake(0, 0), CGPointMake(size.width, size.height), 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
        // 白色高光带
        CGFloat bandX = size.width * (0.25 + 0.5 * basePhase);
        CGContextSetBlendMode(cg, kCGBlendModeOverlay);
        [[UIColor colorWithWhite:1 alpha:0.55] setFill];
        CGContextFillRect(cg, CGRectMake(bandX - 3, 0, 6, size.height));
        CGContextSetBlendMode(cg, kCGBlendModeNormal);
        // 以图标 alpha 为蒙版裁出图标形状
        CGContextSetBlendMode(cg, kCGBlendModeDestinationIn);
        [original drawInRect:CGRectMake(0, 0, size.width, size.height)];
        CGContextSetBlendMode(cg, kCGBlendModeNormal);
    }];
    img = [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (img) cache[key] = img;
    return img ?: original;
}
- (void)refreshButtonGlow {
    NSArray<UIButton *> *targets = [self buttonGlowTargets];
    for (NSUInteger i = 0; i < targets.count; i++) {
        CGFloat phase = _buttonGlowPhase + (CGFloat)i * 0.07;
        // 炫光只作用于图标：文字保持普通前景色、不发光。
        UIColor *solid = STButtonGlowTierColor(_buttonGlowTier, phase);
        BOOL bright = _buttonGlowTier == 9;
        for (UIView *sub in targets[i].subviews) {
            if ([sub isKindOfClass:UIImageView.class]) {
                UIImageView *iv = (UIImageView *)sub;
                UIImage *original = objc_getAssociatedObject(iv,
                    &STGlowOriginalImageKey);
                if (!original) {
                    original = iv.image;
                    if (original)
                        objc_setAssociatedObject(iv, &STGlowOriginalImageKey,
                            original, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                iv.image = [self buttonGlowIconImage:original
                                                tier:_buttonGlowTier
                                               phase:phase];
                iv.tintColor = nil;
                // 炫光只在图标 logo 本身（渐变渲染成图），不加 shadow
                // 辉光：背景/卡片/按键底不发光、无光晕溢出。
                sub.layer.shadowOpacity = 0;
                sub.layer.shadowRadius = 0;
                sub.layer.shadowColor = UIColor.clearColor.CGColor;
            } else if ([sub isKindOfClass:UILabel.class]) {
                sub.layer.shadowOpacity = 0;
                sub.layer.shadowRadius = 0;
            }
        }
        targets[i].layer.shadowOpacity = 0;
        targets[i].layer.shadowRadius = 0;
        targets[i].layer.shadowColor = UIColor.clearColor.CGColor;
        (void)solid; (void)bright;
    }
}
- (void)clearButtonGlowShadows {
    for (UIButton *btn in [self buttonGlowTargets]) {
        btn.layer.shadowOpacity = 0;
        btn.layer.shadowRadius = 0;
        btn.layer.shadowColor = UIColor.clearColor.CGColor;
        for (UIView *sub in btn.subviews) {
            sub.layer.shadowOpacity = 0;
            sub.layer.shadowRadius = 0;
            sub.layer.shadowColor = UIColor.clearColor.CGColor;
            if ([sub isKindOfClass:UIImageView.class]) {
                UIImage *original = objc_getAssociatedObject(sub,
                    &STGlowOriginalImageKey);
                if (original) ((UIImageView *)sub).image = original;
            }
        }
    }
}
- (void)buttonGlowTick:(CADisplayLink *)link {
    _buttonGlowPhase = fmod(_buttonGlowPhase + link.duration / 5.0, 1.0);
    [self refreshButtonGlow];
}
- (void)startButtonGlowAnimation {
    if (!_buttonGlowOn || _buttonGlowLink) return;
    _buttonGlowLink = [CADisplayLink displayLinkWithTarget:self
                                                  selector:@selector(buttonGlowTick:)];
    if ([_buttonGlowLink respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
        // iOS 15+ 限 30fps 轻微流动，省电不卡。
        _buttonGlowLink.preferredFrameRateRange = CAFrameRateRangeMake(15, 30, 30);
    }
    [_buttonGlowLink addToRunLoop:NSRunLoop.mainRunLoop
                          forMode:NSRunLoopCommonModes];
}
- (void)stopButtonGlowAnimation {
    [_buttonGlowLink invalidate];
    _buttonGlowLink = nil;
}

// 外观：卡片/底部条背景色、选区框色（边框/圆点/辅助线/尺寸文字），
// 图标与文字随背景明暗自动黑白。每次触发 presentAnimated 时刷新，
// 设置「外观」改色后下次触发即生效。
- (void)applyAppearance {
    UIColor *cardBG = STActionCardBackgroundColor();
    UIColor *frame = STSelectionFrameColor();
    UIColor *fg = STContrastingForegroundColor(cardBG);
    _border.strokeColor = frame.CGColor;
    _handles.fillColor = frame.CGColor; // 实体填充跟随框色，不再白心描边
    // 发光：辉光层描边+阴影同框色；关则整层隐藏（updateLayers 同步 path）。
    BOOL glow = STSelectionFrameGlowEnabled();
    _borderGlow.hidden = _handlesGlow.hidden = !glow;
    _borderGlow.strokeColor = [frame colorWithAlphaComponent:0.55].CGColor;
    _borderGlow.shadowColor = frame.CGColor;
    _handlesGlow.strokeColor = [frame colorWithAlphaComponent:0.55].CGColor;
    _handlesGlow.shadowColor = frame.CGColor;
    _guides.strokeColor = [frame colorWithAlphaComponent:0.45].CGColor;
    // 尺寸文字跟随框色；框色太浅（如改成薄荷绿时）在浅底上压暗保可读。
    UIColor *accent = frame;
    if (STColorLuminance(frame) > 0.55 && STColorLuminance(cardBG) > 0.6) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if ([frame getRed:&r green:&g blue:&b alpha:&a])
            accent = [UIColor colorWithRed:r * 0.55 green:g * 0.55 blue:b * 0.55 alpha:1];
    }
    _cardClip.backgroundColor = cardBG;
    _cardSizeLabel.textColor = accent;
    _cardDivider.backgroundColor = [fg colorWithAlphaComponent:0.12];
    for (UIButton *btn in @[_cardHistoryButton ?: [NSNull null],
                            _cardCloseButton ?: [NSNull null]]) {
        if (![btn isKindOfClass:UIButton.class]) continue;
        for (UIView *sub in btn.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                ((UIImageView *)sub).tintColor = (btn == _cardHistoryButton) ? accent : fg;
            else if ([sub isKindOfClass:UILabel.class])
                ((UILabel *)sub).textColor = accent;
        }
    }
    for (UIView *v in _barScroll.subviews) {
        if (![v isKindOfClass:UIButton.class]) continue;
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                ((UIImageView *)sub).tintColor = fg;
            else if ([sub isKindOfClass:UILabel.class])
                ((UILabel *)sub).textColor = fg;
        }
    }
    // 底部条与卡片同背景色/前景色，样式协调。
    _bottomBar.backgroundColor = cardBG;
    for (UIView *v in _bottomBar.subviews) {
        if (![v isKindOfClass:UIButton.class]) { // 分隔线
            v.backgroundColor = [fg colorWithAlphaComponent:0.14];
            continue;
        }
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                ((UIImageView *)sub).tintColor = fg;
            else if ([sub isKindOfClass:UILabel.class])
                ((UILabel *)sub).textColor = fg;
        }
    }
    // 按键文字炫彩发光：开则覆盖文字/图标色并起流动动画；
    // 关则清辉光、停动画（上方已恢复普通前景色）。
    _buttonGlowTier = STButtonGlowTier();
    _buttonGlowOn = _buttonGlowTier > 0;
    if (_buttonGlowOn) {
        [self refreshButtonGlow];
        if (self.window) [self startButtonGlowAnimation];
    } else {
        [self stopButtonGlowAnimation];
        [self clearButtonGlowShadows];
    }
}

// 底部常驻功能条（参考 Clippa）：截图 / 套壳 / 长截图 / OCR / URL / 关闭，
// 设置「底部按键选择」可开关与拖动排序（id 0..5 与 STShared.h 一致）；即时模式不显示。
// URL 键：点按 = URL 套壳（ntonia://tk 路径），长按 = URL 编辑（ntonia://bj 路径）。
- (void)buildBottomBar {
    if (_instant) return;
    _bottomBar = [[UIView alloc] initWithFrame:CGRectZero];
    _bottomBar.layer.cornerRadius = 24; // 与动作卡片同圆角/背景色（applyAppearance）
    _bottomBar.layer.cornerCurve = kCACornerCurveContinuous;
    _bottomBar.layer.shadowColor = UIColor.blackColor.CGColor;
    _bottomBar.layer.shadowOpacity = 0.18;
    _bottomBar.layer.shadowRadius = 16;
    _bottomBar.layer.shadowOffset = CGSizeMake(0, 4);
    _bottomBar.hidden = YES;
    NSArray<NSString *> *titles = @[@"截图", @"套壳", @"长截图", @"OCR", @"URL", @"关闭", @"编辑"];
    NSArray<NSString *> *icons = @[@"camera", @"frame", @"longshot", @"ocr", @"link", @"close", @"edit"];
    NSInteger tags[7] = {STActionScreenshotFull, STActionFrame, STActionLongCapture,
                         STActionOCR, STActionURLFrame, STActionCloseCrop, STActionEdit};
    NSUInteger hidden = STBottomBarHiddenMask();
    NSMutableArray<NSNumber *> *visible = [NSMutableArray array];
    for (NSNumber *num in STBottomBarOrder())
        if (!(hidden & (1u << (NSUInteger)num.integerValue))) [visible addObject:num];
    if (!visible.count) visible = [@[@0, @1, @2, @3, @4, @5, @6] mutableCopy]; // 全关回退全显（mask 层已兜底）
    _bottomBarButtonCount = visible.count;
    CGFloat bw = 52, barH = 56;
    for (NSUInteger i = 0; i < visible.count; i++) {
        NSUInteger bid = (NSUInteger)visible[i].integerValue;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = tags[bid];
        btn.frame = CGRectMake(i * bw, 0, bw, barH);
        UIImageView *iv = [[UIImageView alloc]
            initWithImage:[STMingCuteIcon(icons[bid])
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        iv.frame = CGRectMake((bw - 26) / 2.0, 7, 26, 26);
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [btn addSubview:iv];
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(0, barH - 20, bw, 15)];
        lb.text = titles[bid];
        lb.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        lb.textAlignment = NSTextAlignmentCenter;
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
        [btn addTarget:self action:@selector(bottomBarTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        if (tags[bid] == STActionURLFrame) { // 长按 URL = URL 编辑
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(bottomBarURLLongPressed:)];
            lp.minimumPressDuration = 0.45;
            [btn addGestureRecognizer:lp];
        }
        [_bottomBar addSubview:btn];
        if (i > 0) { // 分隔线
            UIView *sep = [[UIView alloc] initWithFrame:
                CGRectMake(i * bw - 0.25, 10, 0.5, barH - 20)];
            sep.backgroundColor = [UIColor colorWithWhite:0 alpha:0.14]; // applyAppearance 按明暗刷新
            sep.userInteractionEnabled = NO;
            [_bottomBar addSubview:sep];
        }
    }
    [self addSubview:_bottomBar];
}

// 底部条 frame（安全区上方 12pt 居中）；即时模式返回 CGRectNull。
- (CGRect)bottomBarFrame {
    if (!_bottomBar) return CGRectNull;
    CGRect b = self.bounds;
    CGFloat barW = MIN(b.size.width - 16, (CGFloat)MAX(_bottomBarButtonCount, (NSUInteger)1) * 52.0), barH = 56;
    CGFloat y = b.size.height - self.safeAreaInsets.bottom - 12 - barH;
    return CGRectMake((b.size.width - barW) / 2, y, barW, barH);
}

- (void)layoutBottomBar {
    if (!_bottomBar) return;
    _bottomBar.frame = [self bottomBarFrame];
    // 显示键等分条宽：6 键小屏（320pt）每键约 50pt 压缩适配，键少时条随之变窄居中。
    CGFloat bw = _bottomBar.bounds.size.width /
        (CGFloat)MAX(_bottomBarButtonCount, (NSUInteger)1), barH = 56;
    NSUInteger btnIndex = 0, sepIndex = 0;
    for (UIView *v in _bottomBar.subviews) {
        if (![v isKindOfClass:UIButton.class]) { // 分隔线
            sepIndex++;
            v.frame = CGRectMake(sepIndex * bw - 0.25, 10, 0.5, barH - 20);
            continue;
        }
        v.frame = CGRectMake(btnIndex * bw, 0, bw, barH);
        btnIndex++;
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                sub.frame = CGRectMake((bw - 26) / 2.0, 7, 26, 26);
            else if ([sub isKindOfClass:UILabel.class])
                sub.frame = CGRectMake(0, barH - 20, bw, 15);
        }
        // OCR 需有选区；套壳无选区=全屏套壳，其余键无选区也可用。
        BOOL usable = _hasSel || v.tag != STActionOCR;
        v.alpha = usable ? 1.0 : 0.35;
        ((UIButton *)v).enabled = usable;
    }
    _bottomBar.hidden = _bottomBarPanelHidden;
}

- (void)setBottomBarHidden:(BOOL)hidden {
    _bottomBarPanelHidden = hidden;
    [self layoutBottomBar];
}

- (void)bottomBarURLLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    _urlLongPressTime = CACurrentMediaTime(); // 吞掉松手后的 TouchUpInside
    [self cancelPendingTap];
    if (self.onAction) self.onAction(STActionURLEdit, _sel);
}

- (void)bottomBarTapped:(UIButton *)sender {
    // URL 键长按已触发编辑时，松手的点按不再触发套壳。
    if (sender.tag == STActionURLFrame &&
        CACurrentMediaTime() - _urlLongPressTime < 1.0) return;
    [self cancelPendingTap];
    // 「截图」：系统原版截屏（带预览），不依赖选区（双击全屏手势不变）。
    if (sender.tag == STActionScreenshotFull) {
        if (self.onAction) self.onAction(sender.tag, self.bounds);
        return;
    }
    if (!_hasSel && sender.tag == STActionOCR)
        return;
    // 底部套壳/编辑无选区：整屏（rect=全屏，取图走 obtainCrop 全屏路径，
    // 标准模式隐藏窗口重抓、冻结/即时裁定格图，均不带框选 UI）；
    // 编辑未拉框=全图编辑，已拉框=选区编辑。
    CGRect rect = (!_hasSel && (sender.tag == STActionFrame ||
                                 sender.tag == STActionEdit)) ? self.bounds : _sel;
    if (self.onAction) self.onAction(sender.tag, rect);
}

- (void)presentAnimated {
    [self applyAppearance]; // 设置「外观」改色后下次触发即生效
    [self startButtonGlowAnimation]; // 炫彩发光开时流动（关时内部直接返回）
    _dim.opacity = 0;
    [UIView animateWithDuration:0.22 animations:^{ self->_dim.opacity = 1; }];
    if (!_instant) {
        [self layoutBottomBar]; // 底部常驻条与动作条一起入场
        if (_bottomBar && !_bottomBar.hidden) {
            _bottomBar.alpha = 0;
            [UIView animateWithDuration:0.2 animations:^{ self->_bottomBar.alpha = 1; }];
        }
        if (_hasSel) [self showBar]; // 动作条有选区后才出现；关闭走底部条/点外取消
        else [self hideBar];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _bg.frame = self.bounds;
    if (_hasSel) { // 旋转/尺寸变化时把选区钳回屏内
        CGRect b = self.bounds;
        CGRect r = _sel;
        r.size.width = MIN(r.size.width, b.size.width);
        r.size.height = MIN(r.size.height, b.size.height);
        r.origin.x = MAX(0, MIN(b.size.width - r.size.width, r.origin.x));
        r.origin.y = MAX(0, MIN(b.size.height - r.size.height, r.origin.y));
        _sel = r;
    }
    [self updateLayers];
    [self layoutBottomBar];
    [self layoutBarAnimated:NO];
}

- (void)updateLayers {
    [self layoutBottomBar]; // 选区有无变化时同步底部条置灰状态
    CGRect b = self.bounds;
    // 三模式触发后整屏先暗下来（与拉框后框外压暗同等 0.35）；
    // 拉出选区后 even-odd 挖空选区内恢复明亮、框外保持暗。
    // alpha 0.01 底色触摸层保留，标准模式触摸不漏下层。
    UIBezierPath *dimPath = [UIBezierPath bezierPathWithRect:b];
    if (_hasSel) [dimPath appendPath:[UIBezierPath bezierPathWithRect:_sel]];
    _dim.path = dimPath.CGPath;
    _dim.fillColor = [UIColor colorWithWhite:0 alpha:0.35].CGColor;
    _dim.hidden = NO;
    _border.hidden = _borderDark.hidden = _handles.hidden = _handlesCore.hidden = !_hasSel;
    if (!_hasSel) _borderGlow.hidden = _handlesGlow.hidden = YES;
    else if (STSelectionFrameGlowEnabled())
        _borderGlow.hidden = _handlesGlow.hidden = NO;
    _guides.hidden = !(_hasSel && _dragging);
    if (!_hasSel) { _branch.hidden = YES; return; }

    UIBezierPath *rectPath = [UIBezierPath bezierPathWithRect:_sel];
    _border.path = rectPath.CGPath;
    _borderDark.path = rectPath.CGPath;
    _borderGlow.path = rectPath.CGPath;
    // shadowPath 必须是描边路径：用闭合矩形会把阴影画成整块填充，
    // 选区内部全发光（真机截图整框变绿即此因）。只辉光边框本身。
    CGPathRef borderStroke = CGPathCreateCopyByStrokingPath(rectPath.CGPath,
        NULL, 5.0, kCGLineCapRound, kCGLineJoinRound, 10.0);
    _borderGlow.shadowPath = borderStroke;
    CGPathRelease(borderStroke);

    // 四角 + 四边中点手柄（实体框色小圆点；触摸热区由拖动判定保持不变）
    UIBezierPath *h = [UIBezierPath bezierPath];
    UIBezierPath *core = [UIBezierPath bezierPath];
    CGFloat hs = 5.5;
    CGPoint pts[8] = {
        {_sel.origin.x, _sel.origin.y}, {CGRectGetMidX(_sel), _sel.origin.y},
        {CGRectGetMaxX(_sel), _sel.origin.y}, {CGRectGetMaxX(_sel), CGRectGetMidY(_sel)},
        {CGRectGetMaxX(_sel), CGRectGetMaxY(_sel)}, {CGRectGetMidX(_sel), CGRectGetMaxY(_sel)},
        {_sel.origin.x, CGRectGetMaxY(_sel)}, {_sel.origin.x, CGRectGetMidY(_sel)}
    };
    for (int i = 0; i < 8; i++) {
        // 手柄中心钳回屏内：全屏选区时四角/四边手柄仍完整可见。
        CGFloat hx = MAX(hs / 2, MIN(b.size.width - hs / 2, pts[i].x));
        CGFloat hy = MAX(hs / 2, MIN(b.size.height - hs / 2, pts[i].y));
        [h appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(hx - hs / 2, hy - hs / 2, hs, hs)]];
        CGFloat cs = 2.2;
        [core appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(hx - cs / 2, hy - cs / 2, cs, cs)]];
    }
    _handles.path = h.CGPath;
    _handlesCore.path = core.CGPath;
    _handlesGlow.path = h.CGPath;
    CGPathRef handlesStroke = CGPathCreateCopyByStrokingPath(h.CGPath,
        NULL, 4.0, kCGLineCapRound, kCGLineJoinRound, 10.0);
    _handlesGlow.shadowPath = handlesStroke;
    CGPathRelease(handlesStroke);

    // 三分辅助线（拖动时显示）
    UIBezierPath *g = [UIBezierPath bezierPath];
    for (int i = 1; i <= 2; i++) {
        CGFloat x = _sel.origin.x + _sel.size.width * i / 3.0;
        [g moveToPoint:CGPointMake(x, _sel.origin.y)];
        [g addLineToPoint:CGPointMake(x, CGRectGetMaxY(_sel))];
        CGFloat y = _sel.origin.y + _sel.size.height * i / 3.0;
        [g moveToPoint:CGPointMake(_sel.origin.x, y)];
        [g addLineToPoint:CGPointMake(CGRectGetMaxX(_sel), y)];
    }
    _guides.path = g.CGPath;

    // 尺寸并入动作卡片顶行左侧，拖动实时更新（不再单独悬浮标签）。
    CGFloat scale = UIScreen.mainScreen.scale;
    _cardSizeLabel.text = [NSString stringWithFormat:@"%d × %d px",
        (int)lround(_sel.size.width * scale), (int)lround(_sel.size.height * scale)];
}

// 动作卡片跟随选区：下方优先，放不下放上方，再不行叠在选区内底部；
// 水平居中于选区并钳制屏内，避让底部常驻条。卡片式无分支线。
- (void)layoutBarAnimated:(BOOL)animated {
    if (!_bar) return;
    _branch.hidden = YES;
    if (_instant) { _bar.hidden = YES; return; }
    CGRect b = self.bounds;
    CGFloat barH = STCardHeaderH + 1 + STCardToolsH, gap = 12;
    CGFloat barW = MIN(b.size.width - 16,
                       MAX(320.0, MIN((CGFloat)_barButtonCount, 7.0) * STCardButtonW + 16));
    barW = MIN(barW, b.size.width - 16);
    CGRect bb = [self bottomBarFrame];
    CGFloat bottomLimit = CGRectIsNull(bb) ? b.size.height - 8
                                           : bb.origin.y - 8;
    if (!_hasSel) {
        // 无选区不显示动作卡片（底部常驻条承担关闭/全屏/长截图）。
        _bar.hidden = YES;
        return;
    }
    CGFloat x = MAX(8, MIN(b.size.width - barW - 8, CGRectGetMidX(_sel) - barW / 2));
    CGFloat yBelow = CGRectGetMaxY(_sel) + gap;
    CGFloat yAbove = _sel.origin.y - gap - barH;
    CGFloat y;
    if (yBelow + barH <= bottomLimit) y = yBelow;
    else if (yAbove >= 8) y = yAbove;
    else y = MAX(8, bottomLimit - barH);
    // 不做 frame 动画：与 alpha 入场动画叠加时会出现图标/标签双影。
    [_bar.layer removeAllAnimations];
    _bar.frame = CGRectMake(x, y, barW, barH);
    _cardClip.frame = _bar.bounds;

    // 顶行：左尺寸，右历史 + 关闭✕。
    CGFloat rightX = barW - 8;
    if (_cardCloseButton) {
        _cardCloseButton.frame = CGRectMake(rightX - 40, 2, 40, STCardHeaderH - 4);
        for (UIView *sub in _cardCloseButton.subviews)
            if ([sub isKindOfClass:UIImageView.class])
                sub.frame = CGRectMake(9, (STCardHeaderH - 4 - 22) / 2.0, 22, 22);
        rightX -= 44;
    }
    if (_cardHistoryButton) {
        _cardHistoryButton.frame = CGRectMake(rightX - 78, 2, 78, STCardHeaderH - 4);
        for (UIView *sub in _cardHistoryButton.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                sub.frame = CGRectMake(4, (STCardHeaderH - 4 - 22) / 2.0, 22, 22);
            else if ([sub isKindOfClass:UILabel.class])
                sub.frame = CGRectMake(30, 0, 48, STCardHeaderH - 4);
        }
        rightX -= 82;
    }
    _cardSizeLabel.frame = CGRectMake(18, 0, MAX(60, rightX - 18), STCardHeaderH);
    _cardDivider.frame = CGRectMake(16, STCardHeaderH, barW - 32, 0.5);

    // 工具行：按键少时居中，超出卡片宽度横向滚动。
    _barScroll.frame = CGRectMake(0, STCardHeaderH + 1, barW, STCardToolsH);
    CGFloat contentW = (CGFloat)_barButtonCount * STCardButtonW;
    CGFloat startX = contentW < barW ? (barW - contentW) / 2.0 : 8.0;
    NSUInteger slot = 0;
    for (UIView *v in _barScroll.subviews) {
        if (![v isKindOfClass:UIButton.class]) continue;
        v.frame = CGRectMake(startX + slot * STCardButtonW, 0,
                             STCardButtonW, STCardToolsH);
        slot++;
    }
    _barScroll.contentSize = CGSizeMake(startX + contentW + 8, STCardToolsH);
}

- (void)showBar {
    if (_instant || !_hasSel) { [self hideBar]; return; }
    [self layoutBarAnimated:NO];
    if (_bar.hidden) {
        [_bar.layer removeAllAnimations];
        _barScroll.contentOffset = CGPointZero;
        _bar.hidden = NO;
        _bar.alpha = 1; // 直接显示，不做 alpha 动画（防重影）
        _branch.hidden = YES; // 卡片式无分支线
    } else {
        [self layoutBarAnimated:YES];
    }
}

- (void)hideBar {
    _bar.hidden = YES;
    _branch.hidden = YES;
}

- (void)actionTapped:(UIButton *)sender {
    if (sender.tag == STActionURL &&
        CACurrentMediaTime() - _urlLongPressTime < 1.0) return;
    if (!_hasSel && sender.tag != STActionCloseCrop &&
        sender.tag != STActionHistory) return;
    if (self.onAction) self.onAction(sender.tag, _sel);
}

// ------------------------------------------------ 手势

- (CGPoint)boundedPoint:(CGPoint)p {
    return CGPointMake(MAX(0, MIN(self.bounds.size.width, p.x)),
                       MAX(0, MIN(self.bounds.size.height, p.y)));
}

- (STDragEdge)edgeAtPoint:(CGPoint)p {
    if (!_hasSel) return STDragNew;
    // Clippa 式：按住框内拖动移动选区，拖边/拖角才缩放。
    // 角热区 30pt 方块优先；边热区向内 20pt、向外 16pt——全屏时四边
    // 在屏内仍可抓拖小，框内其余区域（含贴近边框内侧）按住即移动。
    // 小选区边热区收窄到 12pt，中心移动优先。
    CGFloat minDim = MIN(_sel.size.width, _sel.size.height);
    CGFloat hotIn = minDim < 90.0 ? 12.0 : 20.0;
    CGFloat hotOut = 16.0;
    CGFloat corner = 30.0;
    BOOL nearCornerL = p.x >= _sel.origin.x - hotOut && p.x <= _sel.origin.x + corner;
    BOOL nearCornerR = p.x <= CGRectGetMaxX(_sel) + hotOut && p.x >= CGRectGetMaxX(_sel) - corner;
    BOOL nearCornerT = p.y >= _sel.origin.y - hotOut && p.y <= _sel.origin.y + corner;
    BOOL nearCornerB = p.y <= CGRectGetMaxY(_sel) + hotOut && p.y >= CGRectGetMaxY(_sel) - corner;
    if (nearCornerL && nearCornerT) return STDragLeft | STDragTop;
    if (nearCornerR && nearCornerT) return STDragRight | STDragTop;
    if (nearCornerL && nearCornerB) return STDragLeft | STDragBottom;
    if (nearCornerR && nearCornerB) return STDragRight | STDragBottom;
    BOOL nearL = p.x >= _sel.origin.x - hotOut && p.x <= _sel.origin.x + hotIn;
    BOOL nearR = p.x <= CGRectGetMaxX(_sel) + hotOut && p.x >= CGRectGetMaxX(_sel) - hotIn;
    BOOL nearT = p.y >= _sel.origin.y - hotOut && p.y <= _sel.origin.y + hotIn;
    BOOL nearB = p.y <= CGRectGetMaxY(_sel) + hotOut && p.y >= CGRectGetMaxY(_sel) - hotIn;
    BOOL spanX = p.x >= _sel.origin.x - hotOut && p.x <= CGRectGetMaxX(_sel) + hotOut;
    BOOL spanY = p.y >= _sel.origin.y - hotOut && p.y <= CGRectGetMaxY(_sel) + hotOut;
    if (nearL && spanY) return STDragLeft;
    if (nearR && spanY) return STDragRight;
    if (nearT && spanX) return STDragTop;
    if (nearB && spanX) return STDragBottom;
    if (CGRectContainsPoint(_sel, p)) return STDragMove;
    // 框外拖动 = 重新拉新选区，旧框作废（松手太小才恢复，见 touchesEnded）。
    return STDragNew;
}

- (void)cancelPendingTap {
    if (_pendingTap) { dispatch_block_cancel(_pendingTap); _pendingTap = nil; }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    // 落在动作条/底部常驻条区域的触摸只响应按键（含置灰键），
    // 不触发新框选/双击全屏。
    if ((!_bar.hidden && CGRectContainsPoint(CGRectInset(_bar.frame, -4, -4), p)) ||
        (_bottomBar && !_bottomBar.hidden &&
         CGRectContainsPoint(CGRectInset(_bottomBar.frame, -4, -4), p))) {
        [self cancelPendingTap];
        _ignoreTouch = YES;
        return;
    }
    NSTimeInterval now = CACurrentMediaTime();
    // 双击 = 全屏选区（先取消上一次单击的延迟动作）
    if (_lastTapTime > 0 && now - _lastTapTime < 0.35 &&
        hypot(p.x - _lastTapPoint.x, p.y - _lastTapPoint.y) < 44) {
        [self cancelPendingTap];
        _lastTapTime = 0;
        _ignoreTouch = YES;
        _sel = self.bounds;
        _hasSel = YES;
        STStoreSelection(_sel);
        [self updateLayers];
        if (_instant) { if (self.onConfirm) self.onConfirm(_sel); }
        else [self showBar];
        return;
    }
    [self cancelPendingTap];
    _ignoreTouch = NO;
    _dragStart = p;
    _dragRect = _sel;
    _hasSelBefore = _hasSel;
    _touchInside = _hasSel && CGRectContainsPoint(_sel, p);
    _edge = [self edgeAtPoint:p];
    _dragging = NO;
    _snapMask = 0;
}

- (void)applySnap {
    CGRect b = self.bounds;
    CGRect r = _sel;
    NSUInteger snapped = 0;
    const CGFloat t = 8;
    if (fabs(r.origin.x) <= t) {
        if (_edge == STDragMove) r.origin.x = 0;
        else { r.size.width += r.origin.x; r.origin.x = 0; }
        snapped |= 1;
    }
    CGFloat dxR = b.size.width - CGRectGetMaxX(r);
    if (fabs(dxR) <= t && r.size.width < b.size.width - 16) {
        if (_edge == STDragMove) r.origin.x += dxR;
        else r.size.width += dxR;
        snapped |= 2;
    }
    if (fabs(r.origin.y) <= t) {
        if (_edge == STDragMove) r.origin.y = 0;
        else { r.size.height += r.origin.y; r.origin.y = 0; }
        snapped |= 4;
    }
    CGFloat dyB = b.size.height - CGRectGetMaxY(r);
    if (fabs(dyB) <= t && r.size.height < b.size.height - 16) {
        if (_edge == STDragMove) r.origin.y += dyB;
        else r.size.height += dyB;
        snapped |= 8;
    }
    if (snapped & ~_snapMask) {
        UIImpactFeedbackGenerator *gen =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [gen impactOccurred];
    }
    _snapMask = snapped;
    _sel = r;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_ignoreTouch || _edge == STDragNone) return;
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    CGFloat dx = p.x - _dragStart.x, dy = p.y - _dragStart.y;
    if (!_dragging) {
        if (hypot(dx, dy) <= 6) return; // 单击/拖动阈值
        _dragging = YES;
        [self hideBar]; // 拖动中隐藏动作条
        if (_edge == STDragNew) { _sel = CGRectMake(_dragStart.x, _dragStart.y, 0, 0); _hasSel = YES; }
    }
    CGRect b = self.bounds;
    if (_edge == STDragNew) {
        _sel = CGRectStandardize(CGRectMake(_dragStart.x, _dragStart.y, dx, dy));
        _sel = CGRectIntersection(_sel, b);
    } else if (_edge == STDragMove) {
        CGRect r = _dragRect;
        r.origin.x = MAX(0, MIN(b.size.width - r.size.width, r.origin.x + dx));
        r.origin.y = MAX(0, MIN(b.size.height - r.size.height, r.origin.y + dy));
        _sel = r;
    } else {
        // 调整大小：允许拖过对边翻转（normalize），最小 20pt 钳制
        CGFloat x0 = _dragRect.origin.x, x1 = CGRectGetMaxX(_dragRect);
        CGFloat y0 = _dragRect.origin.y, y1 = CGRectGetMaxY(_dragRect);
        if (_edge & STDragLeft) x0 = MAX(0, MIN(b.size.width, x0 + dx));
        if (_edge & STDragRight) x1 = MAX(0, MIN(b.size.width, x1 + dx));
        if (_edge & STDragTop) y0 = MAX(0, MIN(b.size.height, y0 + dy));
        if (_edge & STDragBottom) y1 = MAX(0, MIN(b.size.height, y1 + dy));
        if (_edge & (STDragLeft | STDragRight)) {
            CGFloat anchor = (_edge & STDragLeft) ? CGRectGetMaxX(_dragRect) : _dragRect.origin.x;
            CGFloat moving = (_edge & STDragLeft) ? x0 : x1;
            if (fabs(moving - anchor) < STMinSelection)
                moving = MAX(0, MIN(b.size.width,
                    anchor + (moving >= anchor ? STMinSelection : -STMinSelection)));
            if (_edge & STDragLeft) x0 = moving; else x1 = moving;
        }
        if (_edge & (STDragTop | STDragBottom)) {
            CGFloat anchor = (_edge & STDragTop) ? CGRectGetMaxY(_dragRect) : _dragRect.origin.y;
            CGFloat moving = (_edge & STDragTop) ? y0 : y1;
            if (fabs(moving - anchor) < STMinSelection)
                moving = MAX(0, MIN(b.size.height,
                    anchor + (moving >= anchor ? STMinSelection : -STMinSelection)));
            if (_edge & STDragTop) y0 = moving; else y1 = moving;
        }
        _sel = CGRectStandardize(CGRectMake(x0, y0, x1 - x0, y1 - y0));
    }
    [self applySnap];
    [self updateLayers];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_ignoreTouch) { _ignoreTouch = NO; return; }
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    BOOL wasDragging = _dragging;
    _dragging = NO;
    _edge = STDragNone;
    if (!wasDragging) {
        if (_instant) {
            // 即时模式（Snapper）：松手即贴/即取消，不等双击判定。
            if (_touchInside && _hasSel) { if (self.onConfirm) self.onConfirm(_sel); }
            else if (self.onCancel) self.onCancel();
            return;
        }
        // 单击：框内确认贴图（延迟 0.32s 等双击全屏判定）；框外不取消，
        // 标准/冻结只能点关闭按键取消（用户要求）。框外单击仅记录时刻
        // 供双击全屏判定，拖动框外仍重新拉框。
        _lastTapTime = CACurrentMediaTime();
        _lastTapPoint = p;
        if (!(_touchInside && _hasSel)) return;
        CGRect rect = _sel;
        __weak typeof(self) weakSelf = self;
        _pendingTap = dispatch_block_create(0, ^{
            STCropView *strong = weakSelf;
            if (!strong) return;
            strong->_pendingTap = nil;
            if (strong.onConfirm) strong.onConfirm(rect);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), _pendingTap);
        return;
    }
    if (_sel.size.width < STMinSelection || _sel.size.height < STMinSelection) {
        if (_instant) { // 即时模式拖太小 = 取消（Snapper grabOrDismiss）
            if (self.onCancel) self.onCancel();
            return;
        }
        _sel = _dragRect; // 太小的新框选：恢复原选区
        _hasSel = _hasSelBefore;
        [self updateLayers];
        [self showBar];
        return;
    }
    _lastTapTime = 0;
    STStoreSelection(_sel);
    [self updateLayers];
    if (_instant) { if (self.onConfirm) self.onConfirm(_sel); }
    else [self showBar];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragging = NO;
    _edge = STDragNone;
    _ignoreTouch = NO;
    [self cancelPendingTap];
    _sel = _dragRect; // 取消拖动恢复拖前选区，不留半成品框
    _hasSel = _hasSelBefore;
    [self updateLayers];
    [self showBar];
}

- (void)removeFromSuperview {
    [self stopButtonGlowAnimation]; // 会话结束停流动动画，不耗电
    [self cancelPendingTap];
    [super removeFromSuperview];
}
@end

// ------------------------------------------------ 贴图视图实现

@interface STSnapPinView () <UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate>
@end

@implementation STSnapPinView {
    UIImageView *_imageView;
    UILabel *_badgeLabel;
    UIButton *_edgeCloseButton;
    CGPoint _panStartCenter;
    CGSize _pinchStartSize;
}

- (instancetype)initWithImage:(UIImage *)image frame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _image = image;
        _shadowOn = YES;
        self.backgroundColor = UIColor.clearColor;
        self.multipleTouchEnabled = YES;
        _imageView = [[UIImageView alloc] initWithImage:image];
        _imageView.frame = self.bounds;
        // 与复制/保存同一张裁图 1:1 呈现：精确铺满、不裁切、不圆角切角。
        _imageView.contentMode = UIViewContentModeScaleToFill;
        _imageView.clipsToBounds = YES;
        _imageView.layer.cornerRadius = 0;
        _imageView.layer.contentsScale = UIScreen.mainScreen.scale;
        _imageView.layer.minificationFilter = kCAFilterLinear;
        _imageView.layer.magnificationFilter = kCAFilterLinear;
        _imageView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _imageView.userInteractionEnabled = NO;
        [self addSubview:_imageView];
        _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _badgeLabel.font = [UIFont systemFontOfSize:11
                                             weight:UIFontWeightSemibold];
        _badgeLabel.textColor = UIColor.whiteColor;
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
        _badgeLabel.layer.cornerRadius = 9;
        _badgeLabel.layer.cornerCurve = kCACornerCurveContinuous;
        _badgeLabel.clipsToBounds = YES;
        _badgeLabel.userInteractionEnabled = NO;
        _badgeLabel.hidden = YES;
        [self addSubview:_badgeLabel];
        // 极限边缘关闭键：贴图拖/甩到屏幕极限边缘时显示，点它关闭；
        // 离开边缘自动隐藏（见 updateEdgeCloseButton）。
        _edgeCloseButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _edgeCloseButton.frame = CGRectMake(0, 0, 32, 32);
        _edgeCloseButton.backgroundColor = [UIColor colorWithRed:1.0
                                                           green:0.23
                                                            blue:0.19
                                                           alpha:0.95];
        _edgeCloseButton.layer.cornerRadius = 16;
        _edgeCloseButton.layer.borderWidth = 1.5;
        _edgeCloseButton.layer.borderColor = UIColor.whiteColor.CGColor;
        _edgeCloseButton.layer.shadowColor = UIColor.blackColor.CGColor;
        _edgeCloseButton.layer.shadowOpacity = 0.35;
        _edgeCloseButton.layer.shadowRadius = 4;
        _edgeCloseButton.layer.shadowOffset = CGSizeMake(0, 1);
        [_edgeCloseButton setImage:STMingCuteIcon(@"close")
                          forState:UIControlStateNormal];
        _edgeCloseButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
        _edgeCloseButton.imageEdgeInsets = UIEdgeInsetsMake(7, 7, 7, 7);
        _edgeCloseButton.hidden = YES;
        [_edgeCloseButton addTarget:self action:@selector(edgeCloseTapped)
                   forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_edgeCloseButton];
        [self applyShadow];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        [self addGestureRecognizer:pan];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePinch:)];
        pinch.delegate = self;
        [self addGestureRecognizer:pinch];

        UITapGestureRecognizer *triple = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTripleTap:)];
        triple.numberOfTapsRequired = 3;
        [self addGestureRecognizer:triple];
        UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleDoubleTap:)];
        dbl.numberOfTapsRequired = 2;
        [dbl requireGestureRecognizerToFail:triple]; // 三击保存优先于双击关闭
        [self addGestureRecognizer:dbl];

        [self addInteraction:[[UIContextMenuInteraction alloc] initWithDelegate:self]];
    }
    return self;
}

- (void)applyShadow {
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = _shadowOn ? 0.35f : 0.0f;
    self.layer.shadowRadius = 12;
    self.layer.shadowOffset = CGSizeMake(0, 4);
    self.layer.shadowPath =
        [UIBezierPath bezierPathWithRect:self.bounds].CGPath;
}

- (void)setShadowOn:(BOOL)shadowOn {
    _shadowOn = shadowOn;
    [self applyShadow];
}

- (void)setBadgeText:(NSString *)badgeText {
    _badgeText = [badgeText copy];
    _badgeLabel.text = badgeText;
    _badgeLabel.hidden = badgeText.length == 0;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _imageView.frame = self.bounds;
    if (_shadowOn || self.layer.shadowOpacity > 0) [self applyShadow];
    if (!_badgeLabel.hidden) {
        [_badgeLabel sizeToFit];
        CGFloat bw = _badgeLabel.frame.size.width + 16;
        _badgeLabel.frame = CGRectMake(8, 8, bw, 20);
        [self bringSubviewToFront:_badgeLabel];
    }
    [self updateEdgeCloseButton];
}

// 拖动/捏合的中心约束（boundedCenter 式）：任一方向至少留 44pt
// 可见，贴图不被拖/缩到完全出屏找不回，极限边缘关闭图标始终可达。
- (CGPoint)boundedCenter:(CGPoint)center {
    UIView *parent = self.superview;
    if (!parent) return center;
    CGRect b = parent.bounds;
    CGFloat hw = self.bounds.size.width / 2, hh = self.bounds.size.height / 2;
    CGFloat keep = 44.0;
    center.x = MAX(-hw + keep, MIN(b.size.width + hw - keep, center.x));
    center.y = MAX(-hh + keep, MIN(b.size.height + hh - keep, center.y));
    return center;
}

- (void)edgeCloseTapped {
    if (self.onAction) self.onAction(STActionClosePin, self);
}

// 极限边缘判定：贴图任一侧只剩 <=48pt 在屏内（拖/甩到极限）时显示
// 关闭图标，定位在可见区域内侧；离开边缘（可见更多）立即隐藏。
- (void)updateEdgeCloseButton {
    UIView *parent = self.superview;
    if (!parent || !_edgeCloseButton) return;
    CGRect b = parent.bounds;
    CGRect f = self.frame;
    CGRect visible = CGRectIntersection(f, b);
    if (CGRectIsEmpty(visible)) { _edgeCloseButton.hidden = YES; return; }
    BOOL atLimit = visible.size.width <= 48.0 || visible.size.height <= 48.0 ||
                   f.origin.x < -f.size.width + 48.0 ||
                   f.origin.y < -f.size.height + 48.0 ||
                   CGRectGetMaxX(f) > b.size.width + f.size.width - 48.0 ||
                   CGRectGetMaxY(f) > b.size.height + f.size.height - 48.0;
    // 贴图本身小于 48 时以是否出屏为准，避免小图常驻图标。
    if (f.size.width <= 48.0 && f.size.height <= 48.0)
        atLimit = !CGRectContainsRect(b, f);
    _edgeCloseButton.hidden = !atLimit;
    if (!atLimit) return;
    CGFloat side = 32.0;
    CGFloat cx = MIN(MAX(CGRectGetMidX(visible), f.origin.x + side / 2 + 4),
                     CGRectGetMaxX(f) - side / 2 - 4);
    CGFloat cy = MIN(MAX(CGRectGetMidY(visible), f.origin.y + side / 2 + 4),
                     CGRectGetMaxY(f) - side / 2 - 4);
    _edgeCloseButton.center = CGPointMake(cx - f.origin.x, cy - f.origin.y);
    [self bringSubviewToFront:_edgeCloseButton];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self.superview bringSubviewToFront:self]; // 点中置顶（不等拖动）
    [super touchesBegan:touches withEvent:event];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
       shouldReceiveTouch:(UITouch *)touch {
    if (_edgeCloseButton && !_edgeCloseButton.hidden &&
        [touch.view isDescendantOfView:_edgeCloseButton])
        return NO; // 关闭图标点按不被拖动/缩放手势抢走
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return ([g isKindOfClass:UIPanGestureRecognizer.class] &&
            [other isKindOfClass:UIPinchGestureRecognizer.class]) ||
           ([g isKindOfClass:UIPinchGestureRecognizer.class] &&
            [other isKindOfClass:UIPanGestureRecognizer.class]);
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    UIView *parent = self.superview;
    if (!parent) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:self]; // 点中置顶
        _panStartCenter = self.center;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:parent];
        self.center = [self boundedCenter:
            CGPointMake(_panStartCenter.x + t.x, _panStartCenter.y + t.y)];
        [self updateEdgeCloseButton]; // 拖到极限边缘即出关闭图标，拖回即消失
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        CGPoint v = [g velocityInView:parent];
        CGRect b = parent.bounds;
        // 甩出不再直接飞走消失：按速度投影后钳到极限边缘停住，
        // 显示关闭按键图标，点它才关闭；拖回屏内图标消失。
        CGPoint target = self.center;
        if (hypot(v.x, v.y) > 900) {
            target.x += v.x * 0.22;
            target.y += v.y * 0.22;
        }
        CGFloat hw = self.bounds.size.width / 2, hh = self.bounds.size.height / 2;
        CGFloat keep = 44.0; // 极限边缘至少留 44pt 可见（含关闭图标）
        target.x = MAX(-hw + keep, MIN(b.size.width + hw - keep, target.x));
        target.y = MAX(-hh + keep, MIN(b.size.height + hh - keep, target.y));
        if (!CGPointEqualToPoint(target, self.center)) {
            [UIView animateWithDuration:0.28
                                  delay:0
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{ self.center = target; }
                             completion:^(BOOL finished) {
                                 [self updateEdgeCloseButton];
                             }];
        } else {
            [self updateEdgeCloseButton];
        }
    }
}

- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    UIView *parent = self.superview;
    if (!parent) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:self];
        _pinchStartSize = self.bounds.size;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (_pinchStartSize.width < 1 || _pinchStartSize.height < 1) return;
        CGFloat maxW = parent.bounds.size.width * 2;
        CGFloat w = MAX(40, MIN(maxW, _pinchStartSize.width * g.scale));
        CGFloat ratio = w / _pinchStartSize.width;
        CGPoint center = self.center; // 以中心缩放（pinchCenter/pinchSize 式）
        self.bounds = CGRectMake(0, 0, w, _pinchStartSize.height * ratio);
        self.center = [self boundedCenter:center];
        [self updateEdgeCloseButton];
    }
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)g {
    if (self.onAction) self.onAction(STActionClosePin, self);
}

- (void)handleTripleTap:(UITapGestureRecognizer *)g {
    if (self.onAction) self.onAction(STActionSaveAndClosePin, self);
}

// 长按菜单（UIContextMenuInteraction，iOS 15+）
- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                        configurationForMenuAtLocation:(CGPoint)location {
    [self.superview bringSubviewToFront:self];
    __weak typeof(self) weakSelf = self;
    UIAction * (^make)(NSString *, NSString *, NSInteger, BOOL) =
        ^UIAction *(NSString *title, NSString *symbol, NSInteger action, BOOL destructive) {
            // "shadow" 等新 SF Symbol 在 iOS 15 返回 nil，回退旧图标。
            UIImage *menuIcon = [UIImage systemImageNamed:symbol]
                ?: [UIImage systemImageNamed:@"circle.lefthalf.filled"];
            UIAction *a = [UIAction actionWithTitle:title
                                              image:menuIcon
                                         identifier:nil
                                            handler:^(__kindof UIAction *act) {
                STSnapPinView *strong = weakSelf;
                if (strong && strong.onAction) strong.onAction(action, strong);
            }];
            if (destructive) a.attributes = UIMenuElementAttributesDestructive;
            return a;
        };
    UIAction *shadow = make(_shadowOn ? @"关闭阴影" : @"开启阴影", @"shadow",
                            STActionToggleShadow, NO);
    shadow.state = _shadowOn ? UIMenuElementStateOn : UIMenuElementStateOff;
    NSArray<UIMenuElement *> *items = @[
        make(@"复制", @"doc.on.doc", STActionCopy, NO),
        make(@"保存", @"square.and.arrow.down", STActionSave, NO),
        make(@"分享", @"square.and.arrow.up", STActionShare, NO),
        make(@"编辑", @"pencil", STActionEdit, NO),
        make(@"套壳", @"iphone", STActionFrame, NO),
        make(@"OCR", @"text.viewfinder", STActionOCR, NO),
        make(@"扫码", @"qrcode.viewfinder", STActionScan, NO),
        shadow,
        make(@"关闭此图", @"xmark.circle", STActionClosePin, YES),
        make(@"关闭全部", @"xmark.circle.fill", STActionCloseAllPins, YES),
    ];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        return [UIMenu menuWithTitle:@"" children:items];
    }];
}
@end

// ------------------------------------------------ 管理器

@interface STSnapManager : NSObject <UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode
              onFinish:(void (^)(UIImage *, CGRect))onFinish
              onCancel:(void (^)(void))onCancel;
- (void)cancelCropNotifying:(BOOL)notify;
- (BOOL)isCropActive;
- (void)pinImage:(UIImage *)image fromRect:(CGRect)rect recordHistory:(BOOL)record;
- (void)pinLongImage:(UIImage *)image;
- (void)closeAllPins;
- (void)openLastSnap;
- (void)showHistory;
- (void)addHistoryImage:(UIImage *)image rect:(CGRect)rect kind:(NSString *)kind;
- (void)registerDarwinNotifications;
- (void)handleDarwinEvent:(NSString *)event;
- (void)handleLockScreen;
- (void)showToast:(NSString *)text;
@end

static void STSnapDarwinCallback(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[STSnapManager shared] handleDarwinEvent:event];
    });
}



@implementation STSnapManager {
    STSnapWindow *_window;
    STPassthroughView *_pinContainer;
    NSMutableArray<STSnapPinView *> *_pins;
    STCropView *_cropView;
    UIImage *_sessionImage;
    STSnapMode _sessionMode;
    void (^_sessionOnFinish)(UIImage *, CGRect);
    void (^_sessionOnCancel)(void);
    UIView *_panelView;          // 历史 / OCR 面板容器（全屏压暗层）
    UICollectionView *_historyGrid;
    NSArray<NSDictionary *> *_historyShown;
    UIView *_historyViewer;          // 历史查看页（点图查看，非贴图）
    NSDictionary *_viewerEntry;
    UIImage *_viewerImage;
    UILabel *_toastLabel;
    NSUInteger _toastToken;
    NSUInteger _sessionGeneration;
    BOOL _actionInFlight;
    dispatch_queue_t _historyQueue;
}

+ (instancetype)shared {
    static STSnapManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [STSnapManager new]; });
    return manager;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pins = [NSMutableArray array];
        _historyQueue = dispatch_queue_create("com.netskao.screenshottools.snaphistory",
                                              DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

// ---------- 窗口 ----------

- (STSnapWindow *)ensureWindow {
    // 必须选前台活跃 scene（与 Overlay 一致）：选错 scene 时窗口能显示
    // 但触摸路由不到，表现为框选拖不动、触摸漏到下层 App。
    UIWindowScene *scene = nil;
    UIWindowScene *fallback = nil;
    for (UIScene *c in UIApplication.sharedApplication.connectedScenes) {
        if (![c isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *s = (UIWindowScene *)c;
        if (s.screen != UIScreen.mainScreen) continue;
        if (!fallback) fallback = s;
        if (s.activationState != UISceneActivationStateForegroundActive) continue;
        scene = s;
        if (s.keyWindow) break;
    }
    if (!scene) scene = fallback;
    if (!scene) return nil;
    if (_window) {
        if (_window.windowScene != scene) _window.windowScene = scene;
        _window.frame = scene.coordinateSpace.bounds;
        return _window;
    }
    STSnapWindow *w = [[STSnapWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 12000;
    w.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    STPassthroughView *rootView = [[STPassthroughView alloc] initWithFrame:w.bounds];
    rootView.backgroundColor = UIColor.clearColor;
    rootView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.view = rootView;
    w.rootViewController = root;
    _pinContainer = [[STPassthroughView alloc] initWithFrame:rootView.bounds];
    _pinContainer.backgroundColor = UIColor.clearColor;
    _pinContainer.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [rootView addSubview:_pinContainer];
    w.pinContainer = _pinContainer;
    w.opaque = NO;
    w.hidden = YES;
    _window = w;
    return w;
}

- (UIView *)rootView { return _window.rootViewController.view; }

- (void)refreshWindowVisibility {
    if (!_window) return;
    _window.cropActive = (_cropView != nil);
    _window.panelActive = (_panelView != nil);
    _window.cropView = _cropView;
    _window.panelView = _panelView;
    // 面板打开时隐藏底部常驻条，面板关闭后恢复（仍在框选会话时）。
    [_cropView setBottomBarHidden:(_panelView != nil)];
    BOOL presented = _window.rootViewController.presentedViewController != nil;
    BOOL need = _pins.count > 0 || _cropView != nil || _panelView != nil ||
                _toastLabel != nil || presented;
    _window.hidden = !need;
    // 框选/面板期间成为 key window 保证触摸路由；结束后交还，避免抢键盘焦点。
    if ((_cropView != nil || _panelView != nil) && !_window.isKeyWindow)
        [_window makeKeyAndVisible];
    else if (_cropView == nil && _panelView == nil && !presented &&
             _window.isKeyWindow)
        [_window resignKeyWindow];
    // 旋转/尺寸变化后把完全出屏的贴图拉回屏内。
    CGRect b = _window.bounds;
    for (STSnapPinView *pin in _pins) {
        if (!CGRectIntersectsRect(pin.frame, b)) {
            CGPoint c = pin.center;
            c.x = MAX(40, MIN(b.size.width - 40, c.x));
            c.y = MAX(40, MIN(b.size.height - 40, c.y));
            pin.center = c;
        }
    }
}

// ---------- 框选会话 ----------

- (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode
              onFinish:(void (^)(UIImage *, CGRect))onFinish
              onCancel:(void (^)(void))onCancel {
    if (!image.CGImage) return;
    if (![self ensureWindow]) return;
    [self dismissPanel];
    if (_cropView) {
        // 会话中再次触发 = 取消框选（toggle），不叠层、不重启新会话。
        [self cancelCropNotifying:YES];
        return;
    }
    STSnapMode snapMode = (mode >= 1 && mode <= 3) ? (STSnapMode)mode : STSnapFreeze;
    CGRect bounds = _window.bounds;
    image = STNormalizedScreenImage(image, bounds.size);
    if (STImageIsMostlyBlack(image)) {
        // 触发图本身黑：框选层还没上屏，立即重抓一次（冻结/即时靠它裁图）。
        UIImage *retry = STNormalizedScreenImage(STCaptureScreenNow(), bounds.size);
        if (retry.CGImage && !STImageIsMostlyBlack(retry)) image = retry;
    }
    _sessionGeneration++;
    _actionInFlight = NO;

    // 即时模式（Snapper showInstantSnapper）：照样出框选界面（定格背景、
    // 无动作条/底部条），拖出选区松手立即贴图，不预置/不直贴上次选区。

    _sessionImage = image;
    _sessionMode = snapMode;
    _sessionOnFinish = [onFinish copy];
    _sessionOnCancel = [onCancel copy];
    STCropView *crop = [[STCropView alloc] initWithFrame:bounds image:image
                                                    mode:snapMode
                                                 instant:(snapMode == STSnapInstant)];
    __weak typeof(self) weakSelf = self;
    crop.onConfirm = ^(CGRect rect) { [weakSelf performAction:STActionPin rect:rect]; };
    crop.onAction = ^(NSInteger action, CGRect rect) {
        [weakSelf performAction:action rect:rect];
    };
    crop.onCancel = ^{ [weakSelf cancelCropNotifying:YES]; };
    _cropView = crop;
    [[self rootView] addSubview:crop]; // 框选层在贴图之上
    STExcludeFromSnapshotRecursive(crop); // 抓屏时排除框选层（边框不进图）
    [self refreshWindowVisibility];
    [crop presentAnimated];
}

- (void)clearSession {
    _sessionImage = nil;
    _sessionOnFinish = nil;
    _sessionOnCancel = nil;
}

- (void)cancelCropNotifying:(BOOL)notify {
    _sessionGeneration++; // 作废进行中的标准模式抓屏回调
    _actionInFlight = NO;
    void (^onCancel)(void) = _sessionOnCancel;
    [_cropView removeFromSuperview];
    _cropView = nil;
    [self clearSession];
    [self refreshWindowVisibility];
    if (notify && onCancel) onCancel();
}

- (BOOL)isCropActive { return _cropView != nil; }

// 退出框选（不通知）；animated 时压暗层淡出，贴图在下层显现。
- (void)exitCropAnimated:(BOOL)animated {
    STCropView *crop = _cropView;
    _cropView = nil;
    crop.userInteractionEnabled = NO; // 淡出期间不再吃触摸
    [self clearSession];
    if (!crop) { [self refreshWindowVisibility]; return; }
    if (animated) {
        // 压暗层立即移除：淡出会盖在贴图上让贴图短暂变暗/偏移感。
        [crop removeFromSuperview];
        [self refreshWindowVisibility];
    } else {
        [crop removeFromSuperview];
        [self refreshWindowVisibility];
    }
}

// 取得选区裁剪图。标准模式隐藏整窗（含贴图）重新抓屏，避免贴图进截图；
// 回调时窗口可能仍隐藏，调用方处理完须 refreshWindowVisibility。
- (void)obtainCropForRect:(CGRect)rect completion:(void (^)(UIImage *))completion {
    UIImage *sessionImage = _sessionImage;
    CGSize boundsSize = _window.bounds.size;
    if (_sessionMode == STSnapStandard) {
        // 隐藏整窗（含边框/手柄/动作条/贴图）并等合成器真正下屏后再抓，
        // 否则保存图会带选区边框。框选层另有 snapshot 排除标记兜底。
        _window.hidden = YES;
        [CATransaction flush];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STNormalizedScreenImage(STCaptureScreenNow(), boundsSize);
            if (shot.CGImage && !STImageIsMostlyBlack(shot)) {
                completion(STCropImage(shot, rect, boundsSize));
                return;
            }
            // 抓到黑图/空图：等合成器稳定后重试一次，仍黑则回退触发时
            // 已抓的整屏图裁切（画面是触发瞬间而非确认瞬间，标准模式
            // 实时变化的取舍：宁可旧一帧也不能给黑图）。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIImage *retry = STNormalizedScreenImage(STCaptureScreenNow(), boundsSize);
                UIImage *use = (retry.CGImage && !STImageIsMostlyBlack(retry))
                    ? retry : sessionImage;
                completion(STCropImage(use, rect, boundsSize));
            });
        });
    } else {
        // 冻结/即时裁定格图；裁图黑则重抓当前画面裁一次，仍黑返回 nil
        // 由调用方 toast，绝不贴黑图/进黑编辑。
        UIImage *crop = STCropImage(sessionImage, rect, boundsSize);
        if (crop && !STImageIsMostlyBlack(crop)) { completion(crop); return; }
        UIImage *shot = STNormalizedScreenImage(STCaptureScreenNow(), boundsSize);
        UIImage *retry = shot.CGImage ? STCropImage(shot, rect, boundsSize) : nil;
        completion((retry && !STImageIsMostlyBlack(retry)) ? retry : nil);
    }
}

// 打开自定义 URL（SpringBoard 内）：先 LSApplicationWorkspace，失败退
// UIApplication openURL；都失败 toast。呼出别的插件的 URL scheme。
- (void)openCustomURL:(NSURL *)url {
    __weak typeof(self) weakSelf = self;
    void (^done)(BOOL) = ^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf refreshWindowVisibility];
            if (!ok) [weakSelf showToast:@"打开URL失败：没有应用处理该链接"];
        });
    };
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defSel = NSSelectorFromString(@"defaultWorkspace");
    id ws = (wsClass && [wsClass respondsToSelector:defSel])
        ? ((id (*)(id, SEL))objc_msgSend)(wsClass, defSel) : nil;
    SEL openSel = NSSelectorFromString(@"openURL:withOptions:completionHandler:");
    if (ws && [ws respondsToSelector:openSel]) {
        ((void (*)(id, SEL, NSURL *, id, void (^)(BOOL, NSError *)))objc_msgSend)(
            ws, openSel, url, nil, ^(BOOL ok, NSError *error) { done(ok); });
        return;
    }
    [UIApplication.sharedApplication openURL:url options:@{}
        completionHandler:^(BOOL ok) { done(ok); }];
}

- (void)performAction:(NSInteger)action rect:(CGRect)rect {
    if (!_cropView) return; // 已退出框选（防动作条连点/延迟单击重复触发）
    if (action == STActionCloseCrop) {
        [self cancelCropNotifying:YES]; // 关闭按键取消，贴图保留
        return;
    }
    if (action == STActionURLFrame || action == STActionURLEdit ||
        action == STActionURL) {
        // 底部条 URL 键：点按套壳 / 长按编辑。发 Darwin 通知复用 Overlay.m
        // 监听（与外部打开 ntonia://tk、ntonia://bj 完全同一路径，含总开关
        // 与 URL 开关判断）；自定义链接只影响外部打开方式，按钮直达动作。
        BOOL isFrame = action != STActionURLEdit; // 动作条 URL 点按=套壳
        CFPreferencesAppSynchronize(ST_DOMAIN);
        // 自定义链接优先：填了就打开该 URL 呼出别的插件，不走套壳/编辑，
        // 也不受 URL套壳/URL编辑开关限制。空链接保持原行为。
        NSString *customLink = isFrame ? STURLButtonTapLink() : STURLButtonLongLink();
        if (customLink.length) {
            NSURL *url = [NSURL URLWithString:customLink];
            if (!url || !url.scheme.length) {
                [self showToast:@"URL链接格式不正确，请在设置→URL按键修改"];
                return;
            }
            [self cancelCropNotifying:YES];
            NSUInteger gen = _sessionGeneration;
            _window.hidden = YES;
            [CATransaction flush];
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                STSnapManager *strong = weakSelf;
                if (!strong || gen != strong->_sessionGeneration) return;
                [strong openCustomURL:url];
            });
            return;
        }
        if (!STMasterEnabled() || !STFlag(isFrame ? ST_URL_FRAME_KEY : ST_URL_EDIT_KEY, NO)) {
            [self showToast:isFrame ? @"URL套壳未开启，请在设置中开启"
                                    : @"URL编辑未开启，请在设置中开启"];
            return; // 留在框选会话，不无反应
        }
        // 干净退出框选（贴图保留）并隐藏整窗，等合成器下屏后再发通知，
        // 保证 Overlay 抓屏不带框选层/双条/贴图；抓屏后恢复贴图可见。
        [self cancelCropNotifying:YES];
        NSUInteger generation = _sessionGeneration;
        _window.hidden = YES;
        [CATransaction flush];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong || generation != strong->_sessionGeneration) return;
            STPost(isFrame ? ST_URL_FRAME : ST_URL_EDIT);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf refreshWindowVisibility]; // 恢复贴图（或新框选/编辑状态）
            });
        });
        return;
    }
    if (action == STActionLongCapture) {
        // 干净退出框选（贴图保留、key window 交还）后再启动长截图，
        // 延迟一拍等窗口可见性落定，避免长截图抓到框选层。
        [self cancelCropNotifying:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STScrollCaptureStart();
        });
        return;
    }
    if (_actionInFlight) return; // 标准模式抓屏期间防连点重复动作
    if (action == STActionScreenshotFull) {
        // 底部条「截图」：系统原版截屏（闪光+左下预览+进相册），
        // 不再整屏贴图、不记历史。两条路径：
        // - 已拉框：选区框/圆点/动作卡片/底部条全部入镜（解除抓屏
        //   排除标记后经一次性 bypass 调原版入口）。
        // - 未拉框：干净截图——整窗隐藏（压暗层/底部条都不入镜），
        //   等合成器下屏后再截；贴图同属本窗一并隐藏，截后恢复。
        // 抓屏完成后短延迟干净退出框选（贴图保留），预览动画时
        // 框选 UI 已消失、不盖系统预览缩略图。
        _actionInFlight = YES; // 防连点叠两次系统截图
        NSUInteger generation = _sessionGeneration;
        __weak typeof(self) weakSelf = self;
        void (^finishShot)(void) = ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            if (generation != strong->_sessionGeneration || !strong->_cropView) return;
            [strong cancelCropNotifying:YES]; // 贴图保留，refresh 恢复其可见
        };
        if (_cropView.hasSelection) {
            STIncludeInSnapshotRecursive(_cropView);
            [_window layoutIfNeeded];
            [CATransaction flush];
            if (!STPerformSystemScreenshotWithPreview()) {
                _actionInFlight = NO;
                STExcludeFromSnapshotRecursive(_cropView); // 恢复排除，留在会话
                [self showToast:@"截图失败，请重试"];
                return;
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), finishShot);
        } else {
            _window.hidden = YES;
            [CATransaction flush];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                STSnapManager *strong = weakSelf;
                if (!strong) return;
                if (generation != strong->_sessionGeneration || !strong->_cropView) {
                    [strong refreshWindowVisibility];
                    return;
                }
                if (!STPerformSystemScreenshotWithPreview()) {
                    strong->_actionInFlight = NO;
                    [strong refreshWindowVisibility]; // 恢复窗口，留在会话
                    [strong showToast:@"截图失败，请重试"];
                    return;
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), finishShot);
            });
        }
        return;
    }
    if (action == STActionHistory) {
        [self exitCropAnimated:NO];
        [self showHistory];
        return;
    }
    void (^onFinish)(UIImage *, CGRect) = _sessionOnFinish;
    NSUInteger generation = _sessionGeneration;
    _actionInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [self obtainCropForRect:rect completion:^(UIImage *crop) {
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        strong->_actionInFlight = NO;
        if (generation != strong->_sessionGeneration) return; // 已取消/新会话
        if (!crop) {
            [strong refreshWindowVisibility]; // 标准模式抓屏时窗口被隐藏
            [strong showToast:@"截图失败，请重试"];
            return; // 保留框选会话，不贴黑图/不进黑编辑
        }
        // 历史记三类：贴图/复制/保存（套壳是保存的一种）。
        // 分享/编辑/OCR/扫码不记（编辑保存时由编辑器记「保存」）。
        NSString *historyKind = action == STActionPin ? @"pin" :
            action == STActionCopy ? @"copy" :
            (action == STActionSave || action == STActionFrame) ? @"save" : nil;
        if (historyKind) [strong addHistoryImage:crop rect:rect kind:historyKind];
        switch (action) {
            case STActionPin:
                [strong addPinImage:crop frame:rect animated:YES];
                [strong exitCropAnimated:YES]; // 压暗淡出，阴影淡入
                if (onFinish) onFinish(crop, rect);
                break;
            case STActionCopy:
                UIPasteboard.generalPasteboard.image = crop;
                [strong exitCropAnimated:NO];
                [strong showToast:@"已复制"];
                break;
            case STActionSave:
                [strong exitCropAnimated:NO];
                [strong saveImage:crop];
                break;
            case STActionShare:
                [strong exitCropAnimated:NO];
                [strong shareImage:crop sourceRect:rect];
                break;
            case STActionEdit:
                [strong exitCropAnimated:NO];
                STShowEditorInWindowCaptured(crop);
                break;
            case STActionFrame: {
                // 未拉框（rect=全屏）整屏截图套壳 cfg+png 原合成；
                // 已拉框区域套壳居中无背景。
                BOOL region = !CGRectEqualToRect(rect, strong->_window.bounds);
                [strong exitCropAnimated:NO];
                [strong applyFrameAndSave:crop region:region];
                break;
            }
            case STActionOCR:
                [strong exitCropAnimated:NO];
                [strong runOCR:crop];
                break;
            case STActionScan:
                [strong exitCropAnimated:NO];
                [strong runScan:crop];
                break;
            case STActionTranslate:
                [strong exitCropAnimated:NO];
                [strong runTranslate:crop];
                break;
            default:
                [strong exitCropAnimated:NO];
                break;
        }
    }];
}

// ---------- 贴图管理 ----------

- (CGRect)clampedPinFrame:(CGRect)frame image:(UIImage *)image {
    CGSize bounds = _window.bounds.size;
    CGRect f = frame;
    if (image.size.width >= 1 && image.size.height >= 1) {
        // 贴图尺寸 = 裁图点尺寸（与复制/保存像素一致），中心对齐选区中心；
        // 选区 rect 因向内取整与裁图差 <1pt，用 rect 尺寸会拉伸/裁切。
        CGPoint center = (f.size.width >= 1 && f.size.height >= 1)
            ? CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f))
            : CGPointMake(bounds.width / 2, bounds.height / 2);
        f.size = image.size;
        f.origin = CGPointMake(center.x - f.size.width / 2,
                               center.y - f.size.height / 2);
    }
    // 保持原始大小；仅当超出屏幕才等比缩小到屏内
    CGFloat scale = MIN(1.0, MIN(bounds.width / MAX(1, f.size.width),
                                 bounds.height / MAX(1, f.size.height)));
    if (scale < 1.0) {
        CGPoint center = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        f.size = CGSizeMake(f.size.width * scale, f.size.height * scale);
        f.origin = CGPointMake(center.x - f.size.width / 2, center.y - f.size.height / 2);
    }
    f.origin.x = MAX(0, MIN(bounds.width - f.size.width, f.origin.x));
    f.origin.y = MAX(0, MIN(bounds.height - f.size.height, f.origin.y));
    return f;
}

// 建贴图并挂回调（阴影默认开、拖动/捏合/双击关闭/三击保存并关闭/
// 长按复制·保存·分享·编辑·套壳·OCR·扫码·阴影开关·关闭、极限边缘
// 关闭图标均在 STSnapPinView/handlePinAction 内，套壳/长图贴图共用）。
- (STSnapPinView *)makePinWithImage:(UIImage *)image frame:(CGRect)frame {
    STSnapPinView *pin = [[STSnapPinView alloc] initWithImage:image frame:frame];
    __weak typeof(self) weakSelf = self;
    pin.onAction = ^(NSInteger action, STSnapPinView *p) {
        [weakSelf handlePinAction:action pin:p];
    };
    pin.onFling = ^(STSnapPinView *p, CGPoint velocity) {
        [weakSelf removePin:p velocity:velocity];
    };
    [_pins addObject:pin];
    [_pinContainer addSubview:pin];
    [self refreshWindowVisibility];
    return pin;
}

- (void)addPinImage:(UIImage *)image frame:(CGRect)frame animated:(BOOL)animated {
    if (!image.CGImage || ![self ensureWindow]) return;
    // 贴图立即以原始大小/位置呈现，不做缩放/淡入（与选区画面一致）。
    (void)animated;
    [self makePinWithImage:image frame:[self clampedPinFrame:frame image:image]];
}

// 适配尺寸贴图框：整图等比装进宽≤屏宽*wr、高≤屏高*hr，居中略偏上；
// 小图最多放大 1.5 倍免糊，大图（套壳成品/长图）等比缩小整图可见。
- (CGRect)fittedPinFrameForImage:(UIImage *)image
                   maxWidthRatio:(CGFloat)widthRatio
                  maxHeightRatio:(CGFloat)heightRatio {
    CGSize bounds = _window.bounds.size;
    CGFloat iw = MAX(1, image.size.width), ih = MAX(1, image.size.height);
    CGFloat scale = MIN(bounds.width * widthRatio / iw,
                        bounds.height * heightRatio / ih);
    scale = MIN(scale, 1.5);
    CGSize size = CGSizeMake(iw * scale, ih * scale);
    CGFloat x = (bounds.width - size.width) / 2;
    CGFloat y = bounds.height * 0.44 - size.height / 2; // 居中略偏上
    y = MAX(12, MIN(bounds.height - size.height - 12, y));
    return CGRectMake(x, y, size.width, size.height);
}

// 套壳成品/长图结果的悬浮贴图：适配尺寸 + 弹簧弹出；historyKind
// 非空时以适配框记历史（套壳 save+pin、长图 longpin）。
- (void)addFittedPinImage:(UIImage *)image
                badgeText:(NSString *)badgeText
              historyKind:(NSString *)historyKind
            maxWidthRatio:(CGFloat)widthRatio
           maxHeightRatio:(CGFloat)heightRatio {
    if (!image.CGImage || ![self ensureWindow]) return;
    if (_window.bounds.size.width < 1 || _window.bounds.size.height < 1) return;
    CGRect frame = [self fittedPinFrameForImage:image
                                  maxWidthRatio:widthRatio
                                 maxHeightRatio:heightRatio];
    if (historyKind.length)
        [self addHistoryImage:image rect:frame kind:historyKind];
    STSnapPinView *pin = [self makePinWithImage:image frame:frame];
    pin.badgeText = badgeText;
    pin.alpha = 0;
    pin.transform = CGAffineTransformMakeScale(0.82, 0.82);
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.55 delay:0
         usingSpringWithDamping:0.72 initialSpringVelocity:0.6
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                         pin.alpha = 1;
                         pin.transform = CGAffineTransformIdentity;
                     } completion:^(BOOL finished) {
                         [weakSelf refreshWindowVisibility];
                     }];
}

- (void)pinLongImage:(UIImage *)image {
    // 长图整图预览：高上限放宽到 72% 让窄长条更宽些，捏合可再放大看细节。
    [self addFittedPinImage:image badgeText:@"长" historyKind:@"longpin"
              maxWidthRatio:0.62 maxHeightRatio:0.72];
}

- (void)pinImage:(UIImage *)image fromRect:(CGRect)rect recordHistory:(BOOL)record {
    if (!image.CGImage) return;
    if (record) [self addHistoryImage:image rect:rect kind:@"pin"];
    [self addPinImage:image frame:rect animated:YES];
}

- (void)removePin:(STSnapPinView *)pin velocity:(CGPoint)velocity {
    if (!pin || ![_pins containsObject:pin]) return;
    [_pins removeObject:pin];
    CGPoint target = pin.center;
    if (hypot(velocity.x, velocity.y) > 10) {
        target.x += velocity.x * 0.28;
        target.y += velocity.y * 0.28;
    } else {
        // 中心已出屏但速度小：沿出屏方向推出
        CGSize b = _window.bounds.size;
        if (target.x < 0) target.x = -pin.bounds.size.width;
        else if (target.x > b.width) target.x = b.width + pin.bounds.size.width;
        if (target.y < 0) target.y = -pin.bounds.size.height;
        else if (target.y > b.height) target.y = b.height + pin.bounds.size.height;
    }
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
                         pin.center = target;
                         pin.alpha = 0;
                     } completion:^(BOOL finished) {
                         [pin removeFromSuperview];
                         [self refreshWindowVisibility];
                     }];
    [self refreshWindowVisibility];
}

- (void)closePin:(STSnapPinView *)pin {
    if (!pin || ![_pins containsObject:pin]) return;
    [_pins removeObject:pin];
    [UIView animateWithDuration:0.22 animations:^{
        pin.alpha = 0;
        pin.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL finished) {
        [pin removeFromSuperview];
        [self refreshWindowVisibility];
    }];
    [self refreshWindowVisibility];
}

- (void)closeAllPins {
    NSArray<STSnapPinView *> *all = [_pins copy];
    [_pins removeAllObjects];
    for (STSnapPinView *pin in all) {
        [UIView animateWithDuration:0.22 animations:^{
            pin.alpha = 0;
        } completion:^(BOOL finished) {
            [pin removeFromSuperview];
            [self refreshWindowVisibility];
        }];
    }
    [self refreshWindowVisibility];
}

- (void)handlePinAction:(NSInteger)action pin:(STSnapPinView *)pin {
    UIImage *image = pin.image;
    switch (action) {
        case STActionCopy:
            UIPasteboard.generalPasteboard.image = image;
            [self addHistoryImage:image rect:pin.frame kind:@"copy"];
            [self showToast:@"已复制"];
            break;
        case STActionSave:
            [self addHistoryImage:image rect:pin.frame kind:@"save"];
            [self saveImage:image];
            break;
        case STActionShare:
            [self shareImage:image sourceRect:pin.frame];
            break;
        case STActionEdit:
            STShowEditorInWindowCaptured(image);
            break;
        case STActionFrame:
            [self addHistoryImage:image rect:pin.frame kind:@"save"];
            [self applyFrameAndSave:image region:YES]; // 贴图按区域套壳
            break;
        case STActionOCR:
            [self runOCR:image];
            break;
        case STActionScan:
            [self runScan:image];
            break;
        case STActionToggleShadow:
            pin.shadowOn = !pin.shadowOn;
            break;
        case STActionClosePin:
            [self closePin:pin];
            break;
        case STActionCloseAllPins:
            [self closeAllPins];
            break;
        case STActionSaveAndClosePin:
            [self addHistoryImage:image rect:pin.frame kind:@"save"];
            [self saveImage:image];
            [self closePin:pin];
            break;
        default:
            break;
    }
}

// ---------- 复制/保存/分享/套壳/toast ----------

- (void)saveImage:(UIImage *)image {
    __weak typeof(self) weakSelf = self;
    STSaveImageToAlbum(image, @"tk", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showToast:success ? @"已保存到相册" : @"保存失败，请重试"];
        });
    });
}

- (BOOL)presentViewController:(UIViewController *)vc {
    if (![self ensureWindow]) return NO;
    UIViewController *root = _window.rootViewController;
    if (!root || root.presentedViewController) return NO;
    _window.hidden = NO; // 退出框选后窗口可能已隐藏，隐藏窗口 present 不显示
    __weak typeof(self) weakSelf = self;
    [root presentViewController:vc animated:YES completion:^{
        [weakSelf refreshWindowVisibility];
    }];
    return YES;
}

- (void)shareImage:(UIImage *)image sourceRect:(CGRect)rect {
    if (!image) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc]
        initWithActivityItems:@[image] applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = [self rootView];
        vc.popoverPresentationController.sourceRect =
            CGRectIsEmpty(rect) ? CGRectMake(CGRectGetMidX(_window.bounds),
                                             _window.bounds.size.height - 80, 1, 1)
                                : rect;
    }
    __weak typeof(self) weakSelf = self;
    vc.completionWithItemsHandler =
        ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
            [weakSelf refreshWindowVisibility];
        };
    if (![self presentViewController:vc]) [self showToast:@"无法打开分享"];
}

// 选区套壳：取选区裁图 -> 套壳渲染 -> 按设置去向相册/粘贴板/询问
// （不再悬浮贴图，历史仍记录）；渲染失败只 toast 报错。
// 退出框选在动作分发处已完成；渲染放后台队列不卡界面，素材不可用
// toast 报错（与 URL 套壳一致，不静默换内置），成品黑图不保存。
- (void)deliverFramedImage:(UIImage *)out {
    NSInteger dest = STFrameResultDestinationValue();
    __weak typeof(self) weakSelf = self;
    void (^toAlbum)(void) = ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        [strong addHistoryImage:out
                           rect:CGRectMake(0, 0, out.size.width, out.size.height)
                           kind:@"save"];
        STSaveImageToAlbum(out, @"tk", ^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf showToast:success ? @"已套壳保存到相册"
                                            : @"保存失败，请重试"];
            });
        });
    };
    void (^toPasteboard)(void) = ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        UIPasteboard.generalPasteboard.image = out;
        [strong addHistoryImage:out
                           rect:CGRectMake(0, 0, out.size.width, out.size.height)
                           kind:@"copy"];
        [strong showToast:@"已套壳复制到粘贴板"];
    };
    if (dest == STFrameResultPasteboard) { toPasteboard(); return; }
    if (dest == STFrameResultAsk) {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"套壳完成" message:@"成品去向"
            preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"保存到相册"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) { toAlbum(); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制到粘贴板"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) { toPasteboard(); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        if (sheet.popoverPresentationController) {
            sheet.popoverPresentationController.sourceView = [self rootView];
            sheet.popoverPresentationController.sourceRect =
                CGRectMake(CGRectGetMidX(_window.bounds),
                           _window.bounds.size.height - 80, 1, 1);
        }
        if ([self presentViewController:sheet]) return;
        // 弹窗打不开时回退相册，不丢成品
    }
    toAlbum();
}

- (void)applyFrameAndSave:(UIImage *)image region:(BOOL)region {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            // 全屏/选区/贴图套壳共用同一 cfg 素材：仅从未选过素材
            // (ENOENT) 才默认内置；custom 打开/合成失败绝不静默换内置，
            // 更不能覆盖用户已选素材（旧逻辑会把 active.stf 抹成内置，
            // 全屏图大更易合成失败，于是只有全屏看起来没用 cfg）。
            NSError *frameError = nil;
            STActiveFrame *frame = [STActiveFrame openWithError:&frameError];
            if (!frame && frameError.code == ENOENT) {
                STSetSelectedFrame(ST_BUILTIN_ID, NULL);
                frame = [STActiveFrame openWithError:&frameError];
            }
            UIImage *out = frame ? [frame applyOnce:image region:region] : nil;
            if (!out)
                NSLog(@"[ScreenshotTools] frame apply failed kind=%ld id=%@ err=%ld img=%.0fx%.0f",
                      (long)frame.kind, frame.identifier, (long)frameError.code,
                      image.size.width, image.size.height);
            if (!out || STImageIsMostlyBlack(out)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf showToast:@"套壳失败：素材不可用"];
                });
                return;
            }
            // 套壳结果去向（设置「套壳结果」）：相册/粘贴板/询问，
            // 不再悬浮贴图；历史仍记录。
            dispatch_async(dispatch_get_main_queue(), ^{
                STSnapManager *strong = weakSelf;
                if (!strong) return;
                [strong deliverFramedImage:out];
            });
        }
    });
}

// 窗口内小胶囊 toast（不依赖旧 overlay 窗口）
- (void)showToast:(NSString *)text {
    if (!text.length || ![self ensureWindow]) return;
    [_toastLabel removeFromSuperview];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.78];
    label.layer.cornerRadius = 18;
    label.layer.cornerCurve = kCACornerCurveContinuous;
    label.clipsToBounds = YES;
    label.numberOfLines = 2;
    label.userInteractionEnabled = NO;
    CGSize max = CGSizeMake(_window.bounds.size.width - 64, 72);
    CGSize fit = [label sizeThatFits:max];
    CGFloat w = MIN(max.width + 32, fit.width + 32);
    CGFloat h = MAX(36, fit.height + 16);
    label.frame = CGRectMake((_window.bounds.size.width - w) / 2,
                             _window.bounds.size.height - h - 96, w, h);
    label.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                             UIViewAutoresizingFlexibleRightMargin |
                             UIViewAutoresizingFlexibleTopMargin;
    label.alpha = 0;
    [[self rootView] addSubview:label];
    _toastLabel = label;
    [self refreshWindowVisibility];
    [UIView animateWithDuration:0.2 animations:^{ label.alpha = 1; }];
    NSUInteger token = ++_toastToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.7 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong || strong->_toastToken != token) return;
        [UIView animateWithDuration:0.25 animations:^{
            label.alpha = 0;
        } completion:^(BOOL finished) {
            [label removeFromSuperview];
            if (strong->_toastLabel == label) strong->_toastLabel = nil;
            [strong refreshWindowVisibility];
        }];
    });
}

// ---------- 历史 ----------

- (NSString *)historyDirectory {
    // 历史目录迁到必可写的素材根下：旧目录在 <jb前缀>/Library/Application
    // Support/ScreenshotTools/snap-history，打包后常为 root 0755，
    // SpringBoard(mobile) 建不了目录写不了文件且失败全静默 -> 历史永远空。
    NSString *dir = [STAssetRootFolder()
        stringByAppendingPathComponent:@"历史记录"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *error = nil;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                        attributes:nil error:&error])
        NSLog(@"[ScreenshotTools] history dir create failed %@: %@",
              dir, error.localizedDescription);
    // 一次性迁移旧目录已有记录（若旧目录恰好可写存过图）。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *oldBase = STSharedSupportFolder();
        if (!oldBase.length) return;
        NSString *oldDir = [oldBase stringByAppendingPathComponent:@"snap-history"];
        NSString *oldIndex = [oldDir stringByAppendingPathComponent:@"index.plist"];
        NSString *newIndex = [dir stringByAppendingPathComponent:@"index.plist"];
        if (![fm fileExistsAtPath:oldIndex] || [fm fileExistsAtPath:newIndex])
            return;
        for (NSString *name in [fm contentsOfDirectoryAtPath:oldDir error:nil])
            [fm copyItemAtPath:[oldDir stringByAppendingPathComponent:name]
                        toPath:[dir stringByAppendingPathComponent:name]
                         error:nil];
    });
    return dir;
}

- (NSArray<NSDictionary *> *)loadHistoryEntries {
    NSString *dir = [self historyDirectory];
    if (!dir) return @[];
    NSString *index = [dir stringByAppendingPathComponent:@"index.plist"];
    NSArray *raw = [NSArray arrayWithContentsOfFile:index];
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (id item in raw) {
        if (![item isKindOfClass:NSDictionary.class] ||
            ![item[@"file"] isKindOfClass:NSString.class]) continue;
        NSString *file = item[@"file"];
        if (![file isEqualToString:file.lastPathComponent]) continue;
        // 过滤图片文件已丢失的条目，避免面板空白格。
        if (![[NSFileManager defaultManager]
                fileExistsAtPath:[dir stringByAppendingPathComponent:file]])
            continue;
        [entries addObject:item];
    }
    return entries;
}

- (void)addHistoryImage:(UIImage *)image rect:(CGRect)rect kind:(NSString *)kind {
    if (!image.CGImage) return;
    if (!kind.length) kind = @"pin";
    NSString *rectString = NSStringFromCGRect(rect);
    NSString *centerString = NSStringFromCGPoint(
        CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect)));
    // 内容指纹（缩略图指纹 + 像素尺寸）作去重键。
    NSData *print = STSourceFingerprint(image);
    NSString *hash = print.length
        ? [NSString stringWithFormat:@"%@-%zux%zu",
              [print base64EncodedStringWithOptions:0],
              (size_t)CGImageGetWidth(image.CGImage),
              (size_t)CGImageGetHeight(image.CGImage)]
        : nil;
    dispatch_async(_historyQueue, ^{
        NSString *dir = [self historyDirectory];
        if (!dir) return;
        NSMutableArray<NSDictionary *> *entries =
            [[self loadHistoryEntries] mutableCopy];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        // 去重：同图在 10 分钟内重复操作（贴图后又复制/保存等）不新增条目，
        // 只更新来源类型与时间并移到最新。
        if (hash.length) {
            for (NSInteger i = (NSInteger)entries.count - 1; i >= 0; i--) {
                NSDictionary *entry = entries[(NSUInteger)i];
                if (![entry[@"hash"] isEqualToString:hash]) continue;
                NSTimeInterval t = [entry[@"time"] doubleValue];
                if (now - t > 600) break;
                // 去重命中但图片文件已丢失：落到正常写图路径重写，
                // 否则条目永久指向不存在的文件、面板空白。
                NSString *oldFile = entry[@"file"];
                if (![oldFile isKindOfClass:NSString.class] ||
                    ![[NSFileManager defaultManager] fileExistsAtPath:
                        [dir stringByAppendingPathComponent:oldFile]]) {
                    [entries removeObjectAtIndex:(NSUInteger)i];
                    break;
                }
                NSMutableDictionary *updated = [entry mutableCopy];
                updated[@"kind"] = kind;
                updated[@"time"] = @(now);
                if (rectString.length) updated[@"rect"] = rectString;
                if (centerString.length) updated[@"center"] = centerString;
                [entries removeObjectAtIndex:(NSUInteger)i];
                [entries addObject:updated];
                if (![entries writeToFile:
                        [dir stringByAppendingPathComponent:@"index.plist"]
                               atomically:YES])
                    NSLog(@"[ScreenshotTools] history index write failed");
                return;
            }
        }
        NSData *png = UIImagePNGRepresentation(image); // 编码放后台，不卡主线程
        if (!png.length) return;
        NSString *name = [NSString stringWithFormat:@"snap-%lld-%u.png",
            (long long)(now * 1000),
            (unsigned)arc4random_uniform(100000)];
        NSError *writeError = nil;
        if (![png writeToFile:[dir stringByAppendingPathComponent:name]
                      options:NSDataWritingAtomic error:&writeError]) {
            NSLog(@"[ScreenshotTools] history png write failed: %@",
                  writeError.localizedDescription);
            return;
        }
        NSMutableDictionary *entry = [@{
            @"file": name,
            @"time": @(now),
            @"rect": rectString ?: @"",
            @"center": centerString ?: @"",
            @"kind": kind,
        } mutableCopy];
        if (hash.length) entry[@"hash"] = hash;
        [entries addObject:entry];
        while (entries.count > STHistoryLimit) {
            NSString *old = entries.firstObject[@"file"];
            if ([old isKindOfClass:NSString.class])
                [[NSFileManager defaultManager]
                    removeItemAtPath:[dir stringByAppendingPathComponent:old] error:nil];
            [entries removeObjectAtIndex:0];
        }
        if (![entries writeToFile:
                [dir stringByAppendingPathComponent:@"index.plist"]
                       atomically:YES])
            NSLog(@"[ScreenshotTools] history index write failed");
    });
}

- (UIImage *)historyImageForEntry:(NSDictionary *)entry {
    NSString *dir = [self historyDirectory];
    NSString *file = entry[@"file"];
    if (!dir || ![file isKindOfClass:NSString.class]) return nil;
    // 只接受纯文件名，防路径穿越
    if (![file isEqualToString:file.lastPathComponent]) return nil;
    UIImage *img = [UIImage imageWithContentsOfFile:
        [dir stringByAppendingPathComponent:file]];
    if (img.CGImage) // PNG 无 scale 信息，按屏幕 scale 还原点尺寸
        img = [UIImage imageWithCGImage:img.CGImage
                                  scale:UIScreen.mainScreen.scale
                            orientation:UIImageOrientationUp];
    return img;
}

- (CGRect)historyRectForEntry:(NSDictionary *)entry image:(UIImage *)image {
    NSString *s = entry[@"rect"];
    if ([s isKindOfClass:NSString.class] && s.length) {
        CGRect r = CGRectFromString(s);
        if (r.size.width >= 1 && r.size.height >= 1) return r;
    }
    CGSize size = image.size;
    return CGRectMake((_window.bounds.size.width - size.width) / 2,
                      (_window.bounds.size.height - size.height) / 2,
                      size.width, size.height);
}

- (void)openLastSnap {
    if (![self ensureWindow]) return;
    dispatch_sync(_historyQueue, ^{}); // 排空异步写入，刚记录的也能打开
    NSDictionary *last = [self loadHistoryEntries].lastObject;
    UIImage *image = last ? [self historyImageForEntry:last] : nil;
    if (!image) {
        [self showToast:@"没有历史记录"];
        return;
    }
    [self addPinImage:image frame:[self historyRectForEntry:last image:image]
             animated:YES];
}

- (void)deleteHistoryEntry:(NSDictionary *)entry {
    NSString *file = entry[@"file"];
    dispatch_async(_historyQueue, ^{
        NSString *dir = [self historyDirectory];
        if (!dir) return;
        NSMutableArray<NSDictionary *> *entries =
            [[self loadHistoryEntries] mutableCopy];
        [entries removeObject:entry];
        if ([file isKindOfClass:NSString.class] &&
            [file isEqualToString:file.lastPathComponent])
            [[NSFileManager defaultManager]
                removeItemAtPath:[dir stringByAppendingPathComponent:file] error:nil];
        [entries writeToFile:[dir stringByAppendingPathComponent:@"index.plist"]
                  atomically:YES];
    });
}

// ---------- 面板（历史 / OCR） ----------

// 全屏压暗 + 居中毛玻璃卡片；返回卡片，内容由调用方填充。
- (UIView *)presentPanelWithTitle:(NSString *)title cardHeight:(CGFloat)cardHeight {
    [self dismissPanel];
    if (![self ensureWindow]) return nil;
    CGRect bounds = _window.bounds;
    UIView *dim = [[UIView alloc] initWithFrame:bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    dim.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(panelDimTapped:)];
    tap.delegate = (id<UIGestureRecognizerDelegate>)self;
    [dim addGestureRecognizer:tap];

    CGFloat cardW = MIN(bounds.size.width - 32, 430);
    CGFloat cardH = MIN(cardHeight, bounds.size.height - 80);
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    card.frame = CGRectMake((bounds.size.width - cardW) / 2,
                            (bounds.size.height - cardH) / 2, cardW, cardH);
    card.layer.cornerRadius = 22;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                            UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin |
                            UIViewAutoresizingFlexibleBottomMargin;
    card.tag = 9001;
    [dim addSubview:card];

    UILabel *titleLabel = [[UILabel alloc]
        initWithFrame:CGRectMake(20, 14, cardW - 80, 26)];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.whiteColor;
    [card.contentView addSubview:titleLabel];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(cardW - 48, 10, 36, 36);
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1 alpha:0.7];
    [close addTarget:self action:@selector(dismissPanel)
    forControlEvents:UIControlEventTouchUpInside];
    [card.contentView addSubview:close];

    _panelView = dim;
    [[self rootView] addSubview:dim];
    [self refreshWindowVisibility];
    dim.alpha = 0;
    card.transform = CGAffineTransformMakeScale(0.96, 0.96);
    [UIView animateWithDuration:0.25 animations:^{
        dim.alpha = 1;
        card.transform = CGAffineTransformIdentity;
    }];
    return card.contentView;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
       shouldReceiveTouch:(UITouch *)touch {
    // 点卡片外压暗区关闭，点卡片/历史查看页内不关闭
    if (_historyViewer && [touch.view isDescendantOfView:_historyViewer])
        return NO;
    UIView *card = [_panelView viewWithTag:9001];
    return ![touch.view isDescendantOfView:card];
}

- (void)panelDimTapped:(UITapGestureRecognizer *)g {
    [self dismissPanel];
}

- (void)dismissPanel {
    if (!_panelView) return;
    UIView *panel = _panelView;
    _panelView = nil;
    _historyGrid = nil;
    _historyShown = nil;
    _historyViewer = nil;
    _viewerEntry = nil;
    _viewerImage = nil;
    [UIView animateWithDuration:0.2 animations:^{
        panel.alpha = 0;
    } completion:^(BOOL finished) {
        [panel removeFromSuperview];
        [self refreshWindowVisibility];
    }];
    [self refreshWindowVisibility];
}

- (void)showHistory {
    if (![self ensureWindow]) return;
    if (_cropView) [self exitCropAnimated:NO];
    dispatch_sync(_historyQueue, ^{}); // 排空异步写入，刚贴/复制/保存的立刻可见
    NSArray<NSDictionary *> *entries = [self loadHistoryEntries];
    UIView *card = [self presentPanelWithTitle:@"历史记录"
                                    cardHeight:_window.bounds.size.height * 0.72];
    if (!card) return;
    _historyShown = [[entries reverseObjectEnumerator] allObjects]; // 最新在前
    CGRect cardBounds = card.superview.bounds;
    if (_historyShown.count == 0) {
        UILabel *empty = [[UILabel alloc]
            initWithFrame:CGRectMake(20, 60, cardBounds.size.width - 40, 40)];
        empty.text = @"暂无历史记录\n贴图 / 复制 / 保存后会自动记录在这里";
        empty.numberOfLines = 0;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.font = [UIFont systemFontOfSize:15];
        empty.textColor = [UIColor colorWithWhite:1 alpha:0.65];
        [card addSubview:empty];
        return;
    }
    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    CGFloat itemW = (cardBounds.size.width - 16 * 2 - 6 * 2) / 3.0;
    layout.itemSize = CGSizeMake(itemW, itemW); // 干净方形网格（系统相册感），点图查看
    layout.minimumInteritemSpacing = 6;
    layout.minimumLineSpacing = 6;
    layout.sectionInset = UIEdgeInsetsMake(6, 16, 16, 16);
    UICollectionView *grid = [[UICollectionView alloc]
        initWithFrame:CGRectMake(0, 52, cardBounds.size.width,
                                 cardBounds.size.height - 52)
        collectionViewLayout:layout];
    grid.backgroundColor = UIColor.clearColor;
    grid.dataSource = self;
    grid.delegate = self;
    grid.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [grid registerClass:UICollectionViewCell.class
        forCellWithReuseIdentifier:@"snap"];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(historyLongPress:)];
    [grid addGestureRecognizer:lp];
    [card addSubview:grid];
    _historyGrid = grid;
}

- (NSInteger)collectionView:(UICollectionView *)cv
     numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_historyShown.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell =
        [cv dequeueReusableCellWithReuseIdentifier:@"snap" forIndexPath:indexPath];
    UIImageView *iv = [cell.contentView viewWithTag:1];
    if (!iv) {
        iv = [[UIImageView alloc] initWithFrame:cell.contentView.bounds];
        iv.tag = 1;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.layer.cornerRadius = 6;
        iv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        iv.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView addSubview:iv];
    }
    iv.frame = cell.contentView.bounds;
    iv.image = nil;
    if (indexPath.item >= 0 && (NSUInteger)indexPath.item < _historyShown.count) {
        NSDictionary *entry = _historyShown[(NSUInteger)indexPath.item];
        iv.image = [self historyImageForEntry:entry];
    }
    return cell;
}

// 历史查看页：点图查看（系统相册感）——深色底、图片居中可缩放、
// 顶部关闭、底部系统样式按键（复制/保存/贴图/删除）。不再点图即贴。
- (void)showHistoryViewerForEntry:(NSDictionary *)entry image:(UIImage *)image {
    if (!_panelView || !image) return;
    [_historyViewer removeFromSuperview];
    _viewerEntry = entry;
    _viewerImage = image;
    CGRect bounds = _panelView.bounds;
    UIView *viewer = [[UIView alloc] initWithFrame:bounds];
    viewer.backgroundColor = UIColor.blackColor;
    viewer.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:bounds];
    scroll.minimumZoomScale = 1.0;
    scroll.maximumZoomScale = 4.0;
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.showsVerticalScrollIndicator = NO;
    scroll.delegate = (id<UIScrollViewDelegate>)self;
    scroll.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.tag = 9201;
    UIImageView *iv = [[UIImageView alloc] initWithImage:image];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.tag = 9202;
    CGFloat scale = MIN(bounds.size.width / MAX(image.size.width, 1),
                        bounds.size.height / MAX(image.size.height, 1));
    scale = MIN(scale, 1.0);
    iv.frame = CGRectMake(0, 0, image.size.width * scale,
                          image.size.height * scale);
    iv.center = CGPointMake(bounds.size.width / 2, bounds.size.height / 2);
    [scroll addSubview:iv];
    scroll.contentSize = bounds.size;
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(historyViewerDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [scroll addGestureRecognizer:doubleTap];
    [viewer addSubview:scroll];

    // 顶部：关闭（回历史网格）
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(16, 54, 36, 36);
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1 alpha:0.85];
    close.accessibilityLabel = @"关闭";
    [close addTarget:self action:@selector(historyViewerClose)
        forControlEvents:UIControlEventTouchUpInside];
    [viewer addSubview:close];

    // 底部：系统材质工具条，复制/保存/贴图/删除
    CGFloat barH = 76;
    UIVisualEffectView *bar = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    bar.frame = CGRectMake(0, bounds.size.height - barH,
                           bounds.size.width, barH);
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleTopMargin;
    [viewer addSubview:bar];
    NSArray<NSArray<NSString *> *> *items = @[
        @[@"doc.on.doc", @"复制"],
        @[@"square.and.arrow.down", @"保存"],
        @[@"pin", @"贴图"],
        @[@"trash", @"删除"],
    ];
    CGFloat itemW = bounds.size.width / items.count;
    for (NSUInteger i = 0; i < items.count; i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(itemW * i, 6, itemW, barH - 18);
        btn.tag = (NSInteger)i;
        BOOL destructive = i == items.count - 1;
        btn.tintColor = destructive ? UIColor.systemRedColor
                                    : UIColor.whiteColor;
        UIImageView *icon = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:items[i][0]]];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.tintColor = btn.tintColor;
        icon.frame = CGRectMake((itemW - 24) / 2, 4, 24, 24);
        icon.userInteractionEnabled = NO;
        [btn addSubview:icon];
        UILabel *label = [[UILabel alloc]
            initWithFrame:CGRectMake(0, 32, itemW, 18)];
        label.text = items[i][1];
        label.font = [UIFont systemFontOfSize:12];
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = btn.tintColor;
        label.userInteractionEnabled = NO;
        [btn addSubview:label];
        btn.accessibilityLabel = items[i][1];
        [btn addTarget:self action:@selector(historyViewerAction:)
            forControlEvents:UIControlEventTouchUpInside];
        [bar.contentView addSubview:btn];
    }
    _historyViewer = viewer;
    [_panelView addSubview:viewer];
    viewer.alpha = 0;
    [UIView animateWithDuration:0.2 animations:^{ viewer.alpha = 1; }];
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return [scrollView viewWithTag:9202];
}
- (void)historyViewerDoubleTap:(UITapGestureRecognizer *)g {
    UIScrollView *scroll = (UIScrollView *)g.view;
    if (![scroll isKindOfClass:UIScrollView.class]) return;
    [scroll setZoomScale:scroll.zoomScale > 1.01 ? 1.0 : 2.5 animated:YES];
}
- (void)historyViewerClose {
    UIView *viewer = _historyViewer;
    _historyViewer = nil;
    _viewerEntry = nil;
    _viewerImage = nil;
    [UIView animateWithDuration:0.2 animations:^{ viewer.alpha = 0; }
        completion:^(BOOL finished) { [viewer removeFromSuperview]; }];
}
- (void)historyViewerAction:(UIButton *)sender {
    UIImage *image = _viewerImage;
    NSDictionary *entry = _viewerEntry;
    if (!image) { [self showToast:@"图片已不存在"]; return; }
    switch (sender.tag) {
        case 0:
            UIPasteboard.generalPasteboard.image = image;
            [self showToast:@"已复制"];
            break;
        case 1:
            [self saveImage:image];
            break;
        case 2: {
            CGRect rect = [self historyRectForEntry:entry image:image];
            [self dismissPanel];
            [self addPinImage:image frame:rect animated:YES];
            break;
        }
        case 3: {
            UIAlertController *sheet = [UIAlertController
                alertControllerWithTitle:nil message:nil
                preferredStyle:UIAlertControllerStyleActionSheet];
            __weak typeof(self) weakSelf = self;
            [sheet addAction:[UIAlertAction actionWithTitle:@"删除"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *a) {
                    STSnapManager *strong = weakSelf;
                    if (!strong) return;
                    [strong deleteHistoryEntry:entry];
                    NSMutableArray *shown =
                        [strong->_historyShown mutableCopy];
                    [shown removeObject:entry];
                    strong->_historyShown = shown;
                    [strong historyViewerClose];
                    [strong->_historyGrid reloadData];
                    [strong showToast:@"已删除"];
                    if (strong->_historyShown.count == 0)
                        [strong showHistory];
                }]];
            [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            if (sheet.popoverPresentationController) {
                sheet.popoverPresentationController.sourceView = sender;
                sheet.popoverPresentationController.sourceRect = sender.bounds;
            }
            if (![self presentViewController:sheet])
                [self showToast:@"无法打开菜单"];
            break;
        }
        default: break;
    }
}

- (void)collectionView:(UICollectionView *)cv
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item < 0 || (NSUInteger)indexPath.item >= _historyShown.count) return;
    NSDictionary *entry = _historyShown[(NSUInteger)indexPath.item];
    UIImage *image = [self historyImageForEntry:entry];
    if (!image) {
        [self showToast:@"图片已不存在"];
        return;
    }
    [self showHistoryViewerForEntry:entry image:image]; // 点图查看，不贴图
}

- (void)historyLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || !_historyGrid) return;
    NSIndexPath *path = [_historyGrid indexPathForItemAtPoint:
        [g locationInView:_historyGrid]];
    if (!path || path.item < 0 ||
        (NSUInteger)path.item >= _historyShown.count) return;
    NSDictionary *entry = _historyShown[(NSUInteger)path.item];
    UIImage *image = [self historyImageForEntry:entry];
    if (!image) { [self showToast:@"图片已不存在"]; return; }
    // 长按只删除（点图查看，复制/保存/贴图在查看页底部）。
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:nil message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            [strong deleteHistoryEntry:entry];
            NSMutableArray *shown = [strong->_historyShown mutableCopy];
            NSUInteger idx = [shown indexOfObject:entry];
            if (idx != NSNotFound) {
                [shown removeObjectAtIndex:idx];
                strong->_historyShown = shown;
                [strong->_historyGrid deleteItemsAtIndexPaths:
                    @[[NSIndexPath indexPathForItem:(NSInteger)idx inSection:0]]];
            }
            [strong showToast:@"已删除"];
            if (strong->_historyShown.count == 0) [strong showHistory];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        UICollectionViewCell *cell = [_historyGrid cellForItemAtIndexPath:path];
        sheet.popoverPresentationController.sourceView = cell ?: _historyGrid;
        sheet.popoverPresentationController.sourceRect =
            cell ? cell.bounds : CGRectMake(0, 0, 1, 1);
    }
    if (![self presentViewController:sheet]) [self showToast:@"无法打开菜单"];
}

// ---------- OCR（服务见设置「OCR 服务」）/ 扫码（系统 Vision） ----------

// 扫码单路：归一化后跑系统 Vision 条码请求，返回全部 payload。
static NSArray<NSString *> *STScanOnce(UIImage *image, CGFloat scaleFactor,
                                       BOOL invert) {
    if (!image.CGImage) return @[];
    CGFloat w = image.size.width * image.scale * scaleFactor;
    CGFloat h = image.size.height * image.scale * scaleFactor;
    if (w < 1 || h < 1) return @[];
    if (MAX(w, h) > 2048) { CGFloat f = 2048 / MAX(w, h); w *= f; h *= f; }
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(floor(w), floor(h)) format:fmt];
    UIImage *normalized = [renderer imageWithActions:^
        (UIGraphicsImageRendererContext *ctx) {
        CGRect full = CGRectMake(0, 0, floor(w), floor(h));
        [[UIColor whiteColor] setFill];
        CGContextFillRect(ctx.CGContext, full);
        [image drawInRect:full];
        if (invert) {
            CGContextSetBlendMode(ctx.CGContext, kCGBlendModeDifference);
            [[UIColor whiteColor] setFill];
            CGContextFillRect(ctx.CGContext, full);
        }
    }];
    if (!normalized.CGImage) return @[];
    VNDetectBarcodesRequest *request = [[VNDetectBarcodesRequest alloc] init];
    // symbologies 默认即全部系统码制（QR/Aztec/PDF417/DataMatrix/一维码）。
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:normalized.CGImage
            orientation:kCGImagePropertyOrientationUp options:@{}];
    if ([request respondsToSelector:@selector(setPreferBackgroundProcessing:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setPreferBackgroundProcessing:), YES);
    if ([request respondsToSelector:@selector(setUsesCPUOnly:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(request,
            @selector(setUsesCPUOnly:), YES);
    // 同 OCR：请求/处理器永不释放，避 ANE 模型 dealloc 信号量崩溃。
    static NSMutableArray *scanPool;
    static dispatch_once_t scanOnce;
    dispatch_once(&scanOnce, ^{ scanPool = [NSMutableArray array]; });
    @synchronized (scanPool) {
        [scanPool addObject:request];
        [scanPool addObject:handler];
    }
    NSError *error = nil;
    BOOL performed = NO;
    @try {
        performed = [handler performRequests:@[request] error:&error];
    } @catch (NSException *exception) {
        performed = NO;
    }
    (void)handler; (void)request;
    if (!performed) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (VNBarcodeObservation *obs in request.results ?: @[]) {
        NSString *payload = obs.payloadStringValue;
        if (!payload.length && [obs respondsToSelector:@selector(payloadData)]) {
            NSData *raw = [obs valueForKey:@"payloadData"];
            if (raw.length) payload = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
        }
        if (payload.length && ![out containsObject:payload])
            [out addObject:payload];
    }
    return out;
}
static NSArray<NSString *> *STScanPayloads(UIImage *image) {
    // 单次识别防 ANE 模型反复建毁崩溃（同 OCR）；小图放大一次到位。
    CGFloat pixelLong = MAX(image.size.width * image.scale,
                            image.size.height * image.scale);
    CGFloat factor = pixelLong < 1024
        ? MIN(2.0, 1024.0 / MAX(pixelLong, 1)) : 1.0;
    return STScanOnce(image, factor, NO);
}



- (void)runOCR:(UIImage *)image {
    if (!image.CGImage) { [self showToast:@"图片无效，无法 OCR"]; return; }
    STDiagLog(@"runOCR tap");
    [self showToast:@"识别中…"];
    __weak typeof(self) weakSelf = self;
    STOCRRecognize(image, ^(NSString *text, NSString *message) {
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        if (text.length) [strong showOCRResult:text];
        if (message.length) [strong showToast:message];
    });
}

// 动作条翻译键：选区 OCR 后直接翻译并展示原文/译文；翻译服务关闭时
// toast 提示开启并仍展示 OCR 原文（面板内翻译按钮随服务状态出现）。
- (void)runTranslate:(UIImage *)image {
    if (!image.CGImage) { [self showToast:@"图片无效，无法翻译"]; return; }
    STDiagLog(@"runTranslate tap");
    [self showToast:@"识别中…"];
    __weak typeof(self) weakSelf = self;
    STOCRRecognize(image, ^(NSString *text, NSString *message) {
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        if (!text.length) {
            if (message.length) [strong showToast:message];
            return;
        }
        if (STTranslateServiceValue() == STTranslateServiceOff) {
            [strong showOCRResult:text];
            [strong showToast:@"翻译服务未开启，请在设置→翻译服务开启"];
            return;
        }
        [strong showToast:@"翻译中…"];
        STTranslateText(text, ^(NSString *result, NSString *errorMessage) {
            STSnapManager *strong2 = weakSelf;
            if (!strong2) return;
            [strong2 showOCRResult:text];
            if (result.length && errorMessage.length)
                [strong2 showToast:errorMessage]; // 系统翻译回退提示
            if (!result.length) {
                [strong2 showToast:errorMessage.length ? errorMessage : @"翻译失败"];
                return;
            }
            // 复用 OCR 面板：填入原文/译文，翻译按钮切为复制译文。
            UIView *card = strong2->_panelView.subviews.lastObject;
            UITextView *tv = (UITextView *)[card viewWithTag:9101];
            if ([tv isKindOfClass:UITextView.class]) {
                tv.text = [NSString stringWithFormat:@"【原文】\n%@\n\n【译文】\n%@",
                           text, result];
                [tv scrollRangeToVisible:NSMakeRange(tv.text.length, 0)];
            }
            UIButton *translate = (UIButton *)[card viewWithTag:9102];
            if ([translate isKindOfClass:UIButton.class]) {
                objc_setAssociatedObject(translate, &STOCRTranslatedKey, result,
                                         OBJC_ASSOCIATION_COPY_NONATOMIC);
                [translate setTitle:@"复制译文" forState:UIControlStateNormal];
            }
        });
    });
}

- (void)showOCRResult:(NSString *)text {
    UIView *card = [self presentPanelWithTitle:@"识别文字"
                                    cardHeight:_window.bounds.size.height * 0.55];
    if (!card) return;
    CGRect cardBounds = card.superview.bounds;
    UITextView *tv = [[UITextView alloc]
        initWithFrame:CGRectMake(16, 52, cardBounds.size.width - 32,
                                 cardBounds.size.height - 52 - 64)];
    tv.tag = 9101;
    tv.text = text;
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [UIFont systemFontOfSize:16];
    tv.textColor = UIColor.whiteColor;
    tv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    tv.layer.cornerRadius = 12;
    tv.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [card addSubview:tv];

    BOOL translateOn = STTranslateServiceValue() != STTranslateServiceOff;
    CGFloat buttonW = translateOn ? (cardBounds.size.width - 32 - 10) / 2.0
                                  : cardBounds.size.width - 32;
    UIButton *copy = [UIButton buttonWithType:UIButtonTypeSystem];
    copy.frame = CGRectMake(16, cardBounds.size.height - 56, buttonW, 44);
    [copy setTitle:translateOn ? @"复制原文" : @"复制全部"
          forState:UIControlStateNormal];
    copy.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [copy setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    copy.backgroundColor = [UIColor colorWithWhite:1 alpha:0.16];
    copy.layer.cornerRadius = 12;
    copy.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleTopMargin;
    objc_setAssociatedObject(copy, &STOCRTextKey, text, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [copy addTarget:self action:@selector(ocrCopyTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:copy];

    if (translateOn) {
        UIButton *translate = [UIButton buttonWithType:UIButtonTypeSystem];
        translate.tag = 9102;
        translate.frame = CGRectMake(16 + buttonW + 10,
                                     cardBounds.size.height - 56, buttonW, 44);
        [translate setTitle:@"翻译" forState:UIControlStateNormal];
        translate.titleLabel.font =
            [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        [translate setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        translate.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.75];
        translate.layer.cornerRadius = 12;
        translate.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                     UIViewAutoresizingFlexibleLeftMargin |
                                     UIViewAutoresizingFlexibleTopMargin;
        objc_setAssociatedObject(translate, &STOCRTextKey, text,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        [translate addTarget:self action:@selector(ocrTranslateTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:translate];
    }
}

- (void)ocrCopyTapped:(UIButton *)sender {
    NSString *text = objc_getAssociatedObject(sender, &STOCRTextKey);
    if (text.length) UIPasteboard.generalPasteboard.string = text;
    [self dismissPanel];
    [self showToast:@"已复制"];
}

- (void)ocrTranslateTapped:(UIButton *)sender {
    // 翻译完成后该按钮变为「复制译文」。
    NSString *translated = objc_getAssociatedObject(sender, &STOCRTranslatedKey);
    if (translated.length) {
        UIPasteboard.generalPasteboard.string = translated;
        [self dismissPanel];
        [self showToast:@"已复制译文"];
        return;
    }
    NSString *text = objc_getAssociatedObject(sender, &STOCRTextKey);
    if (!text.length || !sender.enabled) return;
    sender.enabled = NO;
    [sender setTitle:@"翻译中…" forState:UIControlStateNormal];
    [sender setTitle:@"翻译中…" forState:UIControlStateDisabled];
    __weak typeof(self) weakSelf = self;
    __weak UIButton *weakButton = sender;
    STTranslateText(text, ^(NSString *result, NSString *errorMessage) {
        STSnapManager *strong = weakSelf;
        UIButton *button = weakButton;
        if (!strong || !button) return;
        button.enabled = YES;
        if (result.length && errorMessage.length)
            [strong showToast:errorMessage];
        if (!result.length) {
            [button setTitle:@"翻译" forState:UIControlStateNormal];
            [strong showToast:errorMessage.length ? errorMessage : @"翻译失败"];
            return;
        }
        objc_setAssociatedObject(button, &STOCRTranslatedKey, result,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        [button setTitle:@"复制译文" forState:UIControlStateNormal];
        UITextView *tv = (UITextView *)[button.superview viewWithTag:9101];
        if ([tv isKindOfClass:UITextView.class]) {
            tv.text = [NSString stringWithFormat:@"【原文】\n%@\n\n【译文】\n%@",
                       text, result];
            [tv scrollRangeToVisible:NSMakeRange(tv.text.length, 0)];
        }
    });
}

- (void)runScan:(UIImage *)image {
    if (!image.CGImage) return;
    // 系统 Vision VNDetectBarcodesRequest 识别二维码/条码（非第三方）。
    // 多路兜底：原图 -> 2x 放大 -> 反转（深底码），方向摆正、透明垫白。
    UIImage *img = image;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *payloads = STScanPayloads(img);
        dispatch_async(dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            if (!payloads.count) {
                [strong showToast:@"未识别到条码/二维码，请框住完整的码再试"];
                return;
            }
            NSString *payload = [payloads componentsJoinedByString:@"\n"];
            UIPasteboard.generalPasteboard.string = payload;
            NSString *first = payloads.firstObject;
            BOOL isURL = payloads.count == 1 &&
                ([first hasPrefix:@"http://"] || [first hasPrefix:@"https://"]);
            if (!isURL) {
                NSString *shown = payload.length > 40
                    ? [[payload substringToIndex:40] stringByAppendingString:@"…"]
                    : payload;
                [strong showToast:[NSString stringWithFormat:@"已复制：%@", shown]];
                return;
            }
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"识别到链接"
                                 message:first
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"打开"
                style:UIAlertActionStyleDefault
              handler:^(UIAlertAction *a) {
                  NSURL *url = [NSURL URLWithString:first];
                  if (url) [UIApplication.sharedApplication openURL:url
                                                           options:@{}
                                                 completionHandler:nil];
                  [strong refreshWindowVisibility];
              }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"仅复制"
                style:UIAlertActionStyleCancel
              handler:^(UIAlertAction *a) {
                  [strong showToast:@"已复制链接"];
              }]];
            if (![strong presentViewController:alert])
                [strong showToast:@"已复制链接"];
        });
    });
}

// ---------- Darwin 通知入口（CC 模块等价物） ----------

- (void)registerDarwinNotifications {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // tweak 同时注入 ScreenshotServicesService；只在 SpringBoard 注册/建窗口
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"])
            return;
        CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
        NSArray<NSString *> *names = @[
            @"com.netskao.screenshottools.snap.normal",
            @"com.netskao.screenshottools.snap.instant",
            @"com.netskao.screenshottools.snap.freeze",
            @"com.netskao.screenshottools.snap.closeall",
            @"com.netskao.screenshottools.snap.openlast",
            @"com.netskao.screenshottools.snap.history",
        ];
        for (NSString *name in names) {
            CFNotificationCenterAddObserver(
                darwin, NULL, STSnapDarwinCallback,
                (__bridge CFStringRef)name, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }
        // 锁屏自动退出框选：Darwin 锁屏状态通知 + 受保护数据不可用
        // 双路监听（任一命中即清会话，解锁不残留冻结画面/选区）。
        for (NSString *name in @[@"com.apple.springboard.lockstate",
                                 @"com.apple.springboard.lockcomplete"]) {
            CFNotificationCenterAddObserver(
                darwin, NULL, STSnapDarwinCallback,
                (__bridge CFStringRef)name, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }
        [[NSNotificationCenter defaultCenter] addObserverForName:
            UIApplicationProtectedDataWillBecomeUnavailable
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) {
                [[STSnapManager shared] handleLockScreen];
            }];
    });
}

- (void)handleLockScreen {
    // 锁屏：退出框选会话、清冻结画面/选区/卡片底部条与面板；
    // 贴图保留（解锁后仍在），选区绝不残留。
    if (_cropView) [self cancelCropNotifying:YES];
    [self dismissPanel];
    _sessionImage = nil;
    [self refreshWindowVisibility];
}

- (void)handleDarwinEvent:(NSString *)event {
    if ([event hasPrefix:@"com.apple.springboard.lock"]) {
        [self handleLockScreen];
        return;
    }
    if ([event hasSuffix:@".snap.closeall"]) { [self closeAllPins]; return; }
    if ([event hasSuffix:@".snap.openlast"]) { [self openLastSnap]; return; }
    if ([event hasSuffix:@".snap.history"]) { [self showHistory]; return; }
    NSInteger mode = 0;
    if ([event hasSuffix:@".snap.normal"]) mode = STSnapStandard;
    else if ([event hasSuffix:@".snap.instant"]) mode = STSnapInstant;
    else if ([event hasSuffix:@".snap.freeze"]) mode = STSnapFreeze;
    if (mode == 0) return;
    // 抓屏前隐藏整窗，避免已有贴图进截图
    BOOL wasHidden = _window ? _window.hidden : YES;
    if (_window) _window.hidden = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        UIImage *shot = STCaptureScreenNow();
        if (shot.CGImage) {
            [strong beginWithImage:shot mode:mode onFinish:nil onCancel:nil];
        } else {
            if (!wasHidden) [strong refreshWindowVisibility];
            [strong showToast:@"无法获取当前画面"];
        }
    });
}

@end

// ------------------------------------------------ 公开 API

@interface STFreezeSelectController ()
@property(nonatomic, strong) UIImage *image;
@property(nonatomic) NSInteger mode;
@end

@implementation STFreezeSelectController

+ (void)load {
    // +load 时机只注册通知（内部校验 SpringBoard），不建窗口
    [[STSnapManager shared] registerDarwinNotifications];
}

- (instancetype)initWithImage:(UIImage *)image {
    if ((self = [super init])) {
        _image = image;
        _mode = STSnapFreeze;
    }
    return self;
}

- (void)present {
    [[STSnapManager shared] beginWithImage:self.image mode:self.mode
                                  onFinish:self.onFinish onCancel:self.onCancel];
}

- (void)dismiss {
    [[STSnapManager shared] cancelCropNotifying:NO];
}

+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode {
    [[STSnapManager shared] beginWithImage:image mode:mode
                                  onFinish:nil onCancel:nil];
}

+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin {
    [self beginWithImage:image mode:pin ? STSnapInstant : STSnapFreeze];
}

+ (BOOL)isCropActive {
    return [[STSnapManager shared] isCropActive];
}

+ (void)cancelCrop {
    [[STSnapManager shared] cancelCropNotifying:YES];
}

+ (void)showToast:(NSString *)text {
    [[STSnapManager shared] showToast:text];
}

+ (void)recordHistoryImage:(UIImage *)image kind:(NSString *)kind {
    if (!image.CGImage) return;
    CGRect rect = CGRectMake(0, 0, image.size.width, image.size.height);
    [[STSnapManager shared] addHistoryImage:image rect:rect kind:kind];
}

@end

@implementation STPinView

+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow {
    [[STSnapManager shared] pinImage:image fromRect:rectInWindow recordHistory:YES];
}

+ (void)pinLongImage:(UIImage *)image {
    [[STSnapManager shared] pinLongImage:image];
}

+ (void)closeAll {
    [[STSnapManager shared] closeAllPins];
}

+ (void)openLastSnap {
    [[STSnapManager shared] openLastSnap];
}

+ (void)showHistory {
    [[STSnapManager shared] showHistory];
}

@end
