#import "STLongStitch.h"
#import <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

// Vertical long-screenshot stitching — Zeta-style pipeline.
//
// Reconstructed from Zeta 2.3.7's Metal kernels / symbols (see Zeta-algorithm notes):
//   1. Grayscale + 5-tap separable Gaussian blur (half weights 0x30E1/0x3319/0x3406).
//   2. rowMotionEvidence: for each row compare the two frames at the *same* row and
//      compute the fraction of sampled columns that changed (|a-b| > tolerance).
//      Rows that keep changing are scrollable content; unchanged runs at the top /
//      bottom are the fixed header / footer chrome (status bar excluded because its
//      clock/battery text changes between shots).
//   3. Scrollbar columns near the right edge are masked out (Zeta scrollBarTransform
//      isolates the scroll indicator so it cannot look like moving content).
//   4. Overlap search only inside the scrollable viewport: for a scroll offset d,
//      upper[y+d] must equal lower[y]. A row "matches" when its change rate is
//      <= rowTol. Coarse pass on a downscaled copy proposes d, then full-res refine.
//   5. Reject ambiguous / weak matches; never blindly concatenate.
//   6. Composite: upper (without its fixed footer) + lower rows below the overlap.

typedef struct {
    uint8_t *gray;
    size_t width;
    size_t height;
} STGrayImage;

static STGrayImage STGrayCreate(UIImage *image) {
    STGrayImage out = {NULL, 0, 0};
    CGImageRef cg = image.CGImage;
    if (!cg) return out;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w < 64 || h < 128 || w > 8000 || h > 16000) return out;
    size_t stride = w * 4;
    uint8_t *rgba = malloc(h * stride);
    if (!rgba) return out;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, w, h, 8, stride, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) { free(rgba); return out; }
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
    CGContextRelease(ctx);
    uint8_t *gray = malloc(w * h);
    if (!gray) { free(rgba); return out; }
    for (size_t i = 0; i < w * h; i++) {
        const uint8_t *p = rgba + i * 4;
        gray[i] = (uint8_t)((77u * p[0] + 150u * p[1] + 29u * p[2] + 128u) >> 8);
    }
    free(rgba);
    out.gray = gray; out.width = w; out.height = h;
    return out;
}

// Histogram-equalization-like normalization is not needed because both frames come
// from the same screen capture; the 5-tap blur removes codec noise instead.
static uint8_t *STGrayBlur5(const uint8_t *g, size_t w, size_t h) {
    if (!g || !w || !h) return NULL;
    static const float k[5] = {0.1525f, 0.2218f, 0.2515f, 0.2218f, 0.1525f};
    float *tmp = malloc(w * h * sizeof(float));
    uint8_t *out = malloc(w * h);
    if (!tmp || !out) { free(tmp); free(out); return NULL; }
    for (size_t y = 0; y < h; y++) {
        const uint8_t *row = g + y * w;
        float *dst = tmp + y * w;
        for (size_t x = 0; x < w; x++) {
            float s = 0;
            for (int i = -2; i <= 2; i++) {
                long xx = (long)x + i;
                if (xx < 0) xx = 0;
                if (xx >= (long)w) xx = (long)w - 1;
                s += k[i + 2] * (float)row[xx];
            }
            dst[x] = s;
        }
    }
    for (size_t y = 0; y < h; y++) {
        uint8_t *dst = out + y * w;
        for (size_t x = 0; x < w; x++) {
            float s = 0;
            for (int i = -2; i <= 2; i++) {
                long yy = (long)y + i;
                if (yy < 0) yy = 0;
                if (yy >= (long)h) yy = (long)h - 1;
                s += k[i + 2] * tmp[(size_t)yy * w + x];
            }
            int v = (int)lroundf(s);
            if (v < 0) v = 0;
            if (v > 255) v = 255;
            dst[x] = (uint8_t)v;
        }
    }
    free(tmp);
    return out;
}

static uint8_t *STGrayDownscale(const STGrayImage *src, int factor, size_t *outW, size_t *outH) {
    size_t dw = src->width / (size_t)factor, dh = src->height / (size_t)factor;
    if (!dw || !dh) return NULL;
    uint8_t *dst = malloc(dw * dh);
    if (!dst) return NULL;
    unsigned area = (unsigned)(factor * factor);
    for (size_t y = 0; y < dh; y++) {
        for (size_t x = 0; x < dw; x++) {
            unsigned sum = 0;
            for (int fy = 0; fy < factor; fy++) {
                const uint8_t *row = src->gray + (y * (size_t)factor + (size_t)fy) * src->width + x * (size_t)factor;
                for (int fx = 0; fx < factor; fx++) sum += row[fx];
            }
            dst[y * dw + x] = (uint8_t)(sum / area);
        }
    }
    *outW = dw; *outH = dh;
    return dst;
}

static uint8_t *STDownscaleBlurred(const uint8_t *g, size_t w, size_t h, int factor, size_t *outW, size_t *outH) {
    size_t dw = w / (size_t)factor, dh = h / (size_t)factor;
    if (!dw || !dh) return NULL;
    uint8_t *dst = malloc(dw * dh);
    if (!dst) return NULL;
    unsigned area = (unsigned)(factor * factor);
    for (size_t y = 0; y < dh; y++) {
        for (size_t x = 0; x < dw; x++) {
            unsigned sum = 0;
            for (int fy = 0; fy < factor; fy++) {
                const uint8_t *row = g + (y * (size_t)factor + (size_t)fy) * w + x * (size_t)factor;
                for (int fx = 0; fx < factor; fx++) sum += row[fx];
            }
            dst[y * dw + x] = (uint8_t)(sum / area);
        }
    }
    *outW = dw; *outH = dh;
    return dst;
}

// rowMotionEvidence: returns per-row fraction of sampled columns that differ.
static void STRowChangeRates(const uint8_t *a, const uint8_t *b, size_t w, size_t h,
                             size_t x0, size_t x1, size_t stride, int tol, float *rates) {
    if (x1 <= x0) { x0 = 0; x1 = w; }
    for (size_t y = 0; y < h; y++) {
        const uint8_t *ra = a + y * w, *rb = b + y * w;
        size_t changed = 0, compared = 0;
        for (size_t x = x0; x < x1; x += stride) {
            if (abs((int)ra[x] - (int)rb[x]) > tol) changed++;
            compared++;
        }
        rates[y] = compared ? (float)changed / (float)compared : 0.0f;
    }
}

static int STCompareFloats(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}
static float STMedianFloats(float *values, size_t count) {
    if (!count) return 0.0f;
    float *copy = malloc(count * sizeof(float));
    if (!copy) return values[0];
    memcpy(copy, values, count * sizeof(float));
    qsort(copy, count, sizeof(float), STCompareFloats);
    float r = copy[count / 2];
    free(copy);
    return r;
}

// Fixed header / footer detection from rowMotionEvidence.
static void STDetectFixedOverlay(const uint8_t *a, const uint8_t *b, size_t w, size_t h,
                                 size_t *outHeader, size_t *outFooter) {
    size_t header = 0, footer = 0;
    if (!w || h < 64) { *outHeader = 0; *outFooter = 0; return; }
    size_t x0 = w / 10, x1 = w - w / 10;
    if (x1 <= x0 + 8) { x0 = 0; x1 = w; }
    size_t stride = (x1 - x0) / 160;
    if (stride < 1) stride = 1;
    float *rates = malloc(h * sizeof(float));
    if (!rates) { *outHeader = 0; *outFooter = 0; return; }
    STRowChangeRates(a, b, w, h, x0, x1, stride, 8, rates);

    float th = 0.10f;
    size_t maxy = (size_t)(h * 0.32);
    if (maxy < 40) maxy = 40;
    if (maxy > h) maxy = h;
    // Skip the status bar band: its clock/battery text changes between shots.
    size_t startY = (size_t)(h * 0.055);
    if (startY < 24) startY = 24;
    if (maxy > startY + 24) {
        for (size_t y = startY; y + 12 < maxy; y++) {
            if (rates[y] > th) {
                int hits = 0;
                for (size_t k = y; k < y + 12; k++) if (rates[k] > th) hits++;
                if (hits >= 6) { header = y > 3 ? y - 3 : 0; break; }
            }
        }
    }
    size_t footMax = (size_t)(h * 0.40);
    if (footMax > h) footMax = h;
    for (size_t i = 0; i < footMax; i++) {
        size_t y = h - 1 - i;
        if (y < 40) break;
        if (rates[y] > th) {
            size_t from = i > 12 ? i - 12 : 0;
            int hits = 0;
            for (size_t k = from; k <= i && k < h; k++) {
                size_t yy = h - 1 - k;
                if (rates[yy] > th) hits++;
            }
            if (hits >= 6) {
                footer = i > 3 ? i - 3 : 0;
                break;
            }
        }
    }
    if (header > (size_t)(h * 0.30)) header = 0;
    if (footer > (size_t)(h * 0.35)) footer = 0;
    if (h - header - footer < 128) { header = 0; footer = 0; }
    free(rates);
    *outHeader = header;
    *outFooter = footer;
}

// Fraction of rows in the overlap where upper[y+d] matches lower[y].
// x0..x1 is the comparison window (scrollbar columns already excluded).
static double STMatchFraction(const uint8_t *upper, const uint8_t *lower, size_t w,
                              size_t upperOrigin, size_t lowerOrigin,
                              int d, int rows, size_t x0, size_t x1,
                              size_t xStride, int tol, float rowTol) {
    if (rows <= 0 || x1 <= x0) return -1.0;
    if (xStride < 1) xStride = 1;
    size_t matched = 0, counted = 0;
    for (int y = 0; y < rows; y++) {
        const uint8_t *ra = upper + (upperOrigin + (size_t)(y + d)) * w;
        const uint8_t *rb = lower + (lowerOrigin + (size_t)y) * w;
        size_t changed = 0, compared = 0;
        for (size_t x = x0; x < x1; x += xStride) {
            if (abs((int)ra[x] - (int)rb[x]) > tol) changed++;
            compared++;
        }
        if (compared) {
            float rate = (float)changed / (float)compared;
            if (rate <= rowTol) matched++;
            counted++;
        }
    }
    return counted ? (double)matched / (double)counted : -1.0;
}

// Scrollbar detection (Zeta scrollBarTransform): find vertical bright pill runs in
// the right margin. The returned column range is excluded from comparison.
static void STScrollbarExcludedColumns(const uint8_t *g, size_t w, size_t h,
                                       size_t *outX0, size_t *outX1) {
    size_t ex0 = w, ex1 = 0;
    if (w < 80) { *outX0 = 0; *outX1 = 0; return; }
    size_t rightStart = (size_t)(w * 0.93);
    for (size_t x = rightStart; x < w - 2; x++) {
        // count longest bright vertical run in this column relative to neighbors
        size_t run = 0, best = 0;
        for (size_t y = 40; y + 40 < h; y += 2) {
            int v = g[y * w + x];
            int lbl = (x >= 3) ? g[y * w + x - 3] : v;
            int lbr = (x + 3 < w) ? g[y * w + x + 3] : v;
            int bg = (lbl + lbr) / 2;
            if (v - bg > 18 && v > 120) { run += 2; if (run > best) best = run; }
            else run = 0;
        }
        if (best > h / 12) {
            if (x < ex0) ex0 = x;
            if (x > ex1) ex1 = x;
        }
    }
    if (ex1 > ex0) {
        *outX0 = ex0 > 2 ? ex0 - 2 : 0;
        *outX1 = ex1 + 3 < w ? ex1 + 3 : w;
    } else {
        *outX0 = 0; *outX1 = 0;
    }
}

static size_t gLongStitchFixedTopCrop = 0;
static size_t gLongStitchFixedBottomCrop = 0;
static size_t gLongStitchViewHeight = 0;
static size_t gLongStitchReferenceWidth = 0;
static size_t gLongStitchReferenceHeight = 0;
void STResetLongStitchState(void) {
    gLongStitchFixedTopCrop = 0;
    gLongStitchFixedBottomCrop = 0;
    gLongStitchViewHeight = 0;
    gLongStitchReferenceWidth = 0;
    gLongStitchReferenceHeight = 0;
}

static UIImage *STCompositeLongScreenshot(UIImage *upper, UIImage *lower, size_t cutTop, size_t cropUpperBottom, size_t cropLowerBottom) {
    CGImageRef cgA = upper.CGImage, cgB = lower.CGImage;
    if (!cgA || !cgB) return nil;
    size_t w = CGImageGetWidth(cgA);
    size_t hA = CGImageGetHeight(cgA), hB = CGImageGetHeight(cgB);
    if (CGImageGetWidth(cgB) != w || cutTop == 0 || cutTop >= hB) return nil;
    if (cropUpperBottom > hA) cropUpperBottom = hA;
    if (cropLowerBottom > hB) cropLowerBottom = hB;
    if (cropLowerBottom + cutTop >= hB) return nil;
    size_t upperH = hA - cropUpperBottom;
    size_t appendH = hB - cutTop - cropLowerBottom;
    size_t outH = upperH + appendH;
    if (outH > 16000 || (uint64_t)w * outH > 24000000ull) return nil;
    CGImageRef upperCropped = CGImageCreateWithImageInRect(cgA, CGRectMake(0, 0, (CGFloat)w, (CGFloat)upperH));
    if (!upperCropped) return nil;
    CGImageRef cropped = CGImageCreateWithImageInRect(cgB, CGRectMake(0, (CGFloat)cutTop, (CGFloat)w, (CGFloat)appendH));
    if (!cropped) { CGImageRelease(upperCropped); return nil; }
    UIImage *upperImage = [UIImage imageWithCGImage:upperCropped scale:1 orientation:UIImageOrientationUp];
    UIImage *lowerImage = [UIImage imageWithCGImage:cropped scale:1 orientation:UIImageOrientationUp];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake((CGFloat)w, (CGFloat)outH) format:format];
    UIImage *result = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextSetInterpolationQuality(context.CGContext, kCGInterpolationNone);
        [upperImage drawInRect:CGRectMake(0, 0, (CGFloat)w, (CGFloat)upperH)];
        [lowerImage drawInRect:CGRectMake(0, (CGFloat)upperH, (CGFloat)w, (CGFloat)appendH)];
    }];
    CGImageRelease(cropped);
    CGImageRelease(upperCropped);
    return result;
}

// Returns the scroll offset (rows) or -1.
static int STFindScrollOffset(const uint8_t *upper, const uint8_t *lower, size_t w,
                              size_t hdr, size_t ftr, size_t viewH,
                              size_t upOrigin, size_t loOrigin) {
    // Comparison window: skip small margins and exclude the scrollbar zone.
    size_t x0 = w / 50;
    size_t x1 = (size_t)(w * 0.95);
    size_t sb0 = 0, sb1 = 0;
    STScrollbarExcludedColumns(lower + loOrigin * w, w, viewH, &sb0, &sb1);
    if (sb1 > sb0 && sb0 > x0 && sb1 < x1) x1 = sb0;
    if (x1 <= x0 + 16) { x0 = 0; x1 = w; }

    int factor = (int)lround((double)w / 430.0);
    if (factor < 1) factor = 1;
    if (factor > 6) factor = 6;
    size_t dw = 0, dh = 0;
    uint8_t *da = STDownscaleBlurred(upper + upOrigin * w, w, viewH, factor, &dw, &dh);
    uint8_t *db = STDownscaleBlurred(lower + loOrigin * w, w, viewH, factor, &dw, &dh);
    if (!da || !db || dw < 32 || dh < 24) { free(da); free(db); return -1; }
    uint8_t *dab = STGrayBlur5(da, dw, dh);
    uint8_t *dbb = STGrayBlur5(db, dw, dh);
    free(da); free(db);
    if (!dab || !dbb) { free(dab); free(dbb); return -1; }

    int minOverlap = (int)(dh * 0.06);
    if (minOverlap < 8) minOverlap = 8;
    int dMin = 2;
    int dMax = (int)dh - minOverlap;
    int bestD = -1;
    double bestFrac = -1.0;
    double *scores = NULL;
    if (dMax > dMin) {
        scores = malloc((size_t)(dMax + 1) * sizeof(double));
        if (!scores) { free(dab); free(dbb); return -1; }
        for (int i = 0; i <= dMax; i++) scores[i] = -1.0;
        size_t cx0 = 1, cx1 = dw > 2 ? dw - 1 : dw;
        size_t xStride = (cx1 - cx0) / 96;
        if (xStride < 1) xStride = 1;
        for (int d = dMin; d <= dMax; d += 1) {
            double frac = STMatchFraction(dab, dbb, dw, 0, 0, d, dh - d, cx0, cx1, xStride, 8, 0.05f);
            scores[d] = frac;
            if (frac > bestFrac) { bestFrac = frac; bestD = d; }
        }
    }
    free(dab); free(dbb);
    if (bestD < 0 || bestFrac < 0.5) { free(scores); return -1; }
    // Ambiguity guard on the coarse pass.
    double second = -1.0;
    for (int d = dMin; d <= dMax; d++) {
        if (abs(d - bestD) > 2 && scores[d] > second) second = scores[d];
    }
    free(scores);
    if (second > 0 && second > bestFrac - 0.01 && bestFrac < 0.9) return -1;

    // Full-resolution refine around the coarse estimate.
    int center = bestD * factor;
    int loD = center - factor - 2;
    int hiD = center + factor + 2;
    if (loD < 1) loD = 1;
    int limit = (int)viewH - 4;
    if (hiD > limit) hiD = limit;
    size_t fxStride = (x1 - x0) / 300;
    if (fxStride < 1) fxStride = 1;
    double bestFull = -1.0;
    int bestFullD = -1;
    double secondFull = -1.0;
    for (int d = loD; d <= hiD; d++) {
        int rows = (int)viewH - d;
        if (rows < 8) continue;
        double frac = STMatchFraction(upper, lower, w, upOrigin, loOrigin, d, rows, x0, x1, fxStride, 8, 0.02f);
        if (frac > bestFull) { secondFull = bestFull; bestFull = frac; bestFullD = d; }
        else if (frac > secondFull) secondFull = frac;
    }
    if (bestFullD < 1 || bestFull < 0.90) return -1;
    if (secondFull > 0 && bestFull < 0.985 && secondFull > bestFull - 0.012) return -1;
    return bestFullD;
}

UIImage *STStitchLongScreenshot(UIImage *upper, UIImage *lower) {
    if (!upper || !lower) return nil;
    STGrayImage a = STGrayCreate(upper), b = STGrayCreate(lower);
    uint8_t *ablur = NULL, *bblur = NULL;
    UIImage *result = nil;
    if (!a.gray || !b.gray || a.width != b.width || a.height < b.height) goto done;
    ablur = STGrayBlur5(a.gray, a.width, a.height);
    bblur = STGrayBlur5(b.gray, b.width, b.height);
    if (!ablur || !bblur) goto done;

    size_t screenH = b.height;
    BOOL firstPair = (gLongStitchReferenceWidth == 0);
    size_t hdr = 0, ftr = 0, viewH = 0;
    if (firstPair) {
        STDetectFixedOverlay(ablur, bblur, a.width, screenH, &hdr, &ftr);
        viewH = screenH - hdr - ftr;
        if (viewH < 128) { hdr = 0; ftr = 0; viewH = screenH; }
        gLongStitchFixedTopCrop = hdr;
        gLongStitchFixedBottomCrop = ftr;
        gLongStitchViewHeight = viewH;
        gLongStitchReferenceWidth = a.width;
        gLongStitchReferenceHeight = screenH;
    } else {
        hdr = gLongStitchFixedTopCrop;
        ftr = gLongStitchFixedBottomCrop;
        viewH = gLongStitchViewHeight;
    }
    if (viewH < 128 || a.height < viewH || b.height < hdr + ftr) goto done;

    // upper viewport slice: first pair from hdr; later pairs = bottom viewH of acc.
    size_t upOrigin = firstPair ? hdr : (a.height - viewH);
    size_t loOrigin = hdr;
    int scroll = STFindScrollOffset(ablur, bblur, a.width, hdr, ftr, viewH, upOrigin, loOrigin);
    if (scroll > 0 && (size_t)scroll < viewH) {
        size_t cutTop = hdr + viewH - (size_t)scroll;
        result = STCompositeLongScreenshot(upper, lower, cutTop, firstPair ? ftr : 0, ftr);
    }
done:
    free(a.gray); free(b.gray);
    free(ablur); free(bblur);
    return result;
}

#pragma mark - 滚动长截图（增量拼接）

// 把 CGImage 的 [y0, y0+rows) 行转成灰度（与 STGrayCreate 同样的内存约定：第 0 行 = 图像最上方）。
static uint8_t *STScrollGrayRows(CGImageRef cg, size_t y0, size_t rows, size_t *outW) {
    if (!cg || rows == 0) return NULL;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w < 8 || y0 > h || rows > h - y0) return NULL;
    CGImageRef sub = CGImageCreateWithImageInRect(cg, CGRectMake(0, (CGFloat)y0, (CGFloat)w, (CGFloat)rows));
    if (!sub) return NULL;
    size_t stride = w * 4;
    uint8_t *rgba = malloc(rows * stride);
    if (!rgba) { CGImageRelease(sub); return NULL; }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, w, rows, 8, stride, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) { free(rgba); CGImageRelease(sub); return NULL; }
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)rows), sub);
    CGContextRelease(ctx);
    CGImageRelease(sub);
    uint8_t *gray = malloc(w * rows);
    if (!gray) { free(rgba); return NULL; }
    for (size_t i = 0, n = w * rows; i < n; i++) {
        const uint8_t *p = rgba + i * 4;
        gray[i] = (uint8_t)((77u * p[0] + 150u * p[1] + 29u * p[2] + 128u) >> 8);
    }
    free(rgba);
    if (outW) *outW = w;
    return gray;
}

static uint8_t *STScrollBoxDownscale(const uint8_t *g, size_t w, size_t h, int factor) {
    if (!g || factor < 1) return NULL;
    size_t dw = w / (size_t)factor, dh = h / (size_t)factor;
    if (!dw || !dh) return NULL;
    uint8_t *dst = malloc(dw * dh);
    if (!dst) return NULL;
    unsigned area = (unsigned)(factor * factor);
    for (size_t y = 0; y < dh; y++) {
        for (size_t x = 0; x < dw; x++) {
            unsigned sum = 0;
            for (int fy = 0; fy < factor; fy++) {
                const uint8_t *row = g + (y * (size_t)factor + (size_t)fy) * w + x * (size_t)factor;
                for (int fx = 0; fx < factor; fx++) sum += row[fx];
            }
            dst[y * dw + x] = (uint8_t)(sum / area);
        }
    }
    return dst;
}

// 全分辨率细化：粗偏移 center 附近 ±(factor+2) 行内逐行比对未模糊灰度。
static int STScrollRefineOffset(const uint8_t *tailGray, const uint8_t *frameGray, size_t w,
                                size_t viewH, int center, int factor) {
    size_t x0 = w / 50;
    size_t x1 = (size_t)(w * 0.95);
    size_t sb0 = 0, sb1 = 0;
    STScrollbarExcludedColumns(frameGray, w, viewH, &sb0, &sb1);
    if (sb1 > sb0 && sb0 > x0 && sb1 < x1) x1 = sb0;
    if (x1 <= x0 + 16) { x0 = 0; x1 = w; }
    size_t xStride = (x1 - x0) / 300;
    if (xStride < 1) xStride = 1;
    int loD = center - factor - 2, hiD = center + factor + 2;
    if (loD < 1) loD = 1;
    int limit = (int)viewH - 4;
    if (hiD > limit) hiD = limit;
    double best = -1.0, second = -1.0;
    int bestD = -1;
    for (int d = loD; d <= hiD; d++) {
        int rows = (int)viewH - d;
        if (rows < 8) continue;
        double frac = STMatchFraction(tailGray, frameGray, w, 0, 0, d, rows, x0, x1, xStride, 8, 0.02f);
        if (frac > best) { second = best; best = frac; bestD = d; }
        else if (frac > second) second = frac;
    }
    if (bestD < 1 || best < 0.90) return -1;
    if (second > 0 && best < 0.985 && second > best - 0.012) return -1;
    return bestD;
}

// 复制子矩形到独立位图（不复用原帧的像素内存，避免把每帧 12MB 都留在长图里）。
static UIImage *STScrollCopiedSubimage(CGImageRef cg, size_t x0, size_t y0, size_t cw, size_t ch) {
    if (!cg || !cw || !ch) return nil;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (x0 > w || cw > w - x0 || y0 > h || ch > h - y0) return nil;
    CGImageRef sub = CGImageCreateWithImageInRect(cg, CGRectMake((CGFloat)x0, (CGFloat)y0, (CGFloat)cw, (CGFloat)ch));
    if (!sub) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, cw, ch, 8, cw * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) { CGImageRelease(sub); return nil; }
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)cw, (CGFloat)ch), sub);
    CGImageRelease(sub);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!out) return nil;
    UIImage *image = [UIImage imageWithCGImage:out scale:1 orientation:UIImageOrientationUp];
    CGImageRelease(out);
    return image;
}

@interface STScrollStitcher () {
    NSMutableArray<UIImage *> *_chunks;   // 每块都是独立拷贝的行片段
    UIImage *_firstFrame;
    uint8_t *_tailGray;                   // 当前长图最后 viewH 行的灰度（用于下一帧匹配）
    size_t _width, _hdr, _ftr, _viewH;
    NSUInteger _totalHeight;
    NSUInteger _missCount;
    BOOL _ready, _reachedLimit;
}
@end

@implementation STScrollStitcher
- (void)dealloc {
    free(_tailGray);
}
- (BOOL)hasFirstFrame { return _firstFrame != nil || _ready; }
- (BOOL)ready { return _ready; }
- (BOOL)reachedLimit { return _reachedLimit; }
- (NSUInteger)pixelWidth { return _width; }
- (NSUInteger)pixelHeight { return _totalHeight; }
- (void)reset {
    _chunks = nil;
    _firstFrame = nil;
    free(_tailGray);
    _tailGray = NULL;
    _width = _hdr = _ftr = _viewH = 0;
    _totalHeight = 0;
    _missCount = 0;
    _ready = NO;
    _reachedLimit = NO;
}

- (BOOL)appendFrame:(UIImage *)frame {
    CGImageRef fcg = frame.CGImage;
    if (!fcg || _reachedLimit) return NO;
    if (!_ready) {
        if (!_firstFrame) { _firstFrame = frame; return NO; }
        CGImageRef acg = _firstFrame.CGImage;
        if (!acg || CGImageGetWidth(acg) != CGImageGetWidth(fcg) || CGImageGetHeight(acg) != CGImageGetHeight(fcg)) return NO;
        STResetLongStitchState();
        UIImage *acc = STStitchLongScreenshot(_firstFrame, frame);
        if (!acc || !acc.CGImage) {
            // 连续多次对不上（例如一开始就快速滑动导致两帧无重叠）：改用当前帧作为新的起点，
            // 至少能从当前页面继续截取，避免整段会话一直无法开始。
            _missCount += 1;
            if (_missCount >= 12) { _firstFrame = frame; _missCount = 0; }
            return NO;
        }
        _missCount = 0;
        size_t w = CGImageGetWidth(acc.CGImage), h = CGImageGetHeight(acc.CGImage);
        size_t viewH = gLongStitchViewHeight;
        if (w < 64 || h < 128 || viewH < 128 || viewH > h) return NO;
        UIImage *chunk = STScrollCopiedSubimage(acc.CGImage, 0, 0, w, h);
        if (!chunk) return NO;
        uint8_t *tail = STScrollGrayRows(chunk.CGImage, h - viewH, viewH, NULL);
        if (!tail) return NO;
        _chunks = [NSMutableArray arrayWithObject:chunk];
        _width = w;
        _hdr = gLongStitchFixedTopCrop;
        _ftr = gLongStitchFixedBottomCrop;
        _viewH = viewH;
        _totalHeight = h;
        _tailGray = tail;
        _ready = YES;
        _firstFrame = nil;
        return YES;
    }
    size_t w = CGImageGetWidth(fcg), fh = CGImageGetHeight(fcg);
    if (w != _width || fh < _hdr + _viewH) return NO;
    uint8_t *fgray = STScrollGrayRows(fcg, _hdr, _viewH, NULL);
    if (!fgray) return NO;
    int factor = (int)lround((double)w / 220.0);
    if (factor < 1) factor = 1;
    if (factor > 8) factor = 8;
    int offset = -1;
    {
        size_t dw = w / (size_t)factor, dh = _viewH / (size_t)factor;
        if (dw >= 32 && dh >= 24) {
            uint8_t *dtail = STScrollBoxDownscale(_tailGray, w, _viewH, factor);
            uint8_t *dframe = STScrollBoxDownscale(fgray, w, _viewH, factor);
            if (dtail && dframe) {
                int coarse = STFindScrollOffset(dtail, dframe, dw, 0, 0, dh, 0, 0);
                if (coarse >= 1) offset = STScrollRefineOffset(_tailGray, fgray, w, _viewH, coarse * factor, factor);
            }
            free(dtail);
            free(dframe);
        }
    }
    if (offset < 1) { free(fgray); return NO; }
    size_t scroll = (size_t)offset;
    if (scroll >= _viewH) { free(fgray); return NO; }
    if (_totalHeight + scroll > 16000 || (uint64_t)w * (uint64_t)(_totalHeight + scroll) > 24000000ull) {
        _reachedLimit = YES;
        free(fgray);
        return NO;
    }
    // 新帧里要追加的行：viewport 底部 scroll 行（等价于 STCompositeLongScreenshot 的 cutTop 之后）。
    size_t cutTop = _hdr + _viewH - scroll;
    UIImage *chunk = STScrollCopiedSubimage(fcg, 0, cutTop, w, scroll);
    if (!chunk) { free(fgray); return NO; }
    [_chunks addObject:chunk];
    _totalHeight += scroll;
    if (scroll >= _viewH) {
        memcpy(_tailGray, fgray, w * _viewH);
    } else {
        memmove(_tailGray, _tailGray + scroll * w, (_viewH - scroll) * w);
        memcpy(_tailGray + (_viewH - scroll) * w, fgray, scroll * w);
    }
    free(fgray);
    return YES;
}

- (UIImage *)previewImageFittingSize:(CGSize)size {
    if (size.width <= 0 || size.height <= 0) return nil;
    if (!_chunks.count && _firstFrame && _firstFrame.CGImage) {
        CGFloat fw = CGImageGetWidth(_firstFrame.CGImage), fh = CGImageGetHeight(_firstFrame.CGImage);
        if (fw <= 0 || fh <= 0) return nil;
        CGFloat s = MIN(size.width / fw, size.height / fh);
        CGSize outSize = CGSizeMake(MAX(1.0, ceil(fw * s)), MAX(1.0, ceil(fh * s)));
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 1; fmt.opaque = NO;
        return [[[UIGraphicsImageRenderer alloc] initWithSize:outSize format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [_firstFrame drawInRect:CGRectMake(0, 0, outSize.width, outSize.height)];
        }];
    }
    if (!_chunks.count || _width == 0 || _totalHeight == 0) return nil;
    CGFloat scale = MIN(size.width / (CGFloat)_width, size.height / (CGFloat)_totalHeight);
    if (scale <= 0) return nil;
    CGSize outSize = CGSizeMake(MAX(1.0, ceil((CGFloat)_width * scale)), MAX(1.0, ceil((CGFloat)_totalHeight * scale)));
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = NO; fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    NSArray<UIImage *> *chunks = _chunks;
    size_t width = _width;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:outSize format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGContextSetInterpolationQuality(cg, kCGInterpolationLow);
        CGContextScaleCTM(cg, scale, scale);
        CGFloat y = 0;
        for (UIImage *chunk in chunks) {
            CGFloat h = chunk.size.height;
            [chunk drawInRect:CGRectMake(0, y, (CGFloat)width, h)];
            y += h;
        }
    }];
}

- (UIImage *)renderedImage {
    if (!_chunks.count || _width == 0 || _totalHeight == 0) return nil;
    if (_totalHeight > 16000 || (uint64_t)_width * (uint64_t)_totalHeight > 24000000ull) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES; fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    NSArray<UIImage *> *chunks = _chunks;
    size_t width = _width, height = _totalHeight;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake((CGFloat)width, (CGFloat)height) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGContextSetInterpolationQuality(cg, kCGInterpolationNone);
        [[UIColor whiteColor] setFill];
        CGContextFillRect(cg, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height));
        CGFloat y = 0;
        for (UIImage *chunk in chunks) {
            CGFloat h = chunk.size.height;
            [chunk drawInRect:CGRectMake(0, y, (CGFloat)width, h)];
            y += h;
        }
    }];
}
@end
