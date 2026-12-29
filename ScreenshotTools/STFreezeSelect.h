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
- (void)dismiss;
+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin;
+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode;
// 框选会话是否进行中（截屏入口拦截时判断：会话中再触发=取消）。
+ (BOOL)isCropActive;
+ (void)cancelCrop;
// 记录历史（kind: @"pin" 贴图 / @"copy" 复制 / @"save" 保存 /
// @"save+pin" 套壳保存并贴图 / @"longpin" 长图贴图）；
// 同图短时间重复操作去重。编辑器保存等外部路径也走这里。
// 常驻窗口 toast（编辑器复制退出后提示等）。
+ (void)showToast:(NSString *)text;
+ (void)recordHistoryImage:(UIImage *)image kind:(NSString *)kind;
// 打开历史贴图面板（URL历史入口；同 STPinView showHistory）。
+ (void)showHistory;
@end

// 键盘侠 HelloKbAI 联动：向其截图工具栏注册贴图/编辑/套壳/复制四按钮（全屏+选区）。
// 仅 SpringBoard 主线程调用；类/方法不存在（未装/旧版）静默跳过并延迟重试一次。
void STRegisterHelloKbAIButtons(void);

// 悬浮贴图：多张共存于同一窗口，保持选区原始大小与位置；
// 拖动移动、捏合缩放、双击关闭、三击保存并关闭、长按菜单、甩出关闭。
@interface STPinView : NSObject
+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow;
// 长图悬浮贴图预览：整图等比适配（宽≤屏宽 62%、高≤屏高 72%，居中略偏上）、
// 弹簧弹出、带「长」角标区分（角标仅显示、不进图），记历史 longpin；
// 拖动/捏合/双击关闭/三击保存并关闭/长按菜单与普通贴图一致。
+ (void)pinLongImage:(UIImage *)image;
// 长图套壳：壳身纵向拉长拼接（cfg 屏幕区上下段原样、中段边框平铺），
// 去向/水印/历史与普通套壳一致；透视素材退化区域套壳。
+ (void)frameLongImage:(UIImage *)image;
+ (void)closeAll;
// 重新贴出最近一张历史贴图（无历史时 toast 提示）。
+ (void)openLastSnap;
// 打开历史贴图面板（网格缩略图，点按重新贴图，长按删除）。
+ (void)showHistory;
// URL翻译：抓当前整屏直接全屏翻译原位覆盖（同底部翻译键；
// 覆盖层已在时再触发=关闭）。仅 SpringBoard 主线程调用。
+ (void)showFullscreenTranslate;
@end

NS_ASSUME_NONNULL_END
