#import <Preferences/PSViewController.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "../STShared.h"
#import "../STFrame.h"
#import "STFrameUI.h"
#import "STOrder.h"
#import "STOverlayStyle.h"

@interface ScreenshotToolsSettingsController : PSViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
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
@property(nonatomic, strong) UIView *brandHeader;
@end

@implementation ScreenshotToolsSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"截图工具";
    self.masterSwitch = [self makeSwitch:@"插件开启功能"];
    self.frameSwitch = [self makeSwitch:@"套壳"];
    self.pairSwitch = [self makeSwitch:@"左右拼图"];
    self.longSwitch = [self makeSwitch:@"长截图"];
    self.editSwitch = [self makeSwitch:@"图片编辑"];
    self.pairFrameSwitch = [self makeSwitch:@"拼图套壳"];
    self.recSwitch = [self makeSwitch:@"录屏套壳"];
    self.askSwitch = [self makeSwitch:@"录屏套壳询问 BGM"];
    self.bgmMuteSwitch = [self makeSwitch:@"导入 BGM 不保留原视频音频"];
    UITableView *table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.dataSource = self;
    table.delegate = self;
    table.rowHeight = UITableViewAutomaticDimension;
    table.estimatedRowHeight = 52;
    self.toolsTable = table;
    [self.view addSubview:table];
    table.tableHeaderView = [self makeBrandHeader];
    [self refreshSwitches];
}

- (UIImage *)brandIcon {
    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    UIImage *image = [UIImage imageNamed:@"icon@3x.png" inBundle:bundle compatibleWithTraitCollection:nil];
    if (!image) image = [UIImage imageNamed:@"icon@2x.png" inBundle:bundle compatibleWithTraitCollection:nil];
    if (!image) image = [UIImage systemImageNamed:@"iphone.gen3"];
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
    subtitle.text = @"套壳 · 拼图 · 长截图 · 录屏套壳 · 图片编辑";
    subtitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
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
    self.frameSwitch.on = STRawEnabled(ST_FRAME_KEY);
    self.pairSwitch.on = STRawEnabled(ST_PAIR_KEY);
    self.longSwitch.on = STRawEnabled(ST_LONG_KEY);
    self.editSwitch.on = STRawEnabled(ST_EDIT_KEY);
    self.pairFrameSwitch.on = STRawEnabled(ST_PAIR_FRAME_KEY);
    self.recSwitch.on = STRawEnabled(ST_REC_KEY);
    self.askSwitch.on = STRawEnabled(ST_REC_ASK_KEY);
    self.bgmMuteSwitch.on = STFlag(ST_REC_BGM_MUTE_KEY, NO);
    [self.toolsTable reloadData];
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_FRAME_KEY;
    if (sender == self.masterSwitch) key = ST_MASTER_KEY;
    else if (sender == self.pairSwitch) key = ST_PAIR_KEY;
    else if (sender == self.longSwitch) key = ST_LONG_KEY;
    else if (sender == self.editSwitch) key = ST_EDIT_KEY;
    else if (sender == self.pairFrameSwitch) key = ST_PAIR_FRAME_KEY;
    else if (sender == self.recSwitch) key = ST_REC_KEY;
    else if (sender == self.askSwitch) key = ST_REC_ASK_KEY;
    else if (sender == self.bgmMuteSwitch) key = ST_REC_BGM_MUTE_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 6; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return 6;
    if (section == 2) return 2;
    if (section == 3) return 1;
    if (section == 4) return 5;
    return 2;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"插件";
    if (section == 1) return @"按键功能";
    if (section == 2) return @"按键外观";
    if (section == 3) return @"套壳素材";
    if (section == 4) return @"录屏套壳";
    return @"其他";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return @"关闭后隐藏截图预览旁的所有按键，并停用长截图、图片编辑与录屏套壳。";
    if (section == 1)
        return @"选择显示哪些按键；「拼图套壳」开启后左右拼图会先给每张截图套壳（内置/自定义当前素材）再并排；「按键排序」可拖动调整预览按键顺序。";
    if (section == 2)
        return @"调整截图预览旁按键的位置（水平/垂直位置）、按键背景颜色、不透明度与大小；「编辑器样式」可选择浅色磨砂、深色玻璃或纯黑极简。";
    if (section == 3)
        return @"点「套壳选择」进入素材库：选择/导入套壳素材，导入 PNG + CFG，从相册或文件选 PNG 手动定位并生成/导出 CFG。";
    if (section == 4)
        return @"录屏结束后才会处理视频：按当前套壳素材的 PNG + CFG 四点给录屏套壳并保存到照片。默认保留原视频音频并与 BGM 混合，打开「导入 BGM 不保留原视频音频」则只用 BGM。开启「套壳时询问 BGM」后会在处理前询问。进度条样式可选圆环、胶囊填充条、卡片横条、分段进度条、方块百分比。";
    return @"所有开关与外观设置即时生效。重置设置不会删除已导入的套壳素材与 BGM 文件。";
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 1 && path.row == 5) {
        STButtonOrderController *order = [[STButtonOrderController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:order animated:YES];
    } else if (path.section == 2 && path.row == 0) {
        STOverlayStyleController *style = [[STOverlayStyleController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:style animated:YES];
    } else if (path.section == 2 && path.row == 1) {
        [self showEditorThemeChooser];
    } else if (path.section == 3 && path.row == 0) {
        STFrameLibraryController *library = [[STFrameLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if (path.section == 4 && path.row == 3) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:NO];
        picker.delegate = self;
        picker.allowsMultipleSelection = NO;
        [self presentViewController:picker animated:YES completion:nil];
    } else if (path.section == 4 && path.row == 4) {
        [self showHUDStyleChooser];
    } else if (path.section == 5 && path.row == 0) {
        [self confirmResetSettings];
    } else if (path.section == 5 && path.row == 1) {
        [self showAbout];
    }
}

- (void)confirmResetSettings {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"恢复默认设置" message:@"将重置所有开关、按键外观、按键顺序、录屏进度条样式等设置；已导入的套壳素材和 BGM 不会被删除。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        CFStringRef keys[] = {
            ST_MASTER_KEY, ST_FRAME_KEY, ST_PAIR_KEY, ST_LONG_KEY, ST_EDIT_KEY, ST_PAIR_FRAME_KEY,
            ST_REC_KEY, ST_REC_ASK_KEY, ST_REC_BGM_MUTE_KEY, ST_REC_HUD_STYLE_KEY,
            ST_BUTTON_ORDER_KEY, ST_OVERLAY_X_KEY, ST_OVERLAY_Y_KEY, ST_OVERLAY_BG_KEY, ST_OVERLAY_ALPHA_KEY,
            ST_OVERLAY_SCALE_KEY, STEditorThemeKey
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
        @"录屏套壳：GPU 加速合成，支持自定义进度条样式。\n\n"
        @"在 设置 → 截图工具 中可自由开关功能与调整外观。", version];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showEditorThemeChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"编辑器样式" message:@"选择图片编辑器的界面风格，下次打开编辑器生效。" preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STEditorThemeValue();
    NSArray<NSNumber *> *themes = @[@(STEditorThemeLightGlass), @(STEditorThemeDarkGlass), @(STEditorThemeMidnight)];
    for (NSNumber *number in themes) {
        NSInteger theme = number.integerValue;
        NSString *title = [NSString stringWithFormat:@"%@%@", theme == current ? @"✓ " : @"", STEditorThemeTitle(theme)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(STEditorThemeKey, (__bridge CFPropertyListRef)@(theme), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.toolsTable reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showHUDStyleChooser {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"录屏进度条样式" message:@"选择录屏套壳时顶部显示的进度样式。" preferredStyle:UIAlertControllerStyleAlert];
    NSInteger current = STRecHUDStyleValue();
    NSArray<NSNumber *> *styles = @[@(STRecHUDStyleRing), @(STRecHUDStyleCapsule), @(STRecHUDStyleCard), @(STRecHUDStyleSegments), @(STRecHUDStyleSquare)];
    for (NSNumber *number in styles) {
        NSInteger style = number.integerValue;
        NSString *title = [NSString stringWithFormat:@"%@%@", style == current ? @"✓ " : @"", STRecHUDStyleTitle(style)];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_REC_HUD_STYLE_KEY, (__bridge CFPropertyListRef)@(style), ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [self.toolsTable reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *folder = STBGMFolder();
    NSError *error = nil;
    [fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSURL *old in [fm contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil])
        [fm removeItemAtURL:old error:nil];
    NSString *name = url.lastPathComponent.length ? url.lastPathComponent : @"bgm.m4a";
    NSURL *destination = [folder URLByAppendingPathComponent:name];
    BOOL ok = [fm copyItemAtURL:url toURL:destination error:&error];
    if (!ok) {
        NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
        if (data.length && data.length <= 64 * 1024 * 1024) ok = [data writeToURL:destination options:NSDataWritingAtomic error:&error];
    }
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!ok) [self showMessage:@"导入 BGM 失败，请确认是本地音频文件。"];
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
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 2 && path.row == 1) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"编辑器样式";
        content.image = [UIImage systemImageNamed:@"paintbrush.pointed"];
        content.imageProperties.tintColor = UIColor.systemPurpleColor;
        content.secondaryText = STEditorThemeTitle(STEditorThemeValue());
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 2 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键位置与背景";
        content.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        content.secondaryText = @"位置 · 背景";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 3 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"套壳选择";
        content.image = [UIImage systemImageNamed:@"rectangle.on.rectangle"];
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        NSString *uid = STSelectedFrame();
        BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
        NSData *text = uid && !builtin ? STReadFile([STFrameFolder(uid) URLByAppendingPathComponent:@"name.txt"], 1024) : nil;
        content.secondaryText = !uid ? @"请点选素材" : builtin ? @"内置深色手机壳" :
            ([[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] ?: @"自定义");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 5) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        if (path.row == 0) {
            content.text = @"恢复默认设置";
            content.image = [UIImage systemImageNamed:@"arrow.counterclockwise.circle"];
            content.imageProperties.tintColor = UIColor.systemRedColor;
            content.textProperties.color = UIColor.systemRedColor;
        } else {
            content.text = @"关于截图工具";
            content.image = [UIImage systemImageNamed:@"info.circle"];
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.9.0";
            content.secondaryText = [@"v" stringByAppendingString:version];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 4 && path.row == 4) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"录屏进度条样式";
        content.image = [UIImage systemImageNamed:@"chart.bar.xaxis"];
        content.imageProperties.tintColor = UIColor.systemTealColor;
        content.secondaryText = STRecHUDStyleTitle(STRecHUDStyleValue());
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 4 && path.row == 3) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"导入 BGM";
        content.image = [UIImage systemImageNamed:@"music.note.list"];
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        NSURL *bgm = STBGMFileURL();
        content.secondaryText = bgm ? bgm.lastPathComponent : @"未导入";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 1 && path.row == 5) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键排序";
        content.image = [UIImage systemImageNamed:@"arrow.up.arrow.down"];
        content.imageProperties.tintColor = UIColor.systemGrayColor;
        content.secondaryText = [self orderSummary];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (path.section == 0) {
        content.text = @"插件开启功能";
        content.image = [UIImage systemImageNamed:@"power"];
        cell.accessoryView = self.masterSwitch;
    } else if (path.section == 1) {
        if (path.row == 0) {
            content.text = @"显示套壳按键";
            content.image = [UIImage systemImageNamed:@"iphone"];
            cell.accessoryView = self.frameSwitch;
        } else if (path.row == 1) {
            content.text = @"显示左右拼图按键";
            content.image = [UIImage systemImageNamed:@"rectangle.split.2x1"];
            cell.accessoryView = self.pairSwitch;
        } else if (path.row == 2) {
            content.text = @"显示长截图按键";
            content.image = [UIImage systemImageNamed:@"square.stack"];
            cell.accessoryView = self.longSwitch;
        } else if (path.row == 3) {
            content.text = @"显示图片编辑按键";
            content.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
            cell.accessoryView = self.editSwitch;
        } else {
            content.text = @"拼图套壳";
            content.image = [UIImage systemImageNamed:@"photo.on.rectangle.angled"];
            cell.accessoryView = self.pairFrameSwitch;
        }
    } else {
        if (path.row == 0) {
            content.text = @"启用录屏套壳";
            content.image = [UIImage systemImageNamed:@"record.circle"];
            cell.accessoryView = self.recSwitch;
        } else if (path.row == 1) {
            content.text = @"套壳时询问 BGM";
            content.image = [UIImage systemImageNamed:@"questionmark.circle"];
            cell.accessoryView = self.askSwitch;
        } else {
            content.text = @"导入 BGM 不保留原视频音频";
            content.image = [UIImage systemImageNamed:@"speaker.slash"];
            cell.accessoryView = self.bgmMuteSwitch;
        }
    }
    if (path.section == 0) {
        content.imageProperties.tintColor = UIColor.systemBlueColor;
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
