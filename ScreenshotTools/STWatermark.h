#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>

NS_ASSUME_NONNULL_BEGIN

// Watermark support: the chosen photo lives at STWatermarkPath() (frames folder).
// Two modes (STWatermarkMode): overlay the source photo/video frame first and then
// apply the device frame (watermark stays inside the screen area), or apply the
// device frame first and overlay the watermark over the entire output image.
FOUNDATION_EXPORT BOOL STWatermarkReady(void);
FOUNDATION_EXPORT UIImage * _Nullable STWatermarkLoadImage(void);
// 预热水印图：后台读文件并强制解码填缓存（键=路径+mtime+size），
// 会话开始时调用，之后 STWatermarkLoadImage 直接命中缓存。
// 任意线程可调、重复调用无副作用；无素材时静默跳过。
FOUNDATION_EXPORT void STPrewarmWatermarkImage(void);
// Draw the watermark over a UIImage (position/scale/opacity/blend from preferences).
FOUNDATION_EXPORT UIImage * _Nullable STWatermarkApplyToImage(UIImage *base, UIImage *watermark);
// CoreImage overlay image fitted to `extent` (origin-relative), with optional
// Gaussian blur and opacity applied.
FOUNDATION_EXPORT CIImage * _Nullable STWatermarkOverlayCIImage(UIImage *watermark, CGRect extent);
// Composite the watermark (with its blend mode: 正常/叠加/滤色/柔光/高斯模糊) over base.
FOUNDATION_EXPORT CIImage * _Nullable STWatermarkCompositeCIImage(CIImage *base, UIImage * _Nullable watermark);

NS_ASSUME_NONNULL_END
