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
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 5; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return 6;
    if (section == 2) return 1;
    if (section == 3) return 1;
    return 5;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"插件";
    if (section == 1) return @"按键功能";
    if (section == 2) return @"按键外观";
    if (section == 3) return @"套壳素材";
    return @"录屏套壳";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return @"关闭后隐藏截图预览旁的所有按键，并停用长截图、图片编辑与录屏套壳。";
    if (section == 1)
        return @"选择显示哪些按键；「拼图套壳」开启后左右拼图会先给每张截图套壳（内置/自定义当前素材）再并排；「按键排序」可拖动调整预览按键顺序。";
    if (section == 2)
        return @"调整截图预览旁按键的位置（水平/垂直位置）以及按键背景颜色与不透明度。";
    if (section == 3)
        return @"点「套壳选择」进入素材库：选择/导入套壳素材，导入 PNG + CFG，从相册或文件选 PNG 手动定位并生成/导出 CFG。";
    return @"录屏结束后才会处理视频：按当前套壳素材的 PNG + CFG 四点给录屏套壳并保存到照片。默认保留原视频音频并与 BGM 混合，打开「导入 BGM 不保留原视频音频」则只用 BGM。开启「套壳时询问 BGM」后会在处理前询问。进度条样式可选圆环、胶囊填充条、卡片横条、分段进度条、方块百分比。";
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
    }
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
    if (path.section == 2 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"按键位置与背景";
        content.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
        content.secondaryText = @"位置 · 背景";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 3 && path.row == 0) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"套壳选择";
        content.image = [UIImage systemImageNamed:@"rectangle.on.rectangle"];
        NSString *uid = STSelectedFrame();
        BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
        NSData *text = uid && !builtin ? STReadFile([STFrameFolder(uid) URLByAppendingPathComponent:@"name.txt"], 1024) : nil;
        content.secondaryText = !uid ? @"请点选素材" : builtin ? @"内置深色手机壳" :
            ([[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] ?: @"自定义");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 4 && path.row == 4) {
        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"录屏进度条样式";
        content.image = [UIImage systemImageNamed:@"chart.bar.xaxis"];
        content.secondaryText = STRecHUDStyleTitle(STRecHUDStyleValue());
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.section == 4 && path.row == 3) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"导入 BGM";
        content.image = [UIImage systemImageNamed:@"music.note.list"];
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
    cell.contentConfiguration = content;
    return cell;
}
@end
