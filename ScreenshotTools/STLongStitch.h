#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Stitch two same-width screenshots vertically. Trims a fixed bottom composer before matching.
FOUNDATION_EXPORT void STResetLongStitchState(void);
FOUNDATION_EXPORT UIImage * _Nullable STStitchLongScreenshot(UIImage * _Nullable upper,
                                                              UIImage * _Nullable lower);

// 滚动长截图：连续传入屏幕帧，按滚动偏移增量拼成一张长图（不重复渲染整张长图）。
@interface STScrollStitcher : NSObject
@property (nonatomic, readonly) BOOL hasFirstFrame;
@property (nonatomic, readonly) BOOL ready;          // 已找到第一段滚动并建立拼接基准
@property (nonatomic, readonly) BOOL reachedLimit;   // 达到 16000 像素 / 2400 万像素上限
@property (nonatomic, readonly) NSUInteger pixelWidth;
@property (nonatomic, readonly) NSUInteger pixelHeight;
- (void)reset;
- (BOOL)appendFrame:(UIImage *)frame;   // 返回 YES 表示本次追加了新内容
- (nullable UIImage *)previewImageFittingSize:(CGSize)size;   // 监控窗缩略预览（适应 size）
- (nullable UIImage *)renderedImage;    // 全分辨率最终长图
@end

NS_ASSUME_NONNULL_END
