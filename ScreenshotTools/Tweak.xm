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
// 系统手势禁用断言 + 根 VC 延后全撤），改在手势起手先
// 销毁覆盖层（含等待期拦截层，旧翻译回调一并作废）再
// %orig 放行，译文不悬在 switcher/桌面/别的 App 上，
// 回原 App 也不恢复。
// 主路是 SBFluidSwitcherViewController 的 fluid switcher
// 手势起手回调 handleFluidSwitcherGestureManager:
// didBeginGesture:（上滑回桌面/停顿进多任务/横滑切 App
// 都经它，iOS 17 头文件实证该方法存在）：旧版只 hook
// 候选类的 gestureRecognizerShouldBegin:，但多任务控制
// 器并不实现该判定方法，%ctor 的实现检查直接跳过、hook
// 从未装上，前台轮询在多任务界面里又仍认原 App 为前台，
// 译文贴片就残留叠在多任务卡片上（真机实证）。
// willBeginGestureWithType:identifier: 同为起手回调，一并
// 挂上互为备份；viewWillAppear: 兜非手势进多任务（双击
// Home 键/辅助触控/键盘快捷键）。候选逐个成组、%ctor 里
// 查类存在且实现该方法才 %init，系统改名/删类时静默跳
// 过；STFreezeSelect 的前台轮询切走即销毁再兜底。
// SBSystemGestureManager 是通用系统手势管理器、不只管
// home 手势，不 hook 它，免下拉通知中心/控制中心也误关
// 译文。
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

// fluid switcher 手势起手（主路）：上滑回桌面、停顿进多
// 任务、横滑切 App 起手即关译文再放行，贴片不进多任务
// 界面。覆盖层不在场时关闭函数直接返回，日常手势零影响。
%group STFluidSwitcherDidBeginGestureHooks
%hook SBFluidSwitcherViewController
- (void)handleFluidSwitcherGestureManager:(id)manager
                          didBeginGesture:(id)gesture {
    if (STFullscreenTranslateActive())
        STFullscreenTranslateCloseForSystemGesture();
    %orig;
}
%end
%end

%group STFluidSwitcherWillBeginGestureHooks
%hook SBFluidSwitcherViewController
- (void)willBeginGestureWithType:(long long)type
                      identifier:(id)identifier {
    if (STFullscreenTranslateActive())
        STFullscreenTranslateCloseForSystemGesture();
    %orig;
}
%end
%end

// 非手势进多任务/回桌面兜底：多任务控制器出现即关译文。
// 桌面全屏翻译时它早已出现、不重复触发；通知中心等盖住
// 再露出若触发出现回调，按切走口径关译文、不恢复。
%group STFluidSwitcherAppearHooks
%hook SBFluidSwitcherViewController
- (void)viewWillAppear:(BOOL)animated {
    if (STFullscreenTranslateActive())
        STFullscreenTranslateCloseForSystemGesture();
    %orig;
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

%ctor {
    @autoreleasepool {
        if (NSClassFromString(@"UIApplication")) {
            %init(URLSchemeHooks);
            %init(STForcedActiveStateHooks);   // 默认不改变状态；仅输入窗口期间由 gSTForceActiveState 临时报告 Active
        }
        if (NSClassFromString(@"LSApplicationWorkspace")) %init(URLWorkspaceHooks);
        if ([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) {
            if (NSClassFromString(@"SpringBoard"))
                %init(STInterfaceOrientationHooks);
            // fluid switcher 起手 hook（上滑起手关译文、放行手势）：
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
            // fluid switcher 起手/出现关译文（主路，见上）：
            // 方法存在才装，缺一不影响其余。
            if (STClassImplementsSelector(
                    @"SBFluidSwitcherViewController",
                    @selector(handleFluidSwitcherGestureManager:
                                  didBeginGesture:)))
                %init(STFluidSwitcherDidBeginGestureHooks);
            if (STClassImplementsSelector(
                    @"SBFluidSwitcherViewController",
                    @selector(willBeginGestureWithType:identifier:)))
                %init(STFluidSwitcherWillBeginGestureHooks);
            if (NSClassFromString(@"SBFluidSwitcherViewController"))
                %init(STFluidSwitcherAppearHooks);
            STInstallScreenshotOverlayObservers();
            STStartRecordingFrameMonitor();
        }
    }
}

