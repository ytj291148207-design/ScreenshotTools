#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Snapper 式框选 + 贴图：单一常驻窗口承载贴图层与框选层，
// 无框选/无贴图时触摸穿透到下面的 App，不挡操作。
// 框选：拖动框选，点框内贴图，点框外取消，双击全屏；动作条跟随选区。
// mode: 1 标准(实时画面框选，确认时重新抓屏) 2 即时(有上次选区直接贴图，
//       无则框选松手贴图) 3 冻结(定格画面框选)
@interface STFreezeSelectController : NSObject
- (instancetype)initWithImage:(UIImage *)image;
@property(nonatomic, copy, nullable) void (^onFinish)(UIImage *crop, CGRect rectInPoints);
@property(nonatomic, copy, nullable) void (^onCancel)(void);
- (void)present;
- (void)dismiss;
+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin;
+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode;
@end

// 悬浮贴图：多张共存于同一窗口，保持选区原始大小与位置；
// 拖动移动、捏合缩放、双击关闭、三击保存并关闭、长按菜单、甩出关闭。
@interface STPinView : NSObject
+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow;
+ (void)closeAll;
// 重新贴出最近一张历史贴图（无历史时 toast 提示）。
+ (void)openLastSnap;
// 打开历史贴图面板（网格缩略图，点按重新贴图，长按删除）。
+ (void)showHistory;
@end

NS_ASSUME_NONNULL_END
