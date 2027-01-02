#import <Preferences/PSViewController.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "../STIcons.h"
UIImage *STSettingIconNamedTinted(NSString *name, CGFloat pointSize, UIColor *tint);
UIImage *STIconNamedSized(NSString *name, CGFloat pointSize);
#import "../STMingCuteIcons.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import "WatermarkZip.h"
#import "STAboutImages.h"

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

// 长截图水印行图标：素材与动作键长截图一致（STMingCuteIcons
// longshot 线条图），只换设置行底砖背景色——青色 16% 圆角底砖
// + 青色字形，与同组其它水印行同口径（底砖半径/字形内缩照
// STSettingIconNamedTinted）。不再用双调三层叠片 long。
static UIImage *STLongWatermarkIcon(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat size = 26.0;
        UIColor *tint = UIColor.systemTealColor;
        UIImage *base = STMingCuteIcon(@"longshot");
        if (!base) return;
        UIGraphicsImageRendererFormat *fmt =
            [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = UIScreen.mainScreen.scale;
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
            initWithSize:CGSizeMake(size, size) format:fmt];
        image = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *ctx) {
            CGRect tile = CGRectMake(0, 0, size, size);
            UIBezierPath *tilePath = [UIBezierPath
                bezierPathWithRoundedRect:tile cornerRadius:size * 0.28];
            [[tint colorWithAlphaComponent:0.16] setFill];
            [tilePath fill];
            CGRect glyph = CGRectInset(tile, size * 0.15, size * 0.15);
            CGContextRef cg = ctx.CGContext;
            CGContextBeginTransparencyLayer(cg, NULL);
            [base drawInRect:glyph];
            CGContextSetBlendMode(cg, kCGBlendModeSourceIn);
            [tint setFill];
            CGContextFillRect(cg, glyph);
            CGContextEndTransparencyLayer(cg);
        }];
        image = [image imageWithRenderingMode:
            UIImageRenderingModeAlwaysOriginal];
    });
    return image;
}


// 自定义图标从系统「文件」选图：与相册共用保存口径（中心裁正方形
// 144px PNG、保透明）。文件为安全作用域 URL，读完即释放；超大文件
// 直接拒绝，避免在设置进程里整图解码吃内存。
static void STPresentCustomIconFilePicker(
    UIViewController<UIDocumentPickerDelegate> *controller) {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeImage] asCopy:NO];
    picker.delegate = controller;
    picker.allowsMultipleSelection = NO;
    [controller presentViewController:picker animated:YES completion:nil];
}
static BOOL STSaveCustomIconFromFileURL(NSString *key, NSURL *url) {
    if (!key.length || !url) return NO;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSNumber *size = nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    NSData *data = nil;
    if (!size || size.unsignedLongLongValue <= 64 * 1024 * 1024)
        data = [NSData dataWithContentsOfURL:url options:0 error:nil];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data.length || data.length > 64 * 1024 * 1024) return NO;
    UIImage *image = [UIImage imageWithData:data];
    return image.CGImage && STSaveCustomButtonIcon(key, image);
}
static void STShowCustomIconFileError(UIViewController *controller) {
    // 等文件选取器收起后再弹，免得被正在关闭的选取器挡住。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!controller || controller.presentedViewController) return;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"读取图片失败"
                             message:@"请选择 PNG/JPG 等图片文件。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定"
            style:UIAlertActionStyleDefault handler:nil]];
        [controller presentViewController:alert animated:YES completion:nil];
    });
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

// 所有设置行统一整行点击高亮：底色只放在 cell 本体，contentView
// 必须透明，否则不透明内容层会盖住 selectedBackgroundView 左半边，
// 只剩 accessoryView 区域（开关/排序条）发灰，看起来像半条高亮。
// selectionStyle 一律 Default（开关/滑杆行点行身也整条亮，松手由
// 各页 didSelect 立即 deselect）；高亮色用语义 secondarySystemFill，
// 深浅模式自动跟随。
static void STApplySettingsCellHighlight(UITableViewCell *cell) {
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    cell.contentView.backgroundColor = UIColor.clearColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (!cell.selectedBackgroundView) {
        UIView *selected = [UIView new];
        selected.backgroundColor = UIColor.secondarySystemFillColor;
        cell.selectedBackgroundView = selected;
    }
}


// 素材按名称长短排序（夕熙 2027-01-02 定）：名称短的在
// 前、同长按名称本身排（localizedStandardCompare，数字
// 按数值）。素材根子文件夹在设置里没有列表展示（素材
// 跳转是跳 Filza 看根目录，排序归 Filza），设置侧能落
// 的是各素材列表：套壳素材文件夹（FrameLibrary 同口径）、
// 长截图素材条目。水印素材不套：其显示名「素材N」按原序
// 编号，重排会让编号乱序。
static NSComparisonResult STCompareMaterialNameByLength(
    NSString *a, NSString *b) {
    NSUInteger la = a.length, lb = b.length;
    if (la != lb) return la < lb ? NSOrderedAscending
                                 : NSOrderedDescending;
    return [a ?: @"" localizedStandardCompare:b ?: @""];
}

// 设置导航路径自存（夕熙定）：切到别的 App 再回来，系统
// 可能杀进程只恢复到插件首页，也可能同进程把子页栈重置回
// 首页，子页全丢。每次子页出现/被 push 盖住/进后台时把
// 插件首页之后的子页类名链存偏好；首页每次成为栈顶都按
// 链尝试恢复（不再只试实例首次出现——同实例栈被系统重置
// 时首次标记已用掉，旧逻辑不但不恢复还把保存清了）。
// 只有确认手动返回首页/手动退出插件才清保存：手动 pop
// 在 App 前台发生且此前没带子页进过后台；系统重置发生在
// 后台或带子页进后台之后，不误清、不误判手动。
// 还有一层（真机实证）：子页回桌面后重开设置，系统只恢复
// 到系统设置首页、插件首页那层也没了，要重新找插件点进去
// 才恢复子页。本 bundle 那时还没被加载、代码根本没机会跑，
// 所以由注入设置进程的 tweak（Tweak.xm）在设置露脸前把
// 插件首页+子页全链一次落位（挂 DidBecomeActive 分两步
// 推会闪系统首页/插件首页，真机实证已改）；这里的恢复只
// 作手动点进插件时的兜底。保存时一并记时间
// 戳，tweak 只在半小时内自动推回，隔天开设置找 Wi-Fi 不
// 被拽进插件；手动退出/返回首页时时间戳随路径一起清。
#define ST_SETTINGS_NAV_PATH_KEY CFSTR("STSettingsNavPath")
#define ST_SETTINGS_NAV_SAVED_AT_KEY CFSTR("STSettingsNavSavedAt")
static BOOL STSettingsNavManualPop;
static BOOL STSettingsNavBackgroundedWithSubpage;
static __weak UINavigationController *STSettingsNavWeakNav;
static NSUInteger STSettingsNavRootIndex(
    NSArray<UIViewController *> *stack) {
    for (NSUInteger i = 0; i < stack.count; i++) {
        if ([NSStringFromClass(stack[i].class)
                isEqualToString:@"ScreenshotToolsSettingsController"])
            return i;
    }
    return NSNotFound;
}
static void STSettingsNavSaveFrom(UIViewController *from) {
    UINavigationController *nav = from.navigationController;
    if (!nav) return;
    STSettingsNavWeakNav = nav;
    // 进后台兜底保存：此前保存若漏了，杀进程前再存一次；
    // 只在栈里确有子页时存并记标记，栈已被系统重置成
    // 首页时绝不清保存（那正是要恢复的路径）。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidEnterBackgroundNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *note) {
                UINavigationController *n = STSettingsNavWeakNav;
                NSArray<UIViewController *> *s = n.viewControllers;
                NSUInteger r = STSettingsNavRootIndex(s);
                if (r != NSNotFound && s.count > r + 1) {
                    STSettingsNavBackgroundedWithSubpage = YES;
                    STSettingsNavSaveFrom(s.lastObject);
                }
            }];
        // 切回来栈完好（子页还在栈顶）：稍等系统重置窗口
        // 过了再清后台标记，免之后手动返回首页被误恢复；
        // 栈已被重置成首页则不清，留给首页恢复消费。
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationWillEnterForegroundNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *note) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.5 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    UINavigationController *n = STSettingsNavWeakNav;
                    NSArray<UIViewController *> *s = n.viewControllers;
                    NSUInteger r = STSettingsNavRootIndex(s);
                    if (r != NSNotFound && s.count > r + 1)
                        STSettingsNavBackgroundedWithSubpage = NO;
                });
            }];
    });
    NSArray<UIViewController *> *stack = nav.viewControllers;
    NSUInteger rootIdx = STSettingsNavRootIndex(stack);
    if (rootIdx == NSNotFound) return;
    NSMutableArray<NSString *> *path = [NSMutableArray array];
    for (NSUInteger i = rootIdx + 1; i < stack.count; i++)
        [path addObject:NSStringFromClass(stack[i].class)];
    CFPreferencesSetAppValue(ST_SETTINGS_NAV_PATH_KEY,
        path.count ? (__bridge CFPropertyListRef)path : NULL,
        ST_DOMAIN);
    // 时间戳给 tweak 的自动推回判新鲜度（进后台兜底保存会
    // 把它刷新到回桌面那一刻）；链为空时一并清掉。
    CFPreferencesSetAppValue(ST_SETTINGS_NAV_SAVED_AT_KEY,
        path.count ? (__bridge CFPropertyListRef)
            @([NSDate date].timeIntervalSince1970) : NULL,
        ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
static void STSettingsNavClear(void) {
    CFPreferencesSetAppValue(ST_SETTINGS_NAV_PATH_KEY, NULL,
                             ST_DOMAIN);
    CFPreferencesSetAppValue(ST_SETTINGS_NAV_SAVED_AT_KEY, NULL,
                             ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
// 可恢复子页白名单（Tweak.xm STSettingsPageForName 同一份
// 名单，改这里必须同步那边）：表格页按 insetGrouped 建、普通页直接
// init。需带图/文件才能开的预览页（水印预览/结果预览）
// 不恢复，链到它为止截断，停在上一层。
static UIViewController *STSettingsNavControllerForName(NSString *name) {
    static NSSet<NSString *> *tableNames;
    static NSSet<NSString *> *plainNames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tableNames = [NSSet setWithArray:@[
            @"STTriggerModeController",
            @"STStatusBarLeftController", @"STStatusBarRightController",
            @"STFrameSettingsController", @"STFrameChoiceController",
            @"STRecordFrameSettingsController",
            @"STFrameLibraryController", @"STScrollshotFrameLibraryController",
            @"STWatermarkSettingsController",
            @"STWatermarkLibraryController",
            @"STEditorToolsSettingsController",
            @"STButtonFeaturesController",
            @"STActionBarSettingsController",
            @"STBottomBarSettingsController",
            @"STNoticeSettingsController",
            @"STTranslateSettingsController", @"STOCRSettingsController",
            @"STAISettingsController",
            @"STURLLinksSettingsController",
            @"STAppearanceSettingsController",
            @"STHideStatusBarController", @"STSpecialFeaturesController",
            @"STCustomIconSettingsController"]];
        plainNames = [NSSet setWithArray:@[
            @"STButtonGlowTierController", @"STBaiduTutorialController",
            @"STBaiduOCRTutorialController"]];
    });
    Class cls = NSClassFromString(name);
    if (!cls) return nil;
    if ([tableNames containsObject:name])
        // 子页都是 PSListController 子类，走原生 init
        // （父类自己建 grouped 表），与父页 detail push
        // 系统实例化的方式一致。
        return [[cls alloc] init];
    if ([plainNames containsObject:name]) return [[cls alloc] init];
    return nil;
}
static BOOL STSettingsNavRestore(UIViewController *root) {
    UINavigationController *nav = root.navigationController;
    if (!nav) return NO;
    STSettingsNavWeakNav = nav;
    // 栈里已有子页（进程没死、只是切回来）不重复恢复。
    if (nav.viewControllers.lastObject != root) return NO;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(
        ST_SETTINGS_NAV_PATH_KEY, ST_DOMAIN));
    if (![stored isKindOfClass:[NSArray class]] || ![stored count])
        return NO;
    NSMutableArray<UIViewController *> *stack =
        [nav.viewControllers mutableCopy];
    for (id name in stored) {
        if (![name isKindOfClass:[NSString class]]) break;
        UIViewController *next = STSettingsNavControllerForName(name);
        if (!next) break; // 不可恢复页截断，停在上一层
        [stack addObject:next];
    }
    if (stack.count <= nav.viewControllers.count) return NO;
    [nav setViewControllers:stack animated:NO];
    return nav.viewControllers.lastObject != root;
}
// 首页成为栈顶时调用（willAppear 先试、didAppear 再试）：
// 手动返回首页才清保存不恢复；带子页进过后台/进程新起/
// 系统重置栈都恢复。willAppear 在转场中 setViewControllers
// 可能被导航转场吞掉，所以 didAppear 必须能重试，且重试前
// 绝不能清保存——旧逻辑首次标记+willAppear 清保存正是
// 切 App 回来变首页且路径被抹掉的根因。
static void STSettingsNavMaybeRestore(UIViewController *root) {
    if (root.navigationController.topViewController != root) return;
    if (STSettingsNavManualPop &&
        !STSettingsNavBackgroundedWithSubpage) {
        STSettingsNavManualPop = NO;
        STSettingsNavClear();
        return;
    }
    if (STSettingsNavRestore(root)) {
        STSettingsNavManualPop = NO;
        STSettingsNavBackgroundedWithSubpage = NO;
    }
}

// 设置子页基类：统一语义底色 + 深浅切换强制刷新。
// 此前各页 cell 未显式设背景、trait 变化无人刷新，切深色后
// 外观页卡片仍白底、URL 页灰卡（旧 trait 下解析的底色残留）。
// 基类在 willDisplay 时给每行显式 secondarySystemGrouped 语义色，
// trait 的 userInterfaceStyle 变化（或回页面时发现已变化）整表
// reloadData 重建 cell，文字/图标/描边 CGColor 一并按新 trait 解析。
@interface STSettingsTableController ()
@end
@implementation STSettingsTableController {
    UIUserInterfaceStyle _lastInterfaceStyle;
}
// PSListController 不是 UITableViewController：真机（iOS 16.3.1）
// 只有 table、没有 tableView，Theos 头文件却声明了 tableView，
// 编译能过、运行时 doesNotRecognizeSelector 崩（2027-01-01
// Preferences .ips，首页 viewDidLoad 取 self.tableView 处）。
// 子页代码全按 UITableViewController 写 self.tableView，这里
// 补上转发到 table；table 未建时从 view 层级兜底找。
- (UITableView *)tableView {
    UITableView *table = self.table;
    if (table || !self.isViewLoaded) return table;
    if ([self.view isKindOfClass:UITableView.class])
        return (UITableView *)self.view;
    for (UIView *sub in self.view.subviews)
        if ([sub isKindOfClass:UITableView.class])
            return (UITableView *)sub;
    return nil;
}
- (void)st_applySemanticColors {
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.separatorColor = UIColor.separatorColor;
    for (UITableViewCell *cell in self.tableView.visibleCells)
        STApplySettingsCellHighlight(cell);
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
    // 子页不用 specifier 内容：父类 viewDidLoad 可能按
    // specifier 的 bundle/plutil 去读 Root.plist（旧残留
    // 文件），读到的数组与自定义数据源对不上。显式清空
    // 父类数组，数据源全走各页自己的实现；不再重写
    // specifiers getter 返回 @[]——父类内部读 ivar 与
    // getter 不一致，点行 push 子页时闪退（2027-01-01
    // 真机视频：首页点触发模式等行直接回桌面）。
    // 注意崩溃点在 super viewDidLoad 内部的 reloadData，
    // 早于下面这行清空：靠基类全覆盖 header/footer 高度
    // 等代理方法挡住父类 groups[section] 越界，见下方
    // heightForHeaderInSection 处注释，覆盖不能删。
    [self setSpecifiers:[NSMutableArray array]];
    _lastInterfaceStyle = self.traitCollection.userInterfaceStyle;
    [self st_applySemanticColors];
    [self.tableView reloadData];
}
// 全设置子页统一摘长按竞争者（2027-01-03 口味调节页长按
// 闪退：此前只有素材/水印/改名页摘，口味等普通子页没摘，
// 第三方 QuickPrefs 长按挂在 cell 子树上、handler 按
// specifier 路子发消息，本页 specifiers 为空必崩）。
// 基类每次出现整表递归摘 + 下一 runloop/0.35 秒延迟补摘
// （对方可能 layout/didMoveToWindow 后才挂），willDisplay
// 逐格同步+异步摘兜新出生格子。本页自有长按靠 stKeep:
// 名标记保留（素材预览/改名/≡ 排序），文本框子树跳过
// 保长按粘贴，见 FrameLibrary 摘除实现。
- (void)st_stripLongPressCompetitors {
    STStripSettingsTableLongPressCompetitors(self.tableView, nil);
}
- (void)st_stripLongPressCompetitorsSoon {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf st_stripLongPressCompetitors];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf st_stripLongPressCompetitors];
    });
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 系统拖放长按必须关死且每次出现重关：PSListController
    // 可能在自己的 viewWillAppear/reload 里按 specifier 可
    // 拖动口径把 dragInteractionEnabled 重新打开，只在
    // viewDidLoad 关一次挡不住（动作/底部页长按改名闪退
    // 嫌疑环：拖放长按与改名长按同阈值触发，父类
    // itemsForBeginningDragSession 按 indexPath 查空
    // specifiers 越界）。子页排序全走自绘 ≡，不用系统拖放。
    self.tableView.dragInteractionEnabled = NO;
    [self st_stripLongPressCompetitors];
    [self st_stripLongPressCompetitorsSoon];
    [self st_refreshForInterfaceStyleIfNeeded];
    // 导航路径自存：本页成为栈顶（含手动返回到本层）存
    // 当前链，返回越浅存得越短。本页还在栈顶说明不是
    // 手动退回首页，清手动标记（滑返回取消也走这里）；
    // 带子页进后台后栈完好切回来，同样清后台标记。
    if (self.navigationController.topViewController == self) {
        STSettingsNavManualPop = NO;
        STSettingsNavBackgroundedWithSubpage = NO;
        STSettingsNavSaveFrom(self);
    }
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self st_stripLongPressCompetitors];
    [self st_stripLongPressCompetitorsSoon];
    // willAppear 时栈顶判定若因转场没赶上，出现完再存一次。
    if (self.navigationController.topViewController == self)
        STSettingsNavSaveFrom(self);
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController) {
        // 前台手动 pop 且没带子页进过后台：记手动，退到
        // 首页时清保存不恢复；退到上一层子页时其 willAppear
        // 会清标记并存短链。后台被系统重置栈的 pop 不记
        // 手动，保存留给切回来恢复。
        if (UIApplication.sharedApplication.applicationState ==
                UIApplicationStateActive &&
            !STSettingsNavBackgroundedWithSubpage)
            STSettingsNavManualPop = YES;
    } else if (self.navigationController.topViewController != self) {
        // 被新子页 push 盖住时存全链：新子页若是普通页
        // （炫光档/教程）不走本基类，靠这里记下它。
        STSettingsNavSaveFrom(self);
    }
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
// 子页内容仍是自定义表格（滑杆/排序/取色等 specifier 表达
// 不了），但父类换成与 GameCard 同款 PSListController：
// 父页 specifier 的 detail 指向本页、push 时系统给本页挂
// specifier，Preferences 认这条父子链，回桌面重开设置
// 不再把栈重置回插件首页。specifiers 本身不用（viewDidLoad
// 里显式 setSpecifiers 空数组）；数据源/行高/组标题/
// 编辑/点选在基类给安全默认，防 PSListController 按空
// specifier 数组取行越界，各页自己的实现照常覆盖。
// 数据源安全默认同理：不给的话 PSListController 按空
// specifiers 算组数=0，漏写 numberOfSections 的子页会空白。
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}
- (NSInteger)tableView:(UITableView *)tableView
    numberOfRowsInSection:(NSInteger)section { return 0; }
- (UITableViewCell *)tableView:(UITableView *)tableView
    cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}
- (CGFloat)tableView:(UITableView *)tableView
    heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return tableView.rowHeight;
}
- (NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)tableView
    titleForFooterInSection:(NSInteger)section { return nil; }
// 以下代理方法必须在基类全覆盖，不许落到 PSListController
// 的实现：父类按 specifier 的组数组取 section（私有
// _tableView:heightForCustomInSection:isHeader: 里
// groups[section]），子页 specifiers 是空的、自定义数据源
// 却报 1–5 组，super viewDidLoad 里 reloadData 一查
// header 高度就数组越界闪退（2027-01-01 04:37 Preferences
// .ips：PSListController viewDidLoad→reloadData→
// heightForCustomInSection→NSArray objectAtIndex 越界，
// 首页点任一子页行即回桌面）。高度口径照 grouped 系统
// 设置：无标题组头 18pt、组脚 8pt 组间距；有标题按
// footnote 字高算（长页脚自动换行不截断），不用
// automaticDimension 猜标题组头/组脚的自适应结果；
// view 返回 nil 走标题默认组头/组脚。
- (CGFloat)st_heightForSectionTitle:(NSString *)title
                          tableView:(UITableView *)tableView
                             header:(BOOL)header {
    if (!title.length) return header ? 18.0 : 8.0;
    CGFloat width = tableView.bounds.size.width;
    if (width < 100.0) width = UIScreen.mainScreen.bounds.size.width;
    UIFont *font = [UIFont
        preferredFontForTextStyle:UIFontTextStyleFootnote];
    CGRect rect = [title boundingRectWithSize:
        CGSizeMake(MAX(width - 32.0, 100.0), CGFLOAT_MAX)
        options:NSStringDrawingUsesLineFragmentOrigin
        attributes:@{NSFontAttributeName: font} context:nil];
    CGFloat height = ceil(rect.size.height) + (header ? 12.0 : 16.0);
    return header ? MAX(height, 28.0) : height;
}
- (CGFloat)tableView:(UITableView *)tableView
    heightForHeaderInSection:(NSInteger)section {
    return [self st_heightForSectionTitle:
        [self tableView:tableView titleForHeaderInSection:section]
        tableView:tableView header:YES];
}
- (CGFloat)tableView:(UITableView *)tableView
    heightForFooterInSection:(NSInteger)section {
    return [self st_heightForSectionTitle:
        [self tableView:tableView titleForFooterInSection:section]
        tableView:tableView header:NO];
}
- (UIView *)tableView:(UITableView *)tableView
    viewForHeaderInSection:(NSInteger)section { return nil; }
- (UIView *)tableView:(UITableView *)tableView
    viewForFooterInSection:(NSInteger)section { return nil; }
- (void)tableView:(UITableView *)tableView
    willDisplayHeaderView:(UIView *)view
    forSection:(NSInteger)section {}
- (void)tableView:(UITableView *)tableView
    willDisplayFooterView:(UIView *)view
    forSection:(NSInteger)section {}
// 私有组头/组脚标题对齐同理：父类按 groups[section] 取
// specifier 的对齐属性，空数组越界（2027-01-01 04:49
// .ips：viewDidLoad→reloadData→titleAlignmentForHeader
// InSection→objectAtIndex 越界，补完高度后下一个露的
// 就是它）。以下把 UITableViewDelegate/DataSource 其余
// 可选代理在基类一并给安全默认，不许再落到父类按
// specifier 取行/取组的实现，免得修一个露一个、每轮
// 真机闪退才发现下一个。默认口径与不实现时系统行为
// 一致：标题左对齐、高亮/选中放行、无索引条、无长按
// 菜单；右滑删除按 canEdit 给（水印素材页真删除，
// 其余页 canEdit=NO 无滑动动作，排序页不受影响）。
- (NSTextAlignment)tableView:(UITableView *)tableView
    titleAlignmentForHeaderInSection:(NSInteger)section {
    return NSTextAlignmentLeft;
}
- (NSTextAlignment)tableView:(UITableView *)tableView
    titleAlignmentForFooterInSection:(NSInteger)section {
    return NSTextAlignmentLeft;
}
- (CGFloat)_tableView:(UITableView *)tableView
    heightForCustomInSection:(NSInteger)section
    isHeader:(BOOL)isHeader {
    return isHeader
        ? [self tableView:tableView heightForHeaderInSection:section]
        : [self tableView:tableView heightForFooterInSection:section];
}
- (UIView *)_tableView:(UITableView *)tableView
    viewForCustomInSection:(NSInteger)section
    isHeader:(BOOL)isHeader { return nil; }
- (CGFloat)tableView:(UITableView *)tableView
    estimatedHeightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self tableView:tableView heightForRowAtIndexPath:indexPath];
}
- (CGFloat)tableView:(UITableView *)tableView
    estimatedHeightForHeaderInSection:(NSInteger)section {
    return [self tableView:tableView heightForHeaderInSection:section];
}
- (CGFloat)tableView:(UITableView *)tableView
    estimatedHeightForFooterInSection:(NSInteger)section {
    return [self tableView:tableView heightForFooterInSection:section];
}
- (void)tableView:(UITableView *)tableView
    didEndDisplayingCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {}
- (void)tableView:(UITableView *)tableView
    didEndDisplayingHeaderView:(UIView *)view
    forSection:(NSInteger)section {}
- (void)tableView:(UITableView *)tableView
    didEndDisplayingFooterView:(UIView *)view
    forSection:(NSInteger)section {}
- (BOOL)tableView:(UITableView *)tableView
    shouldHighlightRowAtIndexPath:(NSIndexPath *)indexPath {
    return YES;
}
- (void)tableView:(UITableView *)tableView
    didHighlightRowAtIndexPath:(NSIndexPath *)indexPath {}
- (void)tableView:(UITableView *)tableView
    didUnhighlightRowAtIndexPath:(NSIndexPath *)indexPath {}
- (NSIndexPath *)tableView:(UITableView *)tableView
    willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath;
}
- (NSIndexPath *)tableView:(UITableView *)tableView
    willDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath;
}
- (void)tableView:(UITableView *)tableView
    didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {}
- (void)tableView:(UITableView *)tableView
    willBeginEditingRowAtIndexPath:(NSIndexPath *)indexPath {}
- (void)tableView:(UITableView *)tableView
    didEndEditingRowAtIndexPath:(NSIndexPath *)indexPath {}
- (NSString *)tableView:(UITableView *)tableView
    titleForDeleteConfirmationButtonForRowAtIndexPath:
    (NSIndexPath *)indexPath { return @"删除"; }
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    leadingSwipeActionsConfigurationForRowAtIndexPath:
    (NSIndexPath *)indexPath { return nil; }
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:
    (NSIndexPath *)indexPath {
    if (![self tableView:tableView canEditRowAtIndexPath:indexPath])
        return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"删除"
        handler:^(UIContextualAction *action, UIView *sourceView,
                  void (^completion)(BOOL)) {
            [weakSelf tableView:tableView
                commitEditingStyle:UITableViewCellEditingStyleDelete
                forRowAtIndexPath:indexPath];
            completion(YES);
        }];
    return [UISwipeActionsConfiguration
        configurationWithActions:@[delete]];
}
- (BOOL)tableView:(UITableView *)tableView
    shouldShowMenuForRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}
- (BOOL)tableView:(UITableView *)tableView
    canPerformAction:(SEL)action
    forRowAtIndexPath:(NSIndexPath *)indexPath
    withSender:(id)sender { return NO; }
- (void)tableView:(UITableView *)tableView
    performAction:(SEL)action
    forRowAtIndexPath:(NSIndexPath *)indexPath
    withSender:(id)sender {}
- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
    point:(CGPoint)point { return nil; }
- (UITargetedPreview *)tableView:(UITableView *)tableView
    previewForHighlightingContextMenuWithConfiguration:
    (UIContextMenuConfiguration *)configuration { return nil; }
- (UITargetedPreview *)tableView:(UITableView *)tableView
    previewForDismissingContextMenuWithConfiguration:
    (UIContextMenuConfiguration *)configuration { return nil; }
- (void)tableView:(UITableView *)tableView
    willDisplayContextMenuWithConfiguration:
    (UIContextMenuConfiguration *)configuration
    animator:(id<UIContextMenuInteractionAnimating>)animator {}
- (void)tableView:(UITableView *)tableView
    willEndContextMenuWithConfiguration:
    (UIContextMenuConfiguration *)configuration
    animator:(id<UIContextMenuInteractionAnimating>)animator {}
- (void)tableView:(UITableView *)tableView
    willPerformPreviewActionForMenuWithConfiguration:
    (UIContextMenuConfiguration *)configuration
    animator:(id<UIContextMenuInteractionCommitAnimating>)animator {}
// 拖放代理同理必须在基类全覆盖：长按行身时系统拖放交互
// 先问 itemsForBeginningDragSession，落到 PSListController
// 实现会按 indexPath 查空 specifiers 数组越界闪退——这与
// 上面上下文菜单是同一类坑，且长按改名页最先踩（改名
// 手势与拖放长按同阈值，延一帧弹改名框也躲不开，崩的
// 不是弹窗那条路）。返回空数组 = 拖动永不开始；drop 一律
// 不接。dragInteractionEnabled 已在 viewWillAppear 关死，
// 这里是第二道：就算被别处打开，代理也不落父类。
- (NSArray<UIDragItem *> *)tableView:(UITableView *)tableView
    itemsForBeginningDragSession:(id<UIDragSession>)session
                     atIndexPath:(NSIndexPath *)indexPath {
    return @[];
}
- (NSArray<UIDragItem *> *)tableView:(UITableView *)tableView
    itemsForAddingToDragSession:(id<UIDragSession>)session
                    atIndexPath:(NSIndexPath *)indexPath
                          point:(CGPoint)point {
    return @[];
}
- (UIDragPreviewParameters *)tableView:(UITableView *)tableView
    dragPreviewParametersForRowAtIndexPath:(NSIndexPath *)indexPath {
    return nil;
}
- (void)tableView:(UITableView *)tableView
    dragSessionWillBegin:(id<UIDragSession>)session {}
- (void)tableView:(UITableView *)tableView
    dragSessionDidEnd:(id<UIDragSession>)session {}
- (BOOL)tableView:(UITableView *)tableView
    dragSessionAllowsMoveOperation:(id<UIDragSession>)session {
    return NO;
}
- (BOOL)tableView:(UITableView *)tableView
    dragSessionIsRestrictedToDraggingApplication:
    (id<UIDragSession>)session { return YES; }
- (void)tableView:(UITableView *)tableView
    performDropWithCoordinator:
    (id<UITableViewDropCoordinator>)coordinator {}
- (BOOL)tableView:(UITableView *)tableView
    canHandleDropSession:(id<UIDropSession>)session { return NO; }
- (void)tableView:(UITableView *)tableView
    dropSessionDidEnter:(id<UIDropSession>)session {}
- (UITableViewDropProposal *)tableView:(UITableView *)tableView
    dropSessionDidUpdate:(id<UIDropSession>)session
    withDestinationIndexPath:(NSIndexPath *)destinationIndexPath {
    return [[UITableViewDropProposal alloc]
        initWithDropOperation:UIDropOperationCancel
                       intent:UITableViewDropIntentUnspecified];
}
- (void)tableView:(UITableView *)tableView
    dropSessionDidExit:(id<UIDropSession>)session {}
- (void)tableView:(UITableView *)tableView
    dropSessionDidEnd:(id<UIDropSession>)session {}
- (UIDragPreviewParameters *)tableView:(UITableView *)tableView
    dropPreviewParametersForRowAtIndexPath:(NSIndexPath *)indexPath {
    return nil;
}
- (BOOL)tableView:(UITableView *)tableView
    canFocusRowAtIndexPath:(NSIndexPath *)indexPath { return YES; }
- (void)tableView:(UITableView *)tableView
    didUpdateFocusInContext:(UITableViewFocusUpdateContext *)context
    withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator {}
- (NSIndexPath *)indexPathForPreferredFocusedViewInTableView:
    (UITableView *)tableView { return nil; }
- (BOOL)tableView:(UITableView *)tableView
    shouldSpringLoadRowAtIndexPath:(NSIndexPath *)indexPath
    withContext:(id<UISpringLoadedInteractionContext>)context {
    return YES;
}
- (BOOL)tableView:(UITableView *)tableView
    shouldBeginMultipleSelectionInteractionAtIndexPath:
    (NSIndexPath *)indexPath { return NO; }
- (void)tableView:(UITableView *)tableView
    didBeginMultipleSelectionInteractionAtIndexPath:
    (NSIndexPath *)indexPath {}
- (void)tableViewDidEndMultipleSelectionInteraction:
    (UITableView *)tableView {}
- (NSArray<NSString *> *)sectionIndexTitlesForTableView:
    (UITableView *)tableView { return nil; }
- (NSInteger)tableView:(UITableView *)tableView
    sectionForSectionIndexTitle:(NSString *)title
    atIndex:(NSInteger)index { return index; }
// 同理编辑类代理：父类按 indexPath 查 specifier，空数组
// 必越界。滑动删除页（水印素材）只重写了 canEdit/commit，
// editingStyle 落到父类一样崩，这里按 canEdit 给删除样式。
- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
    editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self tableView:tableView canEditRowAtIndexPath:indexPath]
        ? UITableViewCellEditingStyleDelete
        : UITableViewCellEditingStyleNone;
}
- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
    forRowAtIndexPath:(NSIndexPath *)indexPath {}
- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath
    toIndexPath:(NSIndexPath *)destinationIndexPath {}
- (NSIndexPath *)tableView:(UITableView *)tableView
    targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath
    toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    return proposedDestinationIndexPath;
}
- (NSInteger)tableView:(UITableView *)tableView
    indentationLevelForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 0;
}
- (BOOL)tableView:(UITableView *)tableView
    shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}
- (void)tableView:(UITableView *)tableView
    accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath {}
- (BOOL)tableView:(UITableView *)tableView
    canEditRowAtIndexPath:(NSIndexPath *)indexPath { return NO; }
- (BOOL)tableView:(UITableView *)tableView
    canMoveRowAtIndexPath:(NSIndexPath *)indexPath { return NO; }
- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
}
- (void)tableView:(UITableView *)tableView
    willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    STApplySettingsCellHighlight(cell);
    // 逐格摘：滚动/reload 后才出生的格子整表摘不到。
    // 同步一遍 + 下一 runloop 补摘，兜对方 layout 后挂的；
    // stKeep: 自有长按与文本框子树在摘除实现里保留。
    STStripSettingsViewLongPressCompetitors(cell, nil);
    __weak UITableViewCell *weakCell = cell;
    dispatch_async(dispatch_get_main_queue(), ^{
        STStripSettingsViewLongPressCompetitors(weakCell, nil);
    });
}
@end

@interface STTriggerModeController : STSettingsTableController
@end
// 状态栏左右区域子页：父页行保留开关、点行进本页选该边
// 点击/长按/左滑/右滑动作。左右分开类名，导航路径恢复
// 按类名实例化时不丢是哪一边。
@interface STStatusBarRegionController : STSettingsTableController
- (NSInteger)side; // 0 左 / 1 右，子类定
@end
@interface STStatusBarLeftController : STStatusBarRegionController
@end
@interface STStatusBarRightController : STStatusBarRegionController
@end
@interface STOCRSettingsController : STSettingsTableController
@property(nonatomic) BOOL testRunning;
@property(nonatomic, strong) UISwitch *filterSpacesSwitch;
@property(nonatomic, strong) UISwitch *autoCopySwitch;
@end
@interface STTranslateSettingsController : STSettingsTableController
@property(nonatomic) BOOL testRunning;
@end
@interface STAISettingsController : STSettingsTableController
@property(nonatomic) BOOL testRunning;
@property(nonatomic) BOOL modelsLoading;
@property(nonatomic, strong) NSArray<NSString *> *models; // 获取到的模型列表（内存）
@end
// 百度教程长图查看页：全屏滚动 + 捏合/双击缩放。翻译注册教程
// 与 OCR 获取教程共用查看器，子类只换标题/长图/无障碍文案；
// 分开类名也让导航路径恢复时能回到正确的那一张。
@interface STBaiduTutorialController : UIViewController <UIScrollViewDelegate>
- (NSString *)tutorialTitle;
- (UIImage *)tutorialImage;
- (NSString *)tutorialAccessibilityLabel;
@end
@interface STBaiduOCRTutorialController : STBaiduTutorialController
@end
@interface STURLLinksSettingsController : STSettingsTableController
@property(nonatomic, strong) UISwitch *urlSwitch;
@property(nonatomic, strong) UISwitch *urlEditSwitch;
@property(nonatomic, strong) UISwitch *urlHistorySwitch;
@property(nonatomic, strong) UISwitch *urlTranslateSwitch;
@property(nonatomic, strong) UISwitch *urlStandardSwitch;
@property(nonatomic, strong) UISwitch *urlInstantSwitch;
@property(nonatomic, strong) UISwitch *urlFreezeSwitch;
@end
@interface STCustomIconSettingsController : STSettingsTableController <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property(nonatomic, copy) NSString *pendingIconKey;
@end
// 口味调节页：原外观内容直接并入，不再有外观层。
@interface STAppearanceSettingsController : STSettingsTableController <UIColorPickerViewControllerDelegate>
@property(nonatomic) NSInteger colorTarget; // 0 = 卡片背景, 1 = 选区框, 2 = 图标颜色
@end
@interface STButtonGlowTierController : UIViewController
@end
// 状态栏隐藏子页：截图/套壳/长截图三开关（特殊功能入口进）。
@interface STHideStatusBarController : STSettingsTableController
@end
// 特殊功能页（主页口味调节下面）：状态栏隐藏入口 +
// 截图仅保留选区框开关。
@interface STSpecialFeaturesController : STSettingsTableController
@end
// 提示服务子页：9 个提示开关（2027-01-02 主人定：原口味调节
// 「提示」组整组搬出，主页第一组「底部按键」下面进）。
@interface STNoticeSettingsController : STSettingsTableController
@end
// 按键条选择基类（动作条/底部条共用开关+拖动排序，子类只提供标题/按键表/偏好读写）。
@interface STActionBarSettingsController : STSettingsTableController <PHPickerViewControllerDelegate, UIDocumentPickerDelegate, UIGestureRecognizerDelegate>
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
- (NSArray<NSNumber *> *)allActionIDs; // 可调按键 id（动作条不含顶行历史/关闭，底部条不含固定关闭）
- (NSArray<NSString *> *)actionIconNames; // 与 actionTitles 同序的 MingCute 图标名
- (BOOL)hasActionURLKey; // URL 键可点行填写链接（动作页 id10 / 底部页 id4）
- (NSInteger)urlButtonID; // 本页 URL 键 id
- (BOOL)hasPinHistoryLimitRow; // 动作按键页贴图行可点设置历史保留张数（底部页无）
- (CFStringRef)customNameKey; // 长按行身自定义按键名称（动作/底部各存一份）
@end
@interface STBottomBarSettingsController : STActionBarSettingsController
@end
// 按键功能页（主页入口）：动作按键 / 底部按键两个入口。
@interface STButtonFeaturesController : STSettingsTableController
@end
@interface STFrameChoiceController : STSettingsTableController
@end
@interface STFrameSettingsController : STSettingsTableController
@end
// 录屏套壳子页（套壳功能入口进）：导入 BGM/套壳询问BGM/
// 启用录屏套壳/录屏套壳不保留原视频/导入 BGM 不保留原视频音频。
@interface STRecordFrameSettingsController : STSettingsTableController <UIDocumentPickerDelegate>
@property(nonatomic, strong) UISwitch *recNoKeepVideoSwitch;
@property(nonatomic, strong) UISwitch *recSwitch;
@property(nonatomic, strong) UISwitch *askBGMSwitch;
@property(nonatomic, strong) UISwitch *bgmMuteSwitch;
@end

@interface STEditorToolsSettingsController : STSettingsTableController <UIGestureRecognizerDelegate>
@property(nonatomic, strong) NSMutableArray<NSNumber *> *order; // STTool 代码排列
@property(nonatomic, strong) UIView *dragSnapshot;
@property(nonatomic, strong) NSIndexPath *draggingPath;
@property(nonatomic, assign) CGFloat dragTouchOffsetY;
@end
@interface STWatermarkSettingsController : STSettingsTableController
@property(nonatomic, strong) UISwitch *shotWatermarkSwitch;
@property(nonatomic, strong) UISwitch *frameWatermarkSwitch;
@property(nonatomic, strong) UISwitch *longWatermarkSwitch;
@property(nonatomic, strong) UISwitch *recWatermarkSwitch;
@end

@interface STWatermarkLibraryController : STSettingsTableController <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@end

// 首页父页（照 GameCard）：PSListController + 代码构建
// specifiers（同 GameCard 的 pgBuildSpecifiers 兜底路，不
// 依赖 Root.plist），每行 link specifier 的 detail 指向子
// 页类，点按由 Preferences 原生 push 并给子页挂 specifier
// ——父子链是系统认的，回桌面重开设置停在离开时那页，
// 不再重置回插件首页（旧版根页是 PSViewController+自绘
// 表、子页裸 push，系统不认层级，只能靠保存路径推回，
// 还闪一下）。保存路径恢复保留作兜底：系统真把栈清了
// （杀进程/隔半小时）仍按旧口径落位。
@interface ScreenshotToolsSettingsController : PSListController
@property(nonatomic, strong) UIView *brandHeader;
@property(nonatomic, strong) NSMutableArray *stSpecifiers;
@end

@implementation ScreenshotToolsSettingsController
// 同基类：PSListController 真机无 tableView，只有 table。
- (UITableView *)tableView {
    UITableView *table = self.table;
    if (table || !self.isViewLoaded) return table;
    if ([self.view isKindOfClass:UITableView.class])
        return (UITableView *)self.view;
    for (UIView *sub in self.view.subviews)
        if ([sub isKindOfClass:UITableView.class])
            return (UITableView *)sub;
    return nil;
}
- (PSSpecifier *)st_linkNamed:(NSString *)name
                         icon:(NSString *)icon
                         tint:(UIColor *)tint
                       detail:(Class)detail {
    PSSpecifier *specifier = [PSSpecifier
        preferenceSpecifierNamed:name
                          target:self
                             set:NULL
                             get:NULL
                          detail:detail
                            cell:PSLinkCell
                            edit:Nil];
    UIImage *image = STSettingIconNamedTinted(icon, 26.0, tint);
    if (image) [specifier setProperty:image forKey:@"iconImage"];
    // 子页挂上这个 specifier 后，PSListController 按
    // bundle 属性找它自己的 plist；代码构建的 specifier
    // 没带 bundle，子页加载时找不到包直接闪退。补齐与
    // PreferenceLoader 入口 plist 同口径的 bundle 名。
    [specifier setProperty:@"ScreenshotToolsSettings" forKey:@"bundle"];
    return specifier;
}
// 不能重写 specifiers getter：PSListController 数据源读的是
// 父类自己的 _specifiers ivar，不走子类 getter。旧版只重写
// getter、从不 setSpecifiers，父类数组一直是空，首页只剩
// 品牌头一片空白（GameCard 源码注释同款坑）。这里只做
// 构建，viewDidLoad/viewWillAppear 里显式 setSpecifiers。
- (NSMutableArray *)st_buildSpecifiers {
    if (self.stSpecifiers) return self.stSpecifiers;
    // 插件开关：PSSwitchCell 原生开关，get/set 走偏好域，
    // 与旧自绘开关同一口径（写 ST_MASTER_KEY + 广播）。
    PSSpecifier *master = [PSSpecifier
        preferenceSpecifierNamed:@"插件开关"
                          target:self
                             set:@selector(setPreferenceValue:specifier:)
                             get:@selector(readPreferenceValue:)
                          detail:Nil
                            cell:PSSwitchCell
                            edit:Nil];
    UIImage *power = STSettingIconNamedTinted(@"power", 26.0,
                                              UIColor.systemBlueColor);
    if (power) [master setProperty:power forKey:@"iconImage"];
    [master setProperty:@"ScreenshotToolsSettings" forKey:@"bundle"];
    [master setProperty:@"STPluginEnabled" forKey:@"key"];
    [master setProperty:@"com.netskao.screenshottools" forKey:@"defaults"];
    // 原生开关无 default 时偏好域无值会按关显示/回写；总开关
    // 默认开，与 STMasterEnabled 无值默认 YES 同口径。
    [master setProperty:@YES forKey:@"default"];
    // 素材跳转：按钮行，点按跳 Filza 素材根目录（旧口径）。
    PSSpecifier *assets = [PSSpecifier
        preferenceSpecifierNamed:@"素材跳转"
                          target:self
                             set:NULL
                             get:NULL
                          detail:Nil
                            cell:PSButtonCell
                            edit:Nil];
    assets.buttonAction = @selector(openAssetFolder);
    UIImage *folder = STSettingIconNamedTinted(@"folder", 26.0,
                                               UIColor.systemOrangeColor);
    if (folder) [assets setProperty:folder forKey:@"iconImage"];
    [assets setProperty:@"ScreenshotToolsSettings" forKey:@"bundle"];
    // 关于组（夕熙 2027-01-01 定，照参考图）：开发者
    // Ntonia（源头像，点进越狱源）/QQ交流群（点按直接进群）/投喂。
    // 行外观在 cellForRow 自定义（圆头像+粗体名+副标题+
    // 右侧指南针），specifier 只占位计数；点按 didSelect
    // 按 section/row 处理，不走 buttonAction。
    PSSpecifier *aboutGroup =
        [PSSpecifier groupSpecifierWithName:@"关于"];
    [aboutGroup setProperty:@"ScreenshotTools © 2027 · by Ntonia"
                     forKey:@"footerText"];
    NSMutableArray *aboutRows = [NSMutableArray array];
    for (NSString *name in @[@"Ntonia", @"QQ交流群", @"投喂"]) {
        PSSpecifier *row = [PSSpecifier
            preferenceSpecifierNamed:name
                              target:self
                                 set:NULL
                                 get:NULL
                              detail:Nil
                                cell:PSButtonCell
                                edit:Nil];
        [row setProperty:@"ScreenshotToolsSettings" forKey:@"bundle"];
        [aboutRows addObject:row];
    }
    // 首页分组（夕熙 2027-01-02 定）：第一组 插件开关/触发
    // 功能/套壳功能/水印功能/编辑功能/按键功能，紧跟服务
    // 提示服务/URL服务/翻译服务/OCR服务/AI中转站服务，
    // 功能与服务合成一张卡片；再下一组 口味调节/特殊功能/
    // 图标更改/素材跳转；底部关于组。
    self.stSpecifiers = [@[
        [PSSpecifier groupSpecifierWithName:nil],
        master,
        [self st_linkNamed:@"触发功能" icon:@"magic"
                      tint:UIColor.systemGreenColor
                    detail:STTriggerModeController.class],
        [self st_linkNamed:@"套壳功能" icon:@"frame"
                      tint:UIColor.systemIndigoColor
                    detail:STFrameSettingsController.class],
        [self st_linkNamed:@"水印功能" icon:@"watermark"
                      tint:UIColor.systemPinkColor
                    detail:STWatermarkSettingsController.class],
        [self st_linkNamed:@"编辑功能" icon:@"edit"
                      tint:UIColor.systemPurpleColor
                    detail:STEditorToolsSettingsController.class],
        [self st_linkNamed:@"按键功能" icon:@"keys"
                      tint:UIColor.systemIndigoColor
                    detail:STButtonFeaturesController.class],
        // 服务紧跟功能同一张卡片，不再单独分组。
        // 提示服务排第一：图标集无 bell，用同套 Solar 粗体双调
        // info（橙底砖，与下方 URL服务同色系，沿用不改）。
        [self st_linkNamed:@"提示服务" icon:@"info"
                      tint:UIColor.systemOrangeColor
                    detail:STNoticeSettingsController.class],
        // URL服务（原「URL链接」改名，排在提示服务下面）：
        // 图标/底砖色沿用原样不改。
        [self st_linkNamed:@"URL服务" icon:@"url"
                      tint:UIColor.systemOrangeColor
                    detail:STURLLinksSettingsController.class],
        [self st_linkNamed:@"翻译服务" icon:@"translate"
                      tint:UIColor.systemGreenColor
                    detail:STTranslateSettingsController.class],
        [self st_linkNamed:@"OCR服务" icon:@"ocr"
                      tint:UIColor.systemBlueColor
                    detail:STOCRSettingsController.class],
        [self st_linkNamed:@"AI中转站服务" icon:@"stars"
                      tint:UIColor.systemPurpleColor
                    detail:STAISettingsController.class],
        [PSSpecifier groupSpecifierWithName:nil],
        [self st_linkNamed:@"口味调节" icon:@"tuning"
                      tint:UIColor.systemPinkColor
                    detail:STAppearanceSettingsController.class],
        // 特殊功能图标（夕熙选 6 号）：Solar star-fall-
        // minimalistic 粗体双调流星，青色底砖避开同卡片
        // 紫/红/黄。
        [self st_linkNamed:@"特殊功能" icon:@"starfall"
                      tint:UIColor.systemTealColor
                    detail:STSpecialFeaturesController.class],
        [self st_linkNamed:@"图标更改" icon:@"gallery"
                      tint:UIColor.systemPurpleColor
                    detail:STCustomIconSettingsController.class],
        assets,
        aboutGroup,
        aboutRows[0], aboutRows[1], aboutRows[2],
    ] mutableCopy];
    return self.stSpecifiers;
}
- (void)st_ensureSpecifiers {
    // 父类可能先把 bundle 里旧 Root.plist 的 specifier
    // 读进来（count 非 0 但不是我们的行），只判空会把
    // 旧行留住、开关/点行全对不上。只要不是我们构建的
    // 数组就换成我们的。
    if ([super specifiers] != (NSArray *)self.stSpecifiers)
        [self setSpecifiers:[self st_buildSpecifiers]];
}
// 点行自己 push，不走 PSListController 原生 didSelect：
// 原生路按 specifier 的 detail/bundle 找子页 plist，
// 代码构建的 specifier 信息不全时直接闪退（真机视频
// 点触发模式/动作按键等行回桌面）。这里按行序取
// detail 类手动实例化、挂 specifier+parent 再 push，
// 父子链与原生挂法一致。
- (void)st_openAboutURL:(NSString *)urlString title:(NSString *)title {
    NSURL *url = [NSURL URLWithString:urlString];
    __weak __typeof(self) weakSelf = self;
    [UIApplication.sharedApplication openURL:url options:@{}
        completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:title
                message:[NSString stringWithFormat:
                    @"未能打开链接。\n%@", urlString]
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"复制链接"
                style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *action) {
                UIPasteboard.generalPasteboard.string = urlString;
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleCancel handler:nil]];
            [weakSelf presentViewController:alert animated:YES
                                 completion:nil];
        });
    }];
}
- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self st_ensureSpecifiers];
    // 关于组（最后一组）：源头像行进越狱源、QQ交流群点按
    // 直接进群（qm.qq.com 分享链接，无二维码页）、投喂开支付宝链接。
    if (indexPath.section == [tableView numberOfSections] - 1) {
        if (indexPath.row == 0)
            [self st_openAboutURL:@"https://ntonia-ios.github.io/repo/"
                            title:@"Ntonia"];
        else if (indexPath.row == 1)
            [self st_openAboutURL:
                @"https://qm.qq.com/q/Nqj1K7RQe4"
                            title:@"QQ交流群"];
        else if (indexPath.row == 2)
            [self st_openAboutURL:
                @"https://qr.alipay.com/fkx14677fe6nbkohqdscyc9"
                            title:@"投喂"];
        return;
    }
    NSMutableArray<PSSpecifier *> *rows = [NSMutableArray array];
    for (PSSpecifier *specifier in self.stSpecifiers)
        if (specifier.name.length) [rows addObject:specifier];
    // flat 偏移 = 前面各组实际行数之和，直接问表格要，
    // 不写死数字：分组再增删/挪行这里自动跟上，不错位。
    NSUInteger flat = (NSUInteger)indexPath.row;
    for (NSInteger s = 0; s < indexPath.section; s++)
        flat += (NSUInteger)[tableView numberOfRowsInSection:s];
    if (flat >= rows.count) return;
    PSSpecifier *specifier = rows[flat];
    if (flat == 0) return; // 插件开关行：开关自己处理
    // 素材跳转按行名认（现第二组最后一行 row 2），不按
    // 写死行号，挪行不误伤。
    if ([specifier.name isEqualToString:@"素材跳转"]) {
        [self openAssetFolder];
        return;
    }
    Class detail = Nil;
    if ([specifier respondsToSelector:@selector(detailControllerClass)])
        detail = [specifier detailControllerClass];
    if (!detail) return;
    UIViewController *child = [[detail alloc] init];
    if ([child respondsToSelector:@selector(setSpecifier:)])
        [(id)child setSpecifier:specifier];
    if ([child respondsToSelector:@selector(setParentController:)])
        [(id)child setParentController:self];
    [self.navigationController pushViewController:child animated:YES];
}
- (void)st_didBecomeActive:(NSNotification *)notification {
    (void)notification;
    if (!self.isViewLoaded || !self.view.window) return;
    // 后台回前台不重走 viewWillAppear，PSListController 表格
    // 有时只剩页头（GameCard 同款现象），补一次恢复+重绘。
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isViewLoaded || !self.view.window) return;
        [self st_ensureSpecifiers];
        [self.tableView reloadData];
    });
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    return @(STMasterEnabled());
}
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    CFPreferencesSetAppValue(ST_MASTER_KEY,
        [value boolValue] ? kCFBooleanTrue : kCFBooleanFalse,
        ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle ==
        self.traitCollection.userInterfaceStyle) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
        self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
        [self.tableView reloadData];
    });
}
- (void)viewDidLoad {
    [super viewDidLoad];
    [self st_ensureSpecifiers];
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(st_didBecomeActive:)
            name:UIApplicationDidBecomeActiveNotification
          object:nil];
    self.title = @"ScreenshotTools";
    STMigrateLegacyAssetFoldersIfNeeded();
    if (!STSelectedFrame()) STSetSelectedFrame(ST_BUILTIN_ID, NULL);
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.tableHeaderView = [self makeBrandHeader];
    // 不在 viewDidLoad 恢复：此刻 push 转场未完，改栈可能
    // 被转场吞掉。恢复放 viewWillAppear 先试、viewDidAppear
    // 重试，见 STSettingsNavMaybeRestore。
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
    title.text = @"ScreenshotTools";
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

    STPaddedLabel *badge = [[STPaddedLabel alloc] init];
    badge.text = @"v1.0.5";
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
    CGFloat targetWidth = self.tableView.bounds.size.width;
    UIView *header = self.tableView.tableHeaderView;
    if (header && fabs(header.frame.size.width - targetWidth) > 0.5) {
        CGRect frame = header.frame; frame.size.width = targetWidth; header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
}
- (void)st_stripLongPressCompetitorsSoon {
    // 首页无自有长按；关于组是普通 cell 无 specifier，
    // 长按同子页口径摘第三方竞争者免闪退。
    STStripSettingsTableLongPressCompetitors(self.tableView, nil);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, nil);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, nil);
    });
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self st_stripLongPressCompetitorsSoon];
    // 开关状态可能被别处改过，回首页重读一遍 specifier 值。
    // 不能用 reloadSpecifiers：它会按 Root.plist 重载（本包
    // 没有），把代码构建的数组清成空白。ensure+reloadData。
    [self st_ensureSpecifiers];
    [self.tableView reloadData];
    // 首页每次成为栈顶都尝试恢复兜底（父子链正常时系统
    // 自己停在子页，这里根本不会成为栈顶）；手动返回才清。
    STSettingsNavMaybeRestore(self);
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self st_stripLongPressCompetitorsSoon];
    STSettingsNavMaybeRestore(self);
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController) {
        if (UIApplication.sharedApplication.applicationState ==
                UIApplicationStateActive &&
            !STSettingsNavBackgroundedWithSubpage)
            STSettingsNavClear();
    } else if (self.navigationController.topViewController != self) {
        STSettingsNavSaveFrom(self);
    }
}
- (void)openAssetFolder {
    STMigrateLegacyAssetFoldersIfNeeded();
    STEnsureAssetFolders();
    NSString *path = STAssetRootFolder();
    NSString *encoded = [path stringByAddingPercentEncodingWithAllowedCharacters:
        NSCharacterSet.URLPathAllowedCharacterSet];
    // 末尾斜杠标明是目录，Filza 直接进到文件夹里面而不是在上级高亮它。
    NSURL *url = [NSURL URLWithString:
        [NSString stringWithFormat:@"filza://view%@/", encoded]];
    __weak __typeof(self) weakSelf = self;
    [UIApplication.sharedApplication openURL:url options:@{}
        completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"素材跳转"
                message:[NSString stringWithFormat:
                    @"未能打开文件管理器（需安装 Filza）。\n素材目录：%@", path]
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"复制路径"
                style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                UIPasteboard.generalPasteboard.string = path;
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleCancel handler:nil]];
            [weakSelf presentViewController:alert animated:YES completion:nil];
        });
    }];
}
- (void)showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图工具" message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
// 关于组行外观：左侧 26pt 图与设置图标同大同圆角
// （圆角半径=边长*0.28，与 STSettingIconNamedTinted 底砖
// 一致）：越狱源头像/QQ 群头像/投喂 GIF 动画，粗体名+
// 灰色副标题，右侧指南针圆标。图片只解码/绘制一次静态缓存。
- (NSArray<UIImage *> *)st_aboutRowImages {
    static NSArray<UIImage *> *images;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat size = 26.0;
        CGFloat radius = size * 0.28;
        UIGraphicsImageRendererFormat *fmt =
            [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = UIScreen.mainScreen.scale;
        fmt.opaque = NO;
        // 单帧：中心裁正方形、设置图标同圆角裁剪。
        UIImage *(^roundedFrame)(UIImage *) =
            ^UIImage *(UIImage *raw) {
            if (!raw) return nil;
            UIGraphicsImageRenderer *renderer =
                [[UIGraphicsImageRenderer alloc]
                    initWithSize:CGSizeMake(size, size) format:fmt];
            return [renderer imageWithActions:
                ^(UIGraphicsImageRendererContext *ctx) {
                CGRect rect = CGRectMake(0, 0, size, size);
                [[UIBezierPath bezierPathWithRoundedRect:rect
                    cornerRadius:radius] addClip];
                CGFloat side = MIN(raw.size.width, raw.size.height);
                CGFloat scale = size / MAX(side, 1.0);
                CGSize drawn = CGSizeMake(raw.size.width * scale,
                                          raw.size.height * scale);
                [raw drawInRect:CGRectMake(
                    (size - drawn.width) / 2.0,
                    (size - drawn.height) / 2.0,
                    drawn.width, drawn.height)];
            }];
        };
        UIImage *(^roundedAvatar)(const char *) =
            ^UIImage *(const char *base64) {
            NSData *data = [[NSData alloc]
                initWithBase64EncodedString:
                    [NSString stringWithUTF8String:base64]
                                      options:0];
            UIImage *raw = data.length
                ? [UIImage imageWithData:data] : nil;
            return roundedFrame(raw);
        };
        // 投喂 GIF：ImageIO 逐帧解码、逐帧同圆角，组动画图
        // 循环播放（总时长按各帧 DelayTime 累加）。
        UIImage *(^animatedGIF)(const char *) =
            ^UIImage *(const char *base64) {
            NSData *data = [[NSData alloc]
                initWithBase64EncodedString:
                    [NSString stringWithUTF8String:base64]
                                      options:0];
            if (!data.length) return nil;
            CGImageSourceRef src = CGImageSourceCreateWithData(
                (__bridge CFDataRef)data, NULL);
            if (!src) return nil;
            size_t count = CGImageSourceGetCount(src);
            NSMutableArray<UIImage *> *frames =
                [NSMutableArray arrayWithCapacity:count];
            NSTimeInterval duration = 0;
            for (size_t i = 0; i < count; i++) {
                CGImageRef cg = CGImageSourceCreateImageAtIndex(
                    src, i, NULL);
                if (!cg) continue;
                UIImage *frame = roundedFrame(
                    [UIImage imageWithCGImage:cg]);
                CGImageRelease(cg);
                if (frame) [frames addObject:frame];
                NSDictionary *props = CFBridgingRelease(
                    CGImageSourceCopyPropertiesAtIndex(src, i, NULL));
                NSDictionary *gif = props[
                    (__bridge NSString *)kCGImagePropertyGIFDictionary];
                NSNumber *delay = gif[(__bridge NSString *)
                    kCGImagePropertyGIFUnclampedDelayTime]
                    ?: gif[(__bridge NSString *)
                    kCGImagePropertyGIFDelayTime];
                duration += delay.doubleValue > 0.01
                    ? delay.doubleValue : 0.1;
            }
            CFRelease(src);
            if (!frames.count) return nil;
            if (frames.count == 1) return frames.firstObject;
            return [UIImage animatedImageWithImages:frames
                duration:duration > 0 ? duration : frames.count * 0.1];
        };
        UIImage *avatar =
            roundedAvatar(STDeveloperAvatarImageBase64);
        UIImage *qqAvatar =
            roundedAvatar(STQQGroupAvatarImageBase64);
        UIImage *feed = animatedGIF(STFeedGIFImageBase64);
        // QQ 群头像解码失败才退品牌蓝圆角字标兜底；
        // 投喂 GIF 解码失败退透明占位保文字对齐。
        UIImage *(^badge)(NSString *, UIColor *, CGFloat) =
            ^UIImage *(NSString *text, UIColor *bg, CGFloat fontSize) {
            UIGraphicsImageRenderer *renderer =
                [[UIGraphicsImageRenderer alloc]
                    initWithSize:CGSizeMake(size, size) format:fmt];
            return [renderer imageWithActions:
                ^(UIGraphicsImageRendererContext *ctx) {
                CGRect rect = CGRectMake(0, 0, size, size);
                [bg setFill];
                [[UIBezierPath bezierPathWithRoundedRect:rect
                    cornerRadius:radius] fill];
                NSDictionary *attrs = @{
                    NSFontAttributeName: [UIFont
                        systemFontOfSize:fontSize
                                  weight:UIFontWeightBold],
                    NSForegroundColorAttributeName: UIColor.whiteColor,
                };
                CGSize textSize = [text sizeWithAttributes:attrs];
                [text drawAtPoint:CGPointMake(
                    (size - textSize.width) / 2.0,
                    (size - textSize.height) / 2.0)
                   withAttributes:attrs];
            }];
        };
        UIImage *qq = badge(@"QQ",
            [UIColor colorWithRed:0.07 green:0.62 blue:0.95 alpha:1.0],
            10.0);
        UIGraphicsImageRenderer *blankRenderer =
            [[UIGraphicsImageRenderer alloc]
                initWithSize:CGSizeMake(size, size) format:fmt];
        UIImage *blank = [blankRenderer imageWithActions:
            ^(UIGraphicsImageRendererContext *ctx) { (void)ctx; }];
        images = @[avatar ?: qq, qqAvatar ?: qq, feed ?: blank];
    });
    return images;
}
- (UIImage *)st_aboutCompassImage {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat size = 26.0;
        UIGraphicsImageRendererFormat *fmt =
            [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = UIScreen.mainScreen.scale;
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc]
                initWithSize:CGSizeMake(size, size) format:fmt];
        image = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *ctx) {
            UIColor *color = UIColor.systemBlueColor;
            CGRect circle = CGRectInset(
                CGRectMake(0, 0, size, size), 1.5, 1.5);
            UIBezierPath *ring =
                [UIBezierPath bezierPathWithOvalInRect:circle];
            ring.lineWidth = 1.4;
            [color setStroke];
            [ring stroke];
            // 指南针针：东北-西南菱形，东北半实心。
            CGPoint center = CGPointMake(size / 2.0, size / 2.0);
            CGFloat r = size * 0.30;
            CGFloat d = r * 0.7071;
            CGFloat w = size * 0.085;
            UIBezierPath *needle = [UIBezierPath bezierPath];
            [needle moveToPoint:CGPointMake(center.x + d,
                                            center.y - d)];
            [needle addLineToPoint:CGPointMake(center.x + w,
                                               center.y + w)];
            [needle addLineToPoint:CGPointMake(center.x - d,
                                               center.y + d)];
            [needle addLineToPoint:CGPointMake(center.x - w,
                                               center.y - w)];
            [needle closePath];
            [color setFill];
            [needle fill];
        }];
        image = [image imageWithRenderingMode:
            UIImageRenderingModeAlwaysOriginal];
    });
    return image;
}
- (CGFloat)tableView:(UITableView *)tableView
    heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == [tableView numberOfSections] - 1)
        return 48.0; // 关于组
    // PSListController 未必实现行高代理，落空调用会闪退；
    // 没实现就用表格默认行高（与不重写时系统口径一致）。
    if ([PSListController instancesRespondToSelector:
            @selector(tableView:heightForRowAtIndexPath:)])
        return [super tableView:tableView
            heightForRowAtIndexPath:indexPath];
    return tableView.rowHeight > 0 ? tableView.rowHeight : 44.0;
}
- (UITableViewCell *)tableView:(UITableView *)tableView
    cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger aboutSection = [tableView numberOfSections] - 1;
    if (indexPath.section != aboutSection) {
        UITableViewCell *cell = [super tableView:tableView
            cellForRowAtIndexPath:indexPath];
        // 素材跳转是 PSButtonCell，系统不给右侧箭头；补上与
        // 上方链接行一致的 disclosure 箭头（点按仍走
        // didSelect 的 openAssetFolder，不进子页）。素材跳转
        // 是关于组上一组最后一行，按组数认不写死组号。
        if (indexPath.section == aboutSection - 1 &&
            indexPath.row ==
                [tableView numberOfRowsInSection:
                    aboutSection - 1] - 1) {
            cell.accessoryView = nil;
            cell.accessoryType =
                UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    static NSArray<NSArray<NSString *> *> *titles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        titles = @[
            @[@"Ntonia", @"ntonia-ios.github.io/repo"],
            @[@"QQ交流群", @"237586131"],
            @[@"投喂", @"点击投喂"],
        ];
    });
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content =
        [UIListContentConfiguration subtitleCellConfiguration];
    NSArray<NSString *> *row = titles[MIN(indexPath.row, 2)];
    content.text = row[0];
    content.textProperties.font = [UIFont
        systemFontOfSize:15.0 weight:UIFontWeightBold];
    content.textProperties.color = UIColor.labelColor;
    content.secondaryText = row[1];
    content.secondaryTextProperties.font =
        [UIFont systemFontOfSize:12.0];
    content.secondaryTextProperties.color =
        UIColor.secondaryLabelColor;
    content.image = [self st_aboutRowImages][MIN(indexPath.row, 2)];
    content.imageProperties.maximumSize = CGSizeMake(26, 26);
    content.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
    content.imageProperties.cornerRadius = 26.0 * 0.28;
    cell.contentConfiguration = content;
    UIImageView *compass = [[UIImageView alloc]
        initWithImage:[self st_aboutCompassImage]];
    compass.frame = CGRectMake(0, 0, 26, 26);
    compass.contentMode = UIViewContentModeScaleAspectFit;
    cell.accessoryView = compass;
    return cell;
}
- (void)tableView:(UITableView *)tableView
    willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    // 首页整行高亮（含插件开关行），与子页同口径。
    STApplySettingsCellHighlight(cell);
    STStripSettingsViewLongPressCompetitors(cell, nil);
    __weak UITableViewCell *weakCell = cell;
    dispatch_async(dispatch_get_main_queue(), ^{
        STStripSettingsViewLongPressCompetitors(weakCell, nil);
    });
}
@end

// 长截图素材列表（manifest 平铺素材），素材文件不与自有
// 套壳素材混排/堆放，共享素材只读——不在这里删除/重命名/
// 重新定位。两种进法：套壳选择页平级入口 browseOnly=YES
// 只能查看/长按预览、短按不选用；全屏/区域套壳列表里的
// 长截图素材文件夹点进可选，选定只写进来的那套（发布
// 口径与自有素材一致）。
@interface STScrollshotFrameLibraryController ()
@property(nonatomic, strong) NSArray<NSDictionary *> *items;
@property(nonatomic, copy) NSString *selection;
@property(nonatomic, strong) UILongPressGestureRecognizer *previewLongPress;
@property(nonatomic) BOOL previewSuppressSelection; // 长按预览松手不误触发短按选用
@property(nonatomic) NSInteger previewGeneration;
@end
@implementation STScrollshotFrameLibraryController
- (NSString *)st_currentSelection {
    if (self.browseOnly) return nil; // 只看不选，不标当前使用
    return self.regionMode
        ? (STSelectedRegionFrame() ?: STSelectedFrame())
        : STSelectedFrame();
}
// 长截图素材按名称长短排（短→长、同长按名称），与套壳
// 素材文件夹列表同口径；STScrollshotFrameItems 原序不动
// （编辑器等别处共用），只在本页展示时排序。
- (NSArray<NSDictionary *> *)st_sortedScrollshotItems {
    return [STScrollshotFrameItems() sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return STCompareMaterialNameByLength(a[@"name"],
                                                 b[@"name"]);
        }];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    if (!self.modeConfigured) {
        // 导航恢复裸 init：读上次出现时落盘的模式；无落盘
        // 按只看处理，套壳选择入口恢复后绝不误变可选择，
        // 区域文件夹恢复后也不误写全屏那套。
        CFPreferencesAppSynchronize(ST_DOMAIN);
        id saved = CFBridgingRelease(CFPreferencesCopyAppValue(
            CFSTR("STScrollshotLibraryMode"), ST_DOMAIN));
        NSString *mode = [saved isKindOfClass:NSString.class]
            ? saved : nil;
        self.browseOnly = ![mode isEqualToString:@"fullscreen"] &&
                          ![mode isEqualToString:@"region"];
        self.regionMode = [mode isEqualToString:@"region"];
        self.modeConfigured = YES;
    }
    self.title = @"长截图素材";
    self.tableView.rowHeight = 70;
    STMigrateLegacyAssetFoldersIfNeeded();
    STEnsureAssetFolders();
    self.selection = [self st_currentSelection];
    self.items = [self st_sortedScrollshotItems];
    // 切去 Filza 删/解压素材再切回设置：本页还停在导航栈顶，
    // 系统不会再走 viewWillAppear，items 还是切走前的旧列表。
    // 回前台必须重扫统一目录。
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshScrollshotLibraryFromDisk)
        name:UIApplicationWillEnterForegroundNotification object:nil];
    [self st_installPreviewLongPress];
}
// 长按素材行放大预览（0.45 秒，与套壳素材页/编辑器素材
// 列表同一口径，共用 FrameLibrary.m 预览层）；
// cancelsTouchesInView 吞掉松手点选，短按选用不变。
- (void)st_installPreviewLongPress {
    if (!self.previewLongPress) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(framePreviewLongPress:)];
        longPress.minimumPressDuration = 0.45;
        longPress.cancelsTouchesInView = YES;
        longPress.name = @"stKeep:preview";
        self.previewLongPress = longPress;
    }
    UITableView *table = self.tableView;
    if (table && self.previewLongPress.view != table)
        [table addGestureRecognizer:self.previewLongPress];
}
// 延迟重摘（同套壳素材页）：第三方（2027-01-02 QuickPrefs
// .ips）/父类可能在本页出现之后才把长按挂到 table 或格子
// 上，同步摘一遍赌不住顺序；下一 runloop + 0.4 秒各补摘
// 一遍整表子树，落在长按阈值 0.45 秒能触发之前，本页
// 预览手势保留。弱引用 self，已 pop/dealloc 就不摘。
- (void)st_stripLongPressCompetitorsSoon {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!weakSelf) return;
        [weakSelf st_installPreviewLongPress];
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, weakSelf.previewLongPress);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf) return;
        [weakSelf st_installPreviewLongPress];
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, weakSelf.previewLongPress);
    });
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self
        name:UIApplicationWillEnterForegroundNotification object:nil];
}
- (void)refreshScrollshotLibraryFromDisk {
    if (!self.isViewLoaded) return;
    self.selection = [self st_currentSelection];
    self.items = [self st_sortedScrollshotItems];
    [self.tableView reloadData];
    // reload 后全是新格子（reuseIdentifier=nil）：逐格靠
    // willDisplayCell 摘，回前台无 viewWillAppear 时再靠
    // 延迟整表补摘兜住后挂的。
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 落盘本页模式给导航恢复兜底（见 viewDidLoad）。
    CFPreferencesSetAppValue(CFSTR("STScrollshotLibraryMode"),
        (__bridge CFPropertyListRef)(self.browseOnly ? @"browse"
            : (self.regionMode ? @"region" : @"fullscreen")),
        ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 系统长按竞争者摘死且每次出现重摘（同套壳素材页/
    // 改名页口径）：系统长按落 PSListController 按
    // indexPath 查空 specifiers 越界闪退，只留本页长按
    // 放大预览手势。
    [self st_installPreviewLongPress];
    STStripSettingsTableLongPressCompetitors(self.tableView,
                                             self.previewLongPress);
    // 每次回来重扫：素材包刚解压进统一目录不用杀设置。
    [self refreshScrollshotLibraryFromDisk];
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self st_installPreviewLongPress];
    STStripSettingsTableLongPressCompetitors(self.tableView,
                                             self.previewLongPress);
    [self st_stripLongPressCompetitorsSoon];
}
// 旋转/尺寸变化会让格子重新 layout，第三方若在 layout 里
// 补挂长按，出现时的摘除就失效；转场后延迟补摘一遍。
- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:
           (id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size
          withTransitionCoordinator:coordinator];
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // 预览层挂 window，本页消失前摘掉，不留孤儿层挡列表。
    STHideSettingsFrameMaterialPreview(NO);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
    numberOfRowsInSection:(NSInteger)section {
    return self.items.count ? (NSInteger)self.items.count : 1;
}
- (UITableViewCell *)tableView:(UITableView *)table
    cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    if (!self.items.count) {
        c.text = @"未找到长截图素材";
        c.secondaryText = [NSString stringWithFormat:@"把素材包解压到 %@", STScrollshotMockupFolder()];
        c.image = STSettingIconNamedTinted(@"gallery", 26.0,
                                           UIColor.systemTealColor);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.contentConfiguration = c;
        STStripSettingsViewLongPressCompetitors(
            cell, self.previewLongPress);
        return cell;
    }
    NSDictionary *item = self.items[path.row];
    BOOL on = [self.selection isEqual:item[@"id"]];
    c.text = item[@"name"];
    c.secondaryText = self.browseOnly ? @"长按放大预览"
        : (on ? @"当前正在使用 · 长按放大预览"
              : @"点击选用 · 长按放大预览");
    UIImage *thumb = STScrollshotFrameThumbnail(item);
    if (thumb) {
        c.image = thumb;
        c.imageProperties.maximumSize = CGSizeMake(48, 48);
        c.imageProperties.reservedLayoutSize = CGSizeMake(48, 48);
        // 素材原样展示：机壳本身窄长，圆角会把上下角/侧键
        // 裁成圆角矩形，不许加圆角。
        c.imageProperties.cornerRadius = 0;
    } else {
        c.image = STSettingIconNamed(on ? @"check" : @"circle", 26.0);
        c.imageProperties.tintColor = on ? UIColor.systemBlueColor
                                         : UIColor.tertiaryLabelColor;
    }
    c.textProperties.color = on ? UIColor.systemBlueColor
                                : UIColor.labelColor;
    if (on) cell.accessibilityTraits |= UIAccessibilityTraitSelected;
    cell.contentConfiguration = c;
    // 出生即摘一遍长按竞争者（对方若在 cell init 时就挂
    // 了）；willDisplayCell 还会再摘 + 异步补摘。
    STStripSettingsViewLongPressCompetitors(cell,
                                            self.previewLongPress);
    return cell;
}
- (void)tableView:(UITableView *)table
    willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)path {
    // 基类整行高亮照常（本页此前靠继承基类实现）。
    [super tableView:table willDisplayCell:cell
        forRowAtIndexPath:path];
    // 逐格摘长按竞争者（2027-01-02 QuickPrefs .ips，同套壳
    // 素材页）：格子 reuseIdentifier=nil、滚动/reload 后才
    // 出生，出现时整表摘不到；挂在 cell/contentView 子树
    // 上的第三方长按只能在这里摘。同步一遍 + 下一 runloop
    // 补摘，兜住对方在 layout/didMoveToWindow 才挂的；只
    // 摘长按类，短按选用/滚动不受影响（本页无右滑删除）。
    STStripSettingsViewLongPressCompetitors(cell,
                                            self.previewLongPress);
    __weak UITableViewCell *weakCell = cell;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakCell)
            STStripSettingsViewLongPressCompetitors(
                weakCell, weakSelf.previewLongPress);
    });
}
// 长按素材放大预览：只看壳样子，不选用、不改当前套壳；
// 松手关闭回列表原位置（不重载、不滚动）。原图按
// pngPath 后台读，不拿 thumbs 小图硬拉；共享素材只读，
// 预览不写统一目录。
- (void)framePreviewLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        if (!self.items.count) return;
        NSIndexPath *path = [self.tableView
            indexPathForRowAtPoint:
                [gesture locationInView:self.tableView]];
        if (!path || path.row < 0 ||
            path.row >= (NSInteger)self.items.count) return;
        NSDictionary *item = self.items[(NSUInteger)path.row];
        ++self.previewGeneration;
        self.previewSuppressSelection = YES;
        UITableViewCell *cell =
            [self.tableView cellForRowAtIndexPath:path];
        [cell setHighlighted:NO animated:NO];
        [self.tableView deselectRowAtIndexPath:path animated:NO];
        UIView *host = self.view.window
            ?: self.navigationController.view ?: self.view;
        NSString *pngPath = item[@"pngPath"];
        STShowSettingsFrameMaterialPreview(
            host, STSettingsFramePreviewSourceRect(cell, host),
            STScrollshotFrameThumbnail(item), item[@"name"],
            ^UIImage *{
                if (!pngPath.length) return nil;
                NSData *png = STReadFile(
                    [NSURL fileURLWithPath:pngPath],
                    24 * 1024 * 1024);
                return png.length
                    ? (STReadPNG(png, 0)
                           ?: [UIImage imageWithData:png])
                    : nil;
            });
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        STHideSettingsFrameMaterialPreview(YES);
        // 松手点选若迟到一拍仍吞掉；0.35 秒后清标记不误吞
        // 下一次真短按，期间又长按新素材则代次已变不清。
        NSInteger generation = self.previewGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (weakSelf &&
                weakSelf.previewGeneration == generation)
                weakSelf.previewSuppressSelection = NO;
        });
    }
}
- (void)tableView:(UITableView *)table
    didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    // 长按预览的松手点选吞掉：只关预览，不选用素材。
    if (self.previewSuppressSelection) {
        self.previewSuppressSelection = NO;
        return;
    }
    // 套壳选择入口只看不选：短按什么都不写，长按预览照常。
    if (self.browseOnly) return;
    if (!self.items.count) return;
    NSString *uid = self.items[path.row][@"id"];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [spinner startAnimating];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithCustomView:spinner];
    self.tableView.userInteractionEnabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSError *error = nil;
            BOOL ok = self.regionMode
                ? STSetSelectedRegionFrame(uid, &error)
                : STSetSelectedFrame(uid, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.navigationItem.rightBarButtonItem = nil;
                self.tableView.userInteractionEnabled = YES;
                self.selection = [self st_currentSelection];
                if (ok && [self.selection isEqual:uid]) STPost(ST_CHANGED);
                else {
                    UIAlertController *alert = [UIAlertController
                        alertControllerWithTitle:@"截图工具"
                        message:error.localizedDescription
                            ?: @"无法确认当前套壳，请重新选择。"
                        preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                        style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:alert animated:YES
                                     completion:nil];
                }
                [self.tableView reloadData];
            });
        }
    });
}
@end


// 套壳选择：三个入口——全屏套壳 / 区域套壳 / 长截图素材。
// 全屏与区域各进素材列表（导入 + 长截图素材文件夹 + 内置/
// 自有素材，选定分开存，长截图素材在文件夹里选）；平级的
// 长截图素材入口只能查看/长按预览，不能选择。
static NSString *STFrameChoiceNameForID(NSString *uid) {
    if (!uid.length) return nil;
    if ([uid isEqualToString:ST_BUILTIN_ID]) return @"内置极窄边框";
    for (NSDictionary *item in STScrollshotFrameItems())
        if ([item[@"id"] isEqual:uid]) return item[@"name"];
    NSURL *root = STFrameFolder(nil);
    for (NSURL *url in [NSFileManager.defaultManager
             contentsOfDirectoryAtURL:root
             includingPropertiesForKeys:@[NSURLIsDirectoryKey]
             options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        NSNumber *isDir = nil;
        if (![url getResourceValue:&isDir forKey:NSURLIsDirectoryKey
                             error:nil] || !isDir.boolValue) continue;
        if ([STFrameIdentifierForFolderName(url.lastPathComponent)
                isEqual:uid])
            return url.lastPathComponent;
    }
    return nil;
}
@implementation STButtonFeaturesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键功能";
    self.tableView.rowHeight = 54;
}
// 父页只放两个入口；一键恢复图标/名称在动作按键页、
// 底部按键页内（2027-01-03 主人纠正，不跟入口同页）。
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section { return 2; }
- (NSString *)tableView:(UITableView *)table
 titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table
 titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table
         cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = path.row == 0 ? @"动作按键" : @"底部按键";
    content.image = STSettingIconNamedTinted(@"keys", 26.0,
        path.row == 0 ? UIColor.systemIndigoColor
                      : UIColor.systemTealColor);
    content.imageProperties.maximumSize = CGSizeMake(26, 26);
    content.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
    cell.contentConfiguration = content;
    cell.accessoryView = STDisclosureAccessoryView();
    return cell;
}
- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    UIViewController *next = path.row == 0
        ? [[STActionBarSettingsController alloc] init]
        : [[STBottomBarSettingsController alloc] init];
    STPushSettingsChild(self, next,
                        path.row == 0 ? @"动作按键" : @"底部按键");
}
@end

@implementation STFrameChoiceController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"套壳选择";
    self.tableView.rowHeight = 70;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData]; // 子页选定回来副标题刷新
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
    numberOfRowsInSection:(NSInteger)section { return 3; }
- (UITableViewCell *)tableView:(UITableView *)table
    cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        content.text = @"全屏套壳";
        NSString *name = STFrameChoiceNameForID(STSelectedFrame());
        content.secondaryText = [NSString stringWithFormat:
            @"%@ · 全屏点套壳用它", name ?: @"已选择"];
        content.image = STSettingIconNamedTinted(@"gallery", 26.0,
                                                UIColor.systemIndigoColor);
    } else if (path.row == 1) {
        content.text = @"区域套壳";
        NSString *regionID = STSelectedRegionFrame();
        content.secondaryText = regionID.length
            ? [NSString stringWithFormat:@"%@ · 选区框点套壳用它",
                  STFrameChoiceNameForID(regionID) ?: @"已单独选择"]
            : @"跟随全屏套壳 · 选区框点套壳用它";
        content.image = STSettingIconNamedTinted(@"crop", 26.0,
                                                UIColor.systemOrangeColor);
    } else {
        content.text = @"长截图素材";
        content.secondaryText = @"滚动长截图的素材，只能查看，长按放大预览";
        content.image = STSettingIconNamedTinted(@"gallery", 26.0,
                                                UIColor.systemTealColor);
    }
    cell.accessoryView = STDisclosureAccessoryView();
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table
    didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row == 2) {
        STScrollshotFrameLibraryController *page =
            [[STScrollshotFrameLibraryController alloc] init];
        page.regionMode = NO;
        page.browseOnly = YES;
        page.modeConfigured = YES;
        STPushSettingsChild(self, page, @"长截图素材");
        return;
    }
    STFrameLibraryController *library =
        [[STFrameLibraryController alloc] init];
    library.regionMode = path.row == 1;
    library.regionModeConfigured = YES;
    STPushSettingsChild(self, library,
                        path.row == 1 ? @"区域套壳" : @"全屏套壳");
}
@end

@implementation STFrameSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"套壳功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSArray<NSString *> *)rowModesForSection:(NSInteger)section {
    // 顺序（夕熙定）：截图结果/套壳结果/套壳选择/录屏套壳。
    // 导入 BGM/套壳询问BGM/启用录屏套壳/录屏套壳不保留
    // 原视频/导入 BGM 不保留原视频音频归纳进「录屏套壳」子页。
    return @[@"screenshotResult", @"result", @"frame", @"recordFrame"];
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self rowModesForSection:section].count;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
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
    } else if ([mode isEqualToString:@"screenshotResult"]) {
        content.text = @"截图结果";
        content.image = STSettingIconNamedTinted(@"camera", 26.0, UIColor.systemBlueColor);
        cell.accessoryView = STDisclosureAccessoryView();
    } else {
        content.text = @"录屏套壳";
        content.image = STSettingIconNamedTinted(@"record", 26.0, UIColor.systemRedColor);
        cell.accessoryView = STDisclosureAccessoryView();
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    NSString *mode = [self rowModesForSection:path.section][path.row];
    if ([mode isEqualToString:@"frame"]) {
        STFrameChoiceController *choice = [[STFrameChoiceController alloc] init];
        STPushSettingsChild(self, choice, @"套壳选择");
    } else if ([mode isEqualToString:@"recordFrame"]) {
        STRecordFrameSettingsController *record =
            [[STRecordFrameSettingsController alloc] init];
        STPushSettingsChild(self, record, @"录屏套壳");
    } else if ([mode isEqualToString:@"result"] ||
               [mode isEqualToString:@"screenshotResult"]) {
        // 套壳结果/截图结果同四档去向（相册/粘贴板/相册与
        // 粘贴板/每次询问），独立偏好键，改一边不影响另一边。
        BOOL screenshot = [mode isEqualToString:@"screenshotResult"];
        CFStringRef resultKey = screenshot ? ST_SCREENSHOT_RESULT_KEY
                                           : ST_FRAME_RESULT_KEY;
        NSInteger current = screenshot
            ? STScreenshotResultDestinationValue()
            : STFrameResultDestinationValue();
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:screenshot ? @"截图结果" : @"套壳结果"
            message:screenshot ? @"截图成品去向" : @"套壳成品去向"
            preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        // 展示顺序：相册/粘贴板/相册与粘贴板/每次询问
        // （值序 0/1/3/2，每次询问值 2 不变兼容已选用户）。
        for (NSNumber *destNumber in @[@0, @1, @3, @2]) {
            NSInteger dest = destNumber.integerValue;
            NSString *title = screenshot
                ? STScreenshotResultDestinationTitle(dest)
                : STFrameResultDestinationTitle(dest);
            if (dest == current)
                title = [title stringByAppendingString:@" ✓"];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                style:UIAlertActionStyleDefault
              handler:^(UIAlertAction *a) {
                CFPreferencesSetAppValue(resultKey,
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
    }
}
@end

@implementation STRecordFrameSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"录屏套壳";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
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
    self.recNoKeepVideoSwitch.on = STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO);
    self.recSwitch.on = STRawEnabled(ST_REC_KEY);
    self.askBGMSwitch.on = STRawEnabled(ST_REC_ASK_KEY);
    self.bgmMuteSwitch.on = STFlag(ST_REC_BGM_MUTE_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = ST_REC_BGM_MUTE_KEY;
    if (sender == self.recNoKeepVideoSwitch) key = ST_REC_NO_KEEP_VIDEO_KEY;
    else if (sender == self.askBGMSwitch) key = ST_REC_ASK_KEY;
    else if (sender == self.recSwitch) key = ST_REC_KEY;
    CFPreferencesSetAppValue(key, sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 5; }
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
    if (path.row == 0) {
        content.text = @"导入 BGM";
        content.image = STSettingIconNamedTinted(@"musicLibrary", 26.0, UIColor.systemGreenColor);
        cell.accessoryView = STDisclosureAccessoryView();
    } else if (path.row == 1) {
        content.text = @"套壳询问BGM";
        content.image = STSettingIconNamedTinted(@"musicLibrary", 26.0, UIColor.systemGreenColor);
        cell.accessoryView = self.askBGMSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (path.row == 2) {
        content.text = @"启用录屏套壳";
        content.image = STSettingIconNamedTinted(@"record", 26.0, UIColor.systemRedColor);
        cell.accessoryView = self.recSwitch;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (path.row == 3) {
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
    if (path.row != 0) return;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:NO];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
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
        // 长截图水印（row 2）素材跟动作键长截图一致，只换底砖色；
        // 其余三行仍走双调设置图标。
        content.image = row == 2 ? STLongWatermarkIcon()
            : STSettingIconNamedTinted(icons[row], 26.0, colors[row]);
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
        STWatermarkLibraryController *library = [[STWatermarkLibraryController alloc] init];
        STPushSettingsChild(self, library, @"选择水印素材");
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

@interface STWatermarkLibraryController ()
@property(nonatomic,strong) UICollectionView *grid;
@property(nonatomic,strong) NSArray<NSString *> *files;
@property(nonatomic,strong) UILongPressGestureRecognizer *previewLongPress;
@property(nonatomic) BOOL previewSuppressSelection; // 长按预览松手不误触发短按选用
@property(nonatomic) NSInteger previewGeneration;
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
    [self st_installPreviewLongPress];
}
// 长按水印素材行放大预览（0.45 秒，与套壳素材/长截图素材
// 页同一口径，共用 FrameLibrary.m 预览层）：单开展示、
// 整图居中留边、素材名在下方，松手关闭回列表原位置；
// 只看不选，短按选用、ⓘ 菜单、右滑删除不变。本页此前
// 没装预览手势、也没摘长按竞争者，长按落到系统/第三方
// （QuickPrefs）长按上，按 PSListController 空 specifiers
// 查行越界闪退回桌面（同套壳素材页 2027-01-02 .ips）。
- (void)st_installPreviewLongPress {
    if (!self.previewLongPress) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(watermarkPreviewLongPress:)];
        longPress.minimumPressDuration = 0.45;
        longPress.cancelsTouchesInView = YES;
        longPress.name = @"stKeep:preview";
        self.previewLongPress = longPress;
    }
    UITableView *table = self.tableView;
    if (table && self.previewLongPress.view != table)
        [table addGestureRecognizer:self.previewLongPress];
}
// 延迟重摘（同套壳素材页）：第三方/父类可能在本页出现
// 之后才把长按挂到 table 或格子上；下一 runloop + 0.4
// 秒各补摘一遍整表子树，落在长按阈值触发之前。
- (void)st_stripLongPressCompetitorsSoon {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!weakSelf) return;
        [weakSelf st_installPreviewLongPress];
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, weakSelf.previewLongPress);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf) return;
        [weakSelf st_installPreviewLongPress];
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, weakSelf.previewLongPress);
    });
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self st_installPreviewLongPress];
    STStripSettingsTableLongPressCompetitors(self.tableView,
                                             self.previewLongPress);
    STMigrateLegacyWatermarkIfNeeded();
    STMigrateLegacyAssetFoldersIfNeeded();
    STWatermarkSyncAllMarkers();
    [self reloadFiles];
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self st_installPreviewLongPress];
    STStripSettingsTableLongPressCompetitors(self.tableView,
                                             self.previewLongPress);
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:
           (id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size
          withTransitionCoordinator:coordinator];
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // 预览层挂 window，本页消失前摘掉，不留孤儿层挡列表。
    STHideSettingsFrameMaterialPreview(NO);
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
        STStripSettingsViewLongPressCompetitors(cell,
                                                self.previewLongPress);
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
    // 素材原样展示，不加圆角裁切（同套壳/长截图素材页）。
    content.imageProperties.cornerRadius = 0;
    content.secondaryText = on ? @"当前正在使用 · 长按放大预览"
                               : @"点击选用 · 长按放大预览";
    if (on) content.textProperties.color = UIColor.systemBlueColor;
    cell.contentConfiguration = content;
    cell.accessoryView = STDetailAccessoryButton(self, @selector(watermarkDetailButtonTapped:));
    // 出生即摘长按竞争者（reuse 格子滚动/reload 后才出生，
    // willDisplayCell 还会再摘）；只摘长按类，短按选用、
    // 右滑删除、ⓘ 不受影响。
    STStripSettingsViewLongPressCompetitors(cell,
                                            self.previewLongPress);
    return cell;
}
- (void)tableView:(UITableView *)table
    willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)path {
    [super tableView:table willDisplayCell:cell
        forRowAtIndexPath:path];
    STStripSettingsViewLongPressCompetitors(cell,
                                            self.previewLongPress);
    __weak UITableViewCell *weakCell = cell;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakCell)
            STStripSettingsViewLongPressCompetitors(
                weakCell, weakSelf.previewLongPress);
    });
}
// 长按水印素材放大预览：只看素材本身，不选用、不改当前
// 水印；松手关闭。原图后台读文件，不拿 48pt 缩略图硬拉。
- (void)watermarkPreviewLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *path = [self.tableView
            indexPathForRowAtPoint:
                [gesture locationInView:self.tableView]];
        if (!path || path.section != 1 || path.row < 0 ||
            path.row >= (NSInteger)self.files.count) return;
        NSString *file = self.files[(NSUInteger)path.row];
        NSString *filePath = [STWatermarkLibraryFolder()
            stringByAppendingPathComponent:file];
        ++self.previewGeneration;
        self.previewSuppressSelection = YES;
        UITableViewCell *cell =
            [self.tableView cellForRowAtIndexPath:path];
        [cell setHighlighted:NO animated:NO];
        [self.tableView deselectRowAtIndexPath:path animated:NO];
        UIView *host = self.view.window
            ?: self.navigationController.view ?: self.view;
        UIImage *image = [UIImage imageWithContentsOfFile:filePath];
        STShowSettingsFrameMaterialPreview(
            host, STSettingsFramePreviewSourceRect(cell, host),
            [self thumbnailForImage:image side:48.0],
            STWatermarkLibraryDisplayName(file),
            ^UIImage *{
                return [UIImage imageWithContentsOfFile:filePath];
            });
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        STHideSettingsFrameMaterialPreview(YES);
        NSInteger generation = self.previewGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (weakSelf &&
                weakSelf.previewGeneration == generation)
                weakSelf.previewSuppressSelection = NO;
        });
    }
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    // 长按预览的松手点选吞掉：只关预览，不选用素材。
    if (self.previewSuppressSelection) {
        self.previewSuppressSelection = NO;
        return;
    }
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


// 编辑工具：工具栏自定义排序（按住 ≡ 拖动）+ 涂鸦自动修正 + 放大镜形状。
@implementation STEditorToolsSettingsController
- (NSDictionary<NSNumber *, NSArray *> *)toolInfoByCode {
    // STTool 代码 -> {标题, 设置图标名, 主色}，主色与编辑器底砖同色。
    return @{
        @11: @[@"移动", @"moveh", [UIColor colorWithRed:0.90 green:0.30 blue:0.55 alpha:1.0]],
        @1:  @[@"涂鸦", @"doodle", UIColor.systemOrangeColor],
        @0:  @[@"箭头", @"arrow", [UIColor colorWithRed:0.77 green:0.0 blue:0.0 alpha:1.0]],
        @2:  @[@"打码", @"mosaic", UIColor.systemPurpleColor],
        @3:  @[@"方框", @"rect", UIColor.systemBlueColor],
        @4:  @[@"高亮", @"highlight", [UIColor colorWithRed:0.92 green:0.65 blue:0.0 alpha:1.0]],
        @5:  @[@"文字", @"text", [UIColor colorWithRed:0.0 green:0.62 blue:0.62 alpha:1.0]],
        @6:  @[@"放大镜", @"magnifier", UIColor.systemIndigoColor],
        @10: @[@"裁切", @"crop", UIColor.systemGreenColor],
        @7:  @[@"撤销", @"undo", [UIColor colorWithRed:0.42 green:0.50 blue:0.62 alpha:1.0]],
        @8:  @[@"重做", @"redo", [UIColor colorWithRed:0.42 green:0.50 blue:0.62 alpha:1.0]],
        @9:  @[@"复制", @"copy", [UIColor colorWithRed:0.15 green:0.62 blue:0.95 alpha:1.0]]
    };
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"编辑功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    // 本页长按只认改名（行身）与排序（≡）：关系统拖放，
    // 免长按落到父类按空 specifiers 查行越界闪退。
    self.tableView.dragInteractionEnabled = NO;
    self.order = [STEditorToolOrder() mutableCopy];
}
// 同动作/底部页：表格层上下文菜单/拖放交互与系统长按
// 一律摘掉，只留 cell 上的改名与 grabber 上的拖动排序。
// 编辑工具页此前没摘，长按行身闪退（2027-01-02 反馈）。
- (void)st_stripTableLongPressCompetitors {
    UITableView *table = self.tableView;
    if (!table) return;
    table.dragInteractionEnabled = NO;
    for (id<UIInteraction> interaction in
             [table.interactions copy]) {
        if ([interaction isKindOfClass:
                UIContextMenuInteraction.class] ||
            [interaction isKindOfClass:UIDragInteraction.class] ||
            [interaction isKindOfClass:UIDropInteraction.class])
            [table removeInteraction:interaction];
    }
    for (UIGestureRecognizer *recognizer in
             [table.gestureRecognizers copy]) {
        if ([recognizer isKindOfClass:
                UILongPressGestureRecognizer.class])
            [table removeGestureRecognizer:recognizer];
    }
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self st_stripTableLongPressCompetitors];
    if (!self.dragSnapshot) self.order = [STEditorToolOrder() mutableCopy];
    [self.tableView reloadData];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self st_stripTableLongPressCompetitors];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 3; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? (NSInteger)self.order.count : (section == 1 ? 2 : 1);
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"工具排序" : (section == 1 ? @"涂鸦" : @"放大镜");
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 1)
        return @"涂鸦时按住停顿满设定时间，近似直线/方框/椭圆的笔画自动修正成标准图形，修正后继续移动可调终点；直接松手保留原笔迹。0秒按最短停顿0.1秒。";
    if (section == 2)
        return @"编辑界面长按放大镜工具可切换形状";
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (path.section == 0) {
        if (path.row < 0 || (NSUInteger)path.row >= self.order.count)
            return cell;
        NSInteger tool = self.order[(NSUInteger)path.row].integerValue;
        NSArray *info = [self toolInfoByCode][@(tool)];
        if (info.count < 3) return cell;
        cell.tag = tool; // 长按改名兜底认工具（主路按 indexPath 查 order）
        NSString *customTitle = STEditorToolCustomName(tool);
        content.text = customTitle ?: info[0];
        if (customTitle) {
            content.secondaryText = [NSString stringWithFormat:
                @"默认：%@", info[0]];
            content.prefersSideBySideTextAndSecondaryText = YES;
            content.secondaryTextProperties.color =
                UIColor.secondaryLabelColor;
            content.secondaryTextProperties.font =
                [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        }
        content.image = STSettingIconNamedTinted(info[1], 26.0, info[2]);
        content.imageProperties.maximumSize = CGSizeMake(26, 26);
        content.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
        cell.contentConfiguration = content;
        cell.accessibilityHint = @"长按自定义工具名称";
        // 长按行身改名：≡ 排序区不触发（shouldReceiveTouch 滤）。
        UILongPressGestureRecognizer *rename =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(renameLongPressed:)];
        rename.minimumPressDuration = 0.45;
        rename.cancelsTouchesInView = YES;
        rename.delegate = self;
        rename.name = @"stKeep:rename";
        [cell addGestureRecognizer:rename];
        UILabel *grabber = [[UILabel alloc]
            initWithFrame:CGRectMake(0, 0, 40, 44)];
        grabber.text = @"≡";
        grabber.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
        grabber.textColor = UIColor.tertiaryLabelColor;
        grabber.textAlignment = NSTextAlignmentCenter;
        grabber.userInteractionEnabled = YES;
        grabber.accessibilityLabel = @"拖动排序";
        grabber.accessibilityHint = @"按住上下拖动调整工具顺序";
        UILongPressGestureRecognizer *drag = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(grabberDragged:)];
        drag.minimumPressDuration = 0.18;
        drag.name = @"stKeep:grabber";
        [grabber addGestureRecognizer:drag];
        cell.accessoryView = grabber;
        return cell;
    }
    if (path.section == 2) {
        content.text = @"放大镜形状";
        content.image = STSettingIconNamedTinted(@"magnifier", 26.0,
            UIColor.systemIndigoColor);
        cell.contentConfiguration = content;
        UISegmentedControl *segment = [[UISegmentedControl alloc]
            initWithItems:@[@"圆形", @"方形"]];
        segment.selectedSegmentIndex = STMagnifierCircleEnabled() ? 0 : 1;
        segment.accessibilityLabel = @"放大镜形状";
        [segment addTarget:self
                    action:@selector(magnifierShapeChanged:)
          forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = segment;
        return cell;
    }
    if (path.row == 0) {
        content.text = @"涂鸦自动修正";
        content.image = STSettingIconNamedTinted(@"doodle", 26.0,
            UIColor.systemOrangeColor);
        cell.contentConfiguration = content;
        UISwitch *toggle = [UISwitch new];
        toggle.on = STDoodleAutoCorrectEnabled();
        toggle.accessibilityLabel = @"涂鸦自动修正";
        [toggle addTarget:self action:@selector(autoCorrectSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }
    content.text = @"停顿时间";
    content.image = STSettingIconNamedTinted(@"progress", 26.0,
        UIColor.systemOrangeColor);
    cell.contentConfiguration = content;
    BOOL enabled = STDoodleAutoCorrectEnabled();
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 186, 38)];
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 3, 124, 32)];
    slider.minimumValue = 0.0f;
    slider.maximumValue = 1.0f;
    slider.value = (float)STDoodleAutoCorrectDelay();
    slider.enabled = enabled;
    slider.accessibilityLabel = @"涂鸦自动修正停顿时间";
    [slider addTarget:self action:@selector(autoCorrectSliderChanged:)
     forControlEvents:UIControlEventValueChanged];
    [box addSubview:slider];
    UILabel *valueLabel = [[UILabel alloc]
        initWithFrame:CGRectMake(128, 3, 58, 32)];
    valueLabel.tag = 900;
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12
        weight:UIFontWeightMedium];
    valueLabel.textColor = UIColor.secondaryLabelColor;
    valueLabel.textAlignment = NSTextAlignmentRight;
    valueLabel.text = [NSString stringWithFormat:@"%.2fs",
        STDoodleAutoCorrectDelay()];
    [box addSubview:valueLabel];
    box.alpha = enabled ? 1.0 : 0.4;
    cell.accessoryView = box;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
}
- (void)autoCorrectSwitchChanged:(UISwitch *)toggle {
    CFPreferencesSetAppValue(ST_DOODLE_AUTO_CORRECT_KEY,
        (__bridge CFPropertyListRef)@(toggle.isOn), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.tableView reloadData]; // 停顿时间滑杆随开关亮/灰
}
- (void)magnifierShapeChanged:(UISegmentedControl *)segment {
    STSetMagnifierCircleEnabled(segment.selectedSegmentIndex == 0);
    STPost(ST_CHANGED);
}
- (void)autoCorrectSliderChanged:(UISlider *)slider {
    // 档位 0.05s，范围 0–1s，拖动即存。
    CGFloat value = lround(slider.value / 0.05) * 0.05;
    value = MAX(0.0, MIN(1.0, value));
    slider.value = (float)value;
    CFPreferencesSetAppValue(ST_DOODLE_AUTO_CORRECT_DELAY_KEY,
        (__bridge CFPropertyListRef)@(value), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel)
        valueLabel.text = [NSString stringWithFormat:@"%.2fs", value];
    STPost(ST_CHANGED);
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
     shouldReceiveTouch:(UITouch *)touch {
    if (![gesture isKindOfClass:UILongPressGestureRecognizer.class] ||
        ![gesture.view isKindOfClass:UITableViewCell.class])
        return YES;
    if ([touch.view isKindOfClass:UIControl.class]) return NO;
    UIView *cell = gesture.view;
    CGPoint point = [touch locationInView:cell];
    // 右侧 ≡ 排序区留给拖动排序，改名只认行身。
    return point.x <= CGRectGetWidth(cell.bounds) - 56;
}
- (void)renameLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (self.dragSnapshot) return;
    UITableViewCell *cell = (UITableViewCell *)gesture.view;
    if (![cell isKindOfClass:UITableViewCell.class]) return;
    CGPoint point = [gesture locationInView:cell];
    if (point.x > CGRectGetWidth(cell.bounds) - 56) return;
    NSInteger tool = cell.tag;
    NSIndexPath *path = [self.tableView indexPathForCell:cell];
    if (path && path.section == 0 && path.row >= 0 &&
        (NSUInteger)path.row < self.order.count)
        tool = self.order[(NSUInteger)path.row].integerValue;
    // 延一帧弹，同动作/底部改名口径，免同帧 present 打架。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf editCustomNameForTool:tool];
    });
}
// 长按编辑工具行：自定义工具名称，支持恢复默认。保存后
// 设置页与编辑器工具栏同步显示新名。
- (void)editCustomNameForTool:(NSInteger)tool {
    NSArray *info = [self toolInfoByCode][@(tool)];
    if (info.count < 3) return;
    if (self.presentedViewController || !self.view.window ||
        (self.navigationController &&
         self.navigationController.topViewController != self))
        return;
    NSString *defaultTitle = info[0];
    NSString *customTitle = STEditorToolCustomName(tool);
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"自定义工具名称"
        message:[NSString stringWithFormat:
            @"默认名称：%@。留空保存或点恢复默认名称，即恢复默认。"
             "最多 %d 个字。", defaultTitle,
            ST_BAR_CUSTOM_NAME_MAX_LENGTH]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = customTitle ?: defaultTitle;
        field.placeholder = defaultTitle;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.textAlignment = NSTextAlignmentCenter;
        field.returnKeyType = UIReturnKeyDone;
    }];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    void (^applyName)(NSString *) = ^(NSString *name) {
        if (!weakSelf) return;
        STBarSaveCustomName(ST_EDITOR_TOOL_CUSTOM_NAMES_KEY,
                            tool, name);
        STPost(ST_CHANGED);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.tableView reloadData];
        });
    };
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认名称"
        style:UIAlertActionStyleDefault
      handler:^(__unused UIAlertAction *a) { applyName(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *text = [weakAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length > ST_BAR_CUSTOM_NAME_MAX_LENGTH) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.35 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                STEditorToolsSettingsController *strong = weakSelf;
                if (!strong || strong.presentedViewController ||
                    !strong.view.window) return;
                UIAlertController *tip = [UIAlertController
                    alertControllerWithTitle:[NSString stringWithFormat:
                        @"名称最多 %d 个字。未保存。",
                        ST_BAR_CUSTOM_NAME_MAX_LENGTH]
                    message:nil
                    preferredStyle:UIAlertControllerStyleAlert];
                [tip addAction:[UIAlertAction actionWithTitle:@"好"
                    style:UIAlertActionStyleDefault handler:nil]];
                [strong presentViewController:tip animated:YES
                                   completion:nil];
            });
            return;
        }
        applyName([text isEqualToString:defaultTitle] ? nil : text);
    }]];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            UITextField *field = weakAlert.textFields.firstObject;
            if (!field.window) return;
            if ([field becomeFirstResponder])
                [field selectAll:nil];
        });
    }];
}
// 按住 ≡ 拖动排序：与动作按键页同款，快照跟随、其它行让位、松手保存。
- (void)grabberDragged:(UILongPressGestureRecognizer *)gesture {
    UITableView *table = self.tableView;
    CGPoint point = [gesture locationInView:table];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            if (self.dragSnapshot) return;
            NSIndexPath *path = [table indexPathForRowAtPoint:point];
            UITableViewCell *cell = (path && path.section == 0)
                ? [table cellForRowAtIndexPath:path] : nil;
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
            [[UIImpactFeedbackGenerator.alloc
                initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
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
                [NSIndexPath indexPathForRow:(NSInteger)self.order.count - 1
                                  inSection:0]]);
            CGFloat centerY = point.y - self.dragTouchOffsetY;
            centerY = MAX(minY + CGRectGetHeight(self.dragSnapshot.frame) / 2.0,
                          MIN(maxY - CGRectGetHeight(self.dragSnapshot.frame) / 2.0,
                              centerY));
            CGPoint center = self.dragSnapshot.center;
            center.y = centerY;
            self.dragSnapshot.center = center;
            NSIndexPath *target = [table indexPathForRowAtPoint:
                CGPointMake(CGRectGetMidX(table.bounds), centerY)];
            if (target && target.section == 0 &&
                target.row != self.draggingPath.row) {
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
            STEditorSaveToolOrder(self.order);
            STPost(ST_CHANGED);
            CGRect finalFrame = path
                ? [table rectForRowAtIndexPath:path] : snapshot.frame;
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

@implementation STActionBarSettingsController
- (NSString *)barTitle { return @"动作按键"; }
- (NSArray<NSString *> *)actionTitles {
    // 按按键 id 索引（8 历史/9 关闭固定卡片顶行，不在本页列出，仅占位保索引）
    return @[@"贴图", @"复制", @"保存", @"分享", @"编辑",
             @"套壳", @"OCR", @"扫码", @"历史", @"关闭", @"URL", @"翻译", @"AI（键盘侠）", @"取字（键盘侠）", @"翻译（键盘侠）", @"截图（键盘侠）", @"AI", @"录屏"];
}
- (NSInteger)buttonCount { return 16; } // 可调 16 键（不含顶行历史/关闭）
- (BOOL)hasActionURLKey { return YES; }
- (NSInteger)urlButtonID { return 10; }
- (BOOL)hasPinHistoryLimitRow { return YES; }
- (CFStringRef)customNameKey { return ST_ACTION_BAR_CUSTOM_NAMES_KEY; }
- (NSString *)displayTitleForAction:(NSInteger)action {
    NSArray<NSString *> *titles = [self actionTitles];
    if (action < 0 || (NSUInteger)action >= titles.count) return @"";
    return STBarCustomName([self customNameKey], action)
        ?: titles[(NSUInteger)action];
}
- (NSUInteger)hiddenMask { return STActionBarHiddenMask(); }
- (CFStringRef)hiddenKey { return ST_ACTION_BAR_HIDDEN_KEY; }
- (NSArray<NSNumber *> *)savedOrder {
    NSMutableArray<NSNumber *> *order = [STActionBarOrder() mutableCopy];
    for (NSNumber *num in [self allActionIDs])
        if (![order containsObject:num]) [order addObject:num];
    return order;
}
- (void)saveOrder:(NSArray<NSNumber *> *)order {
    STActionBarSaveOrder(order);
}
- (NSArray<NSString *> *)actionIconNames {
    // 图标 key（STSettingIconNamedTinted 的 Solar 双调图标），按按键 id
    // 索引（8 history/9 close 顶行固定不列出，仅占位保索引）。
    return @[@"pin", @"copy", @"save", @"share", @"edit",
             @"frame", @"ocr", @"qrcode", @"history", @"close",
             @"link", @"translate", @"ai", @"aitext", @"aitranslate", @"kbshot",
             @"ai", @"record"]; // AI（AI服务）与 AI（键盘侠）共用 ai 图标/自定义图
}
- (NSArray<NSNumber *> *)allActionIDs {
    return @[@0, @1, @2, @3, @4, @5, @6, @7,
             @10, @11, @12, @13, @14, @15, @16, @17]; // 不含顶行历史 8/关闭 9
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self barTitle];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    // 本页长按只认改名手势：关掉表格拖放交互，免长按被
    // 系统拖放/父类 specifier 拖动路径接走（specifiers 为
    // 空，按行查 specifier 必越界闪退）；排序走 ≡ 自绘拖动。
    self.tableView.dragInteractionEnabled = NO;
    self.order = [[self savedOrder] mutableCopy];
}
// 本页长按只有一个用途：行身长按改名（≡ 区长按拖动排序
// 是挂在 grabber 上的）。表格层挂的系统长按一律清掉：
// UIContextMenuInteraction（代理已回 nil，本就不该弹菜单，
// 但它的长按识别器仍与改名手势同阈值竞争、触摸取消同帧
// 打架）、UIDragInteraction（父类拖放代理按空 specifiers
// 查行越界，基类已给安全默认+关 dragInteractionEnabled，
// 这里连交互本体一起摘）、以及 PSListController/PSTableView
// 私自挂在表格上的长按识别器（按 specifier 查行，空数组
// 必越界）。改名/拖动识别器挂在 cell/grabber 上，不在
// 表格层，扫表格层不会误伤。每次出现都扫：父类可能在
// 自己的 viewWillAppear 里重新挂上。
- (void)st_stripTableLongPressCompetitors {
    UITableView *table = self.tableView;
    if (!table) return;
    table.dragInteractionEnabled = NO;
    for (id<UIInteraction> interaction in
             [table.interactions copy]) {
        if ([interaction isKindOfClass:
                UIContextMenuInteraction.class] ||
            [interaction isKindOfClass:UIDragInteraction.class] ||
            [interaction isKindOfClass:UIDropInteraction.class])
            [table removeInteraction:interaction];
    }
    for (UIGestureRecognizer *recognizer in
             [table.gestureRecognizers copy]) {
        if ([recognizer isKindOfClass:
                UILongPressGestureRecognizer.class])
            [table removeGestureRecognizer:recognizer];
    }
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self st_stripTableLongPressCompetitors];
    if (!self.dragSnapshot) self.order = [[self savedOrder] mutableCopy];
    [self.tableView reloadData];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // 父类/系统若在转场完成时才补挂上下文菜单/拖放交互，
    // 出现完再扫一次，确保用户长按前表格层只剩滚动。
    [self st_stripTableLongPressCompetitors];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    // 第一组按键开关/排序，第二组一键恢复图标/名称
    // （在本页内，动作/底部各清本组，2027-01-03 主人定）。
    return section == 0 ? [self buttonCount] : 2;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 1) {
        UIListContentConfiguration *restore = [cell defaultContentConfiguration];
        restore.text = path.row == 0 ? @"一键恢复图标" : @"一键恢复名称";
        restore.image = STSettingIconNamedTinted(@"reset", 26.0,
            UIColor.systemRedColor);
        restore.imageProperties.maximumSize = CGSizeMake(26, 26);
        restore.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
        restore.textProperties.color = UIColor.systemRedColor;
        cell.contentConfiguration = restore;
        return cell;
    }
    // 行数按 buttonCount 报、order 由偏好拼：两边万一脱节
    // （旧偏好/拖动中途 reload），索引先校验，宁可空行不越界。
    NSArray<NSString *> *titles = [self actionTitles];
    NSArray<NSString *> *iconNames = [self actionIconNames];
    if (path.row < 0 || (NSUInteger)path.row >= self.order.count)
        return cell;
    NSInteger action = self.order[(NSUInteger)path.row].integerValue;
    if (action < 0 || (NSUInteger)action >= titles.count ||
        (NSUInteger)action >= iconNames.count)
        return cell;
    cell.tag = action; // 长按改名兜底认按键（主路按 indexPath 查 order）
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    NSString *defaultTitle = titles[(NSUInteger)action];
    NSString *customTitle = STBarCustomName([self customNameKey], action);
    content.text = customTitle ?: defaultTitle;
    // 每行显示对应按键的 Solar 粗体双调彩色图标（底砖+主色）；
    // 预留固定尺寸保证文字左缘对齐。
    NSString *iconName = iconNames[(NSUInteger)action];
    NSString *settingIcon = [iconName isEqualToString:@"longshot"] ? @"long"
        : [iconName isEqualToString:@"link"] ? @"url"
        : [iconName isEqualToString:@"ai"] ? @"magic"
        : [iconName isEqualToString:@"aitext"] ? @"ocr"
        : [iconName isEqualToString:@"aitranslate"] ? @"translate"
        : [iconName isEqualToString:@"kbshot"] ? @"camera" : iconName;
    UIImage *customIcon = STCustomButtonIcon(iconName);
    content.image = customIcon ?: STSettingIconNamedTinted(settingIcon, 26.0,
        [self iconTintColorForName:iconName]);
    content.imageProperties.maximumSize = CGSizeMake(26, 26);
    content.imageProperties.reservedLayoutSize = CGSizeMake(26, 26);
    // URL 行本身可点进编辑（点按/长按链接），右侧显点按链接或「未填写」；
    // 动作页 id10、底部页 id4（底部 id10 是翻译键盘侠，不误伤）。
    BOOL isActionURLRow = [self hasActionURLKey] && action == [self urlButtonID];
    // 贴图行可点设置贴图历史保留张数，右侧显当前张数；
    // 点图标仍是换图标，点行身进填张数（与 URL 行同口径）。
    BOOL isPinHistoryRow = [self hasPinHistoryLimitRow] && action == 0;
    if (customTitle && !isPinHistoryRow && !isActionURLRow) {
        content.secondaryText = [NSString stringWithFormat:
            @"默认：%@", defaultTitle];
        content.prefersSideBySideTextAndSecondaryText = YES;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    }
    cell.accessibilityHint = @"长按自定义按键名称";
    if (isPinHistoryRow) {
        content.secondaryText = [NSString stringWithFormat:
            @"保留 %lu 张", (unsigned long)STHistoryRetainCount()];
        content.prefersSideBySideTextAndSecondaryText = YES;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        cell.accessibilityHint = @"点按设置贴图历史保留张数，长按自定义按键名称";
    }
    if (isActionURLRow) {
        NSString *tapLink = STURLButtonTapLink();
        content.secondaryText = tapLink.length ? tapLink : @"未填写";
        content.prefersSideBySideTextAndSecondaryText = YES;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        content.secondaryTextProperties.numberOfLines = 1;
        content.secondaryTextProperties.lineBreakMode =
            NSLineBreakByTruncatingMiddle;
        cell.accessibilityHint = @"点按填写点按和长按链接，长按自定义按键名称";
    }
    cell.contentConfiguration = content;
    cell.selectionStyle = (isActionURLRow || isPinHistoryRow)
        ? UITableViewCellSelectionStyleDefault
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
    drag.name = @"stKeep:grabber";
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
    // 长按行身自定义按键名称：图标区（换图标）与右侧开关/排序区
    // 不触发，免与换图标、开关、拖动排序打架。
    UILongPressGestureRecognizer *rename = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(renameLongPressed:)];
    rename.minimumPressDuration = 0.45;
    rename.cancelsTouchesInView = YES; // 认长按后取消行点按，免 URL/贴图行误进编辑叠弹
    rename.delegate = self; // shouldReceiveTouch 先滤掉图标/开关/排序区
    rename.name = @"stKeep:rename";
    [cell addGestureRecognizer:rename];
    return cell;
}
- (void)iconTapTapped:(UIButton *)sender {
    NSInteger action = sender.tag;
    if (action < 0 || (NSUInteger)action >= [self actionIconNames].count) return;
    NSString *key = [self actionIconNames][(NSUInteger)action];
    NSString *title = [self displayTitleForAction:action];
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
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件选择图片"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        STActionBarSettingsController *strong = weakSelf;
        if (!strong) return;
        strong.pendingIconKey = key;
        STPresentCustomIconFilePicker(strong);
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
- (void)documentPicker:(UIDocumentPickerViewController *)picker
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSString *key = self.pendingIconKey;
    self.pendingIconKey = nil;
    if (!urls.count || !key.length) return;
    if (STSaveCustomIconFromFileURL(key, urls.firstObject)) {
        STPost(ST_CHANGED);
        [self.tableView reloadData];
    } else {
        STShowCustomIconFileError(self);
    }
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.pendingIconKey = nil;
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
                  @"kbshot": UIColor.systemPinkColor,
                  @"record": UIColor.systemRedColor};
    });
    return tints[name] ?: UIColor.labelColor;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
     shouldReceiveTouch:(UITouch *)touch {
    // 只过滤挂在 cell 上的改名长按：本控制器若被父类/导航
    // 借作别的 gestures 的 delegate，外来手势一律放行，
    // 不拿行身坐标去拦它们（拦错会把系统手势弄死）。
    if (![gesture isKindOfClass:UILongPressGestureRecognizer.class] ||
        ![gesture.view isKindOfClass:UITableViewCell.class])
        return YES;
    // 只认行身长按：图标区换图标、右侧开关/排序区各自处理，
    // 长按改名不抢它们的触摸（免拖动排序被取消）。触点落
    // 在控件上（开关/换图标按钮）直接不认，不靠坐标猜。
    if ([touch.view isKindOfClass:UIControl.class]) return NO;
    UIView *cell = gesture.view;
    CGPoint point = [touch locationInView:cell];
    return point.x >= 56 &&
        point.x <= CGRectGetWidth(cell.bounds) - 110;
}
- (void)renameLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    // 拖动排序进行中（双指一拖一长按）不弹改名：弹窗保存
    // 会 reloadData 重建行，拖动快照/draggingPath 当场失效。
    if (self.dragSnapshot) return;
    UITableViewCell *cell = (UITableViewCell *)gesture.view;
    if (![cell isKindOfClass:UITableViewCell.class]) return;
    CGPoint point = [gesture locationInView:cell];
    // 图标区留给换图标，右侧开关+排序区留给开关/拖动。
    if (point.x < 56 || point.x > CGRectGetWidth(cell.bounds) - 110)
        return;
    // 按键 id 以当前行位置查 order 为准（tag 只兜底）：行
    // 被 moveRow/reload 换过位时 tag 可能与屏幕行对不上。
    NSInteger action = cell.tag;
    NSIndexPath *path = [self.tableView indexPathForCell:cell];
    if (path && path.row >= 0 &&
        (NSUInteger)path.row < self.order.count)
        action = self.order[(NSUInteger)path.row].integerValue;
    // 延到下一 runloop 再弹：手势回调里同步 present 会与
    // cell 上下文菜单交互查询、触摸取消同帧打架（真机长按
    // 改名闪退嫌疑环）；异步后手指状态已定、菜单已取消。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf editCustomNameForAction:action];
    });
}
// 长按动作/底部按键行：自定义按键名称，支持恢复默认。
// 保存后设置页与实际按键条同步显示新名；留空保存、填回默认名
// 或点「恢复默认名称」都恢复默认。
- (void)editCustomNameForAction:(NSInteger)action {
    // 只认本页可调按键（固定顶行历史/关闭、底部固定关闭
    // 不参与改名），且标题表索引先校验再取。
    NSArray<NSString *> *titles = [self actionTitles];
    if (action < 0 || (NSUInteger)action >= titles.count ||
        ![[self allActionIDs] containsObject:@(action)])
        return;
    // 已有弹窗在弹/在关（双指两行同长按、换图标 sheet 未
    // 关）、本页不在窗口或已被子页盖住时不叠弹：叠弹是
    // present 警告到闪退的常见环，宁可这次长按无反应。
    if (self.presentedViewController || !self.view.window ||
        (self.navigationController &&
         self.navigationController.topViewController != self))
        return;
    NSString *defaultTitle = titles[(NSUInteger)action];
    NSString *customTitle = STBarCustomName([self customNameKey], action);
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"自定义按键名称"
        message:[NSString stringWithFormat:
            @"默认名称：%@。留空保存或点恢复默认名称，即恢复默认。"
             "最多 %d 个字。", defaultTitle,
            ST_BAR_CUSTOM_NAME_MAX_LENGTH]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = customTitle ?: defaultTitle;
        field.placeholder = defaultTitle;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.textAlignment = NSTextAlignmentCenter;
        field.returnKeyType = UIReturnKeyDone;
    }];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert; // handler 不强引 alert，免循环引用
    void (^applyName)(NSString *) = ^(NSString *name) {
        STActionBarSettingsController *strong = weakSelf;
        if (!strong) return;
        STBarSaveCustomName([strong customNameKey], action, name);
        STPost(ST_CHANGED);
        // reload 延到下一 runloop：handler 执行时弹窗还在
        // 关闭动画中，同步重建整表行（含手势/开关）与关闭
        // 转场同帧打架；异步一帧用户无感、行已安稳。
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.tableView reloadData];
        });
    };
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认名称"
        style:UIAlertActionStyleDefault
      handler:^(__unused UIAlertAction *a) { applyName(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *text = [weakAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length > ST_BAR_CUSTOM_NAME_MAX_LENGTH) {
            [weakSelf showBarMessage:[NSString stringWithFormat:
                @"名称最多 %d 个字。未保存。",
                ST_BAR_CUSTOM_NAME_MAX_LENGTH]];
            return;
        }
        // 留空或填回默认名都恢复默认，不留冗余自定义项。
        applyName([text isEqualToString:defaultTitle] ? nil : text);
    }]];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            UITextField *field = weakAlert.textFields.firstObject;
            // 弹窗已被系统收走/字段不在窗口时不抢焦点，
            // 免对游离 textField 调 selectAll 出异常。
            if (!field.window) return;
            if ([field becomeFirstResponder])
                [field selectAll:nil]; // 全选现名，直接打字覆盖
        });
    }];
}
// 一键恢复图标：清本页全部按键自定义图（含固定历史/
// 关闭占位 key，去重后清）；同名功能各界面共用一张图，
// 共用处同步恢复，确认弹窗明说。
- (void)confirmRestoreIcons {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"一键恢复图标"
        message:[NSString stringWithFormat:
            @"将删除%@全部自定义图标。同名功能在各界面共用"
             "一张图，共用处会同步恢复。", [self barTitle]]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
        style:UIAlertActionStyleDestructive
      handler:^(__unused UIAlertAction *a) {
        for (NSString *key in
                 [NSSet setWithArray:[weakSelf actionIconNames]])
            STRemoveCustomButtonIcon(key);
        STPost(ST_CHANGED);
        [weakSelf.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
// 一键恢复名称：只清本页那份自定义名（动作/底部各存
// 一份，customNameKey 区分），互不影响。
- (void)confirmRestoreNames {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"一键恢复名称"
        message:[NSString stringWithFormat:
            @"将恢复%@全部默认名称。", [self barTitle]]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
        style:UIAlertActionStyleDestructive
      handler:^(__unused UIAlertAction *a) {
        CFPreferencesSetAppValue([weakSelf customNameKey],
                                 NULL, ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
        [weakSelf.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 1) {
        if (path.row == 0) [self confirmRestoreIcons];
        else [self confirmRestoreNames];
        return;
    }
    if (path.row < 0 || (NSUInteger)path.row >= self.order.count) return;
    NSInteger action = self.order[(NSUInteger)path.row].integerValue;
    // 点动作列表里的 URL 行直接进编辑（点按/长按链接一次填）。
    if ([self hasActionURLKey] && action == [self urlButtonID])
        [self editActionURLLinks];
    // 点贴图行填贴图历史保留张数。
    else if ([self hasPinHistoryLimitRow] && action == 0)
        [self editPinHistoryLimit];
}
// 贴图行点按：自定义填入贴图历史保留张数，超过自动清理日期
// 最早的贴图历史照片；调小保存后立刻清理存量超出的最早照片。
- (void)editPinHistoryLimit {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"贴图历史保留张数"
        message:@"贴图历史最多保留多少张。超过时自动清理日期最早的"
                 "贴图历史照片（原图和缩略图一起删）；调小后保存会"
                 "立刻清理超出的最早照片。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = [NSString stringWithFormat:@"%lu",
            (unsigned long)STHistoryRetainCount()];
        field.placeholder = @"如 2";
        field.keyboardType = UIKeyboardTypeNumberPad;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.textAlignment = NSTextAlignmentCenter;
    }];
    __weak typeof(self) weakSelf = self;
    void (^saveCount)(NSUInteger) = ^(NSUInteger count) {
        STHistorySaveRetainCount(count);
        STPost(ST_CHANGED); // SpringBoard 收到后按新张数清理存量
        [weakSelf.tableView reloadData];
    };
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认（50 张）"
        style:UIAlertActionStyleDefault
      handler:^(__unused UIAlertAction *a) {
        saveCount(ST_HISTORY_RETAIN_DEFAULT);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *text = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSScanner *scanner = [NSScanner scannerWithString:text ?: @""];
        long long value = 0;
        if (![scanner scanLongLong:&value] || !scanner.isAtEnd ||
            value < 1 || value > ST_HISTORY_RETAIN_MAX) {
            [weakSelf showBarMessage:[NSString stringWithFormat:
                @"张数要填 1–%d 的整数，如 2。未保存。",
                ST_HISTORY_RETAIN_MAX]];
            return;
        }
        saveCount((NSUInteger)value);
    }]];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            UITextField *field = alert.textFields.firstObject;
            [field becomeFirstResponder];
            [field selectAll:nil]; // 全选现值，直接打字覆盖
        });
    }];
}
// URL 行点按：一次填点按+长按两条链接，未填显「未填写」、默认为空无动作。
- (void)editActionURLLinks {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"URL链接"
        message:@"第一行是点按链接，第二行是长按链接（开头字母://后面有字）。不填默认为空，按键无动作。"
        preferredStyle:UIAlertControllerStyleAlert];
    NSString *tapCurrent = STURLButtonTapLink();
    NSString *longCurrent = STURLButtonLongLink();
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = tapCurrent;
        field.placeholder = @"点按链接：未填写";
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.keyboardType = UIKeyboardTypeURL;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = longCurrent;
        field.placeholder = @"长按链接：未填写";
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.keyboardType = UIKeyboardTypeURL;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSCharacterSet *trim = NSCharacterSet.whitespaceAndNewlineCharacterSet;
        NSString *tapText = [alert.textFields[0].text
            stringByTrimmingCharactersInSet:trim];
        NSString *longText = [alert.textFields[1].text
            stringByTrimmingCharactersInSet:trim];
        if ((tapText.length && !STURLButtonLinkIsValid(tapText)) ||
            (longText.length && !STURLButtonLinkIsValid(longText))) {
            [weakSelf showBarMessage:
                @"链接要「开头字母://后面有字」，如 xxx://action。未保存。"];
            return;
        }
        CFPreferencesSetAppValue(ST_URL_BUTTON_TAP_LINK_KEY,
            tapText.length ? (__bridge CFPropertyListRef)tapText : NULL,
            ST_DOMAIN);
        CFPreferencesSetAppValue(ST_URL_BUTTON_LONG_LINK_KEY,
            longText.length ? (__bridge CFPropertyListRef)longText : NULL,
            ST_DOMAIN);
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
- (void)showBarMessage:(NSString *)text {
    [self showBarMessage:text attempt:0];
}
// 提示弹窗安全呈现：调用方多在上一个弹窗的 handler 里
// （改名超限、张数填错），那时旧弹窗还在关闭动画中，
// 同步叠弹轻则被系统吞掉、重则转场状态异常闪退。等旧
// 弹窗关完再弹，最多重试约 1.6 秒，仍占着就放弃提示。
- (void)showBarMessage:(NSString *)text attempt:(NSInteger)attempt {
    if (!self.view.window) return;
    if (self.presentedViewController) {
        if (attempt >= 4) return;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf showBarMessage:text attempt:attempt + 1];
        });
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"截图工具" message:text
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)toggleChanged:(UISwitch *)sender {
    // tag 即按键 id，移位前校验（负数/超宽移位是未定义行为）。
    if (![[self allActionIDs] containsObject:@(sender.tag)]) return;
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
            // order 与行数脱节时先停手，免 rectForRow/moveRow 越界。
            if ([self buttonCount] <= 0 ||
                self.order.count != (NSUInteger)[self buttonCount] ||
                self.draggingPath.row < 0 ||
                (NSUInteger)self.draggingPath.row >= self.order.count)
                return;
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
            if (target && target.section == 0 &&
                target.row >= 0 &&
                (NSUInteger)target.row < self.order.count &&
                target.row != self.draggingPath.row) {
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
- (BOOL)hasActionURLKey { return YES; } // 底部 URL 恢复，与动作 URL 共用链接
- (NSInteger)urlButtonID { return ST_BOTTOM_BAR_URL_ID; }
- (BOOL)hasPinHistoryLimitRow { return NO; } // 底部 id0 是截图，不是贴图
- (CFStringRef)customNameKey { return ST_BOTTOM_BAR_CUSTOM_NAMES_KEY; }
- (NSString *)barTitle { return @"底部按键"; }
- (NSArray<NSString *> *)actionTitles {
    // 按按键 id 索引（5 关闭固定最后不在本页列出，仅占位保索引）
    return @[@"截图", @"套壳", @"长截图", @"OCR", @"URL", @"关闭", @"编辑", @"翻译", @"AI（键盘侠）", @"取字（键盘侠）", @"翻译（键盘侠）", @"截图（键盘侠）", @"扫码"];
}
- (NSArray<NSString *> *)actionIconNames {
    // 按按键 id 索引（5 关闭不列出），与底部条同一套图标。
    return @[@"camera", @"frame", @"longshot", @"ocr", @"link",
             @"close", @"edit", @"translate", @"ai", @"aitext", @"aitranslate", @"kbshot", @"qrcode"];
}
- (NSInteger)buttonCount { return 12; } // 可调 12 键（不含固定关闭）
- (NSArray<NSNumber *> *)allActionIDs { return @[@0, @1, @2, @3, @4, @6, @7, @8, @9, @10, @11, @12]; }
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
@end

@implementation STButtonGlowTierController {
    NSMutableArray<UIButton *> *_tierButtons;
    CADisplayLink *_glowLink;
    CGFloat _glowPhase;
    UISwitch *_enableSwitch;
    UILabel *_enableLabel;
}
// 九档选择器（系统风格）：系统底色 + 中性卡片 3x3 网格，只有图标
// 样本本身炫彩流动，卡片/背景不发光、不带饱和色底；选中系统蓝描边
// + 勾。只九个小卡片，无关闭行。
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"图标炫光";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _tierButtons = [NSMutableArray array];
    // 启用/关闭开关（夕熙定）：关=图标静态色不流动，档位保留；
    // 开=恢复原档流动。选档自动打开。
    _enableLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _enableLabel.text = @"启用炫光";
    _enableLabel.font = [UIFont systemFontOfSize:16];
    _enableLabel.textColor = UIColor.labelColor;
    [self.view addSubview:_enableLabel];
    _enableSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [_enableSwitch addTarget:self action:@selector(enableSwitchChanged:)
            forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:_enableSwitch];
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
    // 本页无自有长按，摘第三方长按竞争者同设置子页口径。
    STStripSettingsViewLongPressCompetitors(self.view, nil);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        STStripSettingsViewLongPressCompetitors(weakSelf.view, nil);
    });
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
    // 启用炫光文字与开关成组居中（夕熙定），不贴左右边。
    CGFloat enableLabelW = ceil([_enableLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 32)].width);
    CGFloat enableGroupW = enableLabelW + 12 + 52;
    CGFloat enableX = (b.size.width - enableGroupW) / 2.0;
    _enableLabel.frame = CGRectMake(enableX, top, enableLabelW, 32);
    _enableSwitch.frame = CGRectMake(enableX + enableLabelW + 12, top, 52, 32);
    top += 48;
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
- (void)enableSwitchChanged:(UISwitch *)sender {
    if (sender.on) {
        // 恢复原档；从没选过档（0）默认彩色 8 档。
        id stored = CFBridgingRelease(CFPreferencesCopyAppValue(
            ST_BUTTON_GLOW_TIER_KEY, ST_DOMAIN));
        NSInteger tier = [stored isKindOfClass:NSNumber.class]
            ? [stored integerValue] : 0;
        if (tier <= 0)
            CFPreferencesSetAppValue(ST_BUTTON_GLOW_TIER_KEY,
                (__bridge CFPropertyListRef)@8, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_BUTTON_GLOW_KEY,
            (__bridge CFPropertyListRef)@YES, ST_DOMAIN);
    } else {
        // 只关开关，档位值留着再开恢复。
        CFPreferencesSetAppValue(ST_BUTTON_GLOW_KEY,
            (__bridge CFPropertyListRef)@NO, ST_DOMAIN);
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self refreshTiers];
}
- (void)refreshTiers {
    NSInteger selected = STButtonGlowTier();
    _enableSwitch.on = selected > 0;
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
        btn.alpha = selected > 0 ? 1.0 : 0.45; // 关时整格变淡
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
    self.title = @"口味调节";
    self.tableView.rowHeight = 54;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    // 动作卡片组：图标颜色 + 图标大小 + 背景圆弧 + 图标炫光 + 图标模式
    // （背景颜色点圆弧行样本卡片进取色器，无单独行）；
    // 选区框组：选区框颜色 + 选区框发光 + 选区框样式。
    // 状态栏隐藏已搬特殊功能，口味调节不再放。
    return section == 0 ? 5 : 3;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"动作卡片";
    if (section == 1) return @"选区框";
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
- (void)cardCornerRadiusSliderChanged:(UISlider *)slider {
    CGFloat radius = MAX(0.0, MIN(36.0, lround(slider.value)));
    slider.value = (float)radius; // 1pt 步进吸附
    CFPreferencesSetAppValue(ST_CARD_CORNER_RADIUS_KEY,
        (__bridge CFPropertyListRef)@(radius), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 实时预览：pt 数与样本卡片圆弧同步（样本高按卡片高 106 等比缩）。
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:903];
    if (valueLabel)
        valueLabel.text = [NSString stringWithFormat:@"%dpt", (int)radius];
    UIView *preview = [slider.superview viewWithTag:902];
    if (preview)
        preview.layer.cornerRadius =
            radius * CGRectGetHeight(preview.bounds) / 106.0;
    STPost(ST_CHANGED);
}
- (void)cardBackgroundPreviewTapped:(id)sender {
    // 背景圆弧行样本卡片即背景颜色入口：点样本进原背景颜色取色器。
    self.colorTarget = 0;
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.selectedColor = [self colorForSection:0];
    picker.supportsAlpha = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (path.section == 1 && path.row == 0) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"选区框颜色";
        content.image = STAppearancePaletteIcon([self colorForSection:1]);
        cell.contentConfiguration = content;
        // 右侧色块预览 + 箭头，点按打开系统取色器。
        UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
        swatch.backgroundColor = [self colorForSection:1];
        swatch.layer.cornerRadius = 17;
        swatch.layer.borderWidth = 0.5;
        swatch.layer.borderColor = UIColor.separatorColor.CGColor;
        swatch.userInteractionEnabled = NO;
        cell.accessoryView = swatch;
        return cell;
    }
    if ((path.section == 0 && path.row == 3) ||
        (path.section == 1 && path.row == 2)) {
        // 动作卡片组：图标炫光；选区框组：选区框样式。
        if (path.section == 0) {
            UIListContentConfiguration *content = [cell defaultContentConfiguration];
            content.text = @"图标炫光";
            content.image = STSettingIconNamedTinted(@"glow", 26.0, UIColor.systemPurpleColor);
            cell.contentConfiguration = content;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"选区框样式";
        content.secondaryText = STSelectionFrameStyleTitle(STSelectionFrameStyleValue());
        content.prefersSideBySideTextAndSecondaryText = YES;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        content.secondaryTextProperties.numberOfLines = 1;
        content.image = STSettingIconNamedTinted(@"crop", 26.0, UIColor.systemIndigoColor);
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (path.section == 1 && path.row == 1) {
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
    if (path.section == 0 && path.row == 0) {
        // 与选区框颜色同口径：右侧色块恒显当前生效色
        // （炫光档色 > 自定义色 > 默认白，炫光开覆盖自定义），
        // 点按直达取色器。
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"图标颜色";
        UIColor *custom = STButtonIconCustomColor();
        NSInteger tier = STButtonGlowTier();
        UIColor *effective = tier > 0
            ? STButtonGlowTierColor(tier, 0)
            : (custom ?: UIColor.whiteColor);
        content.image = STAppearancePaletteIcon(effective);
        cell.contentConfiguration = content;
        UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
        swatch.backgroundColor = effective;
        swatch.layer.cornerRadius = 17;
        swatch.layer.borderWidth = 0.5;
        swatch.layer.borderColor = UIColor.separatorColor.CGColor;
        swatch.userInteractionEnabled = NO;
        cell.accessoryView = swatch;
        return cell;
    }
    if (path.section == 0 && path.row == 1) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"图标大小";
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
    if (path.section == 0 && path.row == 2) {
        // 背景圆弧：0 方角–36 大圆弧，默认 24；样本卡片实时预览。
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"背景圆弧";
        content.image = STSettingIconNamedTinted(@"frame", 26.0, UIColor.systemOrangeColor);
        cell.contentConfiguration = content;
        CGFloat radius = STActionCardCornerRadius();
        UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 188, 38)];
        // 样本与上一行图标大小的预览图标同尺寸（26pt × 当前图标缩放），
        // 在同样的 38pt 槽位里居中；外层按钮保留整槽点按进背景颜色取色器。
        UIButton *previewButton = [UIButton buttonWithType:UIButtonTypeCustom];
        previewButton.frame = CGRectMake(0, 0, 38, 38);
        previewButton.accessibilityLabel = @"背景颜色";
        [previewButton addTarget:self action:@selector(cardBackgroundPreviewTapped:)
          forControlEvents:UIControlEventTouchUpInside];
        CGFloat previewSize = 26.0 * STButtonIconScale();
        UIView *preview = [[UIView alloc] initWithFrame:CGRectMake(
            (38.0 - previewSize) / 2.0, (38.0 - previewSize) / 2.0,
            previewSize, previewSize)];
        preview.tag = 902;
        preview.userInteractionEnabled = NO;
        preview.backgroundColor = STActionCardBackgroundColor();
        preview.layer.cornerRadius = radius * previewSize / 106.0;
        preview.layer.cornerCurve = kCACornerCurveContinuous;
        preview.layer.borderWidth = 0.5;
        preview.layer.borderColor = UIColor.separatorColor.CGColor;
        [previewButton addSubview:preview];
        [box addSubview:previewButton];
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(40, 3, 98, 32)];
        slider.minimumValue = 0;
        slider.maximumValue = 36;
        slider.value = (float)radius;
        [slider addTarget:self action:@selector(cardCornerRadiusSliderChanged:)
         forControlEvents:UIControlEventValueChanged];
        [box addSubview:slider];
        UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(142, 3, 46, 32)];
        value.tag = 903;
        value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        value.textColor = UIColor.secondaryLabelColor;
        value.textAlignment = NSTextAlignmentRight;
        value.text = [NSString stringWithFormat:@"%dpt", (int)lround(radius)];
        [box addSubview:value];
        cell.accessoryView = box;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.section == 0 && path.row == 4) {
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = @"图标模式";
        content.secondaryText = STButtonDisplayModeTitle(STButtonDisplayMode());
        content.prefersSideBySideTextAndSecondaryText = YES;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        content.secondaryTextProperties.numberOfLines = 1;
        content.image = STSettingIconNamedTinted(@"gallery", 26.0, UIColor.systemIndigoColor);
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0 && path.row == 3) {
        STButtonGlowTierController *next =
            [[STButtonGlowTierController alloc] init];
        [self.navigationController pushViewController:next animated:YES];
        return;
    }
    if (path.section == 0 && path.row == 0) {
        // 直达取色器（夕熙定：不要自定义/跟随炫光二选一弹窗；
        // 炫光开关在图标炫光页里）。起始色=当前生效色。
        self.colorTarget = 2;
        UIColorPickerViewController *picker = [UIColorPickerViewController new];
        NSInteger tier = STButtonGlowTier();
        // 起始色=当前生效色（炫光开显炫光色，选定存为自定义色，
        // 关炫光后生效）。
        picker.selectedColor = tier > 0
            ? STButtonGlowTierColor(tier, 0)
            : (STButtonIconCustomColor() ?: UIColor.whiteColor);
        picker.supportsAlpha = YES;
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
        return;
    }
    if (path.section == 0 && path.row == 4) {
        NSInteger current = STButtonDisplayMode();
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"图标模式"
            message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        for (NSInteger mode = 0; mode <= 2; mode++) {
            NSString *title = [NSString stringWithFormat:@"%@%@",
                mode == current ? @"✓ " : @"",
                STButtonDisplayModeTitle(mode)];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                CFPreferencesSetAppValue(ST_BUTTON_DISPLAY_MODE_KEY,
                    (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
                CFPreferencesAppSynchronize(ST_DOMAIN);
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
        return;
    }
    if (path.section == 1 && path.row == 2) {
        NSInteger current = STSelectionFrameStyleValue();
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"选区框样式"
            message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        for (NSInteger style = 0; style <= 2; style++) {
            NSString *title = [NSString stringWithFormat:@"%@%@",
                style == current ? @"✓ " : @"",
                STSelectionFrameStyleTitle(style)];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                CFPreferencesSetAppValue(ST_SELECTION_STYLE_KEY,
                    (__bridge CFPropertyListRef)@(style), ST_DOMAIN);
                CFPreferencesAppSynchronize(ST_DOMAIN);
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
        return;
    }
    if (!(path.section == 1 && path.row == 0)) return;
    self.colorTarget = 1; // 选区框色（colorForSection 目标 id 不随组序变）
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.selectedColor = [self colorForSection:1];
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

@implementation STSpecialFeaturesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"特殊功能";
    self.tableView.rowHeight = 54;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData]; // 状态栏隐藏摘要随子页开关刷新
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section { return 2; }
- (NSString *)tableView:(UITableView *)table
 titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table
 titleForFooterInSection:(NSInteger)section { return nil; }
- (void)specialSwitchChanged:(UISwitch *)toggle {
    // 截图仅保留选区框，默认关。
    CFPreferencesSetAppValue(
        ST_SCREENSHOT_KEEP_SELECTION_FRAME_KEY,
        (__bridge CFPropertyListRef)@(toggle.isOn), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (UITableViewCell *)tableView:(UITableView *)table
         cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.row == 0) {
        // 状态栏隐藏（原口味调节置顶搬来）：点进子页面，
        // 截图/套壳/长截图三开关各自独立。右侧显已开启的
        // 类别，全关显已关闭。
        content.text = @"状态栏隐藏";
        NSMutableArray<NSString *> *on = [NSMutableArray array];
        if (STHideStatusBarEnabled(STHideStatusBarKindScreenshot))
            [on addObject:@"截图"];
        if (STHideStatusBarEnabled(STHideStatusBarKindFrame))
            [on addObject:@"套壳"];
        if (STHideStatusBarEnabled(STHideStatusBarKindLong))
            [on addObject:@"长截图"];
        content.secondaryText = on.count
            ? [on componentsJoinedByString:@"、"] : @"已关闭";
        content.prefersSideBySideTextAndSecondaryText = YES;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        content.secondaryTextProperties.numberOfLines = 1;
        content.image = STSettingIconNamedTinted(@"camera", 26.0,
            UIColor.systemBlueColor);
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    content.text = @"截图仅保留选区框";
    content.image = STSettingIconNamedTinted(
        @"crop", 26.0, UIColor.systemPinkColor);
    cell.contentConfiguration = content;
    UISwitch *toggle = [UISwitch new];
    toggle.on = STScreenshotKeepSelectionFrameEnabled();
    toggle.accessibilityLabel = content.text;
    [toggle addTarget:self action:@selector(specialSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row != 0) return;
    STHideStatusBarController *next =
        [[STHideStatusBarController alloc] init];
    STPushSettingsChild(self, next, @"状态栏隐藏");
}
@end

@implementation STHideStatusBarController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"状态栏隐藏";
    self.tableView.rowHeight = 54;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section { return 3; }
- (NSString *)tableView:(UITableView *)table
 titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table
 titleForFooterInSection:(NSInteger)section { return nil; }
- (void)hideStatusBarSwitchChanged:(UISwitch *)toggle {
    // 先把三类当前值全部落盘再改拨动的那类：套壳/长截图
    // 未写键时继承旧单开关，只写一类会让另两类跟着截图
    // 开关漂移，落盘后三开关真正独立。
    BOOL values[3] = {
        STHideStatusBarEnabled(STHideStatusBarKindScreenshot),
        STHideStatusBarEnabled(STHideStatusBarKindFrame),
        STHideStatusBarEnabled(STHideStatusBarKindLong)};
    values[toggle.tag] = toggle.isOn;
    for (NSInteger kind = 0; kind < 3; kind++)
        CFPreferencesSetAppValue(
            STHideStatusBarKeyForKind((STHideStatusBarKind)kind),
            (__bridge CFPropertyListRef)@(values[kind]), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (UITableViewCell *)tableView:(UITableView *)table
         cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSArray<NSString *> *titles = @[@"截图隐藏状态栏",
        @"套壳隐藏状态栏", @"长截图隐藏状态栏"];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = titles[(NSUInteger)path.row];
    content.image = path.row == 0
        ? STSettingIconNamedTinted(@"camera", 26.0, UIColor.systemBlueColor)
        : path.row == 1
        ? STSettingIconNamedTinted(@"frame", 26.0, UIColor.systemOrangeColor)
        : STLongWatermarkIcon();
    cell.contentConfiguration = content;
    UISwitch *toggle = [UISwitch new];
    toggle.on = STHideStatusBarEnabled((STHideStatusBarKind)path.row);
    toggle.tag = path.row;
    toggle.accessibilityLabel = titles[(NSUInteger)path.row];
    [toggle addTarget:self action:@selector(hideStatusBarSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
}
@end

@implementation STNoticeSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"提示服务";
    self.tableView.rowHeight = 54;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)STNoticeCategoryKeys().count;
}
- (NSString *)tableView:(UITableView *)table
 titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table
 titleForFooterInSection:(NSInteger)section { return nil; }
- (void)noticeSwitchChanged:(UISwitch *)toggle {
    NSString *category = STNoticeCategoryKeys()[(NSUInteger)toggle.tag];
    NSString *key = [@"STNotice_" stringByAppendingString:category];
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
        (__bridge CFPropertyListRef)@(toggle.isOn), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (UITableViewCell *)tableView:(UITableView *)table
         cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    // 提示开关（2027-01-02 主人定：原口味调节「提示」组
    // 整组搬到主页「提示服务」子页）：每类提示一个开关，
    // 默认全开；关掉后这类弹窗/胶囊不再出现。需选择的弹窗
    // （套壳去向/扫码打开等）不在此列，照常弹。
    // 行序按标题字数短上长下（夕熙定），同字数保持原相对序；
    // OCR识别/翻译识别排失败提示正下方（夕熙定）。与
    // STNoticeCategoryKeys() 同序，开关按下标对齐分类。
    NSArray<NSString *> *titles = @[@"复制提示", @"保存提示",
        @"套壳提示", @"回退提示", @"失败提示",
        @"OCR识别提示", @"翻译识别提示",
        @"历史贴图删除提示", @"已是目标语言无需翻译提示"];
    NSArray<NSString *> *icons = @[@"copy", @"save", @"frame",
        @"undo", @"warning", @"ocr", @"translate",
        @"close", @"info"];
    NSArray<UIColor *> *colors = @[UIColor.systemBlueColor,
        UIColor.systemGreenColor, UIColor.systemOrangeColor,
        UIColor.systemPurpleColor, UIColor.systemPinkColor,
        UIColor.systemBlueColor, UIColor.systemGreenColor,
        UIColor.systemRedColor, UIColor.systemGrayColor];
    NSUInteger row = (NSUInteger)path.row;
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = titles[row];
    content.image = STSettingIconNamedTinted(icons[row], 26.0, colors[row]);
    cell.contentConfiguration = content;
    UISwitch *toggle = [UISwitch new];
    toggle.on = STNoticeEnabled(STNoticeCategoryKeys()[row]);
    toggle.tag = path.row;
    toggle.accessibilityLabel = titles[row];
    [toggle addTarget:self action:@selector(noticeSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
- (void)tableView:(UITableView *)table
 didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
}
@end

@implementation STTriggerModeController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"触发功能";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 3; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 4; // iOS 原生 / 标准 / 即时 / 冻结
    if (section == 1) return 5; // 锁屏长按开关 / 秒数 / 标准 / 即时 / 冻结
    // 状态栏：左区域（开关+点进子页）/ 右区域（同）/ 左宽度 /
    // 右宽度 / 长按秒数 / 调试红框。左右四手势动作在各自
    // 子页里选，不再平铺八行。
    return 6;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    NSArray<NSString *> *titles = @[@"触发功能", @"锁屏键", @"状态栏"];
    return titles[(NSUInteger)section];
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
// 开关行：锁屏长按。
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
// 区域行：开关保留在行上，右侧带箭头，点行（开关外）
// 进该边子页选四手势动作。accessoryView 占了原生箭头
// 位置，箭头自绘在开关右边。
- (UITableViewCell *)regionSwitchCellTitle:(NSString *)title
                                      icon:(NSString *)icon
                                     color:(UIColor *)color
                                        on:(BOOL)on tag:(NSInteger)tag {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    content.image = STSettingIconNamedTinted(icon, 26.0, color);
    cell.contentConfiguration = content;
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 72, 32)];
    UISwitch *toggle = [UISwitch new];
    toggle.on = on;
    toggle.tag = tag;
    toggle.accessibilityLabel = title;
    [toggle addTarget:self action:@selector(triggerSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    [box addSubview:toggle];
    UILabel *chevron = [[UILabel alloc]
        initWithFrame:CGRectMake(54, 0, 18, 32)];
    chevron.text = @"›";
    chevron.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
    chevron.textColor = UIColor.tertiaryLabelColor;
    chevron.textAlignment = NSTextAlignmentCenter;
    [box addSubview:chevron];
    cell.accessoryView = box;
    return cell;
}
// 滑杆行：锁屏长按秒数。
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
    valueLabel.text = [NSString stringWithFormat:@"%.2fs", value];
    [box addSubview:valueLabel];
    cell.accessoryView = box;
    return cell;
}
// 宽度滑杆行：状态栏左右区域宽度（40–200pt，10pt 一档）。
- (UITableViewCell *)widthSliderCellTitle:(NSString *)title
                                     icon:(NSString *)icon
                                    color:(UIColor *)color
                                    value:(CGFloat)value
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
    slider.minimumValue = 40;
    slider.maximumValue = 200;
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
    valueLabel.text = [NSString stringWithFormat:@"%.0fpt", value];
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
            return [self switchCellTitle:@"锁屏键长按" icon:@"power"
                color:UIColor.systemIndigoColor
                on:STLockLongTriggerEnabled() tag:1];
        if (path.row == 1)
            return [self sliderCellTitle:@"长按秒数" icon:@"progress"
                color:UIColor.systemIndigoColor min:0.1 max:1.0
                value:STLockLongDuration() tag:1];
        // 长按秒数下面选长按进哪种模式：标准 / 即时 / 冻结，
        // 图标配色与上方触发模式同款，勾选当前所选（默认标准）。
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        NSArray<NSString *> *titles = @[@"标准模式", @"即时模式", @"冻结模式"];
        NSArray<NSString *> *icons = @[@"mkEditCrop", @"pin", @"snowflake"];
        NSArray<UIColor *> *colors = @[UIColor.systemIndigoColor,
                                       UIColor.systemOrangeColor,
                                       UIColor.systemTealColor];
        NSInteger idx = path.row - 2; // 0 标准 / 1 即时 / 2 冻结
        UIListContentConfiguration *content = [cell defaultContentConfiguration];
        content.text = titles[(NSUInteger)idx];
        content.image = STSettingIconNamedTinted(icons[(NSUInteger)idx], 26.0,
                                                 colors[(NSUInteger)idx]);
        cell.contentConfiguration = content;
        cell.accessoryType = (idx + 1 == STLockLongMode())
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }
    if (path.section == 2) {
        switch (path.row) {
            case 0:
                return [self regionSwitchCellTitle:@"左侧区域" icon:@"moveh"
                    color:UIColor.systemBlueColor
                    on:STStatusBarLeftEnabled() tag:2];
            case 1:
                return [self regionSwitchCellTitle:@"右侧区域" icon:@"moveh"
                    color:UIColor.systemTealColor
                    on:STStatusBarRightEnabled() tag:3];
            case 2:
                return [self widthSliderCellTitle:@"左侧宽度" icon:@"moveh"
                    color:UIColor.systemBlueColor
                    value:STStatusBarLeftWidth() tag:2];
            case 3:
                return [self widthSliderCellTitle:@"右侧宽度" icon:@"moveh"
                    color:UIColor.systemTealColor
                    value:STStatusBarRightWidth() tag:3];
            case 4:
                return [self sliderCellTitle:@"长按秒数" icon:@"progress"
                    color:UIColor.systemBlueColor min:0.1 max:1.0
                    value:STStatusBarDuration() tag:4];
            case 5:
                return [self switchCellTitle:@"调试红框" icon:@"rect"
                    color:UIColor.systemRedColor
                    on:STStatusBarDebugFrame() tag:5];
            default:
                break;
        }
    }
    return [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}
- (void)triggerSwitchChanged:(UISwitch *)toggle {
    CFStringRef key = ST_LOCK_LONG_TRIGGER_ENABLED_KEY;
    if (toggle.tag == 2) key = ST_STATUS_BAR_LEFT_ENABLED_KEY;
    else if (toggle.tag == 3) key = ST_STATUS_BAR_RIGHT_ENABLED_KEY;
    else if (toggle.tag == 5) key = ST_STATUS_BAR_DEBUG_KEY;
    CFPreferencesSetAppValue(key,
        (__bridge CFPropertyListRef)@(toggle.isOn), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)triggerSliderChanged:(UISlider *)slider {
    // 秒数档位 0.1s、宽度档位 10pt，拖动即存。
    BOOL isWidth = slider.tag == 2 || slider.tag == 3;
    CGFloat step = isWidth ? 10.0 : 0.1;
    CGFloat value = lround(slider.value / step) * step;
    value = MAX(slider.minimumValue, MIN(slider.maximumValue, value));
    slider.value = (float)value;
    CFStringRef key = ST_LOCK_LONG_DURATION_KEY;
    if (slider.tag == 2) key = ST_STATUS_BAR_LEFT_WIDTH_KEY;
    else if (slider.tag == 3) key = ST_STATUS_BAR_RIGHT_WIDTH_KEY;
    else if (slider.tag == 4) key = ST_STATUS_BAR_DURATION_KEY;
    CFPreferencesSetAppValue(key,
        (__bridge CFPropertyListRef)@(value), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel)
        valueLabel.text = isWidth
            ? [NSString stringWithFormat:@"%.0fpt", value]
            : [NSString stringWithFormat:@"%.2fs", value];
    STPost(ST_CHANGED);
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        if (path.row < 0 || path.row > 3) return;
        CFPreferencesSetAppValue(ST_TRIGGER_MODE_KEY,
            (__bridge CFPropertyListRef)@(path.row), ST_DOMAIN);
    } else if (path.section == 1 && path.row >= 2 && path.row <= 4) {
        // 锁屏长按模式：行 2/3/4 = 标准 1 / 即时 2 / 冻结 3。
        CFPreferencesSetAppValue(ST_LOCK_LONG_MODE_KEY,
            (__bridge CFPropertyListRef)@(path.row - 1), ST_DOMAIN);
    } else if (path.section == 2 && (path.row == 0 || path.row == 1)) {
        // 左/右区域行：开关留在行上（点开关只开关），点行
        // 其余位置进该边子页选点击/长按/左滑/右滑动作。
        BOOL left = path.row == 0;
        STStatusBarRegionController *child = left
            ? [[STStatusBarLeftController alloc] init]
            : [[STStatusBarRightController alloc] init];
        STPushSettingsChild(self, child, left ? @"左侧区域" : @"右侧区域");
        return;
    } else {
        return; // 开关/滑杆行不走行选择
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

@implementation STStatusBarRegionController
- (NSInteger)side { return 0; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self side] == 0 ? @"左侧区域" : @"右侧区域";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table
    numberOfRowsInSection:(NSInteger)section { return 4; }
- (NSString *)tableView:(UITableView *)table
    titleForHeaderInSection:(NSInteger)section { return @"手势动作"; }
- (UITableViewCell *)tableView:(UITableView *)table
    cellForRowAtIndexPath:(NSIndexPath *)path {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSArray<NSString *> *titles = @[@"点击", @"长按", @"左滑", @"右滑"];
    NSArray<NSString *> *icons = @[@"check", @"progress", @"moveh", @"moveh"];
    NSArray<UIColor *> *colors = @[
        UIColor.systemOrangeColor, UIColor.systemIndigoColor,
        UIColor.systemPurpleColor, UIColor.systemPinkColor];
    NSInteger gesture = path.row;
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = titles[(NSUInteger)gesture];
    content.image = STSettingIconNamedTinted(icons[(NSUInteger)gesture],
        26.0, colors[(NSUInteger)gesture]);
    NSInteger action = STStatusBarSideAction([self side], gesture);
    content.secondaryText = STStatusBarActionTitles()[(NSUInteger)action];
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    NSInteger side = [self side];
    NSInteger gesture = path.row;
    NSArray<NSString *> *gestures = @[@"点击", @"长按", @"左滑", @"右滑"];
    NSString *title = [NSString stringWithFormat:@"%@%@",
        side == 0 ? @"左侧" : @"右侧", gestures[(NSUInteger)gesture]];
    CFStringRef key = STStatusBarSideActionKey(side, gesture);
    NSInteger current = STStatusBarSideAction(side, gesture);
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSString *> *titles = STStatusBarActionTitles();
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        NSString *item = i == current
            ? [@"✓ " stringByAppendingString:titles[(NSUInteger)i]]
            : titles[(NSUInteger)i];
        [alert addAction:[UIAlertAction actionWithTitle:item
            style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) {
                CFPreferencesSetAppValue(key,
                    (__bridge CFPropertyListRef)@(i), ST_DOMAIN);
                CFPreferencesAppSynchronize(ST_DOMAIN);
                STPost(ST_CHANGED);
                [table reloadData];
            }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    UITableViewCell *cell = [table cellForRowAtIndexPath:path];
    alert.popoverPresentationController.sourceView = cell ?: table;
    alert.popoverPresentationController.sourceRect =
        cell ? cell.bounds : table.bounds;
    [self presentViewController:alert animated:YES completion:nil];
}
@end
@implementation STStatusBarLeftController
- (NSInteger)side { return 0; }
@end
@implementation STStatusBarRightController
- (NSInteger)side { return 1; }
@end

// ------------------------------------------------ OCR / 翻译服务设置

static UITableViewCell *STServiceChoiceCell(NSString *title, BOOL checked,
                                            NSString *icon, UIColor *color,
                                            NSString *subtitle) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    if (subtitle.length) {
        content.secondaryText = subtitle;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.secondaryTextProperties.font =
            [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        content.secondaryTextProperties.numberOfLines = 1;
    }
    if (icon.length)
        content.image = STSettingIconNamedTinted(icon, 26.0, color);
    cell.contentConfiguration = content;
    cell.accessoryType = checked ? UITableViewCellAccessoryCheckmark
                                 : UITableViewCellAccessoryNone;
    return cell;
}

// 密钥隐藏状态按偏好键持久化到偏好域（<密钥键>.hidden）：
// 无记录（首次/重装偏好被清）默认隐藏（圆点、小眼睛关闭）；
// 用户点小眼睛显示后写显式 NO、再隐藏写 YES，重装/注销/
// 切换服务/深浅模式 reloadData 重建 cell 都按存值恢复，
// 记住用户选择，不再每次重装恢复明文常开。
static BOOL STSecretIsHidden(NSString *key) {
    if (!key.length) return YES;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *hiddenKey = [key stringByAppendingString:@".hidden"];
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(
        (__bridge CFStringRef)hiddenKey, ST_DOMAIN));
    if ([value isKindOfClass:[NSNumber class]])
        return [value boolValue];
    return YES; // 默认隐藏
}
static void STSecretSetHidden(NSString *key, BOOL hidden) {
    if (!key.length) return;
    NSString *hiddenKey = [key stringByAppendingString:@".hidden"];
    CFPreferencesSetAppValue((__bridge CFStringRef)hiddenKey,
        hidden ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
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
    STSecretSetHidden(key, field.secureTextEntry);
    [button setImage:[UIImage systemImageNamed:
        field.secureTextEntry ? @"eye.slash" : @"eye"]
            forState:UIControlStateNormal];
}
@end

// 密钥行：标题左、可见输入框右（原只有标题+箭头、点开弹窗才有框，
// 用户看不到账号/密码填哪）。语义色深浅都清晰，默认圆点隐藏，
// 小眼睛可切明文显示；显隐状态持久化，重装/重建 cell 后仍保持。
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
    BOOL hidden = STSecretIsHidden((__bridge NSString *)key);
    field.secureTextEntry = hidden; // 默认圆点隐藏；存过显示才明文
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
    // 小眼睛：默认隐藏（eye.slash），点按切显示（eye），再点隐藏；
    // 图标跟随持久化的隐藏状态，重装/测试刷新后保持用户选择。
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

// 文本行（AI服务地址/模型）：保存口径同密钥行（编辑结束
// 写入、清空删除）。hideable（中转站地址）同密钥行默认
// 圆点隐藏+小眼睛切明文、显隐按 <key>.hidden 持久化记住；
// 非 hideable（模型）明文、输入框更宽无小眼睛。
static UITableViewCell *STServiceTextCell(NSString *title, CFStringRef key,
                                          NSString *icon, UIColor *color,
                                          NSString *placeholder,
                                          UIKeyboardType keyboard,
                                          BOOL hideable) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    content.textProperties.color = UIColor.labelColor;
    content.image = STSettingIconNamedTinted(icon, 26.0, color);
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UITextField *field = [[UITextField alloc] init];
    field.tag = 7701;
    field.accessibilityIdentifier = (__bridge NSString *)key;
    field.text = STPrefString(key);
    field.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:placeholder
            attributes:@{NSForegroundColorAttributeName:
                             UIColor.secondaryLabelColor}];
    field.textColor = UIColor.labelColor;
    field.backgroundColor = UIColor.secondarySystemFillColor;
    field.layer.cornerRadius = 8;
    field.font = [UIFont systemFontOfSize:14];
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.keyboardType = keyboard;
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
    if (!hideable) {
        [NSLayoutConstraint activateConstraints:@[
            [field.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor
                                               constant:-12],
            [field.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [field.widthAnchor constraintEqualToAnchor:cell.contentView.widthAnchor
                                            multiplier:0.52],
            [field.heightAnchor constraintEqualToConstant:36],
        ]];
        return cell;
    }
    BOOL hidden = STSecretIsHidden((__bridge NSString *)key);
    field.secureTextEntry = hidden; // 默认圆点隐藏；存过显示才明文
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

// 获取API行：每个密钥组填写行正下方一行，点按跳对应开放平台
// 注册开通拿密钥，免得用户自己找入口。四组共用一样式/跳转。
static UITableViewCell *STGetAPICell(void) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = @"获取API";
    content.textProperties.color = UIColor.systemBlueColor;
    content.image = STSettingIconNamedTinted(@"key", 26.0,
                                             UIColor.systemPurpleColor);
    cell.contentConfiguration = content;
    cell.accessoryView = STDisclosureAccessoryView();
    return cell;
}
static void STOpenGetAPIURL(UIViewController *owner, NSString *name,
                            NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    __weak UIViewController *weakOwner = owner;
    [UIApplication.sharedApplication openURL:url options:@{}
        completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"获取API"
                message:[NSString stringWithFormat:
                    @"未能打开浏览器。\n%@：%@", name, urlString]
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"复制链接"
                style:UIAlertActionStyleDefault
                handler:^(__unused UIAlertAction *action) {
                UIPasteboard.generalPasteboard.string = urlString;
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleCancel handler:nil]];
            [weakOwner presentViewController:alert animated:YES
                                  completion:nil];
        });
    }];
}

// 教程行：百度翻译「注册教程」/百度 OCR「获取教程」，都在各自
// 获取API行正下方，点按进同一套长图查看页。
static UITableViewCell *STBaiduTutorialCell(NSString *title) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = title;
    content.textProperties.color = UIColor.systemBlueColor;
    content.image = STSettingIconNamedTinted(@"book", 26.0,
                                             UIColor.systemOrangeColor);
    cell.contentConfiguration = content;
    cell.accessoryView = STDisclosureAccessoryView();
    cell.accessibilityHint = @"点击查看";
    return cell;
}

// 教程图放素材根「服务注册教程」夹（夕熙定），方便同名换图：
// 默认图只随设置包资源发布一份（打包时由 Settings/*.b64 解码，
// 不再 base64 嵌进双架构二进制撑包），postinst 安装时已补一份
// 到素材夹；这里打开教程时再兜底补缺失——只补缺失、绝不覆盖
// 用户已替换的图，删掉某张再打开即自动恢复默认图。
// 说明正文与 postinst 里那份必须逐字一致，改一处同步另一处。
static void STEnsureServiceTutorialGuide(void) {
    NSString *path = [STServiceTutorialFolder()
        stringByAppendingPathComponent:@"00-说明.txt"];
    NSString *text =
        @"ScreenshotTools · 服务注册教程说明\n"
        @"\n"
        @"本文件夹放服务注册/获取教程长图，设置里点「注册教程」「获取教程」时读取这里的图片：\n"
        @"百度翻译注册教程.jpg\n"
        @"百度OCR获取教程.jpg\n"
        @"\n"
        @"想换图：用自己的图片同名覆盖对应文件即可（JPG/PNG 内容都可以，文件名不要改），重新打开教程生效。\n"
        @"想恢复默认：删掉对应图片，再打开一次教程，插件会自动补回默认图。\n"
        @"图片打不开时先检查文件权限是否为 644、所有者是否为 mobile。\n";
    NSData *expected = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSData *current = [NSData dataWithContentsOfFile:path];
    if (![current isEqualToData:expected] &&
        [expected writeToFile:path atomically:YES])
        chmod(path.fileSystemRepresentation, 0644);
}
static UIImage *STServiceTutorialImage(NSString *fileName) {
    // 不做静态缓存：长图解码后约 16–29MB，退出查看页即释放，
    // 下次进入重新读图（数百 KB JPEG 解码很快）。
    STEnsureAssetFolders();
    STEnsureServiceTutorialGuide();
    NSString *path = [STServiceTutorialFolder()
        stringByAppendingPathComponent:fileName];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:path]) {
        NSBundle *bundle = [NSBundle bundleForClass:
            NSClassFromString(@"STBaiduTutorialController")];
        NSString *bundled = [bundle
            pathForResource:fileName.stringByDeletingPathExtension
                     ofType:fileName.pathExtension];
        if (bundled.length &&
            [fm copyItemAtPath:bundled toPath:path error:nil])
            chmod(path.fileSystemRepresentation, 0644);
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data.length ? [UIImage imageWithData:data] : nil;
}

@implementation STBaiduTutorialController {
    UIScrollView *_scrollView;
    UIView *_contentView;
    NSMutableArray<UIImageView *> *_stripViews;
    NSMutableArray<NSValue *> *_stripRects; // 原图像素坐标
    CGSize _imageSize;
    CGFloat _lastLayoutWidth;
}
- (NSString *)tutorialTitle { return @"注册教程"; }
- (UIImage *)tutorialImage {
    return STServiceTutorialImage(@"百度翻译注册教程.jpg");
}
- (NSString *)tutorialAccessibilityLabel {
    return @"百度翻译注册教程长图";
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self tutorialTitle];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.delegate = self;
    _scrollView.minimumZoomScale = 1.0;
    _scrollView.maximumZoomScale = 4.0;
    _scrollView.bouncesZoom = YES;
    _scrollView.showsVerticalScrollIndicator = YES;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.contentInsetAdjustmentBehavior =
        UIScrollViewContentInsetAdjustmentNever;
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor
            constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [_scrollView.bottomAnchor
            constraintEqualToAnchor:self.view.bottomAnchor],
        [_scrollView.leadingAnchor
            constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor
            constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [_scrollView addGestureRecognizer:doubleTap];

    UIImage *image = [self tutorialImage];
    if (!image.CGImage) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = @"教程图片加载失败\n请检查素材「服务注册教程」夹里的同名图片，"
                     @"删掉后重新打开教程可恢复默认图";
        label.numberOfLines = 0;
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = UIColor.secondaryLabelColor;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:label];
        [NSLayoutConstraint activateConstraints:@[
            [label.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [label.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        ]];
        return;
    }
    _imageSize = CGSizeMake(CGImageGetWidth(image.CGImage),
                            CGImageGetHeight(image.CGImage));
    _contentView = [UIView new];
    _contentView.backgroundColor = UIColor.whiteColor;
    _contentView.isAccessibilityElement = YES;
    _contentView.accessibilityLabel = [self tutorialAccessibilityLabel];
    [_scrollView addSubview:_contentView];
    // 长图切成横条分片绘制：整图一个 UIImageView 高约 3500pt，
    // 图层后备过大易空白/吃内存；分片子图共享原图数据不复制像素。
    _stripViews = [NSMutableArray array];
    _stripRects = [NSMutableArray array];
    CGFloat stripHeight = 1024.0;
    for (CGFloat y = 0; y < _imageSize.height; y += stripHeight) {
        CGFloat height = MIN(stripHeight, _imageSize.height - y);
        CGRect rect = CGRectMake(0, y, _imageSize.width, height);
        CGImageRef strip = CGImageCreateWithImageInRect(image.CGImage, rect);
        if (!strip) continue;
        UIImageView *stripView = [[UIImageView alloc]
            initWithImage:[UIImage imageWithCGImage:strip]];
        CGImageRelease(strip);
        stripView.contentMode = UIViewContentModeScaleToFill;
        [_contentView addSubview:stripView];
        [_stripViews addObject:stripView];
        [_stripRects addObject:[NSValue valueWithCGRect:rect]];
    }
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = CGRectGetWidth(_scrollView.bounds);
    if (width <= 0 || !_contentView || width == _lastLayoutWidth) return;
    // 旋转/尺寸变化时保留当前阅读位置比例，缩放回 1 倍适配宽度。
    CGFloat ratio = 0;
    if (_lastLayoutWidth > 0 && _scrollView.contentSize.height > 0)
        ratio = _scrollView.contentOffset.y /
                _scrollView.contentSize.height;
    _lastLayoutWidth = width;
    CGFloat scale = width / _imageSize.width;
    CGFloat height = _imageSize.height * scale;
    _scrollView.zoomScale = 1.0;
    _contentView.frame = CGRectMake(0, 0, width, height);
    for (NSUInteger i = 0; i < _stripViews.count; i++) {
        CGRect pixelRect = _stripRects[i].CGRectValue;
        CGFloat top = floor(CGRectGetMinY(pixelRect) * scale);
        CGFloat bottom = ceil(CGRectGetMaxY(pixelRect) * scale);
        _stripViews[i].frame =
            CGRectMake(0, top, width, bottom - top);
    }
    _scrollView.contentSize = CGSizeMake(width, height);
    if (ratio > 0)
        _scrollView.contentOffset =
            CGPointMake(0, MIN(ratio * height,
                               MAX(0, height -
                                   CGRectGetHeight(_scrollView.bounds))));
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _contentView;
}
- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    if (!_contentView) return;
    if (_scrollView.zoomScale > 1.01) {
        [_scrollView setZoomScale:1.0 animated:YES];
        return;
    }
    CGPoint point = [tap locationInView:_contentView];
    CGFloat target = 2.5;
    CGSize size = CGSizeMake(CGRectGetWidth(_scrollView.bounds) / target,
                             CGRectGetHeight(_scrollView.bounds) / target);
    CGRect rect = CGRectMake(point.x - size.width / 2,
                             point.y - size.height / 2,
                             size.width, size.height);
    [_scrollView zoomToRect:rect animated:YES];
}
@end

@implementation STBaiduOCRTutorialController
- (NSString *)tutorialTitle { return @"获取教程"; }
- (UIImage *)tutorialImage {
    return STServiceTutorialImage(@"百度OCR获取教程.jpg");
}
- (NSString *)tutorialAccessibilityLabel {
    return @"百度 OCR 获取教程长图";
}
@end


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

static UITableViewCell *STServiceActionCell(NSString *title,
                                            NSString *runningTitle,
                                            BOOL running) {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = running ? runningTitle : title;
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

static UITableViewCell *STServiceTestCell(NSString *title, BOOL running) {
    return STServiceActionCell(title, @"测试中…", running);
}

@implementation STOCRSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"OCR服务";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.filterSpacesSwitch = [UISwitch new];
    self.filterSpacesSwitch.accessibilityLabel = @"自动过滤空格";
    [self.filterSpacesSwitch addTarget:self action:@selector(filterSpacesChanged:)
                      forControlEvents:UIControlEventValueChanged];
    self.autoCopySwitch = [UISwitch new];
    self.autoCopySwitch.accessibilityLabel = @"识别自动复制";
    [self.autoCopySwitch addTarget:self action:@selector(autoCopyChanged:)
                  forControlEvents:UIControlEventValueChanged];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    CFPreferencesAppSynchronize(ST_DOMAIN);
    self.filterSpacesSwitch.on = STOCRFilterSpacesEnabled();
    self.autoCopySwitch.on = STOCRAutoCopyEnabled();
}
- (void)filterSpacesChanged:(UISwitch *)sender {
    CFPreferencesSetAppValue(ST_OCR_FILTER_SPACES_KEY,
        sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)autoCopyChanged:(UISwitch *)sender {
    CFPreferencesSetAppValue(ST_OCR_AUTO_COPY_KEY,
        sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 4; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return (NSInteger)STOCRServiceTitles().count + 2;
        case 1: return 1;
        case 2: return 4; // 百度 OCR：密钥两行 + 获取API + 获取教程
        default: return 3; // 腾讯 OCR：密钥两行 + 获取API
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
            if (path.row >= (NSInteger)STOCRServiceTitles().count) {
                // 服务列表下两行开关：自动过滤空格 / 识别自动
                // 复制（开时 OCR 识别完直接复制、不弹卡片，
                // 翻译弹卡片不受影响，夕熙定）。
                BOOL autoCopy =
                    path.row > (NSInteger)STOCRServiceTitles().count;
                UITableViewCell *cell = [[UITableViewCell alloc]
                    initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
                UIListContentConfiguration *content = [cell defaultContentConfiguration];
                content.text = autoCopy ? @"识别自动复制" : @"自动过滤空格";
                content.image = STSettingIconNamedTinted(
                    autoCopy ? @"copy" : @"ocr", 26.0,
                    autoCopy ? UIColor.systemBlueColor
                             : UIColor.systemIndigoColor);
                cell.contentConfiguration = content;
                cell.accessoryView = autoCopy ? self.autoCopySwitch
                                              : self.filterSpacesSwitch;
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
                                       colors[(NSUInteger)path.row], nil);
        }
        case 2:
            if (path.row == 2) return STGetAPICell();
            if (path.row == 3) return STBaiduTutorialCell(@"获取教程");
            return path.row == 0
                ? STServiceSecretCell(@"API Key", ST_OCR_BAIDU_API_KEY)
                : STServiceSecretCell(@"Secret Key", ST_OCR_BAIDU_SECRET_KEY);
        case 1:
            return STServiceTestCell(@"运行识别测试", self.testRunning);
        default:
            if (path.row == 2) return STGetAPICell();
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
                // 回退说明不许吞：百度/腾讯没填密钥或失败回退
                // 系统 Vision 时 message 带原因，测试成功也明说，
                // 免得看着像云端没密钥也能识别（夕熙定回退要
                // 给说明）。真走选的服务时 message 为 nil 不变。
                STShowTestAlert(strong, @"祝你天天开心",
                                message.length ? message : nil,
                                @"识别成功");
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
            if (path.row == 2) {
                if (path.section == 2)
                    STOpenGetAPIURL(self, @"百度智能云文字识别",
                        @"https://cloud.baidu.com/product/ocr");
                else
                    STOpenGetAPIURL(self, @"腾讯云文字识别",
                        @"https://cloud.tencent.com/product/ocr");
                return;
            }
            if (path.section == 2 && path.row == 3) {
                STBaiduOCRTutorialController *tutorial =
                    [STBaiduOCRTutorialController new];
                [self.navigationController pushViewController:tutorial
                                                     animated:YES];
                return;
            }
            STFocusSecretField(table, path);
            return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// 翻译服务显示顺序：百度翻译/有道翻译（密钥）/DeepL（免API）
// /Google（免API）/有道翻译（免API）/Apple Translate（弹窗）
// /Apple Translate（原生）。枚举值不变（腾讯 6 已删占位
// 不出行），只改行序映射。
static NSInteger STTranslateServiceForRow(NSInteger row) {
    static const NSInteger order[] = {
        STTranslateServiceBaidu,
        STTranslateServiceYoudao, STTranslateServiceDeepL,
        STTranslateServiceGoogle, STTranslateServiceYoudaoFree,
        STTranslateServiceSystem, STTranslateServiceAppleNative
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
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 6; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        // 服务列表删「关闭」（枚举 0）与腾讯（占位 6），共七行，
        // 行号经 STTranslateServiceForRow 映射。
        case 0: return (NSInteger)STTranslateServiceTitles().count - 2;
        case 1: return 1;
        case 2: return 1; // 目标语言只一行显示当前语言，点按弹窗选
        case 3: return 4; // 百度翻译：APP ID/密钥/获取API/注册教程
        case 4: return 3; // 有道翻译：appKey/appSecret/获取API
        case 5: return 1; // SILEO/SAILY 长按描述翻译开关
        default: return 2;
    }
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"翻译服务";
        case 1: return @"翻译测试";
        case 2: return @"目标语言";
        case 3: return @"百度翻译密钥";
        case 4: return @"有道翻译密钥";
        case 5: return @"SILEO/SAILY";
        default: return @"有道翻译密钥";
    }
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case 0: {
            // 显示顺序百度/有道/DeepL/Google/有道免API/弹窗/原生，
            // 图标颜色跟服务走不跟行走（下标 service-1，6 为已删
            // 腾讯占位、数组留位对齐不显示）。
            NSInteger service = STTranslateServiceForRow(path.row);
            NSArray<NSString *> *icons = @[@"translate", @"book",
                                           @"cloud", @"translate", @"translate",
                                           @"translate", @"book", @"translate"];
            NSArray<UIColor *> *colors = @[UIColor.systemBlueColor,
                                           UIColor.systemPinkColor,
                                           UIColor.systemOrangeColor,
                                           UIColor.systemGreenColor,
                                           UIColor.systemTealColor,
                                           UIColor.systemIndigoColor,
                                           UIColor.systemRedColor,
                                           UIColor.systemGreenColor];
            NSString *subtitle = nil;
            if (service == STTranslateServiceGoogle)
                subtitle = @"国内可能需要代理网络";
            else if (service == STTranslateServiceYoudaoFree)
                subtitle = @"接口随时可能变化失效";
            return STServiceChoiceCell(STTranslateServiceTitles()[(NSUInteger)service],
                                       service == STTranslateServiceValue(),
                                       icons[(NSUInteger)(service - 1)],
                                       colors[(NSUInteger)(service - 1)],
                                       subtitle);
        }
        case 1:
            return STServiceTestCell(@"运行翻译测试", self.testRunning);
        case 2: {
            // 目标语言单行：只显示当前语言 + 箭头，点按弹窗列表选
            // 自动中英（默认）+ 19 种固定语言，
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
        case 3: {
            if (path.row == 2) return STGetAPICell();
            if (path.row == 3) return STBaiduTutorialCell(@"注册教程");
            return path.row == 0
                ? STServiceSecretCell(@"APP ID", ST_TRANSLATE_BAIDU_APP_ID_KEY)
                : STServiceSecretCell(@"密钥", ST_TRANSLATE_BAIDU_SECRET_KEY);
        }
        case 5: {
            // Sileo/Saily 长按描述翻译（夕熙 2027-01-02 恢复）：
            // 长按插件描述/更新日志，译文用 OCR 同款卡片显示，
            // 走上方已选翻译服务、回退明说。默认开，关掉立即
            // 失效（宿主触发前现读偏好域），总开关关也不触发。
            UITableViewCell *cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleDefault
              reuseIdentifier:nil];
            UIListContentConfiguration *content =
                [cell defaultContentConfiguration];
            content.text = @"长按描述翻译";
            content.image = STSettingIconNamedTinted(
                @"translate", 26.0, UIColor.systemTealColor);
            cell.contentConfiguration = content;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *toggle = [UISwitch new];
            toggle.on = STSileoSailyTranslateEnabled();
            toggle.accessibilityLabel = @"长按描述翻译";
            [toggle addTarget:self
                       action:@selector(sileoSailySwitchChanged:)
             forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        }
        default:
            if (path.row == 2) return STGetAPICell();
            return path.row == 0
                ? STServiceSecretCell(@"appKey", ST_TRANSLATE_YOUDAO_APP_KEY)
                : STServiceSecretCell(@"appSecret", ST_TRANSLATE_YOUDAO_APP_SECRET_KEY);
    }
}
- (void)sileoSailySwitchChanged:(UISwitch *)sender {
    CFPreferencesSetAppValue(ST_SILEO_SAILY_TRANSLATE_KEY,
        sender.on ? kCFBooleanTrue : kCFBooleanFalse, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    __weak typeof(self) weakSelf = self;
    if (path.section == 1) {
        if (self.testRunning) return;
        NSString *sample = @"Wish you happiness every day";
        if (STTranslateServiceValue() == STTranslateServiceSystem) {
            // 系统翻译走系统弹窗（不回传译文）：测试就是把
            // 样例递给系统弹窗，弹窗里出译文即通；不弹
            // 成功/失败框冒充结果，弹窗没打开才明说失败。
            if (!STPresentSystemTranslationPopup(sample, self.view))
                STShowTestAlert(self, @"翻译失败",
                    @"Apple Translate（弹窗）打开失败", @"确定");
            return;
        }
        self.testRunning = YES;
        [table reloadData];
        // 测试不吃失败缓存：每次真试所选服务并报错。
        STTranslateTextForTest(sample, ^(NSString *translated, NSString *errorMessage) {
            STTranslateSettingsController *strong = weakSelf;
            if (!strong) return;
            strong.testRunning = NO;
            [strong.tableView reloadData];
            if (translated.length) {
                // 兜底成功时把所选服务失败原因一并显示，不掩盖。
                NSString *message = errorMessage.length
                    ? [NSString stringWithFormat:@"%@\n（%@）",
                       translated, errorMessage]
                    : translated;
                STShowTestAlert(strong, nil, message, @"翻译成功");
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
            // 点按目标语言行 → 弹窗列表选自动中英（默认，第一项）
            // + 19 种固定语言，当前语言带 ✓。
            UIAlertController *sheet = [UIAlertController
                alertControllerWithTitle:@"目标语言"
                message:nil
                preferredStyle:UIAlertControllerStyleActionSheet];
            NSArray<NSString *> *titles = STTranslateTargetTitles();
            NSInteger current = STTranslateTargetValue();
            for (NSNumber *value in STTranslateTargetDisplayOrder()) {
                NSInteger i = value.integerValue;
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
        case 3:
            if (path.row == 2) {
                STOpenGetAPIURL(self, @"百度翻译开放平台",
                    @"https://fanyi-api.baidu.com/");
                return;
            }
            if (path.row == 3) {
                STBaiduTutorialController *tutorial =
                    [STBaiduTutorialController new];
                [self.navigationController pushViewController:tutorial
                                                     animated:YES];
                return;
            }
            STFocusSecretField(table, path);
            return;
        case 4:
            if (path.row == 2) {
                STOpenGetAPIURL(self, @"有道智云",
                    @"https://ai.youdao.com/");
                return;
            }
            STFocusSecretField(table, path);
            return;
        case 5:
            return; // 开关行，点行不动作
        default:
            STFocusSecretField(table, path);
            return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

// ------------------------------------------------ AI中转站服务
// 地址/密钥/模型手填，模型也可点「获取模型」自动拉中转站
// /v1/models 列表点选；运行测试发一句纯文本验证通不通。
@implementation STAISettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"AI中转站服务";
    STAIPrewarmConnection(); // 进页预热，获取模型/运行测试免现连
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 3; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 3; // 地址/密钥/模型
        case 1: return 1 + (NSInteger)self.models.count; // 获取模型 + 列表
        default: return 1; // 运行测试
    }
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"中转站";
        case 1: return @"模型列表";
        default: return @"AI测试";
    }
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return @"地址填中转站根地址或带 /v1 均可。框选图与问题会发到该地址。";
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case 0:
            if (path.row == 0)
                return STServiceTextCell(@"地址", ST_AI_BASE_URL_KEY,
                    @"url", UIColor.systemOrangeColor,
                    @"https://中转站地址", UIKeyboardTypeURL, YES);
            if (path.row == 1)
                return STServiceSecretCell(@"密钥", ST_AI_API_KEY_KEY);
            return STServiceTextCell(@"模型", ST_AI_MODEL_KEY,
                @"magic", UIColor.systemPurpleColor,
                @"点此填写或下方获取", UIKeyboardTypeDefault, NO);
        case 1: {
            if (path.row == 0)
                return STServiceActionCell(@"获取模型", @"获取中…", self.modelsLoading);
            NSString *model = self.models[(NSUInteger)path.row - 1];
            return STServiceChoiceCell(model,
                [model isEqualToString:STAIModel()],
                @"magic", UIColor.systemPurpleColor, nil);
        }
        default:
            return STServiceTestCell(@"运行测试", self.testRunning);
    }
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    // 点行先收键盘，免地址/密钥/模型编辑未落盘就拉模型/测试。
    [self.view endEditing:YES];
    __weak typeof(self) weakSelf = self;
    if (path.section == 0) {
        STFocusSecretField(table, path);
        return;
    }
    if (path.section == 1 && path.row > 0) {
        NSString *model = self.models[(NSUInteger)path.row - 1];
        CFPreferencesSetAppValue(ST_AI_MODEL_KEY,
            (__bridge CFPropertyListRef)model, ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        STPost(ST_CHANGED);
        [table reloadData];
        return;
    }
    if (path.section == 1) {
        if (self.modelsLoading) return;
        self.modelsLoading = YES;
        [table reloadData];
        STAIFetchModels(^(NSArray<NSString *> *models,
                          NSString *errorMessage) {
            STAISettingsController *strong = weakSelf;
            if (!strong) return;
            strong.modelsLoading = NO;
            if (models.count) strong.models = models;
            [strong.tableView reloadData];
            if (!models.count)
                STShowTestAlert(strong, @"获取模型失败",
                    errorMessage.length ? errorMessage : @"未返回模型列表",
                    @"确定");
        });
        return;
    }
    // 运行测试：纯文本一句流式收完，成功显示回复、失败明说原因。
    if (self.testRunning) return;
    self.testRunning = YES;
    [table reloadData];
    NSMutableString *reply = [NSMutableString string];
    STAIChatStream(@[STAIUserMessage(@"你好，请用一句话回复。", nil)],
        ^(NSString *delta) { [reply appendString:delta]; },
        ^(NSString *errorMessage) {
            STAISettingsController *strong = weakSelf;
            if (!strong) return;
            strong.testRunning = NO;
            [strong.tableView reloadData];
            if (reply.length)
                STShowTestAlert(strong, nil, reply, @"测试成功");
            else
                STShowTestAlert(strong, @"测试失败",
                    errorMessage.length ? errorMessage : @"未返回回复",
                    @"确定");
        });
}
@end

// ------------------------------------------------ URL服务（套壳/编辑/历史/翻译/标准模式/即时模式/冻结模式）
@implementation STURLLinksSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"URL服务";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.urlSwitch = [self makeSwitch:@"URL套壳"];
    self.urlEditSwitch = [self makeSwitch:@"URL编辑"];
    self.urlHistorySwitch = [self makeSwitch:@"URL历史"];
    self.urlTranslateSwitch = [self makeSwitch:@"URL翻译"];
    self.urlStandardSwitch = [self makeSwitch:@"URL标准模式"];
    self.urlInstantSwitch = [self makeSwitch:@"URL即时模式"];
    self.urlFreezeSwitch = [self makeSwitch:@"URL冻结模式"];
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
    self.urlStandardSwitch.on = STFlag(ST_URL_STANDARD_KEY, NO);
    self.urlInstantSwitch.on = STFlag(ST_URL_INSTANT_KEY, NO);
    self.urlFreezeSwitch.on = STFlag(ST_URL_FREEZE_KEY, NO);
}
- (void)toggleChanged:(UISwitch *)sender {
    CFStringRef key = sender == self.urlFreezeSwitch ? ST_URL_FREEZE_KEY
        : sender == self.urlInstantSwitch ? ST_URL_INSTANT_KEY
        : sender == self.urlStandardSwitch ? ST_URL_STANDARD_KEY
        : sender == self.urlTranslateSwitch ? ST_URL_TRANSLATE_KEY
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
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return 7;
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 0) {
        NSInteger mode = path.row; // 0套壳 1编辑 2历史 3翻译 4标准 5即时 6冻结
        CFStringRef enableKey = mode == 6 ? ST_URL_FREEZE_KEY
            : mode == 5 ? ST_URL_INSTANT_KEY
            : mode == 4 ? ST_URL_STANDARD_KEY
            : mode == 3 ? ST_URL_TRANSLATE_KEY
            : mode == 2 ? ST_URL_HISTORY_KEY
            : mode == 1 ? ST_URL_EDIT_KEY : ST_URL_FRAME_KEY;
        BOOL on = STFlag(enableKey, NO);
        content.text = mode == 6 ? @"URL冻结模式"
            : mode == 5 ? @"URL即时模式"
            : mode == 4 ? @"URL标准模式"
            : mode == 3 ? @"URL翻译"
            : mode == 2 ? @"URL历史"
            : mode == 1 ? @"URL编辑" : @"URL套壳";
        content.image = STSettingIconNamedTinted(@"url", 26.0,
            mode == 6 ? UIColor.systemCyanColor
            : mode == 5 ? UIColor.systemYellowColor
            : mode == 4 ? UIColor.systemGreenColor
            : mode == 3 ? UIColor.systemTealColor
            : mode == 2 ? UIColor.systemPurpleColor
            : mode == 1 ? UIColor.systemOrangeColor : UIColor.systemBlueColor);
        content.textProperties.numberOfLines = 1;
        if (on) {
            // 链接本体展示在行右边（开关左侧），不带「链接」二字；
            // 长链接中间截断，点行身进编辑看/改完整链接。
            content.secondaryText = mode == 6 ? STURLFreezeLink()
                : mode == 5 ? STURLInstantLink()
                : mode == 4 ? STURLStandardLink()
                : mode == 3 ? STURLTranslateLink()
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
        cell.accessoryView = mode == 6 ? self.urlFreezeSwitch
            : mode == 5 ? self.urlInstantSwitch
            : mode == 4 ? self.urlStandardSwitch
            : mode == 3 ? self.urlTranslateSwitch
            : mode == 2 ? self.urlHistorySwitch
            : mode == 1 ? self.urlEditSwitch : self.urlSwitch;
        cell.selectionStyle = on ? UITableViewCellSelectionStyleDefault
                                 : UITableViewCellSelectionStyleNone;
        cell.accessibilityHint = on ? @"点按修改链接" : nil;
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
        else if (path.row == 4 && STFlag(ST_URL_STANDARD_KEY, NO))
            [self editURLLinkForKey:ST_URL_STANDARD_LINK_KEY mode:4];
        else if (path.row == 5 && STFlag(ST_URL_INSTANT_KEY, NO))
            [self editURLLinkForKey:ST_URL_INSTANT_LINK_KEY mode:5];
        else if (path.row == 6 && STFlag(ST_URL_FREEZE_KEY, NO))
            [self editURLLinkForKey:ST_URL_FREEZE_LINK_KEY mode:6];
        return;
    }
}
- (void)editURLLinkForKey:(CFStringRef)key mode:(NSInteger)mode {
    NSString *defaultLink = mode == 6 ? @"ntonia://djms"
        : mode == 5 ? @"ntonia://jsms"
        : mode == 4 ? @"ntonia://bzms"
        : mode == 3 ? @"ntonia://fy"
        : mode == 2 ? @"ntonia://ls"
        : mode == 1 ? @"ntonia://bj" : @"ntonia://tk";
    NSString *title = mode == 6 ? @"URL冻结模式链接"
        : mode == 5 ? @"URL即时模式链接"
        : mode == 4 ? @"URL标准模式链接"
        : mode == 3 ? @"URL翻译链接"
        : mode == 2 ? @"URL历史链接"
        : mode == 1 ? @"URL编辑链接" : @"URL套壳链接";
    NSString *hint = mode == 6
        ? @"打开这个链接会直接进入冻结模式框选（定格当前画面拉框）。默认 ntonia://djms；可清空恢复默认，也可自定义任意链接（如 xxx://freeze）。"
        : mode == 5
        ? @"打开这个链接会直接进入即时模式框选（拉框松手即贴图）。默认 ntonia://jsms；可清空恢复默认，也可自定义任意链接（如 xxx://instant）。"
        : mode == 4
        ? @"打开这个链接会直接进入标准模式框选（实时画面拉框）。默认 ntonia://bzms；可清空恢复默认，也可自定义任意链接（如 xxx://standard）。"
        : mode == 3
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
            // 不能与另外六条链接相同（否则无法区分套壳/编辑/历史/翻译/标准/即时/冻结）
            CFStringRef otherKeys[] = {ST_URL_FRAME_LINK_KEY,
                ST_URL_EDIT_LINK_KEY, ST_URL_HISTORY_LINK_KEY,
                ST_URL_TRANSLATE_LINK_KEY, ST_URL_STANDARD_LINK_KEY,
                ST_URL_INSTANT_LINK_KEY, ST_URL_FREEZE_LINK_KEY};
            NSString *otherDefaults[] = {@"ntonia://tk", @"ntonia://bj",
                @"ntonia://ls", @"ntonia://fy", @"ntonia://bzms",
                @"ntonia://jsms", @"ntonia://djms"};
            for (NSInteger i = 0; i < 7; i++) {
                if (i == mode) continue;
                id otherStored = CFBridgingRelease(
                    CFPreferencesCopyAppValue(otherKeys[i], ST_DOMAIN));
                NSString *otherLink = [otherStored isKindOfClass:NSString.class]
                    && [(NSString *)otherStored length]
                    ? otherStored : otherDefaults[i];
                if ([text.lowercaseString
                        isEqualToString:[otherLink lowercaseString]]) {
                    [weakSelf showMessage:@"这条链接和另一条（URL套壳/URL编辑/URL历史/URL翻译/URL标准模式/URL即时模式/URL冻结模式）相同了，请换一个。"];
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
          @[@"翻译（键盘侠）", @"aitranslate"], @[@"截图（键盘侠）", @"kbshot"],
          @[@"AI", @"ai"], @[@"录屏", @"record"]],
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
        return @"点任意行从相册或文件选图更换图标，PNG/JPG 均可，透明 PNG 效果最好。同名功能在各界面共用一张图，改一处同步。";
    return nil;
}
- (UIImage *)defaultIconForKey:(NSString *)key section:(NSInteger)section {
    if (section == 3) {
        UIImage *icon = STIconNamedSized(key, 26.0);
        return [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    NSString *settingIcon = [key isEqualToString:@"longshot"] ? @"long"
        : [key isEqualToString:@"link"] ? @"url"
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
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件选择图片"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        STCustomIconSettingsController *strong = weakSelf;
        if (!strong) return;
        strong.pendingIconKey = key;
        STPresentCustomIconFilePicker(strong);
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
- (void)documentPicker:(UIDocumentPickerViewController *)picker
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSString *key = self.pendingIconKey;
    self.pendingIconKey = nil;
    if (!urls.count || !key.length) return;
    if (STSaveCustomIconFromFileURL(key, urls.firstObject)) {
        STPost(ST_CHANGED);
        [self.tableView reloadData];
    } else {
        STShowCustomIconFileError(self);
    }
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.pendingIconKey = nil;
}
@end
