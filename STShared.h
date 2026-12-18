#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#include <string.h>

#define ST_DOMAIN CFSTR("com.netskao.screenshottools")
#define ST_CHANGED CFSTR("com.netskao.screenshottools.settingschanged")
#define ST_MASTER_KEY CFSTR("STPluginEnabled")
#define ST_FRAME_KEY CFSTR("STDeviceFrameEnabled")
#define ST_PAIR_KEY CFSTR("STSideBySideEnabled")
#define ST_LONG_KEY CFSTR("STLongScreenshotEnabled")
#define ST_EDIT_KEY CFSTR("STImageEditEnabled")
#define ST_PAIR_FRAME_KEY CFSTR("STPairFrameEnabled")
#define ST_BUTTON_ORDER_KEY CFSTR("STButtonOrder")
#define ST_OVERLAY_X_KEY CFSTR("STOverlayXPosition")
#define ST_OVERLAY_Y_KEY CFSTR("STOverlayYPosition")
#define ST_OVERLAY_BG_KEY CFSTR("STOverlayBackgroundColor")
#define ST_OVERLAY_ALPHA_KEY CFSTR("STOverlayBackgroundOpacity")
#define ST_OVERLAY_SCALE_KEY CFSTR("STOverlayButtonScale")
#define ST_OVERLAY_ANIM_KEY CFSTR("STOverlayAnimationStyle")
typedef NS_ENUM(NSInteger, STOverlayAnimationStyle) {
    STOverlayAnimationSpringRight = 0,
    STOverlayAnimationFadeUp = 1,
    STOverlayAnimationScalePop = 2,
    STOverlayAnimationWave = 3
};
static inline NSInteger STOverlayAnimationStyleValue(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_ANIM_KEY, ST_DOMAIN));
    NSInteger style = [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value integerValue] : STOverlayAnimationSpringRight;
    return MAX(STOverlayAnimationSpringRight, MIN(STOverlayAnimationWave, style));
}
static inline NSString *STOverlayAnimationStyleTitle(NSInteger style) {
    switch (style) {
        case STOverlayAnimationFadeUp: return @"淡入上浮";
        case STOverlayAnimationScalePop: return @"缩放弹出";
        case STOverlayAnimationWave: return @"波浪依次";
        default: return @"右侧 Q 弹";
    }
}
#define ST_REC_KEY CFSTR("STRecFrameEnabled")
#define ST_REC_ASK_KEY CFSTR("STRecAskBGMEnabled")
#define ST_REC_BGM_MUTE_KEY CFSTR("STRecBGMMuteOriginal")
#define ST_LONG_COUNT_KEY CFSTR("STLastLongShotCount")
#define ST_SOURCE_COUNT_KEY CFSTR("STSourceScreenshotCount")
#define ST_SOURCE_FINGERPRINTS_KEY CFSTR("STSourceFingerprints")
// Stamped into every persisted fingerprint; readers ignore entries without the
// tag so a stale or foreign dump can never trigger the delete-original prompt.
static const char kSTSourceFingerprintTag[] = "STF2";
#define ST_PREFIX "com.netskao.screenshottools."
#define ST_SHOW CFSTR(ST_PREFIX "overlay.show")
#define ST_HIDE CFSTR(ST_PREFIX "overlay.hide")
#define ST_CAPTURE CFSTR(ST_PREFIX "overlay.capture")
#define ST_FRAME CFSTR(ST_PREFIX "action.deviceframe.v2")
#define ST_PAIR CFSTR(ST_PREFIX "action.sidebyside")
#define ST_LONG CFSTR(ST_PREFIX "action.longscreenshot")
#define ST_EDIT CFSTR(ST_PREFIX "action.imageedit")
#define ST_EDIT_SHOW CFSTR(ST_PREFIX "overlay.editshow")
#define ST_EDIT_CLOSED CFSTR(ST_PREFIX "overlay.editclosed")
#define ST_SAVED CFSTR(ST_PREFIX "result.saved")
#define ST_PAIR_SAVED CFSTR(ST_PREFIX "result.pairsaved")
#define ST_NEED_TWO CFSTR(ST_PREFIX "result.needtwo")
#define ST_NO_IMAGE CFSTR(ST_PREFIX "result.noimage")
#define ST_NO_ACCESS CFSTR(ST_PREFIX "result.noaccess")
#define ST_FAILED CFSTR(ST_PREFIX "result.failed")
#define ST_NO_FRAME CFSTR(ST_PREFIX "result.noframe")
#define ST_FRAME_DENIED CFSTR(ST_PREFIX "result.framedenied")
#define ST_CUSTOM_SAVED CFSTR(ST_PREFIX "result.customsaved")
#define ST_BUILTIN_SAVED CFSTR(ST_PREFIX "result.builtinsaved")
#define ST_BAD_FRAME CFSTR(ST_PREFIX "result.badframe")
#define ST_LONG_SAVED CFSTR(ST_PREFIX "result.longsaved")
#define ST_NO_OVERLAP CFSTR(ST_PREFIX "result.nooverlap")
#define ST_BUSY CFSTR(ST_PREFIX "result.busy")

static inline CGFloat STOverlayButtonScale(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 1.0;
    return MAX(0.75, MIN(1.40, scale));
}
static inline BOOL STFlag(CFStringRef key, BOOL defaultValue) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : defaultValue;
}
static inline BOOL STRawEnabled(CFStringRef key) {
    return STFlag(key, YES);
}
static inline BOOL STMasterEnabled(void) {
    return STRawEnabled(ST_MASTER_KEY);
}
static inline CGFloat STFloatValue(CFStringRef key, CGFloat defaultValue) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : defaultValue;
}
static inline UIColor *STOverlayButtonBackgroundColor(void) {
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_BG_KEY, ST_DOMAIN));
    CGFloat alpha = STFloatValue(ST_OVERLAY_ALPHA_KEY, 0.84);
    alpha = MAX(0.0, MIN(1.0, alpha));
    if ([stored isKindOfClass:NSString.class] && [stored length] == 6) {
        unsigned int rgb = 0;
        NSScanner *scanner = [NSScanner scannerWithString:stored];
        if ([scanner scanHexInt:&rgb]) {
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0 alpha:alpha];
        }
    }
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return trait.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.14 alpha:alpha] : [UIColor colorWithWhite:1.0 alpha:alpha];
    }];
}
static inline BOOL STEnabled(CFStringRef key) {
    if (CFEqual(key, ST_MASTER_KEY)) return STMasterEnabled();
    return STMasterEnabled() && STRawEnabled(key);
}
static inline void STPost(CFStringRef name) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, NULL, NULL, YES);
}
static inline void STPostInfo(CFStringRef name, NSDictionary *info) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name,
        (__bridge CFDictionaryRef)info, NULL, YES);
}
static inline void STListen(CFStringRef name, CFNotificationCallback callback) {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, callback, name,
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

static inline NSArray<NSString *> *STLiveMarkerPaths(void) {
    return @[@"/var/tmp/STLiveFramed", @"/private/var/tmp/STLiveFramed",
             @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/liveframed"];
}
static inline NSArray<NSString *> *STEditorTransferPaths(void) {
    return @[@"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/edit_input.png",
             @"/var/jb/Library/Application Support/ScreenshotTools/edit_input.png",
             @"/private/var/tmp/STEdit_input.png",
             @"/var/tmp/STEdit_input.png"];
}
static inline NSData *STTaggedFingerprint(NSData *raw) {
    if (raw.length != 1024) return nil;
    NSMutableData *data = [NSMutableData dataWithBytes:kSTSourceFingerprintTag length:4];
    [data appendData:raw];
    return data;
}
static inline BOOL STUntagFingerprint(NSData *data, NSData **rawOut) {
    if (data.length != 1028) return NO;
    static const char tag[4] = "STF2";
    if (memcmp(data.bytes, tag, 4) != 0) return NO;
    if (rawOut) *rawOut = [data subdataWithRange:NSMakeRange(4, 1024)];
    return YES;
}
static inline NSString *STSourceFingerprintPath(void) {
    return @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/source_fingerprints.plist";
}
static inline NSData *STSourceFingerprint(UIImage *image) {
    CGImageRef source=image.CGImage; if(!source) return nil;
    // Make a small perceptual grayscale thumbnail; store raw pixels (not a cryptographic
    // hash) so Photos' harmless recoding/resizing does not prevent source matching.
    const size_t W=32,H=32; uint8_t pixels[W*H]; memset(pixels,0,sizeof(pixels));
    CGColorSpaceRef cs=CGColorSpaceCreateDeviceGray(); CGContextRef ctx=CGBitmapContextCreate(pixels,W,H,8,W,cs,kCGImageAlphaNone); CGColorSpaceRelease(cs);
    if(!ctx)return nil;
    CGContextSetInterpolationQuality(ctx,kCGInterpolationMedium);
    // Aspect-fit into a centered thumbnail so Photos renditions with slight padding
    // differences do not scramble every fingerprint byte.
    CGFloat sw=CGImageGetWidth(source), sh=CGImageGetHeight(source);
    CGFloat scale=MIN((CGFloat)W/MAX(sw,1),(CGFloat)H/MAX(sh,1));
    CGFloat dw=sw*scale, dh=sh*scale, ox=(W-dw)/2.0, oy=(H-dh)/2.0;
    CGContextTranslateCTM(ctx,0,H); CGContextScaleCTM(ctx,1,-1);
    CGContextDrawImage(ctx,CGRectMake(ox,oy,dw,dh),source); CGContextRelease(ctx);
    return [NSData dataWithBytes:pixels length:sizeof(pixels)];
}
static inline NSArray<NSData *> *STReadSourceFingerprints(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value=CFBridgingRelease(CFPreferencesCopyAppValue(ST_SOURCE_FINGERPRINTS_KEY, ST_DOMAIN));
    NSArray *encoded=[value isKindOfClass:NSArray.class] ? value : nil;
    if(!encoded.count) encoded=[NSArray arrayWithContentsOfFile:STSourceFingerprintPath()];
    NSMutableArray *result=[NSMutableArray array];
    for(id item in encoded) if([item isKindOfClass:NSString.class]) {
        NSData *d=[[NSData alloc] initWithBase64EncodedString:item options:0];
        NSData *raw=nil;
        if(d && STUntagFingerprint(d, &raw)) [result addObject:raw];
    }
    return [result copy];
}
static inline BOOL STFingerprintsMatch(NSData *a, NSData *b) {
    if(a.length!=b.length || a.length==0) return NO;
    const uint8_t *x=(const uint8_t *)a.bytes,*y=(const uint8_t *)b.bytes; unsigned long long total=0;
    for(NSUInteger i=0;i<a.length;i++) total+=(unsigned long long)abs((int)x[i]-(int)y[i]);
    return (double)total/(double)a.length < 24.0;
}
static inline void STWriteSourceFingerprints(NSArray<UIImage *> *images) {
    NSMutableArray *encoded=[NSMutableArray array];
    for(UIImage *image in images) {
        NSData *tagged=STTaggedFingerprint(STSourceFingerprint(image));
        if(tagged) [encoded addObject:[tagged base64EncodedStringWithOptions:0]];
    }
    // cfprefsd is shared between SpringBoard and ScreenshotServicesService and is
    // not blocked by the service sandbox; also keep the old file as a fallback.
    CFPreferencesSetAppValue(ST_SOURCE_FINGERPRINTS_KEY, (__bridge CFPropertyListRef)[encoded copy], ST_DOMAIN);
    CFPreferencesSetAppValue(ST_SOURCE_COUNT_KEY, (__bridge CFPropertyListRef)@(images.count), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *path=STSourceFingerprintPath(); [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    [encoded writeToFile:path atomically:YES];
    NSString *countPath=[[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"last_source_count.txt"];
    [[NSString stringWithFormat:@"%lu",(unsigned long)images.count] writeToFile:countPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static inline void STClearSourceFingerprints(void) {
    CFPreferencesSetAppValue(ST_SOURCE_FINGERPRINTS_KEY, NULL, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_SOURCE_COUNT_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    [[NSFileManager defaultManager] removeItemAtPath:STSourceFingerprintPath() error:nil];
    NSString *countPath=[[STSourceFingerprintPath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"last_source_count.txt"];
    [[NSFileManager defaultManager] removeItemAtPath:countPath error:nil];
}
static inline NSURL *STBGMFolder(void) {
    return [NSURL fileURLWithPath:@"/var/mobile/Library/Preferences/com.netskao.screenshottools.bgm" isDirectory:YES];
}
static inline NSArray<NSURL *> *STBGMURLs(void) {
    NSArray<NSURL *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:STBGMFolder()
        includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSMutableArray<NSURL *> *result = [NSMutableArray array];
    NSSet<NSString *> *audioExt = [NSSet setWithObjects:@"m4a", @"mp3", @"wav", @"aac", @"caf", @"flac", @"aiff", @"aif", @"ogg", @"opus", nil];
    for (NSURL *url in items) {
        if ([url.lastPathComponent hasPrefix:@"."]) continue;
        if (![audioExt containsObject:url.pathExtension.lowercaseString]) continue;
        [result addObject:url];
    }
    [result sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedCaseInsensitiveCompare:b.lastPathComponent];
    }];
    return [result copy];
}
static inline NSURL *STBGMFileURL(void) {
    return STBGMURLs().firstObject;
}

FOUNDATION_EXPORT void STInstallScreenshotOverlayObservers(void);
FOUNDATION_EXPORT void STExcludeFromSnapshotRecursive(UIView *view);
