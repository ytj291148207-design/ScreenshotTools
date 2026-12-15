#import "STEditor.h"
#import "STShared.h"
#import "STFrame.h"
#import <Photos/Photos.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static UIColor *STHexColor(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0 alpha:alpha];
}

static UIImage *STNormalizeImage(UIImage *image) {
    if (!image.CGImage) return nil;
    CGFloat w = CGImageGetWidth(image.CGImage), h = CGImageGetHeight(image.CGImage);
    if (w <= 0 || h <= 0) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor blackColor] setFill];
        CGContextFillRect(ctx.CGContext, CGRectMake(0, 0, w, h));
        [image drawInRect:CGRectMake(0, 0, w, h)];
    }];
}

@class STEditorViewController;
@interface STEditorViewController (CanvasSupport)
- (NSString *)currentTool;
- (void)canvasDrawPreviewInContext:(CGContextRef)ctx bounds:(CGRect)bounds tool:(NSString *)tool start:(CGPoint)start end:(CGPoint)end points:(NSArray<NSValue *> *)points;
- (void)canvasCommitTool:(NSString *)tool start:(CGPoint)start end:(CGPoint)end points:(NSArray<NSValue *> *)points;
@end

@interface STCanvasView : UIView
@property(nonatomic,weak) STEditorViewController *editor;
@property(nonatomic) CGPoint startPoint, currentPoint;
@property(nonatomic,strong) NSMutableArray<NSValue *> *points;
@property(nonatomic,copy) NSString *activeTool;
@end
@implementation STCanvasView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _points = [NSMutableArray array];
        self.backgroundColor = UIColor.clearColor;
        self.multipleTouchEnabled = NO;
    }
    return self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *touch = touches.anyObject;
    self.startPoint = self.currentPoint = [touch locationInView:self];
    [self.points removeAllObjects];
    [self.points addObject:[NSValue valueWithCGPoint:self.startPoint]];
    self.activeTool = [self.editor currentTool];
    [self setNeedsDisplay];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.currentPoint = [touches.anyObject locationInView:self];
    if ([self.activeTool isEqualToString:@"doodle"]) [self.points addObject:[NSValue valueWithCGPoint:self.currentPoint]];
    [self setNeedsDisplay];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.currentPoint = [touches.anyObject locationInView:self];
    if ([self.activeTool isEqualToString:@"doodle"]) [self.points addObject:[NSValue valueWithCGPoint:self.currentPoint]];
    NSString *tool = self.activeTool;
    CGPoint st = self.startPoint, en = self.currentPoint;
    NSArray<NSValue *> *pts = [self.points copy];
    [self.points removeAllObjects];
    [self setNeedsDisplay];
    [self.editor canvasCommitTool:tool start:st end:en points:pts];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self.points removeAllObjects];
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    [self.editor canvasDrawPreviewInContext:ctx bounds:self.bounds tool:self.activeTool ?: [self.editor currentTool]
                                      start:self.startPoint end:self.currentPoint points:self.points];
}
@end

@interface STEditorViewController () <UIColorPickerViewControllerDelegate>
@property(nonatomic,strong) UIImage *baseImage;
@property(nonatomic,strong) NSMutableArray<UIImage *> *undoStack;
@property(nonatomic,copy) void (^completion)(void);
@property(nonatomic,strong) UIVisualEffectView *blurView;
@property(nonatomic,strong) UIButton *cancelButton, *saveButton, *frameButton;
@property(nonatomic,strong) UIImageView *imageView;
@property(nonatomic,strong) STCanvasView *canvas;
@property(nonatomic,strong) UIView *railView, *optionBar;
@property(nonatomic,strong) NSMutableDictionary<NSString *, UIButton *> *toolButtons;
@property(nonatomic,strong) NSArray<NSArray<NSString *> *> *tools;
@property(nonatomic,copy) NSString *currentTool;
@property(nonatomic,strong) UIColor *strokeColor, *textColor;
@property(nonatomic,assign) CGFloat strokeWidth, cornerRadius, highlightStrength, fontSize, mosaicStrength, zoomScale, lensRadius;
@property(nonatomic,assign) BOOL textMask, lensStroke, framed;
@property(nonatomic,assign) CGRect cropViewRect;
@property(nonatomic,assign) BOOL hasCrop;
@property(nonatomic,assign) BOOL pickingTextColor;
@property(nonatomic,assign) CGFloat builtOptionWidth;
@end

@implementation STEditorViewController
- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _baseImage = STNormalizeImage(image);
        _undoStack = [NSMutableArray array];
        _completion = [completion copy];
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        self.modalInPresentation = YES;
        _strokeColor = STHexColor(0xFF3B30, 1);
        _textColor = STHexColor(0xFF3B30, 1);
        _strokeWidth = 4; _cornerRadius = 16; _highlightStrength = 0.45f;
        _fontSize = 20; _mosaicStrength = 18; _zoomScale = 2.0f; _lensRadius = 44;
        _lensStroke = YES;
        _toolButtons = [NSMutableDictionary dictionary];
        _tools = @[
            @[@"doodle", @"涂鸦", @"pencil.tip"],
            @[@"highlight", @"高亮", @"rectangle.dashed"],
            @[@"text", @"文字", @"textformat.alt"],
            @[@"arrow", @"箭头", @"arrow.up.right"],
            @[@"rect", @"方框", @"rectangle"],
            @[@"mosaic", @"打码", @"square.grid.3x3"],
            @[@"magnifier", @"放大镜", @"magnifyingglass"],
            @[@"crop", @"裁剪", @"crop"],
            @[@"undo", @"撤销", @"arrow.uturn.backward"],
            @[@"copy", @"复制", @"doc.on.doc"]
        ];
        _currentTool = @"doodle";
    }
    return self;
}
- (UIButton *)pillButton:(NSString *)title primary:(BOOL)primary {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.title = title;
    style.contentInsets = NSDirectionalEdgeInsetsMake(6, 13, 6, 13);
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.baseForegroundColor = primary ? UIColor.whiteColor : UIColor.labelColor;
    style.baseBackgroundColor = primary ? UIColor.systemBlueColor : [UIColor colorWithWhite:1 alpha:0.82];
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
        return d;
    };
    return [UIButton buttonWithConfiguration:style primaryAction:nil];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.clipsToBounds = YES;
    UIBlurEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];
    self.blurView = [[UIVisualEffectView alloc] initWithEffect:effect];
    self.blurView.frame = self.view.bounds;
    self.blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.blurView];
    UIView *tint = [[UIView alloc] initWithFrame:self.view.bounds];
    tint.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
    tint.userInteractionEnabled = NO;
    tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:tint];

    self.imageView = [[UIImageView alloc] initWithImage:self.baseImage];
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    self.imageView.backgroundColor = UIColor.clearColor;
    [self.view addSubview:self.imageView];
    self.canvas = [[STCanvasView alloc] initWithFrame:CGRectZero];
    self.canvas.editor = self;
    [self.view addSubview:self.canvas];

    self.railView = [[UIView alloc] initWithFrame:CGRectZero];
    self.railView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.74];
    self.railView.layer.cornerRadius = 18;
    self.railView.clipsToBounds = YES;
    [self.view addSubview:self.railView];
    for (NSArray<NSString *> *tool in self.tools) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.accessibilityIdentifier = tool[0];
        [button addTarget:self action:@selector(toolTapped:) forControlEvents:UIControlEventTouchUpInside];
        self.toolButtons[tool[0]] = button;
        [self.railView addSubview:button];
    }
    self.optionBar = [[UIView alloc] initWithFrame:CGRectZero];
    self.optionBar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.78];
    self.optionBar.layer.cornerRadius = 15;
    self.optionBar.clipsToBounds = YES;
    [self.view addSubview:self.optionBar];

    self.cancelButton = [self pillButton:@"取消" primary:NO];
    [self.cancelButton addTarget:self action:@selector(cancelPressed) forControlEvents:UIControlEventTouchUpInside];
    self.saveButton = [self pillButton:@"保存" primary:YES];
    [self.saveButton addTarget:self action:@selector(savePressed) forControlEvents:UIControlEventTouchUpInside];
    self.frameButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.frameButton addTarget:self action:@selector(framePressed) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.cancelButton];
    [self.view addSubview:self.saveButton];
    [self.view addSubview:self.frameButton];
    [self refreshToolButtons];
    [self refreshFrameButton];
    [self rebuildOptionBar];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat safeTop = self.view.safeAreaInsets.top, safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat topY = safeTop + 6;
    self.cancelButton.frame = CGRectMake(10, topY, 62, 34);
    self.saveButton.frame = CGRectMake(bounds.size.width - 10 - 62, topY, 62, 34);
    CGFloat railW = 48;
    CGFloat railTop = topY + 34 + 10;
    CGFloat cornerSize = 46;
    CGFloat cornerBottom = bounds.size.height - safeBottom - 10;
    self.frameButton.frame = CGRectMake(bounds.size.width - 6 - cornerSize, cornerBottom - cornerSize, cornerSize, cornerSize);
    CGFloat railBottom = cornerBottom - cornerSize - 6;
    self.railView.frame = CGRectMake(bounds.size.width - railW - 5, railTop, railW, MAX(60, railBottom - railTop));
    CGFloat itemH = MIN(43, self.railView.bounds.size.height / MAX((NSInteger)self.tools.count, 1));
    [self.tools enumerateObjectsUsingBlock:^(NSArray<NSString *> *tool, NSUInteger idx, BOOL *stop) {
        UIButton *button = self.toolButtons[tool[0]];
        button.frame = CGRectMake(1, idx * itemH, railW - 2, itemH);
    }];
    CGFloat optionH = 44;
    self.optionBar.frame = CGRectMake(7, bounds.size.height - safeBottom - 10 - optionH, bounds.size.width - 7 - 62, optionH);
    if (fabs(self.optionBar.frame.size.width - self.builtOptionWidth) > 0.5) {
        self.builtOptionWidth = self.optionBar.frame.size.width;
        [self rebuildOptionBar];
    }
    CGFloat imageTop = topY + 34 + 10;
    CGFloat imageBottom = bounds.size.height - safeBottom - 10 - optionH - 8;
    CGFloat availW = bounds.size.width - railW - 10;
    CGFloat availH = imageBottom - imageTop;
    CGSize img = self.baseImage.size;
    if (img.width > 0 && img.height > 0 && availW > 0 && availH > 0) {
        CGFloat scale = MIN(availW / img.width, availH / img.height);
        CGFloat dw = img.width * scale, dh = img.height * scale;
        CGRect frame = CGRectMake(0, imageTop + (availH - dh) / 2.0, dw, dh);
        self.imageView.frame = frame;
        self.canvas.frame = frame;
        self.imageView.image = self.baseImage;
    }
}
- (void)refreshToolButtons {
    for (NSArray<NSString *> *tool in self.tools) {
        NSString *toolId = tool[0];
        UIButton *button = self.toolButtons[toolId];
        BOOL actionTool = [toolId isEqualToString:@"undo"] || [toolId isEqualToString:@"copy"];
        BOOL selected = !actionTool && [self.currentTool isEqualToString:toolId];
        UIButtonConfiguration *style = [UIButtonConfiguration plainButtonConfiguration];
        style.image = [UIImage systemImageNamed:tool[2]];
        style.title = tool[1];
        style.imagePlacement = NSDirectionalRectEdgeTop;
        style.imagePadding = 0;
        style.contentInsets = NSDirectionalEdgeInsetsMake(3, 0, 2, 0);
        style.baseForegroundColor = selected ? UIColor.whiteColor : UIColor.labelColor;
        style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
            NSMutableDictionary *d = [attrs mutableCopy];
            d[NSFontAttributeName] = [UIFont systemFontOfSize:8 weight:UIFontWeightMedium];
            return d;
        };
        button.configuration = style;
        button.backgroundColor = selected ? UIColor.systemBlueColor : UIColor.clearColor;
        button.layer.cornerRadius = 12;
        button.clipsToBounds = YES;
    }
}
- (void)refreshFrameButton {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.image = [UIImage systemImageNamed:self.framed ? @"checkmark" : @"iphone"];
    style.title = self.framed ? @"已套壳" : @"套壳";
    style.imagePlacement = NSDirectionalRectEdgeTop;
    style.imagePadding = 0;
    style.contentInsets = NSDirectionalEdgeInsetsMake(4, 2, 4, 2);
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.baseForegroundColor = UIColor.whiteColor;
    style.baseBackgroundColor = self.framed ? UIColor.systemGreenColor : UIColor.systemBlueColor;
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:8 weight:UIFontWeightBold];
        return d;
    };
    self.frameButton.configuration = style;
}
- (void)finishEditor {
    void (^done)(void) = ^{
        if (self.completion) {
            void (^callback)(void) = self.completion;
            self.completion = nil;
            callback();
        }
    };
    if (self.presentingViewController) [self dismissViewControllerAnimated:YES completion:done];
    else done();
}
- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}


static CGRect STNormalizedRect(CGPoint a, CGPoint b) {
    return CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(a.x - b.x), fabs(a.y - b.y));
}

- (UILabel *)optLabel:(NSString *)text {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
    label.textColor = UIColor.labelColor;
    [label setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return label;
}
- (UISlider *)optSliderMin:(float)min max:(float)max value:(float)value action:(SEL)action {
    UISlider *slider = [UISlider new];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    slider.minimumTrackTintColor = UIColor.systemBlueColor;
    [[slider.widthAnchor constraintEqualToConstant:56] setActive:YES];
    [slider addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    return slider;
}
- (UIButton *)textOptionButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}
- (void)addColorDotsToStack:(UIStackView *)stack {
    NSArray<NSNumber *> *colors = @[@0xFF3B30, @0xFFD60A, @0x30D158, @0x0A84FF, @0x1C1C1E, @0xFFFFFF];
    UIColor *selected = [self.currentTool isEqualToString:@"text"] ? self.textColor : self.strokeColor;
    for (NSNumber *hex in colors) {
        UIColor *color = STHexColor(hex.unsignedIntValue, 1);
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.backgroundColor = color;
        dot.layer.cornerRadius = 9;
        dot.layer.borderWidth = 1.5;
        BOOL isSel = CGColorEqualToColor(color.CGColor, selected.CGColor);
        dot.layer.borderColor = (isSel ? UIColor.systemBlueColor : [UIColor colorWithWhite:0.5 alpha:0.45]).CGColor;
        [[dot.widthAnchor constraintEqualToConstant:18] setActive:YES];
        [[dot.heightAnchor constraintEqualToConstant:18] setActive:YES];
        [dot addTarget:self action:@selector(colorDotTapped:) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:dot];
    }
    UIButton *custom = [UIButton buttonWithType:UIButtonTypeSystem];
    [custom setTitle:@"＋" forState:UIControlStateNormal];
    custom.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [[custom.widthAnchor constraintEqualToConstant:24] setActive:YES];
    [custom addTarget:self action:@selector(customColorTapped:) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:custom];
}
- (void)colorDotTapped:(UIButton *)sender {
    if ([self.currentTool isEqualToString:@"text"]) self.textColor = sender.backgroundColor;
    else self.strokeColor = sender.backgroundColor;
    [self rebuildOptionBar];
}
- (void)customColorTapped:(UIButton *)sender {
    self.pickingTextColor = [self.currentTool isEqualToString:@"text"];
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.selectedColor = self.pickingTextColor ? self.textColor : self.strokeColor;
    picker.supportsAlpha = NO;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)controller {
    if (self.pickingTextColor) self.textColor = controller.selectedColor;
    else self.strokeColor = controller.selectedColor;
}
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)controller {
    if (self.pickingTextColor) self.textColor = controller.selectedColor;
    else self.strokeColor = controller.selectedColor;
    [self rebuildOptionBar];
}
- (void)strokeWidthChanged:(UISlider *)slider { self.strokeWidth = slider.value; }
- (void)radiusChanged:(UISlider *)slider { self.cornerRadius = slider.value; }
- (void)strengthChanged:(UISlider *)slider { self.highlightStrength = slider.value; }
- (void)fontSizeChanged:(UISlider *)slider { self.fontSize = slider.value; }
- (void)mosaicChanged:(UISlider *)slider { self.mosaicStrength = slider.value; }
- (void)zoomChanged:(UISlider *)slider { self.zoomScale = slider.value; }
- (void)lensRadiusChanged:(UISlider *)slider { self.lensRadius = slider.value; }
- (void)textMaskChanged:(UISwitch *)sender { self.textMask = sender.isOn; }
- (void)lensStrokeChanged:(UISwitch *)sender { self.lensStroke = sender.isOn; }

- (void)rebuildOptionBar {
    for (UIView *view in self.optionBar.subviews) [view removeFromSuperview];
    if (self.optionBar.bounds.size.width <= 0) return;
    self.builtOptionWidth = self.optionBar.bounds.size.width;
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 5;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.optionBar addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.optionBar.leadingAnchor constant:9],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.optionBar.trailingAnchor constant:-6],
        [stack.centerYAnchor constraintEqualToAnchor:self.optionBar.centerYAnchor]
    ]];
    NSString *tool = self.currentTool;
    if ([tool isEqualToString:@"doodle"]) {
        [stack addArrangedSubview:[self optLabel:@"颜色"]];
        [self addColorDotsToStack:stack];
        [stack addArrangedSubview:[self optLabel:@"粗细"]];
        [stack addArrangedSubview:[self optSliderMin:1 max:14 value:self.strokeWidth action:@selector(strokeWidthChanged:)]];
    } else if ([tool isEqualToString:@"highlight"]) {
        [stack addArrangedSubview:[self optLabel:@"圆角"]];
        [stack addArrangedSubview:[self optSliderMin:0 max:40 value:self.cornerRadius action:@selector(radiusChanged:)]];
        [stack addArrangedSubview:[self optLabel:@"高亮程度"]];
        UISlider *s = [self optSliderMin:0.05f max:0.9f value:self.highlightStrength action:@selector(strengthChanged:)];
        [[s.widthAnchor constraintEqualToConstant:74] setActive:YES];
        [stack addArrangedSubview:s];
    } else if ([tool isEqualToString:@"text"]) {
        [stack addArrangedSubview:[self optLabel:@"字号"]];
        [stack addArrangedSubview:[self optSliderMin:10 max:48 value:self.fontSize action:@selector(fontSizeChanged:)]];
        [stack addArrangedSubview:[self optLabel:@"颜色"]];
        [self addColorDotsToStack:stack];
        UISwitch *mask = [UISwitch new];
        mask.transform = CGAffineTransformMakeScale(0.62, 0.62);
        mask.on = self.textMask;
        [mask addTarget:self action:@selector(textMaskChanged:) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:mask];
        [stack addArrangedSubview:[self optLabel:@"遮罩"]];
    } else if ([tool isEqualToString:@"arrow"]) {
        [stack addArrangedSubview:[self optLabel:@"颜色"]];
        [self addColorDotsToStack:stack];
        [stack addArrangedSubview:[self optLabel:@"大小"]];
        [stack addArrangedSubview:[self optSliderMin:1 max:16 value:self.strokeWidth action:@selector(strokeWidthChanged:)]];
    } else if ([tool isEqualToString:@"rect"]) {
        [stack addArrangedSubview:[self optLabel:@"颜色"]];
        [self addColorDotsToStack:stack];
        [stack addArrangedSubview:[self optLabel:@"粗细"]];
        UISlider *w = [self optSliderMin:1 max:14 value:self.strokeWidth action:@selector(strokeWidthChanged:)];
        [[w.widthAnchor constraintEqualToConstant:42] setActive:YES];
        [stack addArrangedSubview:w];
        [stack addArrangedSubview:[self optLabel:@"圆角"]];
        UISlider *r = [self optSliderMin:0 max:24 value:self.cornerRadius action:@selector(radiusChanged:)];
        [[r.widthAnchor constraintEqualToConstant:42] setActive:YES];
        [stack addArrangedSubview:r];
    } else if ([tool isEqualToString:@"mosaic"]) {
        [stack addArrangedSubview:[self optLabel:@"马赛克强度"]];
        UISlider *s = [self optSliderMin:6 max:40 value:self.mosaicStrength action:@selector(mosaicChanged:)];
        [[s.widthAnchor constraintEqualToConstant:90] setActive:YES];
        [stack addArrangedSubview:s];
    } else if ([tool isEqualToString:@"magnifier"]) {
        [stack addArrangedSubview:[self optLabel:@"倍数"]];
        UISlider *z = [self optSliderMin:1.5f max:3.5f value:self.zoomScale action:@selector(zoomChanged:)];
        [[z.widthAnchor constraintEqualToConstant:44] setActive:YES];
        [stack addArrangedSubview:z];
        [stack addArrangedSubview:[self optLabel:@"镜框"]];
        UISlider *r = [self optSliderMin:24 max:80 value:self.lensRadius action:@selector(lensRadiusChanged:)];
        [[r.widthAnchor constraintEqualToConstant:44] setActive:YES];
        [stack addArrangedSubview:r];
        UISwitch *stroke = [UISwitch new];
        stroke.transform = CGAffineTransformMakeScale(0.62, 0.62);
        stroke.on = self.lensStroke;
        [stroke addTarget:self action:@selector(lensStrokeChanged:) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:stroke];
        [stack addArrangedSubview:[self optLabel:@"描边"]];
    } else if ([tool isEqualToString:@"crop"]) {
        [stack addArrangedSubview:[self textOptionButton:@"旋转90°" action:@selector(rotatePressed)]];
        [stack addArrangedSubview:[self textOptionButton:@"水平翻转" action:@selector(flipPressed)]];
        [stack addArrangedSubview:[self textOptionButton:@"重置" action:@selector(resetCropPressed)]];
        [stack addArrangedSubview:[self textOptionButton:@"应用裁剪" action:@selector(applyCropPressed)]];
    }
}
- (void)toolTapped:(UIButton *)sender {
    NSString *tool = sender.accessibilityIdentifier;
    if ([tool isEqualToString:@"undo"]) { [self undoPressed]; return; }
    if ([tool isEqualToString:@"copy"]) { [self copyPressed]; return; }
    self.currentTool = tool;
    if (![tool isEqualToString:@"crop"]) { self.hasCrop = NO; }
    [self refreshToolButtons];
    [self rebuildOptionBar];
    [self.canvas setNeedsDisplay];
}
- (void)undoPressed {
    if (!self.undoStack.count) return;
    UIImage *prev = self.undoStack.lastObject;
    [self.undoStack removeLastObject];
    [self replaceBaseImage:prev];
    [self.view setNeedsLayout];
}
- (void)copyPressed {
    if (self.baseImage) UIPasteboard.generalPasteboard.image = self.baseImage;
}
- (void)pushUndo {
    if (self.baseImage) [self.undoStack addObject:self.baseImage];
    if (self.undoStack.count > 30) [self.undoStack removeObjectAtIndex:0];
}
- (void)replaceBaseImage:(UIImage *)image {
    if (!image) return;
    self.baseImage = image;
    self.imageView.image = image;
    [self.view setNeedsLayout];
    [self.canvas setNeedsDisplay];
}
- (CGPoint)imagePointFromCanvas:(CGPoint)p {
    CGSize cb = self.canvas.bounds.size;
    CGSize bs = self.baseImage.size;
    if (cb.width <= 0 || cb.height <= 0) return p;
    return CGPointMake(p.x / cb.width * bs.width, p.y / cb.height * bs.height);
}
- (CGFloat)canvasScale {
    if (self.baseImage.size.width <= 0) return 1;
    return self.canvas.bounds.size.width / self.baseImage.size.width;
}
- (void)canvasDrawPreviewInContext:(CGContextRef)ctx bounds:(CGRect)bounds tool:(NSString *)tool
                             start:(CGPoint)start end:(CGPoint)end points:(NSArray<NSValue *> *)points {
    if (tool.length == 0) return;
    CGFloat scale = [self canvasScale];
    if ([tool isEqualToString:@"highlight"] && (fabs(end.x - start.x) > 2 || fabs(end.y - start.y) > 2)) {
        CGRect r = STNormalizedRect(start, end);
        UIBezierPath *outer = [UIBezierPath bezierPathWithRect:bounds];
        UIBezierPath *inner = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:MIN(self.cornerRadius * scale, MIN(r.size.width, r.size.height) / 2.0)];
        [outer appendPath:inner];
        outer.usesEvenOddFillRule = YES;
        [[UIColor colorWithWhite:0 alpha:self.highlightStrength] setFill];
        [outer fill];
    } else if ([tool isEqualToString:@"doodle"] && points.count > 1) {
        UIBezierPath *path = [UIBezierPath bezierPath];
        [path moveToPoint:points.firstObject.CGPointValue];
        for (NSUInteger i = 1; i < points.count; i++) [path addLineToPoint:points[i].CGPointValue];
        path.lineCapStyle = kCGLineCapRound; path.lineJoinStyle = kCGLineJoinRound;
        path.lineWidth = MAX(1, self.strokeWidth * scale);
        [self.strokeColor setStroke]; [path stroke];
    } else if ([tool isEqualToString:@"arrow"]) {
        UIBezierPath *path = [UIBezierPath bezierPath];
        [path moveToPoint:start]; [path addLineToPoint:end];
        CGFloat angle = atan2(end.y - start.y, end.x - start.x);
        CGFloat head = MAX(10, self.strokeWidth * scale * 3.5);
        [path moveToPoint:end]; [path addLineToPoint:CGPointMake(end.x - head * cos(angle - M_PI / 7), end.y - head * sin(angle - M_PI / 7))];
        [path moveToPoint:end]; [path addLineToPoint:CGPointMake(end.x - head * cos(angle + M_PI / 7), end.y - head * sin(angle + M_PI / 7))];
        path.lineWidth = MAX(1, self.strokeWidth * scale); path.lineCapStyle = kCGLineCapRound;
        [self.strokeColor setStroke]; [path stroke];
    } else if ([tool isEqualToString:@"rect"]) {
        CGRect r = CGRectInset(STNormalizedRect(start, end), 0, 0);
        if (r.size.width > 2 && r.size.height > 2) {
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:MIN(self.cornerRadius * scale, MIN(r.size.width, r.size.height) / 2.0)];
            path.lineWidth = MAX(1, self.strokeWidth * scale);
            [self.strokeColor setStroke]; [path stroke];
        }
    } else if ([tool isEqualToString:@"mosaic"]) {
        CGRect r = STNormalizedRect(start, end);
        if (r.size.width > 2 && r.size.height > 2) {
            [[UIColor colorWithWhite:1 alpha:0.35] setFill];
            UIRectFill(r);
            [[UIColor colorWithWhite:0.2 alpha:0.5] setStroke];
            UIBezierPath *p = [UIBezierPath bezierPathWithRect:r]; p.lineWidth = 1; [p stroke];
        }
    } else if ([tool isEqualToString:@"magnifier"]) {
        CGFloat radius = self.lensRadius * scale;
        CGRect circle = CGRectMake(end.x - radius, end.y - radius, radius * 2, radius * 2);
        [[UIColor colorWithWhite:1 alpha:0.3] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:circle] fill];
        [[UIColor colorWithWhite:1 alpha:0.85] setStroke];
        UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:circle]; ring.lineWidth = 2; [ring stroke];
    } else if ([tool isEqualToString:@"crop"]) {
        [[UIColor whiteColor] setStroke];
        if (self.hasCrop) {
            UIBezierPath *p = [UIBezierPath bezierPathWithRect:self.cropViewRect]; p.lineWidth = 2; [p stroke];
        }
        CGRect r = STNormalizedRect(start, end);
        if (r.size.width > 4 && r.size.height > 4) {
            UIBezierPath *p = [UIBezierPath bezierPathWithRect:r]; p.lineWidth = 2; [p stroke];
        }
    }
}
- (void)canvasCommitTool:(NSString *)tool start:(CGPoint)start end:(CGPoint)end points:(NSArray<NSValue *> *)points {
    if (![tool isEqualToString:self.currentTool]) return;
    if ([tool isEqualToString:@"text"]) {
        [self promptTextAt:[self imagePointFromCanvas:end]];
        return;
    }
    if ([tool isEqualToString:@"crop"]) {
        CGRect r = STNormalizedRect(start, end);
        if (r.size.width > 14 && r.size.height > 14) { self.cropViewRect = r; self.hasCrop = YES; [self.canvas setNeedsDisplay]; }
        return;
    }
    CGPoint s = [self imagePointFromCanvas:start], e = [self imagePointFromCanvas:end];
    NSMutableArray<NSValue *> *imagePoints = [NSMutableArray array];
    for (NSValue *v in points) [imagePoints addObject:[NSValue valueWithCGPoint:[self imagePointFromCanvas:v.CGPointValue]]];
    if (([tool isEqualToString:@"arrow"] || [tool isEqualToString:@"rect"] || [tool isEqualToString:@"mosaic"] || [tool isEqualToString:@"magnifier"]) &&
        hypot(e.x - s.x, e.y - s.y) < 4) return;
    UIImage *rendered = [self renderTool:tool start:s end:e points:imagePoints];
    if (rendered) { [self pushUndo]; [self replaceBaseImage:rendered]; }
}
- (UIImage *)renderWithActions:(void (^)(CGContextRef ctx, CGSize size))actions {
    CGSize size = self.baseImage.size;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [self.baseImage drawInRect:CGRectMake(0, 0, size.width, size.height)];
        actions(ctx.CGContext, size);
    }];
}
- (UIImage *)renderTool:(NSString *)tool start:(CGPoint)start end:(CGPoint)end points:(NSArray<NSValue *> *)points {
    if ([tool isEqualToString:@"doodle"]) {
        return [self renderWithActions:^(CGContextRef ctx, CGSize size) {
            if (points.count < 2) return;
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:points.firstObject.CGPointValue];
            for (NSUInteger i = 1; i < points.count; i++) [path addLineToPoint:points[i].CGPointValue];
            path.lineCapStyle = kCGLineCapRound; path.lineJoinStyle = kCGLineJoinRound;
            path.lineWidth = MAX(1, self.strokeWidth);
            [self.strokeColor setStroke]; [path stroke];
        }];
    }
    if ([tool isEqualToString:@"arrow"]) {
        return [self renderWithActions:^(CGContextRef ctx, CGSize size) {
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:start]; [path addLineToPoint:end];
            CGFloat angle = atan2(end.y - start.y, end.x - start.x);
            CGFloat head = MAX(10, self.strokeWidth * 3.5);
            [path moveToPoint:end]; [path addLineToPoint:CGPointMake(end.x - head * cos(angle - M_PI / 7), end.y - head * sin(angle - M_PI / 7))];
            [path moveToPoint:end]; [path addLineToPoint:CGPointMake(end.x - head * cos(angle + M_PI / 7), end.y - head * sin(angle + M_PI / 7))];
            path.lineWidth = MAX(1, self.strokeWidth); path.lineCapStyle = kCGLineCapRound;
            [self.strokeColor setStroke]; [path stroke];
        }];
    }
    if ([tool isEqualToString:@"rect"]) {
        return [self renderWithActions:^(CGContextRef ctx, CGSize size) {
            CGRect r = CGRectInset(STNormalizedRect(start, end), self.strokeWidth / 2.0, self.strokeWidth / 2.0);
            if (r.size.width <= 0 || r.size.height <= 0) return;
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:MIN(self.cornerRadius, MIN(r.size.width, r.size.height) / 2.0)];
            path.lineWidth = MAX(1, self.strokeWidth);
            [self.strokeColor setStroke]; [path stroke];
        }];
    }
    if ([tool isEqualToString:@"highlight"]) {
        return [self renderWithActions:^(CGContextRef ctx, CGSize size) {
            CGRect r = STNormalizedRect(start, end);
            r = CGRectIntersection(r, CGRectMake(0, 0, size.width, size.height));
            if (r.size.width <= 1 || r.size.height <= 1) return;
            CGFloat radius = MIN(self.cornerRadius, MIN(r.size.width, r.size.height) / 2.0);
            CGMutablePathRef path = CGPathCreateMutable();
            CGPathAddRect(path, NULL, CGRectMake(0, 0, size.width, size.height));
            CGPathAddRoundedRect(path, NULL, r, radius, radius);
            CGContextAddPath(ctx, path);
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0 alpha:self.highlightStrength].CGColor);
            CGContextEOFillPath(ctx);
            CGPathRelease(path);
        }];
    }
    if ([tool isEqualToString:@"mosaic"]) {
        return [self renderWithActions:^(CGContextRef ctx, CGSize size) {
            CGRect r = STNormalizedRect(start, end);
            r = CGRectIntersection(r, CGRectMake(0, 0, size.width, size.height));
            if (r.size.width <= 2 || r.size.height <= 2) return;
            CGRect cropRect = CGRectIntegral(r);
            CGImageRef cropped = self.baseImage.CGImage ? CGImageCreateWithImageInRect(self.baseImage.CGImage, cropRect) : NULL;
            if (!cropped) return;
            CIImage *ci = [CIImage imageWithCGImage:cropped];
            CIFilter *pix = [CIFilter filterWithName:@"CIPixellate"];
            [pix setValue:ci forKey:kCIInputImageKey];
            [pix setValue:@(MAX(2.0, self.mosaicStrength)) forKey:@"inputScale"];
            CIImage *out = pix.outputImage;
            static CIContext *ciCtx;
            static dispatch_once_t onceT;
            dispatch_once(&onceT, ^{ ciCtx = [CIContext contextWithOptions:nil]; });
            CGImageRef outCG = out ? [ciCtx createCGImage:out fromRect:out.extent] : NULL;
            if (outCG) {
                UIImage *mosaic = [UIImage imageWithCGImage:outCG];
                [mosaic drawInRect:cropRect];
                CGImageRelease(outCG);
            }
            CGImageRelease(cropped);
        }];
    }
    if ([tool isEqualToString:@"magnifier"]) {
        return [self renderWithActions:^(CGContextRef ctx, CGSize size) {
            CGPoint center = end;
            CGFloat radius = MAX(10, self.lensRadius);
            CGRect circle = CGRectMake(center.x - radius, center.y - radius, radius * 2, radius * 2);
            CGFloat side = MAX(4, (radius * 2) / MAX(self.zoomScale, 1.0));
            CGRect crop = CGRectMake(center.x - side / 2.0, center.y - side / 2.0, side, side);
            crop = CGRectIntersection(crop, CGRectMake(0, 0, size.width, size.height));
            CGImageRef cropped = self.baseImage.CGImage && crop.size.width > 1 && crop.size.height > 1 ? CGImageCreateWithImageInRect(self.baseImage.CGImage, crop) : NULL;
            CGContextSaveGState(ctx);
            CGContextAddEllipseInRect(ctx, circle);
            CGContextClip(ctx);
            if (cropped) {
                UIImage *zoom = [UIImage imageWithCGImage:cropped];
                [zoom drawInRect:circle];
                CGImageRelease(cropped);
            }
            CGContextRestoreGState(ctx);
            if (self.lensStroke) {
                [[UIColor systemRedColor] setStroke];
                UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(circle, 1.5, 1.5)];
                ring.lineWidth = 3;
                [ring stroke];
            }
        }];
    }
    return nil;
}
- (void)promptTextAt:(CGPoint)point {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加文字" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"输入文字";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text;
        if (!text.length) return;
        [weakSelf commitText:text atPoint:point];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)commitText:(NSString *)text atPoint:(CGPoint)point {
    UIImage *rendered = [self renderWithActions:^(CGContextRef ctx, CGSize size) {
        UIFont *font = [UIFont systemFontOfSize:self.fontSize weight:UIFontWeightSemibold];
        NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: self.textColor};
        CGSize textSize = [text sizeWithAttributes:attrs];
        if (self.textMask) {
            CGRect maskRect = CGRectMake(point.x - 5, point.y - 3, textSize.width + 10, textSize.height + 6);
            [[UIColor colorWithWhite:0 alpha:0.55] setFill];
            [[UIBezierPath bezierPathWithRoundedRect:maskRect cornerRadius:5] fill];
        }
        [text drawAtPoint:point withAttributes:attrs];
    }];
    if (rendered) { [self pushUndo]; [self replaceBaseImage:rendered]; }
}
- (void)applyCropPressed {
    if (!self.hasCrop) return;
    CGFloat sx = self.baseImage.size.width / MAX(self.canvas.bounds.size.width, 1);
    CGFloat sy = self.baseImage.size.height / MAX(self.canvas.bounds.size.height, 1);
    CGRect r = CGRectMake(self.cropViewRect.origin.x * sx, self.cropViewRect.origin.y * sy,
                          self.cropViewRect.size.width * sx, self.cropViewRect.size.height * sy);
    r = CGRectIntegral(CGRectIntersection(r, CGRectMake(0, 0, self.baseImage.size.width, self.baseImage.size.height)));
    if (r.size.width < 8 || r.size.height < 8 || !self.baseImage.CGImage) return;
    CGImageRef cropped = CGImageCreateWithImageInRect(self.baseImage.CGImage, r);
    if (!cropped) return;
    UIImage *out = [UIImage imageWithCGImage:cropped];
    CGImageRelease(cropped);
    self.hasCrop = NO;
    [self pushUndo];
    [self replaceBaseImage:out];
    [self.view setNeedsLayout];
}
- (void)rotatePressed {
    CGSize old = self.baseImage.size;
    CGSize newSize = CGSizeMake(old.height, old.width);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:newSize format:fmt];
    UIImage *out = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGContextTranslateCTM(c, newSize.width, 0);
        CGContextRotateCTM(c, M_PI_2);
        [self.baseImage drawInRect:CGRectMake(0, 0, old.width, old.height)];
    }];
    if (out) { self.hasCrop = NO; [self pushUndo]; [self replaceBaseImage:out]; [self.view setNeedsLayout]; }
}
- (void)flipPressed {
    CGSize size = self.baseImage.size;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    UIImage *out = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGContextTranslateCTM(c, size.width, 0);
        CGContextScaleCTM(c, -1, 1);
        [self.baseImage drawInRect:CGRectMake(0, 0, size.width, size.height)];
    }];
    if (out) { self.hasCrop = NO; [self pushUndo]; [self replaceBaseImage:out]; }
}
- (void)resetCropPressed {
    self.hasCrop = NO;
    [self.canvas setNeedsDisplay];
}

- (void)cancelPressed { [self finishEditor]; }
- (void)framePressed {
    STActiveFrame *sel = [STActiveFrame openWithError:NULL];
    if (!sel) { [self showAlertTitle:@"套壳" message:@"请先在 设置 → 截图工具 → 套壳选择 中选用素材。"]; return; }
    UIImage *out = nil;
    if (sel.kind == STFrameCustom) out = [sel applyOnce:self.baseImage];
    else if (sel.kind == STFrameBuiltin) out = STApplyBuiltinDeviceFrame(self.baseImage);
    if (!out) { [self showAlertTitle:@"套壳失败" message:@"当前套壳素材无法合成，请重新选择。"]; return; }
    [self pushUndo];
    [self replaceBaseImage:out];
    self.framed = YES;
    [self refreshFrameButton];
    [self.view setNeedsLayout];
}
- (void)savePressed {
    self.saveButton.enabled = NO;
    UIImage *img = self.baseImage;
    NSData *png = img ? UIImagePNGRepresentation(img) : nil;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STEdit_%@.png", NSUUID.UUID.UUIDString]];
    if (!png.length || ![png writeToFile:path atomically:YES]) {
        self.saveButton.enabled = YES;
        [self showAlertTitle:@"保存失败" message:@"无法生成图片文件。"];
        return;
    }
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    __weak typeof(self) weakSelf = self;
    void (^performSave)(void) = ^{
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:fileURL];
        } completionHandler:^(BOOL success, NSError *error) {
            [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.saveButton.enabled = YES;
                if (!success) { [weakSelf showAlertTitle:@"保存失败" message:@"写入相册失败，请重试。"]; return; }
                [weakSelf promptDeleteOriginal];
            });
        }];
    };
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        performSave();
    } else if (status == PHAuthorizationStatusNotDetermined &&
               [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) performSave();
                else { weakSelf.saveButton.enabled = YES; [weakSelf showAlertTitle:@"无法保存" message:@"没有照片写入权限。"]; }
            });
        }];
    } else {
        self.saveButton.enabled = YES;
        [self showAlertTitle:@"无法保存" message:@"没有照片写入权限。"];
    }
}
- (void)promptDeleteOriginal {
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"图片已保存" message:@"是否删除原图？" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [weakSelf finishEditor];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf deleteOriginalScreenshotWithCompletion:^(BOOL ok, NSString *message) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) { [weakSelf finishEditor]; return; }
                UIAlertController *fail = [UIAlertController alertControllerWithTitle:@"无法删除原图" message:message preferredStyle:UIAlertControllerStyleAlert];
                [fail addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [weakSelf finishEditor]; }]];
                [weakSelf presentViewController:fail animated:YES completion:nil];
            });
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)deleteOriginalScreenshotWithCompletion:(void (^)(BOOL ok, NSString *message))completion {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusNotDetermined &&
        [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) [self deleteOriginalScreenshotWithCompletion:completion];
                else completion(NO, @"需要相册读写权限，当前未授权，原图仍保留。");
            });
        }];
        return;
    }
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        completion(NO, @"需要相册读写权限，当前未授权，原图仍保留。");
        return;
    }
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    PHAsset *target = nil;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-600];
    for (PHAsset *asset in result) {
        if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) break;
        if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) { target = asset; break; }
    }
    if (!target) { completion(NO, @"没有找到最近的系统截图。"); return; }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest deleteAssets:@[target]];
    } completionHandler:^(BOOL success, NSError *error) {
        completion(success, success ? @"" : @"删除请求失败，原图仍保留。");
    }];
}
@end


static UIWindow *gEditorWindow;
static STEditorViewController *gEditorVC;

static void STIncludeInSnapshotRecursive(UIView *view) {
    static NSString *const key = @"disableUpdateMask";
    SEL selector = NSSelectorFromString(key);
    if (view.layer && [view.layer respondsToSelector:selector]) {
        @try { [view.layer setValue:@0 forKey:key]; } @catch (__unused NSException *e) {}
    }
    for (UIView *sub in view.subviews) STIncludeInSnapshotRecursive(sub);
}

static UIWindowScene *STEditorPersistentScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen || scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (!fallback) fallback = scene;
        for (UIWindow *w in scene.windows) {
            NSString *cls = NSStringFromClass(w.rootViewController.class) ?: @"";
            if ([cls containsString:@"Screenshot"]) continue;
            if (!w.hidden) return scene;
        }
    }
    return fallback;
}

void STShowEditorInWindowWithScene(UIImage *image, UIWindowScene *scene) {
    if (!image) return;
    if (!scene) scene = STEditorPersistentScene();
    gEditorWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    gEditorWindow.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    gEditorWindow.windowLevel = UIWindowLevelAlert + 9000;
    gEditorWindow.backgroundColor = UIColor.clearColor;
    gEditorVC = [[STEditorViewController alloc] initWithImage:image completion:^{
        UIWindow *closing = gEditorWindow;
        [UIView animateWithDuration:0.18 animations:^{ closing.alpha = 0; } completion:^(BOOL finished) {
            closing.hidden = YES;
            if (gEditorWindow == closing) { gEditorWindow = nil; gEditorVC = nil; }
            STPost(ST_EDIT_CLOSED);
            STPost(ST_SHOW);
        }];
    }];
    gEditorWindow.rootViewController = gEditorVC;
    gEditorWindow.alpha = 0;
    [gEditorWindow makeKeyAndVisible];
    STIncludeInSnapshotRecursive(gEditorWindow);
    [UIView animateWithDuration:0.2 animations:^{ gEditorWindow.alpha = 1; }];
}

void STShowEditorInWindow(UIImage *image) {
    STShowEditorInWindowWithScene(image, nil);
}
