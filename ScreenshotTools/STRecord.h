#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Recording frame monitor (SpringBoard only).
FOUNDATION_EXPORT void STStartRecordingFrameMonitor(void);

// After a multi-screenshot result is saved, offer exact-source deletion.
FOUNDATION_EXPORT void STAskDeleteScreenshots(NSUInteger count);
FOUNDATION_EXPORT void STAskDeleteScreenshotsWithInfo(NSUInteger count, NSArray<NSData *> * _Nullable fingerprints);
FOUNDATION_EXPORT void STDeleteSourceFingerprints(NSArray<NSData *> *fingerprints, void (^completion)(BOOL ok, NSString *message));
// 同 STDeleteSourceFingerprints，但跳过 excludedIdentifiers 里的相册资产（例如刚保存的编辑结果）。
FOUNDATION_EXPORT void STDeleteSourceFingerprintsExcluding(NSArray<NSData *> *fingerprints, NSArray<NSString *> * _Nullable excludedIdentifiers, void (^completion)(BOOL ok, NSString *message));
FOUNDATION_EXPORT void STDeleteNewestScreenshotWithinExcluding(NSTimeInterval seconds, NSArray<NSString *> * _Nullable excludedIdentifiers, void (^completion)(BOOL ok, NSString *message));
FOUNDATION_EXPORT void STDeleteSourceAssetIdentifiers(NSArray<NSString *> *identifiers, void (^completion)(BOOL ok, NSString *message));
FOUNDATION_EXPORT void STResolveSourceAssetIdentifiersFromFingerprints(NSInteger retries);
FOUNDATION_EXPORT void STDeleteNewestScreenshotWithin(NSTimeInterval seconds, void (^completion)(BOOL ok, NSString *message));


// Shared top-level alert presenter for SpringBoard tweak UI.
FOUNDATION_EXPORT void STPresentSystemAlert(UIAlertController *alert);
FOUNDATION_EXPORT void STDismissSystemAlert(void);

NS_ASSUME_NONNULL_END
