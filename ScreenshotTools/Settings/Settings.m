#import <Preferences/PSViewController.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "../STShared.h"
#import "../STFrame.h"
#import "STFrameUI.h"

// Do not depend on PSListController's plist parser or its specifier cache.
@interface ScreenshotToolsSettingsController : PSViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
@property(nonatomic, strong) UITableView *toolsTable;
@property(nonatomic, strong) UISwitch *masterSwitch;
@property(nonatomic, strong) UISwitch *frameSwitch;
@property(nonatomic, strong) UISwitch *pairSwitch;
@property(nonatomic, strong) UISwitch *longSwitch;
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
    else if (sender == self.recSwitch) key = ST_REC_KEY;
    else if (sender == self.askSwitch) key = ST_REC_ASK_KEY;
    else if (sender == self.bgmMuteSwitch) key = ST_REC_BGM_MUTE_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 4; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return 3;
    if (section == 2) return 1;
    return 4;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"插件";
    if (section == 1) return @"按键功能";
    if (section == 2) return @"套壳素材";
    return @"录屏套壳";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return @"关闭后隐藏截图预览旁的所有按键，并停用录屏套壳与长截图。";
    if (section == 1)
        return @"选择在截图预览旁显示哪些按键。";
    if (section == 2)
        return @"点「套壳选择」进入素材库：选择/导入套壳素材，导入 PNG + CFG，或手动定位并导出 CFG。";
    return @"录屏结束后才会处理视频：按当前套壳素材的 PNG + CFG 四点给录屏套壳并保存到照片。可导入一个音频作为 BGM；默认保留原视频音频并与 BGM 混合，打开「导入 BGM 不保留原视频音频」则只用 BGM。开启「套壳时询问 BGM」后会在处理前询问。";
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 2 && path.row == 0) {
        STFrameLibraryController *library = [[STFrameLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if (path.section == 3 && path.row == 2) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:NO];
        picker.delegate = self;
        picker.allowsMultipleSelection = NO;
        [self presentViewController:picker animated:YES completion:nil];
    }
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
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 2 && path.row == 0) {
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
    if (path.section == 3 && path.row == 2) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"导入 BGM";
        content.image = [UIImage systemImageNamed:@"music.note.list"];
        NSURL *bgm = STBGMFileURL();
        content.secondaryText = bgm ? bgm.lastPathComponent : @"未导入";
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
        } else {
            content.text = @"显示长截图按键";
            content.image = [UIImage systemImageNamed:@"square.stack"];
            cell.accessoryView = self.longSwitch;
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
