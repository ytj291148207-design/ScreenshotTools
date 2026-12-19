#import <Preferences/PSViewController.h>
#import "../STIcons.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import "../STShared.h"
#import "../STFrame.h"
#import "STFrameUI.h"
#import "STOrder.h"
#import "STOverlayStyle.h"

@interface STKeyFeaturesController : UITableViewController
@property(nonatomic, strong) UISwitch *frameSwitch;
@property(nonatomic, strong) UISwitch *pairSwitch;
@property(nonatomic, strong) UISwitch *longSwitch;
@property(nonatomic, strong) UISwitch *editSwitch;
@property(nonatomic, strong) UISwitch *pairFrameSwitch;
@end

@interface STAskSettingsController : UITableViewController
@property(nonatomic, strong) UISwitch *askBGMSwitch;
@property(nonatomic, strong) UISwitch *askDeleteSwitch;
@end

@interface ScreenshotToolsSettingsController : PSViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property(nonatomic, strong) UITableView *toolsTable;
@property(nonatomic, strong) UISwitch *masterSwitch;
@property(nonatomic, strong) UISwitch *frameSwitch;
@property(nonatomic, strong) UISwitch *pairSwitch;
@property(nonatomic, strong) UISwitch *longSwitch;
@property(nonatomic, strong) UISwitch *editSwitch;
@property(nonatomic, strong) UISwitch *pairFrameSwitch;
@property(nonatomic, strong) UISwitch *recSwitch;
@property(nonatomic, strong) UISwitch *askSwitch;
@property(nonatomic, strong) UISwitch *bgmMuteSwitch;
@property(nonatomic, strong) UISwitch *watermarkSwitch;
@property(nonatomic, strong) UISwitch *frameNoKeepSwitch;
@property(nonatomic, strong) UIView *brandHeader;
@end

@implementation ScreenshotToolsSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"截图工具";
    if (!STSelectedFrame()) STSetSelectedFrame(ST_BUILTIN_ID, NULL);
    self.masterSwitch = [self makeSwitch:@"插件开启功能"];
    self.frameNoKeepSwitch = [self makeSwitch:@"套壳后不保留原图"];
    self.frameSwitch = [self makeSwitch:@"套壳"];
    self.pairSwitch = [self makeSwitch:@"左右拼图"];
    self.longSwitch = [self makeSwitch:@"长截图"];
    self.editSwitch = [self makeSwitch:@"图片编辑"];
    self.pairFrameSwitch = [self makeSwitch:@"拼图套壳"];
    self.recSwitch = [self makeSwitch:@"录屏套壳"];
    self.askSwitch = [self makeSwitch:@"录屏套壳询问 BGM"];
    self.bgmMuteSwitch = [self makeSwitch:@"导入 BGM 不保留原视频音频"];
    self.watermarkSwitch = [self makeSwitch:@"启用水印"];
    UITableView *table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.dataSource = self;
    table.delegate = self;
    table.rowHeight = UITableViewAutomaticDimension;
    table.estimatedRowHeight = 52;
    table.scrollEnabled = YES;
    table.alwaysBounceVertical = YES;
    table.canCancelContentTouches = YES;
    table.delaysContentTouches = NO;
    table.contentInset = UIEdgeInsetsMake(0, 0, 36, 0);
    table.scrollIndicatorInsets = UIEdgeInsetsMake(0, 0, 36, 0);
    if (@available(iOS 11.0, *)) table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    self.toolsTable = table;
    [self.view addSubview:table];
    table.tableHeaderView = [self makeBrandHeader];
    [self refreshSwitches];
}

- (UIImage *)brandIcon {
    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    UIImage *image = [UIImage imageNamed:@"icon@3x.png" inBundle:bundle compatibleWithTraitCollection:nil];
    if (!image) image = [UIImage imageNamed:@"icon@2x.png" inBundle:bundle compatibleWithTraitCollection:nil];
    if (!image) image = STIconNamedSized(@"frame", 26.0);
    return image;
}

- (UIView *)makeBrandHeader {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, MAX(self.view.bounds.size.width, UIScreen.mainScreen.bounds.size.width), 128)];
    header.backgroundColor = UIColor.clearColor;
    self.brandHeader = header;
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 14;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:row];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[self brandIcon]];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.layer.cornerRadius = 16;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.clipsToBounds = YES;
    icon.layer.shadowColor = UIColor.blackColor.CGColor;
    icon.layer.shadowOpacity = 0.18;
    icon.layer.shadowRadius = 10;
    icon.layer.shadowOffset = CGSizeMake(0, 4);
    [icon.widthAnchor constraintEqualToConstant:66].active = YES;
    [icon.heightAnchor constraintEqualToConstant:66].active = YES;
    [row addArrangedSubview:icon];

    UIStackView *text = [[UIStackView alloc] init];
    text.axis = UILayoutConstraintAxisVertical;
    text.alignment = UIStackViewAlignmentLeading;
    text.spacing = 3;
    UILabel *title = [[UILabel alloc] init];
    title.text = @"截图工具";
    title.font = [UIFont systemFontOfSize:23 weight:UIFontWeightHeavy];
    title.textColor = UIColor.labelColor;
    [text addArrangedSubview:title];
    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.text = @"作者：Ntonia";
    subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    subtitle.textColor = UIColor.secondaryLabelColor;
    subtitle.numberOfLines = 1;
    subtitle.adjustsFontSizeToFitWidth = YES;
    [text addArrangedSubview:subtitle];
    NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.9.0";
    UILabel *badge = [[UILabel alloc] init];
    badge.text = [NSString stringWithFormat:@"  v%@ · 精修版  ", version];
    badge.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    badge.textColor = UIColor.systemBlueColor;
    badge.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.12];
    badge.layer.cornerRadius = 7;
    badge.clipsToBounds = YES;
    [text addArrangedSubview:badge];
    [row addArrangedSubview:text];

    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20],
        [row.trailingAnchor constraintLessThanOrEqualToAnchor:header.trailingAnchor constant:-20],
        [row.centerYAnchor constraintEqualToAnchor:header.centerYAnchor constant:2]
    ]];
    return header;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat targetWidth = self.toolsTable.bounds.size.width;
    UIView *header = self.toolsTable.tableHeaderView;
    if (header && fabs(header.frame.size.width - targetWidth) > 0.5) {
        CGRect frame = header.frame; frame.size.width = targetWidth; header.frame = frame;
        self.toolsTable.tableHeaderView = header;
    }
}
- (UISwitch *)makeSwitch:(NSString *)label {
    UISwitch *toggle = [UISwitch new];
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    return toggle;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshSwitches];
}
- (void)refreshSwitches {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.masterSwitch.on = STMasterEnabled();
    self.frameNoKeepSwitch.on = STFlag(ST_FRAME_NO_KEEP_ORIGINAL_KEY, NO);
    self.frameSwitch.on = STRawEnabled(ST_FRAME_KEY);
    self.pairSwitch.on = STRawEnabled(ST_PAIR_KEY);
    self.longSwitch.on = STRawEnabled(ST_LONG_KEY);
    self.editSwitch.on = STRawEnabled(ST_EDIT_KEY);
    self.pairFrameSwitch.on = STRawEnabled(ST_PAIR_FRAME_KEY);
    self.recSwitch.on = STRawEnabled(ST_REC_KEY);
    self.askSwitch.on = STRawEnabled(ST_REC_ASK_KEY);
    self.bgmMuteSwitch.on = STFlag(ST_REC_BGM_MUTE_KEY, NO);
    self.watermarkSwitch.on = STFlag(ST_WATERMARK_ENABLED_KEY, NO);
    [self.toolsTable reloadData];
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_FRAME_KEY;
    if (sender == self.masterSwitch) key = ST_MASTER_KEY;
    else if (sender == self.frameNoKeepSwitch) key = ST_FRAME_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.pairSwitch) key = ST_PAIR_KEY;
    else if (sender == self.longSwitch) key = ST_LONG_KEY;
    else if (sender == self.editSwitch) key = ST_EDIT_KEY;
    else if (sender == self.pairFrameSwitch) key = ST_PAIR_FRAME_KEY;
    else if (sender == self.recSwitch) key = ST_REC_KEY;
    else if (sender == self.askSwitch) key = ST_REC_ASK_KEY;
    else if (sender == self.bgmMuteSwitch) key = ST_REC_BGM_MUTE_KEY;
    else if (sender == self.watermarkSwitch) key = ST_WATERMARK_ENABLED_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 7; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return 1;
    if (section == 2) return 2;
    if (section == 3) return 1;
    if (section == 4) return 3;
    if (section == 5) return 8;
    return 2;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"插件";
    if (section == 1) return @"按键功能";
    if (section == 2) return @"按键外观";
    if (section == 3) return @"套壳素材";
    if (section == 4) return @"录屏套壳";
    if (section == 5) return @"水印";
    return @"其他";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return @"关闭后隐藏截图预览旁的所有按键，并停用长截图、图片编辑与录屏套壳。\n「套壳后不保留原图」：默认关闭时套壳后保留原截图；开启后套壳保存完成会自动删除本次原截图（不询问）。\n「询问功能」：统一管理录屏 BGM 询问、长截图/左右拼图保存后是否询问删除原图。";
    if (section == 1)
        return @"选择显示哪些按键；「拼图套壳」开启后左右拼图会先给每张截图套壳（内置/自定义当前素材）再并排；「按键排序」可拖动调整预览按键顺序。";
    if (section == 2)
        return @"调整截图预览旁按键的位置（水平/垂直位置）、按键背景颜色、不透明度、大小与弹出动画。";
    if (section == 3)
        return @"点「套壳选择」进入素材库：选择/导入套壳素材，导入 PNG + CFG，从相册或文件选 PNG 手动定位并生成/导出 CFG。";
    if (section == 4)
        return @"录屏结束后才会处理视频：按当前套壳素材的 PNG + CFG 四点给录屏套壳并保存到照片。默认保留原视频音频并与 BGM 混合，打开「导入 BGM 不保留原视频音频」则只用 BGM。「导入 BGM」可一次多选、重复导入会一直保留全部曲目；是否在套壳前询问选择 BGM 已移到「插件 → 询问功能」。";
    if (section == 5)
        return @"选择一张照片作为水印（自动缩小为最长边 1200 像素的 PNG）。「水印模式」决定先加水印再套壳（水印只在手机屏幕区域内），或先套壳再覆盖整张成图（包括手机壳边框）。「水印混合模式」支持 正常 / 叠加 / 滤色 / 柔光 / 高斯模糊（模糊强度用最后一个滑杆调节），可配合水印位置（居中/四角）、大小与不透明度。套壳、左右拼图、长截图和录屏套壳都会应用水印。";
    return @"所有开关与外观设置即时生效。重置设置不会删除已导入的套壳素材、BGM 与水印照片。";
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0 && path.row == 2) {
        STAskSettingsController *ask = [[STAskSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:ask animated:YES];
    } else if (path.section == 1 && path.row == 0) {
        STKeyFeaturesController *features = [[STKeyFeaturesController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:features animated:YES];
    } else if (path.section == 2 && path.row == 0) {
        STOverlayStyleController *style = [[STOverlayStyleController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:style animated:YES];
    } else if (path.section == 2 && path.row == 1) {
        [self showOverlayAnimationChooser];
    } else if (path.section == 3 && path.row == 0) {
        STFrameLibraryController *library = [[STFrameLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if (path.section == 4 && path.row == 2) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:NO];
        picker.delegate = self;
        picker.allowsMultipleSelection = YES;
        [self presentViewController:picker animated:YES completion:nil];
    } else if (path.section == 5 && path.row == 1) {
        [self showWatermarkModeChooser];
    } else if (path.section == 5 && path.row == 2) {
        [self showWatermarkBlendChooser];
    } else if (path.section == 5 && path.row == 3) {
        [self showWatermarkPositionChooser];
    } else if (path.section == 5 && path.row == 4) {
        [self pickWatermarkPhoto];
    } else if (path.section == 6 && path.row == 0) {
        [self confirmResetSettings];
    } else if (path.section == 6 && path.row == 1) {
        [self showAbout];
    }
}

- (void)showWatermarkModeChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"水印模式" message:nil preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STWatermarkModeValue();
    for (NSInteger mode = STWatermarkModeBeforeFrame; mode <= STWatermarkModeAfterFrame; mode++) {
        NSString *title = [NSString stringWithFormat:@"%@%@", mode == current ? @"✓ " : @"", STWatermarkModeTitle(mode)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_WATERMARK_MODE_KEY, (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.toolsTable reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showWatermarkBlendChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"水印混合模式" message:@"高斯模糊模式会使用下方「高斯模糊强度」滑杆。" preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STWatermarkBlendModeValue();
    for (NSInteger mode = STWatermarkBlendNormal; mode <= STWatermarkBlendBlur; mode++) {
        NSString *title = [NSString stringWithFormat:@"%@%@", mode == current ? @"✓ " : @"", STWatermarkBlendModeTitle(mode)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_WATERMARK_BLEND_KEY, (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.toolsTable reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showWatermarkPositionChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"水印位置" message:nil preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STWatermarkPositionValue();
    for (NSInteger pos = STWatermarkPositionCenter; pos <= STWatermarkPositionBottomRight; pos++) {
        NSString *title = [NSString stringWithFormat:@"%@%@", pos == current ? @"✓ " : @"", STWatermarkPositionTitle(pos)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_WATERMARK_POSITION_KEY, (__bridge CFPropertyListRef)@(pos), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.toolsTable reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pickWatermarkPhoto {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = [PHPickerFilter imagesFilter];
    config.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!results.count) return;
    NSItemProvider *provider = results.firstObject.itemProvider;
    __weak typeof(self) weakSelf = self;
    [provider loadDataRepresentationForTypeIdentifier:UTTypeImage.identifier completionHandler:^(NSData *data, NSError *error) {
        if (data.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf saveWatermarkImageData:data]; });
            return;
        }
        if ([provider canLoadObjectOfClass:UIImage.class]) {
            [provider loadObjectOfClass:UIImage.class completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *loadError) {
                UIImage *image = [object isKindOfClass:UIImage.class] ? object : nil;
                NSData *png = image ? UIImagePNGRepresentation(image) : nil;
                dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf saveWatermarkImageData:png]; });
            }];
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf saveWatermarkImageData:nil]; });
    }];
}

- (void)saveWatermarkImageData:(NSData *)data {
    UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
    if (!image || !image.CGImage) { [self showMessage:@"读取水印照片失败，请重试。"]; return; }
    CGImageRef cg = image.CGImage;
    CGFloat w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w <= 0 || h <= 0) { [self showMessage:@"水印照片尺寸无效。"]; return; }
    CGFloat maxSide = 1200.0;
    CGFloat scale = MIN(1.0, maxSide / MAX(w, h));
    CGSize target = CGSizeMake(MAX(1.0, round(w * scale)), MAX(1.0, round(h * scale)));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = NO;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    // drawInRect respects UIImage.imageOrientation, so photos picked from the
    // album (HEIC with an orientation tag) are baked upright into the PNG.
    image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
    NSData *png = UIImagePNGRepresentation(image);
    NSString *path = STWatermarkPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = png.length && [png writeToFile:path atomically:YES];
    if (!ok) { [self showMessage:@"保存水印照片失败，请重试。"]; return; }
    CFPreferencesSetAppValue(ST_WATERMARK_ENABLED_KEY, kCFBooleanTrue, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self refreshSwitches];
    [self showMessage:@"水印照片已保存。"];
}

- (UISlider *)watermarkSliderMin:(CGFloat)min max:(CGFloat)max value:(CGFloat)value tag:(NSInteger)tag {
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 130, 32)];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    slider.tag = tag;
    [slider addTarget:self action:@selector(watermarkSliderChanged:) forControlEvents:UIControlEventValueChanged];
    return slider;
}

- (void)watermarkSliderChanged:(UISlider *)slider {
    CGFloat value = slider.value;
    CFStringRef key = slider.tag == 0 ? ST_WATERMARK_SCALE_KEY :
                       slider.tag == 1 ? ST_WATERMARK_OPACITY_KEY : ST_WATERMARK_BLUR_KEY;
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(value), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel) {
        valueLabel.text = slider.tag == 2 ? [NSString stringWithFormat:@"%d", (int)round(value)]
                                          : [NSString stringWithFormat:@"%d%%", (int)round(value * 100)];
    }
}

- (void)showOverlayAnimationChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"按键弹出动画" message:@"截图预览稳定后，按排序依次显示悬浮按键。" preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STOverlayAnimationStyleValue();
    for (NSInteger style = STOverlayAnimationSpringRight; style <= STOverlayAnimationWave; style++) {
        NSString *title = [NSString stringWithFormat:@"%@%@", style == current ? @"✓ " : @"", STOverlayAnimationStyleTitle(style)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_OVERLAY_ANIM_KEY, (__bridge CFPropertyListRef)@(style), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.toolsTable reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmResetSettings {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"恢复默认设置" message:@"将重置所有开关、按键外观与按键顺序等设置；已导入的套壳素材和 BGM 不会被删除。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        CFStringRef keys[] = {
            ST_MASTER_KEY, ST_FRAME_KEY, ST_PAIR_KEY, ST_LONG_KEY, ST_EDIT_KEY, ST_PAIR_FRAME_KEY,
            ST_REC_KEY, ST_REC_ASK_KEY, ST_REC_BGM_MUTE_KEY,
            ST_BUTTON_ORDER_KEY, ST_OVERLAY_X_KEY, ST_OVERLAY_Y_KEY, ST_OVERLAY_BG_KEY, ST_OVERLAY_ALPHA_KEY,
            ST_OVERLAY_SCALE_KEY, ST_OVERLAY_ANIM_KEY, ST_FRAME_NO_KEEP_ORIGINAL_KEY,
            ST_WATERMARK_ENABLED_KEY, ST_WATERMARK_MODE_KEY, ST_WATERMARK_OPACITY_KEY, ST_WATERMARK_SCALE_KEY,
            ST_WATERMARK_BLEND_KEY, ST_WATERMARK_BLUR_KEY, ST_WATERMARK_POSITION_KEY, ST_ASK_DELETE_ORIGINAL_KEY
        };
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            CFPreferencesSetAppValue(keys[i], NULL, ST_DOMAIN);
        }
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
        [self refreshSwitches];
        [self showMessage:@"已恢复默认设置。"];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showAbout {
    NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.9.0";
    NSString *message = [NSString stringWithFormat:
        @"版本 %@ · 精修版\n\n"
        @"截图预览旁快捷按键：套壳、编辑、长截图、左右拼图。\n"
        @"图片编辑器：箭头（可编号）、涂鸦（形状识别）、打码、方框、高亮、文字、撤销/重做、复制、一键套壳。\n"
        @"录屏套壳：GPU 加速合成，显示紧凑液态流光进度提示。\n\n"
        @"在 设置 → 截图工具 中可自由开关功能与调整外观。", version];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (!urls.count) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *folder = STBGMFolder();
    NSError *error = nil;
    [fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSUInteger imported = 0;
    for (NSURL *url in urls) {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSString *name = url.lastPathComponent.length ? url.lastPathComponent : [NSString stringWithFormat:@"bgm_%@.m4a", NSUUID.UUID.UUIDString];
        NSURL *destination = [folder URLByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:destination.path]) {
            NSString *base = name.stringByDeletingPathExtension;
            NSString *ext = name.pathExtension;
            NSString *unique = [NSString stringWithFormat:@"%@_%@%@", base, NSUUID.UUID.UUIDString, ext.length ? [@"." stringByAppendingString:ext] : @""];
            destination = [folder URLByAppendingPathComponent:unique];
        }
        BOOL ok = [fm copyItemAtURL:url toURL:destination error:&error];
        if (!ok) {
            NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
            if (data.length && data.length <= 128 * 1024 * 1024) ok = [data writeToURL:destination options:NSDataWritingAtomic error:&error];
        }
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (ok) imported++;
    }
    if (!imported) [self showMessage:@"导入 BGM 失败，请确认是本地音频文件。"];
    else STPost(ST_CHANGED);
    [self.toolsTable reloadData];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
}
- (NSString *)orderSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ORDER_KEY, ST_DOMAIN));
    NSArray *order = [stored isKindOfClass:NSArray.class] ? stored : @[@"frame", @"edit", @"long", @"pair"];
    NSDictionary *names = @{@"frame": @"套壳", @"edit": @"编辑", @"long": @"长截图", @"pair": @"左右拼图"};
    NSMutableArray *parts = [NSMutableArray array];
    for (id key in order) if (names[key]) [parts addObject:names[key]];
    return [parts componentsJoinedByString:@" › "];
}
- (NSString *)askFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (STRawEnabled(ST_REC_ASK_KEY)) [parts addObject:@"询问 BGM"];
    if (STFlag(ST_ASK_DELETE_ORIGINAL_KEY, YES)) [parts addObject:@"询问删除原图"];
    return parts.count ? [parts componentsJoinedByString:@" · "] : @"全部关闭";
}
- (NSString *)keyFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *on = [NSMutableArray array];
    if (STRawEnabled(ST_FRAME_KEY)) [on addObject:@"套壳"];
    if (STRawEnabled(ST_PAIR_KEY)) [on addObject:@"左右拼图"];
    if (STRawEnabled(ST_LONG_KEY)) [on addObject:@"长截图"];
    if (STRawEnabled(ST_EDIT_KEY)) [on addObject:@"图片编辑"];
    if (STRawEnabled(ST_PAIR_FRAME_KEY)) [on addObject:@"拼图套壳"];
    if (!on.count) return @"全部关闭";
    return [on componentsJoinedByString:@" · "];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 0 && path.row == 2) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"询问功能";
        content.image = STIconNamedSized(@"question", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        content.secondaryText = [self askFeatureSummary];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 1 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键功能";
        content.image = STIconNamedSized(@"keys", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        content.secondaryText = [self keyFeatureSummary];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 2 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键位置与背景";
        content.image = STIconNamedSized(@"tuning", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        content.secondaryText = @"位置 · 背景";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 2 && path.row == 1) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键动画";
        content.image = STIconNamedSized(@"progress", 26.0);
        content.imageProperties.tintColor = UIColor.systemPurpleColor;
        content.secondaryText = STOverlayAnimationStyleTitle(STOverlayAnimationStyleValue());
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 3 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"套壳选择";
        content.image = STIconNamedSized(@"gallery", 26.0);
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        NSString *uid = STSelectedFrame();
        BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
        NSData *text = uid && !builtin ? STReadFile([STFrameFolder(uid) URLByAppendingPathComponent:@"name.txt"], 1024) : nil;
        content.secondaryText = !uid ? @"请点选素材" : builtin ? @"内置极窄边框" :
            ([[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] ?: @"自定义");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 5) {
        if (path.row == 1 || path.row == 2 || path.row == 3) {
            UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
            if (path.row == 1) {
                content.text = @"水印模式";
                content.image = STIconNamedSized(@"watermarkMode", 26.0);
                content.imageProperties.tintColor = UIColor.systemOrangeColor;
                content.secondaryText = STWatermarkModeTitle(STWatermarkModeValue());
            } else if (path.row == 2) {
                content.text = @"水印混合模式";
                content.image = STIconNamedSized(@"watermarkBlend", 26.0);
                content.imageProperties.tintColor = UIColor.systemBlueColor;
                content.secondaryText = STWatermarkBlendModeTitle(STWatermarkBlendModeValue());
            } else {
                content.text = @"水印位置";
                content.image = STIconNamedSized(@"watermarkPosition", 26.0);
                content.imageProperties.tintColor = UIColor.systemGreenColor;
                content.secondaryText = STWatermarkPositionTitle(STWatermarkPositionValue());
            }
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.contentConfiguration = content;
            return cell;
        }
        if (path.row == 4) {
            UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
            content.text = @"选择水印照片";
            content.image = STIconNamedSized(@"watermarkPhoto", 26.0);
            content.imageProperties.tintColor = UIColor.systemPinkColor;
            content.secondaryText = [[NSFileManager defaultManager] fileExistsAtPath:STWatermarkPath()] ? @"已选择（点按更换）" : @"未选择";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.contentConfiguration = content;
            return cell;
        }
        if (path.row >= 5) {
            UIListContentConfiguration *content = [cell defaultContentConfiguration];
            BOOL isScale = path.row == 5, isOpacity = path.row == 6;
            content.text = isScale ? @"水印大小" : (isOpacity ? @"水印不透明度" : @"高斯模糊强度");
            content.image = STIconNamedSized(isScale ? @"watermarkSize" : (isOpacity ? @"watermarkOpacity" : @"watermarkBlur"), 26.0);
            content.imageProperties.tintColor = isScale ? UIColor.systemTealColor : (isOpacity ? UIColor.systemPurpleColor : UIColor.systemIndigoColor);
            UISlider *slider = nil;
            if (isScale) {
                slider = [self watermarkSliderMin:0.10 max:1.0 value:STWatermarkScaleValue() tag:0];
            } else if (isOpacity) {
                slider = [self watermarkSliderMin:0.05 max:1.0 value:STWatermarkOpacityValue() tag:1];
            } else {
                slider = [self watermarkSliderMin:0.0 max:100.0 value:STWatermarkBlurValue() tag:2];
            }
            UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 32)];
            [box addSubview:slider];
            UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(134, 0, 46, 32)];
            valueLabel.tag = 900;
            valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
            valueLabel.textColor = UIColor.secondaryLabelColor;
            valueLabel.textAlignment = NSTextAlignmentRight;
            valueLabel.text = path.row == 7 ? [NSString stringWithFormat:@"%d", (int)round(slider.value)]
                                            : [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
            [box addSubview:valueLabel];
            cell.contentConfiguration = content;
            cell.accessoryView = box;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"启用水印";
        content.image = STIconNamedSized(@"watermark", 26.0);
        content.imageProperties.tintColor = UIColor.systemPinkColor;
        cell.contentConfiguration = content;
        cell.accessoryView = self.watermarkSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.section == 6) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        if (path.row == 0) {
            content.text = @"恢复默认设置";
            content.image = STIconNamedSized(@"reset", 26.0);
            content.imageProperties.tintColor = UIColor.systemRedColor;
            content.textProperties.color = UIColor.systemRedColor;
        } else {
            content.text = @"关于截图工具";
            content.image = STIconNamedSized(@"info", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.9.0";
            content.secondaryText = [@"v" stringByAppendingString:version];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 4 && path.row == 2) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"导入 BGM";
        content.image = STIconNamedSized(@"music", 26.0);
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        NSArray<NSURL *> *bgms = STBGMURLs();
        content.secondaryText = bgms.count ? [NSString stringWithFormat:@"已导入 %lu 首 · %@", (unsigned long)bgms.count, bgms.firstObject.lastPathComponent] : @"未导入（可多选）";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 1 && path.row == 5) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键排序";
        content.image = STIconNamedSized(@"sort", 26.0);
        content.imageProperties.tintColor = UIColor.systemGrayColor;
        content.secondaryText = [self orderSummary];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (path.section == 0) {
        if (path.row == 1) {
            content.text = @"套壳后不保留原图";
            content.image = STIconNamedSized(@"danger", 26.0);
        } else {
            content.text = @"插件开启功能";
            content.image = STIconNamedSized(@"power", 26.0);
            cell.accessoryView = self.masterSwitch;
        }
        if (path.row == 1) cell.accessoryView = self.frameNoKeepSwitch;
    } else if (path.section == 1) {
        if (path.row == 0) {
            content.text = @"显示套壳按键";
            content.image = STIconNamedSized(@"frame", 26.0);
            cell.accessoryView = self.frameSwitch;
        } else if (path.row == 1) {
            content.text = @"显示左右拼图按键";
            content.image = STIconNamedSized(@"pair", 26.0);
            cell.accessoryView = self.pairSwitch;
        } else if (path.row == 2) {
            content.text = @"显示长截图按键";
            content.image = STIconNamedSized(@"long", 26.0);
            cell.accessoryView = self.longSwitch;
        } else if (path.row == 3) {
            content.text = @"显示图片编辑按键";
            content.image = STIconNamedSized(@"edit", 26.0);
            cell.accessoryView = self.editSwitch;
        } else {
            content.text = @"拼图套壳";
            content.image = STIconNamedSized(@"pairframe", 26.0);
            cell.accessoryView = self.pairFrameSwitch;
        }
    } else {
        if (path.row == 0) {
            content.text = @"启用录屏套壳";
            content.image = STIconNamedSized(@"record", 26.0);
            cell.accessoryView = self.recSwitch;
        } else {
            content.text = @"导入 BGM 不保留原视频音频";
            content.image = STIconNamedSized(@"volumeoff", 26.0);
            cell.accessoryView = self.bgmMuteSwitch;
        }
    }
    if (path.section == 0) {
        content.imageProperties.tintColor = path.row == 1 ? UIColor.systemOrangeColor : UIColor.systemBlueColor;
    } else if (path.section == 1) {
        NSArray<UIColor *> *colors = @[UIColor.systemIndigoColor, UIColor.systemPurpleColor, UIColor.systemTealColor,
                                       UIColor.systemOrangeColor, UIColor.systemPinkColor, UIColor.systemGrayColor];
        if (path.row < (NSInteger)colors.count) content.imageProperties.tintColor = colors[(NSUInteger)path.row];
    } else if (path.section == 4) {
        NSArray<UIColor *> *colors = @[UIColor.systemRedColor, UIColor.systemOrangeColor, UIColor.systemGrayColor,
                                       UIColor.systemGreenColor, UIColor.systemTealColor];
        if (path.row < (NSInteger)colors.count) content.imageProperties.tintColor = colors[(NSUInteger)path.row];
    }
    cell.contentConfiguration = content;
    return cell;
}
@end


@implementation STKeyFeaturesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.frameSwitch = [self makeSwitch:@"显示套壳按键"];
    self.pairSwitch = [self makeSwitch:@"显示左右拼图按键"];
    self.longSwitch = [self makeSwitch:@"显示长截图按键"];
    self.editSwitch = [self makeSwitch:@"显示图片编辑按键"];
    self.pairFrameSwitch = [self makeSwitch:@"拼图套壳"];
    [self refreshSwitches];
}
- (UISwitch *)makeSwitch:(NSString *)label {
    UISwitch *toggle = [UISwitch new];
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    return toggle;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshSwitches];
    [self.tableView reloadData];
}
- (void)refreshSwitches {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.frameSwitch.on = STRawEnabled(ST_FRAME_KEY);
    self.pairSwitch.on = STRawEnabled(ST_PAIR_KEY);
    self.longSwitch.on = STRawEnabled(ST_LONG_KEY);
    self.editSwitch.on = STRawEnabled(ST_EDIT_KEY);
    self.pairFrameSwitch.on = STRawEnabled(ST_PAIR_FRAME_KEY);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_FRAME_KEY;
    if (sender == self.pairSwitch) key = ST_PAIR_KEY;
    else if (sender == self.longSwitch) key = ST_LONG_KEY;
    else if (sender == self.editSwitch) key = ST_EDIT_KEY;
    else if (sender == self.pairFrameSwitch) key = ST_PAIR_FRAME_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 6; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return @"选择显示哪些按键；「拼图套壳」开启后左右拼图会先给每张截图套壳（内置/自定义当前素材）再并排；「按键排序」可拖动调整预览按键顺序。";
}
- (NSString *)orderSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ORDER_KEY, ST_DOMAIN));
    NSArray *order = [stored isKindOfClass:NSArray.class] ? stored : @[@"frame", @"edit", @"long", @"pair"];
    NSDictionary *names = @{@"frame": @"套壳", @"edit": @"编辑", @"long": @"长截图", @"pair": @"左右拼图"};
    NSMutableArray *parts = [NSMutableArray array];
    for (id key in order) if (names[key]) [parts addObject:names[key]];
    return [parts componentsJoinedByString:@" › "];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    NSArray<NSString *> *titles = @[@"显示套壳按键", @"显示左右拼图按键", @"显示长截图按键", @"显示图片编辑按键", @"拼图套壳"];
    NSArray<NSString *> *icons = @[@"frame", @"pair", @"long", @"edit", @"pairframe"];
    NSArray<UIColor *> *colors = @[UIColor.systemIndigoColor, UIColor.systemPurpleColor, UIColor.systemTealColor,
                                   UIColor.systemOrangeColor, UIColor.systemPinkColor];
    if (path.row < 5) {
        content.text = titles[(NSUInteger)path.row];
        content.image = STIconNamedSized(icons[(NSUInteger)path.row], 26.0);
        content.imageProperties.tintColor = colors[(NSUInteger)path.row];
        UISwitch *toggle = path.row == 0 ? self.frameSwitch : path.row == 1 ? self.pairSwitch : path.row == 2 ? self.longSwitch : path.row == 3 ? self.editSwitch : self.pairFrameSwitch;
        cell.contentConfiguration = content;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = toggle;
        return cell;
    }
    content.text = @"按键排序";
    content.image = STIconNamedSized(@"sort", 26.0);
    content.imageProperties.tintColor = UIColor.systemGrayColor;
    content.secondaryText = [self orderSummary];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 5) {
        STButtonOrderController *order = [[STButtonOrderController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:order animated:YES];
    }
}
@end


@implementation STAskSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"询问功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.askBGMSwitch = [self makeSwitch:@"套壳时询问 BGM"];
    self.askDeleteSwitch = [self makeSwitch:@"询问删除原图"];
    [self refreshSwitches];
}
- (UISwitch *)makeSwitch:(NSString *)label {
    UISwitch *toggle = [UISwitch new];
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    return toggle;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshSwitches];
    [self.tableView reloadData];
}
- (void)refreshSwitches {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.askBGMSwitch.on = STRawEnabled(ST_REC_ASK_KEY);
    self.askDeleteSwitch.on = STFlag(ST_ASK_DELETE_ORIGINAL_KEY, YES);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = sender == self.askBGMSwitch ? ST_REC_ASK_KEY : ST_ASK_DELETE_ORIGINAL_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 2; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return @"「套壳时询问 BGM」：录屏结束后先弹出 BGM 选择卡片，选择后开始套壳（30 秒无人应答自动按保留原声继续）。\n「询问删除原图」：长截图或左右拼图保存成功后，弹出「是否删除本次使用的 N 张原截图？」询问；关闭后保存成功不再询问、默认保留原图。";
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        content.text = @"套壳时询问 BGM";
        content.image = STIconNamedSized(@"music", 26.0);
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        cell.accessoryView = self.askBGMSwitch;
    } else {
        content.text = @"询问删除原图";
        content.image = STIconNamedSized(@"danger", 26.0);
        content.imageProperties.tintColor = UIColor.systemRedColor;
        cell.accessoryView = self.askDeleteSwitch;
    }
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
@end
