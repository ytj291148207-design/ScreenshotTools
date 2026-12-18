#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>

NS_ASSUME_NONNULL_BEGIN

// Watermark support: the chosen photo lives at STWatermarkPath() (frames folder).
// Two modes (STWatermarkMode): overlay the source photo/video frame first and then
// apply the device frame (watermark stays inside the screen area), or apply the
// device frame first and overlay the watermark over the entire output image.
FOUNDATION_EXPORT BOOL STWatermarkReady(void);
FOUNDATION_EXPORT UIImage * _Nullable STWatermarkLoadImage(void);
// Draw the watermark over a UIImage (centered, scaled/opacity from preferences).
FOUNDATION_EXPORT UIImage * _Nullable STWatermarkApplyToImage(UIImage *base, UIImage *watermark);
// CoreImage overlay image fitted to `extent` (origin-relative), with opacity applied.
FOUNDATION_EXPORT CIImage * _Nullable STWatermarkOverlayCIImage(UIImage *watermark, CGRect extent);

NS_ASSUME_NONNULL_END
