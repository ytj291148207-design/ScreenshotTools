#import "STFreezeSelect.h"
#import "STShared.h"
#import "STEditor.h"
#import "STFrame.h"
#import "STSolarIcons.h"
#import <dlfcn.h>
#import <QuartzCore/QuartzCore.h>

// ------------------------------------------------ 框选层（Clippa 式状态机）
// 标准(1): 背景透明看实时画面，点操作时隐藏本层重新抓屏再裁剪。
// 即时(2): 冻结图上拖框，松手立即贴图。
// 冻结(3): 冻结图 + 扫描入场，选区可调可移，操作栏常驻。
typedef NS_ENUM(NSInteger, STSelectMode) { STSelectStandard = 1, STSelectInstant = 2, STSelectFreeze = 3 };
typedef NS_ENUM(NSUInteger, STDragEdge) {
    STDragNone = 0, STDragMove, STDragNew,
    STDragLeft = 1 << 2, STDragRight = 1 << 3, STDragTop = 1 << 4, STDragBottom = 1 << 5
};

@interface STFreezeWindow : UIWindow
@end
@implementation STFreezeWindow
@end

@interface STFreezeSelectView : UIView
@property(nonatomic, strong) UIImage *image;
@property(nonatomic) STSelectMode mode;
@property(nonatomic, readonly) CGRect selectionRect;
@property(nonatomic, copy) void (^onAction)(NSInteger index, CGRect rect);
@property(nonatomic, copy) void (^onInstant)(CGRect rect);
@property(nonatomic, copy) void (^onCancel)(void);
- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image mode:(STSelectMode)mode;
- (void)presentAnimated;
@end

@implementation STFreezeSelectView {
    CGRect _sel; CGRect _dragRect; CGPoint _dragStart; STDragEdge _edge;
    BOOL _hasSel; NSTimeInterval _lastTap; CGPoint _lastTapPoint;
    UIImageView *_bg; CAShapeLayer *_dim, *_border, *_corners, *_guides;
    UIView *_bar; UILabel *_sizeLabel; UILabel *_hint;
}
- (CGRect)selectionRect { return _hasSel ? _sel : CGRectZero; }
- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image mode:(STSelectMode)mode {
    if ((self = [super initWithFrame:frame])) {
        _image = image; _mode = mode;
        self.backgroundColor = UIColor.clearColor;
        self.multipleTouchEnabled = NO;
        _bg = [[UIImageView alloc] initWithImage:image];
        _bg.frame = self.bounds; _bg.contentMode = UIViewContentModeScaleAspectFill;
        _bg.userInteractionEnabled = NO; _bg.hidden = (mode == STSelectStandard);
        _bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_bg];
        _dim = [CAShapeLayer layer]; _dim.fillRule = kCAFillRuleEvenOdd;
        _dim.fillColor = [UIColor colorWithWhite:0 alpha:0.45].CGColor;
        [self.layer addSublayer:_dim];
        _guides = [CAShapeLayer layer];
        _guides.strokeColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor; _guides.lineWidth = 0.5;
        [self.layer addSublayer:_guides];
        _border = [CAShapeLayer layer]; _border.fillColor = UIColor.clearColor.CGColor;
        _border.strokeColor = UIColor.whiteColor.CGColor; _border.lineWidth = 1.5;
        [self.layer addSublayer:_border];
        _corners = [CAShapeLayer layer]; _corners.fillColor = UIColor.clearColor.CGColor;
        _corners.strokeColor = UIColor.whiteColor.CGColor; _corners.lineWidth = 3.5;
        _corners.lineCap = kCALineCapRound;
        [self.layer addSublayer:_corners];
        _sizeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
        _sizeLabel.textColor = UIColor.whiteColor; _sizeLabel.textAlignment = NSTextAlignmentCenter;
        _sizeLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        _sizeLabel.layer.cornerRadius = 8; _sizeLabel.clipsToBounds = YES; _sizeLabel.hidden = YES;
        [self addSubview:_sizeLabel];
        _hint = [[UILabel alloc] initWithFrame:CGRectMake(0, 54, frame.size.width, 20)];
        _hint.text = mode == STSelectFreeze ? @"已冻结 · 拖动框选，双击全屏" :
                     mode == STSelectInstant ? @"拖动框选，松手贴图" : @"拖动框选，双击全屏";
        _hint.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _hint.textColor = UIColor.whiteColor; _hint.textAlignment = NSTextAlignmentCenter;
        _hint.layer.shadowColor = UIColor.blackColor.CGColor; _hint.layer.shadowOpacity = 0.6;
        _hint.layer.shadowRadius = 4; _hint.layer.shadowOffset = CGSizeZero;
        _hint.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [self addSubview:_hint];
        UIButton *cancel = [UIButton buttonWithType:UIButtonTypeCustom];
        cancel.frame = CGRectMake(14, 44, 40, 40);
        cancel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
        cancel.layer.cornerRadius = 20;
        [cancel setTitle:@"✕" forState:UIControlStateNormal];
        [cancel setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        cancel.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        [cancel addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:cancel];
        [self buildBar];
        [self restoreSelection];
        [self updateLayers];
    }
    return self;
}
- (void)buildBar {
    if (_mode == STSelectInstant) return;
    _bar = [[UIView alloc] initWithFrame:CGRectZero];
    _bar.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.92];
    _bar.layer.cornerRadius = 24; _bar.layer.cornerCurve = kCACornerCurveContinuous;
    _bar.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    NSArray<NSString *> *titles = @[@"贴图", @"套壳", @"编辑", @"复制", @"保存", @"分享", @"关闭"];
    NSArray<NSString *> *icons = @[@"pin", @"frame", @"edit", @"copy", @"save", @"share", @"close"];
    CGFloat bw = 46, gap = 2, barH = 62;
    CGFloat totalW = titles.count * bw + (titles.count - 1) * gap + 14;
    _bar.frame = CGRectMake((self.bounds.size.width - totalW) / 2.0,
                            self.bounds.size.height - barH - 34, totalW, barH);
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = (NSInteger)i; btn.frame = CGRectMake(7 + i * (bw + gap), 4, bw, barH - 8);
        [btn setImage:STSolarIcon(icons[i]) forState:UIControlStateNormal];
        btn.imageView.contentMode = UIViewContentModeScaleAspectFit;
        btn.imageEdgeInsets = UIEdgeInsetsMake(-8, 0, 8, 0);
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(0, barH - 26, bw, 12)];
        lb.text = titles[i]; lb.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
        lb.textColor = UIColor.whiteColor; lb.textAlignment = NSTextAlignmentCenter;
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
        [btn addTarget:self action:@selector(actionTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_bar addSubview:btn];
    }
    [self addSubview:_bar];
}
- (void)restoreSelection {
    if (_mode == STSelectInstant) return;
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:@"STLastSelectionRect"];
    if (!s.length) return;
    CGRect r = CGRectFromString(s);
    CGRect b = self.bounds;
    if (r.size.width >= 24 && r.size.height >= 24 &&
        CGRectContainsRect(CGRectInset(b, -1, -1), r)) { _sel = r; _hasSel = YES; }
}
- (void)saveSelection {
    if (!_hasSel) return;
    [[NSUserDefaults standardUserDefaults] setObject:NSStringFromCGRect(_sel)
                                              forKey:@"STLastSelectionRect"];
}
- (void)presentAnimated {
    _dim.opacity = 0; _border.opacity = 0; _corners.opacity = 0; _guides.opacity = 0;
    _bar.alpha = 0; _hint.alpha = 0;
    [UIView animateWithDuration:0.25 animations:^{
        self->_bar.alpha = 1; self->_hint.alpha = 1;
    }];
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @0; fade.toValue = @1; fade.duration = 0.25;
    fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    for (CAShapeLayer *l in @[_dim, _border, _corners, _guides]) {
        l.opacity = 1; [l addAnimation:fade forKey:@"present"];
    }
    if (_mode == STSelectFreeze) { // 扫描线扫过，提示画面已定格
        CALayer *scan = [CALayer layer];
        scan.frame = CGRectMake(0, 0, self.bounds.size.width, 2);
        scan.backgroundColor = [UIColor colorWithWhite:1 alpha:0.7].CGColor;
        [self.layer addSublayer:scan];
        CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"position.y"];
        sweep.fromValue = @0; sweep.toValue = @(self.bounds.size.height);
        sweep.duration = 0.45; sweep.timingFunction =
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [scan addAnimation:sweep forKey:@"sweep"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [scan removeFromSuperlayer]; });
    }
}
- (void)layoutSubviews { [super layoutSubviews]; _bg.frame = self.bounds; [self updateLayers]; }
- (void)updateLayers {
    CGRect b = self.bounds;
    UIBezierPath *dimPath = [UIBezierPath bezierPathWithRect:b];
    if (_hasSel) [dimPath appendPath:[UIBezierPath bezierPathWithRect:_sel]];
    _dim.path = dimPath.CGPath;
    _border.hidden = _corners.hidden = _guides.hidden = !_hasSel;
    _sizeLabel.hidden = !_hasSel;
    if (!_hasSel) return;
    _border.path = [UIBezierPath bezierPathWithRect:_sel].CGPath;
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
    UIBezierPath *c = [UIBezierPath bezierPath];
    CGFloat L = 18, x0 = _sel.origin.x, y0 = _sel.origin.y;
    CGFloat x1 = CGRectGetMaxX(_sel), y1 = CGRectGetMaxY(_sel);
    [c moveToPoint:CGPointMake(x0, y0 + L)]; [c addLineToPoint:CGPointMake(x0, y0)];
    [c addLineToPoint:CGPointMake(x0 + L, y0)];
    [c moveToPoint:CGPointMake(x1 - L, y0)]; [c addLineToPoint:CGPointMake(x1, y0)];
    [c addLineToPoint:CGPointMake(x1, y0 + L)];
    [c moveToPoint:CGPointMake(x1, y1 - L)]; [c addLineToPoint:CGPointMake(x1, y1)];
    [c addLineToPoint:CGPointMake(x1 - L, y1)];
    [c moveToPoint:CGPointMake(x0 + L, y1)]; [c addLineToPoint:CGPointMake(x0, y1)];
    [c addLineToPoint:CGPointMake(x0, y1 - L)];
    _corners.path = c.CGPath;
    CGFloat scale = UIScreen.mainScreen.scale;
    _sizeLabel.text = [NSString stringWithFormat:@"%d × %d",
        (int)lround(_sel.size.width * scale), (int)lround(_sel.size.height * scale)];
    [_sizeLabel sizeToFit];
    CGSize ls = CGSizeMake(_sizeLabel.frame.size.width + 16, 20);
    CGFloat ly = _sel.origin.y - ls.height - 6;
    if (ly < 44) ly = _sel.origin.y + 6;
    _sizeLabel.frame = CGRectMake(MAX(4, MIN(b.size.width - ls.width - 4,
        CGRectGetMidX(_sel) - ls.width / 2)), ly, ls.width, ls.height);
}
- (CGPoint)boundedPoint:(CGPoint)p {
    return CGPointMake(MAX(0, MIN(self.bounds.size.width, p.x)),
                       MAX(0, MIN(self.bounds.size.height, p.y)));
}
- (STDragEdge)edgeAtPoint:(CGPoint)p {
    if (!_hasSel) return STDragNew;
    CGFloat t = 28;
    BOOL l = fabs(p.x - _sel.origin.x) <= t, r = fabs(p.x - CGRectGetMaxX(_sel)) <= t;
    BOOL tp = fabs(p.y - _sel.origin.y) <= t, bt = fabs(p.y - CGRectGetMaxY(_sel)) <= t;
    BOOL inX = p.x >= _sel.origin.x - t && p.x <= CGRectGetMaxX(_sel) + t;
    BOOL inY = p.y >= _sel.origin.y - t && p.y <= CGRectGetMaxY(_sel) + t;
    STDragEdge e = STDragNone;
    if (l && inY) e |= STDragLeft;
    if (r && inY) e |= STDragRight;
    if (tp && inX) e |= STDragTop;
    if (bt && inX) e |= STDragBottom;
    if (e) return e;
    if (CGRectContainsPoint(_sel, p)) return STDragMove;
    return STDragNew;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    NSTimeInterval now = CACurrentMediaTime();
    if (now - _lastTap < 0.35 && hypot(p.x - _lastTapPoint.x, p.y - _lastTapPoint.y) < 44) {
        _sel = self.bounds; _hasSel = YES; _edge = STDragNone;
        [self updateLayers]; [self saveSelection];
        if (_mode == STSelectInstant && self.onInstant) self.onInstant(_sel);
        _lastTap = 0; return;
    }
    _lastTap = now; _lastTapPoint = p;
    _dragStart = p; _dragRect = _sel; _edge = [self edgeAtPoint:p];
    if (_edge == STDragNew) { _sel = CGRectMake(p.x, p.y, 0, 0); _hasSel = YES; }
    [self updateLayers];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    CGFloat dx = p.x - _dragStart.x, dy = p.y - _dragStart.y;
    CGRect b = self.bounds;
    if (_edge == STDragNew) {
        _sel = CGRectStandardize(CGRectMake(_dragStart.x, _dragStart.y, dx, dy));
    } else if (_edge == STDragMove) {
        CGRect r = _dragRect;
        r.origin.x = MAX(0, MIN(b.size.width - r.size.width, r.origin.x + dx));
        r.origin.y = MAX(0, MIN(b.size.height - r.size.height, r.origin.y + dy));
        _sel = r;
    } else if (_edge != STDragNone) {
        CGRect r = _dragRect;
        CGFloat x0 = r.origin.x, y0 = r.origin.y;
        CGFloat x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r);
        if (_edge & STDragLeft) x0 = MIN(x1 - 24, MAX(0, x0 + dx));
        if (_edge & STDragRight) x1 = MAX(x0 + 24, MIN(b.size.width, x1 + dx));
        if (_edge & STDragTop) y0 = MIN(y1 - 24, MAX(0, y0 + dy));
        if (_edge & STDragBottom) y1 = MAX(y0 + 24, MIN(b.size.height, y1 + dy));
        _sel = CGRectMake(x0, y0, x1 - x0, y1 - y0);
    }
    [self updateLayers];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_edge == STDragNone) return;
    BOOL wasNew = (_edge == STDragNew);
    _edge = STDragNone;
    if (_sel.size.width < 12 || _sel.size.height < 12) {
        if (wasNew && _mode == STSelectInstant) { if (self.onCancel) self.onCancel(); return; }
        _hasSel = NO; [self updateLayers]; return;
    }
    [self saveSelection];
    if (_mode == STSelectInstant && self.onInstant) self.onInstant(_sel);
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _edge = STDragNone;
}
- (void)actionTapped:(UIButton *)sender {
    if (sender.tag != 6 && !_hasSel) { // 没选区先提示，不再点了没反应
        _hint.text = @"先拖动框选一个区域";
        return;
    }
    if (self.onAction) self.onAction(sender.tag, _sel);
}
- (void)cancelTapped { if (self.onCancel) self.onCancel(); }
@end

@interface STFreezeSelectController ()
@property(nonatomic, strong) UIImage *image;
@property(nonatomic, strong) STFreezeWindow *window;
@property(nonatomic) STSelectMode mode;
@end
static STFreezeSelectController *gSTFreezeCurrent = nil;

static UIImage *STCaptureScreenNow(void) {
    void *uikit = dlopen("/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_NOW);
    UIImage *(*fn)(void) = (UIImage *(*)(void))dlsym(RTLD_DEFAULT, "UICreateScreenUIImage");
    if (!fn && uikit) fn = (UIImage *(*)(void))dlsym(uikit, "UICreateScreenUIImage");
    return fn ? fn() : nil;
}

@implementation STFreezeSelectController
- (instancetype)initWithImage:(UIImage *)image {
    if ((self = [super init])) { _image = image; _mode = STSelectFreeze; }
    return self;
}
- (void)present {
    UIWindowScene *scene = nil;
    for (UIScene *c in UIApplication.sharedApplication.connectedScenes) {
        if ([c isKindOfClass:UIWindowScene.class] &&
            ((UIWindowScene *)c).screen == UIScreen.mainScreen) { scene = (UIWindowScene *)c; break; }
    }
    if (!scene) return;
    STFreezeWindow *w = [[STFreezeWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 12000;
    w.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    w.rootViewController = root;
    STFreezeSelectView *v = [[STFreezeSelectView alloc] initWithFrame:root.view.bounds
                                                                image:self.image mode:self.mode];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak typeof(self) weakSelf = self;
    v.onAction = ^(NSInteger idx, CGRect rect) { [weakSelf handleAction:idx rect:rect]; };
    v.onInstant = ^(CGRect rect) {
        UIImage *crop = [weakSelf cropRect:rect fromImage:weakSelf.image];
        [weakSelf dismiss];
        if (crop) [STPinView pinImage:crop fromRect:rect];
    };
    v.onCancel = ^{ [weakSelf dismiss]; if (weakSelf.onCancel) weakSelf.onCancel(); };
    [root.view addSubview:v];
    self.window = w; w.hidden = NO;
    [v presentAnimated];
}
+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode {
    if (!image.CGImage) return;
    if (gSTFreezeCurrent) [gSTFreezeCurrent dismiss]; // 防重复触发叠两层
    STFreezeSelectController *c = [[STFreezeSelectController alloc] initWithImage:image];
    c.mode = (mode >= 1 && mode <= 3) ? (STSelectMode)mode : STSelectFreeze;
    gSTFreezeCurrent = c; // 强引用住，否则窗口随控制器一起释放
    [c present];
}
+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin {
    [self beginWithImage:image mode:pin ? STSelectInstant : STSelectFreeze];
}
- (UIImage *)cropRect:(CGRect)rect fromImage:(UIImage *)image {
    if (!image.CGImage) return nil;
    CGSize sz = self.window.bounds.size;
    if (sz.width < 1 || sz.height < 1) return nil;
    CGRect px = CGRectMake(rect.origin.x / sz.width * image.size.width,
                           rect.origin.y / sz.height * image.size.height,
                           rect.size.width / sz.width * image.size.width,
                           rect.size.height / sz.height * image.size.height);
    CGImageRef cropped = CGImageCreateWithImageInRect(image.CGImage, CGRectIntegral(px));
    UIImage *crop = cropped ? [UIImage imageWithCGImage:cropped scale:image.scale
                                            orientation:image.imageOrientation] : nil;
    if (cropped) CGImageRelease(cropped);
    return crop;
}
- (void)handleAction:(NSInteger)tag rect:(CGRect)rect {
    if (tag == 6) { [self dismiss]; return; }
    __weak typeof(self) weakSelf = self;
    void (^use)(UIImage *) = ^(UIImage *crop) {
        STFreezeSelectController *strong = weakSelf;
        if (!strong || !crop) { [strong dismiss]; return; }
        switch (tag) {
            case 0: [STPinView pinImage:crop fromRect:rect]; [strong dismiss]; break;
            case 1: {
                STActiveFrame *frame = [STActiveFrame openWithError:NULL];
                UIImage *out = frame ? [frame applyOnce:crop] : nil;
                if (out) UIImageWriteToSavedPhotosAlbum(out, nil, NULL, NULL);
                [strong dismiss]; break;
            }
            case 2: [strong dismiss]; STShowEditorInWindowCaptured(crop); break;
            case 3: UIPasteboard.generalPasteboard.image = crop; [strong dismiss]; break;
            case 4: UIImageWriteToSavedPhotosAlbum(crop, nil, NULL, NULL); [strong dismiss]; break;
            case 5: {
                UIViewController *root = strong.window.rootViewController;
                UIActivityViewController *vc = [[UIActivityViewController alloc]
                    initWithActivityItems:@[crop] applicationActivities:nil];
                if (vc.popoverPresentationController) {
                    vc.popoverPresentationController.sourceView = root.view;
                    vc.popoverPresentationController.sourceRect =
                        CGRectMake(CGRectGetMidX(root.view.bounds), root.view.bounds.size.height - 80, 1, 1);
                }
                [root presentViewController:vc animated:YES completion:nil];
                break;
            }
            default: [strong dismiss]; break;
        }
    };
    if (self.mode == STSelectStandard) {
        // 标准模式看的是实时画面：隐藏本层后重新抓屏再裁，内容与所见一致。
        self.window.hidden = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STCaptureScreenNow() ?: weakSelf.image;
            if (tag == 5) weakSelf.window.hidden = NO;
            use([weakSelf cropRect:rect fromImage:shot]);
        });
    } else {
        use([self cropRect:rect fromImage:self.image]);
    }
}
- (void)dismiss {
    self.window.hidden = YES; self.window = nil;
    if (gSTFreezeCurrent == self) gSTFreezeCurrent = nil;
}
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
