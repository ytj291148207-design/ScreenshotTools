#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 滚动长截图拼接核心（移植自滚动长截图 1.1.3 同线逻辑，类名改 ST 前缀
/// 防与 ScrollshotCC 同装时类名冲突）：绿通道 ZNCC 双半区匹配 + 行 profile
/// 回退、带符号 delta 反向滚动补图/prepend、首帧即可成图、单块画布原地扩展。
@interface STLongScrollStitcher : NSObject
@property (nonatomic, readonly) NSUInteger frameCount;
@property (nonatomic, readonly) NSInteger contentDistance;
@property (nonatomic, readonly) NSInteger totalRows;
@property (nonatomic, readonly) BOOL reachedLimit;
@property (nonatomic, readonly) BOOL ready;
- (BOOL)appendImage:(UIImage *)image;
- (BOOL)appendPixels:(const uint8_t *)pixels bytesPerRow:(size_t)bytesPerRow width:(int)width height:(int)height;
- (nullable UIImage *)previewImageWithMaxSize:(CGSize)size;
- (nullable UIImage *)renderedImage; // 非破坏性成图，可继续拼接
- (nullable UIImage *)finish;
@end

NS_ASSUME_NONNULL_END
