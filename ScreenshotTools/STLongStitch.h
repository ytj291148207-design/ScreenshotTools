#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Stitch two same-width screenshots vertically. The lower screenshot must share
// a reliably matched visible region with the upper one; otherwise returns nil.
FOUNDATION_EXPORT void STResetLongStitchState(void);
FOUNDATION_EXPORT UIImage * _Nullable STStitchLongScreenshot(UIImage * _Nullable upper,
                                                              UIImage * _Nullable lower);

NS_ASSUME_NONNULL_END
