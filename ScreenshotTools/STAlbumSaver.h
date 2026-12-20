#import <UIKit/UIKit.h>
#import <Photos/Photos.h>

NS_ASSUME_NONNULL_BEGIN
// Saves into the "截屏工具" album with a continuous per-kind file name:
//   tk-n.png / pt-n.png / cjt-n.png / lptk-n.mp4
FOUNDATION_EXPORT void STSaveImageToAlbum(UIImage *image, NSString *prefix, void (^completion)(BOOL success, NSError * _Nullable error));
FOUNDATION_EXPORT void STSaveVideoToAlbum(NSURL *fileURL, NSString *prefix, void (^completion)(BOOL success, NSError * _Nullable error));
NS_ASSUME_NONNULL_END
