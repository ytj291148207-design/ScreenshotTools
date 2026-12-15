#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface STIMKBridge : NSObject

+ (UIViewController *)makeEditorWithImage:(UIImage *)image
                                 onFinish:(void (^)(UIImage *image))onFinish
                                 onCancel:(void (^)(void))onCancel;

@end

NS_ASSUME_NONNULL_END
