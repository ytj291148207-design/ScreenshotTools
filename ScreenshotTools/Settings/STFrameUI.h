#import "../STFrame.h"
#import "../FrameDocument.h"
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

// 与 GameCard 同款父子级：设置页全是 PSListController，
// 父页 specifier 的 detail 指向子页类，Preferences 认这条
// 链，回桌面重开设置不把栈重置回插件首页。手动 push 的
// 孙级页（套壳素材/长截图素材/水印素材）走这里：先给子页
// 挂上 detail 指向自身类的 specifier 再 push，与系统
// detail push 的挂法一致，不再是无父级的裸 push。
static inline void STPushSettingsChild(UIViewController *parent,
                                       UIViewController *child,
                                       NSString *title) {
    if ([child respondsToSelector:@selector(setSpecifier:)]) {
        PSSpecifier *specifier = [PSSpecifier
            preferenceSpecifierNamed:title
                              target:parent
                                 set:NULL
                                 get:NULL
                              detail:child.class
                                cell:PSLinkCell
                                edit:Nil];
        // 同首页 link 行：补 bundle，子页 PSListController
        // 按 bundle 找 plist 时不至于找不到包闪退。
        [specifier setProperty:@"ScreenshotToolsSettings" forKey:@"bundle"];
        [(id)child setSpecifier:specifier];
    }
    if ([child respondsToSelector:@selector(setParentController:)])
        [(id)child setParentController:(id)parent];
    [parent.navigationController pushViewController:child animated:YES];
}

// 设置素材页长按放大预览（套壳素材/长截图素材共用，实现在
// FrameLibrary.m）：苹果原生上下文菜单式过渡——背景毛玻璃
// 变暗、素材从行内缩略图位置弹簧放大到屏幕中央单开展示、
// 底部素材名；松手（或点预览任意处）逆动画缩回关闭。
// 只看不选：不切换当前套壳、不改列表位置，短按选择不变。
// loader 在后台队列执行并返回原图（不拿缩略图硬拉），
// 松手已关时迟到结果按代次作废。host 传 view.window。
FOUNDATION_EXPORT void STShowSettingsFrameMaterialPreview(
    UIView *host, CGRect sourceRect, UIImage *thumbnail,
    NSString *name, UIImage * (^loader)(void));
FOUNDATION_EXPORT void STHideSettingsFrameMaterialPreview(BOOL animated);
// 行内缩略图在 host 坐标系的位置（预览放大起点/缩回终点）。
FOUNDATION_EXPORT CGRect STSettingsFramePreviewSourceRect(
    UITableViewCell *cell, UIView *host);
// 摘掉长按竞争者（保留 keepGesture 本页预览手势）：设置
// 子页 specifiers 为空，系统长按落到 PSListController 按
// indexPath 查空数组越界闪退（同动作/底部/编辑工具改名页
// 口径）。2027-01-02 07:22 Preferences .ips 证明只摘
// table 本身不够：手势 action 直接进第三方 QuickPrefs.dylib
// 再转发 doesNotRecognizeSelector 崩，挂点不在 table 上，
// 而在 cell/contentView 子树、或本页出现之后才被后挂。
// 故摘除范围扩到整棵子树（table→cell→contentView/accessory
// 全部后代）：上下文菜单/拖放交互 + 一切非本页
// UILongPressGestureRecognizer（含子类）。只摘长按类，
// 短按选用（tap/选中）、右滑删除与滚动（pan）不碰，
// ⓘ 是 UIButton 的 touchUpInside 也不受影响。
// STStripSettingsViewLongPressCompetitors 给 willDisplayCell
// 单摘一格用（新格子滚动/reload 后才出生，出现时摘不到）；
// 表格版另关 dragInteractionEnabled。每次出现
// （viewWillAppear/viewDidAppear）+ 延迟一拍都要重摘，
// 父类/第三方可能在自己的出现、layout 流程里重新挂回。
// 2027-01-03 口味调节页长按闪退后扩到全部设置界面：
// STSettingsTableController 基类统一整表+逐格摘，首页、
// 图标炫光页、选择套壳弹窗另行摘；本页自有长按打
// stKeep: 名标记保留（素材预览/改名/≡ 排序），文本框
// 子树整棵跳过保长按粘贴。
FOUNDATION_EXPORT void STStripSettingsViewLongPressCompetitors(
    UIView *view, UIGestureRecognizer *keepGesture);
FOUNDATION_EXPORT void STStripSettingsTableLongPressCompetitors(
    UITableView *table, UIGestureRecognizer *keepGesture);

// 设置子页基类（实现与语义色/高亮在 Settings.m）：长截图
// 素材页要从 FrameLibrary.m 推送，声明放这里共用。
@interface STSettingsTableController : PSListController
@end

@interface STFrameLibraryController : PSListController
// YES = 区域套壳素材选择页（套壳选择页「区域套壳」入口点进）：
// 列表/导入/长按预览同全屏页，选定只写区域那套，不动全屏。
// 列表内另有「长截图素材」文件夹行，点进去选长截图素材
// 同样只写本页那套（全屏页写全屏、区域页写区域）。
@property(nonatomic) BOOL regionMode;
// 推送方是否已明确设定 regionMode。导航恢复按类名裸 init
// 重建本页时为 NO，viewDidLoad 读上次落盘的模式兜底，
// 免区域页恢复成全屏页、选定写错那套。
@property(nonatomic) BOOL regionModeConfigured;
@end

@interface STScrollshotFrameLibraryController : STSettingsTableController
// YES=从区域套壳列表的长截图素材文件夹点进，选定只写
// 区域那套；NO=从全屏套壳列表的文件夹点进，写全屏那套。
@property(nonatomic) BOOL regionMode;
// YES=套壳选择页「长截图素材」入口点进：只能查看列表、
// 长按放大预览，短按不选用、不写任何一套选定。
@property(nonatomic) BOOL browseOnly;
// 同上：推送方已明确设定模式；导航恢复裸 init 时读落盘
// 模式兜底，无落盘时按只看处理，绝不误变可选择。
@property(nonatomic) BOOL modeConfigured;
@end

@interface STFrameEditor : UIViewController
@property(nonatomic,copy) NSString *frameName;
@property(nonatomic,copy) NSString *author;
@property(nonatomic,strong) NSData *png;
@property(nonatomic) CGSize pixels;
@property(nonatomic) STQuad initial;
@property(nonatomic,copy) void (^completion)(NSString *name, NSData *cfg);
@end

static inline void STAlert(UIViewController *vc, NSString *text) {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"套壳选择" message:text preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
