#import "STShared.h"
#import "STFreezeSelect.h"
#import "STRecord.h"
#import <objc/message.h>

static BOOL gSTForceActiveState = NO;   // 编辑器文字输入期间让 SpringBoard 表现为 Active（键盘需要）

// StayShot 式方向对账：hook SpringBoard 界面方向变化，
// 框选取消/贴图换算保留/面板重排（实现在 STFreezeSelect）。
%group STInterfaceOrientationHooks
%hook SpringBoard
- (void)noteInterfaceOrientationChanged:(NSInteger)orientation
                               duration:(double)duration
                             logMessage:(id)logMessage {
    %orig;
    STSnapHandleInterfaceOrientationChanged();
}
%end
%end

// 全屏翻译上滑回后台：放行系统手势，但起手先把译文关掉。
// 夕熙定版口径：滑后台/切 App 可以，翻译文字必须关掉——
// 不再拦截 home/fluid switcher 手势（旧拦截判定 return NO +
// 系统手势禁用断言 + 根 VC 延后全撤），改在手势判定里先
// 销毁覆盖层（含等待期拦截层，旧翻译回调一并作废）再
// %orig 放行，译文不悬在 switcher/桌面/别的 App 上，
// 回原 App 也不恢复。候选类逐个成组、%ctor 里查类存在
// 且实现该方法才 %init，系统改名/删类时静默跳过；万一
// 判定 hook 没命中，STFreezeSelect 的前台轮询切走即销毁
// 兜底。SBSystemGestureManager 是通用系统手势管理器、
// 不只管 home 手势，不 hook 它，免下拉通知中心/控制中心
// 也误关译文。
%group STHomeGestureFluidManagerHooks
%hook SBFluidSwitcherGestureManager
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (STFullscreenTranslateActive())
        STFullscreenTranslateCloseForSystemGesture();
    return %orig;
}
%end
%end

%group STHomeGestureFluidVCHooks
%hook SBFluidSwitcherViewController
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (STFullscreenTranslateActive())
        STFullscreenTranslateCloseForSystemGesture();
    return %orig;
}
%end
%end

%group STHomeGestureControllerHooks
%hook SBHomeGestureController
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (STFullscreenTranslateActive())
        STFullscreenTranslateCloseForSystemGesture();
    return %orig;
}
%end
%end

static BOOL STClassImplementsSelector(NSString *className, SEL selector) {
    Class cls = NSClassFromString(className);
    return cls && [cls instancesRespondToSelector:selector];
}

%group STForcedActiveStateHooks
%hook UIApplication
- (UIApplicationState)applicationState {
    if (gSTForceActiveState) return UIApplicationStateActive;
    return %orig;
}
%end
%end

void STSetForcedActiveState(BOOL forced) {
    gSTForceActiveState = forced;
}

// ---------------------------------------------------------------- 任意 App 内拦截 ntoria:// 链接
// 参考冰蓝 SnapFrame-Lite：Filter 里加入 com.apple.UIKit，tweak 注入到所有加载 UIKit 的 App，
// hook UIApplication / LSApplicationWorkspace 的 openURL：直接吞掉 ntoria:// URL 并通知 SpringBoard 处理，
// 不拉起任何 App、不切换前台，因此“当前画面”保持原样。
static NSString *STURLConfiguredLink(CFStringRef key, NSString *fallback) {
    // 读用户自定义链接；读不到（异常/无偏好）时用默认值。
    @try {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
        if ([v isKindOfClass:NSString.class]) {
            NSString *text = [(NSString *)v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (text.length) return text.lowercaseString;
        }
    } @catch (__unused NSException *e) {}
    return fallback;
}
// 0 = 不是我们的链接；1 = URL套壳；2 = URL编辑；3 = URL历史；4 = URL翻译；5 = URL标准模式；6 = URL即时模式；7 = URL冻结模式
static NSInteger STURLMatchKind(NSURL *url) {
    if (![url isKindOfClass:NSURL.class]) return 0;
    NSString *text = url.absoluteString.lowercaseString;
    if (!text.length) return 0;
    NSString *frameLink = STURLConfiguredLink(ST_URL_FRAME_LINK_KEY, @"ntonia://tk");
    NSString *editLink = STURLConfiguredLink(ST_URL_EDIT_LINK_KEY, @"ntonia://bj");
    NSString *historyLink = STURLConfiguredLink(ST_URL_HISTORY_LINK_KEY, @"ntonia://ls");
    NSString *translateLink = STURLConfiguredLink(ST_URL_TRANSLATE_LINK_KEY, @"ntonia://fy");
    NSString *standardLink = STURLConfiguredLink(ST_URL_STANDARD_LINK_KEY, @"ntonia://bzms");
    NSString *instantLink = STURLConfiguredLink(ST_URL_INSTANT_LINK_KEY, @"ntonia://jsms");
    NSString *freezeLink = STURLConfiguredLink(ST_URL_FREEZE_LINK_KEY, @"ntonia://djms");
    // 只做完整精确匹配：自定义 URL 只要有一个字母/数字/符号不对就不触发。
    // （不再接受尾部路径，也不再用 ntoria:// 前缀做兜底匹配）
    if (freezeLink.length && [text isEqualToString:freezeLink]) return 7;
    if (instantLink.length && [text isEqualToString:instantLink]) return 6;
    if (standardLink.length && [text isEqualToString:standardLink]) return 5;
    if (translateLink.length && [text isEqualToString:translateLink]) return 4;
    if (historyLink.length && [text isEqualToString:historyLink]) return 3;
    if (editLink.length && [text isEqualToString:editLink]) return 2;
    if (frameLink.length && [text isEqualToString:frameLink]) return 1;
    return 0;
}
static BOOL STURLHandleIfNeeded(NSURL *url) {
    NSInteger kind = STURLMatchKind(url);
    if (kind == 0) return NO;
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        kind == 7 ? CFSTR("com.netskao.screenshottools.urlfreeze")
        : kind == 6 ? CFSTR("com.netskao.screenshottools.urlinstant")
        : kind == 5 ? CFSTR("com.netskao.screenshottools.urlstandard")
        : kind == 4 ? CFSTR("com.netskao.screenshottools.urltranslate")
        : kind == 3 ? CFSTR("com.netskao.screenshottools.urlhistory")
        : kind == 2 ? CFSTR("com.netskao.screenshottools.urledit")
        : CFSTR("com.netskao.screenshottools.urlframe"), NULL, NULL, YES);
    return YES;
}
static BOOL STURLIsOurs(NSURL *url) {
    return STURLMatchKind(url) != 0;
}

%group URLSchemeHooks
%hook UIApplication
- (void)openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options completionHandler:(void (^)(BOOL success))completion {
    if (STURLHandleIfNeeded(url)) { if (completion) completion(YES); return; }
    %orig;
}
- (BOOL)openURL:(NSURL *)url {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
- (BOOL)canOpenURL:(NSURL *)url {
    if (STURLIsOurs(url)) return YES;
    return %orig;
}
%end
%end

%group URLWorkspaceHooks
%hook LSApplicationWorkspace
- (BOOL)openURL:(NSURL *)url withOptions:(NSDictionary *)options error:(NSError **)error {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
- (BOOL)openURL:(NSURL *)url withOptions:(NSDictionary *)options configuration:(id)configuration error:(NSError **)error {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options error:(NSError **)error {
    if (STURLHandleIfNeeded(url)) return YES;
    return %orig;
}
%end
%end

// ---------------------------------------------------------------- Sileo/Saily 长按描述翻译
// 抄 HammerIt 触发方式：Sileo/Saily 里长按插件的描述内容或更新
// 日志触发翻译。tweak 本就注入所有 UIKit App，这里只在 bundle id
// 含 sileo/saily 的进程装长按手势，其余 App 零影响。开关在
// 设置→翻译服务→SILEO/SAILY，默认开，每次触发实时读偏好。
#import "STTextServices.h"

@interface STSileoTranslateController : UIViewController
@property(nonatomic, copy) NSString *bodyText;
@end
@implementation STSileoTranslateController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"翻译";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
        target:self action:@selector(closeTapped)];
    UITextView *textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    textView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [UIFont systemFontOfSize:16];
    textView.textColor = UIColor.labelColor;
    textView.backgroundColor = UIColor.clearColor;
    textView.textContainerInset = UIEdgeInsetsMake(16, 16, 16, 16);
    textView.text = self.bodyText;
    [self.view addSubview:textView];
}
- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

@interface STSileoLongPressHandler : NSObject <UIGestureRecognizerDelegate>
@end
@implementation STSileoLongPressHandler
+ (instancetype)shared {
    static STSileoLongPressHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ handler = [STSileoLongPressHandler new]; });
    return handler;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)other {
    return YES; // 不抢 Sileo/Saily 自己的长按/滚动
}
// 收集一棵子树里可见的 UILabel/UITextView 文字（按纵坐标排序、去重）。
- (void)collectTextInView:(UIView *)view into:(NSMutableArray *)items
                     seen:(NSMutableSet *)seen {
    if (!view || view.hidden || view.alpha < 0.05) return;
    NSString *text = nil;
    if ([view isKindOfClass:UILabel.class])
        text = [(UILabel *)view text];
    else if ([view isKindOfClass:UITextView.class] &&
             ![(UITextView *)view isEditable])
        text = [(UITextView *)view text];
    text = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length >= 2 && ![seen containsObject:text]) {
        [seen addObject:text];
        CGRect frame = [view convertRect:view.bounds toView:nil];
        [items addObject:@{@"y": @(CGRectGetMinY(frame)),
                           @"x": @(CGRectGetMinX(frame)),
                           @"t": text}];
    }
    for (UIView *sub in view.subviews)
        [self collectTextInView:sub into:items seen:seen];
}
- (NSString *)joinedTextInView:(UIView *)view {
    NSMutableArray *items = [NSMutableArray array];
    [self collectTextInView:view into:items seen:[NSMutableSet set]];
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                   NSDictionary *b) {
        NSComparisonResult byY = [a[@"y"] compare:b[@"y"]];
        return byY != NSOrderedSame ? byY : [a[@"x"] compare:b[@"x"]];
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSDictionary *item in items) [lines addObject:item[@"t"]];
    return [lines componentsJoinedByString:@"\n"];
}
- (UIViewController *)rootViewController {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in [(UIWindowScene *)scene windows])
            if (candidate.isKeyWindow) window = candidate;
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    return window.rootViewController;
}
- (UIViewController *)topViewController {
    UIViewController *top = [self rootViewController];
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}
// 咱们的翻译卡是否已在呈现链上（不只看最顶层：卡上再叠了
// 系统弹窗等时也算开着）。topViewController 本就走到最顶层，
// 旧防叠检查看它的 presentedViewController 恒为空，卡开着再
// 长按会把第二张直接 present 在旧卡上面。
- (STSileoTranslateController *)presentedSileoTranslatePage {
    for (UIViewController *vc = [self rootViewController]; vc;
         vc = vc.presentedViewController) {
        if ([vc isKindOfClass:STSileoTranslateController.class])
            return (STSileoTranslateController *)vc;
        if ([vc isKindOfClass:UINavigationController.class])
            for (UIViewController *child in
                 ((UINavigationController *)vc).viewControllers)
                if ([child isKindOfClass:STSileoTranslateController.class])
                    return (STSileoTranslateController *)child;
    }
    return nil;
}
- (BOOL)sileoTranslateCardIsPresented {
    return [self presentedSileoTranslatePage] != nil;
}
- (void)presentText:(NSString *)text {
    if (!text.length) return;
    if ([self sileoTranslateCardIsPresented]) return; // 防叠第二张
    UIViewController *top = [self topViewController];
    if (!top || top.presentedViewController) return;
    STSileoTranslateController *page = [STSileoTranslateController new];
    page.bodyText = text;
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:page];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents = @[
            UISheetPresentationControllerDetent.mediumDetent,
            UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [top presentViewController:nav animated:YES completion:nil];
}
- (void)translateText:(NSString *)text {
    text = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length < 2) return;
    // 卡开着（含翻译中）再长按不重复触发；WKWebView 异步回调
    // 回来时卡已打开也在这里拦下。手动关卡后 completion 重新
    // 弹出走 presentText，不受此拦。
    if ([self sileoTranslateCardIsPresented]) return;
    if (text.length > 6000) text = [text substringToIndex:6000];
    if (STTranslateServiceValue() == STTranslateServiceSystem) {
        // 系统翻译走系统弹窗（不回传译文）：直接在 Sileo/
        // Saily 当前页面上弹系统翻译弹窗，不先弹咱们的
        // 「翻译中…」页；弹窗没打开才用咱们的页明说失败，
        // 不回退其它服务掩盖。
        UIViewController *top = [self topViewController];
        if (!STPresentSystemTranslationPopup(text, top.view))
            [self presentText:@"翻译失败：Apple Translate（弹窗）打开失败"];
        return;
    }
    [self presentText:@"翻译中…"];
    __weak typeof(self) weakSelf = self;
    // 收集的是整页 UI 标签：中文按钮/栏目名与英文描述混排。
    // 自动中英必须逐行解析——整段判定会被中文标签加权带偏
    // 定成译英文，英文描述行原样回卡片看着像没翻译。
    STTranslateTextPerLine(text, ^(NSString *translated, NSString *error) {
        STSileoLongPressHandler *strong = weakSelf;
        if (!strong) return;
        // 咱们的翻译页还在呈现链上就原地换译文（哪怕被别的
        // 弹窗盖住也不叠新卡），已被手动关掉才重新弹出。
        STSileoTranslateController *page =
            [strong presentedSileoTranslatePage];
        if (page) {
            // 兜底成功也带失败原因（「xxx，已用 DeepL」），
            // 不静默掩盖所选服务失败。
            page.bodyText = translated.length
                ? (error.length
                    ? [NSString stringWithFormat:@"%@\n\n（%@）",
                       translated, error]
                    : translated)
                : [NSString stringWithFormat:@"翻译失败：%@",
                   error.length ? error : @"未返回译文"];
            for (UIView *sub in page.view.subviews)
                if ([sub isKindOfClass:UITextView.class])
                    [(UITextView *)sub setText:page.bodyText];
        } else if (translated.length) {
            [strong presentText:error.length
                ? [NSString stringWithFormat:@"%@\n\n（%@）",
                   translated, error]
                : translated];
        }
    });
}
- (void)longPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (!STMasterEnabled() || !STSileoSailyTranslateEnabled()) return;
    if ([self sileoTranslateCardIsPresented]) return; // 卡开着不叠
    UIView *hit = [gesture.view hitTest:[gesture locationInView:gesture.view]
                              withEvent:nil];
    if (!hit) return;
    // 导航栏/标签栏/按钮上长按不触发，只认内容区。
    for (UIView *view = hit; view; view = view.superview) {
        if ([view isKindOfClass:UINavigationBar.class] ||
            [view isKindOfClass:UITabBar.class] ||
            [view isKindOfClass:UIButton.class])
            return;
        // 描述是网页时（WKWebView）取选中文字，没有选中取整页文字。
        if ([NSStringFromClass(view.class) isEqualToString:@"WKWebView"] &&
            [view respondsToSelector:
                @selector(evaluateJavaScript:completionHandler:)]) {
            __weak typeof(self) weakSelf = self;
            void (^completion)(id, NSError *) = ^(id result, NSError *error) {
                if ([result isKindOfClass:NSString.class])
                    [weakSelf translateText:(NSString *)result];
            };
            ((void (*)(id, SEL, NSString *, id))objc_msgSend)(
                view, @selector(evaluateJavaScript:completionHandler:),
                @"(window.getSelection&&window.getSelection().toString())"
                @"||document.body.innerText", completion);
            return;
        }
    }
    // 原生描述/更新日志：从长按点往上找第一层够长的文字块，
    // 层太小（单个短标签）继续往上，整页过大则用上一层结果。
    NSString *best = nil;
    NSInteger level = 0;
    for (UIView *view = hit; view && level < 6;
         view = view.superview, level++) {
        NSString *text = [self joinedTextInView:view];
        if (text.length >= 30 && text.length <= 6000) { best = text; break; }
        if (text.length > 6000) break;
        if (text.length > best.length) best = text;
    }
    if (best.length >= 2) [self translateText:best];
}
- (void)install {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in [(UIWindowScene *)scene windows])
            if (candidate.isKeyWindow) window = candidate;
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    if (!window) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self install]; });
        return;
    }
    for (UIGestureRecognizer *existing in window.gestureRecognizers)
        if ([existing isKindOfClass:UILongPressGestureRecognizer.class] &&
            existing.delegate == self)
            return; // 已装过
    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(longPressed:)];
    longPress.minimumPressDuration = 0.5;
    longPress.cancelsTouchesInView = NO;
    longPress.delegate = self;
    [window addGestureRecognizer:longPress];
}
@end

static void STInstallSileoSailyTranslateIfNeeded(void) {
    NSString *bundleID =
        NSBundle.mainBundle.bundleIdentifier.lowercaseString ?: @"";
    if (![bundleID containsString:@"sileo"] &&
        ![bundleID containsString:@"saily"])
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[STSileoLongPressHandler shared] install];
    });
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
            [[STSileoLongPressHandler shared] install];
        }];
}

%ctor {
    @autoreleasepool {
        if (NSClassFromString(@"UIApplication")) {
            %init(URLSchemeHooks);
            %init(STForcedActiveStateHooks);   // 默认不改变状态；仅输入窗口期间由 gSTForceActiveState 临时报告 Active
        }
        if (NSClassFromString(@"LSApplicationWorkspace")) %init(URLWorkspaceHooks);
        STInstallSileoSailyTranslateIfNeeded();
        if ([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) {
            if (NSClassFromString(@"SpringBoard"))
                %init(STInterfaceOrientationHooks);
            // home 手势判定 hook（上滑起手关译文、放行手势）：
            // 类存在且实现判定方法才装。
            if (STClassImplementsSelector(
                    @"SBFluidSwitcherGestureManager",
                    @selector(gestureRecognizerShouldBegin:)))
                %init(STHomeGestureFluidManagerHooks);
            if (STClassImplementsSelector(
                    @"SBFluidSwitcherViewController",
                    @selector(gestureRecognizerShouldBegin:)))
                %init(STHomeGestureFluidVCHooks);
            if (STClassImplementsSelector(
                    @"SBHomeGestureController",
                    @selector(gestureRecognizerShouldBegin:)))
                %init(STHomeGestureControllerHooks);
            STInstallScreenshotOverlayObservers();
            STStartRecordingFrameMonitor();
        }
    }
}

