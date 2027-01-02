#import "STFrameUI.h"
#import "../STBuiltinFrame.h"
#import "FrameZip.h"

@interface STFramePreviewController : UIViewController <UIScrollViewDelegate>
@property(nonatomic,strong) UIImage *image;
@property(nonatomic,strong) UIScrollView *scrollView;
@property(nonatomic,strong) UIImageView *imageView;
@end
#import "../STShared.h"
#import "../STIcons.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
extern void STPrewarmAllFrameDecodedCaches(void); // STFrame 落盘解码缓存补齐
extern void STPrewarmFrameDecodedCacheForIdentifier(NSString *identifier); // 新素材定向预缓存

// 素材文件夹名清洗：去掉 / : 等非法字符、限制长度；不能是 UUID（避免与旧版素材/UUID 目录混淆）。
static NSString *STSanitizeFrameFolderName(NSString *name) {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\n\r\t"];
    trimmed = [[trimmed componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    if (trimmed.length > 64) trimmed = [trimmed substringToIndex:64];
    if (!trimmed.length || [trimmed hasPrefix:@"."]) trimmed = @"未命名套壳";
    if ([[NSUUID alloc] initWithUUIDString:trimmed.uppercaseString]) trimmed = [@"套壳 " stringByAppendingString:trimmed];
    return trimmed;
}
// 文件夹里只要同时有 .png 和 .cfg（文件名随意，同名配对优先）就算一套可用素材。
static BOOL STFrameFolderHasAssets(NSURL *folder) {
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder.path error:nil];
    BOOL png = NO, cfg = NO;
    for (NSString *n in names) {
        if ([n hasPrefix:@"."]) continue;
        NSString *ext = n.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"png"]) png = YES;
        else if ([ext isEqualToString:@"cfg"]) cfg = YES;
    }
    return png && cfg;
}
// 两套素材内容是否完全一致（配对 PNG+CFG 逐字节相同）。
static BOOL STFrameFoldersIdentical(NSURL *a, NSURL *b) {
    NSData *pngA = nil, *cfgA = nil, *pngB = nil, *cfgB = nil;
    if (!STReadFrameFolder(a, &pngA, &cfgA) ||
        !STReadFrameFolder(b, &pngB, &cfgB)) return NO;
    return [pngA isEqualToData:pngB] && [cfgA isEqualToData:cfgB];
}
// 旧版素材文件夹名是 UUID、名字存在 name.txt 里：迁移成“文件夹名 = 素材名”，与手动放进 Filza 的方式一致。
static void STMigrateLegacyFrameFolders(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = STFrameFolder(nil);
    NSArray<NSURL *> *urls = [fm contentsOfDirectoryAtURL:root includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                  options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    for (NSURL *url in urls) {
        NSNumber *isDir = nil;
        if (![url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] || !isDir.boolValue) continue;
        NSString *folderName = url.lastPathComponent;
        if (![[NSUUID alloc] initWithUUIDString:folderName.uppercaseString]) continue;   // 不是旧版 UUID 文件夹
        NSData *text = STReadFile([url URLByAppendingPathComponent:@"name.txt"], 1024);
        NSString *display = text.length ? [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding] : nil;
        display = STSanitizeFrameFolderName(display.length ? display : @"未命名套壳");
        NSString *oldID = [[NSUUID alloc] initWithUUIDString:folderName.uppercaseString].UUIDString;
        // 同名同内容已在库里 = 这套早已迁移过、这份 UUID 夹是
        // 旧迁移逻辑反复补复制的副本：直接清掉副本，不再改名
        // 生成「5 2」「5 3」…序号重复素材。内容不同才走下面
        // 的重名加序号（真的是另一套同名素材）。
        NSURL *existing = [root URLByAppendingPathComponent:display isDirectory:YES];
        if ([fm fileExistsAtPath:existing.path] &&
            STFrameFoldersIdentical(url, existing)) {
            [fm removeItemAtURL:url error:nil];
            if ([[STSelectedFrame() uppercaseString] isEqualToString:oldID])
                STSetSelectedFrame(STFrameIdentifierForFolderName(display), NULL);
            if ([[STSelectedRegionFrame() uppercaseString] isEqualToString:oldID])
                STSetSelectedRegionFrame(STFrameIdentifierForFolderName(display), NULL);
            continue;
        }
        NSString *candidate = display;
        NSInteger suffix = 2;
        while ([fm fileExistsAtPath:[root URLByAppendingPathComponent:candidate].path]) {
            candidate = [NSString stringWithFormat:@"%@ %ld", display, (long)suffix++];
        }
        NSURL *target = [root URLByAppendingPathComponent:candidate isDirectory:YES];
        if (![fm moveItemAtURL:url toURL:target error:nil]) continue;
        [fm removeItemAtURL:[target URLByAppendingPathComponent:@"name.txt"] error:nil];
        if ([[STSelectedFrame() uppercaseString] isEqualToString:oldID])
            STSetSelectedFrame(STFrameIdentifierForFolderName(candidate), NULL);
        if ([[STSelectedRegionFrame() uppercaseString] isEqualToString:oldID])
            STSetSelectedRegionFrame(STFrameIdentifierForFolderName(candidate), NULL);
    }
}

// ------------------------------------------------ 长按素材放大预览
// 套壳素材页与长截图素材页（Settings.m）共用一份：单例
// 预览层挂 window，同一时刻只展示一套素材。过渡照苹果
// 原生上下文菜单 peek：背景毛玻璃变暗、素材从行内缩略图
// 位置弹簧放大居中、松手逆动画缩回原行；不弹菜单、不带
// 按钮，单看素材本身（透明底原轮廓，不圆角裁切、不垫
// 灰砖，窄长素材整张可见）。短按选择路径完全不碰。
static UIButton *STPreviewOverlay;
static UIImageView *STPreviewImageView;
static UILabel *STPreviewNameLabel;
static CGRect STPreviewSourceRect;
static NSInteger STPreviewGeneration;
static BOOL STPreviewHiding;

static CGRect STPreviewFittedRect(CGSize imageSize, UIView *host) {
    CGRect bounds = host.bounds;
    UIEdgeInsets safe = host.safeAreaInsets;
    // 整个机壳完整显示、四边留边：左右各留屏宽 10%、上
    // 下各留屏高 10%（且不侵入安全区），底部在 10% 之外
    // 再留素材名一行（间距 14 + 行高 22，同
    // STPreviewNameRect）。框内 aspectFit 等比缩放，永不
    // 铺满、永不裁切；某一边先到限时另一边边距只会更大。
    CGFloat insetX = MAX(bounds.size.width * 0.10,
                         MAX(safe.left, safe.right));
    CGFloat insetTop = MAX(bounds.size.height * 0.10, safe.top);
    CGFloat insetBottom = MAX(bounds.size.height * 0.10,
                              safe.bottom) + 14.0 + 22.0;
    CGFloat maxW = MAX(bounds.size.width - insetX * 2.0, 48.0);
    CGFloat boxH = MAX(bounds.size.height - insetTop - insetBottom,
                       48.0);
    // 高素材不比旧版（安全区高 - 132）更大，免得按 10%
    // 重算后反而更铺满；旧上限更小时在框内居中，上下
    // 边距随之大于 10%。
    CGFloat availH = bounds.size.height - safe.top - safe.bottom;
    CGFloat maxH = MIN(boxH, MAX(availH - 132.0, 48.0));
    CGSize size = CGSizeMake(MIN(48.0, maxW), MIN(48.0, maxH));
    if (imageSize.width > 0 && imageSize.height > 0) {
        CGFloat scale = MIN(maxW / imageSize.width,
                            maxH / imageSize.height);
        size = CGSizeMake(imageSize.width * scale,
                          imageSize.height * scale);
    }
    return CGRectMake((bounds.size.width - size.width) / 2.0,
                      insetTop + (boxH - size.height) / 2.0,
                      size.width, size.height);
}
static CGRect STPreviewNameRect(CGRect imageRect, UIView *host) {
    CGFloat width = MAX(host.bounds.size.width - 48.0, 48.0);
    return CGRectMake((host.bounds.size.width - width) / 2.0,
                      CGRectGetMaxY(imageRect) + 14.0, width, 22.0);
}
static void STPreviewClearStatics(void) {
    STPreviewOverlay = nil;
    STPreviewImageView = nil;
    STPreviewNameLabel = nil;
    STPreviewHiding = NO;
}
void STHideSettingsFrameMaterialPreview(BOOL animated) {
    UIButton *overlay = STPreviewOverlay;
    if (!overlay) return;
    NSInteger generation = ++STPreviewGeneration;
    if (!animated || STPreviewHiding) {
        [overlay removeFromSuperview];
        if (STPreviewOverlay == overlay) STPreviewClearStatics();
        return;
    }
    STPreviewHiding = YES;
    UIImageView *imageView = STPreviewImageView;
    UILabel *nameLabel = STPreviewNameLabel;
    CGRect source = STPreviewSourceRect;
    [UIView animateWithDuration:0.32 delay:0
        usingSpringWithDamping:0.9 initialSpringVelocity:0
        options:UIViewAnimationOptionBeginFromCurrentState |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            overlay.alpha = 0;
            if (!CGRectIsEmpty(source)) imageView.frame = source;
            nameLabel.alpha = 0;
        } completion:^(__unused BOOL finished) {
            [overlay removeFromSuperview];
            // 期间又长按新素材时 statics 已是新预览，不清。
            if (STPreviewGeneration == generation &&
                STPreviewOverlay == overlay)
                STPreviewClearStatics();
        }];
}
void STShowSettingsFrameMaterialPreview(
    UIView *host, CGRect sourceRect, UIImage *thumbnail,
    NSString *name, UIImage * (^loader)(void)) {
    if (!host) return;
    // 单开展示：旧预览还在（快速连长按）先无动画摘掉。
    if (STPreviewOverlay) STHideSettingsFrameMaterialPreview(NO);
    NSInteger generation = ++STPreviewGeneration;
    STPreviewHiding = NO;
    STPreviewSourceRect = sourceRect;
    UIButton *overlay = [UIButton buttonWithType:UIButtonTypeCustom];
    overlay.frame = host.bounds;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                               UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0;
    overlay.accessibilityLabel = name.length
        ? [NSString stringWithFormat:@"%@ 预览，松手关闭", name]
        : @"素材预览，松手关闭";
    // 点预览任意处也关闭（松手关闭之外的兜底，免预览层
    // 因手势取消等原因留在 window 上挡住列表）。
    [overlay addAction:[UIAction actionWithHandler:
        ^(__unused UIAction *action) {
            STHideSettingsFrameMaterialPreview(YES);
        }] forControlEvents:UIControlEventTouchUpInside];
    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:
            UIBlurEffectStyleSystemMaterialDark]];
    blur.frame = overlay.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    blur.userInteractionEnabled = NO;
    [overlay addSubview:blur];
    UIView *dim = [[UIView alloc] initWithFrame:overlay.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.32];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    dim.userInteractionEnabled = NO;
    [overlay addSubview:dim];
    UIImageView *imageView = [[UIImageView alloc]
        initWithImage:thumbnail];
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.backgroundColor = UIColor.clearColor;
    imageView.clipsToBounds = NO; // 机壳原轮廓，不圆角裁切
    imageView.userInteractionEnabled = NO;
    imageView.layer.shadowColor = UIColor.blackColor.CGColor;
    imageView.layer.shadowOpacity = 0.35;
    imageView.layer.shadowRadius = 24.0;
    imageView.layer.shadowOffset = CGSizeMake(0, 12);
    CGRect target = STPreviewFittedRect(
        thumbnail ? thumbnail.size : sourceRect.size, host);
    imageView.frame = CGRectIsEmpty(sourceRect) ? target : sourceRect;
    [overlay addSubview:imageView];
    UILabel *nameLabel = [UILabel new];
    nameLabel.text = name;
    nameLabel.font = [UIFont systemFontOfSize:15
                                       weight:UIFontWeightSemibold];
    nameLabel.textColor = UIColor.whiteColor;
    nameLabel.textAlignment = NSTextAlignmentCenter;
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    nameLabel.shadowColor = [UIColor colorWithWhite:0 alpha:0.6];
    nameLabel.shadowOffset = CGSizeMake(0, 1);
    nameLabel.alpha = 0;
    nameLabel.userInteractionEnabled = NO;
    nameLabel.frame = STPreviewNameRect(target, host);
    [overlay addSubview:nameLabel];
    [host addSubview:overlay];
    STPreviewOverlay = overlay;
    STPreviewImageView = imageView;
    STPreviewNameLabel = nameLabel;
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    [UIView animateWithDuration:0.42 delay:0
        usingSpringWithDamping:0.82 initialSpringVelocity:0
        options:UIViewAnimationOptionBeginFromCurrentState |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            overlay.alpha = 1;
            imageView.frame = target;
            nameLabel.alpha = 1;
        } completion:nil];
    if (!loader) return;
    // 原图后台读（预缓存解码/现解由 loader 决定），先用
    // 行内缩略图起动画不卡长按；松手已关/已换素材时迟到
    // 结果按 generation 作废，不回填、不切换。
    UIImage * (^load)(void) = [loader copy];
    dispatch_async(dispatch_get_global_queue(
                       QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            UIImage *full = load();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (STPreviewGeneration != generation ||
                    !STPreviewOverlay || STPreviewHiding) return;
                if (full.CGImage) {
                    STPreviewImageView.image = full;
                    // 原图与缩略图同宽高比时 target 不变；不同
                    // （缩略图缺失/被裁）时按原图比例补正。
                    CGRect fitted = STPreviewFittedRect(
                        full.size, STPreviewOverlay.superview
                            ?: STPreviewOverlay);
                    if (!CGRectEqualToRect(fitted,
                                           STPreviewImageView.frame)) {
                        [UIView animateWithDuration:0.18 animations:^{
                            STPreviewImageView.frame = fitted;
                            STPreviewNameLabel.frame =
                                STPreviewNameRect(fitted,
                                    STPreviewOverlay);
                        }];
                    }
                } else if (!thumbnail) {
                    // 原图读不到且无缩略图垫底：关预览，不留
                    // 一张只有名字的空毛玻璃。
                    STHideSettingsFrameMaterialPreview(YES);
                }
            });
        }
    });
}
// 递归摘一棵视图子树的长按竞争者。2027-01-02 07:22
// Preferences .ips：UIGestureRecognizerTarget _sendAction →
// QuickPrefs.dylib+0x9348 → 转发 → UIResponder
// doesNotRecognizeSelector，栈上无本 bundle——崩的是第三方
// 后挂的长按手势，其 handler 按 PSTableCell/PSListController
// 的 specifier 路子发消息，本页是无 specifier 的普通
// UITableViewCell，必然转发失败。旧版只摘 table 本身的
// 手势/交互，挂在 cell、contentView、accessory（ⓘ）子树
// 上的、以及出现之后才挂的（willDisplay/layout/异步）
// 全漏。摘前先 enabled=NO：同一实例被对方重新挂回时
// 仍是禁用态，不靠摘除时机赌。只摘 UILongPress 类（含
// 子类）与上下文菜单/拖放交互；tap、滚动/右滑的 pan、
// ⓘ 的 UIButton touchUpInside 都不碰，短按选用、右滑
// 删除、滚动照常。本页子树无文本框，不存在误摘编辑菜单
// 长按的问题。
static void STStripLongPressCompetitorsInView(
    UIView *view, UIGestureRecognizer *keepGesture) {
    if (!view) return;
    // 控件子树整棵跳过（2027-01-03 #456 真机：所有按键
    // 开关点不了）。UISwitch 靠系统内部长按类手势驱动
    // 按下/滑动切换，递归摘进开关子树把内部手势摘掉，
    // 开关全死；滑杆/步进/分段/按钮同理不碰。文本输入
    // 长按粘贴/选字同样保留。第三方长按挂在 cell/
    // contentView 等祖先上照样在上面几层被摘，不受影响。
    if ([view isKindOfClass:UIControl.class] ||
        [view isKindOfClass:UITextView.class])
        return;
    for (id<UIInteraction> interaction in [view.interactions copy]) {
        if ([interaction isKindOfClass:UIContextMenuInteraction.class] ||
            [interaction isKindOfClass:UIDragInteraction.class] ||
            [interaction isKindOfClass:UIDropInteraction.class])
            [view removeInteraction:interaction];
    }
    for (UIGestureRecognizer *recognizer in
             [view.gestureRecognizers copy]) {
        if (recognizer == keepGesture) continue;
        // 本页自有长按（素材预览/长按改名/≡ 排序）统一打
        // stKeep: 名标记保留：基类整表递归摘时逐格新建的
        // 改名/排序手势没法靠单个 keepGesture 指针认。
        if ([recognizer.name hasPrefix:@"stKeep:"]) continue;
        if ([recognizer isKindOfClass:
                UILongPressGestureRecognizer.class]) {
            recognizer.enabled = NO;
            [view removeGestureRecognizer:recognizer];
        }
    }
    for (UIView *subview in [view.subviews copy])
        STStripLongPressCompetitorsInView(subview, keepGesture);
}
void STStripSettingsViewLongPressCompetitors(
    UIView *view, UIGestureRecognizer *keepGesture) {
    STStripLongPressCompetitorsInView(view, keepGesture);
}
void STStripSettingsTableLongPressCompetitors(
    UITableView *table, UIGestureRecognizer *keepGesture) {
    if (!table) return;
    table.dragInteractionEnabled = NO;
    // table 本身 + 已出生格子的整棵子树一并摘；还没出生
    // 的格子靠两页 willDisplayCell 逐格摘。
    STStripLongPressCompetitorsInView(table, keepGesture);
}
// 行内缩略图在 host 坐标系的位置：预览从这里放大、松手
// 缩回这里。contentConfiguration 的图在 contentView 子树
// 里，找行首小图；找不到退到整行左侧缩略图区。
CGRect STSettingsFramePreviewSourceRect(UITableViewCell *cell,
                                        UIView *host) {
    if (!cell || !host) return CGRectZero;
    __block UIImageView *found = nil;
    __block void (^walkWeak)(UIView *) = nil;
    void (^walk)(UIView *) = ^(UIView *view) {
        for (UIView *sub in view.subviews) {
            if (found) return;
            if ([sub isKindOfClass:UIImageView.class] &&
                ((UIImageView *)sub).image &&
                sub.bounds.size.width <= 64 &&
                sub.bounds.size.height <= 64 &&
                [sub convertRect:sub.bounds toView:cell].origin.x < 80) {
                found = (UIImageView *)sub;
                return;
            }
            if (walkWeak) walkWeak(sub);
        }
    };
    walkWeak = walk;
    walk(cell.contentView);
    if (found) return [found convertRect:found.bounds toView:host];
    CGRect row = [cell convertRect:cell.bounds toView:host];
    return CGRectMake(row.origin.x + 16,
                      row.origin.y + (row.size.height - 48) / 2.0,
                      48, 48);
}

@interface STZipSetPicker : UITableViewController
@property(nonatomic,strong) NSData *catalogData;
@property(nonatomic,copy) void (^selectionHandler)(STZipPair pair);
@property(nonatomic,copy) dispatch_block_t cancelHandler;
@end
@implementation STZipSetPicker
- (void)viewDidLoad {
    [super viewDidLoad]; self.title=@"选择套壳";
    self.navigationItem.leftBarButtonItem=[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(cancel)];
    self.tableView.rowHeight=56;
}
// 普通 UITableViewCell 无 specifier，长按同设置子页口径摘
// 第三方/系统长按竞争者，免落到按 specifier 查行闪退。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    STStripSettingsTableLongPressCompetitors(self.tableView, nil);
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    STStripSettingsTableLongPressCompetitors(self.tableView, nil);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        STStripSettingsTableLongPressCompetitors(
            weakSelf.tableView, nil);
    });
}
- (void)tableView:(UITableView *)table
    willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    STStripSettingsViewLongPressCompetitors(cell, nil);
    __weak UITableViewCell *weakCell = cell;
    dispatch_async(dispatch_get_main_queue(), ^{
        STStripSettingsViewLongPressCompetitors(weakCell, nil);
    });
}
- (void)cancel {
    [self dismissViewControllerAnimated:YES completion:^{ if (self.cancelHandler) self.cancelHandler(); }];
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    (void)section; return ((STZipCatalog *)self.catalogData.bytes)->count;
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse=@"FrameZipChoice";
    UITableViewCell *cell=[table dequeueReusableCellWithIdentifier:reuse];
    if (!cell) cell=[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
    STZipCatalog *catalog=(STZipCatalog *)self.catalogData.bytes;
    STZipPair pair=catalog->pairs[indexPath.row];
    cell.textLabel.text=[NSString stringWithUTF8String:pair.title]?:@"自定义套壳";
    cell.detailTextLabel.text=@"PNG + CFG";
    cell.accessoryView=STDisclosureAccessoryView();
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [table deselectRowAtIndexPath:indexPath animated:YES];
    STZipCatalog *catalog=(STZipCatalog *)self.catalogData.bytes;
    STZipPair pair=catalog->pairs[indexPath.row];
    [self dismissViewControllerAnimated:YES completion:^{ if (self.selectionHandler) self.selectionHandler(pair); }];
}
@end

@interface STFrameLibraryController () <UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property(nonatomic,strong) NSMutableArray<NSDictionary *> *items;
@property(nonatomic,copy) NSString *selection;
@property(nonatomic) NSInteger importMode;
@property(nonatomic,strong) NSURL *archiveURL;
@property(nonatomic) BOOL archiveScopeActive;
@property(nonatomic,strong) NSMutableArray<NSURL *> *scopedInputURLs;
@property(nonatomic,strong) UILongPressGestureRecognizer *previewLongPress;
@property(nonatomic) BOOL previewSuppressSelection; // 长按预览松手不误触发短按选用
@property(nonatomic) NSInteger previewGeneration;
@end

@implementation STFrameLibraryController
// 本页认的那套选定：区域页认区域素材（从未选过时显示回退的
// 全屏素材为当前，点选任意一套即独立），全屏页认全屏素材。
- (NSString *)st_currentSelection {
    return self.regionMode
        ? (STSelectedRegionFrame() ?: STSelectedFrame())
        : STSelectedFrame();
}
// PSListController 真机无 tableView、只有 table（.ips 实证），
// 本页按 UITableViewController 写 self.tableView，补转发。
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
- (void)viewDidLoad {
    [super viewDidLoad];
    // 同子页基类：显式清空父类 specifier 数组，不重写
    // getter 返回 @[]（父类 ivar 与 getter 不一致会闪退）。
    [self setSpecifiers:[NSMutableArray array]];
    if (!self.regionModeConfigured) {
        // 导航恢复裸 init：读上次出现时落盘的模式，区域页
        // 不恢复成全屏页（选定/文件夹选长截图素材都认它）。
        CFPreferencesAppSynchronize(ST_DOMAIN);
        id saved = CFBridgingRelease(CFPreferencesCopyAppValue(
            CFSTR("STFrameLibraryRegionMode"), ST_DOMAIN));
        self.regionMode = [saved respondsToSelector:@selector(boolValue)]
            && [saved boolValue];
        self.regionModeConfigured = YES;
    }
    self.title=self.regionMode?@"区域套壳":@"全屏套壳";
    STMigrateLegacyAssetFoldersIfNeeded();
    self.tableView.rowHeight=70;
    self.items=[NSMutableArray array];
    self.scopedInputURLs=[NSMutableArray array];
    STMigrateLegacyFrameFolders();
    STPrewarmAllFrameDecodedCaches(); // 没解码缓存的素材后台补齐
    self.selection=[self st_currentSelection];
    if(!self.selection){ STSetSelectedFrame(ST_BUILTIN_ID,NULL); self.selection=[self st_currentSelection]; }
    [self reloadItems];
    // 切去 Filza 删/加素材再切回设置：本页还停在导航栈顶，
    // 系统不会再走 viewWillAppear，items 还是切走前的旧列表
    // （删掉的重复素材照样显示）。回前台必须重扫素材夹。
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(refreshFrameLibraryFromDisk)
        name:UIApplicationWillEnterForegroundNotification object:nil];
    [self st_installPreviewLongPress];
}
// 长按素材行放大预览（0.45 秒，与编辑器素材列表同一
// 口径）；cancelsTouchesInView 吞掉松手点选，短按选用
// 不变。手势只装一次，表格被父类换掉时重挂。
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
// 延迟重摘：第三方（QuickPrefs .ips 实证）/父类可能在本页
// viewWill/DidAppear 之后才把长按挂到 table 或格子上
// （layout、didMoveToWindow、异步 hook），同步摘一遍赌不
// 住顺序。下一 runloop + 0.4 秒各补摘一遍整表子树；长按
// 阈值 0.45 秒，补摘落在手势能触发之前，用户已按住时
// 摘掉竞争者同样让它发不出来，本页预览手势保留不动。
// 弱引用 self：已 pop/dealloc 就不摘，摘的也只是本页
// 自己的 table，盖在子页下面时摘它无副作用。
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
// 从磁盘重扫素材列表 + 当前使用标记。viewWillAppear（从长截图
// 素材子页选定返回、自有素材/内置不再是当前）与回前台（Filza
// 里删/加/改名后切回来）共用；只读扫描，不跑迁移，免把用户
// 刚删的素材又补复制回来。
- (void)refreshFrameLibraryFromDisk {
    if (!self.isViewLoaded) return;
    self.selection=[self st_currentSelection];
    [self reloadItems];
    [self.tableView reloadData];
    // reload 后全是新格子（reuseIdentifier=nil）：逐格靠
    // willDisplayCell 摘，回前台无 viewWillAppear 时再靠
    // 延迟整表补摘兜住后挂的。
    [self st_stripLongPressCompetitorsSoon];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 落盘本页模式给导航恢复兜底（见 viewDidLoad）。
    CFPreferencesSetAppValue(CFSTR("STFrameLibraryRegionMode"),
        (__bridge CFPropertyListRef)@(self.regionMode), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 系统长按竞争者摘死且每次出现重摘（同改名页口径）：
    // 父类可能在自己的 viewWillAppear 里把上下文菜单/拖放
    // 交互重新挂回，系统长按落父类按 indexPath 查空
    // specifiers 越界闪退——本页长按素材此前闪退即此。
    // 只留本页长按放大预览手势。
    [self st_installPreviewLongPress];
    STStripSettingsTableLongPressCompetitors(self.tableView,
                                             self.previewLongPress);
    [self refreshFrameLibraryFromDisk];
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
// 扫描素材文件夹：文件夹名 = 素材名；只要文件夹里有 png + cfg 就是一套素材（可直接在 Filza 里丢文件夹进来）。
- (void)reloadItems {
    [self.items removeAllObjects];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = STFrameFolder(nil);
    NSArray<NSURL *> *urls = [fm contentsOfDirectoryAtURL:root includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                  options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    for (NSURL *url in urls) {
        NSNumber *isDir = nil;
        if (![url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] || !isDir.boolValue) continue;
        if (!STFrameFolderHasAssets(url)) continue;
        NSString *name = url.lastPathComponent;
        [self.items addObject:@{@"id": STFrameIdentifierForFolderName(name), @"name": name}];
    }
    // 素材文件夹按名称长短排（夕熙 2027-01-02 定）：短的
    // 在前、同长按名称本身（localizedStandardCompare）。
    // 与 Settings.m 长截图素材列表同口径。
    [self.items sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSString *na = a[@"name"] ?: @"", *nb = b[@"name"] ?: @"";
            if (na.length != nb.length)
                return na.length < nb.length ? NSOrderedAscending
                                             : NSOrderedDescending;
            return [na localizedStandardCompare:nb];
        }];
}
- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    return table.rowHeight;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    // 第 0 组导入三行（区域页导入即选为区域素材）+ 长截图
    // 素材文件夹一行（点进去选长截图素材，选定只写本页那
    // 套）；第 1 组内置 + 自有素材。套壳选择页平级的长截图
    // 素材入口只看不选，选择统一走这里的文件夹。
    return section==0 ? 4 : self.items.count+1;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
// 本页不走子页基类，同款堵 PSListController 按 specifier
// 组数组取 section 的代理实现：specifiers 为空、自定义
// 数据源报 2 组，super viewDidLoad 的 reloadData 查
// header 高度即 groups[section] 越界闪退（2027-01-01
// 04:37 .ips）。无组标题，组头 18pt/组脚 8pt 间距，view 走
// 默认；编辑样式按 canEdit 给删除（第 2 组素材行滑动
// 删除），willDisplayCell 空实现挡父类按 specifier 取行。
- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section { return 18.0; }
- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section { return 8.0; }
- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section { return nil; }
- (UIView *)tableView:(UITableView *)table viewForFooterInSection:(NSInteger)section { return nil; }
- (void)tableView:(UITableView *)table willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {}
- (void)tableView:(UITableView *)table willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {}
- (void)tableView:(UITableView *)table willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path {
    // 逐格摘长按竞争者（2027-01-02 QuickPrefs .ips）：格子
    // 是 reuseIdentifier=nil 的普通 UITableViewCell，滚动/
    // reload 后才出生，出现时整表摘不到它们；第三方挂在
    // cell/contentView/accessory 子树上的长按只能在这里
    // 摘。同步摘一遍，再下一 runloop 补摘一遍，兜住对方
    // 在 layout/didMoveToWindow（willDisplay 之后）才挂的；
    // 长按阈值 0.45 秒，补摘远在能触发之前。只摘长按类，
    // 短按选用/右滑删除/ⓘ/滚动不受影响。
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
// 私有标题对齐同理越界（2027-01-01 04:49 .ips），其余
// 可选代理一并给安全默认，口径同子页基类，不许落到父类
// 按 specifier 取行/取组。右滑删除按 canEdit（素材行）。
- (NSTextAlignment)tableView:(UITableView *)table titleAlignmentForHeaderInSection:(NSInteger)section { return NSTextAlignmentLeft; }
- (NSTextAlignment)tableView:(UITableView *)table titleAlignmentForFooterInSection:(NSInteger)section { return NSTextAlignmentLeft; }
- (CGFloat)_tableView:(UITableView *)table heightForCustomInSection:(NSInteger)section isHeader:(BOOL)isHeader { return isHeader ? 18.0 : 8.0; }
- (UIView *)_tableView:(UITableView *)table viewForCustomInSection:(NSInteger)section isHeader:(BOOL)isHeader { return nil; }
- (CGFloat)tableView:(UITableView *)table estimatedHeightForRowAtIndexPath:(NSIndexPath *)path { return [self tableView:table heightForRowAtIndexPath:path]; }
- (CGFloat)tableView:(UITableView *)table estimatedHeightForHeaderInSection:(NSInteger)section { return 18.0; }
- (CGFloat)tableView:(UITableView *)table estimatedHeightForFooterInSection:(NSInteger)section { return 8.0; }
- (void)tableView:(UITableView *)table didEndDisplayingCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path {}
- (void)tableView:(UITableView *)table didEndDisplayingHeaderView:(UIView *)view forSection:(NSInteger)section {}
- (void)tableView:(UITableView *)table didEndDisplayingFooterView:(UIView *)view forSection:(NSInteger)section {}
- (BOOL)tableView:(UITableView *)table shouldHighlightRowAtIndexPath:(NSIndexPath *)path { return YES; }
- (void)tableView:(UITableView *)table didHighlightRowAtIndexPath:(NSIndexPath *)path {}
- (void)tableView:(UITableView *)table didUnhighlightRowAtIndexPath:(NSIndexPath *)path {}
- (NSIndexPath *)tableView:(UITableView *)table willSelectRowAtIndexPath:(NSIndexPath *)path { return path; }
- (NSIndexPath *)tableView:(UITableView *)table willDeselectRowAtIndexPath:(NSIndexPath *)path { return path; }
- (void)tableView:(UITableView *)table didDeselectRowAtIndexPath:(NSIndexPath *)path {}
- (void)tableView:(UITableView *)table willBeginEditingRowAtIndexPath:(NSIndexPath *)path {}
- (void)tableView:(UITableView *)table didEndEditingRowAtIndexPath:(NSIndexPath *)path {}
- (NSString *)tableView:(UITableView *)table titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)path { return @"删除"; }
- (UISwipeActionsConfiguration *)tableView:(UITableView *)table leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)path { return nil; }
- (UISwipeActionsConfiguration *)tableView:(UITableView *)table trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)path {
    if (![self tableView:table canEditRowAtIndexPath:path]) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"删除"
        handler:^(UIContextualAction *action, UIView *sourceView, void (^completion)(BOOL)) {
            [weakSelf tableView:table commitEditingStyle:UITableViewCellEditingStyleDelete forRowAtIndexPath:path];
            completion(YES);
        }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}
- (BOOL)tableView:(UITableView *)table shouldShowMenuForRowAtIndexPath:(NSIndexPath *)path { return NO; }
- (BOOL)tableView:(UITableView *)table canPerformAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)path withSender:(id)sender { return NO; }
- (void)tableView:(UITableView *)table performAction:(SEL)action forRowAtIndexPath:(NSIndexPath *)path withSender:(id)sender {}
- (UIContextMenuConfiguration *)tableView:(UITableView *)table contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)path point:(CGPoint)point { return nil; }
- (UITargetedPreview *)tableView:(UITableView *)table previewForHighlightingContextMenuWithConfiguration:(UIContextMenuConfiguration *)configuration { return nil; }
- (UITargetedPreview *)tableView:(UITableView *)table previewForDismissingContextMenuWithConfiguration:(UIContextMenuConfiguration *)configuration { return nil; }
- (void)tableView:(UITableView *)table willDisplayContextMenuWithConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {}
- (void)tableView:(UITableView *)table willEndContextMenuWithConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {}
- (void)tableView:(UITableView *)table willPerformPreviewActionForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionCommitAnimating>)animator {}
// 拖放代理同理全覆盖（同 Settings.m 子页基类）：长按行身
// 时拖放代理落 PSListController 会按 indexPath 查空
// specifiers 越界闪退。空数组=拖动永不开始，drop 不接。
- (NSArray<UIDragItem *> *)tableView:(UITableView *)table itemsForBeginningDragSession:(id<UIDragSession>)session atIndexPath:(NSIndexPath *)path { return @[]; }
- (NSArray<UIDragItem *> *)tableView:(UITableView *)table itemsForAddingToDragSession:(id<UIDragSession>)session atIndexPath:(NSIndexPath *)path point:(CGPoint)point { return @[]; }
- (UIDragPreviewParameters *)tableView:(UITableView *)table dragPreviewParametersForRowAtIndexPath:(NSIndexPath *)path { return nil; }
- (void)tableView:(UITableView *)table dragSessionWillBegin:(id<UIDragSession>)session {}
- (void)tableView:(UITableView *)table dragSessionDidEnd:(id<UIDragSession>)session {}
- (BOOL)tableView:(UITableView *)table dragSessionAllowsMoveOperation:(id<UIDragSession>)session { return NO; }
- (BOOL)tableView:(UITableView *)table dragSessionIsRestrictedToDraggingApplication:(id<UIDragSession>)session { return YES; }
- (void)tableView:(UITableView *)table performDropWithCoordinator:(id<UITableViewDropCoordinator>)coordinator {}
- (BOOL)tableView:(UITableView *)table canHandleDropSession:(id<UIDropSession>)session { return NO; }
- (void)tableView:(UITableView *)table dropSessionDidEnter:(id<UIDropSession>)session {}
- (UITableViewDropProposal *)tableView:(UITableView *)table dropSessionDidUpdate:(id<UIDropSession>)session withDestinationIndexPath:(NSIndexPath *)destination { return [[UITableViewDropProposal alloc] initWithDropOperation:UIDropOperationCancel intent:UITableViewDropIntentUnspecified]; }
- (void)tableView:(UITableView *)table dropSessionDidExit:(id<UIDropSession>)session {}
- (void)tableView:(UITableView *)table dropSessionDidEnd:(id<UIDropSession>)session {}
- (UIDragPreviewParameters *)tableView:(UITableView *)table dropPreviewParametersForRowAtIndexPath:(NSIndexPath *)path { return nil; }
- (BOOL)tableView:(UITableView *)table canFocusRowAtIndexPath:(NSIndexPath *)path { return YES; }
- (void)tableView:(UITableView *)table didUpdateFocusInContext:(UITableViewFocusUpdateContext *)context withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator {}
- (NSIndexPath *)indexPathForPreferredFocusedViewInTableView:(UITableView *)table { return nil; }
- (BOOL)tableView:(UITableView *)table shouldSpringLoadRowAtIndexPath:(NSIndexPath *)path withContext:(id<UISpringLoadedInteractionContext>)context { return YES; }
- (BOOL)tableView:(UITableView *)table shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)path { return NO; }
- (void)tableView:(UITableView *)table didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)path {}
- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)table {}
- (NSArray<NSString *> *)sectionIndexTitlesForTableView:(UITableView *)table { return nil; }
- (NSInteger)tableView:(UITableView *)table sectionForSectionIndexTitle:(NSString *)title atIndex:(NSInteger)index { return index; }
- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return [self tableView:table canEditRowAtIndexPath:path]
        ? UITableViewCellEditingStyleDelete
        : UITableViewCellEditingStyleNone;
}
- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {}
- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)source toProposedIndexPath:(NSIndexPath *)proposed {
    return proposed;
}
- (NSInteger)tableView:(UITableView *)table indentationLevelForRowAtIndexPath:(NSIndexPath *)path { return 0; }
- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path { return NO; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell=[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *c=cell.defaultContentConfiguration;
    if (!path.section) {
        NSArray<NSString *> *titles=@[@"只选 PNG，生成 CFG",@"导入 PNG + CFG",@"导入 ZIP 素材包",@"长截图素材"];
        NSArray<NSString *> *subtitles=@[@"从相册或文件选图，手动拖动四角定位",@"同时选择同名或配对的 PNG 和 CFG",@"直接选 ZIP，自动列出里面所有套壳",
            self.regionMode?@"点进去选择，选定为区域套壳":@"点进去选择，选定为全屏套壳"];
        NSArray<UIColor *> *tints=@[UIColor.systemBlueColor,UIColor.systemIndigoColor,UIColor.systemTealColor,UIColor.systemTealColor];
        c.text=titles[path.row];
        c.secondaryText=subtitles[path.row];
        NSArray<NSString *> *importIcons=@[@"crop",@"folder",@"filezip",@"folder"]; c.image=STSettingIconNamed(importIcons[path.row], 26.0);
        c.imageProperties.tintColor=tints[path.row];
        cell.accessoryView=STDisclosureAccessoryView();
    } else {
        NSDictionary *item=path.row?self.items[path.row-1]:nil;
        BOOL on=item?[self.selection isEqual:item[@"id"]]:[self.selection isEqual:ST_BUILTIN_ID];
        c.text=item?item[@"name"]:@"内置极窄边框";
        c.secondaryText=on?@"当前正在使用 · 长按放大预览":(item?@"点击选用 · 长按放大预览，右侧 ⓘ 可查看 / 重新定位":@"系统内置 · 长按放大预览");
        UIImage *thumb=[self thumbnailForFrameItem:item];
        if (thumb) {
            c.image=thumb;
            c.imageProperties.maximumSize=CGSizeMake(48, 48);
            c.imageProperties.reservedLayoutSize=CGSizeMake(48, 48);
            // 素材原样展示，不加圆角裁切（同长截图素材页）。
            c.imageProperties.cornerRadius=0;
        } else {
            c.image=STSettingIconNamed(on?@"check":@"circle", 26.0);
            c.imageProperties.tintColor=on?UIColor.systemBlueColor:UIColor.tertiaryLabelColor;
        }
        c.textProperties.color=on?UIColor.systemBlueColor:UIColor.labelColor;
        if (on) cell.accessibilityTraits|=UIAccessibilityTraitSelected;
        if (item) cell.accessoryView=STDetailAccessoryButton(self,@selector(frameDetailButtonTapped:));
    }
    cell.contentConfiguration=c;
    // 出生即摘一遍（对方若在 cell init 时就挂了长按）；
    // willDisplayCell 还会再摘 + 异步补摘，见该处注释。
    STStripSettingsViewLongPressCompetitors(cell,
                                            self.previewLongPress);
    return cell;
}
- (void)choose:(NSString *)uid completion:(dispatch_block_t)completion {
    [self setReading:YES];
    self.navigationItem.hidesBackButton=YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool {
            NSError *error=nil;
            BOOL ok=self.regionMode
                ? STSetSelectedRegionFrame(uid,&error)
                : STSetSelectedFrame(uid,&error);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setReading:NO];
                self.navigationItem.hidesBackButton=NO;
                self.selection=[self st_currentSelection];
                if (ok && [self.selection isEqual:uid]) {
                    if (completion) completion();
                    STPost(ST_CHANGED);
                } else STAlert(self,error.localizedDescription?:@"无法确认当前套壳，请重新选择。");
                [self.tableView reloadData];
            });
        }
    });
}
- (void)pickPNGFile {
    self.importMode = 0;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypePNG] asCopy:NO];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)pickPNGFromAlbum {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] initWithPhotoLibrary:PHPhotoLibrary.sharedPhotoLibrary];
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
    NSString *type = UTTypeImage.identifier;
    if (![provider hasItemConformingToTypeIdentifier:type]) { STAlert(self, @"请选择一张图片。"); return; }
    [self setReading:YES];
    [provider loadDataRepresentationForTypeIdentifier:type completionHandler:^(NSData *data, NSError *error) {
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        NSData *png = image ? UIImagePNGRepresentation(image) : nil;
        NSString *suggested = provider.suggestedName ?: @"相册图片";
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setReading:NO];
            if (!png.length) { STAlert(self, @"读取相册图片失败，请重新选择。"); return; }
            [self editPNG:png config:nil name:suggested identifier:nil];
        });
    }];
}
// 长按素材放大预览：只看壳样子，不选用、不改当前套壳；
// 松手关闭回列表原位置（不重载、不滚动）。仅第 2 组
// 素材行（含内置）认，入口/导入行长按无动作不闪退。
- (void)framePreviewLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *path = [self.tableView
            indexPathForRowAtPoint:
                [gesture locationInView:self.tableView]];
        if (!path || path.section != 1) return;
        NSDictionary *item = path.row
            ? (path.row - 1 < (NSInteger)self.items.count
                   ? self.items[path.row - 1] : nil)
            : nil;
        if (path.row && !item) return;
        ++self.previewGeneration;
        self.previewSuppressSelection = YES;
        UITableViewCell *cell =
            [self.tableView cellForRowAtIndexPath:path];
        [cell setHighlighted:NO animated:NO];
        [self.tableView deselectRowAtIndexPath:path animated:NO];
        UIView *host = self.view.window
            ?: self.navigationController.view ?: self.view;
        __weak typeof(self) weakSelf = self;
        STShowSettingsFrameMaterialPreview(
            host, STSettingsFramePreviewSourceRect(cell, host),
            [self thumbnailForFrameItem:item],
            item ? item[@"name"] : @"内置极窄边框",
            ^UIImage *{ return [weakSelf fullFrameImageForItem:item]; });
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
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    // 长按预览的松手点选吞掉：只关预览，不选用素材。
    if (self.previewSuppressSelection) {
        self.previewSuppressSelection = NO;
        return;
    }
    if (path.section==1) { [self choose:path.row?self.items[path.row-1][@"id"]:ST_BUILTIN_ID completion:nil]; return; }
    if (path.row == 3) {
        // 长截图素材文件夹：进去可选，选定只写本页那套
        // （全屏页写全屏、区域页写区域），与自有素材同口径。
        STScrollshotFrameLibraryController *page =
            [[STScrollshotFrameLibraryController alloc] init];
        page.regionMode = self.regionMode;
        page.browseOnly = NO;
        page.modeConfigured = YES;
        STPushSettingsChild(self, page, @"长截图素材");
        return;
    }
    if (path.row == 0) {
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"只选 PNG，生成 CFG" message:@"选择图片来源" preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"从系统相册选择" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [self pickPNGFromAlbum]; }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"从文件选择" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [self pickPNGFile]; }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = table;
        sheet.popoverPresentationController.sourceRect = [table rectForRowAtIndexPath:path];
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    self.importMode=path.row;
    UTType *kind=path.row==2?UTTypeZIP:UTTypeData;
    UIDocumentPickerViewController *picker=[[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[kind] asCopy:NO];
    picker.delegate=self; picker.allowsMultipleSelection=path.row==1;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)setReading:(BOOL)reading {
    self.tableView.userInteractionEnabled=!reading;
    if (!reading) { self.navigationItem.rightBarButtonItem=nil; return; }
    UIActivityIndicatorView *v=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [v startAnimating];
    self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc] initWithCustomView:v];
}
- (NSData *)copyScopedFile:(NSURL *)url limit:(NSUInteger)limit error:(NSError **)error {
    if (![self.scopedInputURLs containsObject:url]) {
        BOOL scoped=[url startAccessingSecurityScopedResource];
        if (scoped) [self.scopedInputURLs addObject:url];
    }
    __block NSData *data=nil;
    NSError *coordinateError=nil;
    NSFileCoordinator *coordinator=[[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges error:&coordinateError byAccessor:^(NSURL *readURL){
        data=STReadFile(readURL,limit);
    }];
    if (!data && error) {
        NSString *reason=coordinateError.localizedDescription?:@"请检查文件大小、下载状态和访问权限。";
        *error=[NSError errorWithDomain:@"ScreenshotTools.Import" code:2 userInfo:@{NSLocalizedDescriptionKey:[@"读取素材失败：" stringByAppendingString:reason]}];
    }
    return data;
}
- (void)releaseInputURLs {
    for (NSURL *url in self.scopedInputURLs) [url stopAccessingSecurityScopedResource];
    [self.scopedInputURLs removeAllObjects];
}
- (void)releaseArchive {
    if (self.archiveScopeActive) [self.archiveURL stopAccessingSecurityScopedResource];
    self.archiveScopeActive=NO; self.archiveURL=nil;
}
- (void)zipError:(STZipResult)result {
    NSString *text=@"ZIP 已损坏、内容为空或压缩方式不受支持。请使用普通 ZIP。";
    switch (result) {
        case STZipLimit: text=@"ZIP 可达 8 GiB，最多 65,536 项、4,096 套。每张 PNG ≤ 24 MiB，每份 CFG ≤ 16 KiB。"; break;
        case STZipNoPair: text=@"ZIP 里没找到配套的 PNG 和 CFG。请检查同一套素材的文件名是否一致。"; break;
        case STZipLocked: text=@"请先去掉 ZIP 密码再导入。"; break;
        case STZipAmbiguous: text=@"多套素材无法按同名配对，请确保每个 .png 与对应 .cfg 文件名相同。"; break;
        default: break;
    }
    STAlert(self,text);
}
- (STZipResult)coordinateArchiveRead:(NSURL *)url operation:(STZipResult (^)(NSURL *))operation {
    __block STZipResult result=STZipInvalid;
    NSError *error=nil;
    NSFileCoordinator *coordinator=[[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges error:&error byAccessor:^(NSURL *readURL){
        result=operation(readURL);
    }];
    return error?STZipInvalid:result;
}
- (void)extractPair:(STZipPair)pair {
    NSURL *url=self.archiveURL;
    if (!url) { [self zipError:STZipInvalid]; return; }
    [self setReading:YES];
    NSString *name=[NSString stringWithUTF8String:pair.title].lastPathComponent?:@"自定义套壳";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        @autoreleasepool {
            __block STZipContent files={0};
            STZipResult result=[self coordinateArchiveRead:url operation:^STZipResult(NSURL *readURL){
                return STZipExtractFile(readURL.fileSystemRepresentation,pair,&files);
            }];
            NSData *png=nil,*cfg=nil;
            if (result==STZipOK) {
                png=[NSData dataWithBytesNoCopy:files.png length:files.pngLength freeWhenDone:YES];
                cfg=[NSData dataWithBytesNoCopy:files.cfg length:files.cfgLength freeWhenDone:YES];
            }
            dispatch_async(dispatch_get_main_queue(),^{
                [self setReading:NO]; [self releaseArchive];
                if (self.navigationController.topViewController!=self) return;
                if (result!=STZipOK) { [self zipError:result]; return; }
                [self editPNG:png config:cfg name:name identifier:nil];
            });
        }
    });
}
- (void)choosePair:(NSData *)data {
    STZipCatalog *catalog=(STZipCatalog *)data.bytes;
    if (!catalog || !catalog->count) { [self releaseArchive]; [self zipError:STZipNoPair]; return; }
    if (catalog->count==1) { [self extractPair:catalog->pairs[0]]; return; }
    STZipSetPicker *picker=[STZipSetPicker new];
    picker.catalogData=data;
    __weak typeof(self) weakSelf=self;
    picker.selectionHandler=^(STZipPair pair){ [weakSelf extractPair:pair]; };
    picker.cancelHandler=^{ [weakSelf releaseArchive]; };
    [self presentViewController:[[UINavigationController alloc] initWithRootViewController:picker] animated:YES completion:nil];
}
- (void)importArchive:(NSURL *)url {
    // Keep the security scope obtained synchronously in didPickDocumentsAtURLs.
    if (![url isEqual:self.archiveURL]) {
        [self releaseArchive];
        self.archiveURL=url;
        self.archiveScopeActive=[url startAccessingSecurityScopedResource];
    } else if (!self.archiveScopeActive) {
        self.archiveScopeActive=[url startAccessingSecurityScopedResource];
    }
    [self setReading:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        @autoreleasepool {
            NSMutableData *catalog=[NSMutableData dataWithLength:sizeof(STZipCatalog)];
            STZipResult result=[self coordinateArchiveRead:url operation:^STZipResult(NSURL *readURL){
                return STZipListFile(readURL.fileSystemRepresentation,catalog.mutableBytes);
            }];
            NSData *snapshot=result==STZipOK?[catalog copy]:nil;
            dispatch_async(dispatch_get_main_queue(),^{
                [self setReading:NO];
                if (self.navigationController.topViewController!=self) { [self releaseArchive]; return; }
                if (result!=STZipOK) { [self releaseArchive]; [self zipError:result]; return; }
                [self choosePair:snapshot];
            });
        }
    });
}
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSInteger mode=self.importMode;
    NSURL *pickedZip=(urls.count==1 && (mode==2 || [urls.firstObject.pathExtension.lowercaseString isEqual:@"zip"]))?urls.firstObject:nil;
    [self releaseInputURLs];
    if (pickedZip) {
        [self releaseArchive];
        self.archiveURL=pickedZip;
        self.archiveScopeActive=[pickedZip startAccessingSecurityScopedResource];
    } else {
        for (NSURL *url in urls) if ([url startAccessingSecurityScopedResource]) [self.scopedInputURLs addObject:url];
    }
    void (^open)(void)=^{
        if (pickedZip) { [self importArchive:pickedZip]; return; }
        if (mode==2 || urls.count!=(mode==1?2:1)) {
            [self releaseInputURLs];
            STAlert(self,@"请选择一个 ZIP，或同时选一张 PNG 和一份 CFG。"); return;
        }
        NSData *png=nil,*cfg=nil; NSString *name=nil; NSError *readError=nil;
        for (NSURL *url in urls) {
            NSString *ext=url.pathExtension.lowercaseString;
            if ([ext isEqual:@"png"]) {
                png=[self copyScopedFile:url limit:ST_PNG_LIMIT error:&readError];
                name=url.lastPathComponent.stringByDeletingPathExtension;
            } else if ([ext isEqual:@"cfg"]) cfg=[self copyScopedFile:url limit:ST_CFG_LIMIT error:&readError];
        }
        [self releaseInputURLs];
        if (!png || (mode==1 && !cfg)) {
            NSString *msg=readError.localizedDescription;
            if (!msg) msg=mode==1?@"请同时选中一张 PNG 和一份 CFG。":@"请选一张不超过 24 MiB 的 PNG 壳图。";
            STAlert(self,msg); return;
        }
        [self editPNG:png config:cfg name:name identifier:nil];
    };
    if (picker.presentingViewController) [picker dismissViewControllerAnimated:YES completion:open];
    else dispatch_async(dispatch_get_main_queue(),open);
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    [self releaseArchive];
    [self releaseInputURLs];
}
- (void)frameDetailButtonTapped:(UIButton *)sender {
    UIView *view = sender;
    while (view && ![view isKindOfClass:UITableViewCell.class]) view = view.superview;
    UITableViewCell *cell = (UITableViewCell *)view;
    NSIndexPath *path = cell ? [self.tableView indexPathForCell:cell] : nil;
    if (path) [self tableView:self.tableView accessoryButtonTappedForRowWithIndexPath:path];
}
- (UIImage *)fullFrameImageForItem:(NSDictionary *)item {
    NSString *uid=item[@"id"];
    if (!uid) {
        NSData *png=STBuiltinFramePNGData();
        return png.length ? (STReadPNG(png,0) ?: [UIImage imageWithData:png]) : nil;
    }
    NSURL *folder=STFrameFolder(uid);
    NSData *png=nil;
    if (!folder || !STReadFrameFolder(folder,&png,NULL) || !png.length) return nil;
    return STReadPNG(png,0) ?: [UIImage imageWithData:png];
}
- (UIImage *)thumbnailForFrameItem:(NSDictionary *)item {
    NSString *uid=item[@"id"];
    NSString *key=uid?:@"__builtin__";
    if (uid) {
        // 缓存键带壳图文件大小+修改时间：Filza 里删掉再放同名
        // 新素材（id 由文件夹名派生、不变）不能命中旧缩略图；
        // 文件夹已被删时直接无图，不拿缓存冒充素材还在。
        NSURL *folder=STFrameFolder(uid);
        if (!folder) return nil;
        NSString *pngName=nil;
        for (NSString *n in [NSFileManager.defaultManager
                 contentsOfDirectoryAtPath:folder.path error:nil]) {
            if (![n.pathExtension.lowercaseString isEqualToString:@"png"])
                continue;
            if ([n isEqualToString:@"frame.png"]) { pngName=n; break; }
            if (!pngName) pngName=n;
        }
        if (!pngName) return nil;
        NSDictionary *attrs=[NSFileManager.defaultManager
            attributesOfItemAtPath:
                [folder.path stringByAppendingPathComponent:pngName]
                             error:nil];
        key=[NSString stringWithFormat:@"%@|%llu|%.0f", uid,
            attrs.fileSize,
            attrs.fileModificationDate.timeIntervalSince1970];
    }
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache=[NSCache new]; cache.countLimit=48; });
    UIImage *cached=[cache objectForKey:key];
    if (cached) return cached;
    UIImage *image=[self fullFrameImageForItem:item];
    if (!image || image.size.width<=0 || image.size.height<=0) return nil;
    CGSize target=CGSizeMake(48, 48);
    UIGraphicsImageRendererFormat *fmt=[UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale=UIScreen.mainScreen.scale; fmt.opaque=NO;
    UIImage *thumb=[[[UIGraphicsImageRenderer alloc] initWithSize:target format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        // 透明底原样展示机壳，不垫灰色方砖（垫了就像被
        // 圆角矩形框住，机壳轮廓看不清）。
        CGFloat sc=MIN(target.width/image.size.width, target.height/image.size.height);
        CGFloat w=image.size.width*sc, h=image.size.height*sc;
        [image drawInRect:CGRectMake((target.width-w)/2.0, (target.height-h)/2.0, w, h)];
    }];
    if (thumb) [cache setObject:thumb forKey:key];
    return thumb;
}
- (void)viewFrameItem:(NSDictionary *)item {
    UIImage *image=[self fullFrameImageForItem:item];
    if (!image) { STAlert(self,@"读取素材失败。"); return; }
    STFramePreviewController *preview=[STFramePreviewController new];
    preview.image=image;
    preview.title=item[@"name"]?:@"查看素材";
    [self.navigationController pushViewController:preview animated:YES];
}
- (void)editFrameItem:(NSDictionary *)item {
    NSURL *dir=STFrameFolder(item[@"id"]);
    NSData *png=nil,*cfg=nil;
    if (!dir || !STReadFrameFolder(dir,&png,&cfg)) { STAlert(self,@"读取素材失败。"); return; }
    [self editPNG:png config:cfg name:item[@"name"] identifier:item[@"id"]];
}
- (void)confirmDeleteFrameItem:(NSDictionary *)item {
    NSString *uid=item[@"id"];
    BOOL fullSelected=[STSelectedFrame() isEqual:uid];
    BOOL regionSelected=[STSelectedRegionFrame() isEqual:uid];
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"删除这套素材？" message:(fullSelected||regionSelected)?@"将删除插件内的副本并切换至内置壳，原文件不受影响。":@"只删除插件内的副本，原始文件不受影响。" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action){
        dispatch_block_t remove=^{
            if ([NSFileManager.defaultManager removeItemAtURL:STFrameFolder(uid) error:nil]) {
                [self.items removeObject:item]; [self.tableView reloadData];
            } else STAlert(self,@"无法删除本地副本。");
        };
        if (!fullSelected && !regionSelected) { remove(); return; }
        // 全屏/区域哪套正用这套素材就把哪套切回内置，两套都
        // 用就都切，删完不留指向已删素材的选定。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            @autoreleasepool {
                if (fullSelected) STSetSelectedFrame(ST_BUILTIN_ID,NULL);
                if (regionSelected) STSetSelectedRegionFrame(ST_BUILTIN_ID,NULL);
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.selection=[self st_currentSelection];
                    STPost(ST_CHANGED);
                    remove();
                });
            }
        });
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)tableView:(UITableView *)table accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)path {
    if (path.section!=1 || !path.row) return;
    NSDictionary *item=self.items[path.row-1];
    UIAlertController *sheet=[UIAlertController alertControllerWithTitle:item[@"name"]?:@"套壳素材" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf=self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看素材" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf viewFrameItem:item]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重新定位 / 导出" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf editFrameItem:item]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重命名" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf renameFrameItem:item]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除素材" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a){
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf confirmDeleteFrameItem:item]; });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView=table;
    sheet.popoverPresentationController.sourceRect=[table rectForRowAtIndexPath:path];
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)editPNG:(NSData *)png config:(NSData *)cfg name:(NSString *)name identifier:(NSString *)uid {
    UIImage *image=STReadPNG(png,0);
    if(!image) { STAlert(self,@"无法读取 PNG。请选择单帧壳图，最长边 8192 像素，最多 1600 万像素。"); return; }
    CGFloat w=image.size.width,h=image.size.height;
    STQuad quad={{{w*0.1,h*0.08},{w*0.9,h*0.08},{w*0.9,h*0.92},{w*0.1,h*0.92}}};
    NSDictionary *metadata=nil; NSString *reason=nil;
    BOOL valid=!cfg || STDecodeConfig(cfg,w,h,&quad,&metadata,&reason);
    if (!uid && [metadata[@"name"] isKindOfClass:NSString.class] && [metadata[@"name"] length] && [metadata[@"name"] length]<=64)
        name=metadata[@"name"];
    STFrameEditor *editor=[STFrameEditor new];
    editor.png=png; editor.pixels=image.size; editor.frameName=name; editor.initial=quad;
    if ([metadata[@"author"] isKindOfClass:NSString.class] && [metadata[@"author"] length]<=512)
        editor.author=metadata[@"author"];
    __weak typeof(self) weakSelf=self;
    editor.completion=^(NSString *label, NSData *output) {
        [weakSelf storePNG:png config:output name:label replacing:uid];
    };
    if (valid) { [self.navigationController pushViewController:editor animated:YES]; return; }
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"无法使用这份 CFG" message:[reason stringByAppendingString:@" 也可以保留 PNG 手动定位，不会改动原始文件。"] preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"手动定位" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        [self.navigationController pushViewController:editor animated:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)renameFrameItem:(NSDictionary *)item {
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"重命名素材" message:@"套壳素材的文件夹名就是素材名，改名即重命名文件夹。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text=item[@"name"];
        field.clearButtonMode=UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf=self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [weakSelf commitRenameFrameItem:item newName:alert.textFields.firstObject.text];
    }]];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_main_queue(), ^{ [alert.textFields.firstObject becomeFirstResponder]; });
    }];
}
- (void)commitRenameFrameItem:(NSDictionary *)item newName:(NSString *)rawName {
    NSString *uid=item[@"id"];
    NSURL *dir=STFrameFolder(uid);
    if (!dir) { STAlert(self,@"找不到这套素材的文件夹。"); return; }
    NSString *newName=STSanitizeFrameFolderName(rawName);
    NSString *current=dir.lastPathComponent;
    if ([newName isEqualToString:current]) return;
    NSURL *target=[STFrameFolder(nil) URLByAppendingPathComponent:newName isDirectory:YES];
    if ([NSFileManager.defaultManager fileExistsAtPath:target.path]) { STAlert(self,@"已有一套同名素材，请换一个名字。"); return; }
    NSError *error=nil;
    if (![NSFileManager.defaultManager moveItemAtURL:dir toURL:target error:&error]) {
        STAlert(self,[NSString stringWithFormat:@"重命名失败：%@", error.localizedDescription ?: @"无法移动文件夹"]);
        return;
    }
    if ([STSelectedFrame() isEqualToString:uid])
        STSetSelectedFrame(STFrameIdentifierForFolderName(newName),NULL);
    if ([STSelectedRegionFrame() isEqualToString:uid])
        STSetSelectedRegionFrame(STFrameIdentifierForFolderName(newName),NULL);
    // 改名换了 id：新 id 自己后台预缓存，不等下次全扫。
    STPrewarmFrameDecodedCacheForIdentifier(STFrameIdentifierForFolderName(newName));
    self.selection=[self st_currentSelection];
    [self reloadItems];
    [self.tableView reloadData];
    STPost(ST_CHANGED);
}
- (void)storePNG:(NSData *)png config:(NSData *)cfg name:(NSString *)name replacing:(NSString *)old {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSURL *root=STFrameFolder(nil);
    NSString *folderName=STSanitizeFrameFolderName(name);
    NSURL *dir=old?STFrameFolder(old):nil;
    if (!dir) {
        // 重复导入同一套（同名且 PNG+CFG 逐字节一致）：复用已有
        // 素材并选用，不再生成「名字 2」序号副本。内容不同才
        // 走下面的重名加序号。
        NSURL *existing=[root URLByAppendingPathComponent:folderName isDirectory:YES];
        NSData *existPNG=nil,*existCFG=nil;
        if ([fm fileExistsAtPath:existing.path] &&
            STReadFrameFolder(existing,&existPNG,&existCFG) &&
            [existPNG isEqualToData:png] && [existCFG isEqualToData:cfg]) {
            [self.navigationController popToViewController:self animated:YES];
            [self reloadItems];
            [self.tableView reloadData];
            [self choose:STFrameIdentifierForFolderName(folderName) completion:nil];
            return;
        }
        // 新素材：文件夹名 = 素材名（重名自动加序号）
        NSString *candidate=folderName; NSInteger suffix=2;
        while ([fm fileExistsAtPath:[root URLByAppendingPathComponent:candidate].path])
            candidate=[NSString stringWithFormat:@"%@ %ld", folderName, (long)suffix++];
        dir=[root URLByAppendingPathComponent:candidate isDirectory:YES];
        if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
            dispatch_async(dispatch_get_main_queue(), ^{ STAlert(self.navigationController.topViewController,@"保存失败，请检查存储空间和素材目录权限。"); });
            return;
        }
    } else if (folderName.length && ![folderName isEqualToString:dir.lastPathComponent]) {
        // 编辑已有素材且改了名字：直接改文件夹名
        NSString *candidate=folderName; NSInteger suffix=2;
        while ([fm fileExistsAtPath:[root URLByAppendingPathComponent:candidate].path])
            candidate=[NSString stringWithFormat:@"%@ %ld", folderName, (long)suffix++];
        NSURL *target=[root URLByAppendingPathComponent:candidate isDirectory:YES];
        if ([fm moveItemAtURL:dir toURL:target error:nil]) dir=target;
    }
    // 统一文件名：清掉文件夹里原有的 png/cfg（可能是用户手放的任意名字），写入 frame.png + frame.cfg
    for (NSString *n in [fm contentsOfDirectoryAtPath:dir.path error:nil]) {
        NSString *ext=n.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"png"] || [ext isEqualToString:@"cfg"])
            [fm removeItemAtURL:[dir URLByAppendingPathComponent:n] error:nil];
    }
    BOOL ok=[png writeToURL:[dir URLByAppendingPathComponent:@"frame.png"] atomically:YES] &&
            [cfg writeToURL:[dir URLByAppendingPathComponent:@"frame.cfg"] atomically:YES];
    if (!ok) {
        dispatch_async(dispatch_get_main_queue(), ^{ STAlert(self.navigationController.topViewController,@"保存失败，请检查存储空间和素材目录权限。"); });
        return;
    }
    NSString *newID=STFrameIdentifierForFolderName(dir.lastPathComponent);
    // 新导入/编辑的素材自己后台预缓存（choose 选定也会写一份，
    // 定向补齐保证发布失败/未选定时同样有缓存）。
    STPrewarmFrameDecodedCacheForIdentifier(newID);
    [self.navigationController popToViewController:self animated:YES];
    [self reloadItems];
    [self.tableView reloadData];
    [self choose:newID completion:nil];
}
- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return path.section==1 && path.row>0;
}
- (void)tableView:(UITableView *)table commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)path {
    if (style!=UITableViewCellEditingStyleDelete || path.section!=1 || !path.row) return;
    [self confirmDeleteFrameItem:self.items[path.row-1]];
}
@end

// 套壳素材查看器：支持双指缩放 + 双击放大/还原。
@implementation STFramePreviewController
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
