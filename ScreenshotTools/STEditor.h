#import <UIKit/UIKit.h>

@interface STEditorViewController : UIViewController
- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion;
FOUNDATION_EXPORT void STShowEditorInWindow(UIImage *image);
FOUNDATION_EXPORT void STShowEditorInWindowWithScene(UIImage *image, UIWindowScene *scene);
// 抓屏（URL / 控制中心）得到的图片：不是相册里的截图，保存后不去询问/删除“原图”
FOUNDATION_EXPORT void STShowEditorInWindowCaptured(UIImage *image);
@end
