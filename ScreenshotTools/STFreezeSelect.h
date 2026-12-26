#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 冻结画面选区层：全屏定格截图 + 压暗 + 拖动框选。
// onFinish: 松手时的选区截图（全屏坐标）；onCancel: 点空白取消。
@interface STFreezeSelectController : NSObject
- (instancetype)initWithImage:(UIImage *)image;
@property(nonatomic, copy) void (^onFinish)(UIImage *crop, CGRect rectInPoints);
@property(nonatomic, copy) void (^onCancel)(void);
- (void)present;
- (void)dismiss;
+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin;
// mode: 1 标准(实时) 2 即时(松手贴图) 3 冻结(定格)
+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode;
@end

// 悬浮贴图窗口：拖动 / 缩放 / 关闭 / 长按菜单（复制、保存、分享、删除、关闭）。
@interface STPinView : NSObject
+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow;
+ (void)closeAll;
@end

NS_ASSUME_NONNULL_END
