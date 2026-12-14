#import <UIKit/UIKit.h>

@interface STEditorViewController : UIViewController
- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion;
FOUNDATION_EXPORT void STShowEditorInWindow(UIImage *image);
FOUNDATION_EXPORT void STShowEditorInWindowWithScene(UIImage *image, UIWindowScene * _Nullable scene);
@end
