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
FOUNDATION_EXPORT UIImage *STComposite(UIImage *shot, UIImage *overlay, STQuad quad);
// 区域套壳：选区图 aspect-fit 居中进屏幕区、空白透明无背景、不拉伸。
FOUNDATION_EXPORT UIImage *STCompositeRegion(UIImage *shot, UIImage *overlay, STQuad quad);
FOUNDATION_EXPORT BOOL STBuiltinFrameShell(UIImage **outImage, STQuad *outQuad);
FOUNDATION_EXPORT UIImage *STApplyBuiltinDeviceFrame(UIImage *image);
FOUNDATION_EXPORT UIImage *STApplyBuiltinDeviceFrameRegion(UIImage *image);
// 预热当前选中素材：后台读文件/验 CRC/解析 CFG/解码壳图并填缓存，
// 会话开始时调用，之后 applyOnce/readOverlayImage 直接命中缓存。
// 任意线程可调、重复调用无副作用（素材未变时只做一次 stat 比对）。
FOUNDATION_EXPORT void STPrewarmActiveFrame(void);

@interface STActiveFrame : NSObject
@property(nonatomic,readonly) STFrameKind kind;
@property(nonatomic,readonly) NSString *identifier;
+ (instancetype)openWithError:(NSError **)error;
- (UIImage *)applyOnce:(UIImage *)image;
// region=YES 走区域套壳（居中无背景）；NO 为整屏截图套壳（cfg+png 原合成）。
- (UIImage *)applyOnce:(UIImage *)image region:(BOOL)region;
- (BOOL)readOverlayImage:(UIImage **)outImage quad:(STQuad *)outQuad;
@end
