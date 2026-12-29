#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/file.h>
#import <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>

#define ST_DOMAIN CFSTR("com.netskao.screenshottools")
// 用户素材根目录（和 SnapFrame Lite 一样放在 /var/mobile/Documents 下）
static inline NSString *STAssetRootFolder(void) {
    return @"/var/mobile/Documents/截图工具素材";
}
static inline NSString *STFrameLibraryFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"套壳素材"];
}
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
#define ST_OVERLAY_TEXT_COLOR_KEY CFSTR("STOverlayTextColor")
#define ST_OVERLAY_TEXT_SCALE_KEY CFSTR("STOverlayTextScale")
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
// URL 快捷触发（由 ntoria:// 协议处理 App 发出 Darwin 通知）
#define ST_URL_FRAME_KEY CFSTR("STURLFrameEnabled")
#define ST_URL_FRAME_LINK_KEY CFSTR("STURLFrameLink")
#define ST_URL_EDIT_KEY CFSTR("STURLEditEnabled")
#define ST_URL_EDIT_LINK_KEY CFSTR("STURLEditLink")
#define ST_URL_HISTORY_KEY CFSTR("STURLHistoryEnabled")
#define ST_URL_HISTORY_LINK_KEY CFSTR("STURLHistoryLink")
#define ST_URL_TRANSLATE_KEY CFSTR("STURLTranslateEnabled")
#define ST_URL_TRANSLATE_LINK_KEY CFSTR("STURLTranslateLink")
// URL 按键自定义链接：填了则点按/长按打开该 URL（呼出别的插件/URL 互动），未填默认为空、无动作。
#define ST_URL_BUTTON_TAP_LINK_KEY CFSTR("STURLButtonTapLink")
#define ST_URL_BUTTON_LONG_LINK_KEY CFSTR("STURLButtonLongLink")
#define ST_LONG_COUNT_KEY CFSTR("STLastLongShotCount")
#define ST_SOURCE_COUNT_KEY CFSTR("STSourceScreenshotCount")
#define ST_SOURCE_ASSET_IDS_KEY CFSTR("STSourceAssetIdentifiers")
#define ST_SOURCE_FINGERPRINTS_KEY CFSTR("STSourceFingerprints")
// Stamped into every persisted fingerprint; readers ignore entries without the
// tag so a stale or foreign dump can never trigger the delete-original prompt.
static const char kSTSourceFingerprintTag[] = "STF3";
#define ST_PREFIX "com.netskao.screenshottools."
#define ST_SHOW CFSTR(ST_PREFIX "overlay.show")
#define ST_HIDE CFSTR(ST_PREFIX "overlay.hide")
#define ST_CAPTURE CFSTR(ST_PREFIX "overlay.capture")
#define ST_FRAME CFSTR(ST_PREFIX "action.deviceframe.v2")
#define ST_URL_FRAME CFSTR(ST_PREFIX "urlframe")   // URL 套壳触发（URL 处理 App 发出）
#define ST_URL_EDIT CFSTR(ST_PREFIX "urledit")     // URL 编辑触发（URL 处理 App 发出）
#define ST_URL_HISTORY CFSTR(ST_PREFIX "urlhistory") // URL 历史触发（URL 处理 App 发出）
#define ST_URL_TRANSLATE CFSTR(ST_PREFIX "urltranslate") // URL 翻译触发（URL 处理 App 发出）
// 滚动长截图真联动协议（Darwin 通知，非 URL 跳转）：
// 长截图键发 ping 预检，滚动长截图回 alive 应答，确认在场后发 start 触发。
#define ST_SCROLLSHOT_PING CFSTR("com.netskao.scrollshot.ping")
#define ST_SCROLLSHOT_ALIVE CFSTR("com.netskao.scrollshot.alive")
#define ST_SCROLLSHOT_START CFSTR("com.netskao.scrollshot.start")
#define ST_TEXTINPUT_REQUEST CFSTR(ST_PREFIX "textinput.request")  // SpringBoard 请求前台 App 帮忙弹文字输入
#define ST_TEXTINPUT_PRESENTED CFSTR(ST_PREFIX "textinput.presented") // 前台宿主的输入弹窗已真正显示（不代表键盘已显示）
#define ST_TEXTINPUT_SHOWN   CFSTR(ST_PREFIX "textinput.shown")    // 系统键盘已实际显示
#define ST_TEXTINPUT_RESULT  CFSTR(ST_PREFIX "textinput.result")   // 前台 App 输入完成（文字写入剪贴板）
#define ST_TEXTINPUT_CANCEL  CFSTR(ST_PREFIX "textinput.cancel")   // 前台 App 取消输入
#define ST_TRIGGER_MODE_KEY CFSTR("STTriggerMode")
// 自定义触发（触发模式页）：全部默认关，开启后才占用对应手势/实体键。
// 手势：左/右下角上滑到自定义高度（pt）震动，松手仍在位置点才触发。
#define ST_GESTURE_TRIGGER_ENABLED_KEY CFSTR("STGestureTriggerEnabled")
#define ST_GESTURE_TRIGGER_HEIGHT_KEY CFSTR("STGestureTriggerHeight")
// 锁屏键长按秒数 0.5–3.0。
#define ST_LOCK_LONG_TRIGGER_ENABLED_KEY CFSTR("STLockLongTriggerEnabled")
#define ST_LOCK_LONG_DURATION_KEY CFSTR("STLockLongDuration")
// 音量键长按秒数 0.5–3.0、双击间隔 0.2–1.0；按键选择 0=音量+ 1=音量-。
#define ST_VOLUME_LONG_TRIGGER_ENABLED_KEY CFSTR("STVolumeLongTriggerEnabled")
#define ST_VOLUME_LONG_DURATION_KEY CFSTR("STVolumeLongDuration")
#define ST_VOLUME_DOUBLE_TRIGGER_ENABLED_KEY CFSTR("STVolumeDoubleTriggerEnabled")
#define ST_VOLUME_DOUBLE_INTERVAL_KEY CFSTR("STVolumeDoubleInterval")
#define ST_VOLUME_TRIGGER_BUTTON_KEY CFSTR("STVolumeTriggerButton")
// 按键条选择（动作条/底部条共用）：bit i = 1 表示隐藏第 i 个按键，默认全部显示；
// 顺序偏好存按键 id 的排列数组，设置页拖动排序后写入。
static inline NSUInteger STBarHiddenMask(CFStringRef key, NSInteger count) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSUInteger mask = [value isKindOfClass:NSNumber.class] ? (NSUInteger)[value unsignedIntegerValue] : 0;
    mask &= (NSUInteger)((1u << (NSUInteger)count) - 1u);
    // 全关回退为全部显示，避免按键条无键可用。
    if (mask == (NSUInteger)((1u << (NSUInteger)count) - 1u)) mask = 0;
    return mask;
}
static inline NSArray<NSNumber *> *STBarOrder(CFStringRef key, NSInteger count) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSMutableArray<NSNumber *> *order = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    BOOL seen[32] = {0};
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)value) {
            if (![item isKindOfClass:NSNumber.class]) continue;
            NSInteger action = [(NSNumber *)item integerValue];
            if (action < 0 || action >= count || seen[action]) continue;
            seen[action] = YES;
            [order addObject:@(action)];
        }
    }
    // 无偏好/数据损坏/缺项：缺失的按键按默认顺序补到末尾，保证是完整排列。
    for (NSInteger action = 0; action < count; action++)
        if (!seen[action]) [order addObject:@(action)];
    return order;
}
static inline void STBarSaveOrder(CFStringRef key, NSArray<NSNumber *> *order) {
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)order, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
// 动作条按键：0贴图 1复制 2保存 3分享 4编辑 5套壳 6OCR 7扫码 8历史 9关闭 10URL 11翻译 12AI（键盘侠） 13取字（键盘侠） 14翻译（键盘侠） 15截图（键盘侠）（12-15 键盘侠联动，新键补末尾兼容旧顺序）。
#define ST_ACTION_BAR_HIDDEN_KEY CFSTR("STActionBarHiddenMask")
#define ST_ACTION_BAR_ORDER_KEY CFSTR("STActionBarOrder")
#define ST_ACTION_BAR_COUNT 16
static inline NSUInteger STActionBarHiddenMask(void) {
    return STBarHiddenMask(ST_ACTION_BAR_HIDDEN_KEY, ST_ACTION_BAR_COUNT);
}
static inline NSArray<NSNumber *> *STActionBarOrder(void) {
    return STBarOrder(ST_ACTION_BAR_ORDER_KEY, ST_ACTION_BAR_COUNT);
}
static inline void STActionBarSaveOrder(NSArray<NSNumber *> *order) {
    STBarSaveOrder(ST_ACTION_BAR_ORDER_KEY, order);
}
// 底部常驻条按键：0截图 1套壳 2长截图 3OCR 5关闭 6编辑 7翻译 8AI（键盘侠） 9取字（键盘侠） 10翻译（键盘侠） 11截图（键盘侠）（8-11 键盘侠联动）
// （新键补末尾，旧顺序兼容）。原 4URL 已删除（动作条 URL 保留）：id 4
// 保留占位兼容旧顺序/隐藏位，STBottomBarOrder/HiddenMask 统一过滤，
// 设置页与底部条都不再出现。关闭（5）固定在底部条最后：不可隐藏、
// 不可排序，设置页不列出；其余 10 键可开关+排序。底部按键全部按
// 全屏作用，不受选区影响（与动作卡片的选区作用区分）。
#define ST_BOTTOM_BAR_HIDDEN_KEY CFSTR("STBottomBarHiddenMask")
#define ST_BOTTOM_BAR_ORDER_KEY CFSTR("STBottomBarOrder")
#define ST_BOTTOM_BAR_COUNT 12
#define ST_BOTTOM_BAR_CLOSE_ID 5
#define ST_BOTTOM_BAR_URL_ID 4 // 已删除的底部 URL 键 id（占位兼容旧偏好）
static inline NSUInteger STBottomBarHiddenMask(void) {
    // 已删 URL 键恒隐藏，旧偏好里它显示/隐藏都不再生效。
    return STBarHiddenMask(ST_BOTTOM_BAR_HIDDEN_KEY, ST_BOTTOM_BAR_COUNT)
        | (1u << ST_BOTTOM_BAR_URL_ID);
}
static inline NSArray<NSNumber *> *STBottomBarOrder(void) {
    NSMutableArray<NSNumber *> *order =
        [STBarOrder(ST_BOTTOM_BAR_ORDER_KEY, ST_BOTTOM_BAR_COUNT) mutableCopy];
    [order removeObject:@(ST_BOTTOM_BAR_URL_ID)]; // 旧顺序里的 URL 剔除
    return order;
}
static inline void STBottomBarSaveOrder(NSArray<NSNumber *> *order) {
    STBarSaveOrder(ST_BOTTOM_BAR_ORDER_KEY, order);
}
// 框选外观：动作卡片/底部条背景色、选区框色（边框/圆点/尺寸文字），存 6 位 hex。
#define ST_CARD_BG_COLOR_KEY CFSTR("STActionCardBackgroundColor")
#define ST_SELECTION_COLOR_KEY CFSTR("STSelectionFrameColor")
#define ST_CARD_BG_ALPHA_KEY CFSTR("STActionCardBackgroundAlpha")
#define ST_SELECTION_ALPHA_KEY CFSTR("STSelectionFrameAlpha")
#define ST_SELECTION_GLOW_KEY CFSTR("STSelectionFrameGlow")
#define ST_BUTTON_GLOW_KEY CFSTR("STButtonTextGlow")
#define ST_BUTTON_GLOW_TIER_KEY CFSTR("STButtonGlowTier")
#define ST_BUTTON_ICON_COLOR_KEY CFSTR("STButtonIconCustomColor")
#define ST_BUTTON_ICON_SCALE_KEY CFSTR("STButtonIconScale")
// 颜色存 6 位 RRGGBB 或 8 位 RRGGBBAA；不透明度另存滑杆值 0.1-1.0，
// 两者相乘为最终 alpha（取色器 alpha 与滑杆都生效）。
static inline UIColor *STHexColorValue(CFStringRef key, UIColor *fallback) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if ([stored isKindOfClass:NSString.class] &&
        ([stored length] == 6 || [stored length] == 8)) {
        unsigned int rgba = 0;
        NSScanner *scanner = [NSScanner scannerWithString:stored];
        if ([scanner scanHexInt:&rgba]) {
            if ([stored length] == 8)
                return [UIColor colorWithRed:((rgba >> 24) & 0xFF) / 255.0
                                       green:((rgba >> 16) & 0xFF) / 255.0
                                        blue:((rgba >> 8) & 0xFF) / 255.0
                                       alpha:(rgba & 0xFF) / 255.0];
            return [UIColor colorWithRed:((rgba >> 16) & 0xFF) / 255.0
                                   green:((rgba >> 8) & 0xFF) / 255.0
                                    blue:(rgba & 0xFF) / 255.0 alpha:1.0];
        }
    }
    return fallback;
}
static inline CGFloat STAppearanceAlphaValue(CFStringRef key) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    CGFloat alpha = [stored isKindOfClass:NSNumber.class]
        ? [stored doubleValue] : 1.0;
    return MAX(0.1, MIN(1.0, alpha));
}
static inline UIColor *STColorWithAppearanceAlpha(UIColor *color, CFStringRef key) {
    CGFloat slider = STAppearanceAlphaValue(key);
    if (slider >= 0.999) return color;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat white = 0;
        if ([color getWhite:&white alpha:&a]) { r = g = b = white; }
    }
    return [UIColor colorWithRed:r green:g blue:b alpha:a * slider];
}
static inline UIColor *STActionCardBackgroundColor(void) {
    // 用户在「外观」自选了颜色则用自选色（+不透明度滑杆）；未自选时
    // 用系统原生次级背景语义色，深浅模式自动切换（无毛玻璃模糊）。
    UIColor *custom = STHexColorValue(ST_CARD_BG_COLOR_KEY, nil);
    if (custom)
        return STColorWithAppearanceAlpha(custom, ST_CARD_BG_ALPHA_KEY);
    CGFloat alpha = STAppearanceAlphaValue(ST_CARD_BG_ALPHA_KEY);
    if (alpha >= 0.999) return UIColor.secondarySystemBackgroundColor;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return [[UIColor.secondarySystemBackgroundColor
                    resolvedColorWithTraitCollection:trait]
                    colorWithAlphaComponent:alpha];
    }];
}
static inline UIColor *STSelectionFrameColor(void) {
    // 默认霞红 #F65A5B，设置「外观」可改成薄荷绿等任意颜色。
    return STColorWithAppearanceAlpha(
        STHexColorValue(ST_SELECTION_COLOR_KEY,
            [UIColor colorWithRed:0xF6 / 255.0 green:0x5A / 255.0
                             blue:0x5B / 255.0 alpha:1.0]),
        ST_SELECTION_ALPHA_KEY);
}
// 按键图标炫光九档：0 关闭，1 雪白 2 翠绿 3 冰蓝 4 芋紫 5 焰红 6 纯金
// 7 双色（粉青）8 彩色（虹彩）9 亮彩（虹彩外散+闪点）。只作用于
// 按键图标，文字保持普通颜色。旧开关偏好迁移：开→8 彩色。
static inline NSInteger STButtonGlowTier(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_GLOW_TIER_KEY, ST_DOMAIN));
    if ([stored isKindOfClass:NSNumber.class])
        return MAX(0, MIN(9, [stored integerValue]));
    id legacy = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_GLOW_KEY, ST_DOMAIN));
    return ([legacy isKindOfClass:NSNumber.class] && [legacy boolValue]) ? 8 : 0;
}
static inline BOOL STButtonTextGlowEnabled(void) {
    return STButtonGlowTier() > 0;
}
// 动作/底部图标自定义颜色：未设置返回 nil = 跟随炫光档位；
// 设置后图标主体染该色（双调次层半透明保留），流光带照常扫过。
static inline UIColor *STButtonIconCustomColor(void) {
    return STHexColorValue(ST_BUTTON_ICON_COLOR_KEY, nil);
}
// 动作条/底部条图标大小缩放（外观滑杆 0.6–1.4，默认 1.0，基准 26pt）。
static inline CGFloat STButtonIconScale(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ICON_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [stored isKindOfClass:NSNumber.class] ? [stored doubleValue] : 1.0;
    return MAX(0.6, MIN(1.4, scale));
}
// 九档炫光实色（相位流动）：辉光阴影/选择器描边用实色，图标本体用
// 渐变蒙版渲染。图案色作 template tint 在真机只渲染成近白色，禁用。
static inline UIColor *STButtonGlowTierColor(NSInteger tier, CGFloat phase) {
    static const CGFloat anchors[10][9] = {
        {0,0,0,0,0,0,0,0,0},
        {0.60,0.60,0.60,0.60,0.60,0.60,0.60,0.60,0.60},
        {0.42,0.45,0.39,0.47,0.42,0.45,0.39,0.47,0.42},
        {0.54,0.57,0.52,0.59,0.54,0.57,0.52,0.59,0.54},
        {0.78,0.82,0.74,0.85,0.78,0.82,0.74,0.85,0.78},
        {0.03,0.06,0.01,0.08,0.03,0.06,0.01,0.08,0.03},
        {0.12,0.15,0.09,0.17,0.12,0.15,0.09,0.17,0.12},
        {0.92,0.50,0.92,0.50,0.92,0.50,0.92,0.50,0.92},
        {0.96,0.90,0.78,0.70,0.60,0.50,0.36,0.15,0.07},
        {0.96,0.90,0.78,0.70,0.60,0.50,0.36,0.15,0.07},
    };
    tier = MAX(0, MIN(9, tier));
    if (tier == 0) return UIColor.systemGrayColor;
    CGFloat t = fmod(fmod(phase, 1.0) + 1.0, 1.0);
    CGFloat pos = t * 9.0;
    NSInteger i0 = (NSInteger)floor(pos) % 9;
    NSInteger i1 = (i0 + 1) % 9;
    CGFloat frac = pos - floor(pos);
    CGFloat dh = anchors[tier][i1] - anchors[tier][i0];
    if (dh > 0.5) dh -= 1.0;
    if (dh < -0.5) dh += 1.0;
    CGFloat hue = fmod(anchors[tier][i0] + dh * frac + 1.0, 1.0);
    // 流光环绕：亮度/饱和度随相位正弦起伏，渐变各停靠点相位不同，
    // 形成绕 logo 笔画持续流动的明暗波（不是闪一下）。雪白档：
    // 图标本体纯净白微冷（以 0.97/0.98/1.0 为中心随波起伏，
    // 蓝调更淡），银白流光带扫过（高光带在
    // STButtonGlowIconImage 内按银白绘制），不可反过来。
    // 冰蓝档：本体冰蓝冷调（以 0.45/0.76/0.98 为中心随波
    // 起伏），流光为更亮的冰蓝白。
    CGFloat wave = 0.5 + 0.5 * sin((t * 2.0 - 0.25) * 2.0 * M_PI);
    if (tier == 1) {
        return [UIColor colorWithRed:0.975 + 0.025 * wave
                               green:0.98 + 0.02 * wave
                                blue:0.99 + 0.01 * wave alpha:1.0];
    }
    if (tier == 2) {
        return [UIColor colorWithRed:0.05 + 0.20 * wave
                               green:0.72 + 0.24 * wave
                                blue:0.42 + 0.22 * wave alpha:1.0];
    }
    if (tier == 5) {
        return [UIColor colorWithRed:0.92 + 0.08 * wave
                               green:0.18 + 0.30 * wave
                                blue:0.04 + 0.10 * wave alpha:1.0];
    }
    if (tier == 3) {
        return [UIColor colorWithRed:0.32 + 0.26 * wave
                               green:0.66 + 0.20 * wave
                                blue:0.96 + 0.04 * wave alpha:1.0];
    }
    // 芋紫档：本体芋头紫淡紫粉（以 0.78/0.65/0.85 为中心随波
    // 起伏），流光浅芋紫白。
    if (tier == 4) {
        return [UIColor colorWithRed:0.71 + 0.14 * wave
                               green:0.58 + 0.14 * wave
                                blue:0.79 + 0.12 * wave alpha:1.0];
    }
    // 纯金档：本体纯正金黄（以 1.0/0.84/0.0 为中心随波起伏，
    // 蓝通道近零），流光亮金白。
    if (tier == 6) {
        return [UIColor colorWithRed:0.94 + 0.06 * wave
                               green:0.76 + 0.16 * wave
                                blue:0.00 + 0.10 * wave alpha:1.0];
    }
    CGFloat sat = tier == 9 ? 1.0 : 0.88 + 0.12 * wave;
    CGFloat bri = 0.82 + 0.18 * wave;
    return [UIColor colorWithHue:hue saturation:sat
                      brightness:bri alpha:1.0];
}
// 炫彩只给 logo 笔画像素着色：先以 AlwaysOriginal 画原图（保留其
// alpha 笔画），再用 SourceIn 渐变上色——SourceIn 只在已有像素
// （笔画）处落色，透明底保持透明。旧法渐变打底 + DestinationIn
// 画 template 图，真机 template 绘制不按 alpha 裁剪，成彩虹方块。
static inline UIImage *STButtonGlowIconImage(UIImage *original,
                                             NSInteger tier,
                                             CGFloat phase, CGSize size) {
    if (!original || size.width < 1 || size.height < 1) return original;
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 3.0;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    UIImage *plain = [original
        imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    UIImage *img = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        // 等比居中（SF 样本等非方形图标不变形）
        CGFloat iw = MAX(plain.size.width, 1), ih = MAX(plain.size.height, 1);
        CGFloat fit = MIN(size.width / iw, size.height / ih);
        CGRect rect = CGRectMake((size.width - iw * fit) / 2,
                                 (size.height - ih * fit) / 2,
                                 iw * fit, ih * fit);
        // 素材次层 alpha 已在 STMingCuteIcons.h 提到约 0.85，
        // 不再多画饱和（叠三遍次层到 0.997，双调层次全失）。
        [plain drawInRect:rect];
        // SourceIn：渐变只落在 logo 笔画像素上，其余透明
        NSMutableArray *colors = [NSMutableArray array];
        for (int i = 0; i <= 12; i++)
            [colors addObject:(id)STButtonGlowTierColor(tier,
                phase + i / 12.0).CGColor];
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space,
            (__bridge CFArrayRef)colors, NULL);
        CGContextSetBlendMode(cg, kCGBlendModeSourceIn);
        CGContextDrawLinearGradient(cg, gradient, CGPointZero,
            CGPointMake(size.width, size.height), 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
        // 高光带 SourceAtop：只提亮笔画，不溢到透明底。两条斜带随
        // 相位绕行（位置 -0.4..1.4 循环），与渐变明暗波同向持续流动。
        CGFloat t = fmod(fmod(phase, 1.0) + 1.0, 1.0);
        CGContextSetBlendMode(cg, kCGBlendModeSourceAtop);
        for (int band = 0; band < 2; band++) {
            CGFloat bt = fmod(t + band * 0.5, 1.0);
            CGFloat bandX = size.width * (-0.4 + 1.8 * bt);
            CGFloat bandW = band == 0 ? size.width * (tier == 1 ? 0.58 : 0.34)
                                      : size.width * (tier == 1 ? 0.28 : 0.14);
            CGFloat alpha = tier == 1 ? (band == 0 ? 0.92 : 0.68)
                                      : (band == 0 ? 0.55 : 0.35);
            // 雪白档：本体纯净白微冷、银白流光带扫过（比本体深
            // 深一档，否则白上白看不见）；冰蓝档：本体冰蓝、
            // 流光更亮冰蓝白；其余档同白高光带。
            UIColor *bandColor = tier == 1
                ? [UIColor colorWithRed:0.68 green:0.74 blue:0.86
                                  alpha:1.0]
                : (tier == 3
                    ? [UIColor colorWithRed:0.86 green:0.96 blue:1.0
                                      alpha:1.0]
                    : (tier == 4
                        ? [UIColor colorWithRed:0.93 green:0.88
                                           blue:0.98 alpha:1.0]
                        : (tier == 6
                            ? [UIColor colorWithRed:1.0 green:0.95
                                               blue:0.75 alpha:1.0]
                            : UIColor.whiteColor)));
            CGColorSpaceRef bSpace = CGColorSpaceCreateDeviceRGB();
            NSArray *bColors = @[
                (id)[bandColor colorWithAlphaComponent:0].CGColor,
                (id)[bandColor colorWithAlphaComponent:alpha].CGColor,
                (id)[bandColor colorWithAlphaComponent:0].CGColor];
            CGGradientRef bGrad = CGGradientCreateWithColors(bSpace,
                (__bridge CFArrayRef)bColors, NULL);
            CGContextSaveGState(cg);
            CGContextTranslateCTM(cg, bandX, size.height / 2.0);
            CGContextRotateCTM(cg, -0.6);
            CGContextDrawLinearGradient(cg, bGrad,
                CGPointMake(-bandW / 2.0, 0),
                CGPointMake(bandW / 2.0, 0), 0);
            CGContextRestoreGState(cg);
            CGGradientRelease(bGrad);
            CGColorSpaceRelease(bSpace);
        }
        CGContextSetBlendMode(cg, kCGBlendModeNormal);
    }];
    return img ? [img imageWithRenderingMode:
        UIImageRenderingModeAlwaysOriginal] : original;
}
// 自定义颜色图标：主体染指定色（SourceIn，次层半透明保留），
// 白色流光带随相位扫过，与炫光档位同流动感。
static inline UIImage *STButtonCustomIconImage(UIImage *original,
                                               UIColor *color,
                                               CGFloat phase, CGSize size) {
    if (!original || !color || size.width < 1 || size.height < 1)
        return original;
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 3.0;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    UIImage *plain = [original
        imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    UIImage *img = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGFloat iw = MAX(plain.size.width, 1), ih = MAX(plain.size.height, 1);
        CGFloat fit = MIN(size.width / iw, size.height / ih);
        CGRect rect = CGRectMake((size.width - iw * fit) / 2,
                                 (size.height - ih * fit) / 2,
                                 iw * fit, ih * fit);
        [plain drawInRect:rect];
        CGContextSetBlendMode(cg, kCGBlendModeSourceIn);
        [color setFill];
        CGContextFillRect(cg, CGRectMake(0, 0, size.width, size.height));
        CGFloat t = fmod(fmod(phase, 1.0) + 1.0, 1.0);
        CGContextSetBlendMode(cg, kCGBlendModeSourceAtop);
        for (int band = 0; band < 2; band++) {
            CGFloat bt = fmod(t + band * 0.5, 1.0);
            CGFloat bandX = size.width * (-0.4 + 1.8 * bt);
            CGFloat bandW = band == 0 ? size.width * 0.34
                                      : size.width * 0.14;
            CGFloat alpha = band == 0 ? 0.45 : 0.28;
            CGColorSpaceRef bSpace = CGColorSpaceCreateDeviceRGB();
            NSArray *bColors = @[
                (id)[UIColor.whiteColor colorWithAlphaComponent:0].CGColor,
                (id)[UIColor.whiteColor colorWithAlphaComponent:alpha].CGColor,
                (id)[UIColor.whiteColor colorWithAlphaComponent:0].CGColor];
            CGGradientRef bGrad = CGGradientCreateWithColors(bSpace,
                (__bridge CFArrayRef)bColors, NULL);
            CGContextSaveGState(cg);
            CGContextTranslateCTM(cg, bandX, size.height / 2.0);
            CGContextRotateCTM(cg, -0.6);
            CGContextDrawLinearGradient(cg, bGrad,
                CGPointMake(-bandW / 2.0, 0),
                CGPointMake(bandW / 2.0, 0), 0);
            CGContextRestoreGState(cg);
            CGGradientRelease(bGrad);
            CGColorSpaceRelease(bSpace);
        }
        CGContextSetBlendMode(cg, kCGBlendModeNormal);
    }];
    return img ? [img imageWithRenderingMode:
        UIImageRenderingModeAlwaysOriginal] : original;
}
// 套壳结果去向：0 相册（默认）1 粘贴板 2 每次询问。不再悬浮贴图。
#define ST_FRAME_RESULT_KEY CFSTR("STFrameResultDestination")
typedef NS_ENUM(NSInteger, STFrameResultDestination) {
    STFrameResultAlbum = 0,
    STFrameResultPasteboard = 1,
    STFrameResultAsk = 2
};
static inline NSInteger STFrameResultDestinationValue(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_FRAME_RESULT_KEY, ST_DOMAIN));
    NSInteger v = [stored isKindOfClass:NSNumber.class] ? [stored integerValue] : 0;
    return MAX(0, MIN(2, v));
}
static inline NSString *STFrameResultDestinationTitle(NSInteger v) {
    return v == 1 ? @"粘贴板" : (v == 2 ? @"每次询问" : @"相册");
}
static inline NSArray<NSString *> *STButtonGlowTierNames(void) {
    return @[@"关闭", @"雪白", @"翠绿", @"冰蓝", @"芋紫", @"焰红", @"纯金",
             @"双色", @"彩色", @"亮彩"];
}
// 选区框发光开关，默认开（辉光跟随框色）。
static inline BOOL STSelectionFrameGlowEnabled(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_SELECTION_GLOW_KEY, ST_DOMAIN));
    return [stored isKindOfClass:NSNumber.class] ? [stored boolValue] : YES;
}
static inline CGFloat STColorLuminance(UIColor *color) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat white = 0;
        if ([color getWhite:&white alpha:&a]) return white;
        return 1.0;
    }
    return 0.299 * r + 0.587 * g + 0.114 * b;
}
// 背景明暗自动黑白前景（图标/文字）。
static inline UIColor *STContrastingForegroundColor(UIColor *background) {
    return STColorLuminance(background) > 0.6
        ? [UIColor colorWithWhite:0.08 alpha:1.0] : UIColor.whiteColor;
}
// OCR / 翻译服务（密钥只存本机 CFPreferences 同域；在线服务会把图片/文本发到对应服务器）。
#define ST_OCR_SERVICE_KEY CFSTR("STOCRService")
#define ST_OCR_BAIDU_API_KEY CFSTR("STOCRBaiduAPIKey")
#define ST_OCR_BAIDU_SECRET_KEY CFSTR("STOCRBaiduSecretKey")
#define ST_OCR_TENCENT_SECRET_ID_KEY CFSTR("STOCRTencentSecretId")
#define ST_OCR_TENCENT_SECRET_KEY_KEY CFSTR("STOCRTencentSecretKey")
#define ST_OCR_FILTER_SPACES_KEY CFSTR("STOCRFilterSpaces")
#define ST_TRANSLATE_SERVICE_KEY CFSTR("STTranslateService")
#define ST_TRANSLATE_TARGET_KEY CFSTR("STTranslateTarget")
#define ST_TRANSLATE_YOUDAO_APP_KEY CFSTR("STTranslateYoudaoAppKey")
#define ST_TRANSLATE_YOUDAO_APP_SECRET_KEY CFSTR("STTranslateYoudaoAppSecret")
#define ST_TRANSLATE_BAIDU_APP_ID_KEY CFSTR("STTranslateBaiduAppId")
#define ST_TRANSLATE_BAIDU_SECRET_KEY CFSTR("STTranslateBaiduSecret")
typedef NS_ENUM(NSInteger, STOCRService) {
    STOCRServiceVision = 0,   // 系统 Vision 本地（默认）
    STOCRServiceBaidu = 1,    // 百度 OCR
    STOCRServiceTencent = 2   // 腾讯 OCR
};
typedef NS_ENUM(NSInteger, STTranslateService) {
    STTranslateServiceOff = 0,    // 关闭（默认）
    STTranslateServiceGoogle = 1, // Google（免API，免密钥）
    STTranslateServiceYoudao = 2, // 有道翻译
    STTranslateServiceBaidu = 3,  // 百度翻译
    STTranslateServiceSystem = 4, // 系统翻译（Translation 框架，不可用回退谷歌）
    STTranslateServiceDeepL = 5   // DeepL（免API，网页免费接口，失败回退 Google）
};
typedef NS_ENUM(NSInteger, STTranslateTarget) {
    STTranslateTargetZhHans = 0,  // 简体中文
    STTranslateTargetEnglish = 1, // 英文
    STTranslateTargetJapanese = 2,// 日文
    STTranslateTargetKorean = 3,  // 韩文
    STTranslateTargetZhHant = 4,  // 繁体中文
    // 以下为系统翻译（iOS 15-17）支持的其余语言，追加不改旧序号
    STTranslateTargetVietnamese = 5,
    STTranslateTargetFrench = 6,
    STTranslateTargetGerman = 7,
    STTranslateTargetSpanish = 8,
    STTranslateTargetRussian = 9,
    STTranslateTargetThai = 10,
    STTranslateTargetArabic = 11,
    STTranslateTargetPortuguese = 12,
    STTranslateTargetItalian = 13,
    STTranslateTargetIndonesian = 14,
    STTranslateTargetDutch = 15,
    STTranslateTargetPolish = 16,
    STTranslateTargetTurkish = 17,
    STTranslateTargetUkrainian = 18
};
static inline NSInteger STPrefInteger(CFStringRef key, NSInteger fallback, NSInteger maxValue) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSInteger result = [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value integerValue] : fallback;
    return MAX(0, MIN(maxValue, result));
}
static inline NSString *STPrefString(CFStringRef key) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if (![value isKindOfClass:NSString.class]) return @"";
    return [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
static inline STOCRService STOCRServiceValue(void) {
    return (STOCRService)STPrefInteger(ST_OCR_SERVICE_KEY, STOCRServiceVision, STOCRServiceTencent);
}
static inline STTranslateService STTranslateServiceValue(void) {
    return (STTranslateService)STPrefInteger(ST_TRANSLATE_SERVICE_KEY, STTranslateServiceOff, STTranslateServiceDeepL);
}
static inline STTranslateTarget STTranslateTargetValue(void) {
    return (STTranslateTarget)STPrefInteger(ST_TRANSLATE_TARGET_KEY, STTranslateTargetZhHans, STTranslateTargetUkrainian);
}
static inline NSArray<NSString *> *STOCRServiceTitles(void) {
    return @[@"系统 Vision", @"百度 OCR", @"腾讯 OCR"];
}
static inline NSArray<NSString *> *STTranslateServiceTitles(void) {
    return @[@"关闭", @"Google（免API）", @"有道翻译", @"百度翻译", @"系统翻译", @"DeepL（免API）"];
}
static inline NSArray<NSString *> *STTranslateTargetTitles(void) {
    return @[@"简体中文", @"English", @"日本語", @"한국어", @"繁體中文",
             @"Tiếng Việt", @"Français", @"Deutsch", @"Español", @"Русский",
             @"ไทย", @"العربية", @"Português", @"Italiano", @"Bahasa Indonesia",
             @"Nederlands", @"Polski", @"Türkçe", @"Українська"];
}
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
#define ST_ASK_DELETE CFSTR(ST_PREFIX "ask.deleteoriginals")
#define ST_AUTO_DELETE CFSTR(ST_PREFIX "auto.deleteoriginals")
// 套壳保存成功 → 由 SpringBoard 弹「是否删除这张原截图？」询问（截图服务内的
// UIWindow 在本进程无法显示，改为完全由 SpringBoard 负责弹窗与删除）。
#define ST_ASK_DELETE_FRAME CFSTR(ST_PREFIX "ask.deleteframe")
#define ST_PREPARE_AUTO_DELETE CFSTR(ST_PREFIX "prepare.deleteoriginals")
#define ST_REC_STATUS CFSTR(ST_PREFIX "rec.status")
#define ST_REC_STATUS_CLEAR CFSTR(ST_PREFIX "rec.status.clear")
#define ST_REC_BGM_CHOICE_KEY CFSTR("STRecBGMChoiceMade")

static inline CGFloat STOverlayButtonScale(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 1.0;
    return MAX(0.75, MIN(1.40, scale));
}
// ScreenshotServicesService 的沙盒读不到 CFPreferences 时，回退到 SpringBoard
// 通过 ST_CHANGED 时同步到共享支持目录的开关镜像（该目录截图服务可读）。
FOUNDATION_EXPORT NSString *STSharedSupportFolder(void);
static inline NSDictionary *STSharedFlagsMirror(void) {
    static NSDictionary *cached = nil;
    static NSDate *cachedDate = nil;
    NSString *path = [STSharedSupportFolder() stringByAppendingPathComponent:@"shared_flags.plist"];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSDate *modified = attrs.fileModificationDate;
    if (cached && ((modified == nil && cachedDate == nil) || (modified && [modified isEqualToDate:cachedDate]))) return cached;
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
    cached = [dict isKindOfClass:NSDictionary.class] ? dict : nil;
    cachedDate = modified;
    return cached;
}
static inline BOOL STPreferenceBool(CFStringRef key, BOOL *found) {
    // 共享镜像（SpringBoard 收到变更后刷新）优先：截图服务的 CFPreferences 缓存可能过期。
    id mirrored = [STSharedFlagsMirror() objectForKey:(__bridge NSString *)key];
    if ([mirrored isKindOfClass:NSNumber.class]) { if (found) *found = YES; return [mirrored boolValue]; }
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if ([value isKindOfClass:NSNumber.class]) { if (found) *found = YES; return [value boolValue]; }
    if (found) *found = NO;
    return NO;
}
static inline UIColor *STOverlayButtonTextColor(void) {
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_TEXT_COLOR_KEY, ST_DOMAIN));
    if ([stored isKindOfClass:NSString.class] && [stored length] == 6) {
        unsigned int rgb = 0;
        NSScanner *scanner = [NSScanner scannerWithString:stored];
        if ([scanner scanHexInt:&rgb]) {
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0 alpha:1.0];
        }
    }
    return UIColor.labelColor;
}
static inline CGFloat STOverlayButtonTextScale(void) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_TEXT_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 1.0;
    return MAX(0.75, MIN(1.40, scale));
}
static inline id STPreferenceNumber(CFStringRef key) {
    id mirrored = [STSharedFlagsMirror() objectForKey:(__bridge NSString *)key];
    if ([mirrored isKindOfClass:NSNumber.class]) return mirrored;
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}
static inline NSArray<NSString *> *STWatermarkFallbackDirs(void);
static inline id STWatermarkConfigValue(NSString *name) {
    // 兼容无根环境：依次在共享支持目录 / Preferences frames / /var/tmp / 素材根目录查找 wm.cfg。
    for (NSString *dir in STWatermarkFallbackDirs()) {
        if (!dir.length) continue;
        NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"wm.cfg"]];
        if (![cfg isKindOfClass:NSDictionary.class]) continue;
        id value = cfg[name];
        if ([value isKindOfClass:NSNumber.class]) return value;
    }
    return nil;
}
static inline NSString *STURLPreferenceLink(CFStringRef key, NSString *fallback) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if ([v isKindOfClass:NSString.class]) {
        NSString *text = [(NSString *)v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length) return text;
    }
    return fallback;
}
static inline NSString *STURLFrameLink(void) { return STURLPreferenceLink(ST_URL_FRAME_LINK_KEY, @"ntonia://tk"); }
static inline NSString *STURLEditLink(void) { return STURLPreferenceLink(ST_URL_EDIT_LINK_KEY, @"ntonia://bj"); }
static inline NSString *STURLHistoryLink(void) { return STURLPreferenceLink(ST_URL_HISTORY_LINK_KEY, @"ntonia://ls"); }
static inline NSString *STURLTranslateLink(void) { return STURLPreferenceLink(ST_URL_TRANSLATE_LINK_KEY, @"ntonia://fy"); }
static inline NSString *STURLButtonTapLink(void) { return STPrefString(ST_URL_BUTTON_TAP_LINK_KEY); }
static inline NSString *STURLButtonLongLink(void) { return STPrefString(ST_URL_BUTTON_LONG_LINK_KEY); }
static inline BOOL STFlag(CFStringRef key, BOOL defaultValue) {
    BOOL found = NO;
    BOOL value = STPreferenceBool(key, &found);
    return found ? value : defaultValue;
}
static inline BOOL STRawEnabled(CFStringRef key) {
    return STFlag(key, YES);
}
// OCR 自动过滤空格（默认关）：开时结果去掉全部空格（含英文词间空格、
// 全角空格、制表符），保留换行。过滤在 STOCRRecognize 出口统一做，
// 面板显示/复制/翻译/识别测试拿到的都是过滤后文本。
static inline BOOL STOCRFilterSpacesEnabled(void) {
    return STFlag(ST_OCR_FILTER_SPACES_KEY, NO);
}
// 让当前进程 applicationState 临时报告 Active（SpringBoard 编辑器弹键盘需要），
// 实现在 Tweak.xm 的 UIApplication hook；默认 NO，不改变正常状态。
FOUNDATION_EXPORT void STSetForcedActiveState(BOOL forced);
static inline BOOL STMasterEnabled(void) {
    return STRawEnabled(ST_MASTER_KEY);
}
static inline CGFloat STFloatValue(CFStringRef key, CGFloat defaultValue) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : defaultValue;
}
// 自定义触发参数（读出统一钳制，设置滑杆与 SpringBoard 触发共用）。
static inline BOOL STGestureTriggerEnabled(void) {
    return STFlag(ST_GESTURE_TRIGGER_ENABLED_KEY, NO);
}
static inline CGFloat STGestureTriggerHeight(void) {
    return MAX(60.0, MIN(360.0,
        STFloatValue(ST_GESTURE_TRIGGER_HEIGHT_KEY, 160.0)));
}
static inline BOOL STLockLongTriggerEnabled(void) {
    return STFlag(ST_LOCK_LONG_TRIGGER_ENABLED_KEY, NO);
}
static inline CGFloat STLockLongDuration(void) {
    return MAX(0.5, MIN(3.0,
        STFloatValue(ST_LOCK_LONG_DURATION_KEY, 0.8)));
}
static inline BOOL STVolumeLongTriggerEnabled(void) {
    return STFlag(ST_VOLUME_LONG_TRIGGER_ENABLED_KEY, NO);
}
static inline CGFloat STVolumeLongDuration(void) {
    return MAX(0.5, MIN(3.0,
        STFloatValue(ST_VOLUME_LONG_DURATION_KEY, 1.0)));
}
static inline BOOL STVolumeDoubleTriggerEnabled(void) {
    return STFlag(ST_VOLUME_DOUBLE_TRIGGER_ENABLED_KEY, NO);
}
static inline CGFloat STVolumeDoubleInterval(void) {
    return MAX(0.2, MIN(1.0,
        STFloatValue(ST_VOLUME_DOUBLE_INTERVAL_KEY, 0.35)));
}
// 0=音量+（默认） 1=音量-，长按与双击共用同一颗键。
static inline NSInteger STVolumeTriggerButton(void) {
    NSInteger button = (NSInteger)STFloatValue(ST_VOLUME_TRIGGER_BUTTON_KEY, 0);
    return button == 1 ? 1 : 0;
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
    // 未自选颜色：系统原生次级背景语义色（深浅自动），alpha 滑杆照旧。
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return [[UIColor.secondarySystemBackgroundColor
                    resolvedColorWithTraitCollection:trait]
                    colorWithAlphaComponent:alpha];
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

// 自定义按键图标：按图标 key（pin/copy/save/...）存 PNG，动作条/底部条/
// 贴图长按菜单共用同一 key 即自动同步。存偏好 frames 目录（设置进程
// mobile 写入、SpringBoard mobile 读取，rootless/roothide 均为真实
// /var/mobile 路径；目录 755、文件 644 保证跨进程可读）。
static inline NSString *STCustomIconFolder(void) {
    return @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/custom-icons";
}
static inline NSString *STCustomIconPath(NSString *key) {
    if (!key.length) return nil;
    NSCharacterSet *bad = [[NSCharacterSet alphanumericCharacterSet] invertedSet];
    if ([key rangeOfCharacterFromSet:bad].location != NSNotFound) return nil;
    return [STCustomIconFolder() stringByAppendingPathComponent:
            [key stringByAppendingPathExtension:@"png"]];
}
static inline UIImage *STCustomButtonIcon(NSString *key) {
    NSString *path = STCustomIconPath(key);
    if (!path) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
    return image.CGImage ? image : nil;
}
static inline BOOL STHasCustomButtonIcon(NSString *key) {
    NSString *path = STCustomIconPath(key);
    return path && [[NSFileManager defaultManager] fileExistsAtPath:path];
}
static inline BOOL STSaveCustomButtonIcon(NSString *key, UIImage *image) {
    NSString *path = STCustomIconPath(key);
    if (!path || !image.CGImage) return NO;
    // 中心裁正方形缩到 144px（26pt 图标 @3x 绰绰有余），保透明。
    CGFloat side = 144.0;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1; format.opaque = NO;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(side, side) format:format];
    UIImage *square = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGFloat w = image.size.width, h = image.size.height;
        CGFloat scale = MAX(side / MAX(w, 1), side / MAX(h, 1));
        CGSize draw = CGSizeMake(w * scale, h * scale);
        [image drawInRect:CGRectMake((side - draw.width) / 2.0,
                                     (side - draw.height) / 2.0,
                                     draw.width, draw.height)];
        (void)ctx;
    }];
    NSData *png = UIImagePNGRepresentation(square);
    if (!png.length) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:STCustomIconFolder() withIntermediateDirectories:YES
                   attributes:@{NSFilePosixPermissions: @0755} error:nil];
    chmod(STCustomIconFolder().fileSystemRepresentation, 0755);
    if (![png writeToFile:path atomically:YES]) return NO;
    chmod(path.fileSystemRepresentation, 0644);
    return YES;
}
static inline void STRemoveCustomButtonIcon(NSString *key) {
    NSString *path = STCustomIconPath(key);
    if (path) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}
static inline void STRemoveAllCustomButtonIcons(void) {
    [[NSFileManager defaultManager] removeItemAtPath:STCustomIconFolder() error:nil];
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
    if (raw.length != 4096) return nil;
    NSMutableData *data = [NSMutableData dataWithBytes:kSTSourceFingerprintTag length:4];
    [data appendData:raw];
    return data;
}
static inline BOOL STUntagFingerprint(NSData *data, NSData **rawOut) {
    // Accept both the current 64x64 set (4096 bytes) and the older 32x32 set
    // (1024 bytes) so an install upgraded mid-session still matches exact photos.
    if (data.length >= 4) {
        static const char tag3[5] = "STF3";
        static const char tag2[5] = "STF2";
        if (memcmp(data.bytes, tag3, 4) == 0 && data.length == 4 + 4096) {
            if (rawOut) *rawOut = [data subdataWithRange:NSMakeRange(4, 4096)];
            return YES;
        }
        if (memcmp(data.bytes, tag2, 4) == 0 && data.length == 4 + 1024) {
            if (rawOut) *rawOut = [data subdataWithRange:NSMakeRange(4, 1024)];
            return YES;
        }
    }
    return NO;
}
static inline NSString *STSourceFingerprintPath(void) {
    return @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/source_fingerprints.plist";
}
// Shared world-readable exchange locations. /var/tmp and /tmp are writable by
// both SpringBoard and ScreenshotServicesService, unlike the Preferences folder
// which the service sandbox may deny; cfprefsd remains the first choice.
static inline NSArray<NSString *> *STSourceExchangePaths(void) {
    return @[@"/var/tmp/com.netskao.screenshottools.source.plist",
             @"/private/var/tmp/com.netskao.screenshottools.source.plist",
             @"/tmp/com.netskao.screenshottools.source.plist",
             @"/private/tmp/com.netskao.screenshottools.source.plist"];
}
static inline NSArray<NSString *> *STSourceAssetIDExchangePaths(void) {
    return @[@"/var/tmp/com.netskao.screenshottools.source_asset_ids.plist",
             @"/private/var/tmp/com.netskao.screenshottools.source_asset_ids.plist",
             @"/tmp/com.netskao.screenshottools.source_asset_ids.plist",
             @"/private/tmp/com.netskao.screenshottools.source_asset_ids.plist"];
}
static inline NSData *STFingerprintPixels(UIImage *image, size_t side) {
    CGImageRef source=image.CGImage; if(!source || side==0 || side>128) return nil;
    size_t count=side*side; NSMutableData *buffer=[NSMutableData dataWithLength:count];
    if(!buffer) return nil;
    uint8_t *pixels=(uint8_t *)buffer.mutableBytes; memset(pixels,0,count);
    CGColorSpaceRef cs=CGColorSpaceCreateDeviceGray();
    CGContextRef ctx=CGBitmapContextCreate(pixels,side,side,8,side,cs,kCGImageAlphaNone);
    CGColorSpaceRelease(cs);
    if(!ctx) return nil;
    CGContextSetInterpolationQuality(ctx,kCGInterpolationHigh);
    // Aspect-fit into the square so Photos' harmless recoding/padding does not
    // scramble every byte of the fingerprint.
    CGFloat sw=CGImageGetWidth(source), sh=CGImageGetHeight(source);
    CGFloat scale=MIN((CGFloat)side/MAX(sw,1),(CGFloat)side/MAX(sh,1));
    CGFloat dw=sw*scale, dh=sh*scale, ox=(side-dw)/2.0, oy=(side-dh)/2.0;
    CGContextTranslateCTM(ctx,0,(CGFloat)side); CGContextScaleCTM(ctx,1,-1);
    CGContextDrawImage(ctx,CGRectMake(ox,oy,dw,dh),source); CGContextRelease(ctx);
    return buffer;
}
static inline NSData *STSourceFingerprint(UIImage *image) {
    // 64x64 keeps enough detail to tell two neighbouring screenshots apart while
    // staying tolerant of Photos rendition differences.
    return STFingerprintPixels(image, 64);
}
static inline NSArray *STReadSourcePlistArray(NSString *path) {
    NSData *data=[NSData dataWithContentsOfFile:path]; if(!data.length) return nil;
    id plist=nil;
    @try { plist=[NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil]; }
    @catch (__unused NSException *e) { plist=nil; }
    if([plist isKindOfClass:NSArray.class]) return plist;
    return [NSArray arrayWithContentsOfFile:path];
}
static inline NSArray<NSData *> *STReadSourceFingerprints(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value=CFBridgingRelease(CFPreferencesCopyAppValue(ST_SOURCE_FINGERPRINTS_KEY, ST_DOMAIN));
    NSArray *encoded=[value isKindOfClass:NSArray.class] ? value : nil;
    if(!encoded.count) {
        for(NSString *candidate in STSourceExchangePaths()){ encoded=STReadSourcePlistArray(candidate); if(encoded.count) break; }
    }
    if(!encoded.count) encoded=STReadSourcePlistArray(STSourceFingerprintPath());
    NSMutableArray *result=[NSMutableArray array];
    for(id item in encoded) if([item isKindOfClass:NSString.class]) {
        NSData *d=[[NSData alloc] initWithBase64EncodedString:item options:0];
        NSData *raw=nil;
        if(d && STUntagFingerprint(d, &raw)) [result addObject:raw];
    }
    return [result copy];
}
static inline double STFingerprintDistance(const uint8_t *x, const uint8_t *y, size_t count) {
    unsigned long long total = 0;
    for (size_t i = 0; i < count; i++) total += (unsigned long long)abs((int)x[i] - (int)y[i]);
    return count ? (double)total / (double)count : 999.0;
}
// Coarse 16x16 comparison: averages 4x4 blocks of a square fingerprint so
// Photos' rendition/resampling differences do not flip a match into a miss.
static inline BOOL STFingerprintsCoarseMatch(const uint8_t *x, size_t sideX, const uint8_t *y, size_t sideY) {
    if (!sideX || !sideY) return NO;
    const size_t grid = 16;
    unsigned long long total = 0;
    for (size_t gy = 0; gy < grid; gy++) {
        for (size_t gx = 0; gx < grid; gx++) {
            unsigned long long ax = 0, ay = 0, nx = 0, ny = 0;
            size_t x0 = gx * sideX / grid, x1 = MAX(x0 + 1, (gx + 1) * sideX / grid);
            size_t y0 = gy * sideX / grid, y1 = MAX(y0 + 1, (gy + 1) * sideX / grid);
            for (size_t yy = y0; yy < y1 && yy < sideX; yy++) for (size_t xx = x0; xx < x1 && xx < sideX; xx++) { ax += x[yy * sideX + xx]; nx++; }
            size_t u0 = gx * sideY / grid, u1 = MAX(u0 + 1, (gx + 1) * sideY / grid);
            size_t v0 = gy * sideY / grid, v1 = MAX(v0 + 1, (gy + 1) * sideY / grid);
            for (size_t yy = v0; yy < v1 && yy < sideY; yy++) for (size_t xx = u0; xx < u1 && xx < sideY; xx++) { ay += y[yy * sideY + xx]; ny++; }
            if (!nx || !ny) continue;
            ax /= nx; ay /= ny;
            total += (unsigned long long)llabs((long long)ax - (long long)ay);
        }
    }
    return (double)total / (double)(grid * grid) < 11.0;
}
static inline BOOL STFingerprintsMatch(NSData *a, NSData *b) {
    if (!a.length || !b.length) return NO;
    const uint8_t *x = (const uint8_t *)a.bytes, *y = (const uint8_t *)b.bytes;
    if (a.length == b.length) {
        size_t side = (size_t)llround(sqrt((double)a.length));
        if (side * side == a.length) {
            // Compare with a small shift tolerance: Photos may crop a pixel or two.
            double best = STFingerprintDistance(x, y, a.length);
            for (NSInteger dy = -1; dy <= 1; dy++) {
                for (NSInteger dx = -1; dx <= 1; dx++) {
                    if (!dx && !dy) continue;
                    unsigned long long total = 0; size_t used = 0;
                    for (size_t yy = 0; yy < side; yy++) {
                        for (size_t xx = 0; xx < side; xx++) {
                            NSInteger sy = (NSInteger)yy + dy, sx = (NSInteger)xx + dx;
                            if (sy < 0 || sx < 0 || sy >= (NSInteger)side || sx >= (NSInteger)side) continue;
                            total += (unsigned long long)abs((int)x[yy * side + xx] - (int)y[(size_t)sy * side + (size_t)sx]);
                            used++;
                        }
                    }
                    if (used) { double d = (double)total / (double)used; if (d < best) best = d; }
                }
            }
            if (best < 26.0) return YES;
            return STFingerprintsCoarseMatch(x, side, y, side);
        }
        return STFingerprintDistance(x, y, a.length) < 26.0;
    }
    // Mixed 32x32 / 64x64: downsample the larger to the smaller grid.
    NSData *small = a.length < b.length ? a : b;
    NSData *large = a.length < b.length ? b : a;
    size_t sideSmall = (size_t)llround(sqrt((double)small.length));
    size_t sideLarge = (size_t)llround(sqrt((double)large.length));
    if (sideSmall * sideSmall != small.length || sideLarge * sideLarge != large.length) return NO;
    const uint8_t *ls = (const uint8_t *)small.bytes, *ll = (const uint8_t *)large.bytes;
    unsigned long long total = 0;
    for (size_t y = 0; y < sideSmall; y++) {
        size_t ly = y * sideLarge / sideSmall;
        for (size_t x = 0; x < sideSmall; x++) {
            size_t lx = x * sideLarge / sideSmall;
            total += (unsigned long long)abs((int)ls[y * sideSmall + x] - (int)ll[ly * sideLarge + lx]);
        }
    }
    if ((double)total / (double)(sideSmall * sideSmall) < 26.0) return YES;
    return STFingerprintsCoarseMatch(ls, sideSmall, ll, sideLarge);
}
static inline void STWriteSourceAssetIdentifiers(NSArray<NSString *> *identifiers) {
    NSMutableArray *valid=[NSMutableArray array];
    for(id value in identifiers) if([value isKindOfClass:NSString.class] && [value length]) [valid addObject:value];
    CFPreferencesSetAppValue(ST_SOURCE_ASSET_IDS_KEY, (__bridge CFPropertyListRef)[valid copy], ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    for(NSString *path in STSourceAssetIDExchangePaths()) [valid writeToFile:path atomically:YES];
}
static inline NSArray<NSString *> *STReadSourceAssetIdentifiers(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value=CFBridgingRelease(CFPreferencesCopyAppValue(ST_SOURCE_ASSET_IDS_KEY, ST_DOMAIN));
    if([value isKindOfClass:NSArray.class] && [value count]) return value;
    for(NSString *path in STSourceAssetIDExchangePaths()) {
        NSArray *array=[NSArray arrayWithContentsOfFile:path];
        if(array.count) return array;
    }
    return @[];
}

static inline void STAppendScreenshotAssetIdentifier(NSString *identifier) {
    if(!identifier.length) return;
    @synchronized((id)ST_DOMAIN) {
        NSMutableArray<NSString *> *ids=[NSMutableArray arrayWithArray:STReadSourceAssetIdentifiers() ?: @[]];
        if(![ids containsObject:identifier]) [ids addObject:identifier];
        STWriteSourceAssetIdentifiers(ids);
    }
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
    NSData *plist=[NSPropertyListSerialization dataWithPropertyList:encoded format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    for(NSString *candidate in STSourceExchangePaths()){
        if(plist.length) { @try { [plist writeToFile:candidate atomically:YES]; } @catch (__unused NSException *e) {} }
        else [encoded writeToFile:candidate atomically:YES];
    }
    NSString *path=STSourceFingerprintPath(); [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    [encoded writeToFile:path atomically:YES];
    NSString *countPath=[[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"last_source_count.txt"];
    [[NSString stringWithFormat:@"%lu",(unsigned long)images.count] writeToFile:countPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static inline void STClearSourceFingerprintsOnly(void) {
    CFPreferencesSetAppValue(ST_SOURCE_FINGERPRINTS_KEY, NULL, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_SOURCE_COUNT_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    for(NSString *candidate in STSourceExchangePaths()) [[NSFileManager defaultManager] removeItemAtPath:candidate error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:STSourceFingerprintPath() error:nil];
    NSString *countPath=[[STSourceFingerprintPath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"last_source_count.txt"];
    [[NSFileManager defaultManager] removeItemAtPath:countPath error:nil];
}
static inline void STClearSourceAssetIdentifiersOnly(void) {
    CFPreferencesSetAppValue(ST_SOURCE_ASSET_IDS_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    for(NSString *path in STSourceAssetIDExchangePaths()) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}
static inline void STClearSourceFingerprints(void) {
    CFPreferencesSetAppValue(ST_SOURCE_ASSET_IDS_KEY, NULL, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_SOURCE_FINGERPRINTS_KEY, NULL, ST_DOMAIN);
    CFPreferencesSetAppValue(ST_SOURCE_COUNT_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    for(NSString *candidate in STSourceExchangePaths()) [[NSFileManager defaultManager] removeItemAtPath:candidate error:nil];
    for(NSString *candidate in STSourceAssetIDExchangePaths()) [[NSFileManager defaultManager] removeItemAtPath:candidate error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:STSourceFingerprintPath() error:nil];
    NSString *countPath=[[STSourceFingerprintPath() stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"last_source_count.txt"];
    [[NSFileManager defaultManager] removeItemAtPath:countPath error:nil];
}
static inline NSURL *STBGMFolder(void) {
    return [NSURL fileURLWithPath:[STAssetRootFolder() stringByAppendingPathComponent:@"BGM素材"] isDirectory:YES];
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

// Keep original screenshot after a single-screenshot 套壳.
// Default OFF = keep original; ON = delete the exact source screenshot silently.
#define ST_FRAME_NO_KEEP_ORIGINAL_KEY CFSTR("STFrameNoKeepOriginal")
#define ST_PAIR_NO_KEEP_ORIGINAL_KEY CFSTR("STPairNoKeepOriginal")
#define ST_REC_NO_KEEP_VIDEO_KEY CFSTR("STRecNoKeepOriginalVideo")

// 轻量跨进程诊断日志：放在 active.stf 同一共享目录（App/SpringBoard/ScreenshotServicesService 均可读写），
// 并用 flock 保护多进程并发追加。内部诊断日志保留（设置页不再提供查看入口）。
static inline NSArray<NSString *> *STDiagLogCandidatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    // SpringBoard 沙盒对 /var/tmp 与 /var/jb 下的自定义目录可能不可写；/var/mobile/Library/Preferences 是 SpringBoard 与设置 App 都可写的共享位置。
    [paths addObject:@"/var/mobile/Library/Preferences/com.netskao.screenshottools.diag.log"];
    NSString *dir = STSharedSupportFolder();
    if (dir.length) [paths addObject:[dir stringByAppendingPathComponent:@"screenshottools_diag.log"]];
    [paths addObject:@"/var/tmp/screenshottools_diag.log"];
    return paths;
}
static inline NSString *STDiagLogFilePath(void) {
    return STDiagLogCandidatePaths().firstObject;
}
static inline void STDiagLogClear(void) {
    for (NSString *path in STDiagLogCandidatePaths()) {
        @try {
            int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_TRUNC, 0666);
            if (fd >= 0) { flock(fd, LOCK_EX); fsync(fd); flock(fd, LOCK_UN); close(fd); }
        } @catch (__unused NSException *e) {}
    }
}
static inline NSString *STDiagReadAllLogs(void) {
    NSMutableString *out = [NSMutableString string];
    NSMutableArray<NSString *> *sections = [NSMutableArray array];
    for (NSString *path in STDiagLogCandidatePaths()) {
        @try {
            NSData *data = [NSData dataWithContentsOfFile:path options:0 error:nil];
            if (!data.length) continue;
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!text.length) continue;
            [sections addObject:[NSString stringWithFormat:@"===== %@ =====\n%@", path, text]];
        } @catch (__unused NSException *e) {}
    }
    if (sections.count == 1) return sections.firstObject;
    [out appendString:[sections componentsJoinedByString:@"\n"]];
    return out;
}
static inline void STDiagLog(NSString *message) {
    @try {
        NSDateFormatter *fmt = [NSDateFormatter new];
        fmt.dateFormat = @"HH:mm:ss.SSS";
        NSString *line = [NSString stringWithFormat:@"[%@][%@] %@\n", [fmt stringFromDate:[NSDate date]],
                          NSProcessInfo.processInfo.processName, message ?: @""];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in STDiagLogCandidatePaths()) {
            NSString *dir = path.stringByDeletingLastPathComponent;
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0666);
            if (fd < 0) continue;
            BOOL wrote = NO;
            if (flock(fd, LOCK_EX) == 0) {
                struct stat st = {0};
                if (fstat(fd, &st) == 0 && st.st_size > 65536) { ftruncate(fd, 0); lseek(fd, 0, SEEK_SET); }
                const uint8_t *bytes = (const uint8_t *)data.bytes; size_t left = data.length;
                while (left) { ssize_t n = write(fd, bytes, left); if (n <= 0) break; bytes += n; left -= (size_t)n; }
                fsync(fd);
                flock(fd, LOCK_UN);
                wrote = YES;
            }
            close(fd);
            if (wrote) break;   // 每个进程写到自己第一个可写路径；设置页合并读取所有候选路径
        }
    } @catch (__unused NSException *e) {}
}

// ---------------------------------------------------------------- watermark
#define ST_WATERMARK_ENABLED_KEY CFSTR("STWatermarkEnabled")
#define ST_WATERMARK_MODE_KEY CFSTR("STWatermarkMode")
#define ST_WATERMARK_OPACITY_KEY CFSTR("STWatermarkOpacity")
#define ST_WATERMARK_SCALE_KEY CFSTR("STWatermarkScale")
typedef NS_ENUM(NSInteger, STWatermarkMode) {
    STWatermarkModeBeforeFrame = 0,   // watermark the source photo/video first, then frame it
    STWatermarkModeAfterFrame = 1     // frame first, then overlay the watermark over the whole output
};
static inline NSString *STWatermarkPath(void) {
    // 必须放在截图服务进程可读的共享支持目录（与 active.stf 同目录）。
    return [STSharedSupportFolder() stringByAppendingPathComponent:@"watermark.png"];
}
#define ST_WATERMARK_ACTIVE_KEY CFSTR("STWatermarkActiveFile")
static inline NSString *STWatermarkLibraryFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"水印素材"];
}
// 把旧版放在 Preferences/...frames 里的套壳素材文件夹和水印素材复制到新目录（幂等）。
static inline void STMigrateLegacyAssetFoldersIfNeeded(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *oldFrames = @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
    NSString *framesNew = STFrameLibraryFolder();
    NSString *wmNew = STWatermarkLibraryFolder();
    if (![fm fileExistsAtPath:framesNew]) [fm createDirectoryAtPath:framesNew withIntermediateDirectories:YES attributes:nil error:nil];
    if (![fm fileExistsAtPath:wmNew]) [fm createDirectoryAtPath:wmNew withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray<NSString *> *subs = [fm contentsOfDirectoryAtPath:oldFrames error:nil];
    for (NSString *sub in subs) {
        if (![[NSUUID alloc] initWithUUIDString:sub]) continue;
        NSString *dst = [framesNew stringByAppendingPathComponent:sub];
        if (![fm fileExistsAtPath:dst]) [fm copyItemAtPath:[oldFrames stringByAppendingPathComponent:sub] toPath:dst error:nil];
    }
    NSString *oldWm = [oldFrames stringByAppendingPathComponent:@"watermark_library"];
    NSArray<NSString *> *wms = [fm contentsOfDirectoryAtPath:oldWm error:nil];
    for (NSString *name in wms) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"png"]) continue;
        NSString *dst = [wmNew stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:dst]) [fm copyItemAtPath:[oldWm stringByAppendingPathComponent:name] toPath:dst error:nil];
    }
    // BGM 素材
    NSString *bgmNew = [STAssetRootFolder() stringByAppendingPathComponent:@"BGM素材"];
    if (![fm fileExistsAtPath:bgmNew]) [fm createDirectoryAtPath:bgmNew withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *oldBgm = @"/var/mobile/Library/Preferences/com.netskao.screenshottools.bgm";
    NSArray<NSString *> *bgms = [fm contentsOfDirectoryAtPath:oldBgm error:nil];
    for (NSString *name in bgms) {
        if ([name hasPrefix:@"."]) continue;
        NSString *dst = [bgmNew stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:dst]) [fm copyItemAtPath:[oldBgm stringByAppendingPathComponent:name] toPath:dst error:nil];
    }
}
static inline NSArray<NSString *> *STWatermarkLibraryFiles(void) {
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:STWatermarkLibraryFolder() error:nil];
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    for (NSString *name in names) if ([name.pathExtension.lowercaseString isEqualToString:@"png"]) [files addObject:name];
    [files sortUsingSelector:@selector(localizedStandardCompare:)];
    return [files copy];
}
#define ST_WATERMARK_NAMES_KEY CFSTR("STWatermarkNames")
static inline NSString *STWatermarkLibraryDisplayName(NSString *file) {
    if (file.length) {
        id names = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_NAMES_KEY, ST_DOMAIN));
        if ([names isKindOfClass:NSDictionary.class]) {
            id custom = ((NSDictionary *)names)[file];
            if ([custom isKindOfClass:NSString.class] && [(NSString *)custom length]) return custom;
        }
    }
    NSArray<NSString *> *files = STWatermarkLibraryFiles();
    NSUInteger idx = file.length ? [files indexOfObject:file] : NSNotFound;
    return idx == NSNotFound ? (file ?: @"") : [NSString stringWithFormat:@"素材%lu", (unsigned long)idx + 1];
}
static inline BOOL STWatermarkEnabled(void) {
    return STEnabled(ST_WATERMARK_ENABLED_KEY);
}
// 分功能水印开关（未设置过的沿用旧「启用水印」开关的值）
#define ST_WATERMARK_SHOT_KEY CFSTR("STWatermarkShotEnabled")
#define ST_WATERMARK_FRAME_KEY CFSTR("STWatermarkFrameEnabled")
#define ST_WATERMARK_PAIR_KEY CFSTR("STWatermarkPairEnabled")
#define ST_WATERMARK_LONG_KEY CFSTR("STWatermarkLongEnabled")
#define ST_WATERMARK_REC_KEY CFSTR("STWatermarkRecEnabled")
// 共享目录里的开关标记文件（截图服务一定能读到；由 SpringBoard/设置写入）
static inline NSString *STWatermarkMarkerPath(CFStringRef key) {
    NSString *name = nil;
    if (CFEqual(key, ST_WATERMARK_SHOT_KEY)) name = @"wm.shot";
    else if (CFEqual(key, ST_WATERMARK_FRAME_KEY)) name = @"wm.frame";
    else if (CFEqual(key, ST_WATERMARK_PAIR_KEY)) name = @"wm.pair";
    else if (CFEqual(key, ST_WATERMARK_LONG_KEY)) name = @"wm.long";
    else if (CFEqual(key, ST_WATERMARK_REC_KEY)) name = @"wm.rec";
    if (!name) return nil;
    return [STSharedSupportFolder() stringByAppendingPathComponent:name];
}
static inline BOOL STWatermarkFeatureOption(CFStringRef key) {
    BOOL found = NO;
    BOOL value = STPreferenceBool(key, &found);
    if (found) return value;
    if (CFEqual(key, ST_WATERMARK_SHOT_KEY)) return YES;   // 截图水印默认开启
    BOOL legacyFound = NO;
    BOOL legacy = STPreferenceBool(ST_WATERMARK_ENABLED_KEY, &legacyFound);
    if (legacyFound) return legacy;
    return NO;
}
static inline NSArray<NSString *> *STWatermarkFallbackDirs(void) {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *sf = STSharedSupportFolder();
    if (sf.length) [dirs addObject:sf];
    [dirs addObject:@"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames"];
    [dirs addObject:@"/var/tmp"];
    NSString *assets = STAssetRootFolder();
    if (assets.length && ![dirs containsObject:assets]) [dirs addObject:assets];
    return dirs;
}
static inline BOOL STWatermarkMarkerExistsAnywhere(CFStringRef key) {
    NSString *marker = STWatermarkMarkerPath(key);
    if (!marker.length) return NO;
    NSString *name = marker.lastPathComponent;
    for (NSString *dir in STWatermarkFallbackDirs()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:name]]) return YES;
    }
    return NO;
}
static inline BOOL STWatermarkFeatureEnabled(CFStringRef key) {
    if (STWatermarkMarkerExistsAnywhere(key)) return YES;
    // Settings 写入的 wm.cfg 快照（截图服务可读）：开关关掉时标记会被删，这里能读到 0。
    NSString *name = CFEqual(key, ST_WATERMARK_SHOT_KEY) ? @"shot" :
                     CFEqual(key, ST_WATERMARK_FRAME_KEY) ? @"frame" :
                     CFEqual(key, ST_WATERMARK_PAIR_KEY) ? @"pair" :
                     CFEqual(key, ST_WATERMARK_LONG_KEY) ? @"long" :
                     CFEqual(key, ST_WATERMARK_REC_KEY) ? @"rec" : nil;
    id cfgValue = name.length ? STWatermarkConfigValue(name) : nil;
    if ([cfgValue isKindOfClass:NSNumber.class]) return [cfgValue boolValue];
    return STWatermarkFeatureOption(key);
}
static inline void STWatermarkWriteMarker(CFStringRef key, BOOL on) {
    NSString *marker = STWatermarkMarkerPath(key);
    if (!marker.length) return;
    NSString *name = marker.lastPathComponent;
    for (NSString *dir in STWatermarkFallbackDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        if (on) {
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                [[NSFileManager defaultManager] createFileAtPath:path contents:[@"1" dataUsingEncoding:NSUTF8StringEncoding] attributes:nil];
            }
        } else {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
    }
}
// 截图服务把水印处理时的开关/素材状态写到共享目录，供设置页显示诊断。
static inline void STWatermarkDebugWrite(NSString *text) {
    if (!text.length) return;
    NSArray<NSString *> *dirs = @[(STSharedSupportFolder() ?: @""),
                                  @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames",
                                  @"/var/tmp"];
    for (NSString *dir in dirs) {
        if (!dir.length) continue;
        NSString *path = [dir stringByAppendingPathComponent:@"wm.debug"];
        if ([text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) break;
    }
}
// Settings 进程直接按 CFPreferences 现状同步所有水印开关标记 + 数值快照到共享支持目录
// （SpringBoard 写共享目录可能被沙盒挡住；而 Settings 写 active.stf 已证明可写该目录）。
static inline void STWatermarkSyncAllMarkers(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    BOOL legacyFound = NO;
    id legacyValue = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ENABLED_KEY, ST_DOMAIN));
    BOOL legacy = NO;
    if ([legacyValue isKindOfClass:NSNumber.class]) { legacyFound = YES; legacy = [legacyValue boolValue]; }
    CFStringRef keys[] = {ST_WATERMARK_SHOT_KEY, ST_WATERMARK_FRAME_KEY, ST_WATERMARK_PAIR_KEY, ST_WATERMARK_LONG_KEY, ST_WATERMARK_REC_KEY};
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        id value = CFBridgingRelease(CFPreferencesCopyAppValue(keys[i], ST_DOMAIN));
        BOOL on = NO;
        if ([value isKindOfClass:NSNumber.class]) on = [value boolValue];
        else if (CFEqual(keys[i], ST_WATERMARK_SHOT_KEY)) on = YES;
        else on = legacyFound ? legacy : NO;
        STWatermarkWriteMarker(keys[i], on);
    }
    // 数值快照（截图服务读不到 CFPreferences，镜像文件也可能没写成功）
    NSString *dir = STSharedSupportFolder();
    if (dir.length) {
        NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
        const char *names[] = {"mode", "blend", "opacity", "blur"};
        CFStringRef prefKeys[] = {ST_WATERMARK_MODE_KEY, CFSTR("STWatermarkBlendMode"), ST_WATERMARK_OPACITY_KEY, CFSTR("STWatermarkBlurRadius")};
        for (size_t i = 0; i < 4; i++) {
            id v = CFBridgingRelease(CFPreferencesCopyAppValue(prefKeys[i], ST_DOMAIN));
            if ([v isKindOfClass:NSNumber.class]) cfg[@(names[i])] = v;
        }
        NSString *namesBool[] = {@"shot", @"frame", @"pair", @"long", @"rec"};
        for (size_t i = 0; i < 5; i++) {
            id value = CFBridgingRelease(CFPreferencesCopyAppValue(keys[i], ST_DOMAIN));
            BOOL on = NO;
            if ([value isKindOfClass:NSNumber.class]) on = [value boolValue];
            else if (CFEqual(keys[i], ST_WATERMARK_SHOT_KEY)) on = YES;
            else on = legacyFound ? legacy : NO;
            cfg[namesBool[i]] = @(on);
        }
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:cfg format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        if (data.length) {
            // 多目录写入：无根环境若共享目录不可写，截图服务/编辑器还能从其它回退目录读到。
            for (NSString *candidate in STWatermarkFallbackDirs()) {
                if (!candidate.length) continue;
                [data writeToFile:[candidate stringByAppendingPathComponent:@"wm.cfg"] atomically:YES];
            }
        }
    }
}
static inline BOOL STWatermarkShotEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_SHOT_KEY); }
static inline BOOL STWatermarkFrameEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_FRAME_KEY); }
static inline BOOL STWatermarkPairEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_PAIR_KEY); }
static inline BOOL STWatermarkLongEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_LONG_KEY); }
static inline BOOL STWatermarkRecEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_REC_KEY); }
static inline NSInteger STWatermarkModeValue(void) {
    id value = STPreferenceNumber(ST_WATERMARK_MODE_KEY);
    if (![value isKindOfClass:NSNumber.class]) value = STWatermarkConfigValue(@"mode");
    NSInteger mode = [value isKindOfClass:NSNumber.class] ? [value integerValue] : STWatermarkModeBeforeFrame;
    return mode == STWatermarkModeAfterFrame ? STWatermarkModeAfterFrame : STWatermarkModeBeforeFrame;
}
static inline NSString *STWatermarkModeTitle(NSInteger mode) {
    return mode == STWatermarkModeAfterFrame ? @"壳外（先套壳，后加水印）" : @"壳内（先加水印，再套壳）";
}
static inline CGFloat STWatermarkOpacityValue(void) {
    id value = STPreferenceNumber(ST_WATERMARK_OPACITY_KEY);
    if (![value isKindOfClass:NSNumber.class]) value = STWatermarkConfigValue(@"opacity");
    CGFloat opacity = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0.70;
    return MAX(0.0, MIN(1.0, opacity));
}
static inline CGFloat STWatermarkScaleValue(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0.45;
    return MAX(0.10, MIN(1.0, scale));
}
// ---- watermark extras merged from SnapFrame-Lite: blend modes, blur strength, position
#define ST_WATERMARK_BLEND_KEY CFSTR("STWatermarkBlendMode")
#define ST_WATERMARK_BLUR_KEY CFSTR("STWatermarkBlurRadius")
#define ST_WATERMARK_POSITION_KEY CFSTR("STWatermarkPosition")
typedef NS_ENUM(NSInteger, STWatermarkBlendMode) {
    STWatermarkBlendNormal = 0,     // 正常
    STWatermarkBlendOverlay = 1,    // 叠加
    STWatermarkBlendScreen = 2,     // 滤色
    STWatermarkBlendSoftLight = 3,  // 柔光
    STWatermarkBlendBlur = 4        // 高斯模糊
};
static inline NSInteger STWatermarkBlendModeValue(void) {
    id value = STPreferenceNumber(ST_WATERMARK_BLEND_KEY);
    if (![value isKindOfClass:NSNumber.class]) value = STWatermarkConfigValue(@"blend");
    NSInteger mode = [value isKindOfClass:NSNumber.class] ? [value integerValue] : STWatermarkBlendNormal;
    return MAX(STWatermarkBlendNormal, MIN(STWatermarkBlendBlur, mode));
}
static inline NSString *STWatermarkBlendModeTitle(NSInteger mode) {
    switch (mode) {
        case STWatermarkBlendOverlay: return @"叠加";
        case STWatermarkBlendScreen: return @"滤色";
        case STWatermarkBlendSoftLight: return @"柔光";
        case STWatermarkBlendBlur: return @"高斯模糊";
        default: return @"正常";
    }
}
static inline CGFloat STWatermarkBlurValue(void) {
    id value = STPreferenceNumber(ST_WATERMARK_BLUR_KEY);
    if (![value isKindOfClass:NSNumber.class]) value = STWatermarkConfigValue(@"blur");
    CGFloat radius = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 30.0;
    return MAX(0.0, MIN(100.0, radius));
}
typedef NS_ENUM(NSInteger, STWatermarkPosition) {
    STWatermarkPositionCenter = 0,
    STWatermarkPositionTopLeft = 1,
    STWatermarkPositionTopRight = 2,
    STWatermarkPositionBottomLeft = 3,
    STWatermarkPositionBottomRight = 4
};
static inline NSInteger STWatermarkPositionValue(void) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_POSITION_KEY, ST_DOMAIN));
    NSInteger pos = [value isKindOfClass:NSNumber.class] ? [value integerValue] : STWatermarkPositionCenter;
    return MAX(STWatermarkPositionCenter, MIN(STWatermarkPositionBottomRight, pos));
}
static inline NSString *STWatermarkPositionTitle(NSInteger pos) {
    switch (pos) {
        case STWatermarkPositionTopLeft: return @"左上角";
        case STWatermarkPositionTopRight: return @"右上角";
        case STWatermarkPositionBottomLeft: return @"左下角";
        case STWatermarkPositionBottomRight: return @"右下角";
        default: return @"居中";
    }
}
// Ask before deleting the source screenshots after each feature's save.
// ST_ASK_DELETE_ORIGINAL_KEY is the legacy single switch (kept as the default
// for the per-feature switches below when they were never set).
#define ST_ASK_DELETE_ORIGINAL_KEY CFSTR("STAskDeleteOriginalEnabled")
#define ST_ASK_DELETE_FRAME_KEY CFSTR("STAskDeleteFrameOriginal")
#define ST_ASK_DELETE_PAIR_KEY CFSTR("STAskDeletePairOriginal")
#define ST_ASK_DELETE_LONG_KEY CFSTR("STAskDeleteLongOriginal")
#define ST_ASK_DELETE_EDIT_KEY CFSTR("STAskDeleteEditOriginal")
static inline BOOL STAskDeleteOption(CFStringRef key) {
    // 「询问功能」已删除：保存后不再询问是否删除原图（旧偏好一律忽略）。
    (void)key;
    return NO;
}

FOUNDATION_EXPORT void STInstallScreenshotOverlayObservers(void);
// 底部条「截图」键：走系统原版截屏（闪光+左下预览+进相册），一次性
// bypass 标记让源头拦截 hook 放行本次调用。仅 SpringBoard 有效，
// 入口不可用返回 NO（调用方 toast 兜底）。实现见 Overlay.m。
FOUNDATION_EXPORT BOOL STPerformSystemScreenshotWithPreview(void);
FOUNDATION_EXPORT void STShowOverlayToast(NSString *text, BOOL ok);
FOUNDATION_EXPORT void STExcludeFromSnapshotRecursive(UIView *view);
FOUNDATION_EXPORT void STIncludeInSnapshotRecursive(UIView *view);
