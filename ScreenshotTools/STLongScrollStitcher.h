#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 滚动长截图拼接核心 v2（移植自滚动长截图 1.1.5，类名改 ST 前缀防与
/// ScrollshotCC 同装时类名冲突）：192px 宽灰度降采样 ZNCC 匹配 + 速度
/// 预测窗口搜索 + 全分辨率精修 + 匹配失败速度硬拼、上下快滑、写入带
/// 25%–75%、预览直接抽样、首帧即可成图。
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
