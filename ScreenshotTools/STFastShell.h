#import <UIKit/UIKit.h>
#import <CoreVideo/CoreVideo.h>
#import "FrameConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// Fast per-frame shell compositor for video framing.
/// Decodes the shell PNG once into a BGRA premultiplied buffer, finds the rectangular screen hole from the
/// CFG quad, and per frame only scales the video frame into the hole (Accelerate) and blends the few shell
/// pixels that overlap the hole (rounded corners). Falls back (nil) for non-rectangular quads so the caller
/// can use the Core Image perspective path.
@interface STFastShell : NSObject

@property (nonatomic, readonly) CGRect holeRect;

/// Returns nil when the quad is not axis-aligned rectangular (use the CI path instead).
+ (nullable instancetype)shellWithImage:(UIImage *)shellImage
                                   quad:(STQuad)quad
                            outputWidth:(size_t)outW
                           outputHeight:(size_t)outH;

/// Composes the source video frame into the destination pixel buffer (both BGRA). Returns NO on failure.
- (BOOL)composePixelBuffer:(CVPixelBufferRef)source into:(CVPixelBufferRef)destination;

@end

NS_ASSUME_NONNULL_END
