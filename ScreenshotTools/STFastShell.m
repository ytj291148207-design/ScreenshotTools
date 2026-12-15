#import "STFastShell.h"
#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct {
    uint32_t y;
    uint32_t x0; // inclusive
    uint32_t x1; // exclusive
} STOverlayRun;

@implementation STFastShell {
    uint8_t *_pixels;
    STOverlayRun *_runs;
    size_t _runCount;
    size_t _outW;
    size_t _outH;
}

+ (instancetype)shellWithImage:(UIImage *)shellImage
                           quad:(STQuad)quad
                    outputWidth:(size_t)outW
                   outputHeight:(size_t)outH {
    if (!shellImage.CGImage || outW < 16 || outH < 16) return nil;
    CGImageRef cg = shellImage.CGImage;
    size_t sw = CGImageGetWidth(cg), sh = CGImageGetHeight(cg);
    if (sw == 0 || sh == 0) return nil;

    uint8_t *px = (uint8_t *)malloc(outW * outH * 4);
    if (!px) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, outW, outH, 8, outW * 4, cs,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(px); return nil; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, outW, outH), cg);
    CGContextRelease(ctx);

    double sx = (double)outW / (double)sw, sy = (double)outH / (double)sh;
    double xs[4], ys[4];
    double minX = 1e12, maxX = -1e12, minY = 1e12, maxY = -1e12;
    for (int i = 0; i < 4; i++) {
        xs[i] = quad.p[i].x * sx;
        ys[i] = quad.p[i].y * sy;
        minX = fmin(minX, xs[i]); maxX = fmax(maxX, xs[i]);
        minY = fmin(minY, ys[i]); maxY = fmax(maxY, ys[i]);
    }
    double tol = fmax(2.0, 0.01 * fmax(outW, outH));
    BOOL rectangular = fabs(xs[0] - minX) < tol && fabs(ys[0] - minY) < tol &&
                       fabs(xs[1] - maxX) < tol && fabs(ys[1] - minY) < tol &&
                       fabs(xs[2] - maxX) < tol && fabs(ys[2] - maxY) < tol &&
                       fabs(xs[3] - minX) < tol && fabs(ys[3] - maxY) < tol &&
                       (maxX - minX) > 8 && (maxY - minY) > 8;
    if (!rectangular) { free(px); return nil; }

    long hx = (long)lround(minX), hy = (long)lround(minY);
    long hw = (long)lround(maxX - minX), hh = (long)lround(maxY - minY);
    if (hx < 0) { hw += hx; hx = 0; }
    if (hy < 0) { hh += hy; hy = 0; }
    if (hx + hw > (long)outW) hw = (long)outW - hx;
    if (hy + hh > (long)outH) hh = (long)outH - hy;
    if (hw < 8 || hh < 8) { free(px); return nil; }

    size_t cap = 64, count = 0;
    STOverlayRun *runs = (STOverlayRun *)malloc(cap * sizeof(STOverlayRun));
    if (!runs) { free(px); return nil; }
    for (long y = hy; y < hy + hh; y++) {
        const uint8_t *row = px + ((size_t)y * outW) * 4;
        long x = hx;
        while (x < hx + hw) {
            while (x < hx + hw && row[x * 4 + 3] == 0) x++;
            if (x >= hx + hw) break;
            long start = x;
            while (x < hx + hw && row[x * 4 + 3] != 0) x++;
            if (count == cap) {
                cap *= 2;
                STOverlayRun *grown = (STOverlayRun *)realloc(runs, cap * sizeof(STOverlayRun));
                if (!grown) break;
                runs = grown;
            }
            runs[count++] = (STOverlayRun){(uint32_t)y, (uint32_t)start, (uint32_t)x};
        }
    }

    STFastShell *shell = [[STFastShell alloc] init];
    shell->_pixels = px;
    shell->_runs = runs;
    shell->_runCount = count;
    shell->_outW = outW;
    shell->_outH = outH;
    shell->_holeRect = CGRectMake(hx, hy, hw, hh);
    return shell;
}

- (void)dealloc {
    if (_pixels) free(_pixels);
    if (_runs) free(_runs);
}

- (BOOL)composePixelBuffer:(CVPixelBufferRef)source into:(CVPixelBufferRef)destination {
    if (!source || !destination || !_pixels) return NO;
    if (CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(destination, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        return NO;
    }
    BOOL ok = NO;
    size_t sw = CVPixelBufferGetWidth(source), sh = CVPixelBufferGetHeight(source);
    size_t dw = CVPixelBufferGetWidth(destination), dh = CVPixelBufferGetHeight(destination);
    uint8_t *dstBase = (uint8_t *)CVPixelBufferGetBaseAddress(destination);
    const uint8_t *srcBase = (const uint8_t *)CVPixelBufferGetBaseAddress(source);
    size_t dstBpr = CVPixelBufferGetBytesPerRow(destination);
    size_t srcBpr = CVPixelBufferGetBytesPerRow(source);
    if (dstBase && srcBase && sw && sh && dw == _outW && dh == _outH) {
        for (size_t y = 0; y < dh; y++) {
            memcpy(dstBase + y * dstBpr, _pixels + y * _outW * 4, _outW * 4);
        }
        vImage_Buffer src = { .data = (void *)srcBase, .height = (vImagePixelCount)sh, .width = (vImagePixelCount)sw, .rowBytes = srcBpr };
        CGRect hole = _holeRect;
        vImage_Buffer dst = {
            .data = dstBase + (size_t)hole.origin.y * dstBpr + (size_t)hole.origin.x * 4,
            .height = (vImagePixelCount)hole.size.height,
            .width = (vImagePixelCount)hole.size.width,
            .rowBytes = dstBpr
        };
        vImage_Error err = vImageScale_ARGB8888(&src, &dst, NULL, kvImageNoFlags);
        ok = (err == kvImageNoError);
        if (ok) {
            for (size_t i = 0; i < _runCount; i++) {
                STOverlayRun run = _runs[i];
                uint8_t *drow = dstBase + (size_t)run.y * dstBpr;
                const uint8_t *srow = _pixels + (size_t)run.y * _outW * 4;
                for (uint32_t x = run.x0; x < run.x1; x++) {
                    const uint8_t *s = srow + (size_t)x * 4;
                    uint8_t *d = drow + (size_t)x * 4;
                    uint32_t sa = s[3];
                    if (sa == 255) {
                        d[0] = s[0]; d[1] = s[1]; d[2] = s[2]; d[3] = 255;
                    } else if (sa != 0) {
                        uint32_t inv = 255 - sa;
                        d[0] = (uint8_t)(s[0] + (d[0] * inv + 127) / 255);
                        d[1] = (uint8_t)(s[1] + (d[1] * inv + 127) / 255);
                        d[2] = (uint8_t)(s[2] + (d[2] * inv + 127) / 255);
                        d[3] = (uint8_t)(sa + (d[3] * inv + 127) / 255);
                    }
                }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(destination, 0);
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    return ok;
}
@end
