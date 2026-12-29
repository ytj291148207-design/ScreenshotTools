#import "STShared.h"
#import "STRecord.h"
#import <objc/message.h>

static BOOL gSTForceActiveState = NO;   // 编辑器文字输入期间让 SpringBoard 表现为 Active（键盘需要）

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
// 0 = 不是我们的链接；1 = URL套壳；2 = URL编辑；3 = URL历史；4 = URL翻译；5 = URL标准模式；6 = URL冻结模式
static NSInteger STURLMatchKind(NSURL *url) {
    if (![url isKindOfClass:NSURL.class]) return 0;
    NSString *text = url.absoluteString.lowercaseString;
    if (!text.length) return 0;
    NSString *frameLink = STURLConfiguredLink(ST_URL_FRAME_LINK_KEY, @"ntonia://tk");
    NSString *editLink = STURLConfiguredLink(ST_URL_EDIT_LINK_KEY, @"ntonia://bj");
    NSString *historyLink = STURLConfiguredLink(ST_URL_HISTORY_LINK_KEY, @"ntonia://ls");
    NSString *translateLink = STURLConfiguredLink(ST_URL_TRANSLATE_LINK_KEY, @"ntonia://fy");
    NSString *standardLink = STURLConfiguredLink(ST_URL_STANDARD_LINK_KEY, @"ntonia://bzms");
    NSString *freezeLink = STURLConfiguredLink(ST_URL_FREEZE_LINK_KEY, @"ntonia://djms");
    // 只做完整精确匹配：自定义 URL 只要有一个字母/数字/符号不对就不触发。
    // （不再接受尾部路径，也不再用 ntoria:// 前缀做兜底匹配）
    if (freezeLink.length && [text isEqualToString:freezeLink]) return 6;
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
        kind == 6 ? CFSTR("com.netskao.screenshottools.urlfreeze")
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
            STInstallScreenshotOverlayObservers();
            STStartRecordingFrameMonitor();
        }
    }
}

