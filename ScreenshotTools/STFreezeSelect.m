#import "STFreezeSelect.h"
#import "STShared.h"
#import "STEditor.h"
#import "STFrame.h"
#import "STSolarIcons.h"

// ------------------------------------------------ 冻结选区层
@interface STFreezeWindow : UIWindow
@property(nonatomic, weak) UIViewController *hostVC;
@end
@implementation STFreezeWindow
- (void)sendEvent:(UIEvent *)event {
    [super sendEvent:event];
}
@end

@interface STFreezeSelectView : UIView
@property(nonatomic, strong) UIImage *image;
@property(nonatomic, copy) void (^onFinish)(CGRect rect);
@property(nonatomic, copy) void (^onCancel)(void);
@end

@implementation STFreezeSelectView {
    CGRect _sel; BOOL _dragging; CGPoint _start; UIView *_selBorder; UIView *_topHint;
}
- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image {
    if ((self = [super initWithFrame:frame])) {
        _image = image; self.backgroundColor = UIColor.blackColor;
        UIImageView *bg = [[UIImageView alloc] initWithImage:image];
        bg.frame = self.bounds; bg.contentMode = UIViewContentModeScaleAspectFill; bg.userInteractionEnabled = NO;
        [self addSubview:bg];
        UIView *dim = [[UIView alloc] initWithFrame:self.bounds];
        dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35]; dim.userInteractionEnabled = NO; dim.tag = 1001;
        [self addSubview:dim];
        _selBorder = [[UIView alloc] initWithFrame:CGRectZero];
        _selBorder.backgroundColor = UIColor.clearColor;
        _selBorder.layer.borderColor = UIColor.systemBlueColor.CGColor;
        _selBorder.layer.borderWidth = 2.0; _selBorder.hidden = YES; _selBorder.userInteractionEnabled = NO;
        [self addSubview:_selBorder];
    }
    return self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragging = YES;
    CGPoint p = [touches.anyObject locationInView:self];
    _start = p;
    _sel = CGRectMake(p.x, p.y, 0, 0); _selBorder.hidden = NO;
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_dragging) return;
    CGPoint p = [touches.anyObject locationInView:self];
    _sel = CGRectStandardize(CGRectMake(_start.x, _start.y, p.x - _start.x, p.y - _start.y));
    _selBorder.frame = _sel;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragging = NO; _selBorder.hidden = YES;
    if (_sel.size.width < 12 || _sel.size.height < 12) { if (self.onCancel) self.onCancel(); return; }
    if (self.onFinish) self.onFinish(_sel);
}
@end

@interface STFreezeSelectController ()
@property(nonatomic, strong) UIImage *image;
@property(nonatomic, strong) STFreezeWindow *window;
@property(nonatomic) BOOL pinImmediately;
@property(nonatomic, strong) UIImage *pendingCrop;
@property(nonatomic) CGRect pendingRect;
@end
static STFreezeSelectController *gSTFreezeCurrent = nil;

@implementation STFreezeSelectController
- (instancetype)initWithImage:(UIImage *)image { if ((self = [super init])) _image = image; return self; }
- (void)present {
    UIWindowScene *scene = nil;
    for (UIScene *c in UIApplication.sharedApplication.connectedScenes) {
        if ([c isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)c).screen == UIScreen.mainScreen) { scene = (UIWindowScene *)c; break; }
    }
    if (!scene) return;
    STFreezeWindow *w = [[STFreezeWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 12000; w.backgroundColor = UIColor.blackColor;
    UIViewController *root = [UIViewController new]; root.view.backgroundColor = UIColor.blackColor;
    w.rootViewController = root;
    STFreezeSelectView *v = [[STFreezeSelectView alloc] initWithFrame:root.view.bounds image:self.image];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak typeof(self) weakSelf = self;
    v.onFinish = ^(CGRect rect) { [weakSelf finishWithRect:rect]; };
    v.onCancel = ^{ [weakSelf dismiss]; if (weakSelf.onCancel) weakSelf.onCancel(); };
    [root.view addSubview:v];
    self.window = w; w.hidden = NO;
}
+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin {
    if (!image.CGImage) return;
    STFreezeSelectController *c = [[STFreezeSelectController alloc] initWithImage:image];
    c.pinImmediately = pin;
    __weak typeof(c) weakC = c;
    c.onFinish = ^(UIImage *crop, CGRect rect) {
        STFreezeSelectController *strong = weakC; if (!strong) return;
        if (pin) { [strong dismiss]; [STPinView pinImage:crop fromRect:rect]; return; }
        strong.pendingCrop = crop; strong.pendingRect = rect;
        [strong showActionBarForCrop:crop];
    };
    c.onCancel = ^{ [weakC dismiss]; };
    // 必须强引用住控制器：begin 返回后若无人持有，控制器连同窗口立即释放，
    // 冻结层根本不会显示（标准/即时/冻结模式不生效的根源）。
    gSTFreezeCurrent = c;
    [c present];
}

- (void)showActionBarForCrop:(UIImage *)crop {
    UIViewController *root = self.window.rootViewController;
    UIView *bar = [[UIView alloc] initWithFrame:CGRectZero];
    bar.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.92];
    bar.layer.cornerRadius = 24; bar.layer.cornerCurve = kCACornerCurveContinuous;
    bar.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    [root.view addSubview:bar];
    NSArray<NSString *> *titles = @[@"贴图", @"套壳", @"编辑", @"复制", @"保存", @"分享", @"关闭"];
    NSArray<NSString *> *icons = @[@"pin", @"frame", @"edit", @"copy", @"save", @"share", @"close"];
    CGFloat bw = 46, gap = 2; CGFloat totalW = titles.count * bw + (titles.count - 1) * gap + 14;
    CGFloat barH = 62; CGRect b = root.view.bounds;
    bar.frame = CGRectMake((b.size.width - totalW) / 2.0, b.size.height - barH - 34, totalW, barH);
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = (NSInteger)i; btn.frame = CGRectMake(7 + i * (bw + gap), 4, bw, barH - 8);
        [btn setImage:STSolarIcon(icons[i]) forState:UIControlStateNormal];
        btn.imageView.contentMode = UIViewContentModeScaleAspectFit;
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(0, barH - 26, bw, 12)];
        lb.text = titles[i]; lb.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold]; lb.textColor = UIColor.whiteColor; lb.textAlignment = NSTextAlignmentCenter; lb.userInteractionEnabled = NO;
        btn.imageEdgeInsets = UIEdgeInsetsMake(-8, 0, 8, 0);
        [btn addSubview:lb];
        [btn addTarget:self action:@selector(actionTapped:) forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:btn];
    }
}

- (void)actionTapped:(UIButton *)sender {
    UIImage *crop = self.pendingCrop; if (!crop) return;
    switch (sender.tag) {
        case 0: [STPinView pinImage:crop fromRect:self.pendingRect]; break;
        case 1: {
            STActiveFrame *frame = [STActiveFrame openWithError:NULL];
            UIImage *out = frame ? [frame applyOnce:crop] : nil;
            if (out) { UIImageWriteToSavedPhotosAlbum(out, nil, NULL, NULL); }
            break;
        }
        case 2: [self dismiss]; STShowEditorInWindowCaptured(crop); return;
        case 3: UIPasteboard.generalPasteboard.image = crop; break;
        case 4: UIImageWriteToSavedPhotosAlbum(crop, nil, NULL, NULL); break;
        case 5: {
            UIViewController *root = self.window.rootViewController;
            UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[crop] applicationActivities:nil];
            if (vc.popoverPresentationController) { vc.popoverPresentationController.sourceView = sender; vc.popoverPresentationController.sourceRect = sender.bounds; }
            [root presentViewController:vc animated:YES completion:nil];
            return;
        }
        default: break;
    }
    [self dismiss];
}

- (void)finishWithRect:(CGRect)rect {
    STFreezeSelectView *v = (STFreezeSelectView *)self.window.rootViewController.view.subviews.firstObject;
    UIImage *image = v.image; CGSize sz = self.window.bounds.size;
    if (!image.CGImage) { [self dismiss]; return; }
    CGRect px = CGRectMake(rect.origin.x / sz.width * image.size.width, rect.origin.y / sz.height * image.size.height,
                           rect.size.width / sz.width * image.size.width, rect.size.height / sz.height * image.size.height);
    CGImageRef cropped = CGImageCreateWithImageInRect(image.CGImage, CGRectIntegral(px));
    UIImage *crop = cropped ? [UIImage imageWithCGImage:cropped scale:image.scale orientation:image.imageOrientation] : nil;
    if (cropped) CGImageRelease(cropped);
    // 不在这里 dismiss：标准/冻结模式还要在同一窗口弹操作条，
    // 先 dismiss 会让操作条加到 nil 窗口上。dismiss 由 onFinish 分支负责。
    if (crop && self.onFinish) self.onFinish(crop, rect);
    else [self dismiss];
}
- (void)dismiss { self.window.hidden = YES; self.window = nil; if (gSTFreezeCurrent == self) gSTFreezeCurrent = nil; }
@end

// ------------------------------------------------ 贴图窗口
@interface STPinWindow : UIWindow
@property(nonatomic, strong) UIImageView *imageView;
@property(nonatomic) CGFloat baseScale;
@end
@interface STPinWindow () <UIGestureRecognizerDelegate>
@end
@implementation STPinWindow
- (void)setImage:(UIImage *)image {
    self.imageView = [[UIImageView alloc] initWithImage:image];
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    self.imageView.userInteractionEnabled = YES;
    self.imageView.layer.cornerRadius = 10; self.imageView.clipsToBounds = YES;
    self.imageView.layer.shadowColor = UIColor.blackColor.CGColor; self.imageView.layer.shadowOpacity = 0.35;
    self.imageView.layer.shadowRadius = 12; self.imageView.layer.shadowOffset = CGSizeMake(0, 4);
    [self addSubview:self.imageView];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(handlePinch:)];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    [self.imageView addGestureRecognizer:pan]; [self.imageView addGestureRecognizer:pinch]; [self.imageView addGestureRecognizer:lp];
    self.windowLevel = UIWindowLevelAlert + 13000;
}
- (void)handlePan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self]; CGRect f = self.imageView.frame;
    f.origin.x += t.x; f.origin.y += t.y; self.imageView.frame = f; [g setTranslation:CGPointZero inView:self];
}
- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    CGRect f = self.imageView.frame; CGFloat s = g.scale; g.scale = 1.0;
    f.size.width = MAX(48, f.size.width * s); f.size.height = MAX(48, f.size.height * s);
    self.imageView.frame = f;
}
- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    UIImage *image = self.imageView.image;
    [a addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { UIPasteboard.generalPasteboard.image = image; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { UIImageWriteToSavedPhotosAlbum(image, nil, NULL, NULL); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"分享" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [self shareImage:image]; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { self.hidden = YES; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *top = self.rootViewController;
    if (a.popoverPresentationController) { a.popoverPresentationController.sourceView = self.imageView; a.popoverPresentationController.sourceRect = self.imageView.bounds; }
    [top presentViewController:a animated:YES completion:nil];
}
- (void)shareImage:(UIImage *)image {
    UIViewController *top = self.rootViewController;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[image] applicationActivities:nil];
    if (vc.popoverPresentationController) { vc.popoverPresentationController.sourceView = self.imageView; vc.popoverPresentationController.sourceRect = self.imageView.bounds; }
    [top presentViewController:vc animated:YES completion:nil];
}
@end

static NSMutableArray<STPinWindow *> *gPins;
@implementation STPinView
+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow {
    if (!image.CGImage) return;
    if (!gPins) gPins = [NSMutableArray array];
    UIWindowScene *scene = nil;
    for (UIScene *c in UIApplication.sharedApplication.connectedScenes) {
        if ([c isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)c).screen == UIScreen.mainScreen) { scene = (UIWindowScene *)c; break; }
    }
    if (!scene) return;
    STPinWindow *w = [[STPinWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds; w.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new]; root.view.backgroundColor = UIColor.clearColor; w.rootViewController = root;
    [w setImage:image];
    CGFloat maxW = w.bounds.size.width * 0.55;
    CGFloat scale = MIN(1.0, maxW / MAX(1, image.size.width));
    CGFloat iw = image.size.width * scale, ih = image.size.height * scale;
    CGFloat x = rectInWindow.origin.x, y = rectInWindow.origin.y;
    x = MAX(8, MIN(w.bounds.size.width - iw - 8, x));
    y = MAX(8, MIN(w.bounds.size.height - ih - 8, y));
    w.imageView.frame = CGRectMake(x, y, iw, ih);
    w.hidden = NO;
    [gPins addObject:w];
}
+ (void)closeAll { for (STPinWindow *w in gPins) w.hidden = YES; [gPins removeAllObjects]; }
@end
