// OCR / 翻译服务：系统 Vision 本地、百度/腾讯 OCR，谷歌/有道/百度翻译。
// 服务选择与密钥来自 STShared.h 偏好（设置页「OCR 服务」「翻译服务」）。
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
FOUNDATION_EXPORT void STTranslateText(NSString *text,
                                       STTranslateCompletion completion);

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
FOUNDATION_EXPORT NSString *STDaemonDiagnostics(void);

NS_ASSUME_NONNULL_END
