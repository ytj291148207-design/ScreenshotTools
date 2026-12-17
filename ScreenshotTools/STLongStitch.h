#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Stitch two same-width screenshots vertically. Trims a fixed bottom composer before matching.
FOUNDATION_EXPORT void STResetLongStitchState(void);
FOUNDATION_EXPORT UIImage * _Nullable STStitchLongScreenshot(UIImage * _Nullable upper,
                                                              UIImage * _Nullable lower);

NS_ASSUME_NONNULL_END
