#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>

// 截图工具 URL 触发处理 App
// 仅声明 ntoria:// 协议。被链接拉起后，按链接内容通知 SpringBoard 里的插件执行：
//   · 链接包含 bj / edit  → URL编辑（等同点击悬浮「编辑」按键，编辑当前截图预览）
//   · 其它 ntoria:// 链接 → URL套壳（等同点击悬浮「套壳」按键，给当前截图预览套壳）
// 发出通知后立即退出，不显示任何界面。
@interface STURLAppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic) BOOL handled;
@end

@implementation STURLAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.backgroundColor = UIColor.clearColor;
    // 兜底：没有收到链接时也在 1 秒内退出，不留在后台。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        exit(0);
    });
    NSURL *url = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([url isKindOfClass:NSURL.class] && !self.handled) {
        self.handled = YES;
        [self deliverURL:url];
    }
    return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if (!self.handled) {
        self.handled = YES;
        [self deliverURL:url];
    }
    return YES;
}

- (void)deliverURL:(NSURL *)url {
    NSString *text = url.absoluteString.lowercaseString ?: @"";
    BOOL edit = ([text rangeOfString:@"bj"].location != NSNotFound) || ([text rangeOfString:@"edit"].location != NSNotFound);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         edit ? CFSTR("com.netskao.screenshottools.urledit") : CFSTR("com.netskao.screenshottools.urlframe"),
                                         NULL, NULL, YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        exit(0);
    });
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(STURLAppDelegate.class));
    }
}
