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

// translated 为译文（nil = 失败）；errorMessage 为失败原因（成功时 nil）。
// completion 在主线程回调。
typedef void (^STTranslateCompletion)(NSString * _Nullable translated,
                                      NSString * _Nullable errorMessage);
FOUNDATION_EXPORT void STTranslateText(NSString *text,
                                       STTranslateCompletion completion);

// 扫码（条码/二维码）：SpringBoard 内 Vision 直跑（usesCPUOnly=YES
// 绕 ANE，串行队列+单飞）。payloads 为全部识别结果；为空时
// message 为需 toast 的原因。
// completion 在主线程回调。
typedef void (^STScanCompletion)(NSArray<NSString *> *payloads,
                                 NSString * _Nullable message);
FOUNDATION_EXPORT void STScanBarcodes(UIImage *image, STScanCompletion completion);

NS_ASSUME_NONNULL_END
