#import <Preferences/PSViewController.h>
#import "../STIcons.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import <QuartzCore/QuartzCore.h>
#import "WatermarkZip.h"

#import "../STShared.h"
#import "../STWatermark.h"
#import "../STFrame.h"
#import "STFrameUI.h"
#import "STOrder.h"
#import "STOverlayStyle.h"

static inline NSString *STSettingsDiagLogPath(void) { return STDiagLogFilePath(); }
static inline void STSettingsDiagLogClear(void) { STDiagLogClear(); }
static inline NSString *STSettingsDiagLogText(void) { return STDiagReadAllLogs() ?: @""; }

// 旧版本水印在 /var/mobile/Library/Preferences/...frames/watermark.png，
// 截图服务进程读不到那个目录；迁移到与 active.stf 同目录的共享支持目录。
static void STMigrateLegacyWatermarkIfNeeded(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *newPath = STWatermarkPath();
    NSString *oldPath = @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/watermark.png";
    if ([fm fileExistsAtPath:newPath]) return;
    if (![fm fileExistsAtPath:oldPath]) return;
    [fm createDirectoryAtPath:[newPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    [fm copyItemAtPath:oldPath toPath:newPath error:nil];
}

// 带内边距的 UILabel：让版本徽标的蓝色圆角背景完整包住文字。
@interface STPaddedLabel : UILabel
@property(nonatomic) UIEdgeInsets contentInsets;
@end
@implementation STPaddedLabel
- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)numberOfLines {
    UIEdgeInsets insets = self.contentInsets;
    CGRect rect = [super textRectForBounds:UIEdgeInsetsInsetRect(bounds, insets) limitedToNumberOfLines:numberOfLines];
    rect.origin.x -= insets.left;
    rect.origin.y -= insets.top;
    rect.size.width += insets.left + insets.right;
    rect.size.height += insets.top + insets.bottom;
    return rect;
}
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, self.contentInsets)];
}
@end

@interface STKeyFeaturesController : UITableViewController
@property(nonatomic, strong) UISwitch *frameSwitch;
@property(nonatomic, strong) UISwitch *pairSwitch;
@property(nonatomic, strong) UISwitch *longSwitch;
@property(nonatomic, strong) UISwitch *editSwitch;
@property(nonatomic, strong) UISwitch *pairFrameSwitch;
@end

@interface STTriggerModeController : UITableViewController
@end
@interface STOCRSettingsController : UITableViewController
@end
@interface STTranslateSettingsController : UITableViewController
@end
@interface STURLButtonSettingsController : UITableViewController
@end
@interface STAppearanceSettingsController : UITableViewController <UIColorPickerViewControllerDelegate>
@property(nonatomic) NSInteger colorTarget; // 0 = 卡片背景, 1 = 选区框
@end
@interface STButtonGlowTierController : UIViewController
@end
// 按键条选择基类（动作条/底部条共用开关+拖动排序，子类只提供标题/按键表/偏好读写）。
@interface STActionBarSettingsController : UITableViewController
@property(nonatomic, strong) NSMutableArray<NSNumber *> *order; // 按键 id 排列，与顺序偏好一致
@property(nonatomic, strong) UIView *dragSnapshot;
@property(nonatomic, strong) NSIndexPath *draggingPath;
@property(nonatomic, assign) CGFloat dragTouchOffsetY; // 触点与被拖行中心的纵向差
- (NSString *)barTitle;
- (NSArray<NSString *> *)actionTitles;
- (NSInteger)buttonCount;
- (NSUInteger)hiddenMask;
- (CFStringRef)hiddenKey;
- (NSArray<NSNumber *> *)savedOrder;
- (void)saveOrder:(NSArray<NSNumber *> *)order;
- (NSString *)footerText;
- (NSArray<NSNumber *> *)allActionIDs; // 可调按键 id（底部条不含固定关闭）
@end
@interface STBottomBarSettingsController : STActionBarSettingsController
@end
@interface STCCGlyphSettingsController : UITableViewController
@end
@interface STKeyboardDiagnosticsController : UITableViewController
@property(nonatomic,strong) UITextView *logView;
@property(nonatomic,strong) UILabel *statusLabel;
@property(nonatomic,strong) NSTimer *refreshTimer;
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
@property(nonatomic, strong) UISwitch *urlSwitch;
@property(nonatomic, strong) UISwitch *urlEditSwitch;
@end

@interface STWatermarkSettingsController : UITableViewController
@property(nonatomic, strong) UISwitch *shotWatermarkSwitch;
@property(nonatomic, strong) UISwitch *frameWatermarkSwitch;
@property(nonatomic, strong) UISwitch *pairWatermarkSwitch;
@property(nonatomic, strong) UISwitch *longWatermarkSwitch;
@property(nonatomic, strong) UISwitch *recWatermarkSwitch;
@end

@interface STWatermarkLibraryController : UITableViewController <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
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
    STMigrateLegacyAssetFoldersIfNeeded();
    if (!STSelectedFrame()) STSetSelectedFrame(ST_BUILTIN_ID, NULL);
    self.masterSwitch = [self makeSwitch:@"插件开关"];
    // 简约：系统分组背景 + 圆角卡片，全部用动态颜色，深浅色切换自动跟随。
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    UITableView *table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.backgroundColor = UIColor.systemGroupedBackgroundColor;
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
    for (NSString *name in @[@"icon@3x", @"icon@2x", @"icon"]) {
        NSString *path = [bundle pathForResource:name ofType:@"png"];
        if (path.length) {
            UIImage *image = [UIImage imageWithContentsOfFile:path];
            if (image) return image;
        }
    }
    UIImage *image = [UIImage imageNamed:@"icon" inBundle:bundle compatibleWithTraitCollection:nil];
    if (!image) image = STSettingIconNamed(@"frame", 26.0);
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

    NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"1.0.2";
    STPaddedLabel *badge = [[STPaddedLabel alloc] init];
    badge.text = [NSString stringWithFormat:@"v%@", version];
    badge.contentInsets = UIEdgeInsetsMake(2.5, 7, 2.5, 7);
    badge.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightSemibold];
    badge.textColor = UIColor.systemBlueColor;
    badge.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.12];
    badge.layer.cornerRadius = 8;
    badge.clipsToBounds = YES;
    badge.textAlignment = NSTextAlignmentCenter;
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
    if (section == 1) return 14;
    if (section == 2) return 1;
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
        if (path.row == 0) next = [[STFrameSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 1) next = [[STWatermarkSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 2) next = [[STAskSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 3) next = [[STKeepOriginalSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 4) next = [[STKeyFeaturesController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 5) next = [[STCCGlyphSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 6) next = [[STKeyboardDiagnosticsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 7) next = [[STTriggerModeController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 8) next = [[STActionBarSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 9) next = [[STBottomBarSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 10) next = [[STOCRSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 11) next = [[STTranslateSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 12) next = [[STURLButtonSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 13) next = [[STAppearanceSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        if (next) [self.navigationController pushViewController:next animated:YES];
    } else if (path.section == 2 && path.row == 0) {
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
            ST_WATERMARK_BLEND_KEY, ST_WATERMARK_BLUR_KEY, ST_WATERMARK_POSITION_KEY,
            ST_WATERMARK_SHOT_KEY, ST_WATERMARK_FRAME_KEY, ST_WATERMARK_PAIR_KEY, ST_WATERMARK_LONG_KEY, ST_WATERMARK_REC_KEY, ST_ASK_DELETE_ORIGINAL_KEY,
            ST_ASK_DELETE_FRAME_KEY, ST_ASK_DELETE_PAIR_KEY, ST_ASK_DELETE_LONG_KEY, ST_ASK_DELETE_EDIT_KEY,
            ST_PAIR_NO_KEEP_ORIGINAL_KEY, ST_LONG_NO_KEEP_ORIGINAL_KEY, ST_EDIT_NO_KEEP_ORIGINAL_KEY, ST_REC_NO_KEEP_VIDEO_KEY,
            ST_URL_FRAME_KEY, ST_URL_FRAME_LINK_KEY, ST_URL_EDIT_KEY, ST_URL_EDIT_LINK_KEY,
            ST_URL_BUTTON_TAP_LINK_KEY, ST_URL_BUTTON_LONG_LINK_KEY,
            ST_CC_FRAME_GLYPH_SCALE_KEY, ST_CC_EDIT_GLYPH_SCALE_KEY, ST_CC_LONG_GLYPH_SCALE_KEY,
            ST_ACTION_BAR_HIDDEN_KEY, ST_ACTION_BAR_ORDER_KEY,
            ST_BOTTOM_BAR_HIDDEN_KEY, ST_BOTTOM_BAR_ORDER_KEY,
            ST_CARD_BG_COLOR_KEY, ST_SELECTION_COLOR_KEY,
            ST_CARD_BG_ALPHA_KEY, ST_SELECTION_ALPHA_KEY, ST_SELECTION_GLOW_KEY, ST_BUTTON_GLOW_KEY,
            ST_OCR_SERVICE_KEY, ST_OCR_LANGUAGE_KEY,
            ST_OCR_BAIDU_API_KEY, ST_OCR_BAIDU_SECRET_KEY,
            ST_OCR_TENCENT_SECRET_ID_KEY, ST_OCR_TENCENT_SECRET_KEY_KEY,
            ST_TRANSLATE_SERVICE_KEY, ST_TRANSLATE_TARGET_KEY,
            ST_TRANSLATE_YOUDAO_APP_KEY, ST_TRANSLATE_YOUDAO_APP_SECRET_KEY,
            ST_TRANSLATE_BAIDU_APP_ID_KEY, ST_TRANSLATE_BAIDU_SECRET_KEY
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
    NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"1.0.2";
    NSString *message = [NSString stringWithFormat:
        @"版本 %@\n\n"
        @"【快捷按键】截图预览旁悬浮按键（横排）：套壳、编辑、长截图；可调整排序、位置、按键大小、背景透明度 / 颜色、文字颜色 / 大小与按键动画。\n\n"
        @"【套壳】内置极窄边框；支持自定义套壳（PNG 四点定位、JSON CFG、ZIP 素材包导入）；可按需保留或删除原图。\n\n"
        @"【水印】支持套壳 / 长截图 / 录屏水印；水印模式（壳内 / 壳外）；混合模式（正常 / 叠加 / 滤色 / 柔光 / 高斯模糊）；可调不透明度、高斯模糊强度，可导入多张水印素材并预览效果。\n\n"
        @"【图片编辑（冻结模式）】点「编辑」立即冻结当前画面并显示编辑工具条：箭头（可编号）、涂鸦（形状识别）、打码、方框、高亮、文字、放大镜、裁切、撤销 / 重做、复制、一键套壳；保存后可询问是否删除原图。\n\n"
        @"【长截图】自动识别重叠区域，拼接为一张长图；控制中心「长截图」模块可开始滚动长截图：边滑边拼，左侧监控窗实时预览，停止滑动自动完成，可继续 / 保留 / 删除。\n\n"
        @"【录屏套壳】GPU 加速合成，支持导入 BGM（可保留原声或替换），显示紧凑液态流光进度提示。\n\n"
        @"【其他】「保留原图功能选项」可自动删除原图；「询问功能」可设置保存后是否询问。\n\n"
        @"在 设置 → 截图工具 中可自由开关功能与调整外观。\n"
        @"作者 Ntonia 很懒，有问题反馈，有空再修复。", version];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (NSString *)askFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (STRawEnabled(ST_REC_ASK_KEY)) [parts addObject:@"询问 BGM"];
    if (STAskDeleteOption(ST_ASK_DELETE_FRAME_KEY) ||
        STAskDeleteOption(ST_ASK_DELETE_LONG_KEY) || STAskDeleteOption(ST_ASK_DELETE_EDIT_KEY)) [parts addObject:@"询问删除原图"];
    return parts.count ? [parts componentsJoinedByString:@" · "] : @"全部关闭";
}
- (NSString *)keyFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *on = [NSMutableArray array];
    if (STRawEnabled(ST_FRAME_KEY)) [on addObject:@"套壳"];
    if (STRawEnabled(ST_LONG_KEY)) [on addObject:@"长截图"];
    if (STRawEnabled(ST_EDIT_KEY)) [on addObject:@"图片编辑"];
    if (!on.count) return @"全部关闭";
    return [on componentsJoinedByString:@" · "];
}
- (NSString *)frameFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *uid = STSelectedFrame();
    BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
    NSString *name = !uid ? @"未选择" : builtin ? @"内置极窄边框" : @"自定义";
    if (!builtin && uid) {
        NSString *folderName = STFrameFolder(uid).lastPathComponent;
        if (folderName.length) name = folderName;   // 套壳素材：文件夹名就是素材名
    }
    NSString *rec = STRawEnabled(ST_REC_KEY) ? @"录屏套壳开启" : @"录屏套壳关闭";
    return [NSString stringWithFormat:@"%@ · %@", name, rec];
}
- (NSString *)keepFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *on = [NSMutableArray array];
    if (STFlag(ST_FRAME_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"套壳"];
    if (STFlag(ST_LONG_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"长截图"];
    if (STFlag(ST_EDIT_NO_KEEP_ORIGINAL_KEY, NO)) [on addObject:@"图片编辑"];
    if (STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO)) [on addObject:@"录屏套壳"];
    return on.count ? [on componentsJoinedByString:@" · "] : @"全部关闭";
}
- (NSString *)watermarkFeatureSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSMutableArray<NSString *> *on = [NSMutableArray array];
    if (STWatermarkShotEnabled()) {
        if (STWatermarkFrameEnabled()) [on addObject:@"套壳"];
        if (STWatermarkLongEnabled()) [on addObject:@"长截图"];
    }
    if (STWatermarkRecEnabled()) [on addObject:@"录屏"];
    if (!on.count) return @"已关闭";
    NSString *mode = STWatermarkModeValue() == STWatermarkModeAfterFrame ? @"壳外" : @"壳内";
    return [NSString stringWithFormat:@"%@ · %@", mode, [on componentsJoinedByString:@"/"]];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 0) {
        content.text = @"插件开关";
        content.image = STSettingIconNamed(@"power", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        cell.accessoryView = self.masterSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (path.section == 1) {
        if (path.row == 0) {
            content.text = @"套壳功能";
            content.image = STSettingIconNamed(@"frame", 26.0);
            content.imageProperties.tintColor = UIColor.systemIndigoColor;
        } else if (path.row == 1) {
            content.text = @"水印功能";
            content.image = STSettingIconNamed(@"watermark", 26.0);
            content.imageProperties.tintColor = UIColor.systemPinkColor;
        } else if (path.row == 2) {
            content.text = @"询问功能";
            content.image = STSettingIconNamed(@"question", 26.0);
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
        } else if (path.row == 3) {
            content.text = @"保留原图功能选项";
            content.image = STSettingIconNamed(@"danger", 26.0);
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
        } else if (path.row == 4) {
            content.text = @"按键功能显示与调整";
            content.image = STSettingIconNamed(@"keys", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
        } else if (path.row == 5) {
            content.text = @"控制中心图标";
            content.image = STSettingIconNamed(@"editorFrame", 26.0);
            content.imageProperties.tintColor = UIColor.systemPurpleColor;
            content.secondaryText = @"套壳 / 编辑模块图标大小";
        } else if (path.row == 6) {
            content.text = @"调试与诊断";
            content.image = STSettingIconNamed(@"chart", 26.0);
            content.imageProperties.tintColor = UIColor.systemTealColor;
            content.secondaryText = @"查看 / 复制添加文字键盘诊断日志";
        } else if (path.row == 7) {
            content.text = @"触发模式";
            content.image = STSettingIconNamed(@"magic", 26.0) ?: [UIImage systemImageNamed:@"wand.and.stars"];
            content.imageProperties.tintColor = UIColor.systemGreenColor;
            NSInteger mode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
            NSArray<NSString *> *names = @[@"iOS 原生截图", @"标准模式", @"即时模式", @"冻结模式"];
            content.secondaryText = names[(NSUInteger)MAX(0, MIN(3, mode))];
        } else if (path.row == 8) {
            content.text = @"动作条按键选择";
            content.image = STSettingIconNamed(@"keys", 26.0) ?: [UIImage systemImageNamed:@"rectangle.3.group"];
            content.imageProperties.tintColor = UIColor.systemIndigoColor;
            NSUInteger hidden = STActionBarHiddenMask();
            NSUInteger shown = 0;
            for (NSUInteger i = 0; i < ST_ACTION_BAR_COUNT; i++)
                if (!(hidden & (1u << i))) shown++;
            content.secondaryText =
                [NSString stringWithFormat:@"已显示 %lu / %d 个按键",
                 (unsigned long)shown, ST_ACTION_BAR_COUNT];
        } else if (path.row == 9) {
            content.text = @"底部按键选择";
            content.image = STSettingIconNamed(@"keys", 26.0) ?: [UIImage systemImageNamed:@"rectangle.bottomthird.inset.filled"];
            content.imageProperties.tintColor = UIColor.systemTealColor;
            NSUInteger hidden = STBottomBarHiddenMask();
            NSUInteger shown = 0;
            for (NSUInteger i = 0; i < ST_BOTTOM_BAR_COUNT; i++)
                if (i != ST_BOTTOM_BAR_CLOSE_ID && !(hidden & (1u << i))) shown++;
            content.secondaryText =
                [NSString stringWithFormat:@"已显示 %lu / 7 个按键 · 关闭固定最后",
                 (unsigned long)shown];
        } else if (path.row == 10) {
            content.text = @"OCR 服务";
            content.image = [UIImage systemImageNamed:@"text.viewfinder"];
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            content.secondaryText = [NSString stringWithFormat:@"%@ · %@",
                STOCRServiceTitles()[(NSUInteger)STOCRServiceValue()],
                STOCRLanguageTitles()[(NSUInteger)STOCRLanguageValue()]];
        } else if (path.row == 11) {
            content.text = @"翻译服务";
            content.image = [UIImage systemImageNamed:@"character.bubble"];
            content.imageProperties.tintColor = UIColor.systemGreenColor;
            STTranslateService service = STTranslateServiceValue();
            content.secondaryText = service == STTranslateServiceOff
                ? @"关闭"
                : [NSString stringWithFormat:@"%@ · 译为%@",
                   STTranslateServiceTitles()[(NSUInteger)service],
                   STTranslateTargetTitles()[(NSUInteger)STTranslateTargetValue()]];
        } else if (path.row == 12) {
            content.text = @"URL 按键";
            content.image = [UIImage systemImageNamed:@"link"];
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
            NSString *tap = STURLButtonTapLink(), *lng = STURLButtonLongLink();
            content.secondaryText = (tap.length || lng.length)
                ? [NSString stringWithFormat:@"点按 %@ · 长按 %@",
                   tap.length ? tap : @"URL套壳", lng.length ? lng : @"URL编辑"]
                : @"点按 URL套壳 · 长按 URL编辑（可自定义链接）";
        } else {
            content.text = @"外观";
            content.image = [UIImage systemImageNamed:@"paintpalette"];
            content.imageProperties.tintColor = UIColor.systemPinkColor;
            content.secondaryText = @"动作卡片背景颜色 · 选区框颜色";
        }
        cell.accessoryView = STDisclosureAccessoryView();
    } else {
        content.text = @"关于截图工具";
        content.image = STSettingIconNamed(@"info", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        NSString *version = [[NSBundle bundleForClass:self.class] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"1.0.2";
        content.secondaryText = [@"v" stringByAppendingString:version];
        cell.accessoryView = STDisclosureAccessoryView();
    }
    cell.contentConfiguration = content;
    return cell;
}
@end


@implementation STCCGlyphSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"控制中心图标";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 3; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return @"调节控制中心里「套壳」「编辑」「长截图」模块的图标大小（图标始终居中显示）。重新打开控制中心后生效。";
}
- (UISlider *)sliderWithValue:(CGFloat)value tag:(NSInteger)tag {
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 130, 32)];
    slider.minimumValue = 0.5;
    slider.maximumValue = 1.5;
    slider.value = value;
    slider.tag = tag;
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    return slider;
}
- (UIView *)sliderBox:(UISlider *)slider {
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 32)];
    [box addSubview:slider];
    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(134, 0, 46, 32)];
    value.tag = 900;
    value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    value.textColor = UIColor.secondaryLabelColor;
    value.textAlignment = NSTextAlignmentRight;
    value.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
    [box addSubview:value];
    return box;
}
- (CGFloat)storedScaleForKey:(CFStringRef)key {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    CGFloat cur = [v isKindOfClass:NSNumber.class] && [v doubleValue] > 0.01 ? [v doubleValue] : 1.0;
    return MAX(0.5, MIN(1.5, cur));
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        content.text = @"套壳图标大小";
        content.image = STSettingIconNamed(@"frame", 26.0);
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        cell.accessoryView = [self sliderBox:[self sliderWithValue:[self storedScaleForKey:ST_CC_FRAME_GLYPH_SCALE_KEY] tag:0]];
    } else if (path.row == 1) {
        content.text = @"编辑图标大小";
        content.image = STSettingIconNamed(@"mkEditCrop", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        cell.accessoryView = [self sliderBox:[self sliderWithValue:[self storedScaleForKey:ST_CC_EDIT_GLYPH_SCALE_KEY] tag:1]];
    } else {
        content.text = @"长截图图标大小";
        content.image = STSettingIconNamed(@"long", 26.0);
        content.imageProperties.tintColor = UIColor.systemTealColor;
        cell.accessoryView = [self sliderBox:[self sliderWithValue:[self storedScaleForKey:ST_CC_LONG_GLYPH_SCALE_KEY] tag:2]];
    }
    content.secondaryText = @"居中显示 · 50% – 150%";
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
- (void)sliderChanged:(UISlider *)slider {
    CFStringRef key = slider.tag == 0 ? ST_CC_FRAME_GLYPH_SCALE_KEY : (slider.tag == 1 ? ST_CC_EDIT_GLYPH_SCALE_KEY : ST_CC_LONG_GLYPH_SCALE_KEY);
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(slider.value), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel) valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
    STPost(ST_CHANGED);
}
@end

@implementation STKeyboardDiagnosticsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"调试与诊断";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 58;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.8 target:self selector:@selector(refreshLog) userInfo:nil repeats:YES];
    [self refreshLog];
    STDiagLog(@"diagnostics page opened");
}
- (void)dealloc { [self.refreshTimer invalidate]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return section == 0 ? 4 : 1; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return section == 0 ? @"键盘诊断" : @"实时诊断日志"; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return section == 0 ? @"先点「开始新一轮诊断」，返回编辑器点「文字」复现一次，再回这里点刷新/复制/分享日志。日志只记录进程、scene、窗口、first responder 和键盘是否显示，不记录输入文字。" : @"多个进程会写入同一日志，最大约 64 KB。可长按下方日志文字选择复制。";
}
- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path { return path.section == 1 ? 420.0 : UITableViewAutomaticDimension; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 0) {
        NSArray<NSString *> *titles = @[@"开始新一轮诊断（清空旧日志）", @"刷新日志", @"复制日志", @"分享 / 导出日志"];
        NSArray<NSString *> *icons = @[@"record", @"reset", @"copy", @"download"];
        NSArray<UIColor *> *colors = @[UIColor.systemRedColor, UIColor.systemBlueColor, UIColor.systemTealColor, UIColor.systemIndigoColor];
        UIListContentConfiguration *c = [cell defaultContentConfiguration];
        c.text = titles[path.row]; c.image = STSettingIconNamed(icons[path.row], 24.0); c.imageProperties.tintColor = colors[path.row];
        cell.contentConfiguration = c; cell.accessoryView = STDisclosureAccessoryView();
        return cell;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0,0,table.bounds.size.width,420)];
    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(12,4,box.bounds.size.width-24,20)];
    self.statusLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [box addSubview:self.statusLabel];
    self.logView = [[UITextView alloc] initWithFrame:CGRectMake(8,28,box.bounds.size.width-16,384)];
    self.logView.editable = NO; self.logView.selectable = YES;
    self.logView.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.logView.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.logView.layer.cornerRadius = 10;
    self.logView.textContainerInset = UIEdgeInsetsMake(8,8,8,8);
    [box addSubview:self.logView];
    [cell.contentView addSubview:box];
    [self refreshLog];
    return cell;
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refreshLog]; }
- (void)refreshLog {
    NSString *combined = STSettingsDiagLogText();
    BOOL hasLog = combined.length > 0;
    NSString *text = hasLog ? combined : @"（暂无日志。点「开始新一轮诊断」，再去编辑器复现一次。）";
    if (self.statusLabel) self.statusLabel.text = [NSString stringWithFormat:@"%@ · %@", hasLog ? @"监控中" : @"等待事件", STSettingsDiagLogPath()];
    if (self.logView && ![self.logView.text isEqualToString:text]) {
        BOOL bottom = self.logView.contentOffset.y + self.logView.bounds.size.height >= self.logView.contentSize.height - 24;
        self.logView.text = text;
        if (bottom) [self.logView scrollRangeToVisible:NSMakeRange(self.logView.text.length,0)];
    }
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section != 0) return;
    if (path.row == 0) {
        STSettingsDiagLogClear();
        STDiagLog(@"=== keyboard diagnostics started ===");
        [self refreshLog];
    } else if (path.row == 1) {
        [self refreshLog];
    } else {
        NSString *text = STSettingsDiagLogText();
        if (!text.length) text = @"（暂无诊断日志）";
        if (path.row == 2) {
            UIPasteboard.generalPasteboard.string = text;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"诊断日志已复制" message:@"请回到编辑器点「文字」复现一次，再回此页复制日志并发送给开发者。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            NSString *exportPath = @"/tmp/screenshottools_diag_export.log";
            [text writeToFile:exportPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:exportPath]] applicationActivities:nil];
            if (share.popoverPresentationController) share.popoverPresentationController.sourceView = self.view;
            [self presentViewController:share animated:YES completion:nil];
        }
    }
}
@end

@implementation STKeyFeaturesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键功能显示与调整";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.frameSwitch = [self makeSwitch:@"显示套壳按键"];
    self.longSwitch = [self makeSwitch:@"显示长截图按键"];
    self.editSwitch = [self makeSwitch:@"显示图片编辑按键"];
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
    self.longSwitch.on = STRawEnabled(ST_LONG_KEY);
    self.editSwitch.on = STRawEnabled(ST_EDIT_KEY);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_FRAME_KEY;
    if (sender == self.longSwitch) key = ST_LONG_KEY;
    else if (sender == self.editSwitch) key = ST_EDIT_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 5; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (NSString *)orderSummary {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ORDER_KEY, ST_DOMAIN));
    NSArray *order = [stored isKindOfClass:NSArray.class] ? stored : @[@"frame", @"edit", @"long"];
    NSDictionary *names = @{@"frame": @"套壳", @"edit": @"编辑", @"long": @"长截图"};
    NSMutableArray *parts = [NSMutableArray array];
    for (id key in order) if (names[key]) [parts addObject:names[key]];
    return [parts componentsJoinedByString:@" › "];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row < 3) {
        NSArray<NSString *> *titles = @[@"显示套壳按键", @"显示长截图按键", @"显示图片编辑按键"];
        NSArray<NSString *> *icons = @[@"frame", @"long", @"edit"];
        NSArray<UIColor *> *colors = @[UIColor.systemIndigoColor, UIColor.systemTealColor, UIColor.systemOrangeColor];
        NSArray<UISwitch *> *switches = @[self.frameSwitch, self.longSwitch, self.editSwitch];
        content.text = titles[(NSUInteger)path.row];
        content.image = STSettingIconNamed(icons[(NSUInteger)path.row], 26.0);
        content.imageProperties.tintColor = colors[(NSUInteger)path.row];
        cell.contentConfiguration = content;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = switches[(NSUInteger)path.row];
        return cell;
    }
    if (path.row == 1) {
        content.text = @"按键排序";
        content.image = STSettingIconNamed(@"sort", 26.0);
        content.imageProperties.tintColor = UIColor.systemGrayColor;
        content.secondaryText = [self orderSummary];
    } else {
        content.text = @"按键位置与背景";
        content.image = STSettingIconNamed(@"tuning", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        content.secondaryText = @"位置 · 颜色 · 动画";
    }
    cell.contentConfiguration = content;
    cell.accessoryView = STDisclosureAccessoryView();
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 1) {
        STButtonOrderController *order = [[STButtonOrderController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:order animated:YES];
    } else if (path.row == 4) {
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
    self.askLongDeleteSwitch.on = STAskDeleteOption(ST_ASK_DELETE_LONG_KEY);
    self.askEditDeleteSwitch.on = STAskDeleteOption(ST_ASK_DELETE_EDIT_KEY);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_REC_ASK_KEY;
    if (sender == self.askFrameDeleteSwitch) key = ST_ASK_DELETE_FRAME_KEY;
    else if (sender == self.askLongDeleteSwitch) key = ST_ASK_DELETE_LONG_KEY;
    else if (sender == self.askEditDeleteSwitch) key = ST_ASK_DELETE_EDIT_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 4; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        content.text = @"套壳时询问 BGM";
        content.image = STSettingIconNamed(@"music", 26.0);
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        cell.accessoryView = self.askBGMSwitch;
    } else if (path.row == 1) {
        content.text = @"套壳询问删除原图";
        content.image = STSettingIconNamed(@"frame", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        cell.accessoryView = self.askFrameDeleteSwitch;
    } else if (path.row == 2) {
        content.text = @"长截图询问删除原图";
        content.image = STSettingIconNamed(@"long", 26.0);
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        cell.accessoryView = self.askLongDeleteSwitch;
    } else {
        content.text = @"图片编辑询问删除原图";
        content.image = STSettingIconNamed(@"edit", 26.0);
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
    self.longNoKeepSwitch.on = STFlag(ST_LONG_NO_KEEP_ORIGINAL_KEY, NO);
    self.editNoKeepSwitch.on = STFlag(ST_EDIT_NO_KEEP_ORIGINAL_KEY, NO);
    self.recNoKeepVideoSwitch.on = STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_FRAME_NO_KEEP_ORIGINAL_KEY;
    if (sender == self.longNoKeepSwitch) key = ST_LONG_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.editNoKeepSwitch) key = ST_EDIT_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.recNoKeepVideoSwitch) key = ST_REC_NO_KEEP_VIDEO_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 4; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    NSArray<NSString *> *titles = @[@"套壳不保留原图", @"长截图不保留原图", @"图片编辑不保留原图", @"录屏套壳不保留原视频"];
    NSArray<NSString *> *icons = @[@"frame", @"long", @"edit", @"record"];
    NSArray<UIColor *> *colors = @[UIColor.systemIndigoColor, UIColor.systemTealColor, UIColor.systemOrangeColor, UIColor.systemRedColor];
    NSArray<UISwitch *> *switches = @[self.frameNoKeepSwitch, self.longNoKeepSwitch, self.editNoKeepSwitch, self.recNoKeepVideoSwitch];
    NSInteger row = MIN((NSInteger)path.row, (NSInteger)3);
    content.text = titles[(NSUInteger)row];
    content.image = STSettingIconNamed(icons[(NSUInteger)row], 26.0);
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
    self.urlSwitch = [self makeSwitch:@"URL套壳"];
    self.urlEditSwitch = [self makeSwitch:@"URL编辑"];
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
    self.urlSwitch.on = STFlag(ST_URL_FRAME_KEY, NO);
    self.urlEditSwitch.on = STFlag(ST_URL_EDIT_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_REC_BGM_MUTE_KEY;
    if (sender == self.recSwitch) key = ST_REC_KEY;
    else if (sender == self.urlSwitch) key = ST_URL_FRAME_KEY;
    else if (sender == self.urlEditSwitch) key = ST_URL_EDIT_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    if (sender == self.urlSwitch || sender == self.urlEditSwitch) [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSArray<NSString *> *)rowModesForSection:(NSInteger)section {
    if (section == 0) return @[@"frame", @"result", @"bgm"];
    NSMutableArray<NSString *> *modes = [NSMutableArray array];
    [modes addObject:@"url"];
    if (STFlag(ST_URL_FRAME_KEY, NO)) [modes addObject:@"urlLink"];
    [modes addObject:@"urlEdit"];
    if (STFlag(ST_URL_EDIT_KEY, NO)) [modes addObject:@"urlEditLink"];
    [modes addObject:@"rec"];
    [modes addObject:@"mute"];
    return modes;
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self rowModesForSection:section].count;
}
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
    NSString *mode = [self rowModesForSection:path.section][path.row];
    if ([mode isEqualToString:@"frame"]) {
        content.text = @"套壳选择";
        content.image = STSettingIconNamed(@"gallery", 26.0);
        content.imageProperties.tintColor = UIColor.systemIndigoColor;
        NSString *uid = STSelectedFrame();
        BOOL builtin = [uid isEqualToString:ST_BUILTIN_ID];
        NSString *folderName = uid && !builtin ? STFrameFolder(uid).lastPathComponent : nil;
        content.secondaryText = !uid ? @"请点选素材" : builtin ? @"内置极窄边框" : (folderName.length ? folderName : @"自定义");
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"result"]) {
        content.text = @"套壳结果";
        content.image = STSettingIconNamed(@"gallery", 26.0);
        content.imageProperties.tintColor = UIColor.systemPinkColor;
        content.secondaryText = [NSString stringWithFormat:@"%@（不再悬浮贴图）",
            STFrameResultDestinationTitle(STFrameResultDestinationValue())];
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"bgm"]) {
        content.text = @"导入 BGM";
        content.image = STSettingIconNamed(@"music", 26.0);
        content.imageProperties.tintColor = UIColor.systemGreenColor;
        NSArray<NSURL *> *bgms = STBGMURLs();
        content.secondaryText = bgms.count ? [NSString stringWithFormat:@"已导入 %lu 首 · %@", (unsigned long)bgms.count, bgms.firstObject.lastPathComponent] : @"未导入（可多选）";
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"url"]) {
        content.text = @"URL套壳";
        content.image = STSettingIconNamed(@"url", 26.0);
        content.imageProperties.tintColor = UIColor.systemBlueColor;
        content.secondaryText = @"打开链接即给当前截图套壳";
        cell.accessoryView = self.urlSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([mode isEqualToString:@"urlLink"]) {
        content.text = [NSString stringWithFormat:@"链接：%@", STURLFrameLink()];
        content.image = STSettingIconNamed(@"url", 26.0);
        content.imageProperties.tintColor = UIColor.systemTealColor;
        content.secondaryText = @"点按修改（清空=恢复默认）";
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"urlEdit"]) {
        content.text = @"URL编辑";
        content.image = STSettingIconNamed(@"url", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        content.secondaryText = @"打开链接即编辑当前截图";
        cell.accessoryView = self.urlEditSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([mode isEqualToString:@"urlEditLink"]) {
        content.text = [NSString stringWithFormat:@"链接：%@", STURLEditLink()];
        content.image = STSettingIconNamed(@"url", 26.0);
        content.imageProperties.tintColor = UIColor.systemTealColor;
        content.secondaryText = @"点按修改（清空=恢复默认）";
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"rec"]) {
        content.text = @"启用录屏套壳";
        content.image = STSettingIconNamed(@"record", 26.0);
        content.imageProperties.tintColor = UIColor.systemRedColor;
        cell.accessoryView = self.recSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        content.text = @"导入 BGM 不保留原视频音频";
        content.image = STSettingIconNamed(@"volumeoff", 26.0);
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        cell.accessoryView = self.bgmMuteSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    NSString *mode = [self rowModesForSection:path.section][path.row];
    if ([mode isEqualToString:@"frame"]) {
        STFrameLibraryController *library = [[STFrameLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if ([mode isEqualToString:@"result"]) {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"套壳结果" message:@"套壳成品去向"
            preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        for (NSInteger dest = 0; dest < 3; dest++) {
            NSString *title = STFrameResultDestinationTitle(dest);
            if (dest == STFrameResultDestinationValue())
                title = [title stringByAppendingString:@" ✓"];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                style:UIAlertActionStyleDefault
              handler:^(UIAlertAction *a) {
                CFPreferencesSetAppValue(ST_FRAME_RESULT_KEY,
                    (__bridge CFPropertyListRef)@(dest), ST_DOMAIN);
                CFPreferencesAppSynchronize(ST_DOMAIN);
                STPost(ST_CHANGED);
                [weakSelf.tableView reloadData];
              }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        if (sheet.popoverPresentationController) {
            UITableViewCell *cell = [table cellForRowAtIndexPath:path];
            sheet.popoverPresentationController.sourceView = cell ?: table;
            sheet.popoverPresentationController.sourceRect =
                cell ? cell.bounds : CGRectMake(0, 0, 1, 1);
        }
        [self presentViewController:sheet animated:YES completion:nil];
    } else if ([mode isEqualToString:@"bgm"]) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:NO];
        picker.delegate = self;
        picker.allowsMultipleSelection = YES;
        [self presentViewController:picker animated:YES completion:nil];
    } else if ([mode isEqualToString:@"urlLink"]) {
        [self editURLLinkForKey:ST_URL_FRAME_LINK_KEY editMode:NO];
    } else if ([mode isEqualToString:@"urlEditLink"]) {
        [self editURLLinkForKey:ST_URL_EDIT_LINK_KEY editMode:YES];
    }
}
- (void)editURLLinkForKey:(CFStringRef)key editMode:(BOOL)editMode {
    NSString *defaultLink = editMode ? @"ntonia://bj" : @"ntonia://tk";
    NSString *title = editMode ? @"URL编辑链接" : @"URL套壳链接";
    NSString *hint = editMode
        ? @"打开这个链接会直接进入当前截图的编辑界面。默认 ntoria://bj；可清空恢复默认，也可自定义任意链接（如 myscheme://edit）。"
        : @"打开这个链接就会给当前截图套壳（同点悬浮「套壳」按键）。默认 ntoria://tk；可清空恢复默认，也可自定义任意链接（如 myscheme://tk）。";
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSString *current = [stored isKindOfClass:NSString.class] && [(NSString *)stored length] ? stored : defaultLink;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:hint preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = current;
        field.placeholder = defaultLink;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.keyboardType = UIKeyboardTypeURL;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        CFPreferencesSetAppValue(key, NULL, ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
        [weakSelf.tableView reloadData];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *text = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSRange schemeSep = [text rangeOfString:@"://"];
        BOOL validLink = schemeSep.location != NSNotFound && schemeSep.location > 0 && text.length > schemeSep.location + 3;
        if (!text.length || [text.lowercaseString isEqualToString:defaultLink.lowercaseString]) {
            CFPreferencesSetAppValue(key, NULL, ST_DOMAIN);   // 清空或等于默认 → 恢复默认链接
        } else if (!validLink) {
            [weakSelf showMessage:@"请输入完整链接（包含 :// 且协议名非空），例如 ntoria://tk 或 myscheme://tk。"];
            return;
        } else {
            // 不能与另一条链接相同（否则无法区分套壳/编辑）
            CFStringRef otherKey = editMode ? ST_URL_FRAME_LINK_KEY : ST_URL_EDIT_LINK_KEY;
            NSString *otherDefault = editMode ? @"ntonia://tk" : @"ntonia://bj";
            id otherStored = CFBridgingRelease(CFPreferencesCopyAppValue(otherKey, ST_DOMAIN));
            NSString *otherLink = [otherStored isKindOfClass:NSString.class] && [(NSString *)otherStored length] ? otherStored : otherDefault;
            if ([text.lowercaseString isEqualToString:[otherLink lowercaseString]]) {
                [weakSelf showMessage:@"这条链接和另一条（URL套壳/URL编辑）相同了，请换一个。"];
                return;
            }
            CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)text, ST_DOMAIN);
        }
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
        [weakSelf.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{ [alert.textFields.firstObject becomeFirstResponder]; });
    }];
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


@interface STWatermarkSegmentedCell : UITableViewCell
@property(nonatomic,strong) UILabel *titleLabel;
@property(nonatomic,strong) UILabel *detailLabel;
@property(nonatomic,strong) UISegmentedControl *segmented;
@end

@implementation STWatermarkSegmentedCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.titleLabel = [[UILabel alloc] init];
        self.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        self.titleLabel.textColor = UIColor.labelColor;
        [self.contentView addSubview:self.titleLabel];
        self.segmented = [[UISegmentedControl alloc] initWithItems:@[]];
        [self.contentView addSubview:self.segmented];
        self.detailLabel = [[UILabel alloc] init];
        self.detailLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        self.detailLabel.textColor = UIColor.secondaryLabelColor;
        self.detailLabel.numberOfLines = 1;
        self.detailLabel.adjustsFontSizeToFitWidth = YES;
        self.detailLabel.minimumScaleFactor = 0.8;
        [self.contentView addSubview:self.detailLabel];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.contentView.bounds);
    self.titleLabel.frame = CGRectMake(16, 8, w - 32, 20);
    self.segmented.frame = CGRectMake(16, 32, w - 32, 34);
    self.detailLabel.frame = CGRectMake(16, 70, w - 32, 16);
}
@end

@interface STWatermarkResultPreviewController : UIViewController <UIScrollViewDelegate>
@property(nonatomic,strong) UIImage *image;
@property(nonatomic,copy) NSString *info;
@property(nonatomic,strong) UIScrollView *scrollView;
@property(nonatomic,strong) UIImageView *imageView;
@end

@implementation STWatermarkResultPreviewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"水印预览";
    self.view.backgroundColor = UIColor.blackColor;
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.delegate = self;
    self.scrollView.minimumZoomScale = 1.0;
    self.scrollView.maximumZoomScale = 6.0;
    self.scrollView.bouncesZoom = YES;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.showsHorizontalScrollIndicator = NO;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scrollView];
    self.imageView = [[UIImageView alloc] init];
    self.imageView.image = self.image;
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [self.scrollView addSubview:self.imageView];
    UILabel *caption = [[UILabel alloc] init];
    caption.text = self.info;
    caption.textColor = UIColor.whiteColor;
    caption.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    caption.numberOfLines = 0;
    caption.textAlignment = NSTextAlignmentCenter;
    caption.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:caption];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [caption.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8],
        [caption.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [caption.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:caption.topAnchor constant:-8],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
    ]];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [self.scrollView addGestureRecognizer:doubleTap];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.scrollView.zoomScale <= 1.001) {
        self.imageView.frame = self.scrollView.bounds;
        self.scrollView.contentSize = self.scrollView.bounds.size;
    }
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView { return self.imageView; }
- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    // 缩小/放大后把图片保持在滚动视图中间。
    CGFloat w = scrollView.bounds.size.width, h = scrollView.bounds.size.height;
    CGFloat cw = scrollView.contentSize.width, ch = scrollView.contentSize.height;
    UIEdgeInsets inset = UIEdgeInsetsMake(MAX(0, (h - ch) / 2.0), MAX(0, (w - cw) / 2.0), 0, 0);
    scrollView.contentInset = inset;
}
- (void)handleDoubleTap:(UITapGestureRecognizer *)recognizer {
    if (self.scrollView.zoomScale > 1.001) {
        [self.scrollView setZoomScale:1.0 animated:YES];
    } else {
        CGPoint location = [recognizer locationInView:self.imageView];
        CGFloat scale = 2.5;
        CGSize size = self.scrollView.bounds.size;
        [self.scrollView zoomToRect:CGRectMake(location.x - size.width / (2 * scale), location.y - size.height / (2 * scale), size.width / scale, size.height / scale) animated:YES];
    }
}
@end

@implementation STWatermarkSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"水印功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.shotWatermarkSwitch = [self makeSwitch:@"截图水印"];
    self.frameWatermarkSwitch = [self makeSwitch:@"套壳水印"];
    self.longWatermarkSwitch = [self makeSwitch:@"长截图水印"];
    self.recWatermarkSwitch = [self makeSwitch:@"录屏套壳水印"];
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
    STMigrateLegacyWatermarkIfNeeded();
    STMigrateLegacyAssetFoldersIfNeeded();
    STWatermarkSyncAllMarkers();
    [self refreshSwitches];
    [self.tableView reloadData];
}
- (void)refreshSwitches {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.shotWatermarkSwitch.on = STWatermarkShotEnabled();
    self.frameWatermarkSwitch.on = STWatermarkFrameEnabled();
    self.longWatermarkSwitch.on = STWatermarkLongEnabled();
    self.recWatermarkSwitch.on = STWatermarkRecEnabled();
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_WATERMARK_FRAME_KEY;
    if (sender == self.shotWatermarkSwitch) key = ST_WATERMARK_SHOT_KEY;
    else if (sender == self.longWatermarkSwitch) key = ST_WATERMARK_LONG_KEY;
    else if (sender == self.recWatermarkSwitch) key = ST_WATERMARK_REC_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STWatermarkSyncAllMarkers();
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 10; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    // 上次截图处理时的水印诊断（截图服务写）。
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id diagValue = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("STWatermarkLastDiag"), ST_DOMAIN));
    NSString *debug = [diagValue isKindOfClass:NSString.class] ? diagValue : nil;
    if (!debug.length) {
        for (NSString *dir in STWatermarkFallbackDirs()) {
            debug = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"wm.debug"] encoding:NSUTF8StringEncoding error:nil];
            if (debug.length) break;
        }
    }
    return debug.length ? [@"上次截图水印诊断：" stringByAppendingString:debug] : nil;
}
- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    if (path.row == 4 || path.row == 5) return 92.0;
    return UITableViewAutomaticDimension;
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)modeSegmentChanged:(UISegmentedControl *)seg {
    NSInteger mode = seg.selectedSegmentIndex == 1 ? STWatermarkModeAfterFrame : STWatermarkModeBeforeFrame;
    CFPreferencesSetAppValue(ST_WATERMARK_MODE_KEY, (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STWatermarkSyncAllMarkers();
    STPost(ST_CHANGED);
    [self.tableView reloadData];
}
- (void)blendSegmentChanged:(UISegmentedControl *)seg {
    NSInteger mode = seg.selectedSegmentIndex;
    if (mode < STWatermarkBlendNormal || mode > STWatermarkBlendBlur) mode = STWatermarkBlendNormal;
    CFPreferencesSetAppValue(ST_WATERMARK_BLEND_KEY, (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STWatermarkSyncAllMarkers();
    STPost(ST_CHANGED);
    [self.tableView reloadData];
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
    CFStringRef key = slider.tag == 1 ? ST_WATERMARK_OPACITY_KEY : ST_WATERMARK_BLUR_KEY;
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(value), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STWatermarkSyncAllMarkers();
    STPost(ST_CHANGED);
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel) {
        valueLabel.text = slider.tag == 2 ? [NSString stringWithFormat:@"%d%%", (int)round(value)]
                                          : [NSString stringWithFormat:@"%d%%", (int)round(value * 100)];
    }
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.row == 9) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"预览水印效果";
        content.image = STSettingIconNamed(@"watermarkPhoto", 26.0);
        content.imageProperties.tintColor = UIColor.systemTealColor;
        content.secondaryText = STWatermarkReady() ? @"用示例图预览水印" : @"未选择素材";
        cell.accessoryView = STDisclosureAccessoryView();
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.row < 4) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        NSArray<NSString *> *titles = @[@"截图水印", @"套壳水印", @"长截图水印", @"录屏套壳水印"];
        NSArray<NSString *> *icons = @[@"gallery", @"frame", @"long", @"record"];
        NSArray<UIColor *> *colors = @[UIColor.systemBlueColor, UIColor.systemIndigoColor, UIColor.systemTealColor, UIColor.systemRedColor];
        NSArray<UISwitch *> *switches = @[self.shotWatermarkSwitch, self.frameWatermarkSwitch, self.longWatermarkSwitch, self.recWatermarkSwitch];
        NSUInteger row = (NSUInteger)path.row;
        content.text = titles[row];
        content.image = STSettingIconNamed(icons[row], 26.0);
        content.imageProperties.tintColor = colors[row];
        cell.contentConfiguration = content;
        cell.accessoryView = switches[row];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.row == 4 || path.row == 5) {
        STWatermarkSegmentedCell *cell = [table dequeueReusableCellWithIdentifier:@"seg"];
        if (!cell) cell = [[STWatermarkSegmentedCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"seg"];
        if (path.row == 4) {
            cell.titleLabel.text = @"水印模式";
            if (cell.segmented.numberOfSegments != 2) {
                [cell.segmented removeAllSegments];
                [cell.segmented insertSegmentWithTitle:@"壳内" atIndex:0 animated:NO];
                [cell.segmented insertSegmentWithTitle:@"壳外" atIndex:1 animated:NO];
                [cell.segmented addTarget:self action:@selector(modeSegmentChanged:) forControlEvents:UIControlEventValueChanged];
            }
            cell.segmented.selectedSegmentIndex = STWatermarkModeValue() == STWatermarkModeAfterFrame ? 1 : 0;
            cell.detailLabel.text = STWatermarkModeTitle(STWatermarkModeValue());
        } else {
            cell.titleLabel.text = @"水印混合模式";
            if (cell.segmented.numberOfSegments != 5) {
                [cell.segmented removeAllSegments];
                NSArray<NSString *> *blendTitles = @[@"正常", @"叠加", @"滤色", @"柔光", @"高斯模糊"];
                for (NSUInteger i = 0; i < blendTitles.count; i++) [cell.segmented insertSegmentWithTitle:blendTitles[i] atIndex:(NSInteger)i animated:NO];
                [cell.segmented addTarget:self action:@selector(blendSegmentChanged:) forControlEvents:UIControlEventValueChanged];
            }
            cell.segmented.selectedSegmentIndex = STWatermarkBlendModeValue();
            cell.detailLabel.text = STWatermarkBlendModeTitle(STWatermarkBlendModeValue());
        }
        return cell;
    }
    if (path.row == 6 || path.row == 7) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        BOOL isOpacity = path.row == 6;
        content.text = isOpacity ? @"水印不透明度" : @"高斯模糊强度";
        content.image = STSettingIconNamed(isOpacity ? @"watermarkOpacity" : @"watermarkBlur", 26.0);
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
        valueLabel.text = isOpacity ? [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)]
                                    : [NSString stringWithFormat:@"%d%%", (int)round(slider.value)];
        [box addSubview:valueLabel];
        cell.contentConfiguration = content;
        cell.accessoryView = box;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
    content.text = @"选择水印素材";
    content.image = STSettingIconNamed(@"watermarkPhoto", 26.0);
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
    cell.accessoryView = STDisclosureAccessoryView();
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 8) {
        STWatermarkLibraryController *library = [[STWatermarkLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if (path.row == 9) {
        [self showWatermarkPreview];
    }
}
- (UIImage *)watermarkSampleImage {
    // 优先用设置包内的示例照片（用户提供）。
    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    UIImage *photo = [UIImage imageNamed:@"watermark_preview.jpg" inBundle:bundle compatibleWithTraitCollection:nil];
    if (photo) return photo;
    CGSize size = CGSizeMake(600, 1000);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[] = {0.20, 0.29, 0.47, 1, 0.09, 0.13, 0.24, 1};
        CGFloat locs[] = {0, 1};
        CGGradientRef gradient = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
        if (gradient) {
            CGContextDrawLinearGradient(cg, gradient, CGPointMake(0, 0), CGPointMake(0, size.height), 0);
            CGGradientRelease(gradient);
        }
        CGColorSpaceRelease(cs);
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.alignment = NSTextAlignmentCenter;
        NSDictionary *attrs = @{NSFontAttributeName: [UIFont systemFontOfSize:44 weight:UIFontWeightBold],
                                NSForegroundColorAttributeName: UIColor.whiteColor,
                                NSParagraphStyleAttributeName: style};
        [@"示例截图\nSample Screenshot" drawInRect:CGRectMake(40, 420, 520, 160) withAttributes:attrs];
    }];
}
- (void)showWatermarkPreview {
    if (!STWatermarkReady()) { [self showMessage:@"还没有水印素材（先到「选择水印素材」导入并启用）。"]; return; }
    UIImage *watermark = STWatermarkLoadImage();
    if (!watermark) { [self showMessage:@"读取水印素材失败。"]; return; }
    UIImage *sample = [self watermarkSampleImage];
    UIImage *result = STWatermarkApplyToImage(sample, watermark);
    STWatermarkResultPreviewController *vc = [STWatermarkResultPreviewController new];
    vc.image = result;
    CGImageRef markCG = watermark.CGImage;
    NSInteger blend = STWatermarkBlendModeValue();
    NSString *hint = (blend == STWatermarkBlendOverlay || blend == STWatermarkBlendScreen || blend == STWatermarkBlendSoftLight)
        ? @"\n提示：叠加/滤色/柔光在白色或很浅的截图上会被冲白（结果几乎看不见水印），浅色画面请用「正常」或「高斯模糊」。"
        : @"";
    vc.info = [NSString stringWithFormat:@"素材 %zux%zu · 模式：%@ · 混合：%@ · 不透明度 %d%% · 模糊 %d%%%@",
               CGImageGetWidth(markCG), CGImageGetHeight(markCG),
               STWatermarkModeValue() == STWatermarkModeAfterFrame ? @"壳外" : @"壳内",
               STWatermarkBlendModeTitle(blend),
               (int)round(STWatermarkOpacityValue() * 100.0),
               (int)round(STWatermarkBlurValue()), hint];
    [self.navigationController pushViewController:vc animated:YES];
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

@interface STWatermarkPreviewController : UIViewController <UIScrollViewDelegate>
@property(nonatomic,strong) UIImage *image;
@property(nonatomic,strong) UIScrollView *scrollView;
@property(nonatomic,strong) UIImageView *imageView;
@end

@implementation STWatermarkPreviewController
// 水印素材查看：支持双指缩放 + 双击放大/还原。
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.delegate = self;
    self.scrollView.minimumZoomScale = 1.0;
    self.scrollView.maximumZoomScale = 8.0;
    self.scrollView.bouncesZoom = YES;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.showsHorizontalScrollIndicator = NO;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scrollView];
    self.imageView = [[UIImageView alloc] initWithImage:self.image];
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [self.scrollView addSubview:self.imageView];
    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"双指缩放 · 双击放大/还原";
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    hint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hint];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hint.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-6],
        [hint.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [hint.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:hint.topAnchor constant:-6],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
    ]];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [self.scrollView addGestureRecognizer:doubleTap];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.scrollView.zoomScale <= 1.001) {
        self.imageView.frame = self.scrollView.bounds;
        self.scrollView.contentSize = self.scrollView.bounds.size;
    }
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView { return self.imageView; }
- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    CGFloat w = scrollView.bounds.size.width, h = scrollView.bounds.size.height;
    CGFloat cw = scrollView.contentSize.width, ch = scrollView.contentSize.height;
    scrollView.contentInset = UIEdgeInsetsMake(MAX(0, (h - ch) / 2.0), MAX(0, (w - cw) / 2.0), 0, 0);
}
- (void)handleDoubleTap:(UITapGestureRecognizer *)recognizer {
    if (self.scrollView.zoomScale > 1.001) {
        [self.scrollView setZoomScale:1.0 animated:YES];
    } else {
        CGPoint location = [recognizer locationInView:self.imageView];
        CGFloat scale = 2.5;
        CGSize size = self.scrollView.bounds.size;
        [self.scrollView zoomToRect:CGRectMake(location.x - size.width / (2 * scale), location.y - size.height / (2 * scale), size.width / scale, size.height / scale) animated:YES];
    }
}
@end

@implementation STWatermarkLibraryController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择水印素材";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.files = @[];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    STMigrateLegacyWatermarkIfNeeded();
    STMigrateLegacyAssetFoldersIfNeeded();
    STWatermarkSyncAllMarkers();
    [self reloadFiles];
}
- (void)reloadFiles {
    self.files = STWatermarkLibraryFiles();
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 2 : (NSInteger)self.files.count;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return nil;
    return self.files.count ? @"水印素材" : @"水印素材（还没有，点上面导入）";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UIImage *)thumbnailForImage:(UIImage *)image side:(CGFloat)side {
    if (!image || !image.CGImage) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGSize size = image.size;
        CGFloat scale = MIN(side / MAX(size.width, 1.0), side / MAX(size.height, 1.0));
        CGFloat w = size.width * scale, h = size.height * scale;
        [image drawInRect:CGRectMake((side - w) / 2.0, (side - h) / 2.0, w, h)];
    }];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        if (path.row == 0) {
            content.text = @"从相册/文件选择";
            content.image = STSettingIconNamed(@"folder", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
        } else {
            content.text = @"导入 ZIP 水印包";
            content.image = STSettingIconNamed(@"filezip", 26.0);
            content.imageProperties.tintColor = UIColor.systemTealColor;
        }
        cell.contentConfiguration = content;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    static NSString *reuse = @"wmItem";
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:reuse];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
    if ((NSUInteger)path.row >= self.files.count) return cell;
    NSString *file = self.files[(NSUInteger)path.row];
    UIImage *image = [UIImage imageWithContentsOfFile:[STWatermarkLibraryFolder() stringByAppendingPathComponent:file]];
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id active = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ACTIVE_KEY, ST_DOMAIN));
    BOOL on = [active isKindOfClass:NSString.class] && [active isEqualToString:file];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = STWatermarkLibraryDisplayName(file);
    content.secondaryText = on ? @"当前正在使用" : @"点按启用 · 右侧 ⓘ 查看/重命名/删除";
    content.image = [self thumbnailForImage:image side:48.0] ?: STSettingIconNamed(@"watermarkPhoto", 26.0);
    content.imageProperties.maximumSize = CGSizeMake(48, 48);
    content.imageProperties.reservedLayoutSize = CGSizeMake(48, 48);
    if (on) content.textProperties.color = UIColor.systemBlueColor;
    cell.contentConfiguration = content;
    cell.accessoryView = STDetailAccessoryButton(self, @selector(watermarkDetailButtonTapped:));
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        if (path.row == 0) [self showSourceChooser];
        else [self importZip];
        return;
    }
    if ((NSUInteger)path.row >= self.files.count) return;
    [self activateFile:self.files[(NSUInteger)path.row]];
}
- (void)watermarkDetailButtonTapped:(UIButton *)sender {
    UIView *view = sender;
    while (view && ![view isKindOfClass:UITableViewCell.class]) view = view.superview;
    UITableViewCell *cell = (UITableViewCell *)view;
    NSIndexPath *path = cell ? [self.tableView indexPathForCell:cell] : nil;
    if (path) [self tableView:self.tableView accessoryButtonTappedForRowWithIndexPath:path];
}
- (void)tableView:(UITableView *)table accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)path {
    if (path.section != 1 || (NSUInteger)path.row >= self.files.count) return;
    [self showItemActions:self.files[(NSUInteger)path.row]];
}
- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path { return path.section == 1; }
- (void)tableView:(UITableView *)table commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)path {
    if (style != UITableViewCellEditingStyleDelete) return;
    if (path.section != 1 || (NSUInteger)path.row >= self.files.count) return;
    NSString *file = self.files[(NSUInteger)path.row];
    [self deleteFile:file];
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"水印素材" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
#pragma mark - item actions
- (void)showItemActions:(NSString *)file {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:STWatermarkLibraryDisplayName(file) message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看素材" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf viewItem:file]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重命名" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf renameItem:file]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除素材" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf deleteFile:file]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)viewItem:(NSString *)file {
    UIImage *image = [UIImage imageWithContentsOfFile:[STWatermarkLibraryFolder() stringByAppendingPathComponent:file]];
    if (!image) { [self showMessage:@"读取素材失败。"]; return; }
    STWatermarkPreviewController *preview = [STWatermarkPreviewController new];
    preview.image = image;
    preview.title = STWatermarkLibraryDisplayName(file);
    [self.navigationController pushViewController:preview animated:YES];
}
- (void)renameItem:(NSString *)file {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重命名素材" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.text = STWatermarkLibraryDisplayName(file);
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UITextField *field = alert.textFields.firstObject;
        NSString *name = [field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [weakSelf setCustomName:name forFile:file];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)setCustomName:(NSString *)name forFile:(NSString *)file {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_NAMES_KEY, ST_DOMAIN));
    NSMutableDictionary *names = [stored isKindOfClass:NSDictionary.class] ? [stored mutableCopy] : [NSMutableDictionary dictionary];
    if (name.length) names[file] = name;
    else [names removeObjectForKey:file];
    CFPreferencesSetAppValue(ST_WATERMARK_NAMES_KEY, (__bridge CFPropertyListRef)[names copy], ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.tableView reloadData];
}
- (void)deleteFile:(NSString *)file {
    NSString *path = [STWatermarkLibraryFolder() stringByAppendingPathComponent:file];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_NAMES_KEY, ST_DOMAIN));
    if ([stored isKindOfClass:NSDictionary.class] && [(NSDictionary *)stored objectForKey:file]) {
        NSMutableDictionary *names = [stored mutableCopy];
        [names removeObjectForKey:file];
        CFPreferencesSetAppValue(ST_WATERMARK_NAMES_KEY, (__bridge CFPropertyListRef)[names copy], ST_DOMAIN);
    }
    id active = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ACTIVE_KEY, ST_DOMAIN));
    if ([active isKindOfClass:NSString.class] && [active isEqualToString:file]) {
        CFPreferencesSetAppValue(ST_WATERMARK_ACTIVE_KEY, NULL, ST_DOMAIN);
        [[NSFileManager defaultManager] removeItemAtPath:STWatermarkPath() error:nil];
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self ensureActiveSelection];
    [self reloadFiles];
}
#pragma mark - selection
- (void)activateFile:(NSString *)file {
    NSData *data = [NSData dataWithContentsOfFile:[STWatermarkLibraryFolder() stringByAppendingPathComponent:file]];
    if (!data.length) { [self showMessage:@"读取水印素材失败。"]; return; }
    // 无根环境：共享支持目录可能被沙盒挡住无法写入，依次尝试所有回退目录，至少保证有一个可读副本。
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *support = STSharedSupportFolder();
    if (support.length) [dirs addObject:support];
    for (NSString *dir in STWatermarkFallbackDirs()) if (dir.length && ![dirs containsObject:dir]) [dirs addObject:dir];
    BOOL wrote = NO;
    NSError *lastError = nil;
    for (NSString *dir in dirs) {
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSError *error = nil;
        if ([data writeToFile:[dir stringByAppendingPathComponent:@"watermark.png"] options:NSDataWritingAtomic error:&error]) { wrote = YES; }
        else lastError = error;
    }
    if (!wrote) {
        NSString *reason = lastError.localizedDescription ?: @"无法写入水印文件";
        [self showMessage:[NSString stringWithFormat:@"启用该水印素材失败：%@\n目录：%@", reason, support ?: @"(空)"]];
        return;
    }
    CFPreferencesSetAppValue(ST_WATERMARK_ACTIVE_KEY, (__bridge CFPropertyListRef)file, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_WATERMARK_ENABLED_KEY, kCFBooleanTrue, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_WATERMARK_SHOT_KEY, kCFBooleanTrue, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STWatermarkSyncAllMarkers();
    STPost(ST_CHANGED);
    [self.tableView reloadData];
}
- (void)ensureActiveSelection {
    NSArray<NSString *> *files = STWatermarkLibraryFiles();
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id active = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ACTIVE_KEY, ST_DOMAIN));
    BOOL valid = [active isKindOfClass:NSString.class] && [files containsObject:active];
    if (!valid && files.count) [self activateFile:files.firstObject];
}
#pragma mark - import
- (void)showSourceChooser {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"从相册/文件选择" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"从相册选择" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf pickFromPhotos]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件选择" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf pickFromFiles]; });
    }]];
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


@implementation STActionBarSettingsController
- (NSString *)barTitle { return @"动作条按键选择"; }
- (NSArray<NSString *> *)actionTitles {
    return @[@"贴图", @"复制", @"保存", @"分享", @"编辑",
             @"套壳", @"OCR", @"扫码", @"历史", @"关闭", @"URL", @"翻译"];
}
- (NSInteger)buttonCount { return ST_ACTION_BAR_COUNT; }
- (NSUInteger)hiddenMask { return STActionBarHiddenMask(); }
- (CFStringRef)hiddenKey { return ST_ACTION_BAR_HIDDEN_KEY; }
- (NSArray<NSNumber *> *)savedOrder { return STActionBarOrder(); }
- (void)saveOrder:(NSArray<NSNumber *> *)order { STActionBarSaveOrder(order); }
- (NSString *)footerText {
    return @"选择框选动作卡片上显示的按键，至少保留一个；按住开关右边的 ≡ 上下拖动可调整工具行顺序。历史与关闭显示在卡片顶行右侧，开关同样控制其显示；关闭「关闭」按键后，仍可点底部条关闭键取消框选。";
}
- (NSArray<NSNumber *> *)allActionIDs {
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    for (NSInteger i = 0; i < [self buttonCount]; i++) [ids addObject:@(i)];
    return ids;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self barTitle];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.order = [[self savedOrder] mutableCopy];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.dragSnapshot) self.order = [[self savedOrder] mutableCopy];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return [self buttonCount];
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return [self footerText];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSInteger action = self.order[(NSUInteger)path.row].integerValue;
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = [self actionTitles][(NSUInteger)action];
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    // 右侧：开关 + 拖动排序条（≡），两者触摸区域分开、互不误触。
    UISwitch *toggle = [UISwitch new];
    toggle.tag = action;
    toggle.accessibilityLabel = content.text;
    toggle.on = !([self hiddenMask] & (1u << (NSUInteger)action));
    [toggle addTarget:self action:@selector(toggleChanged:)
     forControlEvents:UIControlEventValueChanged];
    UILabel *grabber = [[UILabel alloc] initWithFrame:CGRectZero];
    grabber.text = @"≡";
    grabber.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
    grabber.textColor = UIColor.tertiaryLabelColor;
    grabber.textAlignment = NSTextAlignmentCenter;
    grabber.userInteractionEnabled = YES;
    grabber.accessibilityLabel = @"拖动排序";
    grabber.accessibilityHint = @"按住上下拖动调整按键顺序";
    UILongPressGestureRecognizer *drag = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(grabberDragged:)];
    drag.minimumPressDuration = 0.18;
    [grabber addGestureRecognizer:drag];
    CGFloat switchW = 51, switchH = 31, grabberW = 40, gap = 6, height = 44;
    UIView *accessory = [[UIView alloc] initWithFrame:
        CGRectMake(0, 0, switchW + gap + grabberW, height)];
    toggle.frame = CGRectMake(0, (height - switchH) / 2.0, switchW, switchH);
    grabber.frame = CGRectMake(switchW + gap, 0, grabberW, height);
    [accessory addSubview:toggle];
    [accessory addSubview:grabber];
    cell.accessoryView = accessory;
    return cell;
}
- (void)toggleChanged:(UISwitch *)sender {
    NSUInteger mask = [self hiddenMask];
    if (sender.on) {
        mask &= ~(1u << (NSUInteger)sender.tag);
    } else {
        NSUInteger next = mask | (1u << (NSUInteger)sender.tag);
        // 至少保留一个按键：关掉最后一个时拒绝并恢复开关。
        NSUInteger allMask = 0;
        for (NSNumber *num in [self allActionIDs])
            allMask |= (1u << (NSUInteger)num.integerValue);
        if ((next & allMask) == allMask) {
            [sender setOn:YES animated:YES];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:[self barTitle]
                                 message:@"至少保留一个按键。"
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        mask = next;
    }
    CFPreferencesSetAppValue([self hiddenKey],
                             (__bridge CFPropertyListRef)@(mask), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
// 按住 ≡ 拖动排序：快照行跟随手指，其它行让位（moveRow 动画），松手保存顺序。
- (void)grabberDragged:(UILongPressGestureRecognizer *)gesture {
    UITableView *table = self.tableView;
    CGPoint point = [gesture locationInView:table];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            if (self.dragSnapshot) return;
            NSIndexPath *path = [table indexPathForRowAtPoint:point];
            UITableViewCell *cell = path ? [table cellForRowAtIndexPath:path] : nil;
            if (!cell) return;
            self.draggingPath = path;
            self.dragTouchOffsetY = point.y - CGRectGetMidY(cell.frame);
            UIView *snapshot = [cell snapshotViewAfterScreenUpdates:NO];
            if (!snapshot) return;
            snapshot.frame = cell.frame;
            snapshot.layer.shadowColor = UIColor.blackColor.CGColor;
            snapshot.layer.shadowOpacity = 0.25;
            snapshot.layer.shadowRadius = 8;
            snapshot.layer.shadowOffset = CGSizeMake(0, 4);
            [table addSubview:snapshot];
            self.dragSnapshot = snapshot;
            cell.hidden = YES;
            table.scrollEnabled = NO;
            [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleMedium]
                impactOccurred];
            [UIView animateWithDuration:0.18 animations:^{
                snapshot.transform = CGAffineTransformMakeScale(1.03, 1.03);
                snapshot.alpha = 0.95;
            }];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (!self.dragSnapshot || !self.draggingPath) return;
            CGFloat minY = CGRectGetMinY([table rectForRowAtIndexPath:
                [NSIndexPath indexPathForRow:0 inSection:0]]);
            CGFloat maxY = CGRectGetMaxY([table rectForRowAtIndexPath:
                [NSIndexPath indexPathForRow:[self buttonCount] - 1 inSection:0]]);
            CGFloat centerY = point.y - self.dragTouchOffsetY;
            centerY = MAX(minY + CGRectGetHeight(self.dragSnapshot.frame) / 2.0,
                          MIN(maxY - CGRectGetHeight(self.dragSnapshot.frame) / 2.0, centerY));
            CGPoint center = self.dragSnapshot.center;
            center.y = centerY;
            self.dragSnapshot.center = center;
            NSIndexPath *target = [table indexPathForRowAtPoint:
                CGPointMake(CGRectGetMidX(table.bounds), centerY)];
            if (target && target.row != self.draggingPath.row) {
                NSNumber *moved = self.order[(NSUInteger)self.draggingPath.row];
                [self.order removeObjectAtIndex:(NSUInteger)self.draggingPath.row];
                [self.order insertObject:moved atIndex:(NSUInteger)target.row];
                [table moveRowAtIndexPath:self.draggingPath toIndexPath:target];
                self.draggingPath = target;
                [table cellForRowAtIndexPath:target].hidden = YES;
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if (!self.dragSnapshot) return;
            UIView *snapshot = self.dragSnapshot;
            NSIndexPath *path = self.draggingPath;
            self.dragSnapshot = nil;
            self.draggingPath = nil;
            table.scrollEnabled = YES;
            // 行已实时移动，结束/取消都保存当前顺序，与界面保持一致。
            [self saveOrder:self.order];
            STPost(ST_CHANGED);
            CGRect finalFrame = path ? [table rectForRowAtIndexPath:path] : snapshot.frame;
            [UIView animateWithDuration:0.22 animations:^{
                snapshot.transform = CGAffineTransformIdentity;
                snapshot.alpha = 1.0;
                snapshot.frame = finalFrame;
            } completion:^(__unused BOOL finished) {
                [snapshot removeFromSuperview];
                if (path) [table cellForRowAtIndexPath:path].hidden = NO;
                [table reloadData];
            }];
            break;
        }
        default:
            break;
    }
}
@end

@implementation STBottomBarSettingsController
- (NSString *)barTitle { return @"底部按键选择"; }
- (NSArray<NSString *> *)actionTitles {
    // 按按键 id 索引（5 关闭固定最后，不在本页列出）
    return @[@"截图", @"套壳", @"长截图", @"OCR", @"URL", @"关闭", @"编辑", @"翻译"];
}
- (NSInteger)buttonCount { return 7; } // 可调 7 键（不含固定关闭）
- (NSArray<NSNumber *> *)allActionIDs { return @[@0, @1, @2, @3, @4, @6, @7]; }
- (NSUInteger)hiddenMask { return STBottomBarHiddenMask(); }
- (CFStringRef)hiddenKey { return ST_BOTTOM_BAR_HIDDEN_KEY; }
- (NSArray<NSNumber *> *)savedOrder {
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    for (NSNumber *num in STBottomBarOrder())
        if (num.integerValue != ST_BOTTOM_BAR_CLOSE_ID) [order addObject:num];
    for (NSNumber *num in [self allActionIDs])
        if (![order containsObject:num]) [order addObject:num];
    return order;
}
- (void)saveOrder:(NSArray<NSNumber *> *)order {
    NSMutableArray<NSNumber *> *full = [order mutableCopy];
    [full removeObject:@(ST_BOTTOM_BAR_CLOSE_ID)];
    [full addObject:@(ST_BOTTOM_BAR_CLOSE_ID)]; // 关闭永远最后
    STBottomBarSaveOrder(full);
}
- (NSString *)footerText {
    return @"选择框选时底部常驻条上显示的按键，至少保留一个；按住开关右边的 ≡ 上下拖动可调整顺序。关闭按键固定在底部条最后，不可隐藏、不可排序。底部按键全部按全屏作用（截图/套壳/长截图/OCR/翻译/URL/编辑均整屏，不受选区影响）。URL 按键默认点按 URL 套壳、长按 URL 编辑，可在设置→URL 按键填写自定义链接。";
}
@end

@implementation STButtonGlowTierController {
    NSMutableArray<UIButton *> *_tierButtons;
    CADisplayLink *_glowLink;
    CGFloat _glowPhase;
}
// 九档选择器（系统风格）：系统底色 + 中性卡片 3x3 网格，只有图标
// 样本本身炫彩流动，卡片/背景不发光、不带饱和色底；选中系统蓝描边
// + 勾。关闭档单独一行在网格上方。
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键图标炫光";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _tierButtons = [NSMutableArray array];
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectZero];
    hint.tag = 7001;
    hint.text = @"只亮按键图标，文字保持普通颜色";
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:hint];
    for (NSInteger tier = 0; tier < 10; tier++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = tier;
        btn.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        btn.layer.cornerRadius = 12;
        btn.layer.cornerCurve = kCACornerCurveContinuous;
        btn.layer.masksToBounds = YES;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = UIColor.separatorColor.CGColor;
        UIImageView *iv = [[UIImageView alloc] initWithImage:
            [[UIImage systemImageNamed:@"camera.viewfinder"]
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        iv.tag = 8002;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [btn addSubview:iv];
        UILabel *name = [[UILabel alloc] initWithFrame:CGRectZero];
        name.tag = 8003;
        name.text = STButtonGlowTierNames()[(NSUInteger)tier];
        name.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        name.textColor = UIColor.labelColor;
        name.textAlignment = NSTextAlignmentCenter;
        name.userInteractionEnabled = NO;
        [btn addSubview:name];
        UILabel *check = [[UILabel alloc] initWithFrame:CGRectZero];
        check.tag = 8004;
        check.text = @"✓";
        check.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        check.textColor = UIColor.systemBlueColor;
        check.textAlignment = NSTextAlignmentCenter;
        check.userInteractionEnabled = NO;
        [btn addSubview:check];
        [btn addTarget:self action:@selector(tierTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:btn];
        [_tierButtons addObject:btn];
    }
    [self refreshTiers];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!_glowLink) {
        _glowLink = [CADisplayLink displayLinkWithTarget:self
                                                selector:@selector(glowTick:)];
        if ([_glowLink respondsToSelector:@selector(setPreferredFrameRateRange:)])
            _glowLink.preferredFrameRateRange = CAFrameRateRangeMake(15, 30, 30);
        [_glowLink addToRunLoop:NSRunLoop.mainRunLoop
                        forMode:NSRunLoopCommonModes];
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_glowLink invalidate];
    _glowLink = nil;
}
- (void)glowTick:(CADisplayLink *)link {
    _glowPhase = fmod(_glowPhase + link.duration / 3.2, 1.0);
    [self refreshTiers];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    CGFloat top = self.view.safeAreaInsets.top + 12;
    UILabel *hint = [self.view viewWithTag:7001];
    hint.frame = CGRectMake(16, top, b.size.width - 32, 20);
    CGFloat margin = 16, gap = 12;
    CGFloat cellW = (b.size.width - margin * 2 - gap * 2) / 3.0;
    CGFloat cellH = cellW * 0.92;
    // 关闭档整行，九档 3x3
    UIButton *off = _tierButtons[0];
    off.frame = CGRectMake(margin, top + 30, b.size.width - margin * 2, 52);
    for (NSInteger tier = 1; tier < 10; tier++) {
        NSInteger idx = tier - 1;
        CGFloat x = margin + (idx % 3) * (cellW + gap);
        CGFloat y = top + 30 + 52 + gap + (idx / 3) * (cellH + gap);
        _tierButtons[(NSUInteger)tier].frame = CGRectMake(x, y, cellW, cellH);
    }
    for (UIButton *btn in _tierButtons) {
        UIImageView *iv = [btn viewWithTag:8002];
        UILabel *name = [btn viewWithTag:8003];
        UILabel *check = [btn viewWithTag:8004];
        if (btn.tag == 0) {
            iv.frame = CGRectMake(18, 13, 26, 26);
            name.frame = CGRectMake(54, 14, 80, 24);
            name.textAlignment = NSTextAlignmentLeft;
            check.frame = CGRectMake(btn.bounds.size.width - 40, 14, 24, 24);
        } else {
            CGFloat w = btn.bounds.size.width, h = btn.bounds.size.height;
            iv.frame = CGRectMake((w - 34) / 2, h * 0.20, 34, 34);
            name.frame = CGRectMake(0, h - 32, w, 22);
            name.textAlignment = NSTextAlignmentCenter;
            check.frame = CGRectMake(w - 30, 6, 22, 22);
        }
    }
}
- (void)refreshTiers {
    NSInteger selected = STButtonGlowTier();
    for (UIButton *btn in _tierButtons) {
        NSInteger tier = btn.tag;
        BOOL isSel = tier == selected;
        // 只图标样本炫彩流动；卡片中性、背景不发光（无 shadow/渐变底）。
        UIColor *solid = STButtonGlowTierColor(tier, _glowPhase);
        btn.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        btn.layer.shadowOpacity = 0;
        btn.layer.shadowRadius = 0;
        btn.layer.borderWidth = isSel ? 2.0 : 1.0;
        btn.layer.borderColor = isSel ? UIColor.systemBlueColor.CGColor
                                      : UIColor.separatorColor.CGColor;
        UIImageView *iv = [btn viewWithTag:8002];
        if (tier == 0) {
            iv.image = [[UIImage systemImageNamed:@"camera.viewfinder"]
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            iv.tintColor = UIColor.secondaryLabelColor;
        } else {
            // 样本同按键：只 logo 笔画渐变着色，底透明不发光
            static UIImage *sample = nil;
            if (!sample)
                sample = [UIImage systemImageNamed:@"camera.viewfinder"];
            iv.image = STButtonGlowIconImage(sample, tier, _glowPhase,
                                             CGSizeMake(34, 34));
            iv.tintColor = nil;
        }
        (void)solid;
        iv.layer.shadowOpacity = 0;
        iv.layer.shadowRadius = 0;
        UILabel *check = [btn viewWithTag:8004];
        check.hidden = !isSel;
        check.textColor = UIColor.systemBlueColor;
    }
}
- (void)tierTapped:(UIButton *)sender {
    CFPreferencesSetAppValue(ST_BUTTON_GLOW_TIER_KEY,
        (__bridge CFPropertyListRef)@(sender.tag), ST_DOMAIN);
    CFPreferencesSetAppValue(ST_BUTTON_GLOW_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self refreshTiers];
}
@end

@implementation STAppearanceSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"外观";
    self.tableView.rowHeight = 54;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 3; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 2) return 1;
    // 每组一个自定义颜色行（取色器含透明度）；背景组另加按键炫彩发光开关，
    // 选区框组另加选区框发光开关。
    return 2;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"动作卡片背景颜色";
    if (section == 1) return @"选区框颜色";
    return nil;
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"动作卡片与底部常驻条共用此背景色，图标与文字随明暗自动黑白。点按自定义颜色，透明度在取色器里调。按键图标炫光九档配色，只亮图标、文字保持普通颜色。";
    if (section == 1) return @"边框、圆点手柄与卡片顶行尺寸文字跟随此颜色，默认霞红。发光开启后边框与圆点带框色辉光。";
    return @"改色后下次触发框选即生效。";
}
- (CFStringRef)keyForSection:(NSInteger)section {
    return section == 0 ? ST_CARD_BG_COLOR_KEY : ST_SELECTION_COLOR_KEY;
}
- (UIColor *)colorForSection:(NSInteger)section {
    return section == 0 ? STActionCardBackgroundColor() : STSelectionFrameColor();
}
- (CFStringRef)alphaKeyForSection:(NSInteger)section {
    return section == 0 ? ST_CARD_BG_ALPHA_KEY : ST_SELECTION_ALPHA_KEY;
}
- (NSString *)hexTextForSection:(NSInteger)section {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue([self keyForSection:section], ST_DOMAIN));
    NSString *base = nil;
    if ([stored isKindOfClass:NSString.class] &&
        ([stored length] == 6 || [stored length] == 8))
        base = [@"#" stringByAppendingString:
            [[(NSString *)stored substringToIndex:6] uppercaseString]];
    else base = section == 0 ? @"默认白色 #FFFFFF" : @"默认霞红 #F65A5B";
    CGFloat alpha = STAppearanceAlphaValue([self alphaKeyForSection:section]);
    if ([stored isKindOfClass:NSString.class] && [stored length] == 8) {
        unsigned int aa = 0;
        [[NSScanner scannerWithString:[(NSString *)stored substringFromIndex:6]]
            scanHexInt:&aa];
        alpha *= aa / 255.0;
    }
    int percent = (int)lround(alpha * 100);
    return [NSString stringWithFormat:@"%@ · 不透明度 %d%%", base, percent];
}
- (void)saveColor:(UIColor *)color forSection:(NSInteger)section {
    // 取色器灰阶色块（白/灰/黑）是 grayscale 色彩空间，getRed 返回 NO，
    // 旧版在此静默丢弃导致「选了颜色没保存」。改走 CGColor 分量兜底。
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat white = 0;
        if ([color getWhite:&white alpha:&a]) { r = g = b = white; }
        else {
            CGColorRef cg = color.CGColor;
            const CGFloat *comp = cg ? CGColorGetComponents(cg) : NULL;
            size_t count = cg ? CGColorGetNumberOfComponents(cg) : 0;
            if (!comp || count < 2) return;
            if (count >= 4) { r = comp[0]; g = comp[1]; b = comp[2]; a = comp[3]; }
            else { r = g = b = comp[0]; a = comp[1]; }
        }
    }
    r = MAX(0, MIN(1, r)); g = MAX(0, MIN(1, g));
    b = MAX(0, MIN(1, b)); a = MAX(0, MIN(1, a));
    // 旧版不透明度滑杆值并入颜色 alpha 后清除，避免双重相乘；
    // 取色器初始色已含滑杆 alpha，故此处不再乘，只清键。
    CFPreferencesSetAppValue([self alphaKeyForSection:section], NULL, ST_DOMAIN);
    NSString *hex = [NSString stringWithFormat:@"%02X%02X%02X%02X",
        (int)round(r * 255), (int)round(g * 255),
        (int)round(b * 255), (int)round(a * 255)];
    CFPreferencesSetAppValue([self keyForSection:section],
                             (__bridge CFPropertyListRef)hex, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.tableView reloadData];
}
- (void)buttonGlowSwitchChanged:(UISwitch *)toggle {
    CFPreferencesSetAppValue(ST_BUTTON_GLOW_KEY,
        (__bridge CFPropertyListRef)@(toggle.isOn), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)glowSwitchChanged:(UISwitch *)toggle {
    CFPreferencesSetAppValue(ST_SELECTION_GLOW_KEY,
        (__bridge CFPropertyListRef)@(toggle.isOn), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 2) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"恢复默认外观";
        content.image = STSettingIconNamed(@"reset", 26.0);
        content.imageProperties.tintColor = UIColor.systemRedColor;
        content.textProperties.color = UIColor.systemRedColor;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.row == 0) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = path.section == 0 ? @"背景颜色" : @"框颜色";
        content.image = [UIImage systemImageNamed:@"paintpalette"];
        content.imageProperties.tintColor = [self colorForSection:path.section];
        content.secondaryText = [self hexTextForSection:path.section];
        cell.contentConfiguration = content;
        // 右侧色块预览 + 箭头，点按打开系统取色器。
        UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
        swatch.backgroundColor = [self colorForSection:path.section];
        swatch.layer.cornerRadius = 17;
        swatch.layer.borderWidth = 0.5;
        swatch.layer.borderColor = [UIColor colorWithWhite:0 alpha:0.15].CGColor;
        swatch.userInteractionEnabled = NO;
        cell.accessoryView = swatch;
        return cell;
    }
    if (path.row == 1) {
        // 背景组：按键文字炫彩发光；选区框组：选区框发光。
        if (path.section == 0) {
            UIListContentConfiguration *content = [cell defaultContentConfiguration];
            content.text = @"按键图标炫光";
            content.secondaryText = [NSString stringWithFormat:@"九档配色 · 当前：%@（只亮图标，文字普通色）",
                STButtonGlowTierNames()[(NSUInteger)STButtonGlowTier()]];
            content.image = [UIImage systemImageNamed:@"sparkles"];
            cell.contentConfiguration = content;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"选区框发光";
        content.secondaryText = @"边框与圆点带框色辉光";
        cell.contentConfiguration = content;
        UISwitch *toggle = [UISwitch new];
        toggle.on = STSelectionFrameGlowEnabled();
        [toggle addTarget:self action:@selector(glowSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 2) {
        CFPreferencesSetAppValue(ST_CARD_BG_COLOR_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_SELECTION_COLOR_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_CARD_BG_ALPHA_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_SELECTION_ALPHA_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_SELECTION_GLOW_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_BUTTON_GLOW_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_BUTTON_GLOW_TIER_KEY, NULL, ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
        [self.tableView reloadData];
        return;
    }
    if (path.section == 0 && path.row == 1) {
        STButtonGlowTierController *next =
            [[STButtonGlowTierController alloc] init];
        [self.navigationController pushViewController:next animated:YES];
        return;
    }
    if (path.row != 0) return;
    self.colorTarget = path.section;
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.selectedColor = [self colorForSection:path.section];
    picker.supportsAlpha = YES; // 透明度就在取色器里调，不再单独滑杆
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)controller {
    [self saveColor:controller.selectedColor forSection:self.colorTarget];
}
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)controller {
    [self saveColor:controller.selectedColor forSection:self.colorTarget];
}
@end

@implementation STTriggerModeController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"触发模式";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 4; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return @"全面屏机型：音量增+电源键；Home 键机型：Home+电源键。\n原生：使用系统截图。\n标准模式：在实时画面上拖动框选（画面不冻结），点框内贴图、双击全屏。即时模式：拖动拉框，松手立即贴图。冻结模式：先定格当前画面，再拖动框选，其余操作与标准模式相同。说明：贴图可拖动、捏合缩放、双击关闭、三击保存并关闭、长按打开菜单、甩出屏幕极限边缘贴图显示关闭按键图标；多张贴图共存且不挡下面 App 的触摸。";
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSArray<NSString *> *titles = @[@"iOS 原生截图", @"标准模式", @"即时模式", @"冻结模式"];
    NSArray<NSString *> *subs = @[@"使用系统截图（音量上 + 电源键）", @"实时画面框选，点框内贴图、关闭键取消", @"每次自己拉框，松手立即贴图", @"定格画面框选，点框内贴图、关闭键取消"];
    NSInteger mode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
    cell.textLabel.text = titles[(NSUInteger)path.row];
    cell.detailTextLabel.text = subs[(NSUInteger)path.row];
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryType = (path.row == mode) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row < 0 || path.row > 3) return;
    CFPreferencesSetAppValue(ST_TRIGGER_MODE_KEY, (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// ------------------------------------------------ OCR / 翻译服务设置

// 密钥输入弹窗：secure 输入框，保存到 CFPreferences 同域；清空即删除。
static void STEditServiceSecret(UIViewController *owner, NSString *title,
                                CFStringRef key, NSString *placeholder,
                                void (^onSaved)(void)) {
    NSString *current = STPrefString(key);
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
        message:@"密钥只保存在本机。清空后保存即删除。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = current;
        field.placeholder = placeholder;
        field.secureTextEntry = YES;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            NSString *text = [alert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (text.length)
                CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)text, ST_DOMAIN);
            else
                CFPreferencesSetAppValue(key, NULL, ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            if (onSaved) onSaved();
        }]];
    [owner presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [alert.textFields.firstObject becomeFirstResponder];
        });
    }];
}

static UITableViewCell *STServiceChoiceCell(NSString *title, BOOL checked) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.accessoryType = checked ? UITableViewCellAccessoryCheckmark
                                 : UITableViewCellAccessoryNone;
    return cell;
}

static UITableViewCell *STServiceSecretCell(NSString *title, CFStringRef key) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = title;
    NSString *value = STPrefString(key);
    cell.detailTextLabel.text = value.length ? @"已填写（点按修改）" : @"未填写（点按填写）";
    cell.detailTextLabel.textColor = value.length ? UIColor.secondaryLabelColor
                                                  : UIColor.systemOrangeColor;
    cell.accessoryView = STDisclosureAccessoryView();
    return cell;
}

@implementation STOCRSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"OCR 服务";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 4; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return (NSInteger)STOCRServiceTitles().count;
        case 1: return (NSInteger)STOCRLanguageTitles().count;
        default: return 2;
    }
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"识别服务";
        case 1: return @"识别语言";
        case 2: return @"百度 OCR 密钥";
        default: return @"腾讯 OCR 密钥";
    }
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"系统 Vision 在本机识别，不联网。选择百度/腾讯后，框选图片会发送到对应服务器识别；未填密钥或识别失败时自动回退系统 Vision 并提示原因。";
        case 2: return @"在百度智能云控制台创建文字识别应用后获取 API Key 与 Secret Key。密钥只保存在本机。";
        case 3: return @"在腾讯云控制台开通文字识别 OCR 后获取 SecretId 与 SecretKey。密钥只保存在本机。";
        default: return nil;
    }
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case 0:
            return STServiceChoiceCell(STOCRServiceTitles()[(NSUInteger)path.row],
                                       path.row == STOCRServiceValue());
        case 1:
            return STServiceChoiceCell(STOCRLanguageTitles()[(NSUInteger)path.row],
                                       path.row == STOCRLanguageValue());
        case 2:
            return path.row == 0
                ? STServiceSecretCell(@"API Key", ST_OCR_BAIDU_API_KEY)
                : STServiceSecretCell(@"Secret Key", ST_OCR_BAIDU_SECRET_KEY);
        default:
            return path.row == 0
                ? STServiceSecretCell(@"SecretId", ST_OCR_TENCENT_SECRET_ID_KEY)
                : STServiceSecretCell(@"SecretKey", ST_OCR_TENCENT_SECRET_KEY_KEY);
    }
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    __weak typeof(self) weakSelf = self;
    void (^reload)(void) = ^{ [weakSelf.tableView reloadData]; };
    switch (path.section) {
        case 0:
            CFPreferencesSetAppValue(ST_OCR_SERVICE_KEY,
                (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
            break;
        case 1:
            CFPreferencesSetAppValue(ST_OCR_LANGUAGE_KEY,
                (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
            break;
        case 2:
            STEditServiceSecret(self, path.row == 0 ? @"百度 API Key" : @"百度 Secret Key",
                path.row == 0 ? ST_OCR_BAIDU_API_KEY : ST_OCR_BAIDU_SECRET_KEY,
                path.row == 0 ? @"API Key" : @"Secret Key", reload);
            return;
        default:
            STEditServiceSecret(self, path.row == 0 ? @"腾讯 SecretId" : @"腾讯 SecretKey",
                path.row == 0 ? ST_OCR_TENCENT_SECRET_ID_KEY : ST_OCR_TENCENT_SECRET_KEY_KEY,
                path.row == 0 ? @"SecretId" : @"SecretKey", reload);
            return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

@implementation STTranslateSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"翻译服务";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 4; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return (NSInteger)STTranslateServiceTitles().count;
        case 1: return (NSInteger)STTranslateTargetTitles().count;
        default: return 2;
    }
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"翻译服务";
        case 1: return @"目标语言";
        case 2: return @"有道翻译密钥";
        default: return @"百度翻译密钥";
    }
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"开启后，OCR 识别结果面板会出现「翻译」按钮。谷歌翻译免密钥；有道/百度需填写自己的密钥；系统翻译走系统 Translation 框架，iOS 15+ 即可用（首次使用可能需下载语言包），不可用时提示并回退谷歌。系统 Vision 只负责识别文字、不做翻译。谷歌/有道/百度翻译时识别文本会发送到对应服务器。";
        case 2: return @"在有道智云控制台创建文本翻译应用后获取应用 ID（appKey）与应用密钥（appSecret）。密钥只保存在本机。";
        case 3: return @"在百度翻译开放平台获取 APP ID 与密钥。密钥只保存在本机。";
        default: return nil;
    }
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case 0:
            return STServiceChoiceCell(STTranslateServiceTitles()[(NSUInteger)path.row],
                                       path.row == STTranslateServiceValue());
        case 1:
            return STServiceChoiceCell(STTranslateTargetTitles()[(NSUInteger)path.row],
                                       path.row == STTranslateTargetValue());
        case 2:
            return path.row == 0
                ? STServiceSecretCell(@"appKey", ST_TRANSLATE_YOUDAO_APP_KEY)
                : STServiceSecretCell(@"appSecret", ST_TRANSLATE_YOUDAO_APP_SECRET_KEY);
        default:
            return path.row == 0
                ? STServiceSecretCell(@"APP ID", ST_TRANSLATE_BAIDU_APP_ID_KEY)
                : STServiceSecretCell(@"密钥", ST_TRANSLATE_BAIDU_SECRET_KEY);
    }
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    __weak typeof(self) weakSelf = self;
    void (^reload)(void) = ^{ [weakSelf.tableView reloadData]; };
    switch (path.section) {
        case 0:
            CFPreferencesSetAppValue(ST_TRANSLATE_SERVICE_KEY,
                (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
            break;
        case 1:
            CFPreferencesSetAppValue(ST_TRANSLATE_TARGET_KEY,
                (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
            break;
        case 2:
            STEditServiceSecret(self, path.row == 0 ? @"有道 appKey" : @"有道 appSecret",
                path.row == 0 ? ST_TRANSLATE_YOUDAO_APP_KEY : ST_TRANSLATE_YOUDAO_APP_SECRET_KEY,
                path.row == 0 ? @"appKey" : @"appSecret", reload);
            return;
        default:
            STEditServiceSecret(self, path.row == 0 ? @"百度翻译 APP ID" : @"百度翻译密钥",
                path.row == 0 ? ST_TRANSLATE_BAIDU_APP_ID_KEY : ST_TRANSLATE_BAIDU_SECRET_KEY,
                path.row == 0 ? @"APP ID" : @"密钥", reload);
            return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// ------------------------------------------------ URL 按键自定义链接
@implementation STURLButtonSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"URL 按键";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 2; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return @"填写链接后，底部条 URL 按键点按/长按会打开该链接，可呼出别的插件的 URL scheme（如 activator://、shortcuts://）。留空则保持默认：点按 URL 套壳、长按 URL 编辑。链接须带 scheme，如 xxx://action。";
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    BOOL tap = path.row == 0;
    NSString *link = tap ? STURLButtonTapLink() : STURLButtonLongLink();
    cell.textLabel.text = tap ? @"点按链接" : @"长按链接";
    cell.detailTextLabel.text = link.length ? link
        : (tap ? @"未填写（默认 URL 套壳）" : @"未填写（默认 URL 编辑）");
    cell.detailTextLabel.textColor = link.length ? UIColor.secondaryLabelColor
                                                  : UIColor.systemOrangeColor;
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryView = STDisclosureAccessoryView();
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    BOOL tap = path.row == 0;
    CFStringRef key = tap ? ST_URL_BUTTON_TAP_LINK_KEY : ST_URL_BUTTON_LONG_LINK_KEY;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:tap ? @"点按链接" : @"长按链接"
        message:@"填写要打开的 URL（须带 scheme，如 xxx://action）。清空保存即恢复默认功能。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = STPrefString(key);
        field.placeholder = @"xxx://action";
        field.keyboardType = UIKeyboardTypeURL;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            NSString *text = [alert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (text.length) {
                NSURL *url = [NSURL URLWithString:text];
                NSRegularExpression *re = [NSRegularExpression
                    regularExpressionWithPattern:@"^[A-Za-z][A-Za-z0-9+.-]*:.+"
                    options:0 error:nil];
                BOOL valid = url && url.scheme.length &&
                    [re firstMatchInString:text options:0
                                     range:NSMakeRange(0, text.length)] != nil;
                if (!valid) {
                    UIAlertController *bad = [UIAlertController
                        alertControllerWithTitle:@"链接格式不正确"
                        message:@"请填写带 scheme 的完整链接，如 xxx://action。未保存。"
                        preferredStyle:UIAlertControllerStyleAlert];
                    [bad addAction:[UIAlertAction actionWithTitle:@"好"
                        style:UIAlertActionStyleDefault handler:nil]];
                    [weakSelf presentViewController:bad animated:YES completion:nil];
                    return;
                }
                CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)text, ST_DOMAIN);
            } else {
                CFPreferencesSetAppValue(key, NULL, ST_DOMAIN);
            }
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [weakSelf.tableView reloadData];
        }]];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [alert.textFields.firstObject becomeFirstResponder];
        });
    }];
}
@end
