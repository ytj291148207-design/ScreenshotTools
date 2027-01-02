#import "STShared.h"
#import "STFreezeSelect.h"
#import "STRecord.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <string.h>
extern "C" void STPrewarmAllFrameDecodedCaches(void); // STFrame 落盘解码缓存补齐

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
static BOOL STIsSpringBoardProcess(void) {
    static int cached = -1;
    if (cached < 0)
        cached = [NSProcessInfo.processInfo.processName
                      isEqualToString:@"SpringBoard"] ? 1 : 0;
    return cached == 1;
}
// 命中后分发：SpringBoard 进程内（别的插件多在 SB 里呼出 URL）
// 直接调处理入口，不绕 Darwin 通知往返；其它进程发 Darwin
// 通知给 SpringBoard。旧版 SB 内也发通知、回调再 dispatch 主
// 队列 + 同步偏好 + 延时抓屏，链路一长就迟迟不出现。
static void STURLDispatchKind(NSInteger kind) {
    if (STIsSpringBoardProcess()) {
        STHandleURLKind(kind);
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        kind == 7 ? CFSTR("com.netskao.screenshottools.urlfreeze")
        : kind == 6 ? CFSTR("com.netskao.screenshottools.urlinstant")
        : kind == 5 ? CFSTR("com.netskao.screenshottools.urlstandard")
        : kind == 4 ? CFSTR("com.netskao.screenshottools.urltranslate")
        : kind == 3 ? CFSTR("com.netskao.screenshottools.urlhistory")
        : kind == 2 ? CFSTR("com.netskao.screenshottools.urledit")
        : CFSTR("com.netskao.screenshottools.urlframe"), NULL, NULL, YES);
}
static BOOL STURLHandleIfNeeded(NSURL *url) {
    NSInteger kind = STURLMatchKind(url);
    if (kind == 0) return NO;
    STURLDispatchKind(kind);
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

// ---------------------------------------------------------------- 打开路由补全
// 别的插件呼出冻结 URL 一秒后才出现：旧版只钩 UIApplication 两条
// + LSApplicationWorkspace 三参变体。别的插件在 SpringBoard 里
// 常用 LS 一参/两参、openSensitiveURL 两参，或走 FBSystemService/
// FBSOpenApplicationService 打开服务——这些路由没拦住，URL 先进
// 系统打开流程（LaunchServices 查 scheme、FrontBoard 派发）绕一
// 圈约一秒才回落到被钩的方法。照滚动长截图 ScrollshotURL 的
// 路由表补齐，命中即吞掉原地触发，不进系统流程。
// 手工装钩（不用 Logos）：逐个查方法存在 + 签名（返回 BOOL、
// 参数全对象）才装，系统改名/签名不符静默跳过，绝不崩。
typedef BOOL (*STLSOneIMP)(id, SEL, NSURL *);
typedef BOOL (*STLSTwoIMP)(id, SEL, NSURL *, NSDictionary *);
typedef BOOL (*STLSThreeIMP)(id, SEL, NSURL *, NSDictionary *, NSError **);
typedef BOOL (*STLSConfigIMP)(id, SEL, NSURL *, NSDictionary *, id, NSError **);
static STLSOneIMP gOrigLSOpenOne = NULL;
static STLSTwoIMP gOrigLSOpenTwo = NULL;
static STLSThreeIMP gOrigLSOpenThree = NULL;
static STLSConfigIMP gOrigLSOpenConfig = NULL;
static STLSTwoIMP gOrigLSSensitiveTwo = NULL;
static STLSThreeIMP gOrigLSSensitiveThree = NULL;
static STLSOneIMP gOrigLSCanOpenOne = NULL;
static STLSTwoIMP gOrigLSCanOpenTwo = NULL;

static BOOL STLSOpenOneHook(id self, SEL _cmd, NSURL *url) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigLSOpenOne ? gOrigLSOpenOne(self, _cmd, url) : NO;
}
static BOOL STLSOpenTwoHook(id self, SEL _cmd, NSURL *url, NSDictionary *options) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigLSOpenTwo ? gOrigLSOpenTwo(self, _cmd, url, options) : NO;
}
static BOOL STLSOpenThreeHook(id self, SEL _cmd, NSURL *url, NSDictionary *options, NSError **error) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigLSOpenThree ? gOrigLSOpenThree(self, _cmd, url, options, error) : NO;
}
static BOOL STLSOpenConfigHook(id self, SEL _cmd, NSURL *url, NSDictionary *options, id configuration, NSError **error) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigLSOpenConfig ? gOrigLSOpenConfig(self, _cmd, url, options, configuration, error) : NO;
}
static BOOL STLSSensitiveTwoHook(id self, SEL _cmd, NSURL *url, NSDictionary *options) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigLSSensitiveTwo ? gOrigLSSensitiveTwo(self, _cmd, url, options) : NO;
}
static BOOL STLSSensitiveThreeHook(id self, SEL _cmd, NSURL *url, NSDictionary *options, NSError **error) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigLSSensitiveThree ? gOrigLSSensitiveThree(self, _cmd, url, options, error) : NO;
}
static BOOL STLSCanOpenOneHook(id self, SEL _cmd, NSURL *url) {
    if (STURLIsOurs(url)) return YES;
    return gOrigLSCanOpenOne ? gOrigLSCanOpenOne(self, _cmd, url) : NO;
}
static BOOL STLSCanOpenTwoHook(id self, SEL _cmd, NSURL *url, NSDictionary *options) {
    if (STURLIsOurs(url)) return YES;
    return gOrigLSCanOpenTwo ? gOrigLSCanOpenTwo(self, _cmd, url, options) : NO;
}

// 方法签名校验：返回 BOOL/char、参数个数对、每个参数都是对象
// （@/#，error 出参 ^@ 放行）。混有标量参数的方法绝不钩——
// ARC 会把 BOOL 参数当对象 retain 崩进程（滚动长截图 .ips 教训）。
static BOOL STMethodIsBoolObjectArgs(Method method, NSUInteger expectedArgs) {
    if (!method) return NO;
    const char *enc = method_getTypeEncoding(method);
    if (!enc || (enc[0] != 'B' && enc[0] != 'c')) return NO;
    if (method_getNumberOfArguments(method) != expectedArgs + 2) return NO;
    for (NSUInteger i = 0; i < expectedArgs; i++) {
        char argType[16] = {0};
        method_getArgumentType(method, (unsigned)(i + 2),
                               argType, sizeof(argType));
        const char *p = argType;
        while (*p == 'r' || *p == 'n' || *p == 'N' || *p == 'o' ||
               *p == 'O' || *p == 'R' || *p == 'V') p++;
        if (*p == '^') p++; // NSError ** 出参
        if (*p != '@' && *p != '#') return NO;
    }
    return YES;
}
static void STHookMethodChecked(Class cls, SEL sel, IMP replacement,
                                IMP *original, NSUInteger expectedArgs) {
    if (!cls || !original || *original) return;
    Method method = class_getInstanceMethod(cls, sel);
    if (!STMethodIsBoolObjectArgs(method, expectedArgs)) return;
    *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
}
static BOOL STMethodDefinedInClass(Class cls, SEL sel) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { found = YES; break; }
    }
    free(methods);
    return found;
}

// SpringBoard 代理入口：系统打开流程回落到 SB 时走这里，拦住
// 原地触发。只钩 SpringBoard 自己实现的方法，继承来的不碰
// （改父类实现会影响所有子类）。
typedef BOOL (*STSBOpenURLIMP)(id, SEL, id, NSURL *, NSDictionary *);
static STSBOpenURLIMP gOrigSBOpenURL = NULL;
static BOOL STSBOpenURLHook(id self, SEL _cmd, id application,
                            NSURL *url, NSDictionary *options) {
    if (STURLHandleIfNeeded(url)) return YES;
    return gOrigSBOpenURL ? gOrigSBOpenURL(self, _cmd, application, url, options) : NO;
}

// FB 打开服务（FBSystemService/FBSOpenApplicationService/
// SBApplicationController）：参数/返回值一律 void* 原样透传，
// ARC 不 retain 参数、也不把 BOOL 返回寄存器当对象 retain。
// 只看首参（NSURL 或 URL 字符串），其余参数不碰、不递归翻
// options。签名全对象才钩（校验同上，返回 void/对象/BOOL）。
typedef void *(*STFBTwoIMP)(id, SEL, void *, void *);
typedef void *(*STFBThreeIMP)(id, SEL, void *, void *, void *);
typedef void *(*STFBFourIMP)(id, SEL, void *, void *, void *, void *);
static NSMutableDictionary<NSString *, NSValue *> *gSTFBOrig = nil;
static IMP STFBOrigFor(id self, SEL _cmd) {
    for (Class c = [self class]; c; c = class_getSuperclass(c)) {
        NSValue *v = gSTFBOrig[[NSString stringWithFormat:@"%@|%@",
            NSStringFromClass(c), NSStringFromSelector(_cmd)]];
        if (v) return (IMP)v.pointerValue;
    }
    return NULL;
}
static BOOL STLooksLikeObject(void *obj) {
    uintptr_t v = (uintptr_t)obj;
    return v > 0x100000000ULL && (v & 0x7) == 0;
}
static NSInteger STFBFirstArgKind(void *ptr) {
    if (!STLooksLikeObject(ptr)) return 0;
    __unsafe_unretained id obj = (__bridge id)ptr;
    if ([obj isKindOfClass:NSURL.class]) return STURLMatchKind(obj);
    if ([obj isKindOfClass:NSString.class] &&
        [(NSString *)obj containsString:@"://"])
        return STURLMatchKind([NSURL URLWithString:obj]);
    return 0;
}
static void STFBCallCompletion(void *ptr) {
    if (!STLooksLikeObject(ptr)) return;
    __unsafe_unretained id c = (__bridge id)ptr;
    if ([c isKindOfClass:NSClassFromString(@"NSBlock")])
        ((void (^)(BOOL, id))c)(YES, nil);
}
static void *STFBOpenTwoHook(id self, SEL _cmd, void *a, void *b) {
    NSInteger kind = STFBFirstArgKind(a);
    if (kind) { STURLDispatchKind(kind); return NULL; }
    IMP orig = STFBOrigFor(self, _cmd);
    return orig ? ((STFBTwoIMP)orig)(self, _cmd, a, b) : NULL;
}
static void *STFBOpenThreeHook(id self, SEL _cmd, void *a, void *b, void *c) {
    NSInteger kind = STFBFirstArgKind(a);
    if (kind) {
        STURLDispatchKind(kind);
        if ([NSStringFromSelector(_cmd) containsString:@"completion"])
            STFBCallCompletion(c);
        return NULL;
    }
    IMP orig = STFBOrigFor(self, _cmd);
    return orig ? ((STFBThreeIMP)orig)(self, _cmd, a, b, c) : NULL;
}
static void *STFBOpenFourHook(id self, SEL _cmd, void *a, void *b,
                              void *c, void *d) {
    NSInteger kind = STFBFirstArgKind(a);
    if (kind) {
        STURLDispatchKind(kind);
        if ([NSStringFromSelector(_cmd) containsString:@"completion"])
            STFBCallCompletion(d);
        return NULL;
    }
    IMP orig = STFBOrigFor(self, _cmd);
    return orig ? ((STFBFourIMP)orig)(self, _cmd, a, b, c, d) : NULL;
}
// FB 方法签名校验：返回 void/对象/BOOL，参数全对象。
static BOOL STFBMethodSignatureOK(Method method, NSUInteger expectedArgs) {
    if (!method) return NO;
    const char *enc = method_getTypeEncoding(method);
    if (!enc || (enc[0] != 'v' && enc[0] != '@' && enc[0] != 'B' &&
                 enc[0] != 'c')) return NO;
    if (method_getNumberOfArguments(method) != expectedArgs + 2) return NO;
    for (NSUInteger i = 0; i < expectedArgs; i++) {
        char argType[16] = {0};
        method_getArgumentType(method, (unsigned)(i + 2),
                               argType, sizeof(argType));
        const char *p = argType;
        while (*p == 'r' || *p == 'n' || *p == 'N' || *p == 'o' ||
               *p == 'O' || *p == 'R' || *p == 'V') p++;
        if (*p != '@' && *p != '#') return NO;
    }
    return YES;
}
static void STHookFBMethod(Class cls, NSString *selectorName, IMP replacement) {
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (!cls || !STMethodDefinedInClass(cls, sel)) return;
    NSUInteger args = [selectorName componentsSeparatedByString:@":"].count - 1;
    Method method = class_getInstanceMethod(cls, sel);
    if (!STFBMethodSignatureOK(method, args)) return;
    if (!gSTFBOrig) gSTFBOrig = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithFormat:@"%@|%@",
        NSStringFromClass(cls), selectorName];
    if (gSTFBOrig[key]) return;
    gSTFBOrig[key] = [NSValue valueWithPointer:(void *)method_getImplementation(method)];
    method_setImplementation(method, replacement);
}

static void STInstallExtraURLHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    Class lsClass = objc_getClass("LSApplicationWorkspace");
    if (!lsClass) {
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
               RTLD_LAZY | RTLD_GLOBAL);
        lsClass = objc_getClass("LSApplicationWorkspace");
    }
    if (lsClass) {
        STHookMethodChecked(lsClass, sel_registerName("openURL:"),
            (IMP)STLSOpenOneHook, (IMP *)&gOrigLSOpenOne, 1);
        STHookMethodChecked(lsClass, sel_registerName("openURL:withOptions:"),
            (IMP)STLSOpenTwoHook, (IMP *)&gOrigLSOpenTwo, 2);
        STHookMethodChecked(lsClass, sel_registerName("openURL:withOptions:error:"),
            (IMP)STLSOpenThreeHook, (IMP *)&gOrigLSOpenThree, 3);
        STHookMethodChecked(lsClass, sel_registerName("openURL:withOptions:configuration:error:"),
            (IMP)STLSOpenConfigHook, (IMP *)&gOrigLSOpenConfig, 4);
        STHookMethodChecked(lsClass, sel_registerName("openSensitiveURL:withOptions:"),
            (IMP)STLSSensitiveTwoHook, (IMP *)&gOrigLSSensitiveTwo, 2);
        STHookMethodChecked(lsClass, sel_registerName("openSensitiveURL:withOptions:error:"),
            (IMP)STLSSensitiveThreeHook, (IMP *)&gOrigLSSensitiveThree, 3);
        STHookMethodChecked(lsClass, sel_registerName("canOpenURL:"),
            (IMP)STLSCanOpenOneHook, (IMP *)&gOrigLSCanOpenOne, 1);
        STHookMethodChecked(lsClass, sel_registerName("canOpenURL:withOptions:"),
            (IMP)STLSCanOpenTwoHook, (IMP *)&gOrigLSCanOpenTwo, 2);
    }
    if (!STIsSpringBoardProcess()) return;
    Class sbClass = objc_getClass("SpringBoard");
    SEL sbSel = sel_registerName("application:openURL:options:");
    if (sbClass && STMethodDefinedInClass(sbClass, sbSel))
        STHookMethodChecked(sbClass, sbSel, (IMP)STSBOpenURLHook,
                            (IMP *)&gOrigSBOpenURL, 3);
    for (NSString *cn in @[@"FBSystemService", @"FBSOpenApplicationService",
                           @"SBApplicationController"]) {
        Class fc = objc_getClass(cn.UTF8String);
        if (!fc) continue;
        for (NSString *sn in @[@"openURL:options:", @"openURL:withOptions:"])
            STHookFBMethod(fc, sn, (IMP)STFBOpenTwoHook);
        for (NSString *sn in @[@"openApplication:options:completion:",
                               @"openURL:options:completion:",
                               @"openURL:withOptions:completion:"])
            STHookFBMethod(fc, sn, (IMP)STFBOpenThreeHook);
        for (NSString *sn in @[@"openURL:options:originator:completion:",
                               @"openApplication:options:originator:completion:",
                               @"openURL:withOptions:originator:completion:"])
            STHookFBMethod(fc, sn, (IMP)STFBOpenFourHook);
    }
}

// ---------------------------------------------------------------- 设置重开自动推回插件页
// 真机实证：插件子页回桌面后重开设置，系统只恢复到系统设置
// 首页，插件首页那层也被重置掉，要重新找插件点进去才恢复
// 子页。设置 bundle 那时还没加载、恢复代码没机会跑；tweak
// 经 UIKit 过滤本就注入设置进程，由这里在设置露脸前
// （WillEnterForeground/冷启动 DidFinishLaunching）把插件
// 首页+子页全链一次 setViewControllers 落位。旧逻辑挂
// DidBecomeActive 才推首页、首页 appear 再恢复子页，系统
// 设置首页先露一帧、插件首页再闪一帧（真机实证怪怪的）；
// 露脸前一次落全链，重开就是离开时那页，不闪、不推。
// 只在保存路径非空且半小时内（时间戳由 Settings.m 保存时
// 写、进后台刷新）才推：隔天开设置找 Wi-Fi 不被拽进插件；
// 手动退出插件/返回插件首页时路径已被清，不会误推。栈里
// 已有插件页（进程没死、只是切回来）或已进系统子页
// （Wi-Fi 等，栈深 >1）一律不动。
static BOOL gSTSettingsRestoreAttempted;
static NSInteger gSTSettingsRestoreTries;
static NSArray<NSString *> *STSettingsFreshSavedPath(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id path = CFBridgingRelease(CFPreferencesCopyAppValue(
        CFSTR("STSettingsNavPath"), ST_DOMAIN));
    if (![path isKindOfClass:NSArray.class] || ![path count])
        return nil;
    id savedAt = CFBridgingRelease(CFPreferencesCopyAppValue(
        CFSTR("STSettingsNavSavedAt"), ST_DOMAIN));
    if (![savedAt isKindOfClass:NSNumber.class]) return nil;
    NSTimeInterval age = [NSDate date].timeIntervalSince1970 -
        [savedAt doubleValue];
    return (age >= 0 && age < 30 * 60) ? path : nil;
}
// 子页白名单与 Settings.m STSettingsNavControllerForName
// 同口径（那边是首页 appear 时的兜底恢复）：表格页
// PSListController 原生 init、普通页 init，
// 不可恢复页截断停上一层。
// 两处名单必须同步改，漏一处这边落位就少一层。
static UIViewController *STSettingsPageForName(NSString *name) {
    static NSSet<NSString *> *tableNames;
    static NSSet<NSString *> *plainNames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tableNames = [NSSet setWithArray:@[
            @"STTriggerModeController",
            @"STStatusBarLeftController", @"STStatusBarRightController",
            @"STFrameSettingsController", @"STFrameChoiceController",
            @"STRecordFrameSettingsController",
            @"STFrameLibraryController",
            @"STScrollshotFrameLibraryController",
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
        return [[cls alloc] init];
    if ([plainNames containsObject:name]) return [[cls alloc] init];
    return nil;
}
// 设置 bundle 未加载时手动加载：jbroot 从本 dylib 自身路径
// 推导（无根 /var/jb、隐根随机 jbroot、rootful 空前缀同一
// 口径），推不出再试 /var/jb 与空前缀。
static Class STSettingsHomeClass(void) {
    Class cls = NSClassFromString(@"ScreenshotToolsSettingsController");
    if (cls) return cls;
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    Dl_info info;
    if (dladdr((const void *)STSettingsHomeClass, &info) &&
        info.dli_fname) {
        NSString *path = [NSString stringWithUTF8String:info.dli_fname];
        for (NSString *marker in @[@"/Library/MobileSubstrate/",
                                   @"/usr/lib/TweakInject/",
                                   @"/Library/TweakInject/"]) {
            NSRange r = [path rangeOfString:marker];
            if (r.location != NSNotFound) {
                [roots addObject:[path substringToIndex:r.location]];
                break;
            }
        }
    }
    [roots addObjectsFromArray:@[@"/var/jb", @""]];
    for (NSString *root in roots) {
        NSString *bundlePath = [root stringByAppendingString:
            @"/Library/PreferenceBundles/"
            @"ScreenshotToolsSettings.bundle"];
        NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
        if (bundle && [bundle load]) break;
    }
    return NSClassFromString(@"ScreenshotToolsSettingsController");
}
// 在窗口层级里找设置根导航：栈深 1（停在系统设置首页）、
// 栈里没有插件页的导航控制器；多个候选（iPad 分屏）优先
// 栈顶类名像设置列表的。
static UINavigationController *STSettingsRootNav(void) {
    NSMutableArray<UIViewController *> *queue = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows)
            if (window.rootViewController)
                [queue addObject:window.rootViewController];
    }
    NSMutableArray<UINavigationController *> *candidates =
        [NSMutableArray array];
    while (queue.count) {
        UIViewController *vc = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([vc isKindOfClass:UINavigationController.class]) {
            UINavigationController *nav = (UINavigationController *)vc;
            BOOL hasPluginPage = NO;
            for (UIViewController *page in nav.viewControllers)
                if ([NSStringFromClass(page.class) hasPrefix:@"ST"] ||
                    [NSStringFromClass(page.class) hasPrefix:
                        @"ScreenshotTools"])
                    hasPluginPage = YES;
            if (!hasPluginPage && nav.viewControllers.count == 1 &&
                nav.view.window)
                [candidates addObject:nav];
        }
        [queue addObjectsFromArray:vc.childViewControllers];
        if (vc.presentedViewController)
            [queue addObject:vc.presentedViewController];
    }
    for (UINavigationController *nav in candidates) {
        NSString *top = NSStringFromClass(
            nav.topViewController.class);
        if ([top containsString:@"Prefs"] ||
            [top containsString:@"Settings"] ||
            [top containsString:@"List"] ||
            [top containsString:@"Root"])
            return nav;
    }
    return candidates.firstObject;
}
static void STSettingsRestoreAttempt(void) {
    if (gSTSettingsRestoreAttempted) return;
    NSArray<NSString *> *path = STSettingsFreshSavedPath();
    if (!path) {
        gSTSettingsRestoreAttempted = YES;
        return;
    }
    UINavigationController *nav = STSettingsRootNav();
    // 窗口/导航还没建好或顶上有弹窗（密码等）：等下一时机
    // 重试，免把恢复机会一次耗掉；但重试封顶，用户已点进
    // 系统子页（Wi-Fi 等）就放弃本次，不在之后回首页时又
    // 把人拽走。重试只挂露脸前/刚露脸的通知，不再延时
    // 0.3/0.8s 推——延时推正是界面已露出来后闪一下。
    if (!nav || nav.topViewController.presentedViewController) {
        if (++gSTSettingsRestoreTries >= 4)
            gSTSettingsRestoreAttempted = YES;
        return;
    }
    Class cls = STSettingsHomeClass();
    if (!cls) return;
    UIViewController *home = [[cls alloc] init];
    if (!home) return;
    gSTSettingsRestoreAttempted = YES;
    // 首页+子页全链一次落位：不先推首页再等它 appear 恢复
    // 子页（中间帧就是闪）。子页 appear 时按当时栈重存
    // 同一条链，保存不丢；首页不是栈顶，它的恢复不触发。
    NSMutableArray<UIViewController *> *stack =
        [nav.viewControllers mutableCopy];
    [stack addObject:home];
    for (id name in path) {
        if (![name isKindOfClass:NSString.class]) break;
        UIViewController *next = STSettingsPageForName(name);
        if (!next) break; // 不可恢复页截断，停在上一层
        [stack addObject:next];
    }
    [nav setViewControllers:stack animated:NO];
}
static void STInstallSettingsRestore(void) {
    if (![NSBundle.mainBundle.bundleIdentifier
            isEqualToString:@"com.apple.Preferences"])
        return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
            gSTSettingsRestoreAttempted = NO;
            gSTSettingsRestoreTries = 0;
        }];
    // 主时机露脸前：回桌面重开走 WillEnterForeground（转场
    // 还没露界面），杀进程冷启动走 DidFinishLaunching（启动
    // 图还盖着）。此刻落位，第一帧就是离开时那页。
    // DidBecomeActive 只作兜底（前两个时机导航没建好时），
    // 立即试、不延时；已落位/路径不新鲜时直接返回零副作用。
    for (NSNotificationName name in @[
            UIApplicationWillEnterForegroundNotification,
            UIApplicationDidFinishLaunchingNotification,
            UIApplicationDidBecomeActiveNotification]) {
        [center addObserverForName:name object:nil
            queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *note) {
                STSettingsRestoreAttempt();
                // 同一轮 runloop 内导航刚建好一半时下一轮再试，
                // 仍赶在露脸/转场完成前，不用延时推。
                dispatch_async(dispatch_get_main_queue(), ^{
                    STSettingsRestoreAttempt();
                });
            }];
    }
}

%ctor {
    @autoreleasepool {
        if (NSClassFromString(@"UIApplication")) {
            %init(URLSchemeHooks);
            %init(STForcedActiveStateHooks);   // 默认不改变状态；仅输入窗口期间由 gSTForceActiveState 临时报告 Active
        }
        STInstallExtraURLHooks(); // LS 全变体 + SB 代理 + FB 打开服务（手工签名校验装钩）
        STInstallSettingsRestore(); // 设置进程内：重开设置自动推回插件页（非设置进程直接返回）
        STInstallFloatingViewSortTools(); // 设置进程内：八工具进 floatingView arc工具栏排序（非设置进程直接返回）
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
            // 安装/重装后套壳素材解码缓存补齐：夕熙定版等系统
            // 通知桌面起来（DidFinishLaunching）后 15 秒再开始，
            // 不抢启动；通知错过（启动后注入）时 15 秒兜底。
            // 只挂通知/定时器，不在 %ctor 碰 UIScreen。
            {
                __block BOOL launchReady = NO;
                __block id launchObserver = nil;
                launchObserver = [NSNotificationCenter.defaultCenter
                    addObserverForName:
                        UIApplicationDidFinishLaunchingNotification
                                object:nil
                                 queue:NSOperationQueue.mainQueue
                            usingBlock:^(__unused NSNotification *note) {
                    [NSNotificationCenter.defaultCenter
                        removeObserver:launchObserver];
                    if (launchReady) return;
                    launchReady = YES;
                    dispatch_after(
                        dispatch_time(DISPATCH_TIME_NOW,
                                      (int64_t)(15 * NSEC_PER_SEC)),
                        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                            STPrewarmAllFrameDecodedCaches();
                        });
                }];
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW,
                                  (int64_t)(15 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        [NSNotificationCenter.defaultCenter
                            removeObserver:launchObserver];
                        if (launchReady) return;
                        launchReady = YES;
                        dispatch_async(
                            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                            ^{
                                STPrewarmAllFrameDecodedCaches();
                            });
                    });
            }
        }
    }
}

