#import <Preferences/PSViewController.h>
#import "../STIcons.h"
UIImage *STSettingIconNamedTinted(NSString *name, CGFloat pointSize, UIColor *tint);
UIImage *STIconNamedSized(NSString *name, CGFloat pointSize);
#import "../STMingCuteIcons.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import <QuartzCore/QuartzCore.h>
#import "WatermarkZip.h"

#import "../STShared.h"
#import "../STWatermark.h"
#import "../STFrame.h"
#import "../STTextServices.h"
#import "STFrameUI.h"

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

// 外观颜色行调色盘图标：图标跟随所选颜色，另加灰色底衬、描边与
// 深色轮廓衬底，选白色（浅色底）或黑色（深色底）时都看得见。
static UIImage *STAppearancePaletteIcon(UIColor *color) {
    if (!color) color = UIColor.systemGrayColor;
    CGFloat size = 26.0;
    UIImage *icon = STSettingIconNamedTinted(@"palette", size, color);
    UIImage *outline = STSettingIconNamedTinted(@"palette", size,
        [UIColor colorWithWhite:0.35 alpha:1.0]);
    if (!icon) return outline;
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = UIScreen.mainScreen.scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(size, size) format:fmt];
    UIImage *image = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        CGRect tile = CGRectInset(CGRectMake(0, 0, size, size), 0.5, 0.5);
        UIBezierPath *tilePath = [UIBezierPath bezierPathWithRoundedRect:tile
            cornerRadius:size * 0.28];
        [[UIColor colorWithWhite:0.45 alpha:0.28] setFill];
        [tilePath fill];
        [[UIColor colorWithWhite:0.5 alpha:0.6] setStroke];
        tilePath.lineWidth = 1.0;
        [tilePath stroke];
        CGRect glyph = CGRectInset(CGRectMake(0, 0, size, size), 1.0, 1.0);
        if (outline) {
            CGFloat offsets[] = {-0.7, 0.7};
            for (int i = 0; i < 2; i++) {
                for (int j = 0; j < 2; j++) {
                    [outline drawInRect:CGRectOffset(glyph, offsets[i], offsets[j])
                        blendMode:kCGBlendModeNormal alpha:0.55];
                }
            }
        }
        [icon drawInRect:glyph];
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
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

// 设置子页基类：统一语义底色 + 深浅切换强制刷新。
// 此前各页 cell 未显式设背景、trait 变化无人刷新，切深色后
// 外观页卡片仍白底、URL 页灰卡（旧 trait 下解析的底色残留）。
// 基类在 willDisplay 时给每行显式 secondarySystemGrouped 语义色，
// trait 的 userInterfaceStyle 变化（或回页面时发现已变化）整表
// reloadData 重建 cell，文字/图标/描边 CGColor 一并按新 trait 解析。
@interface STSettingsTableController : UITableViewController
@end
@implementation STSettingsTableController {
    UIUserInterfaceStyle _lastInterfaceStyle;
}
- (void)st_applySemanticColors {
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.separatorColor = UIColor.separatorColor;
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        cell.contentView.backgroundColor =
            UIColor.secondarySystemGroupedBackgroundColor;
    }
}
- (BOOL)st_isEditingTextFieldInView:(UIView *)view {
    if ([view isKindOfClass:UITextField.class] && view.isFirstResponder)
        return YES;
    for (UIView *sub in view.subviews)
        if ([self st_isEditingTextFieldInView:sub]) return YES;
    return NO;
}
- (void)st_refreshForInterfaceStyleIfNeeded {
    UIUserInterfaceStyle style = self.traitCollection.userInterfaceStyle;
    if (style == _lastInterfaceStyle) return;
    [self st_applySemanticColors];
    // 正在填密钥时不整表重建（会丢输入焦点），语义底色已先刷；
    // 不更新 _lastInterfaceStyle，结束编辑回页面时再补 reload。
    if ([self st_isEditingTextFieldInView:self.tableView]) return;
    _lastInterfaceStyle = style;
    [self.tableView reloadData];
    [self st_applySemanticColors];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    _lastInterfaceStyle = self.traitCollection.userInterfaceStyle;
    [self st_applySemanticColors];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self st_refreshForInterfaceStyleIfNeeded];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle) {
        // 延到下一 runloop，避免 trait 变化中途重建 cell。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self st_refreshForInterfaceStyleIfNeeded];
        });
    }
}
- (void)tableView:(UITableView *)tableView
    willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    cell.contentView.backgroundColor =
        UIColor.secondarySystemGroupedBackgroundColor;
}
@end

@interface STTriggerModeController : STSettingsTableController
@end
@interface STOCRSettingsController : STSettingsTableController
@property(nonatomic) BOOL testRunning;
@property(nonatomic, strong) UISwitch *filterSpacesSwitch;
@end
@interface STTranslateSettingsController : STSettingsTableController
@property(nonatomic) BOOL testRunning;
@end
@interface STURLButtonSettingsController : STSettingsTableController
@property(nonatomic, strong) UISwitch *urlSwitch;
@property(nonatomic, strong) UISwitch *urlEditSwitch;
@property(nonatomic, strong) UISwitch *urlHistorySwitch;
@property(nonatomic, strong) UISwitch *urlTranslateSwitch;
@end
@interface STCustomIconSettingsController : STSettingsTableController <PHPickerViewControllerDelegate>
@property(nonatomic, copy) NSString *pendingIconKey;
@end
@interface STAppearanceSettingsController : STSettingsTableController <UIColorPickerViewControllerDelegate>
@property(nonatomic) NSInteger colorTarget; // 0 = 卡片背景, 1 = 选区框, 2 = 图标颜色
@end
@interface STButtonGlowTierController : UIViewController
@end
// 按键条选择基类（动作条/底部条共用开关+拖动排序，子类只提供标题/按键表/偏好读写）。
@interface STActionBarSettingsController : STSettingsTableController <PHPickerViewControllerDelegate>
@property(nonatomic, copy) NSString *pendingIconKey; // 正在换图标的按键 key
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
- (NSArray<NSNumber *> *)allActionIDs; // 可调按键 id（底部条不含固定关闭）
- (NSArray<NSString *> *)actionIconNames; // 与 actionTitles 同序的 MingCute 图标名
- (NSInteger)urlActionID; // URL 键 id（点行身进 URL链接页）
@end
@interface STBottomBarSettingsController : STActionBarSettingsController
@end
// 口味调节：外观 / 图标更改收进这一页。
@interface STTasteSettingsController : STSettingsTableController
@end
@interface STFrameSettingsController : STSettingsTableController <UIDocumentPickerDelegate>
@property(nonatomic, strong) UISwitch *frameNoKeepSwitch;
@property(nonatomic, strong) UISwitch *recNoKeepVideoSwitch;
@property(nonatomic, strong) UISwitch *recSwitch;
@property(nonatomic, strong) UISwitch *askBGMSwitch;
@property(nonatomic, strong) UISwitch *bgmMuteSwitch;
@end

@interface STWatermarkSettingsController : STSettingsTableController
@property(nonatomic, strong) UISwitch *shotWatermarkSwitch;
@property(nonatomic, strong) UISwitch *frameWatermarkSwitch;
@property(nonatomic, strong) UISwitch *pairWatermarkSwitch;
@property(nonatomic, strong) UISwitch *longWatermarkSwitch;
@property(nonatomic, strong) UISwitch *recWatermarkSwitch;
@end

@interface STWatermarkLibraryController : STSettingsTableController <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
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
@property(nonatomic, strong) UISwitch *recNoKeepVideoSwitch;
@property(nonatomic, strong) UIView *brandHeader;
@end

@implementation ScreenshotToolsSettingsController
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle ==
        self.traitCollection.userInterfaceStyle) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
        self.toolsTable.backgroundColor = UIColor.systemGroupedBackgroundColor;
        [self.toolsTable reloadData];
    });
}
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
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 1) return 8;
    return 2;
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
    UIViewController *next = nil;
    if (path.section == 0) {
        if (path.row == 1) next = [[STTriggerModeController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    } else if (path.section == 1) {
        if (path.row == 0) next = [[STFrameSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 1) next = [[STWatermarkSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 2) next = [[STActionBarSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 3) next = [[STBottomBarSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 4) next = [[STTranslateSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 5) next = [[STOCRSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 6) next = [[STURLButtonSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        else if (path.row == 7) next = [[STTasteSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    }
    if (next) [self.navigationController pushViewController:next animated:YES];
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
            ST_PAIR_NO_KEEP_ORIGINAL_KEY, ST_REC_NO_KEEP_VIDEO_KEY,
            ST_URL_FRAME_KEY, ST_URL_FRAME_LINK_KEY, ST_URL_EDIT_KEY, ST_URL_EDIT_LINK_KEY,
            ST_URL_HISTORY_KEY, ST_URL_HISTORY_LINK_KEY,
            ST_URL_TRANSLATE_KEY, ST_URL_TRANSLATE_LINK_KEY,
            ST_URL_BUTTON_TAP_LINK_KEY, ST_URL_BUTTON_LONG_LINK_KEY,
            ST_GESTURE_TRIGGER_ENABLED_KEY, ST_GESTURE_TRIGGER_HEIGHT_KEY,
            ST_LOCK_LONG_TRIGGER_ENABLED_KEY, ST_LOCK_LONG_DURATION_KEY,
            ST_VOLUME_LONG_TRIGGER_ENABLED_KEY, ST_VOLUME_LONG_DURATION_KEY,
            ST_VOLUME_DOUBLE_TRIGGER_ENABLED_KEY, ST_VOLUME_DOUBLE_INTERVAL_KEY,
            ST_VOLUME_TRIGGER_BUTTON_KEY,
            ST_ACTION_BAR_HIDDEN_KEY, ST_ACTION_BAR_ORDER_KEY,
            ST_BOTTOM_BAR_HIDDEN_KEY, ST_BOTTOM_BAR_ORDER_KEY,
            ST_CARD_BG_COLOR_KEY, ST_SELECTION_COLOR_KEY,
            ST_CARD_BG_ALPHA_KEY, ST_SELECTION_ALPHA_KEY, ST_SELECTION_GLOW_KEY, ST_BUTTON_GLOW_KEY,
            ST_BUTTON_ICON_SCALE_KEY,
            ST_OCR_SERVICE_KEY, ST_OCR_FILTER_SPACES_KEY,
            ST_OCR_BAIDU_API_KEY, ST_OCR_BAIDU_SECRET_KEY,
            ST_OCR_TENCENT_SECRET_ID_KEY, ST_OCR_TENCENT_SECRET_KEY_KEY,
            ST_TRANSLATE_SERVICE_KEY, ST_TRANSLATE_TARGET_KEY,
            ST_TRANSLATE_YOUDAO_APP_KEY, ST_TRANSLATE_YOUDAO_APP_SECRET_KEY,
            ST_TRANSLATE_BAIDU_APP_ID_KEY, ST_TRANSLATE_BAIDU_SECRET_KEY
        };
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            CFPreferencesSetAppValue(keys[i], NULL, ST_DOMAIN);
        }
        // 翻译服务已删「关闭」选项，恢复默认直接落 Google（免API），
        // 不能删键回落到旧的关闭默认值。
        CFPreferencesSetAppValue(ST_TRANSLATE_SERVICE_KEY,
            (__bridge CFPropertyListRef)@(STTranslateServiceGoogle), ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STRemoveAllCustomButtonIcons(); // 自定义按键图标一并恢复默认
        STPost(ST_CHANGED);
        [self refreshSwitches];
        [self showMessage:@"已恢复默认设置。"];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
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
        if (path.row == 0) {
            content.text = @"插件开关";
            content.image = STSettingIconNamedTinted(@"power", 26.0, UIColor.systemBlueColor);
            cell.accessoryView = self.masterSwitch;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            content.text = @"触发模式";
            content.image = STSettingIconNamedTinted(@"magic", 26.0, UIColor.systemGreenColor);
            cell.accessoryView = STDisclosureAccessoryView();
        }
    } else if (path.section == 1) {
        if (path.row == 0) {
            content.text = @"套壳功能";
            content.image = STSettingIconNamedTinted(@"frame", 26.0, UIColor.systemIndigoColor);
        } else if (path.row == 1) {
            content.text = @"水印功能";
            content.image = STSettingIconNamedTinted(@"watermark", 26.0, UIColor.systemPinkColor);
        } else if (path.row == 2) {
            content.text = @"动作按键";
            content.image = STSettingIconNamedTinted(@"keys", 26.0, UIColor.systemIndigoColor);
        } else if (path.row == 3) {
            content.text = @"底部按键";
            content.image = STSettingIconNamedTinted(@"keys", 26.0, UIColor.systemTealColor);
        } else if (path.row == 4) {
            content.text = @"翻译服务";
            content.image = STSettingIconNamedTinted(@"translate", 26.0, UIColor.systemGreenColor);
        } else if (path.row == 5) {
            content.text = @"OCR 服务";
            content.image = STSettingIconNamedTinted(@"ocr", 26.0, UIColor.systemBlueColor);
        } else if (path.row == 6) {
            content.text = @"URL链接";
            content.image = STSettingIconNamedTinted(@"url", 26.0, UIColor.systemOrangeColor);
        } else {
            content.text = @"口味调节";
            content.image = STSettingIconNamedTinted(@"tuning", 26.0, UIColor.systemPinkColor);
        }
        cell.accessoryView = STDisclosureAccessoryView();
    }
    cell.contentConfiguration = content;
    return cell;
}
@end


@implementation STTasteSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"口味调节";
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 2; }
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    UIViewController *next = nil;
    if (path.row == 0) next = [[STAppearanceSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    else if (path.row == 1) next = [[STCustomIconSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    if (next) [self.navigationController pushViewController:next animated:YES];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        content.text = @"外观";
        content.image = STSettingIconNamedTinted(@"palette", 26.0, UIColor.systemPinkColor);
    } else if (path.row == 1) {
        content.text = @"图标更改";
        content.image = STSettingIconNamedTinted(@"gallery", 26.0, UIColor.systemPurpleColor);
    }
    cell.accessoryView = STDisclosureAccessoryView();
    cell.contentConfiguration = content;
    return cell;
}
@end


@implementation STFrameSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"套壳功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.frameNoKeepSwitch = [self makeSwitch:@"套壳不保留原图"];
    self.recNoKeepVideoSwitch = [self makeSwitch:@"录屏套壳不保留原视频"];
    self.recSwitch = [self makeSwitch:@"启用录屏套壳"];
    self.askBGMSwitch = [self makeSwitch:@"套壳询问BGM"];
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
    self.frameNoKeepSwitch.on = STFlag(ST_FRAME_NO_KEEP_ORIGINAL_KEY, NO);
    self.recNoKeepVideoSwitch.on = STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO);
    self.recSwitch.on = STRawEnabled(ST_REC_KEY);
    self.askBGMSwitch.on = STRawEnabled(ST_REC_ASK_KEY);
    self.bgmMuteSwitch.on = STFlag(ST_REC_BGM_MUTE_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_REC_BGM_MUTE_KEY;
    if (sender == self.frameNoKeepSwitch) key = ST_FRAME_NO_KEEP_ORIGINAL_KEY;
    else if (sender == self.recNoKeepVideoSwitch) key = ST_REC_NO_KEEP_VIDEO_KEY;
    else if (sender == self.askBGMSwitch) key = ST_REC_ASK_KEY;
    else if (sender == self.recSwitch) key = ST_REC_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSArray<NSString *> *)rowModesForSection:(NSInteger)section {
    if (section == 0) return @[@"frame", @"result", @"bgm", @"askBGM", @"frameNoKeep"];
    // URL套壳/URL编辑已移入「URL链接」页，本页只剩录屏套壳三行。
    return @[@"rec", @"recNoKeep", @"mute"];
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
        content.image = STSettingIconNamedTinted(@"gallery", 26.0, UIColor.systemIndigoColor);
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"result"]) {
        content.text = @"套壳结果";
        content.image = STSettingIconNamedTinted(@"gallery", 26.0, UIColor.systemPinkColor);
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"frameNoKeep"]) {
        content.text = @"套壳不保留原图";
        content.image = STSettingIconNamedTinted(@"frame", 26.0, UIColor.systemIndigoColor);
        cell.accessoryView = self.frameNoKeepSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([mode isEqualToString:@"bgm"]) {
        content.text = @"导入 BGM";
        content.image = STSettingIconNamedTinted(@"musicLibrary", 26.0, UIColor.systemGreenColor);
        cell.accessoryView = STDisclosureAccessoryView();
    } else if ([mode isEqualToString:@"askBGM"]) {
        content.text = @"套壳询问BGM";
        content.image = STSettingIconNamedTinted(@"musicLibrary", 26.0, UIColor.systemGreenColor);
        cell.accessoryView = self.askBGMSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([mode isEqualToString:@"rec"]) {
        content.text = @"启用录屏套壳";
        content.image = STSettingIconNamedTinted(@"record", 26.0, UIColor.systemRedColor);
        cell.accessoryView = self.recSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([mode isEqualToString:@"recNoKeep"]) {
        content.text = @"录屏套壳不保留原视频";
        content.image = STSettingIconNamedTinted(@"record", 26.0, UIColor.systemRedColor);
        cell.accessoryView = self.recNoKeepVideoSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        content.text = @"导入 BGM 不保留原视频音频";
        content.image = STSettingIconNamedTinted(@"volumeoff", 26.0, UIColor.systemOrangeColor);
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


@interface STWatermarkSegmentedCell : UITableViewCell
@property(nonatomic,strong) UILabel *titleLabel;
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
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.contentView.bounds);
    self.titleLabel.frame = CGRectMake(16, 8, w - 32, 20);
    self.segmented.frame = CGRectMake(16, 32, w - 32, 34);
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
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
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
        content.image = STSettingIconNamedTinted(@"watermarkPhoto", 26.0, UIColor.systemTealColor);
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
        content.image = STSettingIconNamedTinted(icons[row], 26.0, colors[row]);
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
        } else {
            cell.titleLabel.text = @"水印混合模式";
            if (cell.segmented.numberOfSegments != 5) {
                [cell.segmented removeAllSegments];
                NSArray<NSString *> *blendTitles = @[@"正常", @"叠加", @"滤色", @"柔光", @"高斯模糊"];
                for (NSUInteger i = 0; i < blendTitles.count; i++) [cell.segmented insertSegmentWithTitle:blendTitles[i] atIndex:(NSInteger)i animated:NO];
                [cell.segmented addTarget:self action:@selector(blendSegmentChanged:) forControlEvents:UIControlEventValueChanged];
            }
            cell.segmented.selectedSegmentIndex = STWatermarkBlendModeValue();
        }
        return cell;
    }
    if (path.row == 6 || path.row == 7) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        BOOL isOpacity = path.row == 6;
        content.text = isOpacity ? @"水印不透明度" : @"高斯模糊强度";
        content.image = STSettingIconNamedTinted(isOpacity ? @"watermarkOpacity" : @"watermarkBlur", 26.0, isOpacity ? UIColor.systemPurpleColor : UIColor.systemIndigoColor);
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
    content.image = STSettingIconNamedTinted(@"watermarkPhoto", 26.0, UIColor.systemPinkColor);
    cell.accessoryView = STDisclosureAccessoryView();
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 8) {
        STWatermarkLibraryController *library = [[STWatermarkLibraryController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        [self.navigationController pushViewController:library animated:YES];
    } else if (path.row == 8) {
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
            content.image = STSettingIconNamedTinted(@"folder", 26.0, UIColor.systemBlueColor);
        } else {
            content.text = @"导入 ZIP 水印包";
            content.image = STSettingIconNamedTinted(@"filezip", 26.0, UIColor.systemTealColor);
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
- (NSString *)barTitle { return @"动作按键"; }
- (NSArray<NSString *> *)actionTitles {
    return @[@"贴图", @"复制", @"保存", @"分享", @"编辑",
             @"套壳", @"OCR", @"扫码", @"历史", @"关闭", @"URL", @"翻译", @"AI（键盘侠）", @"取字（键盘侠）", @"翻译（键盘侠）", @"截图（键盘侠）"];
}
- (NSInteger)buttonCount { return ST_ACTION_BAR_COUNT; }
- (NSUInteger)hiddenMask { return STActionBarHiddenMask(); }
- (CFStringRef)hiddenKey { return ST_ACTION_BAR_HIDDEN_KEY; }
- (NSArray<NSNumber *> *)savedOrder { return STActionBarOrder(); }
- (void)saveOrder:(NSArray<NSNumber *> *)order { STActionBarSaveOrder(order); }
- (NSArray<NSString *> *)actionIconNames {
    // 图标 key（STSettingIconNamedTinted 的 Solar 双调图标）。
    return @[@"pin", @"copy", @"save", @"share", @"edit",
             @"frame", @"ocr", @"qrcode", @"history", @"close",
             @"link", @"translate", @"ai", @"aitext", @"aitranslate", @"kbshot"];
}
- (NSInteger)urlActionID { return 10; }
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
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSInteger action = self.order[(NSUInteger)path.row].integerValue;
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = [self actionTitles][(NSUInteger)action];
    // 每行显示对应按键的 Solar 粗体双调彩色图标（底砖+主色）；
    // 预留固定尺寸保证文字左缘对齐。
    NSString *iconName = [self actionIconNames][(NSUInteger)action];
    NSString *settingIcon = [iconName isEqualToString:@"link"] ? @"url"
        : [iconName isEqualToString:@"longshot"] ? @"long"
        : [iconName isEqualToString:@"ai"] ? @"magic"
        : [iconName isEqualToString:@"aitext"] ? @"ocr"
        : [iconName isEqualToString:@"aitranslate"] ? @"translate"
        : [iconName isEqualToString:@"kbshot"] ? @"camera" : iconName;
    UIImage *customIcon = STCustomButtonIcon(iconName);
    content.image = customIcon ?: STSettingIconNamedTinted(settingIcon, 26.0,
        [self iconTintColorForName:iconName]);
    content.imageProperties.maximumSize = CGSizeMake(26, 26);
    content.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
    BOOL isURL = action == [self urlActionID];
    cell.contentConfiguration = content;
    // 只有 URL 行可点（进链接编辑页）；其余行不响应点按，开关/≡ 照常。
    cell.selectionStyle = isURL ? UITableViewCellSelectionStyleDefault
                                : UITableViewCellSelectionStyleNone;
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
    // 点图标换自定义图标（透明热区盖在行首图标上，不挡开关/排序）。
    UIButton *iconTap = [UIButton buttonWithType:UIButtonTypeCustom];
    iconTap.frame = CGRectMake(4, 2, 52, 48);
    iconTap.tag = action;
    iconTap.accessibilityLabel = [NSString stringWithFormat:@"更换%@图标", content.text];
    [iconTap addTarget:self action:@selector(iconTapTapped:)
      forControlEvents:UIControlEventTouchUpInside];
    [cell.contentView addSubview:iconTap];
    return cell;
}
- (void)iconTapTapped:(UIButton *)sender {
    NSInteger action = sender.tag;
    if (action < 0 || (NSUInteger)action >= [self actionIconNames].count) return;
    NSString *key = [self actionIconNames][(NSUInteger)action];
    NSString *title = [self actionTitles][(NSUInteger)action];
    BOOL hasCustom = STHasCustomButtonIcon(key);
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"%@图标", title]
                         message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"从相册选择图片"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        STActionBarSettingsController *strong = weakSelf;
        if (!strong) return;
        strong.pendingIconKey = key;
        PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
        config.filter = [PHPickerFilter imagesFilter];
        config.selectionLimit = 1;
        PHPickerViewController *picker = [[PHPickerViewController alloc]
            initWithConfiguration:config];
        picker.delegate = strong;
        [strong presentViewController:picker animated:YES completion:nil];
    }]];
    if (hasCustom) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"恢复默认图标"
            style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            STRemoveCustomButtonIcon(key);
            STPost(ST_CHANGED);
            [weakSelf.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSString *key = self.pendingIconKey;
    self.pendingIconKey = nil;
    if (!results.count || !key.length) return;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider hasItemConformingToTypeIdentifier:@"public.image"]) return;
    __weak typeof(self) weakSelf = self;
    [provider loadDataRepresentationForTypeIdentifier:@"public.image"
        completionHandler:^(NSData *data, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STActionBarSettingsController *strong = weakSelf;
            if (!strong) return;
            UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
            if (image && STSaveCustomButtonIcon(key, image)) {
                STPost(ST_CHANGED);
                [strong.tableView reloadData];
            }
            (void)error;
        });
    }];
}
- (UIColor *)iconTintColorForName:(NSString *)name {
    static NSDictionary<NSString *, UIColor *> *tints;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tints = @{@"pin": UIColor.systemOrangeColor,
                  @"copy": UIColor.systemBlueColor,
                  @"save": UIColor.systemGreenColor,
                  @"share": UIColor.systemIndigoColor,
                  @"edit": UIColor.systemPurpleColor,
                  @"frame": UIColor.systemIndigoColor,
                  @"ocr": UIColor.systemBlueColor,
                  @"qrcode": UIColor.systemTealColor,
                  @"history": UIColor.systemBrownColor,
                  @"close": UIColor.systemRedColor,
                  @"link": UIColor.systemOrangeColor,
                  @"translate": UIColor.systemGreenColor,
                  @"camera": UIColor.systemBlueColor,
                  @"longshot": UIColor.systemTealColor,
                  @"ai": UIColor.systemPinkColor,
                  @"aitext": UIColor.systemTealColor,
                  @"aitranslate": UIColor.systemGreenColor,
                  @"kbshot": UIColor.systemPinkColor};
    });
    return tints[name] ?: UIColor.labelColor;
}
// 点 URL 行身进自定义链接编辑页（点按/长按链接，复用「URL链接」
// 设置页与同一组偏好键，默认空链接）；开关与 ≡ 在 accessory 区，
// 触摸不触发行选择，开关/排序手势不受影响。
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row < 0 || (NSUInteger)path.row >= self.order.count) return;
    if (self.order[(NSUInteger)path.row].integerValue != [self urlActionID])
        return;
    STURLButtonSettingsController *next =
        [[STURLButtonSettingsController alloc]
            initWithStyle:UITableViewStyleInsetGrouped];
    [self.navigationController pushViewController:next animated:YES];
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
- (NSString *)barTitle { return @"底部按键"; }
- (NSArray<NSString *> *)actionTitles {
    // 按按键 id 索引（4 URL 已删、5 关闭固定最后，均不在本页列出，4 仅占位保索引）
    return @[@"截图", @"套壳", @"长截图", @"OCR", @"URL", @"关闭", @"编辑", @"翻译", @"AI（键盘侠）", @"取字（键盘侠）", @"翻译（键盘侠）", @"截图（键盘侠）"];
}
- (NSArray<NSString *> *)actionIconNames {
    // 按按键 id 索引（4 URL 已删占位、5 关闭不列出），与底部条同一套图标。
    return @[@"camera", @"frame", @"longshot", @"ocr", @"link",
             @"close", @"edit", @"translate", @"ai", @"aitext", @"aitranslate", @"kbshot"];
}
- (NSInteger)urlActionID { return -1; } // 底部 URL 键已删（动作条保留），本页无 URL 行
- (NSInteger)buttonCount { return 10; } // 可调 10 键（不含固定关闭、已删 URL）
- (NSArray<NSNumber *> *)allActionIDs { return @[@0, @1, @2, @3, @6, @7, @8, @9, @10, @11]; }
- (NSUInteger)hiddenMask { return STBottomBarHiddenMask(); }
- (CFStringRef)hiddenKey { return ST_BOTTOM_BAR_HIDDEN_KEY; }
- (NSArray<NSNumber *> *)savedOrder {
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    for (NSNumber *num in STBottomBarOrder())
        if (num.integerValue != ST_BOTTOM_BAR_CLOSE_ID &&
            num.integerValue != ST_BOTTOM_BAR_URL_ID) [order addObject:num];
    for (NSNumber *num in [self allActionIDs])
        if (![order containsObject:num]) [order addObject:num];
    return order;
}
- (void)saveOrder:(NSArray<NSNumber *> *)order {
    NSMutableArray<NSNumber *> *full = [order mutableCopy];
    [full removeObject:@(ST_BOTTOM_BAR_CLOSE_ID)];
    [full removeObject:@(ST_BOTTOM_BAR_URL_ID)]; // 已删 URL 不回写旧顺序
    [full addObject:@(ST_BOTTOM_BAR_CLOSE_ID)]; // 关闭永远最后
    STBottomBarSaveOrder(full);
}
@end

@implementation STButtonGlowTierController {
    NSMutableArray<UIButton *> *_tierButtons;
    CADisplayLink *_glowLink;
    CGFloat _glowPhase;
}
// 九档选择器（系统风格）：系统底色 + 中性卡片 3x3 网格，只有图标
// 样本本身炫彩流动，卡片/背景不发光、不带饱和色底；选中系统蓝描边
// + 勾。只九个小卡片，无关闭行。
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键图标炫光";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _tierButtons = [NSMutableArray array];
    for (NSInteger tier = 1; tier < 10; tier++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = tier;
        btn.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        btn.layer.cornerRadius = 12;
        btn.layer.cornerCurve = kCACornerCurveContinuous;
        btn.layer.masksToBounds = YES;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = UIColor.separatorColor.CGColor;
        UIImageView *iv = [[UIImageView alloc] initWithImage:
            STIconNamedSized(@"camera", 30.0)];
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
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle ==
        self.traitCollection.userInterfaceStyle) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
        [self refreshTiers];
    });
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
    CGFloat margin = 16, gap = 12;
    CGFloat cellW = (b.size.width - margin * 2 - gap * 2) / 3.0;
    CGFloat cellH = cellW * 0.92;
    // 九档 3x3 小卡片
    for (NSInteger i = 0; i < (NSInteger)_tierButtons.count; i++) {
        CGFloat x = margin + (i % 3) * (cellW + gap);
        CGFloat y = top + (i / 3) * (cellH + gap);
        _tierButtons[(NSUInteger)i].frame = CGRectMake(x, y, cellW, cellH);
    }
    for (UIButton *btn in _tierButtons) {
        UIImageView *iv = [btn viewWithTag:8002];
        UILabel *name = [btn viewWithTag:8003];
        UILabel *check = [btn viewWithTag:8004];
        CGFloat w = btn.bounds.size.width, h = btn.bounds.size.height;
        iv.frame = CGRectMake((w - 34) / 2, h * 0.20, 34, 34);
        name.frame = CGRectMake(0, h - 32, w, 22);
        name.textAlignment = NSTextAlignmentCenter;
        check.frame = CGRectMake(w - 30, 6, 22, 22);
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
        // 样本同按键：只 logo 笔画渐变着色，底透明不发光
        static UIImage *sample = nil;
        if (!sample)
            sample = STIconNamedSized(@"camera", 30.0);
        iv.image = STButtonGlowIconImage(sample, tier, _glowPhase,
                                         CGSizeMake(34, 34));
        iv.tintColor = nil;
        (void)solid;
        iv.layer.shadowOpacity = 0;
        iv.layer.shadowRadius = 0;
        UILabel *check = [btn viewWithTag:8004];
        check.hidden = !isSel;
        check.textColor = UIColor.systemBlueColor;
    }
}
- (void)tierTapped:(UIButton *)sender {
    // 九档任选一档，旧开关同步写 YES。
    CFPreferencesSetAppValue(ST_BUTTON_GLOW_TIER_KEY,
        (__bridge CFPropertyListRef)@(sender.tag), ST_DOMAIN);
    CFPreferencesSetAppValue(ST_BUTTON_GLOW_KEY,
        (__bridge CFPropertyListRef)@(sender.tag > 0), ST_DOMAIN);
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
    // 背景组：背景颜色 + 按键图标炫光 + 动作/底部图标颜色 + 图标大小；
    // 选区框组：框颜色 + 选区框发光。
    return section == 0 ? 4 : 2;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"动作卡片背景颜色";
    if (section == 1) return @"选区框颜色";
    return nil;
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (CFStringRef)keyForSection:(NSInteger)section {
    if (section == 2) return ST_BUTTON_ICON_COLOR_KEY;
    return section == 0 ? ST_CARD_BG_COLOR_KEY : ST_SELECTION_COLOR_KEY;
}
- (UIColor *)colorForSection:(NSInteger)section {
    if (section == 2)
        return STButtonIconCustomColor() ?: UIColor.systemBlueColor;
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
    else base = section == 0 ? @"默认系统背景" : @"默认霞红 #F65A5B";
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
    if (section != 2)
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
- (void)iconScaleSliderChanged:(UISlider *)slider {
    CGFloat scale = MAX(0.6, MIN(1.4, slider.value));
    CFPreferencesSetAppValue(ST_BUTTON_ICON_SCALE_KEY,
        (__bridge CFPropertyListRef)@(scale), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 实时预览：百分比与样本图标同步缩放。
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel)
        valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lround(scale * 100)];
    UIImageView *preview = (UIImageView *)[slider.superview viewWithTag:901];
    if (preview) {
        CGFloat size = 26.0 * scale;
        preview.frame = CGRectMake((38.0 - size) / 2.0, (38.0 - size) / 2.0, size, size);
    }
    STPost(ST_CHANGED);
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 2) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"恢复默认外观";
        content.image = STSettingIconNamedTinted(@"reset", 26.0, UIColor.systemRedColor);
        content.textProperties.color = UIColor.systemRedColor;
        cell.contentConfiguration = content;
        return cell;
    }
    if (path.row == 0) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = path.section == 0 ? @"背景颜色" : @"框颜色";
        content.image = STAppearancePaletteIcon([self colorForSection:path.section]);
        cell.contentConfiguration = content;
        // 右侧色块预览 + 箭头，点按打开系统取色器。
        UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
        swatch.backgroundColor = [self colorForSection:path.section];
        swatch.layer.cornerRadius = 17;
        swatch.layer.borderWidth = 0.5;
        swatch.layer.borderColor = UIColor.separatorColor.CGColor;
        swatch.userInteractionEnabled = NO;
        cell.accessoryView = swatch;
        return cell;
    }
    if (path.row == 1) {
        // 背景组：按键文字炫彩发光；选区框组：选区框发光。
        if (path.section == 0) {
            UIListContentConfiguration *content = [cell defaultContentConfiguration];
            content.text = @"按键图标炫光";
            content.image = STSettingIconNamedTinted(@"glow", 26.0, UIColor.systemPurpleColor);
            cell.contentConfiguration = content;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"选区框发光";
        content.image = STSettingIconNamedTinted(@"glow", 26.0, UIColor.systemPinkColor);
        cell.contentConfiguration = content;
        UISwitch *toggle = [UISwitch new];
        toggle.on = STSelectionFrameGlowEnabled();
        [toggle addTarget:self action:@selector(glowSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.section == 0 && path.row == 2) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"动作/底部图标颜色";
        UIColor *custom = STButtonIconCustomColor();
        content.image = STAppearancePaletteIcon(custom ?: UIColor.systemGrayColor);
        cell.contentConfiguration = content;
        if (custom) {
            UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
            swatch.backgroundColor = custom;
            swatch.layer.cornerRadius = 17;
            swatch.layer.borderWidth = 0.5;
            swatch.layer.borderColor = UIColor.separatorColor.CGColor;
            swatch.userInteractionEnabled = NO;
            cell.accessoryView = swatch;
        } else {
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    if (path.section == 0 && path.row == 3) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"图标";
        content.image = STSettingIconNamedTinted(@"gallery", 26.0, UIColor.systemTealColor);
        cell.contentConfiguration = content;
        CGFloat scale = STButtonIconScale();
        UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 188, 38)];
        UIImage *previewIcon = STCustomButtonIcon(@"camera") ?:
            [STMingCuteIcon(@"camera")
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        UIImageView *preview = [[UIImageView alloc] initWithImage:previewIcon];
        preview.tag = 901;
        preview.contentMode = UIViewContentModeScaleAspectFit;
        preview.tintColor = UIColor.labelColor;
        CGFloat previewSize = 26.0 * scale;
        preview.frame = CGRectMake((38.0 - previewSize) / 2.0,
                                   (38.0 - previewSize) / 2.0,
                                   previewSize, previewSize);
        [box addSubview:preview];
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(40, 3, 98, 32)];
        slider.minimumValue = 0.6;
        slider.maximumValue = 1.4;
        slider.value = (float)scale;
        [slider addTarget:self action:@selector(iconScaleSliderChanged:)
         forControlEvents:UIControlEventValueChanged];
        [box addSubview:slider];
        UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(142, 3, 46, 32)];
        value.tag = 900;
        value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        value.textColor = UIColor.secondaryLabelColor;
        value.textAlignment = NSTextAlignmentRight;
        value.text = [NSString stringWithFormat:@"%d%%", (int)lround(scale * 100)];
        [box addSubview:value];
        cell.accessoryView = box;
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
        CFPreferencesSetAppValue(ST_BUTTON_ICON_COLOR_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_BUTTON_ICON_SCALE_KEY, NULL, ST_DOMAIN);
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
    if (path.section == 0 && path.row == 2) {
        if (!STButtonIconCustomColor()) {
            self.colorTarget = 2;
            UIColorPickerViewController *picker = [UIColorPickerViewController new];
            picker.selectedColor = [self colorForSection:2];
            picker.supportsAlpha = YES;
            picker.delegate = self;
            [self presentViewController:picker animated:YES completion:nil];
            return;
        }
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"动作/底部图标颜色"
            message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        [sheet addAction:[UIAlertAction actionWithTitle:@"自定义颜色"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            weakSelf.colorTarget = 2;
            UIColorPickerViewController *picker = [UIColorPickerViewController new];
            picker.selectedColor = [weakSelf colorForSection:2];
            picker.supportsAlpha = YES;
            picker.delegate = weakSelf;
            [weakSelf presentViewController:picker animated:YES completion:nil];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"跟随炫光"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CFPreferencesSetAppValue(ST_BUTTON_ICON_COLOR_KEY, NULL, ST_DOMAIN);
            CFPreferencesAppSynchronize(ST_DOMAIN);
            STPost(ST_CHANGED);
            [weakSelf.tableView reloadData];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        UITableViewCell *cell = [table cellForRowAtIndexPath:path];
        sheet.popoverPresentationController.sourceView = cell ?: table;
        sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : table.bounds;
        [self presentViewController:sheet animated:YES completion:nil];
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
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 4; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 4; // iOS 原生 / 标准 / 即时 / 冻结
    if (section == 1) return 2; // 手势开关 / 上滑高度
    if (section == 2) return 2; // 锁屏长按开关 / 秒数
    return 6; // 音量长按开关/秒数、双击开关/间隔、音量+/音量-
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    NSArray<NSString *> *titles = @[@"触发模式", @"手势触发", @"锁屏键", @"音量键"];
    return titles[(NSUInteger)section];
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
// 开关行：tag 0手势 1锁屏长按 2音量长按 3音量双击。
- (UITableViewCell *)switchCellTitle:(NSString *)title icon:(NSString *)icon
                               color:(UIColor *)color on:(BOOL)on tag:(NSInteger)tag {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    content.image = STSettingIconNamedTinted(icon, 26.0, color);
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *toggle = [UISwitch new];
    toggle.on = on;
    toggle.tag = tag;
    toggle.accessibilityLabel = title;
    [toggle addTarget:self action:@selector(triggerSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}
// 滑杆行：tag 0上滑高度(pt) 1锁屏秒数 2音量长按秒数 3双击间隔。
- (UITableViewCell *)sliderCellTitle:(NSString *)title icon:(NSString *)icon
                               color:(UIColor *)color min:(CGFloat)min
                                 max:(CGFloat)max value:(CGFloat)value
                                 tag:(NSInteger)tag {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    content.image = STSettingIconNamedTinted(icon, 26.0, color);
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 186, 38)];
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 3, 124, 32)];
    slider.minimumValue = (float)min;
    slider.maximumValue = (float)max;
    slider.value = (float)value;
    slider.tag = tag;
    [slider addTarget:self action:@selector(triggerSliderChanged:)
     forControlEvents:UIControlEventValueChanged];
    [box addSubview:slider];
    UILabel *valueLabel = [[UILabel alloc]
        initWithFrame:CGRectMake(128, 3, 58, 32)];
    valueLabel.tag = 900;
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12
        weight:UIFontWeightMedium];
    valueLabel.textColor = UIColor.secondaryLabelColor;
    valueLabel.textAlignment = NSTextAlignmentRight;
    valueLabel.text = tag == 0
        ? [NSString stringWithFormat:@"%dpt", (int)lround(value)]
        : [NSString stringWithFormat:@"%.2fs", value];
    [box addSubview:valueLabel];
    cell.accessoryView = box;
    return cell;
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if (path.section == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        NSArray<NSString *> *titles = @[@"iOS 原生截图", @"标准模式", @"即时模式", @"冻结模式"];
        NSArray<NSString *> *icons = @[@"camera", @"mkEditCrop", @"pin", @"snowflake"];
        NSArray<UIColor *> *colors = @[UIColor.systemBlueColor, UIColor.systemIndigoColor,
                                       UIColor.systemOrangeColor, UIColor.systemTealColor];
        NSInteger mode = (NSInteger)STFloatValue(ST_TRIGGER_MODE_KEY, 0);
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = titles[(NSUInteger)path.row];
        content.image = STSettingIconNamedTinted(icons[(NSUInteger)path.row], 26.0,
                                                 colors[(NSUInteger)path.row]);
        cell.contentConfiguration = content;
        cell.accessoryType = (path.row == mode)
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }
    if (path.section == 1) {
        if (path.row == 0)
            return [self switchCellTitle:@"左/右下角上滑" icon:@"movev"
                color:UIColor.systemTealColor
                on:STGestureTriggerEnabled() tag:0];
        return [self sliderCellTitle:@"上滑高度" icon:@"progress"
            color:UIColor.systemTealColor min:60 max:360
            value:STGestureTriggerHeight() tag:0];
    }
    if (path.section == 2) {
        if (path.row == 0)
            return [self switchCellTitle:@"锁屏键长按" icon:@"power"
                color:UIColor.systemIndigoColor
                on:STLockLongTriggerEnabled() tag:1];
        return [self sliderCellTitle:@"长按秒数" icon:@"progress"
            color:UIColor.systemIndigoColor min:0.5 max:3.0
            value:STLockLongDuration() tag:1];
    }
    // 音量键：长按/双击各自开关+滑杆，共用音量+/音量- 选择。
    if (path.row == 0)
        return [self switchCellTitle:@"音量键长按" icon:@"volumeoff"
            color:UIColor.systemOrangeColor
            on:STVolumeLongTriggerEnabled() tag:2];
    if (path.row == 1)
        return [self sliderCellTitle:@"长按秒数" icon:@"progress"
            color:UIColor.systemOrangeColor min:0.5 max:3.0
            value:STVolumeLongDuration() tag:2];
    if (path.row == 2)
        return [self switchCellTitle:@"音量键双击" icon:@"volumeoff"
            color:UIColor.systemOrangeColor
            on:STVolumeDoubleTriggerEnabled() tag:3];
    if (path.row == 3)
        return [self sliderCellTitle:@"双击间隔" icon:@"progress"
            color:UIColor.systemOrangeColor min:0.2 max:1.0
            value:STVolumeDoubleInterval() tag:3];
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSInteger button = path.row - 4; // 0音量+ 1音量-
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = button == 0 ? @"音量+" : @"音量-";
    content.image = STSettingIconNamedTinted(@"volumeoff", 26.0,
                                             UIColor.systemOrangeColor);
    cell.contentConfiguration = content;
    cell.accessoryType = (button == STVolumeTriggerButton())
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}
- (void)triggerSwitchChanged:(UISwitch *)toggle {
    CFStringRef key = toggle.tag == 0 ? ST_GESTURE_TRIGGER_ENABLED_KEY
        : toggle.tag == 1 ? ST_LOCK_LONG_TRIGGER_ENABLED_KEY
        : toggle.tag == 2 ? ST_VOLUME_LONG_TRIGGER_ENABLED_KEY
        : ST_VOLUME_DOUBLE_TRIGGER_ENABLED_KEY;
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(toggle.isOn),
                             ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)triggerSliderChanged:(UISlider *)slider {
    // 档位：高度 10pt、长按 0.1s、双击间隔 0.05s，拖动即存。
    CGFloat step = slider.tag == 0 ? 10.0 : slider.tag == 3 ? 0.05 : 0.1;
    CGFloat value = lround(slider.value / step) * step;
    value = MAX(slider.minimumValue, MIN(slider.maximumValue, value));
    slider.value = (float)value;
    CFStringRef key = slider.tag == 0 ? ST_GESTURE_TRIGGER_HEIGHT_KEY
        : slider.tag == 1 ? ST_LOCK_LONG_DURATION_KEY
        : slider.tag == 2 ? ST_VOLUME_LONG_DURATION_KEY
        : ST_VOLUME_DOUBLE_INTERVAL_KEY;
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(value),
                             ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel)
        valueLabel.text = slider.tag == 0
            ? [NSString stringWithFormat:@"%dpt", (int)lround(value)]
            : [NSString stringWithFormat:@"%.2fs", value];
    STPost(ST_CHANGED);
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        if (path.row < 0 || path.row > 3) return;
        CFPreferencesSetAppValue(ST_TRIGGER_MODE_KEY,
            (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
    } else if (path.section == 3 && path.row >= 4) {
        CFPreferencesSetAppValue(ST_VOLUME_TRIGGER_BUTTON_KEY,
            (__bridge CFPropertyListRef)@(path.row - 4), ST_DOMAIN);
    } else {
        return; // 开关/滑杆行不走行选择
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// ------------------------------------------------ OCR / 翻译服务设置

static UITableViewCell *STServiceChoiceCell(NSString *title, BOOL checked,
                                            NSString *icon, UIColor *color) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    if (icon.length)
        content.image = STSettingIconNamedTinted(icon, 26.0, color);
    cell.contentConfiguration = content;
    cell.accessoryType = checked ? UITableViewCellAccessoryCheckmark
                                 : UITableViewCellAccessoryNone;
    return cell;
}

// 密钥隐藏状态按偏好键保存在内存：运行测试、切换服务、深浅模式等
// reloadData 会重建 cell，重建时据此恢复圆点/小眼睛，不重置为明文。
static NSMutableSet<NSString *> *STHiddenSecretKeys(void) {
    static NSMutableSet<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ keys = [NSMutableSet set]; });
    return keys;
}

// 密钥行内输入框保存：编辑结束即写入，清空即删除。
@interface STSecretFieldHandler : NSObject
@end
@implementation STSecretFieldHandler
+ (instancetype)shared {
    static STSecretFieldHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ handler = [[STSecretFieldHandler alloc] init]; });
    return handler;
}
- (void)editingEnded:(UITextField *)field {
    NSString *key = field.accessibilityIdentifier;
    if (!key.length) return;
    NSString *text = [field.text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length)
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)text, ST_DOMAIN);
    else
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)returnPressed:(UITextField *)field { [field resignFirstResponder]; }
// 小眼睛切换明文/圆点：按钮与输入框同在 cell contentView。
- (void)toggleSecretVisibility:(UIButton *)button {
    UITextField *field = (UITextField *)[button.superview viewWithTag:7701];
    if (![field isKindOfClass:[UITextField class]]) return;
    NSString *text = field.text;
    field.secureTextEntry = !field.secureTextEntry;
    field.text = text; // 切换 secure 后恢复文本，防编辑中被清空
    NSString *key = field.accessibilityIdentifier;
    if (key.length) {
        if (field.secureTextEntry)
            [STHiddenSecretKeys() addObject:key];
        else
            [STHiddenSecretKeys() removeObject:key];
    }
    [button setImage:[UIImage systemImageNamed:
        field.secureTextEntry ? @"eye.slash" : @"eye"]
            forState:UIControlStateNormal];
}
@end

// 密钥行：标题左、可见输入框右（原只有标题+箭头、点开弹窗才有框，
// 用户看不到账号/密码填哪）。语义色深浅都清晰，默认明文，小眼睛可切圆点隐藏；
// 已隐藏的密钥在 reloadData 重建 cell 后仍保持隐藏。
static UITableViewCell *STServiceSecretCell(NSString *title, CFStringRef key) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    content.textProperties.color = UIColor.labelColor;
    content.image = STSettingIconNamedTinted(@"key", 26.0,
                                             UIColor.systemPurpleColor);
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UITextField *field = [[UITextField alloc] init];
    field.tag = 7701;
    field.accessibilityIdentifier = (__bridge NSString *)key;
    field.text = STPrefString(key);
    field.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:@"点此填写"
            attributes:@{NSForegroundColorAttributeName:
                             UIColor.secondaryLabelColor}];
    BOOL hidden = [STHiddenSecretKeys()
        containsObject:(__bridge NSString *)key];
    field.secureTextEntry = hidden; // 默认明文；已隐藏则重建后仍圆点
    field.textColor = UIColor.labelColor;
    field.backgroundColor = UIColor.secondarySystemFillColor;
    field.layer.cornerRadius = 8;
    field.font = [UIFont systemFontOfSize:14];
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.returnKeyType = UIReturnKeyDone;
    field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 1)];
    field.leftViewMode = UITextFieldViewModeAlways;
    [field addTarget:[STSecretFieldHandler shared]
              action:@selector(editingEnded:)
    forControlEvents:UIControlEventEditingDidEnd];
    [field addTarget:[STSecretFieldHandler shared]
              action:@selector(returnPressed:)
    forControlEvents:UIControlEventEditingDidEndOnExit];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:field];
    // 小眼睛：默认明文（eye），点按切圆点隐藏（eye.slash），再点恢复；
    // 图标跟随保存的隐藏状态，测试刷新后不亮回明文。
    UIButton *eye = [UIButton buttonWithType:UIButtonTypeSystem];
    [eye setImage:[UIImage systemImageNamed:hidden ? @"eye.slash" : @"eye"]
         forState:UIControlStateNormal];
    eye.tintColor = UIColor.secondaryLabelColor;
    [eye addTarget:[STSecretFieldHandler shared]
            action:@selector(toggleSecretVisibility:)
  forControlEvents:UIControlEventTouchUpInside];
    eye.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:eye];
    [NSLayoutConstraint activateConstraints:@[
        [eye.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor
                                           constant:-12],
        [eye.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [eye.widthAnchor constraintEqualToConstant:36],
        [eye.heightAnchor constraintEqualToConstant:36],
        [field.trailingAnchor constraintEqualToAnchor:eye.leadingAnchor
                                             constant:-4],
        [field.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [field.widthAnchor constraintEqualToAnchor:cell.contentView.widthAnchor
                                        multiplier:0.42],
        [field.heightAnchor constraintEqualToConstant:36],
    ]];
    return cell;
}

static void STFocusSecretField(UITableView *table, NSIndexPath *path) {
    UITableViewCell *cell = [table cellForRowAtIndexPath:path];
    UITextField *field = (UITextField *)[cell.contentView viewWithTag:7701];
    [field becomeFirstResponder];
}


// ------------------------------------------------ 识别/翻译测试
// 设置页内走当前选的服务完整链路跑一遍，成功/失败用系统弹窗
// （UIAlertController）显示识别文字/译文或失败原因，底部只有一个键。
// 系统弹窗文字不可长按选中复制（系统限制，用户已确认全系统弹窗）。
static void STShowTestAlert(UIViewController *owner, NSString *title,
                            NSString *message, NSString *buttonTitle) {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
        actionWithTitle:buttonTitle.length ? buttonTitle : @"确定"
                  style:UIAlertActionStyleDefault
                handler:nil]];
    UIViewController *presenter = owner;
    while (presenter.presentedViewController)
        presenter = presenter.presentedViewController;
    [presenter presentViewController:alert animated:YES completion:nil];
}

static UIImage *STOCRTestImage(void) {
    CGSize size = CGSizeMake(900, 420);
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor whiteColor] setFill];
        CGContextFillRect(ctx.CGContext, CGRectMake(0, 0, size.width, size.height));
        NSDictionary *big = @{
            NSFontAttributeName: [UIFont boldSystemFontOfSize:96],
            NSForegroundColorAttributeName: UIColor.blackColor,
        };
        NSString *phrase = @"祝你天天开心";
        CGSize phraseSize = [phrase sizeWithAttributes:big];
        [phrase drawAtPoint:CGPointMake((size.width - phraseSize.width) / 2,
                                        (size.height - phraseSize.height) / 2)
             withAttributes:big];
    }];
}

static UITableViewCell *STServiceTestCell(NSString *title, BOOL running) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = running ? @"测试中…" : title;
    content.textProperties.color = running ? UIColor.secondaryLabelColor
                                           : UIColor.systemBlueColor;
    content.image = STSettingIconNamedTinted(@"check", 26.0,
                                             UIColor.systemGreenColor);
    cell.contentConfiguration = content;
    if (running) {
        UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spin startAnimating];
        cell.accessoryView = spin;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.accessoryView = STDisclosureAccessoryView();
    }
    return cell;
}

@implementation STOCRSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"OCR 服务";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.filterSpacesSwitch = [UISwitch new];
    self.filterSpacesSwitch.accessibilityLabel = @"自动过滤空格";
    [self.filterSpacesSwitch addTarget:self action:@selector(filterSpacesChanged:)
                      forControlEvents:UIControlEventValueChanged];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.filterSpacesSwitch.on = STOCRFilterSpacesEnabled();
}
- (void)filterSpacesChanged:(UISwitch *)sender {
    CFPreferencesSetAppValue(ST_OCR_FILTER_SPACES_KEY,
        sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 4; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return (NSInteger)STOCRServiceTitles().count + 1;
        case 1: return 1;
        default: return 2;
    }
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"识别服务";
        case 1: return @"识别测试";
        case 2: return @"百度 OCR 密钥";
        default: return @"腾讯 OCR 密钥";
    }
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case 0: {
            if (path.row == (NSInteger)STOCRServiceTitles().count) {
                UITableViewCell *cell = [[UITableViewCell alloc]
                    initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
                UIListContentConfiguration *content = [cell defaultContentConfiguration];
                content.text = @"自动过滤空格";
                content.image = STSettingIconNamedTinted(@"ocr", 26.0,
                                                         UIColor.systemIndigoColor);
                cell.contentConfiguration = content;
                cell.accessoryView = self.filterSpacesSwitch;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                return cell;
            }
            NSArray<NSString *> *icons = @[@"ocr", @"cloud", @"cloud"];
            NSArray<UIColor *> *colors = @[UIColor.systemBlueColor,
                                           UIColor.systemOrangeColor,
                                           UIColor.systemTealColor];
            return STServiceChoiceCell(STOCRServiceTitles()[(NSUInteger)path.row],
                                       path.row == STOCRServiceValue(),
                                       icons[(NSUInteger)path.row],
                                       colors[(NSUInteger)path.row]);
        }
        case 2:
            return path.row == 0
                ? STServiceSecretCell(@"API Key", ST_OCR_BAIDU_API_KEY)
                : STServiceSecretCell(@"Secret Key", ST_OCR_BAIDU_SECRET_KEY);
        case 1:
            return STServiceTestCell(@"运行识别测试", self.testRunning);
        default:
            return path.row == 0
                ? STServiceSecretCell(@"SecretId", ST_OCR_TENCENT_SECRET_ID_KEY)
                : STServiceSecretCell(@"SecretKey", ST_OCR_TENCENT_SECRET_KEY_KEY);
    }
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    __weak typeof(self) weakSelf = self;
    if (path.section == 1) {
        if (self.testRunning) return;
        self.testRunning = YES;
        [table reloadData];
        UIImage *image = STOCRTestImage();
        STOCRRecognize(image, ^(NSString *text, NSString *message) {
            NSString *normalized = [[text componentsSeparatedByCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet]
                componentsJoinedByString:@""];
            BOOL success = [normalized containsString:@"祝你天天开心"];
            STOCRSettingsController *strong = weakSelf;
            if (!strong) return;
            strong.testRunning = NO;
            [strong.tableView reloadData];
            if (success) {
                STShowTestAlert(strong, @"祝你天天开心", nil, @"识别成功");
            } else {
                NSString *reason = message.length ? message
                    : (text.length ? @"未识别出「祝你天天开心」"
                                   : @"未识别到文字");
                STShowTestAlert(strong, @"识别失败", reason, @"确定");
            }
        });
        return;
    }
    switch (path.section) {
        case 0:
            if (path.row >= (NSInteger)STOCRServiceTitles().count) return;
            CFPreferencesSetAppValue(ST_OCR_SERVICE_KEY,
                (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
            break;
        default:
            STFocusSecretField(table, path);
            return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// 翻译服务显示顺序：系统翻译/百度翻译/有道翻译/DeepL（免API）/
// Google（免API）。枚举值不变，只改行序映射。
static NSInteger STTranslateServiceForRow(NSInteger row) {
    static const NSInteger order[] = {
        STTranslateServiceSystem, STTranslateServiceBaidu,
        STTranslateServiceYoudao, STTranslateServiceDeepL,
        STTranslateServiceGoogle
    };
    if (row < 0 || row >= (NSInteger)(sizeof(order) / sizeof(order[0])))
        return STTranslateServiceGoogle;
    return order[row];
}

@implementation STTranslateSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    // 翻译服务列表已删「关闭」：旧值停在关闭时迁到 Google（免API），
    // 保证进页面必有一项选中、翻译功能可用。
    if (STTranslateServiceValue() == STTranslateServiceOff) {
        CFPreferencesSetAppValue(ST_TRANSLATE_SERVICE_KEY,
            (__bridge CFPropertyListRef)@(STTranslateServiceGoogle), ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
    }
    self.title = @"翻译服务";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 5; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        // 服务列表删「关闭」（枚举 0），显示顺序系统/百度/有道/DeepL/Google，
        // 行号经 STTranslateServiceForRow 映射到枚举值。
        case 0: return (NSInteger)STTranslateServiceTitles().count - 1;
        case 1: return 1;
        case 2: return 1; // 目标语言只一行显示当前语言，点按弹窗选
        default: return 2;
    }
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"翻译服务";
        case 1: return @"翻译测试";
        case 2: return @"目标语言";
        case 3: return @"有道翻译密钥";
        default: return @"百度翻译密钥";
    }
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case 0: {
            // 显示顺序系统/百度/有道/DeepL/Google，图标颜色跟服务走不跟行走。
            NSInteger service = STTranslateServiceForRow(path.row);
            NSArray<NSString *> *icons = @[@"translate", @"book",
                                           @"cloud", @"translate", @"translate"];
            NSArray<UIColor *> *colors = @[UIColor.systemBlueColor,
                                           UIColor.systemPinkColor,
                                           UIColor.systemOrangeColor,
                                           UIColor.systemGreenColor,
                                           UIColor.systemTealColor];
            return STServiceChoiceCell(STTranslateServiceTitles()[(NSUInteger)service],
                                       service == STTranslateServiceValue(),
                                       icons[(NSUInteger)(service - 1)],
                                       colors[(NSUInteger)(service - 1)]);
        }
        case 1:
            return STServiceTestCell(@"运行翻译测试", self.testRunning);
        case 2: {
            // 目标语言单行：只显示当前语言 + 箭头，点按弹窗列表选 19 种，
            // 不再整组平铺占屏。
            UITableViewCell *cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            UIListContentConfiguration *content = [cell defaultContentConfiguration];
            content.text = STTranslateTargetTitles()
                [(NSUInteger)STTranslateTargetValue()];
            content.image = STSettingIconNamedTinted(@"translate", 26.0,
                                                     UIColor.systemIndigoColor);
            cell.contentConfiguration = content;
            cell.accessoryView = STDisclosureAccessoryView();
            return cell;
        }
        case 3:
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
    if (path.section == 1) {
        if (self.testRunning) return;
        self.testRunning = YES;
        [table reloadData];
        NSString *sample = @"Wish you happiness every day";
        STTranslateText(sample, ^(NSString *translated, NSString *errorMessage) {
            STTranslateSettingsController *strong = weakSelf;
            if (!strong) return;
            strong.testRunning = NO;
            [strong.tableView reloadData];
            if (translated.length) {
                STShowTestAlert(strong, nil, translated, @"翻译成功");
            } else {
                STShowTestAlert(strong, @"翻译失败",
                    errorMessage.length ? errorMessage : @"未返回译文",
                    @"确定");
            }
        });
        return;
    }
    switch (path.section) {
        case 0:
            // 行号经显示顺序映射到服务枚举（第一行系统翻译）。
            CFPreferencesSetAppValue(ST_TRANSLATE_SERVICE_KEY,
                (__bridge CFPropertyListRef)@(STTranslateServiceForRow(path.row)),
                ST_DOMAIN);
            break;
        case 2: {
            // 点按目标语言行 → 弹窗列表选 19 种，当前语言带 ✓。
            UIAlertController *sheet = [UIAlertController
                alertControllerWithTitle:@"目标语言"
                message:nil
                preferredStyle:UIAlertControllerStyleActionSheet];
            NSArray<NSString *> *titles = STTranslateTargetTitles();
            NSInteger current = STTranslateTargetValue();
            for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
                NSString *title = i == current
                    ? [@"✓ " stringByAppendingString:titles[(NSUInteger)i]]
                    : titles[(NSUInteger)i];
                [sheet addAction:[UIAlertAction actionWithTitle:title
                    style:UIAlertActionStyleDefault
                    handler:^(__unused UIAlertAction *action) {
                        CFPreferencesSetAppValue(ST_TRANSLATE_TARGET_KEY,
                            (__bridge CFPropertyListRef)@(i), ST_DOMAIN);
                        CFPreferencesAppSynchronize(ST_DOMAIN);
                        STPost(ST_CHANGED);
                        [weakSelf.tableView reloadData];
                    }]];
            }
            [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            // iPad 弹窗锚点（iPhone 底部弹出不受影响）。
            UITableViewCell *cell = [table cellForRowAtIndexPath:path];
            sheet.popoverPresentationController.sourceView = cell ?: table;
            sheet.popoverPresentationController.sourceRect =
                cell ? cell.bounds : table.bounds;
            [self presentViewController:sheet animated:YES completion:nil];
            return;
        }
        default:
            STFocusSecretField(table, path);
            return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// ------------------------------------------------ URL链接（套壳/编辑/历史/翻译/按键点按长按）
@implementation STURLButtonSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"URL链接";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.urlSwitch = [self makeSwitch:@"URL套壳"];
    self.urlEditSwitch = [self makeSwitch:@"URL编辑"];
    self.urlHistorySwitch = [self makeSwitch:@"URL历史"];
    self.urlTranslateSwitch = [self makeSwitch:@"URL翻译"];
    [self refreshSwitches];
}
- (UISwitch *)makeSwitch:(NSString *)label {
    UISwitch *toggle = [UISwitch new];
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(toggleChanged:)
        forControlEvents:UIControlEventValueChanged];
    return toggle;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshSwitches];
    [self.tableView reloadData];
}
- (void)refreshSwitches {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.urlSwitch.on = STFlag(ST_URL_FRAME_KEY, NO);
    self.urlEditSwitch.on = STFlag(ST_URL_EDIT_KEY, NO);
    self.urlHistorySwitch.on = STFlag(ST_URL_HISTORY_KEY, NO);
    self.urlTranslateSwitch.on = STFlag(ST_URL_TRANSLATE_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = sender == self.urlTranslateSwitch ? ST_URL_TRANSLATE_KEY
        : sender == self.urlHistorySwitch ? ST_URL_HISTORY_KEY
        : sender == self.urlEditSwitch ? ST_URL_EDIT_KEY : ST_URL_FRAME_KEY;
    CFPreferencesSetAppValue(key,
        sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.tableView reloadData]; // 开启显示行右链接、关闭隐藏
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"截图工具" message:text
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 4 : 2;
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 0) {
        NSInteger mode = path.row; // 0套壳 1编辑 2历史 3翻译
        CFStringRef enableKey = mode == 3 ? ST_URL_TRANSLATE_KEY
            : mode == 2 ? ST_URL_HISTORY_KEY
            : mode == 1 ? ST_URL_EDIT_KEY : ST_URL_FRAME_KEY;
        BOOL on = STFlag(enableKey, NO);
        content.text = mode == 3 ? @"URL翻译"
            : mode == 2 ? @"URL历史"
            : mode == 1 ? @"URL编辑" : @"URL套壳";
        content.image = STSettingIconNamedTinted(@"url", 26.0,
            mode == 3 ? UIColor.systemTealColor
            : mode == 2 ? UIColor.systemPurpleColor
            : mode == 1 ? UIColor.systemOrangeColor : UIColor.systemBlueColor);
        content.textProperties.numberOfLines = 1;
        if (on) {
            // 链接本体展示在行右边（开关左侧），不带「链接」二字；
            // 长链接中间截断，点行身进编辑看/改完整链接。
            content.secondaryText = mode == 3 ? STURLTranslateLink()
                : mode == 2 ? STURLHistoryLink()
                : mode == 1 ? STURLEditLink() : STURLFrameLink();
            content.prefersSideBySideTextAndSecondaryText = YES;
            content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
            content.secondaryTextProperties.font =
                [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
            content.secondaryTextProperties.numberOfLines = 1;
            content.secondaryTextProperties.lineBreakMode =
                NSLineBreakByTruncatingMiddle;
            content.secondaryTextProperties.alignment =
                UIListContentTextAlignmentNatural;
        }
        cell.accessoryView = mode == 3 ? self.urlTranslateSwitch
            : mode == 2 ? self.urlHistorySwitch
            : mode == 1 ? self.urlEditSwitch : self.urlSwitch;
        cell.selectionStyle = on ? UITableViewCellSelectionStyleDefault
                                 : UITableViewCellSelectionStyleNone;
        cell.accessibilityHint = on ? @"点按修改链接" : nil;
    } else {
        BOOL tap = path.row == 0;
        content.text = tap ? @"点按链接" : @"长按链接";
        content.image = STSettingIconNamedTinted(@"url", 26.0,
            tap ? UIColor.systemOrangeColor : UIColor.systemTealColor);
        cell.accessoryView = STDisclosureAccessoryView();
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        // 开启时点行身改链接；关闭不可点（开关照常拨）。
        if (path.row == 0 && STFlag(ST_URL_FRAME_KEY, NO))
            [self editURLLinkForKey:ST_URL_FRAME_LINK_KEY mode:0];
        else if (path.row == 1 && STFlag(ST_URL_EDIT_KEY, NO))
            [self editURLLinkForKey:ST_URL_EDIT_LINK_KEY mode:1];
        else if (path.row == 2 && STFlag(ST_URL_HISTORY_KEY, NO))
            [self editURLLinkForKey:ST_URL_HISTORY_LINK_KEY mode:2];
        else if (path.row == 3 && STFlag(ST_URL_TRANSLATE_KEY, NO))
            [self editURLLinkForKey:ST_URL_TRANSLATE_LINK_KEY mode:3];
        return;
    }
    BOOL tap = path.row == 0;
    CFStringRef key = tap ? ST_URL_BUTTON_TAP_LINK_KEY : ST_URL_BUTTON_LONG_LINK_KEY;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:tap ? @"点按链接" : @"长按链接"
        message:@"填写要打开的URL（开头字母://后面有字）。不填默认为空，按键无动作。"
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
                // 校验放宽：只要「开头://后面有内容」即可，不强制
                // https、不限开头字符（同 URL套壳/编辑/历史/翻译）。
                NSRange sep = [text rangeOfString:@"://"];
                BOOL valid = sep.location != NSNotFound &&
                    sep.location > 0 && text.length > sep.location + 3;
                if (!valid) {
                    UIAlertController *bad = [UIAlertController
                        alertControllerWithTitle:@"链接格式不正确"
                        message:@"链接要「开头字母://后面有字」，如 xxx://action。未保存。"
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
- (void)editURLLinkForKey:(CFStringRef)key mode:(NSInteger)mode {
    NSString *defaultLink = mode == 3 ? @"ntonia://fy"
        : mode == 2 ? @"ntonia://ls"
        : mode == 1 ? @"ntonia://bj" : @"ntonia://tk";
    NSString *title = mode == 3 ? @"URL翻译链接"
        : mode == 2 ? @"URL历史链接"
        : mode == 1 ? @"URL编辑链接" : @"URL套壳链接";
    NSString *hint = mode == 3
        ? @"打开这个链接会直接全屏翻译当前画面（译文原位盖住原文，同底部翻译键）。默认 ntonia://fy；可清空恢复默认，也可自定义任意链接（如 xxx://translate）。"
        : mode == 2
        ? @"打开这个链接会直接打开历史记录。默认 ntonia://ls；可清空恢复默认，也可自定义任意链接（如 xxx://history）。"
        : mode == 1
        ? @"打开这个链接会直接进入当前截图的编辑界面。默认 ntonia://bj；可清空恢复默认，也可自定义任意链接（如 xxx://edit）。"
        : @"打开这个链接就会给当前截图套壳（同点悬浮「套壳」按键）。默认 ntonia://tk；可清空恢复默认，也可自定义任意链接（如 xxx://tk）。";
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
            [weakSelf showMessage:@"链接只要「开头://后面有内容」即可，例如 ntonia://tk 或 xxx://tk，不用 https。"];
            return;
        } else {
            // 不能与另外三条链接相同（否则无法区分套壳/编辑/历史/翻译）
            CFStringRef otherKeys[] = {ST_URL_FRAME_LINK_KEY,
                ST_URL_EDIT_LINK_KEY, ST_URL_HISTORY_LINK_KEY,
                ST_URL_TRANSLATE_LINK_KEY};
            NSString *otherDefaults[] = {@"ntonia://tk", @"ntonia://bj",
                @"ntonia://ls", @"ntonia://fy"};
            for (NSInteger i = 0; i < 4; i++) {
                if (i == mode) continue;
                id otherStored = CFBridgingRelease(
                    CFPreferencesCopyAppValue(otherKeys[i], ST_DOMAIN));
                NSString *otherLink = [otherStored isKindOfClass:NSString.class]
                    && [(NSString *)otherStored length]
                    ? otherStored : otherDefaults[i];
                if ([text.lowercaseString
                        isEqualToString:[otherLink lowercaseString]]) {
                    [weakSelf showMessage:@"这条链接和另一条（URL套壳/URL编辑/URL历史/URL翻译）相同了，请换一个。"];
                    return;
                }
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
@end

// 自定义图标独立页：动作条/底部条/贴图菜单/编辑界面分类列全。
// 同一图标 key 跨界面共用同一张自定义图（改一处同步），编辑工具
// key 为 mk* 独立。点行选图/恢复默认，保存后 ST_CHANGED 刷新。
@implementation STCustomIconSettingsController
- (NSArray<NSArray<NSArray<NSString *> *> *> *)categories {
    return @[
        @[@[@"贴图", @"pin"], @[@"复制", @"copy"], @[@"保存", @"save"],
          @[@"分享", @"share"], @[@"编辑", @"edit"], @[@"套壳", @"frame"],
          @[@"OCR", @"ocr"], @[@"扫码", @"qrcode"], @[@"历史", @"history"],
          @[@"关闭", @"close"], @[@"URL", @"link"], @[@"翻译", @"translate"],
          @[@"AI（键盘侠）", @"ai"], @[@"取字（键盘侠）", @"aitext"],
          @[@"翻译（键盘侠）", @"aitranslate"], @[@"截图（键盘侠）", @"kbshot"]],
        @[@[@"截图", @"camera"], @[@"套壳", @"frame"], @[@"长截图", @"longshot"],
          @[@"OCR", @"ocr"], @[@"关闭", @"close"],
          @[@"编辑", @"edit"], @[@"翻译", @"translate"],
          @[@"AI（键盘侠）", @"ai"], @[@"取字（键盘侠）", @"aitext"],
          @[@"翻译（键盘侠）", @"aitranslate"], @[@"截图（键盘侠）", @"kbshot"]],
        @[@[@"复制", @"copy"], @[@"保存", @"save"], @[@"分享", @"share"],
          @[@"编辑", @"edit"], @[@"套壳", @"frame"], @[@"OCR", @"ocr"],
          @[@"扫码", @"qrcode"], @[@"阴影", @"shadow"],
          @[@"关闭此图", @"close"], @[@"关闭全部", @"trash"]],
        @[@[@"移动", @"mkMove"], @[@"涂鸦", @"mkDoodle"], @[@"箭头", @"mkArrow"],
          @[@"打码", @"mkMosaic"], @[@"方框", @"mkRect"], @[@"高亮", @"mkHighlight"],
          @[@"文字", @"mkText"], @[@"放大镜", @"mkMagnifier"],
          @[@"裁切", @"mkEditCrop"], @[@"撤销", @"mkUndo"], @[@"重做", @"mkRedo"],
          @[@"复制", @"mkCopy"], @[@"套壳", @"editorFrame"],
          @[@"已套壳", @"editorCheck"], @[@"保存", @"mkSave"], @[@"取消", @"mkCancel"]],
    ];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"图标更改";
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 5; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 4) return 1;
    return (NSInteger)[self categories][(NSUInteger)section].count;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    return @[@"动作条", @"底部条", @"贴图菜单", @"编辑界面", @""][ (NSUInteger)section];
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return @"点任意行从相册选图更换图标，PNG/JPG 均可，透明 PNG 效果最好。同名功能在各界面共用一张图，改一处同步。";
    return nil;
}
- (UIImage *)defaultIconForKey:(NSString *)key section:(NSInteger)section {
    if (section == 3) {
        UIImage *icon = STIconNamedSized(key, 26.0);
        return [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    NSString *settingIcon = [key isEqualToString:@"link"] ? @"url"
        : [key isEqualToString:@"longshot"] ? @"long"
        : [key isEqualToString:@"ai"] ? @"magic"
        : [key isEqualToString:@"aitext"] ? @"ocr"
        : [key isEqualToString:@"aitranslate"] ? @"translate"
        : [key isEqualToString:@"kbshot"] ? @"camera"
        : [key isEqualToString:@"shadow"] ? @"glow"
        : [key isEqualToString:@"trash"] ? @"danger" : key;
    return STSettingIconNamedTinted(settingIcon, 26.0, UIColor.systemIndigoColor);
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 4) {
        content.text = @"全部恢复默认图标";
        content.image = STSettingIconNamedTinted(@"reset", 26.0, UIColor.systemRedColor);
        content.textProperties.color = UIColor.systemRedColor;
        cell.accessoryView = nil;
    } else {
        NSArray<NSString *> *item = [self categories][(NSUInteger)path.section][(NSUInteger)path.row];
        content.text = item[0];
        UIImage *custom = STCustomButtonIcon(item[1]);
        content.image = custom ?: [self defaultIconForKey:item[1] section:path.section];
        content.secondaryText = custom ? @"已自定义" : nil;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        cell.accessoryView = STDisclosureAccessoryView();
    }
    content.imageProperties.maximumSize = CGSizeMake(26, 26);
    content.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 4) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"全部恢复默认图标"
                             message:@"将删除全部自定义图标。"
                      preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
            style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            STRemoveAllCustomButtonIcons();
            STPost(ST_CHANGED);
            [weakSelf.tableView reloadData];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSArray<NSString *> *item = [self categories][(NSUInteger)path.section][(NSUInteger)path.row];
    NSString *key = item[1];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"%@图标", item[0]]
                         message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"从相册选择图片"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        STCustomIconSettingsController *strong = weakSelf;
        if (!strong) return;
        strong.pendingIconKey = key;
        PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
        config.filter = [PHPickerFilter imagesFilter];
        config.selectionLimit = 1;
        PHPickerViewController *picker = [[PHPickerViewController alloc]
            initWithConfiguration:config];
        picker.delegate = strong;
        [strong presentViewController:picker animated:YES completion:nil];
    }]];
    if (STHasCustomButtonIcon(key)) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"恢复默认图标"
            style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            STRemoveCustomButtonIcon(key);
            STPost(ST_CHANGED);
            [weakSelf.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    UITableViewCell *cell = [table cellForRowAtIndexPath:path];
    sheet.popoverPresentationController.sourceView = cell ?: table;
    sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : table.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSString *key = self.pendingIconKey;
    self.pendingIconKey = nil;
    if (!results.count || !key.length) return;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider hasItemConformingToTypeIdentifier:@"public.image"]) return;
    __weak typeof(self) weakSelf = self;
    [provider loadDataRepresentationForTypeIdentifier:@"public.image"
        completionHandler:^(NSData *data, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STCustomIconSettingsController *strong = weakSelf;
            if (!strong) return;
            UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
            if (image && STSaveCustomButtonIcon(key, image)) {
                STPost(ST_CHANGED);
                [strong.tableView reloadData];
            }
            (void)error;
        });
    }];
}
@end
