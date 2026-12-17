#import "STLongStitch.h"
#import <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

// Vertical long-screenshot stitching.
//
// 1. Convert both screenshots to 8-bit grayscale.
// 2. Coarse search a downscaled edge map for the scroll offset d: compare the
//    lower screenshot's visible region below its status/navigation area with
//    the upper screenshot shifted by d rows. Ignore the home indicator band of
//    the upper screenshot and flat (featureless) pixels.
// 3. Require a clear winner (low score and a distinct second-best offset), then
//    refine the offset at full resolution.
// 4. Composite the upper screenshot with the part of the lower screenshot below
//    the overlap. No overlap -> nil, never a blind concatenation.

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

static inline int STFullGradient(const STGrayImage *img, size_t x, size_t y);
static size_t STFixedBottomOverlayCrop(const STGrayImage *a,const STGrayImage *b){
    if(!a||!b||!a->gray||!b->gray||a->width!=b->width||a->height!=b->height)return 0;
    size_t w=a->width,h=a->height,begin=(size_t)(h*.66),end=(size_t)(h*.98),span=end-begin;
    const size_t bands[2][2]={{w/28,w/9},{w-w/9,w-w/32}}; // fixed left speaker and right controls
    size_t run=0,runStart=0;
    for(size_t y=begin;y<end;y++){
        BOOL identical[2]={NO,NO};
        for(int j=0;j<2;j++){
            size_t x0=bands[j][0],x1=bands[j][1];uint64_t sa=0,sb=0,saa=0,sbb=0;int64_t sab=0;size_t n=0;
            for(size_t x=x0;x<x1;x+=2){int va=STFullGradient(a,x,y),vb=STFullGradient(b,x,y);sa+=va;sb+=vb;saa+=(uint64_t)va*va;sbb+=(uint64_t)vb*vb;sab+=(int64_t)va*vb;n++;}
            if(n<8)continue;double ma=(double)sa/n,mb=(double)sb/n,va=(double)saa/n-ma*ma,vb=(double)sbb/n-mb*mb,den=sqrt(fmax(0,va)*fmax(0,vb));
            if(den>1){double c=(((double)sab/n)-ma*mb)/den;identical[j]=c>0.90;}
        }
        if(identical[0]&&identical[1]){if(!run)runStart=y;run++;}
        else run=0;
        if(run>=26){
            size_t cropStart=runStart>5?runStart-5:runStart;
            size_t crop=h-cropStart;
            if(crop>(size_t)(h*.30)||crop<(size_t)(h*.08))return 0;
            return crop;
        }
    }
    return 0;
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

static size_t gLongStitchFixedBottomCrop = 0;
static size_t gLongStitchReferenceWidth = 0;
static size_t gLongStitchReferenceHeight = 0;
void STResetLongStitchState(void) { gLongStitchFixedBottomCrop=0; gLongStitchReferenceWidth=0; gLongStitchReferenceHeight=0; }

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
    STGrayImage a=STGrayCreate(upper), b=STGrayCreate(lower);
    UIImage *result=nil;
    if(!a.gray||!b.gray||a.width!=b.width||a.height<b.height) goto done;
    size_t W=a.width, screenH=b.height;
    BOOL firstPair=(gLongStitchReferenceWidth==0);
    size_t footerCrop=firstPair ? STFixedBottomOverlayCrop(&a,&b) : 0;
    if(footerCrop>=screenH*0.25) footerCrop=0;
    size_t viewH=screenH-footerCrop;
    if(viewH<128) { footerCrop=0; viewH=screenH; }
    if(firstPair){ gLongStitchFixedBottomCrop=footerCrop; gLongStitchReferenceWidth=W; gLongStitchReferenceHeight=screenH; }
    // Search only scrollable content, excluding the chat composer which remains
    // pinned to the bottom of the screen in every screenshot.
    STGrayImage upperView=a;
    upperView.height=viewH;
    // For the first pair, the screenshot starts at row zero. For subsequent
    // steps, align against the bottom-most scrollable viewport of the stitched image.
    upperView.gray=firstPair ? a.gray : a.gray+(a.height-viewH)*W;
    STGrayImage lowerView=b;
    lowerView.height=viewH;

    int factor=(int)lround((double)W/430.0);
    if(factor<1) factor=1; if(factor>6) factor=6;
    size_t dw=0,dh=0;
    uint8_t *da=STGrayDownscale(&upperView,factor,&dw,&dh);
    size_t dbw=0,dbh=0;
    uint8_t *db=STGrayDownscale(&lowerView,factor,&dbw,&dbh);
    if(!da||!db||dw<32||dh<64||dbw!=dw||dbh!=dh){free(da);free(db);goto fallback;}
    int16_t *ea=STEdgeMap(da,dw,dh),*eb=STEdgeMap(db,dw,dh);
    free(da);free(db);
    if(!ea||!eb){free(ea);free(eb);goto fallback;}
    int skipTop=(int)(dh*0.07),skipBottom=(int)(dh*0.02),minMatch=(int)(dh*0.03);
    int dMin=(int)(dh*0.02);if(dMin<3)dMin=3;
    int dMax=(int)dh-skipTop-skipBottom-minMatch;
    double *scores=NULL;int bestD=-1;double best=INFINITY;
    if(dMax>dMin){
        scores=malloc((size_t)(dMax+1)*sizeof(double));
        if(!scores){free(ea);free(eb);goto fallback;}
        for(int i=0;i<=dMax;i++)scores[i]=INFINITY;
        long minFeatures=(long)(dw/5);if(minFeatures<80)minFeatures=80;
        for(int d=dMin;d<=dMax;d++){
            long features=0;
            double score=STCoarseScore(ea,eb,dw,dh,d,skipTop,skipBottom,10,minFeatures,&features);
            scores[d]=score;if(score<best){best=score;bestD=d;}
        }
    }
    free(ea);free(eb);
    if(bestD<0||!isfinite(best)||best>48.0){free(scores);goto fallback;}
    double second=INFINITY;
    for(int d=dMin;d<=dMax;d++) if(abs(d-bestD)>2&&scores[d]<second) second=scores[d];
    free(scores);
    // Accept a repeated-content best only when there is a pronounced gap to second place.
    if(isfinite(second)&&second<best*1.035) goto fallback;

    int center=bestD*factor, lo=center-factor, hi=center+factor;
    if(lo<1)lo=1;
    int skipTopFull=(int)(viewH*0.07),skipBottomFull=(int)(viewH*0.02),minMatchFull=(int)(viewH*0.03);
    int dLimit=(int)viewH-skipTopFull-skipBottomFull-minMatchFull;
    if(hi>dLimit)hi=dLimit;
    double bestFull=INFINITY;int bestFullD=-1;
    long minFeaturesFull=(long)(W/6);if(minFeaturesFull<200)minFeaturesFull=200;
    for(int d=lo;d<=hi;d++){
        long features=0;double score=STFullScore(&upperView,&lowerView,d,skipTopFull,skipBottomFull,26,minFeaturesFull,&features);
        if(score<bestFull){bestFull=score;bestFullD=d;}
    }
    if(bestFullD>=1&&isfinite(bestFull)&&bestFull<=72.0){
        size_t scroll=(size_t)bestFullD;
        if(scroll>=viewH) goto fallback;
        size_t cutTop=viewH-scroll;
        result=STCompositeLongScreenshot(upper,lower,cutTop,firstPair?footerCrop:0,firstPair?footerCrop:0);
        goto done;
    }

fallback:
    // Conservative fallback: if content overlap could not be established, do not
    // concatenate with an invented seam. Return nil so the UI asks for a better scroll.
    result=nil;
done:
    free(a.gray);free(b.gray);
    return result;
}
