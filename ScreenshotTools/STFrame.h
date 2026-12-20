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
// 与 active.stf 同目录（Library/Application Support/ScreenshotTools）：
// 截图服务进程可读写的共享目录（/var/mobile/Library/Preferences 下的文件它读不到）。
FOUNDATION_EXPORT NSString *STSharedSupportFolder(void);
FOUNDATION_EXPORT NSData *STReadFile(NSURL *url, NSUInteger maximum);
FOUNDATION_EXPORT UIImage *STReadPNG(NSData *data, NSUInteger maxSide);
FOUNDATION_EXPORT UIImage *STComposite(UIImage *shot, UIImage *overlay, STQuad quad);
FOUNDATION_EXPORT BOOL STBuiltinFrameShell(UIImage **outImage, STQuad *outQuad);
FOUNDATION_EXPORT UIImage *STApplyBuiltinDeviceFrame(UIImage *image);

@interface STActiveFrame : NSObject
@property(nonatomic,readonly) STFrameKind kind;
@property(nonatomic,readonly) NSString *identifier;
+ (instancetype)openWithError:(NSError **)error;
- (UIImage *)applyOnce:(UIImage *)image;
- (BOOL)readOverlayImage:(UIImage **)outImage quad:(STQuad *)outQuad;
@end
