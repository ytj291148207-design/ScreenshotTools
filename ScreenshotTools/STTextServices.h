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
// 其余译简中（卡片/选区口径）；全屏整页见 InPlace。
FOUNDATION_EXPORT void STTranslateText(NSString *text,
                                       STTranslateCompletion completion);

// 卡片显示专用（Sileo/Saily 长按翻译）：译文必须回传进 OCR
// 同款卡片。走已选服务、回退链与明说口径同 STTranslateText；
// 唯一差别是选「Apple Translate（弹窗）」时弹窗不回传译文、
// 卡片拿不到字，改走「Apple Translate（原生）」拿译文、原生
// 失败再进兜底链，且 errorMessage 明说已改用，不冒充弹窗
// 返回的译文、不改设置里的服务选择。
FOUNDATION_EXPORT void STTranslateTextForCard(
    NSString *text, STTranslateCompletion completion);

// 设置页翻译测试专用：不吃 120 秒失败缓存，每次真试所选
// 服务并报错；普通翻译用 STTranslateText 保留缓存。
FOUNDATION_EXPORT void STTranslateTextForTest(
    NSString *text, STTranslateCompletion completion);

// 全屏原位翻译专用：译文必须回传才能贴回原文位置。整页
// 翻译（夕熙定版）：整页判定语言、整页段落带序号标记一
// 次请求带上下文、译文按标记拆回各段，同一词整页同译法；
// 入参传整页全部段（段间换行分隔），出参与入参等行数。
// 自动中英时中英混排只把非中文段整块译简中、中文段原样
// 保留不送译（混送服务会误判源语言整页原样返回）；整页
// 纯中文才译英文。用哪个翻译服务就先真试哪个（夕熙定）：
// 所选服务不吃 120 秒失败缓存跳过，翻不出来才回退下一家
// 并提示原因。选
// 「Apple Translate（弹窗）」时改走「Apple Translate（原生）」
// 直连引擎回填，原生超时/失败进兜底链换下一条并提示原因；
// 不改用户在设置里选的服务。选区翻译/OCR 卡片/翻译测试
// 选弹窗仍走下方系统弹窗，不受影响。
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

// AI服务（中转站，OpenAI 兼容接口）：地址/密钥/模型来自
// STShared.h 偏好（设置页「AI服务」）。地址填中转站根地址或
// 带 /v1 均可，内部归一到 .../v1。未填地址/密钥/模型时
// completion 直接报缺哪项，不发请求、不回退其它服务掩盖。

// 自动获取模型列表：GET {地址}/v1/models。models 为模型 id
// 数组（失败 nil），errorMessage 为失败原因。主线程回调。
typedef void (^STAIModelsCompletion)(
    NSArray<NSString *> * _Nullable models,
    NSString * _Nullable errorMessage);
FOUNDATION_EXPORT void STAIFetchModels(STAIModelsCompletion completion);

// 连接预热：AI 卡片打开时后台发一次 GET /v1/models，把
// DNS+TCP+TLS 握手提前到用户输入/选预设的时间里做完，
// 首轮发送直接复用共享 session 的长连接，不再现连。
// 配置缺失或 45 秒内刚用过连接时静默跳过；预热失败不
// 报错（真发送时照常明说），不拿它冒充请求成功。
FOUNDATION_EXPORT void STAIPrewarmConnection(void);

// 流式问答：POST {地址}/v1/chat/completions（stream=true）。
// messages 为 OpenAI 格式消息数组（调用方组装，含图片
// image_url data URI 时模型须支持看图）。onDelta 在主线程
// 逐段回调增量文本；onDone 主线程回调一次，errorMessage
// nil 为成功（中途失败已收到的增量不撤回，原因随 onDone
// 明说）。返回 task 供取消（关卡片时 cancel，取消后不再
// 回调）；配置缺失时返回 nil 并同步走 onDone 报错。
typedef void (^STAIStreamDelta)(NSString *delta);
typedef void (^STAIStreamDone)(NSString * _Nullable errorMessage);
FOUNDATION_EXPORT NSURLSessionDataTask * _Nullable STAIChatStream(
    NSArray<NSDictionary *> *messages,
    STAIStreamDelta onDelta, STAIStreamDone onDone);

// 组装一条带图 user 消息（JPEG 压缩、长边封顶 2048，
// data URI 内嵌）；image 为 nil 时纯文本消息。
FOUNDATION_EXPORT NSDictionary *STAIUserMessage(
    NSString * _Nullable text, UIImage * _Nullable image);

// 守护进程链路诊断（设置页识别/翻译测试用）：共享目录、心跳
// 年龄与 pid、目录可写探针、stocrtool/postinst/diag 日志尾部，
// 每步状态一行，断点在哪一步一目了然。

NS_ASSUME_NONNULL_END
