#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Recording frame monitor (SpringBoard only).
FOUNDATION_EXPORT void STStartRecordingFrameMonitor(void);

// After a long screenshot is saved, ask whether to delete its source screenshots.
FOUNDATION_EXPORT void STAskDeleteScreenshots(NSUInteger count);

// Shared top-level alert presenter for SpringBoard tweak UI.
FOUNDATION_EXPORT void STPresentSystemAlert(UIAlertController *alert);
FOUNDATION_EXPORT void STDismissSystemAlert(void);

NS_ASSUME_NONNULL_END
