#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 开始「滚动长截图」会话（仅 SpringBoard 进程，主线程调用）。
// 连续抓取屏幕画面按滚动偏移增量拼接，左侧监控窗实时预览；停止滑动约 2 秒自动完成，
// 完成后可在监控窗选择 继续 / 保留（保存到相册 cjt-n.png）/ 删除。
FOUNDATION_EXPORT void STScrollCaptureStart(void);

NS_ASSUME_NONNULL_END
