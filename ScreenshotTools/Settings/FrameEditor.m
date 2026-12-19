#import "STFrameUI.h"

@interface STFrameEditor () <UIScrollViewDelegate>
@property(nonatomic,strong) UIScrollView *scrollView;
@property(nonatomic) CGSize fitSize;
@property(nonatomic,strong) UIImageView *canvas;
@property(nonatomic,strong) UIImage *shell;
@property(nonatomic,strong) CAShapeLayer *guide;
@property(nonatomic,strong) NSMutableArray<UIButton *> *dots;
@property(nonatomic,strong) UILabel *details;
@property(nonatomic,strong) UIStackView *footer;
@property(nonatomic,strong) UIButton *previewButton;
@property(nonatomic) STQuad quad;
@property(nonatomic) NSInteger selected;
@property(nonatomic) BOOL previewing;
@property(nonatomic) STPixel origin;
@end

@implementation STFrameEditor
- (UIButton *)control:(NSString *)title action:(SEL)action {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.adjustsFontSizeToFitWidth=YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title=@"四点定位";
    self.view.backgroundColor=UIColor.systemGroupedBackgroundColor;
    self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveFrame)];
    self.quad=self.initial;
    self.shell=STReadPNG(self.png,0);
    self.canvas=[[UIImageView alloc] initWithImage:self.shell];
    self.canvas.backgroundColor=[UIColor colorWithWhite:0.66 alpha:0.24];
    self.canvas.layer.cornerRadius=12;
    self.canvas.layer.cornerCurve=kCACornerCurveContinuous;
    self.canvas.layer.borderWidth=0.5;
    self.canvas.layer.borderColor=[UIColor colorWithWhite:0.5 alpha:0.25].CGColor;
    self.canvas.layer.shadowColor=UIColor.blackColor.CGColor;
    self.canvas.layer.shadowOpacity=0.16;
    self.canvas.layer.shadowRadius=14;
    self.canvas.layer.shadowOffset=CGSizeMake(0,5);
    self.scrollView=[[UIScrollView alloc] initWithFrame:CGRectZero];
    self.scrollView.delegate=self;
    self.scrollView.minimumZoomScale=1.0;
    self.scrollView.maximumZoomScale=6.0;
    self.scrollView.bouncesZoom=YES;
    self.scrollView.showsVerticalScrollIndicator=NO;
    self.scrollView.showsHorizontalScrollIndicator=NO;
    self.scrollView.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;
    self.scrollView.backgroundColor=UIColor.clearColor;
    [self.scrollView addSubview:self.canvas];
    [self.view addSubview:self.scrollView];
    self.guide=[CAShapeLayer layer];
    self.guide.strokeColor=UIColor.systemBlueColor.CGColor;
    self.guide.fillColor=[UIColor.systemBlueColor colorWithAlphaComponent:0.1].CGColor;
    self.guide.lineWidth=1.5;
    self.guide.lineDashPattern=@[@5,@3];
    [self.canvas.layer addSublayer:self.guide];
    self.dots=[NSMutableArray array];
    for(int i=0;i<4;i++) {
        UIButton *p=[self control:[@(i+1) stringValue] action:@selector(selectPoint:)];
        p.tag=i; p.bounds=CGRectMake(0,0,44,44);
        p.titleLabel.font=[UIFont boldSystemFontOfSize:13];
        [p setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        p.accessibilityLabel=(@[@"左上角",@"右上角",@"右下角",@"左下角"])[i];
        CALayer *disk=[CALayer layer]; disk.frame=CGRectMake(9,9,26,26);
        disk.cornerRadius=13; disk.borderWidth=2; disk.borderColor=UIColor.whiteColor.CGColor;
        disk.shadowColor=UIColor.blackColor.CGColor; disk.shadowOpacity=0.28;
        disk.shadowRadius=5; disk.shadowOffset=CGSizeMake(0,2);
        [p.layer insertSublayer:disk atIndex:0];
        p.layer.shadowColor=UIColor.blackColor.CGColor; p.layer.shadowOpacity=0.12;
        p.layer.shadowRadius=3; p.layer.shadowOffset=CGSizeMake(0,1);
        [p addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
        [self.dots addObject:p]; [self.view addSubview:p];
    }
    self.details=[UILabel new]; self.details.textAlignment=NSTextAlignmentCenter;
    self.details.numberOfLines=2;
    self.details.font=[UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    self.details.adjustsFontSizeToFitWidth=YES;
    UIStackView *arrows=[UIStackView new]; arrows.distribution=UIStackViewDistributionFillEqually;
    for (int i=0;i<4;i++) {
        UIButton *b=[self control:(@[@"← 1",@"↑ 1",@"↓ 1",@"→ 1"])[i] action:@selector(nudge:)];
        b.tag=i; [arrows addArrangedSubview:b];
    }
    self.previewButton=[self control:@"预览效果" action:@selector(togglePreview)];
    UIStackView *tools=[[UIStackView alloc] initWithArrangedSubviews:@[[self control:@"重置" action:@selector(reset)],self.previewButton,[self control:@"导出 CFG" action:@selector(exportCFG)]]];
    tools.distribution=UIStackViewDistributionFillEqually;
    self.footer=[[UIStackView alloc] initWithArrangedSubviews:@[self.details,arrows,tools]];
    self.footer.axis=UILayoutConstraintAxisVertical;
    self.footer.distribution=UIStackViewDistributionFillEqually;
    self.footer.backgroundColor=UIColor.secondarySystemGroupedBackgroundColor;
    self.footer.layer.cornerRadius=18;
    self.footer.layer.cornerCurve=kCACornerCurveContinuous;
    self.footer.layer.shadowColor=UIColor.blackColor.CGColor;
    self.footer.layer.shadowOpacity=0.12;
    self.footer.layer.shadowRadius=14;
    self.footer.layer.shadowOffset=CGSizeMake(0,5);
    self.footer.layoutMargins=UIEdgeInsetsMake(0,8,0,8);
    [self.view addSubview:self.footer];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe=UIEdgeInsetsInsetRect(self.view.bounds,self.view.safeAreaInsets);
    CGFloat height=MIN(138,safe.size.height*0.39);
    self.footer.frame=CGRectMake(safe.origin.x+12,CGRectGetMaxY(safe)-height-4,safe.size.width-24,height);
    CGRect area=CGRectMake(safe.origin.x,safe.origin.y,safe.size.width,safe.size.height-height-10);
    self.scrollView.frame=area;
    CGFloat scale=MAX(0.001,MIN((area.size.width-28)/self.pixels.width,(area.size.height-16)/self.pixels.height));
    CGSize fit=CGSizeMake(round(self.pixels.width*scale),round(self.pixels.height*scale));
    if (!CGSizeEqualToSize(fit,self.fitSize)) {
        self.fitSize=fit;
        self.canvas.transform=CGAffineTransformIdentity;
        self.canvas.frame=CGRectMake(0,0,fit.width,fit.height);
        self.scrollView.zoomScale=1.0;
        self.scrollView.contentSize=fit;
        [self centerZoomContent];
    }
    [self redraw];
}
- (void)centerZoomContent {
    CGSize boundsSize=self.scrollView.bounds.size;
    CGSize contentSize=self.scrollView.contentSize;
    CGFloat left=MAX(0.0,(boundsSize.width-contentSize.width)/2.0);
    CGFloat top=MAX(0.0,(boundsSize.height-contentSize.height)/2.0);
    self.scrollView.contentInset=UIEdgeInsetsMake(top,left,top,left);
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.canvas;
}
- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    CGSize boundsSize=scrollView.bounds.size;
    CGSize contentSize=self.canvas.frame.size;
    scrollView.contentSize=CGSizeMake(MAX(boundsSize.width,contentSize.width),MAX(boundsSize.height,contentSize.height));
    [self centerZoomContent];
    [self redraw];
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    [self redraw];
}
- (void)redraw {
    STQuad q=self.quad;
    BOOL valid=STValidQuad(q,self.pixels.width,self.pixels.height);
    self.navigationItem.rightBarButtonItem.enabled=valid;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    UIBezierPath *path=[UIBezierPath bezierPath];
    for (int i=0;i<4;i++) {
        UIButton *p=self.dots[i];
        p.hidden=self.previewing;
        p.layer.sublayers.firstObject.backgroundColor=(self.selected==i ? UIColor.systemOrangeColor : UIColor.systemBlueColor).CGColor;
        p.transform=CGAffineTransformMakeScale(self.selected==i ? 1.12 : 1.0, self.selected==i ? 1.12 : 1.0);
        CGPoint local=CGPointMake(q.p[i].x*self.canvas.bounds.size.width/self.pixels.width,
                                  q.p[i].y*self.canvas.bounds.size.height/self.pixels.height);
        p.center=[self.canvas convertPoint:local toView:self.view];
        if (i) [path addLineToPoint:local]; else [path moveToPoint:local];
    }
    [path closePath]; self.guide.path=path.CGPath;
    self.guide.strokeColor=(valid?UIColor.systemBlueColor:UIColor.systemRedColor).CGColor;
    self.guide.hidden=self.previewing;
    [CATransaction commit];
    STPixel point=q.p[self.selected];
    self.details.text=self.previewing ? @"模拟屏幕 · 检查四边是否露白或被遮挡" :
        [NSString stringWithFormat:@"%@\n%@   X %.1f   Y %.1f",valid?@"拖动圆点对齐屏幕，点箭头微调 1 像素":@"四点须按顺时针排列，不能交叉",self.dots[self.selected].accessibilityLabel,point.x,point.y];
}
- (void)selectPoint:(UIButton *)sender {
    self.selected=sender.tag;
    UISelectionFeedbackGenerator *feedback=[[UISelectionFeedbackGenerator alloc] init];
    [feedback selectionChanged];
    [self redraw];
}
- (void)moveTo:(STPixel)point {
    STQuad q=self.quad;
    q.p[self.selected]=(STPixel){round(MAX(0,MIN(point.x,self.pixels.width))),round(MAX(0,MIN(point.y,self.pixels.height)))};
    self.quad=q; [self redraw];
}
- (void)drag:(UIPanGestureRecognizer *)pan {
    if (pan.state==UIGestureRecognizerStateBegan) {
        self.selected=pan.view.tag;
        self.origin=self.quad.p[self.selected];
        UISelectionFeedbackGenerator *feedback=[[UISelectionFeedbackGenerator alloc] init];
        [feedback selectionChanged];
    }
    CGPoint delta=[pan translationInView:self.view];
    CGPoint topLeft=[self.canvas convertPoint:CGPointZero toView:self.view];
    CGPoint topRight=[self.canvas convertPoint:CGPointMake(self.canvas.bounds.size.width,0) toView:self.view];
    CGPoint bottomLeft=[self.canvas convertPoint:CGPointMake(0,self.canvas.bounds.size.height) toView:self.view];
    CGFloat screenW=fabs(topRight.x-topLeft.x), screenH=fabs(bottomLeft.y-topLeft.y);
    if (screenW<1) screenW=1; if (screenH<1) screenH=1;
    [self moveTo:(STPixel){self.origin.x+delta.x*self.pixels.width/screenW,
                           self.origin.y+delta.y*self.pixels.height/screenH}];
    if (pan.state==UIGestureRecognizerStateEnded) {
        UIImpactFeedbackGenerator *feedback=[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
}
- (void)nudge:(UIButton *)button {
    if (self.previewing) [self togglePreview];
    UIImpactFeedbackGenerator *feedback=[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    STPixel point=self.quad.p[self.selected];
    point.x+=(button.tag==3)-(button.tag==0); point.y+=(button.tag==2)-(button.tag==1);
    [self moveTo:point];
}
- (void)reset {
    if (self.previewing) [self togglePreview];
    UIImpactFeedbackGenerator *feedback=[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    self.quad=self.initial; self.selected=0; [self redraw];
}
- (NSData *)config {
    char buf[256];
    if (!STWriteCFG(self.quad,self.pixels.width,self.pixels.height,buf,sizeof(buf))) {
        STAlert(self,@"请按左上、右上、右下、左下顺序放置四点。"); return nil;
    }
    return [NSData dataWithBytes:buf length:strlen(buf)];
}
- (void)togglePreview {
    if (self.scrollView.zoomScale>1.001) [self.scrollView setZoomScale:1.0 animated:YES];
    if (self.previewing) {
        // Restore the raw shell with a cross-dissolve below.
    } else {
        if (![self config]) return;
        UIGraphicsImageRendererFormat *fmt=[UIGraphicsImageRendererFormat defaultFormat]; fmt.scale=1;
        UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(390,844) format:fmt];
        UIImage *demo=[renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [[UIColor colorWithRed:0.07 green:0.19 blue:0.41 alpha:1] setFill]; UIRectFill(CGRectMake(0,0,390,844));
            for (int i=0;i<18;i++) {
                [[UIColor colorWithRed:0.12 green:0.66 blue:0.85 alpha:0.10] setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(-190+14*i,340+16*i,750,710)] fill];
            }
            [@"9:41" drawAtPoint:CGPointMake(88,90) withAttributes:@{NSForegroundColorAttributeName:UIColor.whiteColor,NSFontAttributeName:[UIFont systemFontOfSize:98 weight:UIFontWeightSemibold]}];
            [UIColor.whiteColor setStroke]; CGContextStrokeRectWithWidth(ctx.CGContext,CGRectMake(4,4,382,836),2);
            [UIColor.whiteColor setFill]; [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(128,824,134,5) cornerRadius:2.5] fill];
        }];
        STQuad q=self.quad;
        for(int i=0;i<4;i++) { q.p[i].x*=self.shell.size.width/self.pixels.width; q.p[i].y*=self.shell.size.height/self.pixels.height; }
        UIImage *result=STComposite(demo,self.shell,q);
        if(!result) { STAlert(self,@"无法合成预览，请检查四角位置或更换 PNG。"); return; }
        [UIView transitionWithView:self.canvas duration:0.28 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
            self.canvas.image=result;
        } completion:nil];
    }
    self.previewing=!self.previewing;
    if (!self.previewing) {
        [UIView transitionWithView:self.canvas duration:0.24 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
            self.canvas.image=self.shell;
        } completion:nil];
    }
    [self.previewButton setTitle:self.previewing?@"继续定位":@"预览效果" forState:UIControlStateNormal];
    UIImpactFeedbackGenerator *feedback=[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    [self redraw];
}
- (void)exportCFG {
    NSData *legacy=[self config]; if (!legacy) return;
    NSData *json=STEncodeSingle(self.quad,self.pixels.width,self.pixels.height,self.frameName,self.author);
    UIAlertController *choice=[UIAlertController alertControllerWithTitle:@"导出 CFG" message:@"两种格式都可以重新导入。" preferredStyle:UIAlertControllerStyleAlert];
    if (json) [choice addAction:[UIAlertAction actionWithTitle:@"JSON 单屏（single）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action){
        [self exportData:json];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:@"旧版四点文本" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action){
        [self exportData:legacy];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:choice animated:YES completion:nil];
}
- (void)exportData:(NSData *)cfg {
    NSURL *temp=[[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSString *base=[self.frameName.lastPathComponent stringByReplacingOccurrencesOfString:@":" withString:@"_"];
    if(!base.length || base.length>64) base=@"Frame";
    NSURL *url=[temp URLByAppendingPathComponent:[base stringByAppendingPathExtension:@"cfg"]];
    if (![NSFileManager.defaultManager createDirectoryAtURL:temp withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![cfg writeToURL:url atomically:YES]) { STAlert(self,@"无法生成文件，请检查可用空间。"); return; }
    UIDocumentPickerViewController *picker=[[UIDocumentPickerViewController alloc] initForExportingURLs:@[url] asCopy:YES];
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)saveFrame {
    NSData *cfg=[self config]; if (!cfg) return;
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"保存并选用" message:@"生成 CFG，原始文件不会被改动。" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f){ f.text=self.frameName; f.placeholder=@"素材名称"; }];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert=a;
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action){
        NSString *name=[weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length || name.length>64) name=@"自定义套壳";
        NSData *saved=STEncodeSingle(self.quad,self.pixels.width,self.pixels.height,name,self.author)?:cfg;
        if (self.completion) self.completion(name,saved);
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
@end
