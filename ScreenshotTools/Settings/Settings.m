#import <Preferences/PSViewController.h>
#import "../STIcons.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import "WatermarkZip.h"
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
@property(nonatomic, strong) UISwitch *askFrameDeleteSwitch;
@property(nonatomic, strong) UISwitch *askPairDeleteSwitch;
@property(nonatomic, strong) UISwitch *askLongDeleteSwitch;
@property(nonatomic, strong) UISwitch *askEditDeleteSwitch;
@end

@interface STKeepOriginalSettingsController : UITableViewController
@property(nonatomic, strong) UISwitch *frameNoKeepSwitch;
@property(nonatomic, strong) UISwitch *pairNoKeepSwitch;
@property(nonatomic, strong) UISwitch *longNoKeepSwitch;
@property(nonatomic, strong) UISwitch *editNoKeepSwitch;
@property(nonatomic, strong) UISwitch *recNoKeepVideoSwitch;
@end

@interface STFrameSettingsController : UITableViewController <UIDocumentPickerDelegate>
@property(nonatomic, strong) UISwitch *recSwitch;
@property(nonatomic, strong) UISwitch *bgmMuteSwitch;
@end

@interface STWatermarkSettingsController : UITableViewController <PHPickerViewControllerDelegate>
@property(nonatomic, strong) UISwitch *watermarkSwitch;
@end

@interface STWatermarkLibraryController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate, PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@end

@interface ScreenshotToolsSettingsController : PSViewController <UITableViewDataSource, UITableViewDelegate>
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
@property(nonatomic, strong) UISwitch *pairNoKeepSwitch;
@property(nonatomic, strong) UISwitch *longNoKeepSwitch;
@property(nonatomic, strong) UISwitch *editNoKeepSwitch;
@property(nonatomic, strong) UISwitch *recNoKeepVideoSwitch;
@property(nonatomic, strong) UIView *brandHeader;
@end

@implementation ScreenshotToolsSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"截图工具";
    if (!STSelectedFrame()) STSetSelectedFrame(ST_BUILTIN_ID, NULL);
    self.masterSwitch = [self makeSwitch:@"插件开关"];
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
    // Compact centered header: icon / title / author+version on one line.
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, MAX(self.view.bounds.size.width, UIScreen.mainScreen.bounds.size.width), 126)];
    header.backgroundColor = UIColor.clearColor;
    self.brandHeader = header;
    UIStackView *col = [[UIStackView alloc] init];
    col.axis = UILayoutConstraintAxisVertical;
    col.alignment = UIStackViewAlignmentCenter;
    col.spacing = 2;
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:col];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[self brandIcon]];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.layer.cornerRadius = 15;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.clipsToBounds = YES;
    icon.layer.shadowColor = UIColor.blackColor.CGColor;
    icon.layer.shadowOpacity = 0.18;
    icon.layer.shadowRadius = 8;
    icon.layer.shadowOffset = CGSizeMake(0, 3);
    [icon.widthAnchor constraintEqualToConstant:56].active = YES;
    [icon.heightAnchor constraintEqualToConstant:56].active = YES;
    [col addArrangedSubview:icon];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"截图工具";
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightHeavy];
    title.textColor = UIColor.labelColor;
    title.textAlignment = NSTextAlignmentCenter;
    [col addArrangedSubview:title];

    UIStackView *meta = [[UIStackView alloc] init];
    meta.axis = UILayoutConstraintAxisHorizontal;
    meta.alignment = UIStackViewAlignmentCenter;
    meta.spacing = 6;
    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.text = @"作者：Ntonia";
    subtitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    subtitle.textColor = UIColor.secondaryLabelColor;
    [meta addArrangedSubview:subtitle];

    NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.9.0";
    UILabel *badge = [[UILabel alloc] init];
    badge.text = [NSString stringWithFormat:@"v%@ · 精修版", version];
    badge.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightSemibold];
    badge.textColor = UIColor.systemBlueColor;
    badge.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.12];
    badge.layer.cornerRadius = 7;
    badge.clipsToBounds = YES;
    badge.textAlignment = NSTextAlignmentCenter;
    badge.layoutMargins = UIEdgeInsetsMake(2, 7, 2, 7);
    [meta addArrangedSubview:badge];
    [col addArrangedSubview:meta];

    [NSLayoutConstraint activateConstraints:@[
        [col.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [col.centerYAnchor constraintEqualToAnchor:header.centerYAnchor]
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
    [self.toolsTable reloadData];
}
- (void)toggleChanged:(UISwitch *)sender {
    CFPreferencesSetAppValue(ST_MASTER_KEY, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 3; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 1) return 5;
    if (section == 2) return 2;
    return 1;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 1) {
        UIViewController *next = nil;
        if (path.row == 0) next = [[STAskSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 1) next = [[STKeepOriginalSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 2) next = [[STKeyFeaturesController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 3) next = [[STFrameSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 4) next = [[STWatermarkSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        if (next) [self.navigationController pushViewController:next animated:YES];
    } else if (path.section == 2 && path.row == 0) {
        [self confirmResetSettings];
    } else if (path.section == 2 && path.row == 1) {
        [self showAbout];
    }
}
- (void)confirmResetSettings {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"恢复默认设置" message:@"将重置所有开关、按键外观与按键顺序等设置；已导入的套壳素材和 BGM 不会被删除。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        CFStringRef keys[] = {
            ST_MASTER_KEY, ST_FRAME_KEY, ST_PAIR_KEY, ST_LONG_KEY, ST_EDIT_KEY, ST_PAIR_FRAME_KEY,
            ST_REC_KEY, ST_REC_ASK_KEY, ST_REC_BGM_MUTE_KEY,
            ST_BUTTON_ORDER_KEY, ST_OVERLAY_X_KEY, ST_OVERLAY_Y_KEY, ST_OVERLAY_BG_KEY, ST_OVERLAY_ALPHA_KEY,
            ST_OVERLAY_SCALE_KEY, ST_OVERLAY_ANIM_KEY, ST_OVERLAY_TEXT_COLOR_KEY, ST_OVERLAY_TEXT_SCALE_KEY, ST_FRAME_NO_KEEP_ORIGINAL_KEY,
            ST_WATERMARK_ENABLED_KEY, ST_WATERMARK_MODE_KEY, ST_WATERMARK_OPACITY_KEY, ST_WATERMARK_SCALE_KEY,
            ST_WATERMARK_BLEND_KEY, ST_WATERMARK_BLUR_KEY, ST_WATERMARK_POSITION_KEY, ST_ASK_DELETE_ORIGINAL_KEY,
            ST_ASK_DELETE_FRAME_KEY, ST_ASK_DELETE_PAIR_KEY, ST_ASK_DELETE_LONG_KEY, ST_ASK_DELETE_EDIT_KEY,
            ST_PAIR_NO_KEEP_ORIGINAL_KEY, ST_LONG_NO_KEEP_ORIGINAL_KEY, ST_EDIT_NO_KEEP_ORIGINAL_KEY, ST_REC_NO_KEEP_VIDEO_KEY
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
- (NSString *)askFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (STRawEnabled(ST_REC_ASK_KEY)) [parts addObject:@"询问 BGM"];
    if (STAskDeleteOption(ST_ASK_DELETE_FRAME_KEY) || STAskDeleteOption(ST_ASK_DELETE_PAIR_KEY) ||
        STAskDeleteOption(ST_ASK_DELETE_LONG_KEY) || STAskDeleteOption(ST_ASK_DELETE_EDIT_KEY)) [parts addObject:@"询问删除原图"];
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
- (NSString *)frameFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *uid = STSelectedFrame();
    BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
    NSString *name = !uid ? @"未选择" : builtin ? @"内置极窄边框" : @"自定义";
    if (!builtin && uid) {
        NSData *text = STReadFile([STFrameFolder(uid) URLByAppendingPathComponent:@"name.txt"], 1024);
        if (text.length) name = [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] ?: name;
    }
    NSString *rec = STRawEnabled(ST_REC_KEY) ? @"录屏套壳开启" : @"录屏套壳关闭";
    return [NSString stringWithFormat:@"%@ · %@", name, rec];
}
- (NSString *)keepFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *on = [NSMutableArray array];
    if (STFlag(ST_FRAME_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"套壳"];
    if (STFlag(ST_PAIR_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"拼接"];
    if (STFlag(ST_LONG_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"长截图"];
    if (STFlag(ST_EDIT_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"图片编辑"];
    if (STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO)) [on addObject:@"录屏套壳"];
    return on.count ? [on componentsJoinedByString:@" · "] : @"全部关闭";
}
- (NSString *)watermarkFeatureSummary {
    if (!STFlag(ST_WATERMARK_ENABLED_KEY, NO)) return @"已关闭";
    NSString *mode = STWatermarkModeValue() == STWatermarkModeAfterFrame ? @"套壳后" : @"套壳前";
    return [NSString stringWithFormat:@"%@ · %@", mode, STWatermarkBlendModeTitle(STWatermarkBlendModeValue())];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 0) {
        content.text = @"插件开关";
        content.image = STIconNamedSized(@"power", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        cell.accessoryView = self.masterSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (path.section == 1) {
        if (path.row == 0) {
            content.text = @"询问功能";
            content.image = STIconNamedSized(@"question", 26.0);
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
            content.secondaryText = [self askFeatureSummary];
        } else if (path.row == 1) {
            content.text = @"保留原图功能选项";
            content.image = STIconNamedSized(@"danger", 26.0);
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
            content.secondaryText = [self keepFeatureSummary];
        } else if (path.row == 2) {
            content.text = @"按键功能显示与调整";
            content.image = STIconNamedSized(@"keys", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            content.secondaryText = [self keyFeatureSummary];
        } else if (path.row == 3) {
            content.text = @"套壳功能";
            content.image = STIconNamedSized(@"frame", 26.0);
            content.imageProperties.tintColor = UIColor.systemIndigoColor;
            content.secondaryText = [self frameFeatureSummary];
        } else {
            content.text = @"水印功能";
            content.image = STIconNamedSized(@"watermark", 26.0);
            content.imageProperties.tintColor = UIColor.systemPinkColor;
            content.secondaryText = [self watermarkFeatureSummary];
        }
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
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
    }
    cell.contentConfiguration = content;
    return cell;
}
@end


@implementation STKeyFeaturesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键功能显示与调整";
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
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 7; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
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
    if (path.row < 5) {
        NSArray<NSString *> *titles = @[@"拼图套壳", @"显示套壳按键", @"显示长截图按键", @"显示左右拼图按键", @"显示图片编辑按键"];
        NSArray<NSString *> *icons = @[@"pairframe", @"frame", @"long", @"pair", @"edit"];
        NSArray<UIColor *> *colors = @[UIColor.systemPinkColor, UIColor.systemIndigoColor, UIColor.systemTealColor, UIColor.systemPurpleColor, UIColor.systemOrangeColor];
        NSArray<UISwitch *> *switches = @[self.pairFrameSwitch, self.frameSwitch, self.longSwitch, self.pairSwitch, self.editSwitch];
        content.text = titles[(NSUInteger)path.row];
        content.image = STIconNamedSized(icons[(NSUInteger)path.row], 26.0);
        content.imageProperties.tintColor = colors[(NSUInteger)path.row];
        cell.contentConfiguration = content;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = switches[(NSUInteger)path.row];
        return cell;
    }
    if (path.row == 5) {
        content.text = @"按键排序";
        content.image = STIconNamedSized(@"sort", 26.0);
        content.imageProperties.tintColor = UIColor.systemGrayColor;
        content.secondaryText = [self orderSummary];
    } else {
        content.text = @"按键位置与背景";
        content.image = STIconNamedSized(@"tuning", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        content.secondaryText = @"位置 · 颜色 · 动画";
    }
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 5) {
        STButtonOrderController *order = [[STButtonOrderController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:order animated:YES];
    } else if (path.row == 6) {
        STOverlayStyleController *style = [[STOverlayStyleController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:style animated:YES];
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
    self.askFrameDeleteSwitch = [self makeSwitch:@"套壳询问删除原图"];
    self.askPairDeleteSwitch = [self makeSwitch:@"拼接询问删除原图"];
    self.askLongDeleteSwitch = [self makeSwitch:@"长截图询问删除原图"];
    self.askEditDeleteSwitch = [self makeSwitch:@"图片编辑询问删除原图"];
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
    self.askFrameDeleteSwitch.on = STAskDeleteOption(ST_ASK_DELETE_FRAME_KEY);
    self.askPairDeleteSwitch.on = STAskDeleteOption(ST_ASK_DELETE_PAIR_KEY);
    self.askLongDeleteSwitch.on = STAskDeleteOption(ST_ASK_DELETE_LONG_KEY);
    self.askEditDeleteSwitch.on = STAskDeleteOption(ST_ASK_DELETE_EDIT_KEY);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_REC_ASK_KEY;
    if (sender == self.askFrameDeleteSwitch) key = ST_ASK_DELETE_FRAME_KEY;
    else if (sender == self.askPairDeleteSwitch) key = ST_ASK_DELETE_PAIR_KEY;
    else if (sender == self.askLongDeleteSwitch) key = ST_ASK_DELETE_LONG_KEY;
    else if (sender == self.askEditDeleteSwitch) key = ST_ASK_DELETE_EDIT_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 5; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        content.text = @"套壳时询问 BGM";
        content.image = STIconNamedSized(@"music", 26.0);
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        cell.accessoryView = self.askBGMSwitch;
    } else if (path.row == 1) {
        content.text = @"套壳询问删除原图";
        content.image = STIconNamedSized(@"frame", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        cell.accessoryView = self.askFrameDeleteSwitch;
    } else if (path.row == 2) {
        content.text = @"拼接询问删除原图";
        content.image = STIconNamedSized(@"pair", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        cell.accessoryView = self.askPairDeleteSwitch;
    } else if (path.row == 3) {
        content.text = @"长截图询问删除原图";
        content.image = STIconNamedSized(@"long", 26.0);
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        cell.accessoryView = self.askLongDeleteSwitch;
    } else {
        content.text = @"图片编辑询问删除原图";
        content.image = STIconNamedSized(@"edit", 26.0);
        content.imageProperties.tintColor = UIColor.systemTealColor;
        cell.accessoryView = self.askEditDeleteSwitch;
    }
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
@end


@implementation STKeepOriginalSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"保留原图功能选项";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.frameNoKeepSwitch = [self makeSwitch:@"套壳不保留原图"];
    self.pairNoKeepSwitch = [self makeSwitch:@"拼接不保留原图"];
    self.longNoKeepSwitch = [self makeSwitch:@"长截图不保留原图"];
    self.editNoKeepSwitch = [self makeSwitch:@"图片编辑不保留原图"];
    self.recNoKeepVideoSwitch = [self makeSwitch:@"录屏套壳不保留原视频"];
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
    self.frameNoKeepSwitch.on = STFlag(ST_FRAME_NO_KEEP_ORIGINAL_KEY, NO);
    self.pairNoKeepSwitch.on = STFlag(ST_PAIR_NO_KEEP_ORIGINAL_KEY, NO);
    self.longNoKeepSwitch.on = STFlag(ST_LONG_NO_KEEP_ORIGINAL_KEY, NO);
    self.editNoKeepSwitch.on = STFlag(ST_EDIT_NO_KEEP_ORIGINAL_KEY, NO);
    self.recNoKeepVideoSwitch.on = STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_FRAME_NO_KEEP_ORIGINAL_KEY;
    if (sender == self.pairNoKeepSwitch) key = ST_PAIR_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.longNoKeepSwitch) key = ST_LONG_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.editNoKeepSwitch) key = ST_EDIT_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.recNoKeepVideoSwitch) key = ST_REC_NO_KEEP_VIDEO_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 5; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    NSArray<NSString *> *titles = @[@"套壳不保留原图", @"拼接不保留原图", @"长截图不保留原图", @"图片编辑不保留原图", @"录屏套壳不保留原视频"];
    NSArray<NSString *> *icons = @[@"frame", @"pair", @"long", @"edit", @"record"];
    NSArray<UIColor *> *colors = @[UIColor.systemIndigoColor, UIColor.systemPurpleColor, UIColor.systemTealColor, UIColor.systemOrangeColor, UIColor.systemRedColor];
    NSArray<UISwitch *> *switches = @[self.frameNoKeepSwitch, self.pairNoKeepSwitch, self.longNoKeepSwitch, self.editNoKeepSwitch, self.recNoKeepVideoSwitch];
    NSInteger row = MIN((NSInteger)path.row, (NSInteger)4);
    content.text = titles[(NSUInteger)row];
    content.image = STIconNamedSized(icons[(NSUInteger)row], 26.0);
    content.imageProperties.tintColor = colors[(NSUInteger)row];
    cell.accessoryView = switches[(NSUInteger)row];
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
@end


@implementation STFrameSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"套壳功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.recSwitch = [self makeSwitch:@"启用录屏套壳"];
    self.bgmMuteSwitch = [self makeSwitch:@"导入 BGM 不保留原视频音频"];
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
    self.recSwitch.on = STRawEnabled(ST_REC_KEY);
    self.bgmMuteSwitch.on = STFlag(ST_REC_BGM_MUTE_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = sender == self.recSwitch ? ST_REC_KEY : ST_REC_BGM_MUTE_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return section == 0 ? 1 : 3; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 0) {
        content.text = @"套壳选择";
        content.image = STIconNamedSized(@"gallery", 26.0);
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        NSString *uid = STSelectedFrame();
        BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
        NSData *text = uid && !builtin ? STReadFile([STFrameFolder(uid) URLByAppendingPathComponent:@"name.txt"], 1024) : nil;
        content.secondaryText = !uid ? @"请点选素材" : builtin ? @"内置极窄边框" :
            ([[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] ?: @"自定义");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (path.row == 0) {
        content.text = @"启用录屏套壳";
        content.image = STIconNamedSized(@"record", 26.0);
        content.imageProperties.tintColor = UIColor.systemRedColor;
        cell.accessoryView = self.recSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (path.row == 1) {
        content.text = @"导入 BGM 不保留原视频音频";
        content.image = STIconNamedSized(@"volumeoff", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        cell.accessoryView = self.bgmMuteSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        content.text = @"导入 BGM";
        content.image = STIconNamedSized(@"music", 26.0);
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        NSArray<NSURL *> *bgms = STBGMURLs();
        content.secondaryText = bgms.count ? [NSString stringWithFormat:@"已导入 %lu 首 · %@", (unsigned long)bgms.count, bgms.firstObject.lastPathComponent] : @"未导入（可多选）";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        STFrameLibraryController *library = [[STFrameLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if (path.row == 2) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:NO];
        picker.delegate = self;
        picker.allowsMultipleSelection = YES;
        [self presentViewController:picker animated:YES completion:nil];
    }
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
    [self.tableView reloadData];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
}
@end


@implementation STWatermarkSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"水印功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.watermarkSwitch = [self makeSwitch:@"启用水印"];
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
    self.watermarkSwitch.on = STFlag(ST_WATERMARK_ENABLED_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFPreferencesSetAppValue(ST_WATERMARK_ENABLED_KEY, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 6; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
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
            [self.tableView reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)showWatermarkBlendChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"水印混合模式" message:nil preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STWatermarkBlendModeValue();
    for (NSInteger mode = STWatermarkBlendNormal; mode <= STWatermarkBlendBlur; mode++) {
        NSString *title = [NSString stringWithFormat:@"%@%@", mode == current ? @"✓ " : @"", STWatermarkBlendModeTitle(mode)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_WATERMARK_BLEND_KEY, (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.tableView reloadData];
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
    [self.tableView reloadData];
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
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.row == 0) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"启用水印";
        content.image = STIconNamedSized(@"watermark", 26.0);
        content.imageProperties.tintColor = UIColor.systemPinkColor;
        cell.contentConfiguration = content;
        cell.accessoryView = self.watermarkSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.row == 1 || path.row == 2) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        if (path.row == 1) {
            content.text = @"水印模式";
            content.image = STIconNamedSized(@"watermarkMode", 26.0);
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
            content.secondaryText = STWatermarkModeTitle(STWatermarkModeValue());
        } else {
            content.text = @"水印混合模式";
            content.image = STIconNamedSized(@"watermarkBlend", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            content.secondaryText = STWatermarkBlendModeTitle(STWatermarkBlendModeValue());
        }
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.row == 3 || path.row == 4) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        BOOL isOpacity = path.row == 3;
        content.text = isOpacity ? @"水印不透明度" : @"高斯模糊强度";
        content.image = STIconNamedSized(isOpacity ? @"watermarkOpacity" : @"watermarkBlur", 26.0);
        content.imageProperties.tintColor = isOpacity ? UIColor.systemPurpleColor : UIColor.systemIndigoColor;
        UISlider *slider = isOpacity ? [self watermarkSliderMin:0.0 max:1.0 value:STWatermarkOpacityValue() tag:1]
                                     : [self watermarkSliderMin:0.0 max:100.0 value:STWatermarkBlurValue() tag:2];
        UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 32)];
        [box addSubview:slider];
        UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(134, 0, 46, 32)];
        valueLabel.tag = 900;
        valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        valueLabel.textColor = UIColor.secondaryLabelColor;
        valueLabel.textAlignment = NSTextAlignmentRight;
        valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
        [box addSubview:valueLabel];
        cell.contentConfiguration = content;
        cell.accessoryView = box;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
    content.text = @"选择水印素材";
    content.image = STIconNamedSized(@"watermarkPhoto", 26.0);
    content.imageProperties.tintColor = UIColor.systemPinkColor;
    NSArray<NSString *> *files = STWatermarkLibraryFiles();
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id active = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ACTIVE_KEY, ST_DOMAIN));
    NSString *activeFile = [active isKindOfClass:NSString.class] ? active : nil;
    if (activeFile.length && [files containsObject:activeFile]) {
        content.secondaryText = [NSString stringWithFormat:@"当前：%@ · 共 %lu 个", STWatermarkLibraryDisplayName(activeFile), (unsigned long)files.count];
    } else if (files.count) {
        content.secondaryText = [NSString stringWithFormat:@"共 %lu 个素材", (unsigned long)files.count];
    } else {
        content.secondaryText = @"未选择（点按进入素材库）";
    }
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 1) [self showWatermarkModeChooser];
    else if (path.row == 2) [self showWatermarkBlendChooser];
    else if (path.row == 5) {
        STWatermarkLibraryController *library = [STWatermarkLibraryController new];
        [self.navigationController pushViewController:library animated:YES];
    }
}
@end

// ---------------------------------------------------------------- watermark library
@interface STWatermarkCell : UICollectionViewCell
@property(nonatomic,strong) UIImageView *thumb;
@property(nonatomic,strong) UILabel *caption;
@property(nonatomic,strong) UILabel *checkBadge;
@end

@implementation STWatermarkCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        self.contentView.layer.cornerRadius = 12;
        self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
        self.contentView.clipsToBounds = YES;
        self.thumb = [[UIImageView alloc] init];
        self.thumb.contentMode = UIViewContentModeScaleAspectFit;
        self.thumb.backgroundColor = UIColor.clearColor;
        [self.contentView addSubview:self.thumb];
        self.caption = [[UILabel alloc] init];
        self.caption.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        self.caption.textAlignment = NSTextAlignmentCenter;
        self.caption.textColor = UIColor.labelColor;
        [self.contentView addSubview:self.caption];
        self.checkBadge = [[UILabel alloc] init];
        self.checkBadge.text = @"✓";
        self.checkBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
        self.checkBadge.textColor = UIColor.whiteColor;
        self.checkBadge.backgroundColor = UIColor.systemBlueColor;
        self.checkBadge.textAlignment = NSTextAlignmentCenter;
        self.checkBadge.layer.cornerRadius = 9;
        self.checkBadge.clipsToBounds = YES;
        self.checkBadge.hidden = YES;
        [self.contentView addSubview:self.checkBadge];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.contentView.bounds), h = CGRectGetHeight(self.contentView.bounds);
    self.thumb.frame = CGRectMake(6, 6, w - 12, MAX(0, h - 32));
    self.caption.frame = CGRectMake(2, h - 24, w - 4, 20);
    self.checkBadge.frame = CGRectMake(w - 24, 6, 18, 18);
}
@end

@interface STWatermarkLibraryController ()
@property(nonatomic,strong) UICollectionView *grid;
@property(nonatomic,strong) NSArray<NSString *> *files;
@property(nonatomic,strong) UILabel *emptyLabel;
@property(nonatomic,strong) UIButton *sourceButton;
@property(nonatomic,strong) UIButton *zipButton;
@end

@implementation STWatermarkLibraryController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择水印素材";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.files = @[];

    self.sourceButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *c1 = [UIButtonConfiguration filledButtonConfiguration];
    c1.title = @"从相册/文件选择";
    c1.image = STIconNamedSized(@"folder", 18.0) ?: [UIImage systemImageNamed:@"photo.on.rectangle"];
    c1.imagePadding = 6;
    c1.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    c1.baseBackgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    c1.baseForegroundColor = UIColor.labelColor;
    self.sourceButton.configuration = c1;
    [self.sourceButton addTarget:self action:@selector(chooseSource) forControlEvents:UIControlEventTouchUpInside];

    self.zipButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *c2 = [UIButtonConfiguration filledButtonConfiguration];
    c2.title = @"导入 ZIP 水印包";
    c2.image = STIconNamedSized(@"filezip", 18.0) ?: [UIImage systemImageNamed:@"doc.zipper"];
    c2.imagePadding = 6;
    c2.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    c2.baseBackgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    c2.baseForegroundColor = UIColor.labelColor;
    self.zipButton.configuration = c2;
    [self.zipButton addTarget:self action:@selector(importZip) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[self.sourceButton, self.zipButton]];
    actions.axis = UILayoutConstraintAxisVertical;
    actions.spacing = 10;
    actions.distribution = UIStackViewDistributionFillEqually;
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:actions];

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 10;
    layout.minimumLineSpacing = 14;
    layout.sectionInset = UIEdgeInsetsMake(6, 16, 24, 16);
    self.grid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.grid.backgroundColor = UIColor.clearColor;
    self.grid.alwaysBounceVertical = YES;
    self.grid.dataSource = self;
    self.grid.delegate = self;
    [self.grid registerClass:STWatermarkCell.class forCellWithReuseIdentifier:@"wm"];
    self.grid.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.grid];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.text = @"还没有水印素材\n点上方按钮从相册、文件或 ZIP 导入";
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.textColor = UIColor.secondaryLabelColor;
    self.emptyLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [actions.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [actions.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [actions.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [actions.heightAnchor constraintEqualToConstant:100],
        [self.grid.topAnchor constraintEqualToAnchor:actions.bottomAnchor constant:4],
        [self.grid.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.grid.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.grid.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.emptyLabel.topAnchor constraintEqualToAnchor:actions.bottomAnchor constant:70],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
    ]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFiles];
}
- (void)reloadFiles {
    self.files = STWatermarkLibraryFiles();
    self.emptyLabel.hidden = self.files.count > 0;
    [self.grid reloadData];
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"水印素材" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
#pragma mark - grid
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section { return (NSInteger)self.files.count; }
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    STWatermarkCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"wm" forIndexPath:indexPath];
    NSString *file = self.files[(NSUInteger)indexPath.item];
    NSString *path = [STWatermarkLibraryFolder() stringByAppendingPathComponent:file];
    cell.thumb.image = [UIImage imageWithContentsOfFile:path];
    cell.caption.text = [NSString stringWithFormat:@"素材%ld", (long)indexPath.item + 1];
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id active = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ACTIVE_KEY, ST_DOMAIN));
    BOOL on = [active isKindOfClass:NSString.class] && [active isEqualToString:file];
    cell.checkBadge.hidden = !on;
    return cell;
}
- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat avail = CGRectGetWidth(collectionView.bounds) - 32.0 - 30.0;
    CGFloat side = floor(avail / 4.0);
    if (side < 60.0) side = 60.0;
    return CGSizeMake(side, side + 26.0);
}
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if ((NSUInteger)indexPath.item >= self.files.count) return;
    [self activateFile:self.files[(NSUInteger)indexPath.item]];
}
- (void)activateFile:(NSString *)file {
    NSData *data = [NSData dataWithContentsOfFile:[STWatermarkLibraryFolder() stringByAppendingPathComponent:file]];
    if (!data.length) { [self showMessage:@"读取水印素材失败。"]; return; }
    NSString *activePath = STWatermarkPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[activePath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (![data writeToFile:activePath atomically:YES]) { [self showMessage:@"启用该水印素材失败。"]; return; }
    CFPreferencesSetAppValue(ST_WATERMARK_ACTIVE_KEY, (__bridge CFPropertyListRef)file, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_WATERMARK_ENABLED_KEY, kCFBooleanTrue, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.grid reloadData];
}
- (void)ensureActiveSelection {
    NSArray<NSString *> *files = STWatermarkLibraryFiles();
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id active = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ACTIVE_KEY, ST_DOMAIN));
    BOOL valid = [active isKindOfClass:NSString.class] && [files containsObject:active];
    if (!valid && files.count) [self activateFile:files.firstObject];
}
#pragma mark - import
- (void)chooseSource {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择水印素材" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从相册选择" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self pickFromPhotos]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件选择" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self pickFromFiles]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)pickFromPhotos {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = [PHPickerFilter imagesFilter];
    config.selectionLimit = 10;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)pickFromFiles {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage] asCopy:NO];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)importZip {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeZIP] asCopy:NO];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!results.count) return;
    [self importPickerResults:results index:0 imported:0];
}
- (void)importPickerResults:(NSArray<PHPickerResult *> *)results index:(NSUInteger)index imported:(NSUInteger)imported {
    if (index >= results.count) { [self finishImport:imported]; return; }
    NSItemProvider *provider = results[index].itemProvider;
    if (![provider hasItemConformingToTypeIdentifier:@"public.image"]) {
        [self importPickerResults:results index:index + 1 imported:imported];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [provider loadDataRepresentationForTypeIdentifier:@"public.image" completionHandler:^(NSData *data, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STWatermarkLibraryController *strong = weakSelf;
            if (!strong) return;
            NSUInteger next = imported;
            if (data.length && [strong storeImportedImageData:data]) next++;
            [strong importPickerResults:results index:index + 1 imported:next];
        });
    }];
}
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (!urls.count) return;
    NSURL *first = urls.firstObject;
    if ([first.pathExtension.lowercaseString isEqualToString:@"zip"]) {
        NSString *dir = STWatermarkLibraryFolder();
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL scoped = [first startAccessingSecurityScopedResource];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int count = STWatermarkZipExtract(first.path.UTF8String, dir.UTF8String);
            if (scoped) [first stopAccessingSecurityScopedResource];
            dispatch_async(dispatch_get_main_queue(), ^{
                STWatermarkLibraryController *strong = weakSelf;
                if (!strong) return;
                if (count <= 0) {
                    [strong reloadFiles];
                    [strong showMessage:@"ZIP 里没有可用的 PNG 水印素材。"];
                    return;
                }
                [strong ensureActiveSelection];
                [strong reloadFiles];
                STPost(ST_CHANGED);
                [strong showMessage:[NSString stringWithFormat:@"已导入 %d 个水印素材。", count]];
            });
        });
        return;
    }
    NSUInteger imported = 0;
    for (NSURL *url in urls) {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url options:0 error:nil];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (data.length && [self storeImportedImageData:data]) imported++;
    }
    [self finishImport:imported];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {}
- (BOOL)storeImportedImageData:(NSData *)data {
    UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
    if (!image || !image.CGImage) return NO;
    CGImageRef cg = image.CGImage;
    CGFloat w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w <= 0 || h <= 0) return NO;
    CGFloat maxSide = 1200.0;
    CGFloat scale = MIN(1.0, maxSide / MAX(w, h));
    CGSize target = CGSizeMake(MAX(1.0, round(w * scale)), MAX(1.0, round(h * scale)));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1; format.opaque = NO; format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
    NSData *png = UIImagePNGRepresentation(image);
    if (!png.length) return NO;
    NSString *dir = STWatermarkLibraryFolder();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *name = [NSString stringWithFormat:@"wm-%010ld-%04d.png", (long)([[NSDate date] timeIntervalSince1970] * 1000), (int)arc4random_uniform(10000)];
    return [png writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
}
- (void)finishImport:(NSUInteger)count {
    [self ensureActiveSelection];
    [self reloadFiles];
    if (count == 0) { [self showMessage:@"没有导入到可用的水印图片。"]; return; }
    STPost(ST_CHANGED);
    [self showMessage:[NSString stringWithFormat:@"已导入 %lu 个水印素材。", (unsigned long)count]];
}
@end
