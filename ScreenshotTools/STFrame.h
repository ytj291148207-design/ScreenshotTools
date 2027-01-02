#pragma once
#import <UIKit/UIKit.h>
#import "FrameSnapshot.h"
#ifdef __cplusplus
extern "C" {
#endif
#import "FrameConfig.h"
#ifdef __cplusplus
}
#endif

#define ST_BUILTIN_ID @"builtin"
// nil = no readable selection, never shorthand for the built-in shell.
FOUNDATION_EXPORT NSString *STSelectedFrame(void);
FOUNDATION_EXPORT BOOL STSetSelectedFrame(NSString *identifier, NSError **error);
// 区域套壳素材与全屏套壳素材分开选（夕熙定）：选区框/贴图/区域图
// 编辑点套壳用区域那套，全屏/底部/URL/录屏套壳用全屏那套，改
// 一边不动另一边。区域从未选过（active-region.stf 不存在）时
// STSelectedRegionFrame 返回 nil、打开区域素材回退全屏选定，
// 老用户行为不变；一旦在设置里选过区域素材即独立。
FOUNDATION_EXPORT NSString *STSelectedRegionFrame(void);
FOUNDATION_EXPORT BOOL STSetSelectedRegionFrame(NSString *identifier, NSError **error);
FOUNDATION_EXPORT NSURL *STFrameFolder(NSString *identifier);
// 套壳素材目录：文件夹名就是素材名（不再用随机 UUID 文件夹）。
// active.stf 里仍存 UUID：由文件夹名 MD5 派生（若文件夹名本身就是 UUID（旧版素材），直接沿用该 UUID）。
FOUNDATION_EXPORT NSString *STFrameIdentifierForFolderName(NSString *folderName);
// 读取素材文件夹里的 PNG + CFG：优先 frame.png/frame.cfg，否则任意同名 png+cfg，再否则首个 png + 首个 cfg。
FOUNDATION_EXPORT BOOL STReadFrameFolder(NSURL *folder, NSData **outPNG, NSData **outCFG);
// 与 active.stf 同目录（Library/Application Support/ScreenshotTools）：
// 截图服务进程可读写的共享目录（/var/mobile/Library/Preferences 下的文件它读不到）。
FOUNDATION_EXPORT NSString *STSharedSupportFolder(void);
FOUNDATION_EXPORT NSData *STReadFile(NSURL *url, NSUInteger maximum);
FOUNDATION_EXPORT UIImage *STReadPNG(NSData *data, NSUInteger maxSide);
// 横屏/竖屏不一致时旋转壳图+quad（录屏套壳共用）；无不一致返回 NO 不改。
FOUNDATION_EXPORT BOOL STRotateShellForAspect(CGFloat aspect, UIImage **overlay,
                                              STQuad *quad, BOOL clockwise);
// 透明通道擦除蒙版（黑图，alpha=擦除量）：原图方框满屏后以
// destination-out 擦开口外/壳外，半透壳四角不漏原图。录屏套壳
// 逐帧合成共用（视频无 alpha，蒙版直接盖在视频上再盖壳，最终
// 不透明画面与 destination-out 等价）。无开口/壳外判不出返回 nil。
FOUNDATION_EXPORT UIImage *STFrameEraseMask(UIImage *overlay, STQuad quad);
FOUNDATION_EXPORT UIImage *STComposite(UIImage *shot, UIImage *overlay, STQuad quad);
// 区域套壳：选区图 aspect-fit 居中进屏幕区、空白透明无背景、不拉伸。
FOUNDATION_EXPORT UIImage *STCompositeRegion(UIImage *shot, UIImage *overlay, STQuad quad);
// 长图套壳：壳身纵向拉长拼接。按 cfg 屏幕区上下边把壳切三段
// （顶段/底段原样，中段取边框行最安静的一带纵向平铺），长图按
// 屏幕区宽缩放、高度完整贴合延伸后的屏幕区，内容不裁不拉伸。
// quad 非近矩形（透视素材）返回 nil，调用方退化区域套壳。
FOUNDATION_EXPORT UIImage *STCompositeLong(UIImage *shot, UIImage *overlay, STQuad quad);
// 长图套壳预览小图：同算法限输出宽，先行验证素材/quad 并给调用方
// 快速失败信号，全尺寸合成随后后台进行。
FOUNDATION_EXPORT UIImage *STCompositeLongPreview(UIImage *shot, UIImage *overlay,
                                                  STQuad quad, CGFloat maxWidth);
// 长截图素材延伸布局（manifest stripY/topCut/bottomCut，壳像素坐标）：
// 与长截图插件同口径——顶段 0..topCut、stripY 起 12px 直边带纵向
// 拉伸、底段 bottomCut..壳底。valid=NO 表示非长截图素材/无此字段，
// 合成走原路（普通 cfg 素材不受影响）。
typedef struct {
    BOOL valid;
    CGFloat stripY;
    CGFloat stripH;
    CGFloat topCut;
    CGFloat bottomCut;
} STScrollshotLayout;
FOUNDATION_EXPORT BOOL STScrollshotLayoutForIdentifier(NSString *identifier,
                                                       CGSize shellSize,
                                                       STScrollshotLayout *outLayout);
// 长截图素材套壳：全屏时屏幕区与原图比例差大（>12%，如 Duo 宽壳
// 套普通截图）壳自适应原图——同长截图插件口径，顶/底段原样、
// stripY 直边带纵向拉伸/收缩，内容贴满屏幕区不拉宽不留边，边框/
// 侧键不复制不变形；比例接近时与整屏套壳一致（原壳精确贴合）。
// 区域套壳仍 aspect-fit 居中；横竖方向不一致仍旋转壳走旧路。
FOUNDATION_EXPORT UIImage *STCompositeScrollshot(UIImage *shot, UIImage *overlay,
                                                 STQuad quad, BOOL region,
                                                 STScrollshotLayout layout);
// 壳自适应时的屏幕区四角（输出图归一化 TL/TR/BR/BL）：编辑器标注
// 映射用，内容矩形恒为单位方（贴满）。不自适应返回 NO。
FOUNDATION_EXPORT BOOL STScrollshotAdaptedQuadNormalized(
    CGSize shotSize, CGSize shellSize, STQuad quad,
    STScrollshotLayout layout, NSArray<NSNumber *> **outQuadNormalized);
// 壳自适应后的壳图本体（与成品同画布比例，限宽 1024）：编辑器高亮
// 面纱色调图用，壳本体不灰。不自适应返回 nil。
FOUNDATION_EXPORT UIImage *STScrollshotAdaptedShellImage(
    CGSize shotSize, UIImage *overlay, STQuad quad,
    STScrollshotLayout layout);
FOUNDATION_EXPORT UIImage *STCompositeLongScrollshot(UIImage *shot, UIImage *overlay,
                                                     STQuad quad,
                                                     STScrollshotLayout layout);
FOUNDATION_EXPORT UIImage *STCompositeLongPreviewScrollshot(UIImage *shot,
                                                            UIImage *overlay,
                                                            STQuad quad,
                                                            CGFloat maxWidth,
                                                            STScrollshotLayout layout);
FOUNDATION_EXPORT BOOL STBuiltinFrameShell(UIImage **outImage, STQuad *outQuad);
FOUNDATION_EXPORT UIImage *STApplyBuiltinDeviceFrame(UIImage *image);
FOUNDATION_EXPORT UIImage *STApplyBuiltinDeviceFrameRegion(UIImage *image);
FOUNDATION_EXPORT UIImage *STApplyBuiltinDeviceFrameLong(UIImage *image);
// 预热当前选中素材：后台读文件/验 CRC/解析 CFG/解码壳图并填缓存，
// 会话开始时调用，之后 applyOnce/readOverlayImage 直接命中缓存。
// 任意线程可调、重复调用无副作用（素材未变时只做一次 stat 比对）。
FOUNDATION_EXPORT void STPrewarmActiveFrame(void);
// 后台预缓存全部套壳素材（自有+滚动长截图）的落盘解码缓存：
// 安装/注销后桌面启动调用，没缓存的逐套解码落盘；本进程只全扫
// 一次，都缓存了就停止检查（重复调用直接返回）。索引记源 PNG
// 大小+修改时间，重启后签名没变只 stat 跳过、不读不解。
FOUNDATION_EXPORT void STPrewarmAllFrameDecodedCaches(void);
// 定向补一套：新导入/改名/新选的素材自己缓存，不重扫全库。
FOUNDATION_EXPORT void STPrewarmFrameDecodedCacheForIdentifier(NSString *identifier);
// 取落盘解码缓存壳图（mmap，不解 PNG；无缓存返回 nil）。
FOUNDATION_EXPORT UIImage *STDecodedCachedShell(NSString *uuid, NSData *png);
// 现解的壳图异步落盘缓存并同步索引，下次直接命中。
FOUNDATION_EXPORT void STCacheDecodedShell(NSString *uuid, NSData *png, UIImage *shell);

// ------------------------------------------------ 滚动长截图素材兼容
// 读 /var/mobile/ScreenshotTools/滚动长截图素材 的 manifest.json + 平铺 PNG +
// thumbs/，单独成列（不与自有套壳素材混排）。每项字典键：
// id（由文件名派生的稳定 UUID，STSetSelectedFrame 可直接选用）、
// name（model · color）、file、pngPath、thumbPath、family、
// size[2]、screen[4]（屏幕区 x0,y0,x1,y1，壳像素坐标）。
// 同名去重（同显示名只留文件名排序第一套）；manifest 缺失/损坏、
// PNG 不存在、screen 越界的项直接剔除。排序 iPhone→iPad→其它，
// 组内 model 数字序、color 序，与长截图插件一致。
FOUNDATION_EXPORT NSArray<NSDictionary *> *STScrollshotFrameItems(void);
// 缩略图：优先 thumbs/<file>，无则 ImageIO 现场生成（不整图解码）。
FOUNDATION_EXPORT UIImage *STScrollshotFrameThumbnail(NSDictionary *item);

@interface STActiveFrame : NSObject
@property(nonatomic,readonly) STFrameKind kind;
@property(nonatomic,readonly) NSString *identifier;
+ (instancetype)openWithError:(NSError **)error;
// 区域套壳选定素材；从未选过区域素材时回退全屏选定（同上）。
+ (instancetype)openRegionWithError:(NSError **)error;
- (UIImage *)applyOnce:(UIImage *)image;
// region=YES 走区域套壳（居中无背景）；NO 为整屏截图套壳（cfg+png 原合成）。
- (UIImage *)applyOnce:(UIImage *)image region:(BOOL)region;
// 长图套壳（壳身纵向拉长拼接）；quad 非近矩形返回 nil 待调用方退化。
- (UIImage *)applyOnceLong:(UIImage *)image;
- (BOOL)readOverlayImage:(UIImage **)outImage quad:(STQuad *)outQuad;
@end
