#import <UIKit/UIKit.h>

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
#define STEditorThemeKey CFSTR("STEditorTheme")
#define ST_REC_KEY CFSTR("STRecFrameEnabled")
#define ST_REC_ASK_KEY CFSTR("STRecAskBGMEnabled")
#define ST_REC_BGM_MUTE_KEY CFSTR("STRecBGMMuteOriginal")
#define ST_REC_HUD_STYLE_KEY CFSTR("STRecHUDStyle")
typedef NS_ENUM(NSInteger, STEditorTheme) {
    STEditorThemeLightGlass = 0, // 浅色磨砂
    STEditorThemeDarkGlass = 1,  // 深色玻璃（默认）
    STEditorThemeMidnight = 2    // 纯黑极简
};
static inline NSInteger STEditorThemeValue(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(STEditorThemeKey, ST_DOMAIN));
    NSInteger theme = [value isKindOfClass:NSNumber.class] ? [value integerValue] : STEditorThemeDarkGlass;
    return MAX(STEditorThemeLightGlass, MIN(STEditorThemeMidnight, theme));
}
static inline NSString *STEditorThemeTitle(NSInteger theme) {
    switch (theme) {
        case STEditorThemeLightGlass: return @"浅色磨砂";
        case STEditorThemeDarkGlass: return @"深色玻璃";
        case STEditorThemeMidnight: return @"纯黑极简";
        default: return @"深色玻璃";
    }
}
static inline CGFloat STOverlayButtonScale(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 1.0;
    return MAX(0.75, MIN(1.40, scale));
}
typedef NS_ENUM(NSInteger, STRecHUDStyle) {
    STRecHUDStyleRing = 0,     // 圆环（旧样式）
    STRecHUDStyleCapsule = 1,  // 胶囊填充条
    STRecHUDStyleCard = 2,     // 卡片横条
    STRecHUDStyleSegments = 3, // 分段进度条
    STRecHUDStyleSquare = 4    // 方块百分比
};
static inline NSInteger STRecHUDStyleValue(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_REC_HUD_STYLE_KEY, ST_DOMAIN));
    NSInteger style = [value isKindOfClass:NSNumber.class] ? [value integerValue] : STRecHUDStyleCapsule;
    return MAX(STRecHUDStyleRing, MIN(STRecHUDStyleSquare, style));
}
static inline NSString *STRecHUDStyleTitle(NSInteger style) {
    switch (style) {
        case STRecHUDStyleRing: return @"圆环";
        case STRecHUDStyleCapsule: return @"胶囊填充条";
        case STRecHUDStyleCard: return @"卡片横条";
        case STRecHUDStyleSegments: return @"分段进度条";
        case STRecHUDStyleSquare: return @"方块百分比";
        default: return @"胶囊填充条";
    }
}
#define ST_LONG_COUNT_KEY CFSTR("STLastLongShotCount")
#define ST_PREFIX "com.netskao.screenshottools."
#define ST_SHOW CFSTR(ST_PREFIX "overlay.show")
#define ST_HIDE CFSTR(ST_PREFIX "overlay.hide")
#define ST_FRAME CFSTR(ST_PREFIX "action.deviceframe.v2")
#define ST_PAIR CFSTR(ST_PREFIX "action.sidebyside")
#define ST_LONG CFSTR(ST_PREFIX "action.longscreenshot")
#define ST_EDIT CFSTR(ST_PREFIX "action.imageedit")
#define ST_EDIT_SHOW CFSTR(ST_PREFIX "overlay.editshow")
#define ST_EDIT_CLOSED CFSTR(ST_PREFIX "overlay.editclosed")
#define ST_SAVED CFSTR(ST_PREFIX "result.saved")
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
static inline NSURL *STBGMFolder(void) {
    return [NSURL fileURLWithPath:@"/var/mobile/Library/Preferences/com.netskao.screenshottools.bgm" isDirectory:YES];
}
static inline NSURL *STBGMFileURL(void) {
    NSArray<NSURL *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:STBGMFolder()
        includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    for (NSURL *url in items) {
        if (![url.lastPathComponent hasPrefix:@"."]) return url;
    }
    return nil;
}

FOUNDATION_EXPORT void STInstallScreenshotOverlayObservers(void);
FOUNDATION_EXPORT void STExcludeFromSnapshotRecursive(UIView *view);
