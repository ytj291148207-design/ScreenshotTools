#import <UIKit/UIKit.h>

@interface STEditorViewController : UIViewController
- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion;
FOUNDATION_EXPORT void STShowEditorInWindow(UIImage *image);
FOUNDATION_EXPORT void STShowEditorInWindowWithScene(UIImage *image, UIWindowScene *scene);
// 抓屏（URL / 控制中心）得到的图片：不是相册里的截图，保存后不去询问/删除“原图”
FOUNDATION_EXPORT void STShowEditorInWindowCaptured(UIImage *image);
// region=YES 表示选区图进入编辑：套壳与拉框直点套壳一致（区域套壳居中 aspect-fit）；
// NO 为整屏图，套壳走 cfg+png 原合成。
FOUNDATION_EXPORT void STShowEditorInWindowCapturedRegion(UIImage *image, BOOL region);
@end

// 编辑器预热（轻量、异步、自动合并重复调用）：会话开始时调用即可，提前解码
// 当前套壳素材与水印、预渲染编辑器工具图标，点套壳/打开编辑器时直接复用缓存。
// 只读不改选择、不打开界面；任意线程可调用。
FOUNDATION_EXPORT void STEditorPrewarm(void);
