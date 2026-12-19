#import "STLongStitch.h"
#import <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

// Vertical long-screenshot stitching.
//
// 1. Convert both screenshots to 8-bit grayscale.
// 2. Detect the static UI chrome that does not scroll: the fixed top header
//    (status bar + navigation/title/search area) and the fixed bottom overlay
//    (chat composer / toolbar). They are identical in both shots at the same rows,
//    so the first differing run marks where scrollable content starts/ends.
// 3. Compare the two scrollable viewports only: lower row y matches upper row y+d
//    for y in [0, Vc-d). Coarse edge-map search gives candidate offsets, then a
//    full-resolution gradient check refines the winner.
// 4. Composite the upper image with the not-yet-shown rows of the lower image.
//    No clear match -> nil, never a blind concatenation.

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

// |dx| + |dy| central differences, stored as int16 (max 510).
static int16_t *STEdgeMap(const uint8_t *g, size_t w, size_t h) {
    int16_t *edges = calloc(w * h, sizeof(int16_t));
    if (!edges) return NULL;
    for (size_t y = 0; y < h; y++) {
        const uint8_t *row = g + y * w;
        const uint8_t *up = g + (y ? y - 1 : 0) * w;
        const uint8_t *down = g + (y + 1 < h ? y + 1 : y) * w;
        int16_t *dst = edges + y * w;
        for (size_t x = 0; x < w; x++) {
            int gx = (int)row[x + 1 < w ? x + 1 : x] - (int)row[x ? x - 1 : x];
            int gy = (int)down[x] - (int)up[x];
            dst[x] = (int16_t)(abs(gx) + abs(gy));
        }
    }
    return edges;
}

// Compare edge maps when the upper view is shifted up by d rows: upper[y+d] vs
// lower[y] for y in [skipB, h-skipBottom-d). (skipB/skipBottom are zero because
// the fixed chrome was already cropped from both views.)
static double STCoarseScore(const int16_t *ea, const int16_t *eb, size_t w, size_t h,
                            int d, int skipB, int skipBottom, int minEdge,
                            long minFeatures, long *outFeatures) {
    long start = skipB;
    long end = (long)h - skipBottom - d;
    if (end <= start) return INFINITY;
    long long sum = 0;
    long count = 0;
    for (long y = start; y < end; y++) {
        const int16_t *ra = ea + (size_t)(y + d) * w;
        const int16_t *rb = eb + (size_t)y * w;
        for (size_t x = 0; x < w; x++) {
            int va = ra[x], vb = rb[x];
            if (va < minEdge && vb < minEdge) continue;
            sum += abs(va - vb);
            count++;
        }
    }
    if (outFeatures) *outFeatures = count;
    if (count < minFeatures || count == 0) return INFINITY;
    return (double)sum / (double)count;
}

static inline int STFullGradient(const STGrayImage *img, size_t x, size_t y) {
    size_t w = img->width, h = img->height;
    const uint8_t *row = img->gray + y * w;
    const uint8_t *up = img->gray + (y ? y - 1 : 0) * w;
    const uint8_t *down = img->gray + (y + 1 < h ? y + 1 : y) * w;
    int gx = (int)row[x + 1 < w ? x + 1 : x] - (int)row[x ? x - 1 : x];
    int gy = (int)down[x] - (int)up[x];
    return abs(gx) + abs(gy);
}

static double STFullScore(const STGrayImage *a, const STGrayImage *b, int d,
                          int skipB, int skipBottom, int minEdge,
                          long minFeatures, long *outFeatures) {
    size_t w = a->width, h = a->height;
    long start = skipB;
    long end = (long)h - skipBottom - d;
    if (end <= start) return INFINITY;
    long long sum = 0;
    long count = 0;
    for (long y = start; y < end; y++) {
        for (size_t x = 0; x < w; x++) {
            int va = STFullGradient(a, x, (size_t)(y + d));
            int vb = STFullGradient(b, x, (size_t)y);
            if (va < minEdge && vb < minEdge) continue;
            sum += abs(va - vb);
            count++;
        }
    }
    if (outFeatures) *outFeatures = count;
    if (count < minFeatures || count == 0) return INFINITY;
    return (double)sum / (double)count;
}

static int STCompareDoubles(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static double STMedianOfDoubles(double *values, size_t count) {
    if (!count) return 0.0;
    double *copy = malloc(count * sizeof(double));
    if (!copy) return values[0];
    memcpy(copy, values, count * sizeof(double));
    qsort(copy, count, sizeof(double), STCompareDoubles);
    double result = copy[count / 2];
    free(copy);
    return result;
}

// Static chrome detection: rows [0, header) and [h-footer, h) are identical in
// both screenshots (the UI on top of / below the scrollable area). Content rows
// differ because the list scrolled, so the first sustained difference run marks
// the content boundary. Cropping the same rows from both views keeps the
// upper[y+d] == lower[y] relation intact even if the estimate swallows a few
// blank content rows.
static void STDetectFixedOverlay(const STGrayImage *a, const STGrayImage *b, size_t *outHeader, size_t *outFooter) {
    size_t header = 0, footer = 0;
    size_t w = a->width, h = b->height;
    if (!w || h < 64 || a->height < h) { *outHeader = 0; *outFooter = 0; return; }
    size_t x0 = w / 10, x1 = w - w / 10;
    if (x1 <= x0 + 8) { x0 = 0; x1 = w; }
    size_t cols = x1 - x0;

    size_t maxy = (size_t)(h * 0.32);
    if (maxy < 40) maxy = 40;
    if (maxy > h) maxy = h;
    double *diff = malloc(maxy * sizeof(double));
    if (diff) {
        for (size_t y = 0; y < maxy; y++) {
            const uint8_t *ra = a->gray + y * w, *rb = b->gray + y * w;
            unsigned long long sum = 0;
            for (size_t x = x0; x < x1; x++) sum += (unsigned long long)abs((int)ra[x] - (int)rb[x]);
            diff[y] = (double)sum / (double)cols;
        }
        size_t baseCount = maxy < 150 ? maxy : 150;
        double base = STMedianOfDoubles(diff, baseCount);
        double th = fmax(base + 3.0, fmax(base * 1.8, 2.0));
        // Skip the status bar band: its time/temperature/current/network text
        // changes between screenshots, which used to be mistaken for scrolling
        // content and produced a tiny header crop. Start below it instead.
        size_t startY = (size_t)(h * 0.055);
        if (startY < 24) startY = 24;
        if (maxy > startY + 24) {
            for (size_t y = startY; y + 12 < maxy; y++) {
                if (diff[y] > th) {
                    int hits = 0;
                    for (size_t k = y; k < y + 12; k++) if (diff[k] > th) hits++;
                    if (hits >= 6) { header = y > 3 ? y - 3 : 0; break; }
                }
            }
        }
        free(diff);
    }

    size_t footMax = (size_t)(h * 0.40);
    if (footMax > h) footMax = h;
    diff = malloc(footMax * sizeof(double));
    if (diff) {
        for (size_t i = 0; i < footMax; i++) {
            size_t y = h - footMax + i;
            const uint8_t *ra = a->gray + y * w, *rb = b->gray + y * w;
            unsigned long long sum = 0;
            for (size_t x = x0; x < x1; x++) sum += (unsigned long long)abs((int)ra[x] - (int)rb[x]);
            diff[i] = (double)sum / (double)cols;
        }
        size_t baseCount = footMax < 150 ? footMax : 150;
        double base = STMedianOfDoubles(diff + (footMax - baseCount), baseCount);
        double th = fmax(base + 3.0, fmax(base * 1.8, 2.0));
        for (long i = (long)footMax - 24; i > 12; i--) {
            if (diff[i] > th) {
                int hits = 0;
                long from = i - 12; if (from < 0) from = 0;
                for (long k = from; k <= i; k++) if (diff[k] > th) hits++;
                if (hits >= 6) {
                    long crop = ((long)footMax - 1 - i) - 3;
                    footer = crop > 0 ? (size_t)crop : 0;
                    break;
                }
            }
        }
        free(diff);
    }

    if (header > (size_t)(h * 0.30)) header = 0;
    if (footer > (size_t)(h * 0.35)) footer = 0;
    if (h - header - footer < 128) { header = 0; footer = 0; }
    *outHeader = header;
    *outFooter = footer;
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
    // Use UIImage drawing inside UIGraphicsImageRenderer's UIKit-flipped context.
    // Raw CGContextDrawImage would render both halves upside down here.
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

UIImage *STStitchLongScreenshot(UIImage *upper, UIImage *lower) {
    if (!upper || !lower) return nil;
    STGrayImage a = STGrayCreate(upper), b = STGrayCreate(lower);
    UIImage *result = nil;
    if (!a.gray || !b.gray || a.width != b.width || a.height < b.height) goto done;

    size_t screenH = b.height;
    BOOL firstPair = (gLongStitchReferenceWidth == 0);
    size_t hdr = 0, ftr = 0, viewH = 0;
    if (firstPair) {
        STDetectFixedOverlay(&a, &b, &hdr, &ftr);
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

    // Scrollable viewports only: fixed header/footer rows are identical in both
    // screenshots and would otherwise be compared against scrolled content.
    STGrayImage up, lo;
    up.width = a.width; up.height = viewH;
    up.gray = firstPair ? (a.gray + hdr * a.width) : (a.gray + (a.height - viewH) * a.width);
    lo.width = b.width; lo.height = viewH;
    lo.gray = b.gray + hdr * b.width;

    int factor = (int)lround((double)a.width / 430.0);
    if (factor < 1) factor = 1;
    if (factor > 6) factor = 6;
    size_t dw = 0, dh = 0, dbw = 0, dbh = 0;
    uint8_t *da = STGrayDownscale(&up, factor, &dw, &dh);
    uint8_t *db = STGrayDownscale(&lo, factor, &dbw, &dbh);
    if (!da || !db || dw < 32 || dh < 24 || dbw != dw || dbh != dh) { free(da); free(db); goto done; }
    int16_t *ea = STEdgeMap(da, dw, dh), *eb = STEdgeMap(db, dw, dh);
    free(da); free(db);
    if (!ea || !eb) { free(ea); free(eb); goto done; }

    int dMin = (int)(dh * 0.004); if (dMin < 2) dMin = 2;
    int minOverlap = (int)(dh * 0.02); if (minOverlap < 12) minOverlap = 12;
    int dMax = (int)dh - minOverlap;
    double *scores = NULL;
    int bestD = -1;
    double best = INFINITY;
    if (dMax > dMin) {
        scores = malloc((size_t)(dMax + 1) * sizeof(double));
        if (!scores) { free(ea); free(eb); goto done; }
        for (int i = 0; i <= dMax; i++) scores[i] = INFINITY;
        long minFeatures = (long)(dw / 18); if (minFeatures < 24) minFeatures = 24;
        for (int d = dMin; d <= dMax; d++) {
            long features = 0;
            double score = STCoarseScore(ea, eb, dw, dh, d, 0, 0, 8, minFeatures, &features);
            scores[d] = score;
            if (score < best) { best = score; bestD = d; }
        }
    }
    free(ea); free(eb);
    if (bestD < 0 || !isfinite(best) || best > 42.0) { free(scores); goto done; }
    double second = INFINITY;
    for (int d = dMin; d <= dMax; d++) {
        if (abs(d - bestD) > 2 && scores[d] < second) second = scores[d];
    }
    free(scores);
    // Only treat a close runner-up as ambiguous when the winner is not already strong.
    if (isfinite(second) && second < best * 1.05 && best > 14.0) goto done;

    int center = bestD * factor, loD = center - factor - 1, hiD = center + factor + 1;
    if (loD < 1) loD = 1;
    int limit = (int)viewH - 6;
    if (hiD > limit) hiD = limit;
    double bestFull = INFINITY;
    int bestFullD = -1;
    long minFeaturesFull = 80;
    for (int d = loD; d <= hiD; d++) {
        long features = 0;
        double score = STFullScore(&up, &lo, d, 0, 0, 18, minFeaturesFull, &features);
        if (score < bestFull) { bestFull = score; bestFullD = d; }
    }
    if (bestFullD >= 1 && isfinite(bestFull) && bestFull <= 64.0) {
        size_t scroll = (size_t)bestFullD;
        if (scroll < viewH) {
            size_t cutTop = hdr + viewH - scroll;
            result = STCompositeLongScreenshot(upper, lower, cutTop, firstPair ? ftr : 0, ftr);
        }
    }
done:
    free(a.gray); free(b.gray);
    return result;
}
