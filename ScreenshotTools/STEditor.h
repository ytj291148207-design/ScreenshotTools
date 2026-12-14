#import <UIKit/UIKit.h>

@interface STEditorViewController : UIViewController
- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion;
@end
