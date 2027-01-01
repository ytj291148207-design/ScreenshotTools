#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Snapper 式框选 + 贴图：单一常驻窗口承载贴图层与框选层，
// 无框选/无贴图时触摸穿透到下面的 App，不挡操作。
// 框选：拖动框选，点框内贴图，点关闭键取消（点框外不取消），双击全屏。
// mode: 1 标准(实时画面框选，确认时重新抓屏) 2 即时(每次自己拉框、
//       松手贴图) 3 冻结(定格画面框选)
@interface STFreezeSelectController : NSObject
- (instancetype)initWithImage:(UIImage *)image;
@property(nonatomic, copy, nullable) void (^onFinish)(UIImage *crop, CGRect rectInPoints);
@property(nonatomic, copy, nullable) void (^onCancel)(void);
- (void)present;
+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin;
+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode;
// 标准模式先上屏后抓兜底图（触发首帧不等整屏抓图）。
+ (void)beginStandardCrop;
// 框选会话是否进行中（截屏入口拦截时判断：会话中再触发=取消）。
+ (BOOL)isCropActive;
+ (void)cancelCrop;
// 记录历史（kind: @"pin" 贴图 / @"copy" 复制 / @"save" 保存 /
// @"save+pin" 套壳保存并贴图 / @"longpin" 长图贴图）；
// 同图短时间重复操作去重。编辑器保存等外部路径也走这里。
// 常驻窗口 toast（编辑器复制退出后提示等）。
+ (void)showToast:(NSString *)text;
// 成功小提示：自动消失胶囊，不用点确定（夕熙定）。
+ (void)showSuccessToast:(NSString *)text;
+ (void)recordHistoryImage:(UIImage *)image kind:(NSString *)kind;
// pngData 非空时历史直接写这份成品数据（URL 套壳与相册/粘贴板
// 共用一次编码），不再对同一张图二次编码。
+ (void)recordHistoryImage:(UIImage *)image kind:(NSString *)kind
                   pngData:(NSData *_Nullable)pngData;
// 打开历史贴图面板（URL历史入口；同 STPinView showHistory）。
+ (void)showHistory;
@end

// 键盘侠 HelloKbAI 联动：向其截图工具栏注册贴图/编辑/套壳/复制四按钮（全屏+选区）。
// 仅 SpringBoard 主线程调用；类/方法不存在（未装/旧版）静默跳过并延迟重试一次。
// extern "C"：Tweak.xm 是 ObjC++，裸声明会被 C++ 名字修饰导致 undefined symbol。
#ifdef __cplusplus
extern "C" {
#endif
void STRegisterHelloKbAIButtons(void);
#ifdef __cplusplus
}
#endif

// 悬浮贴图：多张共存于同一窗口，保持选区原始大小与位置；
// 拖动移动、捏合缩放、双击关闭、三击保存并关闭、长按菜单、甩出关闭。
@interface STPinView : NSObject
+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow;
// 重新贴出最近一张历史贴图（无历史时 toast 提示）。
+ (void)openLastSnap;
// 关闭全部贴图（Snapper3 close.all 入口）。
+ (void)closeAllPins;
// 打开历史贴图面板（网格缩略图，点按重新贴图，长按删除）。
+ (void)showHistory;
// URL翻译：抓当前整屏直接全屏翻译原位覆盖（同底部翻译键；
// 覆盖层已在时再触发=关闭）。仅 SpringBoard 主线程调用。
+ (void)showFullscreenTranslate;
// 全屏扫码（底部扫码键/floatingView 工具）：抓当前整屏扫码，
// 同底部扫码键口径（避状态栏、无红线）。仅 SpringBoard 主线程。
+ (void)showFullscreenScan;
// 长截图直达（floatingView 工具）：无框选会话 ping 预检后
// 发 start，未装/横屏同底部长截图键弹窗。仅 SpringBoard 主线程。
+ (void)startLongCapture;
@end

NS_ASSUME_NONNULL_END

// SpringBoard 界面方向变化对账（StayShot 式）：取消框选、
// 贴图换算保留、面板重排。仅 SpringBoard 主线程调用。
// extern "C"：调用方 Tweak.xm 是 ObjC++，定义在 STFreezeSelect.m（C 符号），
// 裸声明会被 C++ 名字修饰，链接报 undefined STSnapHandleInterfaceOrientationChanged。
#ifdef __cplusplus
extern "C" {
#endif
void STSnapHandleInterfaceOrientationChanged(void);
// 全屏翻译覆盖层（含等待期拦截层）是否在场：Tweak.xm 的
// SpringBoard fluid switcher 起手 hook 据此在上滑回主屏/后台、
// 横滑切 App 起手时先关掉译文再放行手势（滑后台可以，
// 但译文不悬在 switcher/桌面/别的 App 上、回来也不恢复）。
// 仅 SpringBoard 主线程读写。
BOOL STFullscreenTranslateActive(void);
void STFullscreenTranslateCloseForSystemGesture(void);
#ifdef __cplusplus
}
#endif
