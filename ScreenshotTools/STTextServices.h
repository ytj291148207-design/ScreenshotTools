// OCR / 翻译服务：系统 Vision 本地、百度/腾讯 OCR，谷歌/有道/百度翻译。
// 服务选择与密钥来自 STShared.h 偏好（设置页「OCR服务」「翻译服务」）。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// text 为识别结果（nil = 未识别到）；message 为需 toast 提示的原因
// （在线服务未填密钥/失败而回退 Vision、未识别到文字等），无则 nil。
// completion 在主线程回调。
typedef void (^STOCRCompletion)(NSString * _Nullable text,
                                NSString * _Nullable message);
FOUNDATION_EXPORT void STOCRRecognize(UIImage *image, STOCRCompletion completion);

// 带坐标 OCR（底部全屏翻译原位覆盖用）：恒走守护 Vision（云端
// 服务无坐标）。segments 为 [{t,x,y,w,h}]，坐标为图片归一化
// Vision 坐标（原点左下）；为空时 message 为 toast 原因。
typedef void (^STOCRBoxesCompletion)(
    NSArray<NSDictionary *> *segments, NSString * _Nullable message);
FOUNDATION_EXPORT void STOCRRecognizeBoxes(UIImage *image,
                                           STOCRBoxesCompletion completion);

// translated 为译文（nil = 失败）；errorMessage 为失败原因（成功时 nil）。
// completion 在主线程回调。
typedef void (^STTranslateCompletion)(NSString * _Nullable translated,
                                      NSString * _Nullable errorMessage);
// 目标语言选自动中英（默认）时按整段解析：中文译英文、
// 其余译简中（卡片/选区口径）；全屏逐段见 InPlace。
FOUNDATION_EXPORT void STTranslateText(NSString *text,
                                       STTranslateCompletion completion);

// 逐行解析自动中英：入参是换行分隔的多行文本时逐行定有效
// 目标，中文行译英文、英文/其它行译简中。Sileo/Saily 长按
// 收集的是整页 UI 标签（中文按钮/栏目名与英文描述混排），
// 整段判定会被中文标签带偏翻成英文、英文描述原样回卡片，
// 故 Sileo 走逐行；选固定语言时与 STTranslateText 一致。
FOUNDATION_EXPORT void STTranslateTextPerLine(
    NSString *text, STTranslateCompletion completion);

// 设置页翻译测试专用：不吃 120 秒失败缓存，每次真试所选
// 服务并报错；普通翻译用 STTranslateText 保留缓存。
FOUNDATION_EXPORT void STTranslateTextForTest(
    NSString *text, STTranslateCompletion completion);

// 全屏原位翻译专用：译文必须回传才能贴回原文位置。目标
// 语言选自动中英（默认）时逐段解析（入参段间换行分隔）：
// 中文段译英文、其余段译简中，同屏混排各译各的。选
// 「Apple Translate（弹窗）」时改走「Apple Translate（原生）」
// 直连引擎回填，原生超时/失败进兜底链换下一条并提示原因；
// 不改用户在设置里选的服务。选区翻译/OCR 卡片/翻译测试/
// Sileo 长按选弹窗仍走下方系统弹窗，不受影响。
FOUNDATION_EXPORT void STTranslateTextInPlace(
    NSString *text, STTranslateCompletion completion);

// 系统翻译弹窗（选词菜单「翻译」那个系统 sheet）：把 text
// 全选进隐藏 UITextView 再触发系统 _translate: 动作，由系统
// 自己呈现翻译弹窗。弹窗不回传译文、目标语言由弹窗自身决定
// （不读咱们的目标语言设置），调用方不要等 completion、也不要
// 把原文当译文回填。sourceView 为弹窗挂靠的视图（OCR 卡片/
// 全局窗根视图/设置页视图），传 nil 或不在窗口层级时自动找
// 当前进程 key window 的 top VC 视图。返回 YES 只代表系统
// 动作已触发，不代表弹窗一定弹出或翻译成功（真机看弹窗
// 本身）；NO 为文本为空/无挂靠视图/系统动作不可用，调用方
// 须明说失败，不许悄悄回退其它翻译服务掩盖（全屏原位翻译
// 例外：见 STTranslateTextInPlace，夕熙定自动换能译服务）。
FOUNDATION_EXPORT BOOL STPresentSystemTranslationPopup(
    NSString *text, UIView * _Nullable sourceView);

// 扫码（条码/二维码）：走 stocrtool 守护进程（SB 内零本地识别
// 框架，串行队列+单飞，守护不在只 toast）。payloads 为全部识别
// 结果；为空时 message 为需 toast 的原因。
// completion 在主线程回调。
typedef void (^STScanCompletion)(NSArray<NSString *> *payloads,
                                 NSString * _Nullable message);
FOUNDATION_EXPORT void STScanBarcodes(UIImage *image, STScanCompletion completion);

// 守护进程链路诊断（设置页识别/翻译测试用）：共享目录、心跳
// 年龄与 pid、目录可写探针、stocrtool/postinst/diag 日志尾部，
// 每步状态一行，断点在哪一步一目了然。

NS_ASSUME_NONNULL_END
