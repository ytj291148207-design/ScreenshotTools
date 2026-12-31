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

@interface STFrameLibraryController : PSListController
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
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"套壳素材" message:text preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
