// Snapper 式框选 + 贴图（原创实现，行为参考 Snapper 3 的交互模型）。
//
// 核心模型：单一常驻窗口 STSnapWindow 内含贴图容器层 + 框选层。
// pointInside 只在框选进行中 / 点中贴图 / 面板显示中时返回 YES，
// 其余触摸穿透到下面的 App —— 贴图浮在屏幕上不挡操作。
//
// 模式：1 标准 = 透明层看实时画面，确认/动作时隐藏整窗重新抓屏裁剪；
//       2 即时 = 定格框选，每次自己拉框、松手贴图（不直贴上次选区）；
//       3 冻结 = 传入截图作定格背景框选。
// 框选：每次重新框（不恢复上次位置），拖动拉新框、框内移动、边/角缩放、
//       框外拖动重新框；点框内贴图、点关闭键取消（点框外不取消）、双击全屏；
//       动作条跟随选区（下方优先），带分支线连接。
// 贴图：保持选区原始大小与中心，多张共存，拖动/捏合/双击关闭/
//       三击保存并关闭/长按菜单/甩到极限边缘出关闭图标。
// 套壳成品保存成功后另以适配尺寸（宽≤62%、高≤55%）弹簧弹出悬浮贴图；
// 长图结果可经监控窗「贴图」以适配尺寸贴出并带「长」角标。
// 另含历史（保留张数可自定义，默认 50，超限删日期最早）、
// OCR 与扫码（stocrtool 守护进程）、Darwin 通知入口。

#import "STFreezeSelect.h"
#import "STShared.h"
#import "STAlbumSaver.h"
#import "STEditor.h"
#import "STFrame.h"
#import "STMingCuteIcons.h"
#import "STTextServices.h"
#import "STWatermark.h"
#import <ImageIO/ImageIO.h>
#import <LinkPresentation/LinkPresentation.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <errno.h>
#import <string.h>
#import <unistd.h>
#import <sys/stat.h>
#import <notify.h>

UIImage *STSettingIconNamedTinted(NSString *name, CGFloat pointSize, UIColor *tint);
// 自定义按键图标优先（原色显示，不染色不炫光）；无自定义走内置
// Solar 线条 template（前景色/炫光照常）。同一 key 全界面同步。
static const char STCustomIconMarkerKey;
// 全屏翻译段：原文/译文/当前是否显示原文（点按切换）。
static const char STTranslateOriginalKey;
static const char STTranslateTranslatedKey;
static const char STTranslateShowingOriginalKey;
static const char STTranslateEraseViewKey; // 段下擦原文的底色片
static const char STTranslateTextColorKey; // 译文字色（切原文藏字后恢复）
static const char STTranslateHeadIndentKey; // 列表段悬挂缩进（点按切回译文恢复）

// 全屏翻译列表段：原文序号/项目符号（1. / 2) / • / 一、）
// 的结束下标（无则 0）。译文常把序号后空格吞掉（「1.前往」
// 「•未收集」挤在一起），且段内折行回左缘、丢悬挂缩进；
// 下面两函数补空格 + 段落 headIndent 对齐原文正文左缘。
static NSUInteger STTranslateListMarkerEnd(NSString *text) {
    NSUInteger len = text.length, i = 0;
    while (i < len) {
        unichar c = [text characterAtIndex:i];
        if (c != ' ' && c != '\t') break;
        i++;
    }
    if (i >= len) return 0;
    unichar c = [text characterAtIndex:i];
    // 项目符号：单个符号即标记（后须有正文，免误判破折号句）。
    if (c == 0x2022 || c == 0x00B7 || c == 0x2023 ||
        c == 0x25AA || c == 0x25E6 || c == '*')
        return i + 1 < len ? i + 1 : 0;
    // 数字序号：1-3 位（半/全角）+ . ) 、 ． 。 ） : ：
    NSUInteger j = i;
    while (j < len && j - i < 3) {
        unichar d = [text characterAtIndex:j];
        if ((d >= '0' && d <= '9') || (d >= 0xFF10 && d <= 0xFF19)) j++;
        else break;
    }
    if (j > i && j < len) {
        unichar d = [text characterAtIndex:j];
        if (d == '.' || d == ')' || d == 0x3001 || d == 0xFF0E ||
            d == 0x3002 || d == 0xFF09 || d == ':' || d == 0xFF1A)
            return j + 1;
    }
    // 中文序号：一、二、…十、（一至两字 + 、或 .）
    if (c == 0x4E00 || c == 0x4E8C || c == 0x4E09 || c == 0x56DB ||
        c == 0x4E94 || c == 0x516D || c == 0x4E03 || c == 0x516B ||
        c == 0x4E5D || c == 0x5341) {
        NSUInteger k = i + 1;
        if (k < len && [text characterAtIndex:k] == 0x5341) k++;
        if (k < len) {
            unichar d = [text characterAtIndex:k];
            if (d == 0x3001 || d == '.' || d == 0xFF0E) return k + 1;
        }
    }
    // 字母序号：a. / b)
    if (((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) &&
        i + 1 < len) {
        unichar d = [text characterAtIndex:i + 1];
        if (d == '.' || d == ')') return i + 2;
    }
    return 0;
}

// 原文是列表段时保证译文序号后有空格；译文把序号吞了就
// 把原文序号补回段首（序号不译、位置对齐原文）。
static NSString *STTranslateTextWithMarkerSpace(NSString *original,
                                                NSString *translated) {
    NSUInteger origEnd = STTranslateListMarkerEnd(original);
    if (!origEnd || !translated.length) return translated;
    NSUInteger end = STTranslateListMarkerEnd(translated);
    if (end) {
        if (end < translated.length) {
            unichar c = [translated characterAtIndex:end];
            if (c != ' ' && c != '\t' && c != '\n')
                return [NSString stringWithFormat:@"%@ %@",
                    [translated substringToIndex:end],
                    [translated substringFromIndex:end]];
        }
        return translated;
    }
    NSString *marker = [[original substringToIndex:origEnd]
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
    NSString *body = [translated
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceCharacterSet];
    return marker.length && body.length
        ? [NSString stringWithFormat:@"%@ %@", marker, body]
        : translated;
}

// 列表段显示文本：首行序号顶格、折行按 headIndent 悬挂
// 缩进对齐原文正文左缘（headIndent 由调用方按原文续行
// 左缘差或序号宽算）。无缩进走纯文本，不带段落样式。
static NSAttributedString *STTranslateDisplayText(NSString *text,
                                                  UIFont *font,
                                                  CGFloat headIndent,
                                                  UIColor *color) {
    if (headIndent <= 0.5 || !font) return nil;
    NSMutableParagraphStyle *style =
        [[NSMutableParagraphStyle alloc] init];
    style.firstLineHeadIndent = 0;
    style.headIndent = headIndent;
    style.lineBreakMode = NSLineBreakByWordWrapping;
    NSMutableDictionary *attrs = [@{
        NSFontAttributeName: font,
        NSParagraphStyleAttributeName: style} mutableCopy];
    if (color) attrs[NSForegroundColorAttributeName] = color;
    return [[NSAttributedString alloc] initWithString:text
                                           attributes:attrs];
}
// 全屏翻译覆盖层在场标记（refreshWindowVisibility 单点维护）：
// 上滑回后台/横滑切 App 放行，但起手关译文——Tweak.xm 的
// fluid switcher 起手 hook 读此标记，在场就先销毁覆盖层再放行；
// 前台轮询切走即销毁兜底（见 stTranslateOwnerTimerFired）。
static BOOL gSTFullscreenTranslateActive = NO;
BOOL STFullscreenTranslateActive(void) {
    return gSTFullscreenTranslateActive;
}
static UIImage *STResolvedButtonIcon(NSString *key, BOOL *customOut) {
    UIImage *custom = STCustomButtonIcon(key);
    if (customOut) *customOut = custom != nil;
    if (custom) return [custom imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    return [STMingCuteIcon(key) imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
// OCR 工具栏图标：Solar 图源图 72px，UIButton 不会自动缩，
// 统一重绘到 24pt（自定义图标原色、内置 template 染色不变）。
static UIImage *STOCRToolbarIcon(NSString *key) {
    BOOL custom = NO;
    UIImage *raw = STResolvedButtonIcon(key, &custom);
    if (!raw) return nil;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 3.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(24, 24) format:format];
    UIImage *resized = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
            [raw drawInRect:CGRectMake(0, 0, 24, 24)];
        }];
    return [resized imageWithRenderingMode:
        custom ? UIImageRenderingModeAlwaysOriginal
               : UIImageRenderingModeAlwaysTemplate];
}
// OCR 卡片图标全粗体双调（夕熙定：只换一个格格不入，整行
// 同风格）：Solar Bold Duotone 带底砖、AlwaysOriginal 不染色，
// 配色同设置图标映射（复制蓝/翻译绿/关闭红/看原文蓝）。
// 用户自定义图标优先原色显示，不被双调盖掉。
// OCR 卡片背景：整张卡一层 Prominent 毛玻璃满强度
// （alpha 1.0，同 HammerIt Prominent 档程度；夕熙定
// 整卡 Prominent，不再 Thick 分区挖洞）。图标键透明
// 直接露毛玻璃，不叠白；选中预览与原文/译文正文区
// 在整卡 Prominent 上各叠一层半透灰区分，词块实色
// 浮在正文上。
// 逐词未选中词块底（夕熙定：照 HammerIt 逐词图，每个词
// 一块更白的背景）：比文本区 60% 叠底明显更白；深色模式
// 反过来比黑叠底更亮一档。选中词由深蓝词块覆盖，不走此色。
// 词块不用 NSBackgroundColor：中文/符号相邻 token 之间没有
// 空格，系统背景会连成一整条看不出分词（真机实证）。改走
// 自定义属性 + 专用 LayoutManager 画圆角块，并给每个词尾加
// 真实字距（kern）把相邻词物理隔开，块与块之间留空白缝；
// 原文字符串/选中范围/复制内容全不动。
// 选中预览/原文正文区灰叠层（夕熙定：整卡 Prominent，
// 两预览叠一层灰点区分，不挖洞）：浅色压一层淡灰、
// 深色提一层淡灰，深浅都与整卡毛玻璃分得开。
static UIColor *STOCRPreviewGrayColor(void) {
    return [UIColor colorWithDynamicProvider:
        ^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1.0 alpha:0.10]
            : [UIColor colorWithWhite:0.0 alpha:0.06];
    }];
}
// OCR 卡片两档高度（夕熙定 50%/90%）：竖屏低档=屏高 50%、
// 高档=90%（宿主真 sheet 封顶系统最大，实际约 89%）。
// 横屏屏高只有约 400pt，50% 约 200pt，预览+标题+分段就
// 占约 158pt、正文只剩约 30pt 没法看，故横屏低档保底
// 300pt（约横屏高 70%，正文区约 120pt 起步），仍封顶
// 高档 90% 不越档；iPad 横屏屏高大、50% 已超 300pt 时
// 照 50% 走。size 为当前方向窗口/面板尺寸（宽>高=横屏）。
static CGFloat STOCRSheetLowHeight(CGSize size) {
    if (size.height < 1) return 0;
    CGFloat low = size.height * 0.50;
    if (size.width > size.height)
        low = MAX(low, MIN(size.height * 0.90, 300.0));
    return low;
}
static CGFloat STOCRSheetLowFraction(CGSize size) {
    return size.height > 1
        ? STOCRSheetLowHeight(size) / size.height : 0.50;
}
static NSString * const STOCRWordChipAttributeName =
    @"STOCRWordChipBackground";
static NSString * const STOCRWordSelectedAttributeName =
    @"STOCRWordSelectedBackground";
static UIColor *STOCRWordChipColor(void) {
    return [UIColor colorWithDynamicProvider:
        ^UIColor *(UITraitCollection *traits) {
        // 浅色纯白已是最白（alpha 1）；深色由 HammerIt
        // 0.392 灰提亮到 0.55（夕熙定逐词背景更白点），
        // 正文区灰叠层上浅色白块与底的明暗差也拉开。
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:0.55 alpha:1.0]
            : UIColor.whiteColor;
    }];
}

// 逐词词块绘制：只画自定义词块/选中词块，整段/逐行的系统
// 背景与系统选区仍交回 super。词块横向各扩 2pt 内边距，
// 右边先扣掉词尾 kern 间隔再扩，免得底色把间隔填满又连片。
@interface STOCRWordChipLayoutManager : NSLayoutManager
- (void)stDrawChipAttribute:(NSString *)name
                    inRange:(NSRange)range atPoint:(CGPoint)origin;
@end

@implementation STOCRWordChipLayoutManager

- (void)stDrawChipAttribute:(NSString *)name
                    inRange:(NSRange)range atPoint:(CGPoint)origin {
    NSTextStorage *storage = self.textStorage;
    if (!storage.length || !range.length) return;
    [storage enumerateAttribute:name inRange:range options:0
        usingBlock:^(id value, NSRange attrRange, BOOL *stop) {
        // 值是 @[颜色, 词序号]：序号让相邻词属性值互不相等，
        // 免 enumerateAttribute 把同色相邻词合并成一整段、
        // 多词共用一块背景（真机「运行 翻译 测试」连片根因：
        // 中文词间无空格、共用同一颜色对象，属性段被合并）。
        UIColor *chipColor = nil;
        if ([value isKindOfClass:[NSArray class]] &&
            [(NSArray *)value count] &&
            [[(NSArray *)value firstObject]
                isKindOfClass:[UIColor class]])
            chipColor = [(NSArray *)value firstObject];
        else if ([value isKindOfClass:[UIColor class]])
            chipColor = value;
        if (!chipColor || !attrRange.length)
            return;
        NSRange glyphRange = [self
            glyphRangeForCharacterRange:attrRange
                   actualCharacterRange:NULL];
        if (!glyphRange.length) return;
        // 词尾 kern 是词间真实间隔，底色矩形含这段 advance，
        // 画块时扣掉，间隔处露出文本区底色成分隔缝。
        CGFloat kern = 0;
        NSNumber *kernValue = [storage
            attribute:NSKernAttributeName
              atIndex:NSMaxRange(attrRange) - 1
       effectiveRange:NULL];
        if ([kernValue isKindOfClass:[NSNumber class]])
            kern = MAX(0.0, kernValue.doubleValue);
        // 词块高度按字号统一，不随行内字形变：中文行 usedRect
        // 高、英文行矮，旧画法块高跟着变，矮块半径又被
        // MIN(6, 高/2) 压小，短词近方形看着太圆、长词太方
        // （夕熙真机图「OCR 服务」行明显矮一截）。现高度恒为
        // 字号+4；圆角走 HammerIt 的（见下）。
        UIFont *chipFont = [storage
            attribute:NSFontAttributeName
              atIndex:attrRange.location
       effectiveRange:NULL];
        CGFloat chipHeight = [chipFont isKindOfClass:[UIFont class]]
            ? chipFont.pointSize + 4.0 : 0;
        [chipColor setFill];
        [self enumerateLineFragmentsForGlyphRange:glyphRange
            usingBlock:^(CGRect rect, CGRect usedRect,
                         NSTextContainer *container,
                         NSRange fragmentGlyphRange, BOOL *stopFragment) {
            NSRange part = NSIntersectionRange(glyphRange,
                                               fragmentGlyphRange);
            if (!part.length) return;
            CGRect chip = [self boundingRectForGlyphRange:part
                                          inTextContainer:container];
            BOOL isLastPart =
                NSMaxRange(part) == NSMaxRange(glyphRange);
            chip.origin.x += origin.x - 2.0;
            chip.size.width = MAX(4.0, chip.size.width -
                (isLastPart ? kern : 0) + 4.0);
            // 纵向按基线锚定居中、高度统一（见上），行距本身
            // 再留分隔，上下行词块不粘连；无字体属性时退回
            // 行内实际字高收 1pt。不能按 usedRect 中心对齐：
            // 字体 ascender/descender 不对称，汉字字形视觉中心
            // 比 usedRect 中心高一截，块居中于 usedRect 时字
            // 偏上、块偏下（真机图字号 21 上内边距约 1pt、
            // 下约 5pt）。改以基线为锚：字形中心约在基线
            // 上方 capHeight/2 再加 0.03 字号（汉字 em 框中心
            // 约基线上 0.38 字号，英文大写 cap 中心接近），
            // 词块中心对准它，上下内边距才相等。
            if (chipHeight > 0) {
                CGPoint glyphLoc =
                    [self locationForGlyphAtIndex:part.location];
                CGFloat baseline = origin.y + rect.origin.y +
                    glyphLoc.y;
                CGFloat centerY = baseline -
                    chipFont.capHeight / 2.0 -
                    chipFont.pointSize * 0.03;
                chip.origin.y = centerY - chipHeight / 2.0;
                chip.size.height = chipHeight;
            } else {
                chip.origin.y = origin.y + usedRect.origin.y + 1.0;
                chip.size.height =
                    MAX(4.0, usedRect.size.height - 2.0);
            }
            // 圆角走 HammerIt 的（夕熙定）：反编译实证
            // 词块外观模型 cornerRadius 默认恒定 4.0，
            // 不随字号/词长缩放（其块高 30、字号 12，
            // 圆角约块高 13%）；我们字号可调 12–22，
            // 同样恒定 4.0，一个字不再圆成胶囊、长词
            // 也不方。文字居中同 HammerIt：其词块
            // label 铺满块、textAlignment 居中、纵向
            // UILabel 自带居中；我们横向左右各扩 2pt
            // 对称内边距、纵向基线锚定视觉中心（上），
            // 水平垂直都在块内居中。
            CGFloat chipRadius = 4.0;
            UIBezierPath *path = [UIBezierPath
                bezierPathWithRoundedRect:chip
                             cornerRadius:chipRadius];
            [path fill];
            // 不描边（夕熙定去掉词块线条）：每词独立一块靠
            // 词间真实间隔缝分开，不靠细边定界。
        }];
    }];
}

- (void)drawBackgroundForGlyphRange:(NSRange)glyphsToShow
                            atPoint:(CGPoint)origin {
    NSTextStorage *storage = self.textStorage;
    if (storage.length && glyphsToShow.length) {
        NSRange charRange = [self
            characterRangeForGlyphRange:glyphsToShow
                   actualGlyphRange:NULL];
        if (charRange.location != NSNotFound) {
            charRange = NSIntersectionRange(charRange,
                NSMakeRange(0, storage.length));
            // 先未选中白块、后选中蓝块，选中范围同矩形覆盖。
            [self stDrawChipAttribute:STOCRWordChipAttributeName
                              inRange:charRange atPoint:origin];
            [self stDrawChipAttribute:STOCRWordSelectedAttributeName
                              inRange:charRange atPoint:origin];
        }
    }
    [super drawBackgroundForGlyphRange:glyphsToShow atPoint:origin];
}

// 空格不带下划线（夕熙定）：两条漏划路径都在绘制层裁掉，
// 系统下划线画法本身不动。①链接/电话范围含空格、且整段
// 模式 linkTextAttributes 会给链接范围（含空格）重加下划线，
// 属性层摘不干净；②逐词词尾 kern 是前一字 advance 的一部分，
// 数字词下划线会顺 kern 间隔拖进词间空白（真机图空格下
// 一截蓝线）。做法：空格字形矩形与 kern 尾段矩形作挖洞
// 区域，even-odd 裁剪后交回 super 画，只剩实字下划线。
- (void)drawUnderlineForGlyphRange:(NSRange)glyphRange
                     underlineType:(NSUnderlineStyle)underlineType
                    baselineOffset:(CGFloat)baselineOffset
                  lineFragmentRect:(CGRect)lineFragmentRect
            lineFragmentGlyphRange:(NSRange)lineFragmentGlyphRange
                   containerOrigin:(CGPoint)containerOrigin {
    NSTextStorage *storage = self.textStorage;
    NSMutableArray<NSValue *> *cuts = [NSMutableArray array];
    if (storage.length) {
        for (NSUInteger g = glyphRange.location;
             g < NSMaxRange(glyphRange); g++) {
            NSUInteger charIndex =
                [self characterIndexForGlyphAtIndex:g];
            if (charIndex >= storage.length) continue;
            unichar c = [storage.string characterAtIndex:charIndex];
            BOOL isSpace = (c == ' ' || c == '\t' || c == 0x00A0);
            NSNumber *kernValue = [storage
                attribute:NSKernAttributeName
                  atIndex:charIndex effectiveRange:NULL];
            CGFloat kern = [kernValue isKindOfClass:[NSNumber class]]
                ? MAX(0.0, kernValue.doubleValue) : 0;
            if (!isSpace && kern <= 0) continue;
            NSTextContainer *container =
                [self textContainerForGlyphAtIndex:g
                                    effectiveRange:NULL];
            if (!container) continue;
            CGRect glyphRect = [self
                boundingRectForGlyphRange:NSMakeRange(g, 1)
                          inTextContainer:container];
            CGFloat cutY = containerOrigin.y +
                lineFragmentRect.origin.y;
            CGFloat cutH = lineFragmentRect.size.height;
            CGRect cut = isSpace
                ? CGRectMake(containerOrigin.x + glyphRect.origin.x,
                             cutY, glyphRect.size.width, cutH)
                : CGRectMake(containerOrigin.x +
                                 CGRectGetMaxX(glyphRect) - kern,
                             cutY, kern, cutH);
            if (cut.size.width > 0)
                [cuts addObject:[NSValue valueWithCGRect:cut]];
        }
    }
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!cuts.count || !ctx) {
        [super drawUnderlineForGlyphRange:glyphRange
                            underlineType:underlineType
                           baselineOffset:baselineOffset
                         lineFragmentRect:lineFragmentRect
                   lineFragmentGlyphRange:lineFragmentGlyphRange
                          containerOrigin:containerOrigin];
        return;
    }
    CGContextSaveGState(ctx);
    CGRect clipRect = CGRectInset(
        CGRectOffset(lineFragmentRect,
                     containerOrigin.x, containerOrigin.y),
        -2.0, -2.0);
    CGContextBeginPath(ctx);
    CGContextAddRect(ctx, clipRect);
    for (NSValue *v in cuts)
        CGContextAddRect(ctx, v.CGRectValue);
    CGContextEOClip(ctx);
    [super drawUnderlineForGlyphRange:glyphRange
                        underlineType:underlineType
                       baselineOffset:baselineOffset
                     lineFragmentRect:lineFragmentRect
               lineFragmentGlyphRange:lineFragmentGlyphRange
                      containerOrigin:containerOrigin];
    CGContextRestoreGState(ctx);
}

@end
static UIImage *STOCRDuotoneIcon(NSString *key, UIColor *tint) {
    if (STCustomButtonIcon(key)) return STOCRToolbarIcon(key);
    return STSettingIconNamedTinted(key, 24.0, tint)
        ?: STOCRToolbarIcon(key);
}
static void STMarkCustomIconView(UIImageView *iv, BOOL custom) {
    if (custom) objc_setAssociatedObject(iv, &STCustomIconMarkerKey, @YES,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 分享项数据源：光把 UIImage 塞给 UIActivityViewController 时，
// 系统分享弹窗顶部不显示图片样子（夕熙真机反馈）。走
// UIActivityItemSource 补三件套让弹窗出预览：
// ① thumbnailImageForActivityType 给活动缩略图；
// ② activityViewControllerLinkMetadata 给弹窗头部预览图
//   （LPLinkMetadata.imageProvider，系统相册分享同款头部）；
// ③ subject 给邮件等活动标题。实际分享出去的仍是原图全尺寸，
// 预览只用长边 ≤720 的缩略图，免长图在弹窗里占内存/卡顿。
@interface STShareImageItemSource : NSObject <UIActivityItemSource>
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) UIImage *thumbnail;
- (instancetype)initWithImage:(UIImage *)image;
@end

@implementation STShareImageItemSource

- (instancetype)initWithImage:(UIImage *)image {
    self = [super init];
    if (self) {
        _image = image;
        _thumbnail = [self.class thumbnailForImage:image];
    }
    return self;
}

+ (UIImage *)thumbnailForImage:(UIImage *)image {
    CGSize size = image.size;
    CGFloat longest = MAX(size.width, size.height);
    if (longest <= 720.0 || longest <= 0) return image;
    CGFloat ratio = 720.0 / longest;
    CGSize thumbSize = CGSizeMake(MAX(1.0, round(size.width * ratio)),
                                  MAX(1.0, round(size.height * ratio)));
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = NO; // 透明套壳图预览保留透明，不垫黑/白底
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:thumbSize
                                               format:format];
    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
            [image drawInRect:CGRectMake(0, 0, thumbSize.width,
                                         thumbSize.height)];
        }];
}

- (id)activityViewControllerPlaceholderItem:
    (UIActivityViewController *)activityViewController {
    return self.thumbnail ?: self.image;
}

- (id)activityViewController:(UIActivityViewController *)activityViewController
         itemForActivityType:(UIActivityType)activityType {
    return self.image; // 分享出去的是原图，不是预览缩略图
}

- (NSString *)activityViewController:
                  (UIActivityViewController *)activityViewController
            subjectForActivityType:(UIActivityType)activityType {
    return @"截图";
}

- (UIImage *)activityViewController:
                 (UIActivityViewController *)activityViewController
    thumbnailImageForActivityType:(UIActivityType)activityType
                    suggestedSize:(CGSize)size {
    return self.thumbnail ?: self.image;
}

- (LPLinkMetadata *)activityViewControllerLinkMetadata:
    (UIActivityViewController *)activityViewController {
    LPLinkMetadata *metadata = [LPLinkMetadata new];
    NSUInteger pixelWidth = (NSUInteger)round(self.image.size.width *
                                              self.image.scale);
    NSUInteger pixelHeight = (NSUInteger)round(self.image.size.height *
                                               self.image.scale);
    metadata.title = [NSString stringWithFormat:@"截图 · %lu×%lu",
                      (unsigned long)pixelWidth,
                      (unsigned long)pixelHeight];
    UIImage *preview = self.thumbnail ?: self.image;
    if (preview) {
        metadata.imageProvider =
            [[NSItemProvider alloc] initWithObject:preview];
        metadata.iconProvider =
            [[NSItemProvider alloc] initWithObject:preview];
    }
    return metadata;
}

@end

typedef NS_ENUM(NSInteger, STSnapMode) {
    STSnapStandard = 1, STSnapInstant = 2, STSnapFreeze = 3
};
typedef NS_ENUM(NSInteger, STSnapAction) {
    STActionPin = 0, STActionCopy, STActionSave, STActionShare,
    STActionEdit, STActionFrame, STActionOCR, STActionScan, STActionHistory,
    STActionCloseCrop, STActionURL = 10, STActionTranslate, STActionAI,
    STActionAIText, STActionAITranslate, STActionKbShot,
    STActionRelayAI = 16, // AI（AI服务中转站，选区图发中转站流式回卡片）
    STActionRecord = 17, // 录屏（区域录屏）
    STActionToggleShadow = 100, STActionClosePin, STActionCloseAllPins,
    STActionSaveAndClosePin,
    // 底部常驻条专用（不纳入设置按键选择，tag 不与 0-9 的 mask 位冲突）
    STActionLongCapture = 200, STActionScreenshotFull,
    STActionURLLong = 300, // 动作 URL 键长按（点按走 STActionURL）
    STActionRecordFramed = 301 // 录屏键长按（强制套已选套壳）
};
typedef NS_ENUM(NSUInteger, STDragEdge) {
    STDragNone = 0, STDragMove, STDragNew,
    STDragLeft = 1 << 2, STDragRight = 1 << 3,
    STDragTop = 1 << 4, STDragBottom = 1 << 5
};

// ------------------------------------------------ 键盘侠 HelloKbAI 联动
// 接口（github.com/w2599/HelloKbAI-API）：
// ① 咱们图发给它：当前进程 UIKeyboardImpl sharedInstance 的
//    sendImageToAI:prompt:（prompt nil 用其默认看图说话，结果弹窗无回调）；
// ② 它截图工具栏注册咱们按钮：HelloKbAIScreenshotButtons
//    registerButtonWithIdentifier:title:image:locations:handler:
//    （locations 1全屏/2选区/3两处，回调前它先关截图界面，主线程回调）。
// 普通版/Havoc 版同名；接入前查类/方法，旧版/未装一律降级不崩。

// 取可用的 UIKeyboardImpl 实例（类、sharedInstance、sendImageToAI:prompt:
// 三者齐全才算可用）。outImpl 可为 NULL 只探可用性。
static BOOL STHelloKbAIKeyboardImpl(id *outImpl) {
    if (outImpl) *outImpl = nil;
    Class cls = NSClassFromString(@"UIKeyboardImpl");
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    SEL sendSel = NSSelectorFromString(@"sendImageToAI:prompt:");
    if (!cls || ![cls respondsToSelector:sharedSel]) return NO;
    id impl = nil;
    @try {
        impl = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
    } @catch (__unused NSException *e) { return NO; }
    if (!impl || ![impl respondsToSelector:sendSel]) return NO;
    if (outImpl) *outImpl = impl;
    return YES;
}

static void STHelloKbAISendImage(id impl, UIImage *image, NSString *prompt) {
    if (!impl || !image.CGImage) return;
    SEL sendSel = NSSelectorFromString(@"sendImageToAI:prompt:");
    if (![impl respondsToSelector:sendSel]) return;
    @try {
        ((void (*)(id, SEL, UIImage *, NSString *))objc_msgSend)(
            impl, sendSel, image, prompt);
    } @catch (__unused NSException *e) {}
}

// 键盘侠是否已装（其截图按钮注册类存在；普通版/Havoc 版同名）。
// 通知打开截图无回执，未装时先靠这个降级 toast，不静默无反应。
static BOOL STHelloKbAIInstalled(void) {
    return NSClassFromString(@"HelloKbAIScreenshotButtons") != nil;
}

static BOOL gSTHelloKbAIRegistered = NO;
static BOOL STHelloKbAIRegisterOnce(void) {
    if (gSTHelloKbAIRegistered) return YES;
    Class cls = NSClassFromString(@"HelloKbAIScreenshotButtons");
    SEL regSel = NSSelectorFromString(
        @"registerButtonWithIdentifier:title:image:locations:handler:");
    if (!cls || ![cls respondsToSelector:regSel]) return NO;
    // 图标用咱们双调素材（彩色底砖版，浅/深工具栏都看得见）。
    // 四键：贴图/编辑/套壳/复制，回调走咱们既有路径，历史一致
    // （贴图记 pin、复制记 copy、套壳由 applyFrameAndSave 记 save、
    // 编辑保存时由编辑器记 save）。选区图 location=2 按区域语义，
    // 全屏 location=1 按整屏语义；原位置接口不给，贴图居中。
    typedef void (^STKbHandler)(UIImage *, NSInteger);
    BOOL (^reg)(NSString *, NSString *, UIImage *, STKbHandler) =
        ^BOOL(NSString *identifier, NSString *title, UIImage *icon,
              STKbHandler handler) {
        @try {
            ((void (*)(id, SEL, NSString *, NSString *, UIImage *,
                       NSInteger, STKbHandler))objc_msgSend)(
                cls, regSel, identifier, title, icon, 3, handler);
            return YES;
        } @catch (__unused NSException *e) { return NO; }
    };
    BOOL ok = YES;
    ok = reg(@"com.netskao.screenshottools.pin", @"贴图",
             STSettingIconNamedTinted(@"pin", 26.0, UIColor.systemOrangeColor),
             ^(UIImage *image, NSInteger location) {
        (void)location;
        if (!image.CGImage) return;
        CGSize screen = UIScreen.mainScreen.bounds.size;
        CGRect rect = CGRectMake((screen.width - image.size.width) / 2.0,
                                 (screen.height - image.size.height) / 2.0,
                                 image.size.width, image.size.height);
        [STPinView pinImage:image fromRect:rect];
    }) && ok;
    ok = reg(@"com.netskao.screenshottools.edit", @"编辑",
             STSettingIconNamedTinted(@"edit", 26.0, UIColor.systemPurpleColor),
             ^(UIImage *image, NSInteger location) {
        if (!image.CGImage) return;
        STShowEditorInWindowCapturedRegion(image, location == 2);
    }) && ok;
    ok = reg(@"com.netskao.screenshottools.frame", @"套壳",
             STSettingIconNamedTinted(@"frame", 26.0, UIColor.systemIndigoColor),
             ^(UIImage *image, NSInteger location) {
        if (!image.CGImage) return;
        Class mgrCls = NSClassFromString(@"STSnapManager");
        SEL sharedSel = NSSelectorFromString(@"shared");
        SEL frameSel = NSSelectorFromString(@"applyFrameAndSave:region:");
        if (!mgrCls || ![mgrCls respondsToSelector:sharedSel]) return;
        id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, sharedSel);
        if (!mgr || ![mgr respondsToSelector:frameSel]) return;
        ((void (*)(id, SEL, UIImage *, BOOL))objc_msgSend)(
            mgr, frameSel, image, location == 2);
    }) && ok;
    ok = reg(@"com.netskao.screenshottools.copy", @"复制",
             STSettingIconNamedTinted(@"copy", 26.0, UIColor.systemBlueColor),
             ^(UIImage *image, NSInteger location) {
        (void)location;
        if (!image.CGImage) return;
        UIPasteboard.generalPasteboard.image = image;
        [STFreezeSelectController recordHistoryImage:image kind:@"copy"];
        [STFreezeSelectController showSuccessToast:@"已复制"];
    }) && ok;
    if (!ok) return NO;
    gSTHelloKbAIRegistered = YES;
    return YES;
}

void STRegisterHelloKbAIButtons(void) {
    // 仅 SpringBoard 调用（Overlay 安装观察者处）。调用点在 %ctor
    // （dyld 初始化期，UIApplicationMain 之前）：此时 UIKit 尚未
    // 初始化，注册要生成的图标会碰 UIScreen.mainScreen，触发
    // NSAssertionHandler 断言直接 abort SpringBoard（2026-12-30
    // 00:14 .ips：STInstallScreenshotOverlayObservers →
    // STRegisterHelloKbAIButtons → 图标渲染 → +[UIScreen mainScreen]）。
    // 故延后到启动完成通知再注册；5 秒兜底覆盖通知错过/启动后
    // 注入。attempt 幂等（已注册直接返回），类还没加载时再延迟
    // 重试一次，仍不行静默跳过。
    static BOOL scheduled = NO;
    if (scheduled) return;
    scheduled = YES;
    void (^attempt)(void) = ^{
        if (STHelloKbAIRegisterOnce()) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            (void)STHelloKbAIRegisterOnce();
        });
    };
    __block id observer = nil;
    observer = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        attempt();
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        attempt();
    });
}

static NSString *const STLastRectKey = @"STLastSelectionRect";
static const CGFloat STMinSelection = 20.0;
// 历史缩略图固定最大边（px）：cell 约 128pt x3 倍屏，384 够清晰；
// 固定尺寸让内存/落盘缓存键与打开时卡片宽无关，永不因尺寸变化失效重解。
static const CGFloat STHistoryThumbMaxPixel = 384.0;
// 历史图还原点尺寸用的屏幕倍率。2027-01-02 22:52/23:11 两份
// SpringBoard .ips：历史缩略图预热在 utility 定时器里直读
// UIScreen.mainScreen.scale，桌面还没起来（显示服务未就绪）
// 直接 abort/抛异常进安全模式。后台/启动期绝不碰 mainScreen：
// 只在 App 已 Active 时读一次并缓存，其余时候用缓存值（默认
// 3.0，只影响点尺寸还原，不影响像素与落盘缩略图）。
static CGFloat gSTHistoryDisplayScale = 3.0;
static CGFloat STHistoryDisplayScale(void) {
    if (UIApplication.sharedApplication.applicationState ==
            UIApplicationStateActive) {
        CGFloat scale = UIScreen.mainScreen.scale;
        if (scale > 0) gSTHistoryDisplayScale = scale;
    }
    return gSTHistoryDisplayScale;
}
static const char STOCRTextKey;
static const char STHistoryThumbTokenKey; // cell 复用防错位：缩略图归属文件名
static const char STOCRTranslatedKey;
static const char STOCRSelectModeKey;   // OCR 卡片选择模式 0整段 1逐行 2逐词
static const char STOCRHighlightRangeKey; // 逐行/逐词已选范围数组（蓝色背景，可多选不连续）
static const char STOCRDragSelectKey; // 逐行/逐词滑选状态（锚点、拖选前快照、加/减选、边缘自滚定时器）
static const char STOCRTokenCacheKey; // 逐词分词缓存（滑选逐点查词免反复跑 tagger）
static const char STOCRShowingTranslatedKey; // OCR 卡片当前显示译文(YES)/原文(NO)
static const char STOCRLongPressKey; // 翻译图标长按时刻，防松手误触点按
static const char STOCRFreeSelPaintKey; // 整段自由选区已涂深蓝底白字范围，防重入/恢复标蓝
static const char STOCRPreviewExpandedKey; // 选中预览展开态（点按预览切换）
static const char STOCRPreviewLayoutTimerKey; // 整段选区变化防抖：拖把手期间冻结预览高，稳定后自适应
static const char STOCRTextStackKey; // 正文 TextKit 栈保活（storage+layoutManager 挂 tv 上，免释放后正文空白）
static const char STOCRAppliedBaseKey; // 当前 textStorage 对应的基础标注（增量涂蓝/恢复判定）
static const char STOCRToolbarLayoutSigKey; // 标题行布局签名（滑选每步免全量重排）

// ------------------------------------------------ 工具函数

static UIImage *STCaptureScreenNowForKind(STHideStatusBarKind kind) {
    // 与触发抓屏（Overlay STURLCreateScreenImage）用同一入口：
    // 先 _UICreateScreenUIImageWithRotation，再退 UICreateScreenUIImage。
    // 此前只用 UICreateScreenUIImage，标准模式隐藏整窗后在 SpringBoard
    // 里返回纯黑图，编辑/套壳/保存全黑（run #264 真机视频）。
    static UIImage *(*fn)(void) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sym = dlsym(RTLD_DEFAULT, "_UICreateScreenUIImageWithRotation");
        if (!sym) sym = dlsym(RTLD_DEFAULT, "UICreateScreenUIImage");
        void *uikit = dlopen("/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY);
        if (!sym && uikit) sym = dlsym(uikit, "_UICreateScreenUIImageWithRotation");
        if (!sym && uikit) sym = dlsym(uikit, "UICreateScreenUIImage");
        fn = (UIImage *(*)(void))sym;
    });
    // 状态栏隐藏按类别开关：抓前藏、抓完恢复。套壳动作走
    // 套壳开关、其余动作走截图开关、会话源图任一开就藏。
    BOOL hideStatusBar = STHideStatusBarForCaptureBegin(kind);
    UIImage *image = nil;
    if (fn) { @try { image = fn(); } @catch (__unused NSException *e) {} }
    if (hideStatusBar) STHideStatusBarForCaptureEnd();
    return image;
}
static UIImage *STCaptureScreenNow(void) {
    return STCaptureScreenNowForKind(STHideStatusBarKindSession);
}

// 黑图检测：缩小采样算平均亮度与最大值。抓屏失败常返回整幅纯黑，
// 与真实暗色画面区分：纯黑时最大值也接近 0。
static BOOL STImageIsMostlyBlack(UIImage *image) {
    if (!image.CGImage) return YES;
    const size_t w = 32, h = 32;
    uint8_t px[w * h * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs,
                                             kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image.CGImage);
    CGContextRelease(ctx);
    double sum = 0; unsigned maxV = 0;
    for (size_t i = 0; i < w * h; i++) {
        unsigned lum = (px[i*4] * 299u + px[i*4+1] * 587u + px[i*4+2] * 114u) / 1000u;
        sum += lum; if (lum > maxV) maxV = lum;
    }
    return (sum / (w * h)) < 6.0 && maxV < 24;
}

// rect 为窗口坐标（点），boundsSize 为窗口尺寸；按像素比例裁剪并钳制边界。
// 裁图前置声明：方向归一 + IOSurface 物化，再做像素裁切。
static UIImage *STNormalizedScreenImage(UIImage *image, CGSize boundsSize);
static UIImage *STNormalizedContentImage(UIImage *image, CGSize sessionSize,
                                         CGFloat contentRotation);
static UIImage *STCropImage(UIImage *image, CGRect rect, CGSize boundsSize) {
    if (!image.CGImage || boundsSize.width < 1 || boundsSize.height < 1) return nil;
    if (rect.size.width < 1 || rect.size.height < 1) return nil;
    // 源码_3/4 的偏移绘制仍把大图送进 crop renderer，坐标原点受 UIKit
    // 翻转 CTM 与 IOSurface-backed CGImage 影响；先按 session 方向归一，
    // 再物化整图，最后由 CGImageCreateWithImageInRect 做像素坐标裁切。
    // 测试页自绘 bitmap 不经过此截图输入链，因此测试成功不能证明动作键图像正确。
    UIImage *materialized = STNormalizedContentImage(image, boundsSize, 0);
    CGImageRef source = materialized.CGImage;
    if (!source) return nil;
    CGFloat pw = (CGFloat)CGImageGetWidth(source);
    CGFloat ph = (CGFloat)CGImageGetHeight(source);
    if (pw < 1 || ph < 1) return nil;
    CGFloat scaleX = pw / boundsSize.width;
    CGFloat scaleY = ph / boundsSize.height;
    CGRect px = CGRectMake(rect.origin.x * scaleX,
                           rect.origin.y * scaleY,
                           rect.size.width * scaleX,
                           rect.size.height * scaleY);
    CGFloat x0 = ceil(px.origin.x), y0 = ceil(px.origin.y);
    CGFloat x1 = floor(CGRectGetMaxX(px));
    CGFloat y1 = floor(CGRectGetMaxY(px));
    px = CGRectIntersection(CGRectMake(x0, y0, x1 - x0, y1 - y0),
                            CGRectMake(0, 0, pw, ph));
    if (px.size.width < 1 || px.size.height < 1) return nil;
    CGImageRef cropped = CGImageCreateWithImageInRect(source, px);
    if (!cropped) return nil;
    CGFloat cropScale = scaleX;
    UIImage *sub = [UIImage imageWithCGImage:cropped scale:cropScale
                                  orientation:UIImageOrientationUp];
    CGImageRelease(cropped);
    if (!sub.CGImage) return nil;
    if (STImageIsMostlyBlack(sub)) {
        STDiagLog([NSString stringWithFormat:
            @"crop source mostly black rect=%@ bounds=%@ source=%zux%zu px=%@",
            NSStringFromCGRect(rect), NSStringFromCGSize(boundsSize),
            CGImageGetWidth(source), CGImageGetHeight(source),
            NSStringFromCGRect(px)]);
        return nil;
    }
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = cropScale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:sub.size format:fmt];
    UIImage *result = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor whiteColor] setFill];
        CGContextFillRect(ctx.CGContext,
            CGRectMake(0, 0, sub.size.width, sub.size.height));
        [sub drawInRect:CGRectMake(0, 0, sub.size.width, sub.size.height)];
    }];
    if (!result.CGImage || STImageIsMostlyBlack(result)) {
        STDiagLog([NSString stringWithFormat:
            @"crop invalid rect=%@ bounds=%@ source=%zux%zu px=%@ scales=%.3f/%.3f",
            NSStringFromCGRect(rect), NSStringFromCGSize(boundsSize),
            CGImageGetWidth(source), CGImageGetHeight(source),
            NSStringFromCGRect(px), scaleX, scaleY]);
        return nil;
    }
    return result;
}

// 把抓屏图归一化为 boundsSize（点）x 屏幕 scale、方向 Up 的图，
// 保证冻结背景 1:1 对齐、裁剪坐标换算一致（私有抓屏接口可能带旋转/像素尺寸）。
static UIImage *STNormalizedScreenImage(UIImage *image, CGSize boundsSize) {
    if (!image.CGImage || boundsSize.width < 1 || boundsSize.height < 1) return image;
    CGFloat scale = UIScreen.mainScreen.scale;
    CGFloat pw = (CGFloat)CGImageGetWidth(image.CGImage);
    CGFloat ph = (CGFloat)CGImageGetHeight(image.CGImage);
    (void)pw; (void)ph;
    // 不走早返回：抓屏图是 IOSurface 后备，原样保留会让后续裁图子图
    // 在 UIImageView 里显示黑屏；统一重绘成独立位图再裁。
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = scale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:boundsSize format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        // drawInRect 按 imageOrientation 摆正；尺寸不一致时等比填满（居中裁切）。
        CGSize size = image.size;
        CGFloat r = MAX(boundsSize.width / MAX(1, size.width),
                        boundsSize.height / MAX(1, size.height));
        CGSize drawn = CGSizeMake(size.width * r, size.height * r);
        [image drawInRect:CGRectMake((boundsSize.width - drawn.width) / 2,
                                     (boundsSize.height - drawn.height) / 2,
                                     drawn.width, drawn.height)];
    }];
}

// 前台界面方向（内容方向）：桌面竖屏内容横着拿，界面方向仍是
// 竖屏；横屏游戏才是横屏。物理握持方向不决定会话方向——
// 2026-12-30 视频：桌面横拿触发被判横屏、底部条侧着，就是
// 拿物理方向/抓屏图宽高当内容方向的错。SpringBoard 里读
// UIApplication 私有 activeInterfaceOrientation（Clippa 同款，
// 它靠这个 + contentOrientationObserver 跟内容方向），读不到
// 退 scene 界面方向，再读不到返回 Unknown 由调用方兜底。
static UIInterfaceOrientation STForegroundInterfaceOrientation(
    UIWindowScene *scene) {
    UIApplication *app = UIApplication.sharedApplication;
    SEL sel = NSSelectorFromString(@"activeInterfaceOrientation");
    if ([app respondsToSelector:sel]) {
        @try {
            NSInteger value = ((NSInteger (*)(id, SEL))objc_msgSend)(app, sel);
            if (value >= UIInterfaceOrientationPortrait &&
                value <= UIInterfaceOrientationLandscapeLeft)
                return (UIInterfaceOrientation)value;
        } @catch (__unused NSException *e) {}
    }
    UIInterfaceOrientation iface = scene.interfaceOrientation;
    if (iface >= UIInterfaceOrientationPortrait &&
        iface <= UIInterfaceOrientationLandscapeLeft)
        return iface;
    return UIInterfaceOrientationUnknown;
}

// 内容方向 → 会话旋转角（竖屏窗口坐标，正角顺时针）：
// 界面 LandscapeRight（灵动岛在左）内容顶朝竖屏右侧，+90°；
// LandscapeLeft（灵动岛在右）内容顶朝竖屏左侧，-90°；
// 竖屏/倒置/未知 0（倒置内容 iPhone 上极少见，按竖屏处理）。
static CGFloat STContentRotation(UIInterfaceOrientation iface) {
    if (iface == UIInterfaceOrientationLandscapeRight) return M_PI_2;
    if (iface == UIInterfaceOrientationLandscapeLeft) return -M_PI_2;
    return 0;
}

static UIInterfaceOrientationMask STOrientationMask(UIInterfaceOrientation iface) {
    switch (iface) {
        case UIInterfaceOrientationPortraitUpsideDown:
            return UIInterfaceOrientationMaskPortraitUpsideDown;
        case UIInterfaceOrientationLandscapeLeft:
            return UIInterfaceOrientationMaskLandscapeLeft;
        case UIInterfaceOrientationLandscapeRight:
            return UIInterfaceOrientationMaskLandscapeRight;
        default:
            return UIInterfaceOrientationMaskPortrait;
    }
}

// StayShot 式：窗口挂 scene、根 VC 声明方向，优先让 UIKit
// 转窗口；只有系统没把窗口转到内容方向时（bounds 横竖与
// 内容不一致），才用手动旋转角兜底，免方向符号再判反。
static CGFloat STManualViewerRotation(UIInterfaceOrientation iface,
                                      CGSize windowSize) {
    BOOL contentLandscape =
        iface == UIInterfaceOrientationLandscapeLeft ||
        iface == UIInterfaceOrientationLandscapeRight;
    BOOL windowLandscape = windowSize.width > windowSize.height;
    return contentLandscape == windowLandscape
        ? 0 : STContentRotation(iface);
}

// iOS 16+ 向 scene 请求几何方向（StayShot 同类做法）；
// iOS 15 靠根 VC 的 supported/preferred 声明，系统不转时
// 上面的手动角兜底。私有/新 API 全走 respondsToSelector。
static void STRequestSceneOrientation(UIWindow *window,
                                      UIInterfaceOrientation iface) {
    UIViewController *root = window.rootViewController;
    SEL updateSel = NSSelectorFromString(
        @"setNeedsUpdateOfSupportedInterfaceOrientations");
    if ([root respondsToSelector:updateSel])
        ((void (*)(id, SEL))objc_msgSend)(root, updateSel);
    UIWindowScene *scene = window.windowScene;
    Class prefClass = NSClassFromString(
        @"UIWindowSceneGeometryPreferencesIOS");
    SEL initSel = NSSelectorFromString(@"initWithInterfaceOrientations:");
    SEL requestSel = NSSelectorFromString(
        @"requestGeometryUpdateWithPreferences:errorHandler:");
    if (!scene || !prefClass ||
        ![prefClass instancesRespondToSelector:initSel] ||
        ![scene respondsToSelector:requestSel])
        return;
    @try {
        id prefs = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(
            [prefClass alloc], initSel,
            (NSUInteger)STOrientationMask(iface));
        ((void (*)(id, SEL, id, id))objc_msgSend)(
            scene, requestSel, prefs, nil);
    } @catch (__unused NSException *e) {}
}

// 抓屏图归一化到内容方向：_UICreateScreenUIImageWithRotation
// 按物理握持旋转出图，桌面横拿时图是横屏尺寸、内容侧躺；
// 直接 aspect-fill 进竖屏会话会裁掉左右。图与会话横竖不一致
// 时先把整图旋回内容方向再归一化。旋转符号：内容横屏时
// 旋 -内容角；内容竖屏时灵动岛在左（设备 LandscapeLeft /
// 图 orientation Left）旋 +90°、在右旋 -90°——物理方向只
// 用来定这一符号（竖屏界面本身不含左右信息），不决定
// 会话横竖。
static UIImage *STNormalizedContentImage(UIImage *image,
                                         CGSize sessionSize,
                                         CGFloat contentRotation) {
    if (!image.CGImage) return image;
    BOOL imageLandscape = image.size.width > image.size.height;
    BOOL sessionLandscape = sessionSize.width > sessionSize.height;
    if (imageLandscape == sessionLandscape ||
        image.size.width == image.size.height)
        return STNormalizedScreenImage(image, sessionSize);
    CGFloat sign;
    if (contentRotation != 0) {
        sign = -contentRotation;
    } else if (UIDevice.currentDevice.orientation ==
                   UIDeviceOrientationLandscapeRight ||
               image.imageOrientation == UIImageOrientationRight) {
        sign = -M_PI_2;
    } else {
        sign = M_PI_2;
    }
    CGFloat scale = UIScreen.mainScreen.scale;
    UIGraphicsImageRendererFormat *fmt =
        [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = scale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:sessionSize
                                               format:fmt];
    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGContextTranslateCTM(cg, sessionSize.width / 2,
                              sessionSize.height / 2);
        CGContextRotateCTM(cg, sign);
        // 旋转后画布有效尺寸宽高互换，图 aspect-fill 进互换尺寸。
        CGSize swapped = CGSizeMake(sessionSize.height, sessionSize.width);
        CGSize size = image.size;
        CGFloat r = MAX(swapped.width / MAX(1, size.width),
                        swapped.height / MAX(1, size.height));
        CGSize drawn = CGSizeMake(size.width * r, size.height * r);
        [image drawInRect:CGRectMake(-drawn.width / 2, -drawn.height / 2,
                                     drawn.width, drawn.height)];
    }];
}

// 抓屏图方向已正、宽高比与会话一致时原样用，不整屏重绘：
// 旧版每次触发主线程把整屏图（约 1179x2556）重绘成独立
// 位图才上屏，标准模式背景还根本不显示——这是触发比
// Snapper 慢一截的最大单项。裁图时 STCropImage 本就把
// 裁下部分重绘成独立位图（IOSurface 子图黑屏问题在裁图
// 层已解决），整屏预重绘纯浪费。方向/比例不一致（横拿
// 旋转图等）才走归一化重绘摆正。
static BOOL STImageMatchesSession(UIImage *image, CGSize sessionSize) {
    if (!image.CGImage || image.imageOrientation != UIImageOrientationUp)
        return NO;
    CGFloat pw = (CGFloat)CGImageGetWidth(image.CGImage);
    CGFloat ph = (CGFloat)CGImageGetHeight(image.CGImage);
    if (pw < 1 || ph < 1 || sessionSize.width < 1 ||
        sessionSize.height < 1)
        return NO;
    CGFloat imageAspect = pw / ph;
    CGFloat sessionAspect = sessionSize.width / sessionSize.height;
    return fabs(imageAspect - sessionAspect) / sessionAspect < 0.01;
}
static UIImage *STSessionDisplayImage(UIImage *image, CGSize sessionSize,
                                      CGFloat contentRotation) {
    if (STImageMatchesSession(image, sessionSize)) return image;
    return STNormalizedContentImage(image, sessionSize, contentRotation);
}
// 动作时重抓裁图：同理能直裁就不先整屏归一化重绘。
static UIImage *STCropScreenImage(UIImage *shot, CGRect rect,
                                  CGSize boundsSize, CGFloat rotation) {
    if (!shot.CGImage) return nil;
    UIImage *use = STImageMatchesSession(shot, boundsSize)
        ? shot
        : STNormalizedContentImage(shot, boundsSize, rotation);
    return STCropImage(use, rect, boundsSize);
}

static NSLock *STAssetLoadLock(void);
// ------------------------------------------------ 区域录屏
// 拉选区后点动作「录屏」：退出框选，自抓帧只裁选区逐帧写
// H.264（30fps 目标、真实时间戳，抓帧跟不上自动降帧不加速），
// 全屏原图不落盘。点按跟随「启用录屏套壳」开关：开则套区域
// 已选套壳（未选区域回退全屏选定，同区域套壳口径）；长按录屏
// 键强制套壳。套壳逐帧 STCompositeRegion/长截图素材区域合成，
// 壳图+quad 开录前读一次缓存，透明角落视频黑底。无音频
// （自抓帧无系统音轨；要原声走系统录屏+录屏套壳）。停止钮
// 悬浮胶囊可拖、抓屏排除不进画面，点按停止保存到「截屏工具」
// 相簿 qylp-n.mp4。锁屏/切后台自动停止保存已录部分。
@interface STRegionRecorder : NSObject
+ (instancetype)shared;
@property(nonatomic, readonly) BOOL recording;
- (BOOL)startWithRect:(CGRect)rect boundsSize:(CGSize)boundsSize
             rotation:(CGFloat)rotation framed:(BOOL)framed
           completion:(void (^)(BOOL success, NSString *message))completion;
@end
@implementation STRegionRecorder {
    CGRect _rect;
    CGSize _boundsSize;
    CGFloat _rotation;
    BOOL _framed;
    UIImage *_overlay;
    STQuad _quad;
    NSString *_frameID;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_input;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    NSURL *_outputURL;
    NSTimer *_timer;
    NSDate *_startDate;
    NSUInteger _frames;
    BOOL _stopping;
    UIWindow *_pillWindow;
    UIButton *_pillButton;
    void (^_completion)(BOOL, NSString *);
}
+ (instancetype)shared {
    static STRegionRecorder *recorder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ recorder = [STRegionRecorder new]; });
    return recorder;
}
- (BOOL)recording { return _writer != nil; }
- (UIImage *)captureRegionImage {
    UIImage *shot = STCaptureScreenNow();
    if (!shot.CGImage) return nil;
    UIImage *crop = STCropScreenImage(shot, _rect, _boundsSize, _rotation);
    if (!crop.CGImage || !_framed) return crop;
    STScrollshotLayout layout;
    BOOL isScrollshot = _overlay &&
        STScrollshotLayoutForIdentifier(_frameID,
            CGSizeMake(CGImageGetWidth(_overlay.CGImage),
                       CGImageGetHeight(_overlay.CGImage)), &layout);
    UIImage *out = isScrollshot
        ? STCompositeScrollshot(crop, _overlay, _quad, YES, layout)
        : STCompositeRegion(crop, _overlay, _quad);
    return out.CGImage ? out : nil;
}
- (BOOL)startWithRect:(CGRect)rect boundsSize:(CGSize)boundsSize
             rotation:(CGFloat)rotation framed:(BOOL)framed
           completion:(void (^)(BOOL, NSString *))completion {
    if (_writer) return NO;
    _rect = rect; _boundsSize = boundsSize; _rotation = rotation;
    _framed = framed; _completion = [completion copy];
    _overlay = nil; _frameID = nil; _frames = 0; _stopping = NO;
    if (_framed) {
        NSError *error = nil;
        STActiveFrame *frame = [STActiveFrame openRegionWithError:&error];
        if (!frame && error.code == ENOENT) {
            STSetSelectedFrame(ST_BUILTIN_ID, NULL);
            frame = [STActiveFrame openRegionWithError:&error];
        }
        UIImage *overlay = nil;
        STQuad quad;
        BOOL read = NO;
        if (frame) {
            [STAssetLoadLock() lock];
            read = [frame readOverlayImage:&overlay quad:&quad];
            [STAssetLoadLock() unlock];
        }
        if (!read || !overlay.CGImage) {
            if (_completion) _completion(NO, @"套壳失败：素材不可用");
            _completion = nil;
            return NO;
        }
        _overlay = overlay; _quad = quad; _frameID = frame.identifier;
    }
    UIImage *first = [self captureRegionImage];
    if (!first.CGImage) {
        if (_completion) _completion(NO, @"区域录屏启动失败，请重试");
        _completion = nil;
        return NO;
    }
    // H.264 宽高须偶数：奇数边裁 1px。
    size_t width = CGImageGetWidth(first.CGImage) & ~(size_t)1;
    size_t height = CGImageGetHeight(first.CGImage) & ~(size_t)1;
    if (width < 16 || height < 16) {
        if (_completion) _completion(NO, @"选区太小，无法录屏");
        _completion = nil;
        return NO;
    }
    NSString *name = [NSString stringWithFormat:@"st-region-%@.mp4",
        NSUUID.UUID.UUIDString];
    _outputURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    NSError *error = nil;
    _writer = [AVAssetWriter assetWriterWithURL:_outputURL
                                       fileType:AVFileTypeMPEG4 error:&error];
    if (!_writer) {
        if (_completion) _completion(NO, @"区域录屏启动失败，请重试");
        _completion = nil; _outputURL = nil;
        return NO;
    }
    CGFloat pixels = (CGFloat)width * (CGFloat)height;
    NSInteger bitrate = (NSInteger)MAX(2000000.0,
        MIN(20000000.0, pixels * 30.0 * 0.12));
    NSDictionary *settings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(width),
        AVVideoHeightKey: @(height),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bitrate),
            AVVideoExpectedSourceFrameRateKey: @30,
            AVVideoMaxKeyFrameIntervalKey: @60,
        },
    };
    _input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                outputSettings:settings];
    _input.expectsMediaDataInRealTime = YES;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(width),
        (id)kCVPixelBufferHeightKey: @(height),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    _adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:_input
                                   sourcePixelBufferAttributes:attrs];
    if (![_writer canAddInput:_input]) {
        if (_completion) _completion(NO, @"区域录屏启动失败，请重试");
        _completion = nil; _writer = nil; _input = nil; _adaptor = nil;
        _outputURL = nil;
        return NO;
    }
    [_writer addInput:_input];
    if (![_writer startWriting]) {
        if (_completion) _completion(NO, @"区域录屏启动失败，请重试");
        _completion = nil; _writer = nil; _input = nil; _adaptor = nil;
        _outputURL = nil;
        return NO;
    }
    [_writer startSessionAtSourceTime:kCMTimeZero];
    _startDate = [NSDate date];
    [self appendImage:first];
    [self showPill];
    _timer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 30.0
                                              target:self
                                            selector:@selector(tick)
                                            userInfo:nil repeats:YES];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(stopAndSave)
            name:UIApplicationWillResignActiveNotification object:nil];
    return YES;
}
- (void)appendImage:(UIImage *)image {
    if (!_writer || _writer.status != AVAssetWriterStatusWriting ||
        !_input.readyForMoreMediaData || !image.CGImage) return;
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferPoolRef pool = _adaptor.pixelBufferPool;
    if (!pool ||
        CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &buffer) != kCVReturnSuccess ||
        !buffer) return;
    size_t width = CVPixelBufferGetWidth(buffer);
    size_t height = CVPixelBufferGetHeight(buffer);
    CVPixelBufferLockBaseAddress(buffer, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        CVPixelBufferGetBaseAddress(buffer), width, height, 8,
        CVPixelBufferGetBytesPerRow(buffer), cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    if (ctx) {
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
        CGContextTranslateCTM(ctx, 0, height);
        CGContextScaleCTM(ctx, 1, -1);
        CGContextDrawImage(ctx, CGRectMake(0, 0, width, height),
                           image.CGImage);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    NSTimeInterval elapsed = -[_startDate timeIntervalSinceNow];
    CMTime pts = CMTimeMakeWithSeconds(MAX(0, elapsed), 600);
    if ([_adaptor appendPixelBuffer:buffer withPresentationTime:pts])
        _frames++;
    CVPixelBufferRelease(buffer);
}
- (void)tick {
    if (_stopping || !_writer) return;
    NSTimeInterval elapsed = -[_startDate timeIntervalSinceNow];
    NSInteger total = (NSInteger)elapsed;
    [_pillButton setTitle:[NSString stringWithFormat:@"■ 停止 %02ld:%02ld",
        (long)(total / 60), (long)(total % 60)]
                 forState:UIControlStateNormal];
    UIImage *image = [self captureRegionImage];
    if (image) [self appendImage:image];
    if (_writer.status == AVAssetWriterStatusFailed) [self stopAndSave];
}
- (void)showPill {
    UIWindowScene *scene = nil;
    for (UIScene *candidate in
             UIApplication.sharedApplication.connectedScenes) {
        if ([candidate isKindOfClass:UIWindowScene.class] &&
            candidate.activationState ==
                UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)candidate;
            break;
        }
    }
    CGRect screen = UIScreen.mainScreen.bounds;
    _pillWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                        : [[UIWindow alloc] initWithFrame:screen];
    _pillWindow.frame = screen;
    _pillWindow.windowLevel = UIWindowLevelAlert + 21000;
    _pillWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    root.view.frame = screen;
    _pillWindow.rootViewController = root;
    _pillButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _pillButton.frame = CGRectMake((screen.size.width - 128) / 2,
                                   screen.size.height - 120, 128, 44);
    _pillButton.backgroundColor =
        [UIColor.systemRedColor colorWithAlphaComponent:0.92];
    _pillButton.layer.cornerRadius = 22;
    _pillButton.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_pillButton setTitle:@"■ 停止 00:00" forState:UIControlStateNormal];
    [_pillButton setTitleColor:UIColor.whiteColor
                      forState:UIControlStateNormal];
    [_pillButton addTarget:self action:@selector(stopAndSave)
          forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(pillDragged:)];
    [_pillButton addGestureRecognizer:pan];
    [root.view addSubview:_pillButton];
    // 停止钮抓屏排除：选区盖住它也不进视频。
    STExcludeFromSnapshotRecursive(_pillWindow);
    _pillWindow.hidden = NO;
}
- (void)pillDragged:(UIPanGestureRecognizer *)gesture {
    CGPoint delta = [gesture translationInView:_pillWindow];
    CGPoint center = _pillButton.center;
    center.x += delta.x; center.y += delta.y;
    CGRect screen = _pillWindow.bounds;
    center.x = MAX(64, MIN(screen.size.width - 64, center.x));
    center.y = MAX(40, MIN(screen.size.height - 40, center.y));
    _pillButton.center = center;
    [gesture setTranslation:CGPointZero inView:_pillWindow];
}
- (void)stopAndSave {
    if (!_writer || _stopping) return;
    _stopping = YES;
    [_timer invalidate]; _timer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _pillWindow.hidden = YES;
    _pillWindow = nil; _pillButton = nil;
    AVAssetWriter *writer = _writer;
    AVAssetWriterInput *input = _input;
    NSURL *url = _outputURL;
    NSUInteger frames = _frames;
    void (^completion)(BOOL, NSString *) = _completion;
    _writer = nil; _input = nil; _adaptor = nil; _outputURL = nil;
    _completion = nil; _overlay = nil;
    if (frames < 2 || writer.status != AVAssetWriterStatusWriting) {
        [writer cancelWriting];
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        if (completion) completion(NO, @"录制太短，未保存");
        return;
    }
    [input markAsFinished];
    [writer finishWritingWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (writer.status != AVAssetWriterStatusCompleted) {
                [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                if (completion) completion(NO, @"区域录屏保存失败，请重试");
                return;
            }
            STSaveVideoToAlbum(url, @"qylp", ^(BOOL success, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSFileManager defaultManager] removeItemAtURL:url
                                                              error:nil];
                    if (completion)
                        completion(success, success
                            ? @"区域录屏已保存到照片"
                            : @"区域录屏保存失败，请重试");
                });
            });
        });
    }];
}
@end

static void STStoreSelection(CGRect rect) {
    if (rect.size.width < STMinSelection || rect.size.height < STMinSelection) return;
    [[NSUserDefaults standardUserDefaults] setObject:NSStringFromCGRect(rect)
                                              forKey:STLastRectKey];
}

// 横屏会话弹窗：窗口恒竖屏坐标，系统弹窗默认竖着弹，在横屏
// 游戏里就是侧着的（2026-12-30 照片：不支持此界面弹窗与底部条
// 垂直）。仍用真系统 UIAlertController，只把弹窗视图按会话
// 旋转角转正（观看者方向，顺/逆横屏自动
// 对应）；布局时每次重套，防呈现动画/系统布局把 transform
// 重置回竖屏。actionSheet 原本贴竖屏底边，转正后改居中，
// 免得转完甩到侧边；宽度超横屏高（竖屏宽）时等比缩进屏内。
@interface STSessionAlertController : UIAlertController
@property(nonatomic) CGFloat sessionRotation;
@end
@implementation STSessionAlertController
- (void)setSessionRotation:(CGFloat)sessionRotation {
    _sessionRotation = sessionRotation;
    if (self.isViewLoaded) [self applySessionRotation];
}
- (void)applySessionRotation {
    if (!self.view.superview) return;
    if (_sessionRotation == 0) { // 中途转回竖屏：清掉旧旋转
        self.view.transform = CGAffineTransformIdentity;
        return;
    }
    UIView *host = self.view.superview;
    if (self.preferredStyle == UIAlertControllerStyleActionSheet)
        self.view.center = CGPointMake(CGRectGetMidX(host.bounds),
                                       CGRectGetMidY(host.bounds));
    CGFloat scale = 1;
    if (self.view.bounds.size.width > host.bounds.size.width - 16 &&
        self.view.bounds.size.width > 0)
        scale = (host.bounds.size.width - 16) / self.view.bounds.size.width;
    if (self.view.bounds.size.height * scale > host.bounds.size.height - 16 &&
        self.view.bounds.size.height > 0)
        scale = (host.bounds.size.height - 16) / self.view.bounds.size.height;
    self.view.transform = CGAffineTransformScale(
        CGAffineTransformMakeRotation(_sessionRotation), scale, scale);
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    [self applySessionRotation];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self applySessionRotation];
}
@end

// ------------------------------------------------ 穿透容器 / 窗口

// hitTest 只返回子视图命中的结果，自身不吃触摸。
@interface STPassthroughView : UIView
@end
@implementation STPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

// StayShot 式根 VC：只声明当前前台界面这一个方向，
// shouldAutorotate=NO，旋转交给 UIKit/scene，不再靠
// 手动 transform 定顺逆（手动角只在系统没转时兜底）。
@interface STSnapRootViewController : UIViewController
@property(nonatomic) UIInterfaceOrientation desiredInterfaceOrientation;
@end
@implementation STSnapRootViewController
- (instancetype)init {
    if ((self = [super init]))
        _desiredInterfaceOrientation = UIInterfaceOrientationPortrait;
    return self;
}
- (void)loadView {
    STPassthroughView *view = [[STPassthroughView alloc]
        initWithFrame:UIScreen.mainScreen.bounds];
    view.backgroundColor = UIColor.clearColor;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    self.view = view;
}
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return STOrientationMask(_desiredInterfaceOrientation);
}
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return _desiredInterfaceOrientation;
}
@end

// 全屏翻译覆盖层：整屏拦截触摸，滑动/点按绝不穿透到下层 App
// （下层一滚，译文段就与原文错位，还能点进别的页面）。
// hitTest 框内必有结果（子控件优先，否则自身），触摸全吞。
@interface STTranslateOverlayView : UIView
@end
@implementation STTranslateOverlayView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!CGRectContainsPoint(self.bounds, point)) return nil;
    return [super hitTest:point withEvent:event] ?: self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
@end

@class STSnapPinView;
@interface STSnapWindow : UIWindow
@property(nonatomic) BOOL cropActive;
@property(nonatomic) BOOL panelActive;
@property(nonatomic, weak) UIView *pinContainer;
@property(nonatomic, weak) UIView *cropView;
@property(nonatomic, weak) UIView *panelView;
@end
@implementation STSnapWindow
- (BOOL)_canAffectStatusBarAppearance { return NO; }
// 框选/面板期间触摸必须全部被本窗口消费，绝不漏到下层 App：
// hitTest 直接落到框选层/面板（其子控件优先），不依赖 passthrough 容器判定。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!CGRectContainsPoint(self.bounds, point)) return nil;
    // 呈现中的 sheet/alert 优先：否则触摸被面板/框选层劫持，弹窗点不动。
    if (self.rootViewController.presentedViewController)
        return [super hitTest:point withEvent:event];
    if (self.panelActive && self.panelView) {
        CGPoint p = [self convertPoint:point toView:self.panelView];
        return [self.panelView hitTest:p withEvent:event] ?: self.panelView;
    }
    if (self.cropActive && self.cropView) {
        CGPoint p = [self convertPoint:point toView:self.cropView];
        return [self.cropView hitTest:p withEvent:event] ?: self.cropView;
    }
    return [super hitTest:point withEvent:event];
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (!CGRectContainsPoint(self.bounds, point)) return NO;
    if (self.cropActive || self.panelActive) return YES;
    if (self.rootViewController.presentedViewController) return YES;
    for (UIView *pin in self.pinContainer.subviews) {
        if (!pin.hidden && pin.alpha > 0.01 && CGRectContainsPoint(pin.frame, point))
            return YES;
    }
    return NO; // 其余区域穿透到下面的 App
}
@end

// ------------------------------------------------ 贴图视图（声明）

@interface STSnapPinView : UIView
@property(nonatomic, strong, readonly) UIImage *image;
// 显示图（长图贴图套壳预览）：仅显示层，动作仍用 image 原图；
// nil 时显示 image。壳外透明，不填黑底。
@property(nonatomic, strong, nullable) UIImage *displayImage;
@property(nonatomic) BOOL shadowOn;
// 左上角标（如长图的「长」）：仅贴图显示层，保存/复制的原图不带角标。
@property(nonatomic, copy, nullable) NSString *badgeText;
@property(nonatomic, copy) void (^onAction)(NSInteger action, STSnapPinView *pin);
@property(nonatomic, copy) void (^onFling)(STSnapPinView *pin, CGPoint velocity);
- (instancetype)initWithImage:(UIImage *)image frame:(CGRect)frame;
@end

// ------------------------------------------------ 框选层（声明）

@interface STCropView : UIView
@property(nonatomic, readonly) CGRect selectionRect;
@property(nonatomic, readonly) BOOL hasSelection;
@property(nonatomic, copy) void (^onConfirm)(CGRect rect);
@property(nonatomic, copy) void (^onAction)(NSInteger action, CGRect rect);
@property(nonatomic, copy) void (^onCancel)(void);
// chrome 相对会话内容的旋转角（0/±π/2/π）：会话中途转手机时
// 底部条/动作卡片转到观看者方向，选区/冻结图不动跟内容对齐。
@property(nonatomic) CGFloat chromeRotation;
- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image
                         mode:(STSnapMode)mode instant:(BOOL)instant;
- (void)presentAnimated;
// 常驻预建（照 Snapper cropOverlay 复用）：空闲时预先建好整棵
// 框选层（含底部条+动作卡片+图标解析），触发只挂载上屏。
- (void)prebuildActionBar;
- (void)adoptImage:(UIImage *)image mode:(STSnapMode)mode
           instant:(BOOL)instant;
- (void)applyAppearance;
// 历史/OCR 面板打开时隐藏底部常驻条，面板关闭后恢复。
- (void)setBottomBarHidden:(BOOL)hidden;
// 底部截图键抓屏前按「截图仅保留选区框」藏卡：动作卡片/
// 底部按键物理隐藏+抓屏排除双保险，选区框（压暗/边框/
// 手柄）照常入镜；失败留在会话时 restore 恢复原显隐。
- (void)prepareScreenshotKeepFrameOnly;
- (void)restoreScreenshotChrome;
// 后台预生成当前炫光档位各图标 24 相位图进缓存（防重复，主线程只取快照）。
- (void)prewarmGlowPhases;
@end

// ------------------------------------------------ 框选层实现

@implementation STCropView {
    UIImage *_image;
    STSnapMode _mode;
    BOOL _instant;
    CGRect _sel;
    BOOL _hasSel;
    CGRect _dragRect;
    CGPoint _dragStart;
    STDragEdge _edge;
    BOOL _dragging;
    BOOL _touchInside;
    BOOL _hasSelBefore;
    BOOL _ignoreTouch;
    NSUInteger _snapMask;
    NSTimeInterval _lastTapTime;
    CGPoint _lastTapPoint;
    dispatch_block_t _pendingTap;
    UIImageView *_bg;
    CAShapeLayer *_dim, *_borderDark, *_border, *_handles, *_handlesCore, *_guides, *_branch;
    CAShapeLayer *_borderGlow, *_handlesGlow; // 发光辉光层（框色，设置开关）
    UIView *_bar;                     // 动作卡片（顶行尺寸/历史/关闭 + 工具行）
    UIView *_cardClip;                // 卡片内裁剪层（圆角裁剪，_bar 本身留阴影）
    UILabel *_cardSizeLabel;          // 顶行左：选区像素尺寸（实时）
    UIButton *_cardHistoryButton;     // 顶行右：历史（设置开关控制）
    UIButton *_cardCloseButton;       // 顶行右：关闭 ✕（设置开关控制）
    UIView *_cardDivider;
    UIScrollView *_barScroll;
    NSUInteger _barButtonCount;       // 工具行按键数（不含顶行历史/关闭）
    UIView *_bottomBar;               // 底部常驻功能条（标准/冻结）
    NSUInteger _bottomBarButtonCount; // 实际显示的底部键数（设置开关后 1..6）
    BOOL _bottomBarPanelHidden;
    BOOL _bottomBarYielded;      // 选区贴近/动作卡片压进底部区域时底部条淡出让位
    BOOL _shotKeepFrameOnly; // 截图仅保留选区框藏卡中（布局/让位不许把卡显回来）
    BOOL _barHiddenBeforeShot, _bottomHiddenBeforeShot; // 藏卡前原显隐，失败恢复用
    BOOL _glowPrewarmInFlight;   // 炫光相位预生成防重复
    CADisplayLink *_buttonGlowLink;   // 按键文字炫彩发光流动动画（会话结束停）
    CGFloat _buttonGlowPhase;
    BOOL _buttonGlowOn;
    NSInteger _buttonGlowTier; // 九档炫光（0 关，见 STShared）
    UIColor *_buttonIconCustomColor; // 自定义图标色（炫光开时被覆盖，关后恢复）
    BOOL _urlLongPressFired; // URL 长按已触发，吞掉随后松手的点按
    NSInteger _selectionStyle; // 选区框样式（applyAppearance 刷新，见 STShared）
    CGFloat _buttonIconScale;  // 图标缩放缓存（applyAppearance 刷新，布局不读偏好）
    NSInteger _buttonDisplayMode; // 0 纯图标 1 纯文字 2 图标+文字（同上）
    BOOL _selectionGlow;       // 选区发光缓存（同上，updateLayers 每帧用）
    CGFloat _chromeRotation;   // 底部条/动作卡片相对内容的旋转角
    NSInteger _lastCardPxW, _lastCardPxH; // 尺寸标签缓存（拖动每帧免格式化）
    CGRect _lastBottomFootprint;          // 底部条布局缓存签名
    CGFloat _lastBottomScale;
    BOOL _lastBottomYielded, _lastBottomPanelHidden;
    CGFloat _lastBarContentW, _lastBarContentScale; // 动作卡片内容布局缓存
    NSInteger _lastBarDisplayMode;
    CGRect _lastMovedSel; // 上次已上屏的拖动选区（重复 move 去重）
}

- (CGRect)selectionRect { return _hasSel ? _sel : CGRectZero; }
- (BOOL)hasSelection { return _hasSel; }
- (CGFloat)chromeRotation { return _chromeRotation; }
- (void)setChromeRotation:(CGFloat)chromeRotation {
    if (fabs(chromeRotation - _chromeRotation) < 0.001) return;
    _chromeRotation = chromeRotation;
    [self layoutBottomBar];
    [self layoutBarAnimated:NO];
}
// chrome 是否横置（±90°）：观看者宽高与会话坐标互换。
- (BOOL)chromeSideways { return fabs(fabs(_chromeRotation) - M_PI_2) < 0.01; }
// 观看者右/下方向在会话坐标中的单位向量（chrome 旋转角映射）。
- (CGPoint)viewerRightVector {
    CGFloat c = cos(_chromeRotation), sn = sin(_chromeRotation);
    return CGPointMake(c, sn);
}
- (CGPoint)viewerDownVector {
    CGFloat c = cos(_chromeRotation), sn = sin(_chromeRotation);
    return CGPointMake(-sn, c);
}
// 动作卡片在会话坐标中的占位 rect（旋转后宽高互换），
// 让位/触摸判定用它，不用 transform 下未定义的 frame。
- (CGRect)barFootprintRect {
    if (!_bar) return CGRectNull;
    CGSize size = _bar.bounds.size;
    if ([self chromeSideways]) size = CGSizeMake(size.height, size.width);
    return CGRectMake(_bar.center.x - size.width / 2,
                      _bar.center.y - size.height / 2,
                      size.width, size.height);
}

- (instancetype)initWithFrame:(CGRect)frame image:(UIImage *)image
                         mode:(STSnapMode)mode instant:(BOOL)instant {
    if ((self = [super initWithFrame:frame])) {
        self.hidden = NO;
    _image = image; _mode = mode; _instant = instant;
        _buttonIconScale = STButtonIconScale(); _buttonDisplayMode = STButtonDisplayMode(); _selectionGlow = YES;
        // alpha 0.01 的底色保证合成器把触摸路由给本窗口（run #268 经验）；
        // 触发后整屏先压暗（见 updateLayers），触摸层保留不回归。
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.01];
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        // 标准模式无背景（看实时画面）；冻结/即时定格传入截图。
        _bg = [[UIImageView alloc] initWithImage:image];
        _bg.frame = self.bounds;
        _bg.contentMode = UIViewContentModeScaleToFill; // sessionImage 已归一化为窗口尺寸
        _bg.userInteractionEnabled = NO;
        _bg.hidden = (mode == STSnapStandard);
        _bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_bg];

        _dim = [CAShapeLayer layer];
        _dim.fillRule = kCAFillRuleEvenOdd;
        _dim.fillColor = [UIColor colorWithWhite:0 alpha:0.35].CGColor;
        _lastBottomFootprint = CGRectNull;
        [self.layer addSublayer:_dim];

        _guides = [CAShapeLayer layer];
        _guides.strokeColor = UIColor.clearColor.CGColor; // 框色由 applyAppearance 设置
        _guides.lineWidth = 0.5;
        _guides.hidden = YES;
        [self.layer addSublayer:_guides];

        _borderDark = [CAShapeLayer layer];
        _borderDark.fillColor = UIColor.clearColor.CGColor;
        _borderDark.strokeColor = [UIColor colorWithWhite:0 alpha:0.4].CGColor;
        _borderDark.lineWidth = 2.0; // 选区框整体细约 1/3（发光时不显粗）
        [self.layer addSublayer:_borderDark];

        // 发光层在边框/圆点之下：同路径宽描边 + shadow 辉光，颜色跟随框色，
        // applyAppearance 按设置开关显隐。shadowPath 随 updateLayers 同步。
        _borderGlow = [CAShapeLayer layer];
        _borderGlow.fillColor = UIColor.clearColor.CGColor;
        _borderGlow.lineWidth = 3.3;
        _borderGlow.shadowOffset = CGSizeZero;
        _borderGlow.shadowRadius = 4.5;
        _borderGlow.shadowOpacity = 0.95;
        [self.layer addSublayer:_borderGlow];

        _handlesGlow = [CAShapeLayer layer];
        _handlesGlow.fillColor = UIColor.clearColor.CGColor;
        _handlesGlow.lineWidth = 2.7;
        _handlesGlow.shadowOffset = CGSizeZero;
        _handlesGlow.shadowRadius = 4.0;
        _handlesGlow.shadowOpacity = 0.95;
        [self.layer addSublayer:_handlesGlow];

        _border = [CAShapeLayer layer];
        _border.fillColor = UIColor.clearColor.CGColor;
        _border.strokeColor = UIColor.clearColor.CGColor; // 框色由 applyAppearance 设置
        _border.lineWidth = 1.0;
        [self.layer addSublayer:_border];

        _handles = [CAShapeLayer layer];
        _handles.fillColor = UIColor.clearColor.CGColor; // 实体框色小圆点，applyAppearance 设置
        _handles.strokeColor = UIColor.clearColor.CGColor;
        _handles.lineWidth = 0;
        [self.layer addSublayer:_handles];

        _handlesCore = [CAShapeLayer layer]; // 圆点中心小白点
        _handlesCore.fillColor = UIColor.whiteColor.CGColor;
        _handlesCore.strokeColor = UIColor.clearColor.CGColor;
        _handlesCore.lineWidth = 0;
        [self.layer addSublayer:_handlesCore];

        _branch = [CAShapeLayer layer];
        _branch.fillColor = UIColor.clearColor.CGColor; // 卡片式不再画分支线，保留图层兼容旧路径
        _branch.strokeColor = UIColor.clearColor.CGColor;
        _branch.lineWidth = 1.5;
        _branch.hidden = YES;
        [self.layer addSublayer:_branch];

        // 动作卡片首帧不显示（无选区）：建卡约 14 键+图标解析
        // 不堵触发首帧，presentAnimated 后下一 runloop 再建
        // （showBar 兜底同步建）。底部条首帧要显示，照常建。
        [self buildBottomBar];
        [self applyAppearance];

        // 每次触发都重新框选：不恢复上次选区位置。初始无选区，
        // 底部常驻条先出现，任意位置拖动拉新框，松手定框后动作条才出现。
        // 三模式都不预置/恢复上次选区（用户要求，覆盖 Snapper keepRect）。
        _hasSel = NO;
        _sel = CGRectZero;
        [self updateLayers];
        [self layoutBarAnimated:NO];
    }
    return self;
}

// 动作卡片（参考样式）：圆角大卡片，顶行左选区像素尺寸、右历史+关闭✕，
// 分割线下图标+文字工具行（超出宽度横向滚动）。历史/关闭从工具行移到顶行，
// 仍受设置「动作条按键选择」开关控制；工具行按设置顺序显示其余按键。
static const CGFloat STCardHeaderH = 44.0;
static const CGFloat STCardToolsH = 62.0;
static const CGFloat STCardButtonW = 54.0;
// 背景圆弧钳制：半径超过短边一半时连续圆角上下弧交叉，
// 两头挤成尖眼形（底部条高 56、圆弧 36 真机实测）。
// 按各条实际尺寸钳到短边一半：动作卡片高 107 仍可真 36，
// 底部条 36 时按 28 成标准胶囊端，不再尖头。
static CGFloat STClampedBarCornerRadius(CGFloat radius, CGSize size) {
    CGFloat limit = MIN(size.width, size.height) / 2.0;
    return limit > 0 ? MIN(radius, limit) : radius;
}

// 按显示模式排按键内图标/文字：纯图标只显图标居中，纯文字只显
// 文字居中（字号共用图标大小缩放，基准 16pt），图标+文字旧布局
// （图标上、文字下，文字 11pt 同缩放）。header 历史/关闭走单独排版。
- (void)layoutButtonContent:(UIButton *)btn width:(CGFloat)bw height:(CGFloat)bh {
    for (UIView *sub in btn.subviews) {
        if ([sub isKindOfClass:UIImageView.class]) {
            sub.hidden = (_buttonDisplayMode == 1);
            CGFloat iconSize = 26.0 * _buttonIconScale;
            CGFloat iconAreaH = (_buttonDisplayMode == 0) ? bh : (bh - 22.0);
            sub.frame = CGRectMake((bw - iconSize) / 2.0,
                                   MAX(1.0, (iconAreaH - iconSize) / 2.0),
                                   iconSize, iconSize);
        } else if ([sub isKindOfClass:UILabel.class]) {
            UILabel *lb = (UILabel *)sub;
            lb.hidden = (_buttonDisplayMode == 0);
            lb.textAlignment = NSTextAlignmentCenter;
            if (_buttonDisplayMode == 1) {
                lb.font = [UIFont systemFontOfSize:16.0 * _buttonIconScale
                                            weight:UIFontWeightMedium];
                lb.frame = CGRectMake(0, 0, bw, bh);
            } else {
                lb.font = [UIFont systemFontOfSize:11.0 * _buttonIconScale
                                            weight:UIFontWeightMedium];
                lb.frame = CGRectMake(0, bh - 22, bw, 16);
            }
        }
    }
}
- (UIButton *)cardHeaderButtonWithIcon:(NSString *)icon title:(NSString *)title
                                action:(NSInteger)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.tag = action;
    BOOL customIcon = NO;
    UIImageView *iv = [[UIImageView alloc]
        initWithImage:STResolvedButtonIcon(icon, &customIcon)];
    STMarkCustomIconView(iv, customIcon);
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.userInteractionEnabled = NO;
    [btn addSubview:iv];
    if (title.length) {
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectZero];
        lb.text = title;
        lb.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
    }
    [btn addTarget:self action:@selector(actionTapped:)
  forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)buildBar {
    [_bar removeFromSuperview]; // 幂等：重建前清旧卡片，防按钮叠加双影
    _bar = nil; _barScroll = nil;
    _cardSizeLabel = nil; _cardHistoryButton = nil;
    _cardCloseButton = nil; _cardDivider = nil;
    _bar = [[UIView alloc] initWithFrame:CGRectZero];
    _bar.layer.cornerRadius = STClampedBarCornerRadius(
        STActionCardCornerRadius(),
        CGSizeMake(CGFLOAT_MAX, STCardHeaderH + 1 + STCardToolsH));
    _bar.layer.cornerCurve = kCACornerCurveContinuous;
    _bar.layer.shadowColor = UIColor.blackColor.CGColor;
    _bar.layer.shadowOpacity = 0.18;
    _bar.layer.shadowRadius = 16;
    _bar.layer.shadowOffset = CGSizeMake(0, 4);
    _bar.hidden = YES;
    _cardClip = [[UIView alloc] initWithFrame:CGRectZero];
    _cardClip.layer.cornerRadius = STClampedBarCornerRadius(
        STActionCardCornerRadius(),
        CGSizeMake(CGFLOAT_MAX, STCardHeaderH + 1 + STCardToolsH));
    _cardClip.layer.cornerCurve = kCACornerCurveContinuous;
    _cardClip.clipsToBounds = YES;
    [_bar addSubview:_cardClip];

    _cardSizeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _cardSizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    _cardSizeLabel.userInteractionEnabled = NO;
    [_cardClip addSubview:_cardSizeLabel];

    NSUInteger hiddenMask = STActionBarHiddenMask();
    // 历史/关闭固定顶行：不在动作按键页开关/排序，恒显示。
    _cardHistoryButton = [self cardHeaderButtonWithIcon:@"history"
                                                  title:@"历史" action:STActionHistory];
    [_cardClip addSubview:_cardHistoryButton];
    _cardCloseButton = [self cardHeaderButtonWithIcon:@"close"
                                                title:@"关闭" action:STActionCloseCrop];
    _cardCloseButton.accessibilityLabel = @"关闭";
    [_cardClip addSubview:_cardCloseButton];
    _cardDivider = [[UIView alloc] initWithFrame:CGRectZero];
    _cardDivider.userInteractionEnabled = NO;
    [_cardClip addSubview:_cardDivider];

    _barScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _barScroll.showsHorizontalScrollIndicator = NO;
    _barScroll.alwaysBounceHorizontal = YES;
    [_cardClip addSubview:_barScroll];

    NSArray<NSString *> *titles = @[@"贴图", @"复制", @"保存", @"分享", @"编辑",
                                    @"套壳", @"OCR", @"扫码", @"历史", @"关闭",
                                    @"URL", @"翻译", @"AI", @"取字", @"翻译",
                                    @"截图", @"AI", @"录屏"];
    NSArray<NSString *> *icons = @[@"pin", @"copy", @"save", @"share", @"edit",
                                   @"frame", @"ocr", @"qrcode", @"history", @"close",
                                   @"link", @"translate", @"ai", @"aitext",
                                   @"aitranslate", @"kbshot", @"ai", @"record"];
    // 设置页「动作条按键选择」：按保存的顺序建键，隐藏的按键不建；
    // 历史/关闭已在顶行，工具行跳过（全关时 mask 回退全显）。
    NSUInteger slot = 0;
    for (NSNumber *actionNumber in STActionBarOrder()) {
        NSUInteger i = (NSUInteger)actionNumber.integerValue;
        if (i >= titles.count || (hiddenMask & (1u << i))) continue;
        if (i == STActionHistory || i == STActionCloseCrop) continue;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = (NSInteger)i; // tag = STSnapAction，过滤后仍对应原动作
        btn.frame = CGRectMake(slot * STCardButtonW, 0, STCardButtonW, STCardToolsH);
        slot++;
        BOOL customIcon = NO;
        UIImageView *iv = [[UIImageView alloc]
            initWithImage:STResolvedButtonIcon(icons[i], &customIcon)];
        STMarkCustomIconView(iv, customIcon);
        iv.frame = CGRectZero; // layoutButtonContent 按模式排版
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [btn addSubview:iv];
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectZero];
        lb.text = STActionBarCustomName((NSInteger)i) ?: titles[i];
        btn.accessibilityLabel = lb.text;
        lb.textAlignment = NSTextAlignmentCenter;
        lb.adjustsFontSizeToFitWidth = YES;
        lb.minimumScaleFactor = 0.65;
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
        [self layoutButtonContent:btn width:STCardButtonW height:STCardToolsH];
        [btn addTarget:self action:@selector(actionTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        if (i == STActionRecord) { // 录屏键长按强制套已选套壳
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(recordButtonLongPressed:)];
            lp.minimumPressDuration = 0.45;
            [btn addGestureRecognizer:lp];
        }
        if (i == STActionURL) { // URL 键长按走长按链接，与点按分开
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(urlButtonLongPressed:)];
            lp.minimumPressDuration = 0.45;
            [btn addGestureRecognizer:lp];
        }
        [_barScroll addSubview:btn];
    }
    _barButtonCount = slot;
    // 按键间竖分隔线（照参考图）：上下内缩 10pt、0.5pt，
    // 按键全建完后再加，压在按键之上不被相邻按键盖掉半边；
    // layoutBarAnimated 随 startX（居中/滚动偏移）同步重排，
    // 颜色由 applyAppearance 按明暗刷新。
    for (NSUInteger i = 1; i < slot; i++) {
        UIView *sep = [[UIView alloc] initWithFrame:
            CGRectMake(i * STCardButtonW - 0.25, 10, 0.5, STCardToolsH - 20)];
        sep.backgroundColor = UIColor.separatorColor;
        sep.userInteractionEnabled = NO;
        [_barScroll addSubview:sep];
    }
    _barScroll.contentSize = CGSizeMake(slot * STCardButtonW, STCardToolsH);
    [self addSubview:_bar];
}

// 按键文字炫彩发光（外观开关，默认关）：动作卡片+底部条按键文字呈
// 流动渐变图案色 + 同色辉光，图标同步色相辉光。DisplayLink 轻微
// 流动（约 8 秒一圈），会话结束（removeFromSuperview）即停。
- (NSArray<UIButton *> *)buttonGlowTargets {
    NSMutableArray<UIButton *> *targets = [NSMutableArray array];
    if (_cardHistoryButton) [targets addObject:_cardHistoryButton];
    for (UIView *v in _barScroll.subviews)
        if ([v isKindOfClass:UIButton.class]) [targets addObject:(UIButton *)v];
    for (UIView *v in _bottomBar.subviews)
        if ([v isKindOfClass:UIButton.class]) [targets addObject:(UIButton *)v];
    return targets;
}
// 炫光图标渲染：渐变色按图标 alpha 蒙版直接渲染成图（AlwaysOriginal）。
// 旧版把图案色作 template tintColor，真机只渲染成近白色（图标发白
// 无色即此因）；阴影同理改实色。原图存 associated object 供恢复。
static const char STGlowOriginalImageKey;
- (UIImage *)buttonGlowIconImage:(UIImage *)original
                            tier:(NSInteger)tier phase:(CGFloat)phase {
    if (!original.CGImage) return original;
    NSInteger step = (NSInteger)floor(fmod(fmod(phase, 1.0) + 1.0, 1.0) * 60.0); // 60 相位连续流动，不跳闪
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    // 炫光开启覆盖自定义色（2027-01-03 主人定）：档位>0
    // 只走炫光，自定义色保留、关炫光后恢复；此前自定义
    // 无条件优先，设过自定义色后开炫光不生效。
    UIColor *custom = tier > 0 ? nil : _buttonIconCustomColor;
    NSString *key = [NSString stringWithFormat:@"%p-%ld-%ld-%@",
                     (void *)original.CGImage, (long)tier, (long)step,
                     custom ? custom.description : @"-"];
    // 缓存字典加锁：后台预生成与主线程流动动画可并发读写，渲染本身在锁外。
    @synchronized (cache) {
        UIImage *hit = cache[key];
        if (hit) return hit;
        if (cache.count > 1500) [cache removeAllObjects];
    }
    CGSize size = CGSizeMake(26, 26);
    CGFloat basePhase = step / 60.0;
    UIImage *img = custom
        ? STButtonCustomIconImage(original, custom, basePhase, size)
        : STButtonGlowIconImage(original, tier, basePhase, size);
    img = [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (img) @synchronized (cache) { cache[key] = img; }
    return img ?: original;
}
- (void)refreshButtonGlow {
    NSArray<UIButton *> *targets = [self buttonGlowTargets];
    for (NSUInteger i = 0; i < targets.count; i++) {
        CGFloat phase = _buttonGlowPhase + (CGFloat)i * 0.07;
        // 炫光只作用于图标：文字保持普通前景色、不发光。
        UIColor *solid = STButtonGlowTierColor(_buttonGlowTier, phase);
        BOOL bright = _buttonGlowTier == 9;
        for (UIView *sub in targets[i].subviews) {
            if ([sub isKindOfClass:UIImageView.class]) {
                UIImageView *iv = (UIImageView *)sub;
                if (objc_getAssociatedObject(iv, &STCustomIconMarkerKey))
                    continue; // 自定义图标原色，不炫光染色
                UIImage *original = objc_getAssociatedObject(iv,
                    &STGlowOriginalImageKey);
                if (!original) {
                    original = iv.image;
                    if (original)
                        objc_setAssociatedObject(iv, &STGlowOriginalImageKey,
                            original, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                iv.image = [self buttonGlowIconImage:original
                                                tier:_buttonGlowTier
                                               phase:phase];
                iv.tintColor = nil;
                // 炫光只在图标 logo 本身（渐变渲染成图），不加 shadow
                // 辉光：背景/卡片/按键底不发光、无光晕溢出。
                sub.layer.shadowOpacity = 0;
                sub.layer.shadowRadius = 0;
                sub.layer.shadowColor = UIColor.clearColor.CGColor;
            } else if ([sub isKindOfClass:UILabel.class]) {
                sub.layer.shadowOpacity = 0;
                sub.layer.shadowRadius = 0;
                // 纯文字模式文字即主体：跟随图标颜色/炫光色。
                if (self->_buttonDisplayMode == 1)
                    ((UILabel *)sub).textColor =
                        self->_buttonGlowTier > 0 ? solid
                        : (self->_buttonIconCustomColor ?: solid);
            }
        }
        targets[i].layer.shadowOpacity = 0;
        targets[i].layer.shadowRadius = 0;
        targets[i].layer.shadowColor = UIColor.clearColor.CGColor;
        (void)solid; (void)bright;
    }
}
- (void)clearButtonGlowShadows {
    for (UIButton *btn in [self buttonGlowTargets]) {
        btn.layer.shadowOpacity = 0;
        btn.layer.shadowRadius = 0;
        btn.layer.shadowColor = UIColor.clearColor.CGColor;
        for (UIView *sub in btn.subviews) {
            sub.layer.shadowOpacity = 0;
            sub.layer.shadowRadius = 0;
            sub.layer.shadowColor = UIColor.clearColor.CGColor;
            if ([sub isKindOfClass:UIImageView.class]) {
                UIImage *original = objc_getAssociatedObject(sub,
                    &STGlowOriginalImageKey);
                if (original) ((UIImageView *)sub).image = original;
            }
        }
    }
}
- (void)buttonGlowTick:(CADisplayLink *)link {
    _buttonGlowPhase = fmod(_buttonGlowPhase + link.duration / 3.2, 1.0); // 流光绕行一圈约 3.2 秒
    [self refreshButtonGlow];
}
- (void)startButtonGlowAnimation {
    // 炫光关（0 档）只静态染自定义图标色，不起流动动画。
    if (!_buttonGlowOn || _buttonGlowTier <= 0 || _buttonGlowLink) return;
    _buttonGlowLink = [CADisplayLink displayLinkWithTarget:self
                                                  selector:@selector(buttonGlowTick:)];
    if ([_buttonGlowLink respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
        // iOS 15+ 限 30fps 轻微流动，省电不卡。
        _buttonGlowLink.preferredFrameRateRange = CAFrameRateRangeMake(15, 30, 30);
    }
    [_buttonGlowLink addToRunLoop:NSRunLoop.mainRunLoop
                          forMode:NSRunLoopCommonModes];
}
- (void)stopButtonGlowAnimation {
    [_buttonGlowLink invalidate];
    _buttonGlowLink = nil;
}

// 炫光预热：主线程只快照当前档位与各按键原图标（去重），后台 utility
// 队列预生成每图 24 相位（i/24）进 buttonGlowIconImage 的静态缓存，
// 流动动画命中时免渲染。防重复：进行中直接返回；档位关时无事可做。
- (void)prewarmGlowPhases {
    if (!_buttonGlowOn || _glowPrewarmInFlight) return;
    NSMutableArray<UIImage *> *originals = [NSMutableArray array];
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];
    for (UIButton *btn in [self buttonGlowTargets]) {
        for (UIView *sub in btn.subviews) {
            if (![sub isKindOfClass:[UIImageView class]]) continue;
            UIImageView *iv = (UIImageView *)sub;
            if (objc_getAssociatedObject(iv, &STCustomIconMarkerKey)) continue;
            UIImage *original = objc_getAssociatedObject(iv,
                &STGlowOriginalImageKey) ?: iv.image;
            if (!original.CGImage) continue;
            NSValue *ptr = [NSValue valueWithPointer:(void *)original.CGImage];
            if ([seen containsObject:ptr]) continue;
            [seen addObject:ptr];
            [originals addObject:original];
        }
    }
    if (!originals.count) return;
    _glowPrewarmInFlight = YES;
    NSInteger tier = _buttonGlowTier;
    // 强引用 self 直到预生成完：会话快速结束 cropView 被移除时缓存
    // 照样暖完（block 不存于 self，无循环引用；只渲染不碰 UI）。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            for (UIImage *original in originals) {
                for (NSInteger i = 0; i < 24; i++) {
                    [self buttonGlowIconImage:original tier:tier
                                        phase:(CGFloat)i / 24.0];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_glowPrewarmInFlight = NO;
        });
    });
}

// 外观：卡片/底部条背景色、选区框色（边框/圆点/辅助线/尺寸文字），
// 图标与文字随背景明暗自动黑白。每次触发 presentAnimated 时刷新，
// 设置「外观」改色后下次触发即生效。
- (void)applyAppearance {
    UIColor *cardBG = STActionCardBackgroundColor();
    UIColor *frame = STSelectionFrameColor();
    // 默认卡片底是动态语义色：先按当前 trait 解析再算明暗选前景，
    // 否则 getRed 读到的是未解析值，深色模式会选错黑白字。
    UIColor *resolvedBG = [cardBG resolvedColorWithTraitCollection:self.traitCollection];
    UIColor *fg = STContrastingForegroundColor(resolvedBG);
    _border.strokeColor = frame.CGColor;
    _handles.fillColor = frame.CGColor; // 实体填充跟随框色，不再白心描边
    // 选区框样式必须一眼分清，不能只靠线帽：
    // 四边实线 = 四边整框实线 1.2pt、无圆点；
    // 四角直线 = 直角 L 形 2.8pt、方头尖角、无圆点；
    // 经典实线 = 整框细线 1pt+八圆点。
    _selectionStyle = STSelectionFrameStyleValue();
    BOOL fourSides = (_selectionStyle == STSelectionFrameStyleFourSides);
    BOOL cornerLines = (_selectionStyle == STSelectionFrameStyleCornerLines);
    _border.lineWidth = fourSides ? 1.2 : (cornerLines ? 2.8 : 1.0);
    _borderDark.lineWidth = fourSides ? 2.4 : (cornerLines ? 4.0 : 2.0);
    _borderGlow.lineWidth = fourSides ? 3.4 : (cornerLines ? 4.6 : 3.3);
    _border.lineCap = _borderDark.lineCap = _borderGlow.lineCap = kCALineCapButt;
    _border.lineJoin = _borderDark.lineJoin = _borderGlow.lineJoin = kCALineJoinMiter;
    // 发光：辉光层描边+阴影同框色；关则整层隐藏（updateLayers 同步 path）。
    _buttonIconScale = STButtonIconScale();
    NSInteger displayMode = STButtonDisplayMode();
    if (displayMode != _buttonDisplayMode) {
        _buttonDisplayMode = displayMode;
        _lastBottomFootprint = CGRectNull; // 模式变了底部条/卡片重排
        _lastBarContentW = 0;
        [self layoutBottomBar];
    }
    BOOL glow = STSelectionFrameGlowEnabled();
    _selectionGlow = glow;
    _borderGlow.hidden = _handlesGlow.hidden = !glow;
    _borderGlow.strokeColor = [frame colorWithAlphaComponent:0.55].CGColor;
    _borderGlow.shadowColor = frame.CGColor;
    _handlesGlow.strokeColor = [frame colorWithAlphaComponent:0.55].CGColor;
    _handlesGlow.shadowColor = frame.CGColor;
    _guides.strokeColor = [frame colorWithAlphaComponent:0.45].CGColor;
    // 尺寸文字跟随框色；框色太浅（如改成薄荷绿时）在浅底上压暗保可读。
    UIColor *accent = frame;
    if (STColorLuminance(frame) > 0.55 && STColorLuminance(resolvedBG) > 0.6) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if ([frame getRed:&r green:&g blue:&b alpha:&a])
            accent = [UIColor colorWithRed:r * 0.55 green:g * 0.55 blue:b * 0.55 alpha:1];
    }
    // 背景圆弧跟随口味调节（0 方角–36 大圆弧），卡片/裁剪层/底部条
    // 同一设定值，但各自按实际尺寸钳到短边一半防尖头（见
    // STClampedBarCornerRadius）；未布局时用固定高兜底，
    // layoutBarAnimated/layoutBottomBar 布局后再按真尺寸钳一次。
    CGFloat cardRadius = STActionCardCornerRadius();
    CGSize cardSize = _bar.bounds.size;
    if (cardSize.height <= 0)
        cardSize = CGSizeMake(CGFLOAT_MAX, STCardHeaderH + 1 + STCardToolsH);
    CGFloat clampedCard = STClampedBarCornerRadius(cardRadius, cardSize);
    _bar.layer.cornerRadius = clampedCard;
    _cardClip.layer.cornerRadius = clampedCard;
    CGSize bottomSize = _bottomBar.bounds.size;
    if (bottomSize.height <= 0)
        bottomSize = CGSizeMake(CGFLOAT_MAX, 56.0);
    _bottomBar.layer.cornerRadius =
        STClampedBarCornerRadius(cardRadius, bottomSize);
    _cardClip.backgroundColor = cardBG;
    _cardSizeLabel.textColor = accent;
    _cardDivider.backgroundColor = [fg colorWithAlphaComponent:0.12];
    for (UIButton *btn in @[_cardHistoryButton ?: [NSNull null],
                            _cardCloseButton ?: [NSNull null]]) {
        if (![btn isKindOfClass:UIButton.class]) continue;
        for (UIView *sub in btn.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                ((UIImageView *)sub).tintColor = (btn == _cardHistoryButton) ? accent : fg;
            else if ([sub isKindOfClass:UILabel.class])
                ((UILabel *)sub).textColor = accent;
        }
    }
    for (UIView *v in _barScroll.subviews) {
        if (![v isKindOfClass:UIButton.class]) { // 按键间竖分隔线
            v.backgroundColor = [fg colorWithAlphaComponent:0.18];
            continue;
        }
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                ((UIImageView *)sub).tintColor = fg;
            else if ([sub isKindOfClass:UILabel.class])
                ((UILabel *)sub).textColor = fg;
        }
    }
    // 底部条与卡片同背景色/前景色，样式协调。
    _bottomBar.backgroundColor = cardBG;
    for (UIView *v in _bottomBar.subviews) {
        if (![v isKindOfClass:UIButton.class]) { // 分隔线
            v.backgroundColor = [fg colorWithAlphaComponent:0.18];
            continue;
        }
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:UIImageView.class])
                ((UIImageView *)sub).tintColor = fg;
            else if ([sub isKindOfClass:UILabel.class])
                ((UILabel *)sub).textColor = fg;
        }
    }
    // 按键文字炫彩发光：开则覆盖文字/图标色并起流动动画；
    // 关则清辉光、停动画（上方已恢复普通前景色）。
    _buttonGlowTier = STButtonGlowTier();
    _buttonIconCustomColor = STButtonIconCustomColor();
    _buttonGlowOn = _buttonGlowTier > 0 || _buttonIconCustomColor != nil;
    if (_buttonGlowOn) {
        // 未上屏（init 阶段）不逐个渲染炫光图标堵触发首帧；
        // presentAnimated 上屏后下一 runloop 再刷（见下）。
        if (self.window) {
            [self refreshButtonGlow];
            [self startButtonGlowAnimation];
        }
    } else {
        [self stopButtonGlowAnimation];
        [self clearButtonGlowShadows];
    }
}

// 会话中切换深浅模式：卡片底是动态语义色会自动变，前景/分隔线是
// applyAppearance 算出的固定色，须跟着刷新防白底白字/黑底黑字。
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection &&
        previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle)
        [self applyAppearance];
}

// 底部常驻功能条：截图 / 套壳 / 长截图 / OCR / 编辑 / 翻译 / AI / 取字 / 翻译 / 截图 / 关闭（后四键为键盘侠联动，呼出界面短名，设置页全名）。
// 设置「底部按键选择」可开关与拖动排序（id 与 STShared.h 一致），
// 关闭固定最后、不可隐藏不可排序；即时模式不显示。
// 底部按键全部全屏作用，不受选区影响。底部 URL 键恢复
// （夕熙定）：id 4，与动作 URL 共用点按/长按链接。
- (void)buildBottomBar {
    if (_instant) return;
    _bottomBar = [[UIView alloc] initWithFrame:CGRectZero];
    // 与动作卡片同设定圆弧/背景色（applyAppearance），按条高 56 钳制防尖头。
    _bottomBar.layer.cornerRadius = STClampedBarCornerRadius(
        STActionCardCornerRadius(), CGSizeMake(CGFLOAT_MAX, 56.0));
    _bottomBar.layer.cornerCurve = kCACornerCurveContinuous;
    _bottomBar.layer.shadowColor = UIColor.blackColor.CGColor;
    _bottomBar.layer.shadowOpacity = 0.18;
    _bottomBar.layer.shadowRadius = 16;
    _bottomBar.layer.shadowOffset = CGSizeMake(0, 4);
    _bottomBar.hidden = YES;
    NSArray<NSString *> *titles = @[@"截图", @"套壳", @"长截图", @"OCR", @"URL", @"关闭", @"编辑", @"翻译", @"AI", @"取字", @"翻译", @"截图", @"扫码"];
    NSArray<NSString *> *icons = @[@"camera", @"frame", @"longshot", @"ocr", @"link", @"close", @"edit", @"translate", @"ai", @"aitext", @"aitranslate", @"kbshot", @"qrcode"];
    NSInteger tags[13] = {STActionScreenshotFull, STActionFrame, STActionLongCapture,
                         STActionOCR, STActionURL, STActionCloseCrop, STActionEdit,
                         STActionTranslate, STActionAI, STActionAIText,
                         STActionAITranslate, STActionKbShot, STActionScan};
    NSUInteger hidden = STBottomBarHiddenMask();
    NSMutableArray<NSNumber *> *visible = [NSMutableArray array];
    for (NSNumber *num in STBottomBarOrder()) {
        NSInteger bid = num.integerValue;
        if (bid == ST_BOTTOM_BAR_CLOSE_ID) continue; // 关闭固定最后，单独追加
        if (!(hidden & (1u << (NSUInteger)bid))) [visible addObject:num];
    }
    if (!visible.count) visible = [@[@0, @1, @2, @3, @4, @6, @7, @8, @9, @10, @11, @12] mutableCopy]; // 全关回退全显
    [visible addObject:@(ST_BOTTOM_BAR_CLOSE_ID)]; // 关闭永远最后、永远显示
    _bottomBarButtonCount = visible.count;
    CGFloat bw = 52, barH = 56;
    for (NSUInteger i = 0; i < visible.count; i++) {
        NSUInteger bid = (NSUInteger)visible[i].integerValue;
        if (bid >= titles.count || bid >= icons.count || bid >= 13) continue;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.tag = tags[bid];
        btn.frame = CGRectMake(i * bw, 0, bw, barH);
        BOOL customIcon = NO;
        UIImageView *iv = [[UIImageView alloc]
            initWithImage:STResolvedButtonIcon(icons[bid], &customIcon)];
        STMarkCustomIconView(iv, customIcon);
        iv.frame = CGRectZero;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [btn addSubview:iv];
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectZero];
        lb.text = STBottomBarCustomName((NSInteger)bid) ?: titles[bid];
        btn.accessibilityLabel = lb.text;
        lb.textAlignment = NSTextAlignmentCenter;
        lb.adjustsFontSizeToFitWidth = YES;
        lb.minimumScaleFactor = 0.65;
        lb.userInteractionEnabled = NO;
        [btn addSubview:lb];
        [self layoutButtonContent:btn width:bw height:barH];
        [btn addTarget:self action:@selector(bottomBarTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        if (bid == ST_BOTTOM_BAR_URL_ID) { // URL 长按走长按链接，同动作 URL
            UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(urlButtonLongPressed:)];
            lp.minimumPressDuration = 0.45;
            [btn addGestureRecognizer:lp];
        }
        [_bottomBar addSubview:btn];
    }
    // 按键间竖分隔线：按键全建完后再加，压在按键之上不被
    // 相邻按键盖掉半边（旧版夹在按键间加，0.5pt 只露 0.25pt
    // 近乎看不见）；上下内缩 10pt，layoutBottomBar 同步重排，
    // 颜色由 applyAppearance 按明暗刷新。
    for (NSUInteger i = 1; i < _bottomBarButtonCount; i++) {
        UIView *sep = [[UIView alloc] initWithFrame:
            CGRectMake(i * bw - 0.25, 10, 0.5, barH - 20)];
        sep.backgroundColor = UIColor.separatorColor;
        sep.userInteractionEnabled = NO;
        [_bottomBar addSubview:sep];
    }
    [self addSubview:_bottomBar];
}

// 底部条占位 rect（会话坐标）：chrome 未旋转时贴会话底边；
// 中途转手机后贴观看者底边（会话侧边/顶边），长轴沿观看者
// 水平方向，图标文字正对观看者。选区/冻结图不随之转。
- (CGRect)bottomBarFrame {
    if (!_bottomBar) return CGRectNull;
    CGRect b = self.bounds;
    BOOL sideways = [self chromeSideways];
    CGFloat viewerW = sideways ? b.size.height : b.size.width;
    CGFloat barW = MIN(viewerW - 16,
        (CGFloat)MAX(_bottomBarButtonCount, (NSUInteger)1) * 52.0);
    CGFloat barH = 56;
    if (_chromeRotation == 0) {
        // 横屏会话底边为长边，home 指示条安全区约 21pt；旋转后
        // safeAreaInsets.bottom 可能为侧边值 0，兜底抬高免压指示条。
        CGFloat bottomInset = self.safeAreaInsets.bottom;
        if (b.size.width > b.size.height &&
            self.window.safeAreaInsets.bottom > 0)
            bottomInset = MAX(bottomInset, 21.0);
        CGFloat y = b.size.height - bottomInset - 12 - barH;
        return CGRectMake((b.size.width - barW) / 2, y, barW, barH);
    }
    // 观看者底边距：home 指示条在观看者底边长边上，留 21+12。
    CGFloat edge = 33.0;
    if (_chromeRotation > 0 && sideways) // 观看者底 = 会话左
        return CGRectMake(edge, (b.size.height - barW) / 2, barH, barW);
    if (_chromeRotation < 0 && sideways) // 观看者底 = 会话右
        return CGRectMake(b.size.width - edge - barH,
                          (b.size.height - barW) / 2, barH, barW);
    // 倒置：观看者底 = 会话顶
    return CGRectMake((b.size.width - barW) / 2, edge, barW, barH);
}

- (void)layoutBottomBar {
    if (!_bottomBar) return;
    if (_instant) { _bottomBar.hidden = YES; return; }
    CGRect footprint = [self bottomBarFrame];
    // 布局签名未变直接返回：拖动每帧 updateLayers/yield 都
    // 调到这里，旧版每帧遍历全部按键重设 frame/enabled。
    if (CGRectEqualToRect(footprint, _lastBottomFootprint) &&
        _buttonIconScale == _lastBottomScale &&
        _bottomBarYielded == _lastBottomYielded &&
        _bottomBarPanelHidden == _lastBottomPanelHidden &&
        _bottomBar.hidden == (_shotKeepFrameOnly || _bottomBarPanelHidden))
        return;
    _lastBottomFootprint = footprint;
    _lastBottomScale = _buttonIconScale;
    _lastBottomYielded = _bottomBarYielded;
    _lastBottomPanelHidden = _bottomBarPanelHidden;
    BOOL sideways = [self chromeSideways];
    CGSize barSize = sideways
        ? CGSizeMake(footprint.size.height, footprint.size.width)
        : footprint.size;
    _bottomBar.transform = CGAffineTransformIdentity;
    _bottomBar.bounds = CGRectMake(0, 0, barSize.width, barSize.height);
    _bottomBar.center = CGPointMake(CGRectGetMidX(footprint),
                                    CGRectGetMidY(footprint));
    _bottomBar.transform = CGAffineTransformMakeRotation(_chromeRotation);
    // 按真尺寸钳圆弧：36 时钳到半高 28 成胶囊端，不尖头。
    _bottomBar.layer.cornerRadius = STClampedBarCornerRadius(
        STActionCardCornerRadius(), _bottomBar.bounds.size);
    // 显示键等分条宽：6 键小屏（320pt）每键约 50pt 压缩适配，键少时条随之变窄居中。
    CGFloat bw = _bottomBar.bounds.size.width /
        (CGFloat)MAX(_bottomBarButtonCount, (NSUInteger)1), barH = 56;
    NSUInteger btnIndex = 0, sepIndex = 0;
    for (UIView *v in _bottomBar.subviews) {
        if (![v isKindOfClass:UIButton.class]) { // 分隔线
            sepIndex++;
            v.frame = CGRectMake(sepIndex * bw - 0.25, 10, 0.5, barH - 20);
            continue;
        }
        v.frame = CGRectMake(btnIndex * bw, 0, bw, barH);
        btnIndex++;
        [self layoutButtonContent:(UIButton *)v width:bw height:barH];
        // 底部按键全部全屏作用：无选区也可用，不置灰；让位时整条禁用。
        v.alpha = 1.0;
        ((UIButton *)v).enabled = !_bottomBarYielded;
    }
    _bottomBar.hidden = _shotKeepFrameOnly || _bottomBarPanelHidden;
    _bottomBar.userInteractionEnabled = !_bottomBarYielded;
    // 注意：不在此重置 _bottomBar.alpha——本方法每帧（layoutSubviews/
    // updateLayers）都会跑，重置会打断让位淡入淡出动画；alpha 只由
    // updateBottomBarYieldAnimated: / presentAnimated 管理。
}

// 底部条让位：选区框贴近底部条、或动作卡片压进底部条区域时，
// 底部条 0.2s 淡出消失（alpha 0 + 禁用交互，照 Snapper/Clippa：
// 框一靠近底部按键按键就消失，不挡框不抢触摸）；选区拖远/消失、
// 卡片离开时淡回。拖动中卡片隐藏，但选区贴近仍保持淡出，
// 不因 hideBar 把底部条淡回来压住选区下边/手柄。
// 只在状态变化时动 alpha，重复 layout 调用不打断动画。
- (void)updateBottomBarYieldAnimated:(BOOL)animated {
    if (!_bottomBar) return;
    // 截图藏卡中冻结让位状态：动作卡片藏了会让判定以为
    // 不再压底部条，把底部条 alpha 淡回来/改 yielded，
    // 失败恢复时闪一下。抓完 restore 再重算。
    if (_shotKeepFrameOnly) return;
    CGRect bb = [self bottomBarFrame];
    BOOL desired = NO;
    if (!_instant && _hasSel && !CGRectIsNull(bb)) {
        // 选区与底部条的矩形间距（任一轴重叠该轴间距为 0）：
        // 间距 ≤12pt 即算贴近（含手柄/四角线外扩约 5pt 的余量）；
        // 已让位时放宽到 20pt 才淡回，迟滞防手指在临界处抖动
        // 反复淡入淡出。选区在底部侧边、横向离底部条远时不消失。
        CGFloat margin = _bottomBarYielded ? 20.0 : 12.0;
        CGFloat gapX = MAX(0.0, MAX(CGRectGetMinX(bb) - CGRectGetMaxX(_sel),
                                    CGRectGetMinX(_sel) - CGRectGetMaxX(bb)));
        CGFloat gapY = MAX(0.0, MAX(CGRectGetMinY(bb) - CGRectGetMaxY(_sel),
                                    CGRectGetMinY(_sel) - CGRectGetMaxY(bb)));
        desired = gapX <= margin && gapY <= margin;
        if (!desired && !_bar.hidden) {
            CGRect overlap = CGRectIntersection([self barFootprintRect], bb);
            desired = !CGRectIsNull(overlap) &&
                      overlap.size.width > 2.0 && overlap.size.height > 2.0;
        }
    }
    if (desired == _bottomBarYielded) return; // 状态未变不重排底部条
    _bottomBarYielded = desired;
    if (desired) [self bringSubviewToFront:_bar]; // 卡片压在让位条之上
    [self layoutBottomBar];
    CGFloat target = desired ? 0.0 : 1.0;
    if (animated) {
        [UIView animateWithDuration:0.2 delay:0
            options:UIViewAnimationOptionBeginFromCurrentState |
                    UIViewAnimationOptionAllowUserInteraction
            animations:^{ self->_bottomBar.alpha = target; }
            completion:nil];
    } else {
        [_bottomBar.layer removeAllAnimations];
        _bottomBar.alpha = target;
    }
}

- (void)setBottomBarHidden:(BOOL)hidden {
    _bottomBarPanelHidden = hidden;
    [self layoutBottomBar];
    // 面板关闭恢复时按卡片当前位置重算让位（卡片仍压底部则保持淡出）。
    if (!hidden) [self updateBottomBarYieldAnimated:YES];
}

- (void)prepareScreenshotKeepFrameOnly {
    if (_shotKeepFrameOnly) return; // 已在藏卡中不重记原显隐
    _shotKeepFrameOnly = YES;
    _barHiddenBeforeShot = _bar ? _bar.hidden : YES;
    if (_bar) {
        [_bar.layer removeAllAnimations];
        _bar.hidden = YES;
        // 物理隐藏之外再标抓屏排除：系统截屏/自抓屏任一
        // 路径漏过隐藏帧，卡片也不入镜（阴影在 _bar 层上）。
        STExcludeFromSnapshotRecursive(_bar);
    }
    _bottomHiddenBeforeShot = _bottomBar ? _bottomBar.hidden : YES;
    if (_bottomBar) {
        [_bottomBar.layer removeAllAnimations];
        _bottomBar.hidden = YES;
        STExcludeFromSnapshotRecursive(_bottomBar);
    }
}
- (void)restoreScreenshotChrome {
    if (!_shotKeepFrameOnly) return;
    _shotKeepFrameOnly = NO;
    // 抓屏排除标记不解除：框选层常态本就整树排除，卡片
    // 保持排除与会话常态一致，后续保存图不带卡。
    if (_bottomBar)
        _bottomBar.hidden = _bottomHiddenBeforeShot;
    if (_bar)
        _bar.hidden = _barHiddenBeforeShot;
    [self layoutBottomBar];
    // 藏前动作卡片本就隐藏的，恢复也不许 showBar 把它显出来。
    if (_hasSel && !_instant && !_barHiddenBeforeShot) [self showBar];
    else [self layoutBarAnimated:NO];
    [self updateBottomBarYieldAnimated:YES];
}

- (void)bottomBarTapped:(UIButton *)sender {
    if ((sender.tag == STActionURL || sender.tag == STActionRecord) &&
        _urlLongPressFired) {
        _urlLongPressFired = NO; // 长按已触发，松手点按不重复
        return;
    }
    if (_bottomBarYielded) return; // 让位淡出中不响应（交互已禁用，双保险）
    [self cancelPendingTap];
    // 底部按键全部全屏作用（套壳/长截图/OCR/翻译/编辑/关闭），
    // 无论是否已拉框都按整屏 rect，与动作卡片的选区作用区分。
    // 例外「截图」：已拉框整屏入镜带选区框（特殊功能开关
    // 决定动作卡片/底部按键进不进图），未拉框纯净原生截图，
    // 由 performAction 按 hasSelection 分流（rect 仍传整屏）。
    if (self.onAction) self.onAction(sender.tag, self.bounds);
}

- (void)prebuildActionBar {
    if (!_bar) { [self buildBar]; [self applyAppearance]; }
}
// 预建层被触发领用：只换模式/定格图并复位首帧状态，整棵
// 视图树（底部条/卡片/图标）已建好，不再同步重建。
- (void)adoptImage:(UIImage *)image mode:(STSnapMode)mode
           instant:(BOOL)instant {
    // 待命预建层挂在窗口里时 hidden=YES（scheduleStandbyCrop），
    // 领用上屏必须改回 NO：漏了这一步所有触发（截屏拦截/锁屏
    // 长按/URL/鱿鱼 Snapper 通知）都进看不见的会话，再触发只
    // 是 toggle 取消隐形会话，观感就是触发模式全失效。
    self.hidden = NO;
    self.alpha = 1;
    self.userInteractionEnabled = YES;
    _image = image; _mode = mode; _instant = instant;
    _bg.image = image;
    _bg.hidden = (mode == STSnapStandard);
    _hasSel = NO; _sel = CGRectZero; _dragging = NO;
    _bottomBarYielded = NO; _bottomBarPanelHidden = NO;
    _shotKeepFrameOnly = NO; // 预建层领用不带上次截图藏卡态
    _lastBottomFootprint = CGRectNull;
    if (_bottomBar) {
        _bottomBar.alpha = 1;
        _bottomBar.hidden = instant;
    }
    if (_bar) _bar.hidden = YES;
    [self updateLayers];
}

- (void)presentAnimated {
    self.hidden = NO; // 预建待命层 hidden=YES，上屏兜底改回
    // 不再重复 applyAppearance：init 刚刷过（同一 runloop、
    // 设置不可能中途变），旧版触发首帧把偏好读+按键遍历
    // 做两遍。深浅切换走 traitCollectionDidChange 刷新。
    if (_buttonGlowOn) {
        // 炫光图标逐个渐变渲染不堵卡片首帧：先让卡片/底部条
        // 上屏，下一 runloop 再刷炫光并起流动（差一帧无感）。
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            STCropView *strong = weakSelf;
            if (!strong || !strong.window || !strong->_buttonGlowOn) return;
            [strong refreshButtonGlow];
            [strong startButtonGlowAnimation];
        });
    }
    if (!_bar && !_instant) {
        __weak typeof(self) weakBarSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            STCropView *strong = weakBarSelf;
            if (!strong || strong->_bar || strong->_instant) return;
            [strong buildBar];
            [strong applyAppearance];
            if (strong->_hasSel) [strong showBar];
            else [strong layoutBarAnimated:NO];
        });
    }
    // 入场不淡入：压暗+底部条首帧到位（照 Snapper 触发即出）。
    // 旧版 dim 0.22s/bottomBar 0.2s 淡入，真机视频逐帧可见
    // 底部条粉白闪 ~5 帧才实色，观感即「闪一下、拉起慢」
    // （2026-12-31 鱿鱼手势对比 Snapper3 左下上滑）。
    [_dim removeAllAnimations];
    _dim.opacity = 1;
    if (!_instant) {
        [self layoutBottomBar]; // 底部常驻条与动作条一起入场
        if (_bottomBar && !_bottomBar.hidden && !_bottomBarYielded) {
            [_bottomBar.layer removeAllAnimations];
            _bottomBar.alpha = 1;
        }
        if (_hasSel) [self showBar]; // 动作条有选区后才出现；关闭走底部条/点外取消
        else [self hideBar];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _bg.frame = self.bounds;
    if (_hasSel) { // 旋转/尺寸变化时把选区钳回屏内
        CGRect b = self.bounds;
        CGRect r = _sel;
        r.size.width = MIN(r.size.width, b.size.width);
        r.size.height = MIN(r.size.height, b.size.height);
        r.origin.x = MAX(0, MIN(b.size.width - r.size.width, r.origin.x));
        r.origin.y = MAX(0, MIN(b.size.height - r.size.height, r.origin.y));
        _sel = r;
    }
    [self updateLayers];
    [self layoutBottomBar];
    [self layoutBarAnimated:NO];
}

- (void)updateLayers {
    // 底部条布局/让位由 layoutSubviews/yield/present 各自
    // 维护，拖动每帧不在此重排（旧版每帧全量布局底部条）。
    CGRect b = self.bounds;
    // 三模式触发后整屏先暗下来（与拉框后框外压暗同等 0.35）；
    // 拉出选区后 even-odd 挖空选区内恢复明亮、框外保持暗。
    // alpha 0.01 底色触摸层保留，标准模式触摸不漏下层。
    UIBezierPath *dimPath = [UIBezierPath bezierPathWithRect:b];
    if (_hasSel) [dimPath appendPath:[UIBezierPath bezierPathWithRect:_sel]];
    _dim.path = dimPath.CGPath;
    _dim.hidden = NO;
    BOOL cornerLines = (_selectionStyle == STSelectionFrameStyleCornerLines);
    // 四边实线/四角直线不画八圆点手柄（触摸热区判定不变，拖角/拖边照常）。
    BOOL noHandles = cornerLines ||
        (_selectionStyle == STSelectionFrameStyleFourSides);
    _border.hidden = _borderDark.hidden = !_hasSel;
    _handles.hidden = _handlesCore.hidden = !_hasSel || noHandles;
    BOOL glowOn = _hasSel && _selectionGlow; // 缓存值，拖动每帧不读偏好
    _borderGlow.hidden = !glowOn;
    _handlesGlow.hidden = !glowOn || noHandles;
    _guides.hidden = !(_hasSel && _dragging);
    if (!_hasSel) { _branch.hidden = YES; return; }

    UIBezierPath *rectPath;
    if (cornerLines) {
        // 四角直线：L 形拐角位于选区外侧 5pt（全屏时钳回屏内 3pt 保证可见），
        // 臂长 28pt，小选区按短边比例缩短防对角臂相撞，直角尖角、无圆点。
        CGRect br = CGRectInset(_sel, -5.0, -5.0);
        CGFloat minX = MAX(3.0, br.origin.x), minY = MAX(3.0, br.origin.y);
        CGFloat maxX = MIN(b.size.width - 3.0, CGRectGetMaxX(br));
        CGFloat maxY = MIN(b.size.height - 3.0, CGRectGetMaxY(br));
        if (maxX < minX) maxX = minX;
        if (maxY < minY) maxY = minY;
        CGFloat arm = MIN(28.0, MIN(maxX - minX, maxY - minY) * 0.38);
        arm = MAX(0.0, arm);
        rectPath = [UIBezierPath bezierPath];
        // 左上 / 右上 / 右下 / 左下
        [rectPath moveToPoint:CGPointMake(minX + arm, minY)];
        [rectPath addLineToPoint:CGPointMake(minX, minY)];
        [rectPath addLineToPoint:CGPointMake(minX, minY + arm)];
        [rectPath moveToPoint:CGPointMake(maxX - arm, minY)];
        [rectPath addLineToPoint:CGPointMake(maxX, minY)];
        [rectPath addLineToPoint:CGPointMake(maxX, minY + arm)];
        [rectPath moveToPoint:CGPointMake(maxX - arm, maxY)];
        [rectPath addLineToPoint:CGPointMake(maxX, maxY)];
        [rectPath addLineToPoint:CGPointMake(maxX, maxY - arm)];
        [rectPath moveToPoint:CGPointMake(minX + arm, maxY)];
        [rectPath addLineToPoint:CGPointMake(minX, maxY)];
        [rectPath addLineToPoint:CGPointMake(minX, maxY - arm)];
    } else {
        // 经典实线 / 四边实线：四边整框实线贴选区边缘
        // （经典 1pt+八圆点，四边实线 1.2pt 无圆点，线宽在 applyAppearance 定）。
        rectPath = [UIBezierPath bezierPathWithRect:_sel];
    }
    _border.path = rectPath.CGPath;
    _borderDark.path = rectPath.CGPath;
    if (glowOn) {
        _borderGlow.path = rectPath.CGPath;
        // shadowPath 必须是描边路径：用闭合矩形会把阴影画成整块填充，
        // 选区内部全发光（真机截图整框变绿即此因）。只辉光边框本身。
        // 发光关时整段跳过：旧版隐藏层也每帧描边算 shadowPath。
        CGPathRef borderStroke = CGPathCreateCopyByStrokingPath(rectPath.CGPath,
            NULL, _borderGlow.lineWidth, kCGLineCapButt, kCGLineJoinMiter, 10.0);
        _borderGlow.shadowPath = borderStroke;
        CGPathRelease(borderStroke);
    }

    // 四角 + 四边中点手柄（实体框色小圆点；触摸热区由拖动判定保持不变）。
    // 四边实线/四角直线不画圆点，整段跳过省绘制。
    if (!noHandles) {
    UIBezierPath *h = [UIBezierPath bezierPath];
    UIBezierPath *core = [UIBezierPath bezierPath];
    CGFloat hs = 5.5;
    CGPoint pts[8] = {
        {_sel.origin.x, _sel.origin.y}, {CGRectGetMidX(_sel), _sel.origin.y},
        {CGRectGetMaxX(_sel), _sel.origin.y}, {CGRectGetMaxX(_sel), CGRectGetMidY(_sel)},
        {CGRectGetMaxX(_sel), CGRectGetMaxY(_sel)}, {CGRectGetMidX(_sel), CGRectGetMaxY(_sel)},
        {_sel.origin.x, CGRectGetMaxY(_sel)}, {_sel.origin.x, CGRectGetMidY(_sel)}
    };
    for (int i = 0; i < 8; i++) {
        // 手柄中心钳回屏内：全屏选区时四角/四边手柄仍完整可见。
        CGFloat hx = MAX(hs / 2, MIN(b.size.width - hs / 2, pts[i].x));
        CGFloat hy = MAX(hs / 2, MIN(b.size.height - hs / 2, pts[i].y));
        [h appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(hx - hs / 2, hy - hs / 2, hs, hs)]];
        CGFloat cs = 2.2;
        [core appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(hx - cs / 2, hy - cs / 2, cs, cs)]];
    }
    _handles.path = h.CGPath;
    _handlesCore.path = core.CGPath;
    if (glowOn) {
        _handlesGlow.path = h.CGPath;
        CGPathRef handlesStroke = CGPathCreateCopyByStrokingPath(h.CGPath,
            NULL, 2.7, kCGLineCapRound, kCGLineJoinRound, 10.0);
        _handlesGlow.shadowPath = handlesStroke;
        CGPathRelease(handlesStroke);
    }
    }

    // 三分辅助线（拖动时显示；非拖动不建路径）
    if (!_dragging) {
        CGFloat scale0 = UIScreen.mainScreen.scale;
        NSInteger pxW = (NSInteger)lround(_sel.size.width * scale0);
        NSInteger pxH = (NSInteger)lround(_sel.size.height * scale0);
        if (pxW != _lastCardPxW || pxH != _lastCardPxH) {
            _lastCardPxW = pxW; _lastCardPxH = pxH;
            _cardSizeLabel.text = [NSString stringWithFormat:@"%ld × %ld px",
                (long)pxW, (long)pxH];
        }
        return;
    }
    UIBezierPath *g = [UIBezierPath bezierPath];
    for (int i = 1; i <= 2; i++) {
        CGFloat x = _sel.origin.x + _sel.size.width * i / 3.0;
        [g moveToPoint:CGPointMake(x, _sel.origin.y)];
        [g addLineToPoint:CGPointMake(x, CGRectGetMaxY(_sel))];
        CGFloat y = _sel.origin.y + _sel.size.height * i / 3.0;
        [g moveToPoint:CGPointMake(_sel.origin.x, y)];
        [g addLineToPoint:CGPointMake(CGRectGetMaxX(_sel), y)];
    }
    _guides.path = g.CGPath;

    // 尺寸并入动作卡片顶行左侧，拖动实时更新（不再单独悬浮标签）；
    // 像素尺寸未变（整框移动）不重复格式化/赋文本触发重绘。
    CGFloat scale = UIScreen.mainScreen.scale;
    NSInteger pxW = (NSInteger)lround(_sel.size.width * scale);
    NSInteger pxH = (NSInteger)lround(_sel.size.height * scale);
    if (pxW != _lastCardPxW || pxH != _lastCardPxH) {
        _lastCardPxW = pxW; _lastCardPxH = pxH;
        _cardSizeLabel.text = [NSString stringWithFormat:@"%ld × %ld px",
            (long)pxW, (long)pxH];
    }
}

// 动作卡片跟随选区：观看者下方优先，放不下放上方，再不行
// 钳进屏内（压底部条时底部条让位）。中途转手机后卡片转到
// 观看者方向、贴选区的观看者下/上侧，选区本身不动。
- (void)layoutBarAnimated:(BOOL)animated {
    if (!_bar) return;
    _branch.hidden = YES;
    if (_instant) { _bar.hidden = YES; return; }
    CGRect b = self.bounds;
    BOOL sideways = [self chromeSideways];
    CGFloat viewerW = sideways ? b.size.height : b.size.width;
    CGFloat barH = STCardHeaderH + 1 + STCardToolsH, gap = 12;
    CGFloat barW = MIN(viewerW - 16,
                       MAX(320.0, MIN((CGFloat)_barButtonCount, 7.0) * STCardButtonW + 16));
    barW = MIN(barW, viewerW - 16);
    if (!_hasSel) {
        // 无选区不显示动作卡片（底部常驻条承担关闭/全屏/长截图）。
        _bar.hidden = YES;
        [self updateBottomBarYieldAnimated:YES]; // 选区消失恢复底部条
        return;
    }
    // 卡片占位尺寸（会话坐标，横置时宽高互换）。
    CGSize footprint = sideways ? CGSizeMake(barH, barW)
                                : CGSizeMake(barW, barH);
    CGPoint selCenter = CGPointMake(CGRectGetMidX(_sel),
                                    CGRectGetMidY(_sel));
    CGPoint down = [self viewerDownVector];
    // 选区在观看者上下方向的半 extent。
    CGFloat selHalfDown = sideways ? _sel.size.width / 2
                                   : _sel.size.height / 2;
    CGFloat offset = selHalfDown + gap + barH / 2;
    CGPoint below = CGPointMake(selCenter.x + down.x * offset,
                                selCenter.y + down.y * offset);
    CGPoint above = CGPointMake(selCenter.x - down.x * offset,
                                selCenter.y - down.y * offset);
    // 候选中心钳进屏内（占位留 8pt 边）；未钳动即完整放得下。
    CGPoint (^clamped)(CGPoint) = ^CGPoint(CGPoint c) {
        c.x = MAX(footprint.width / 2 + 8,
                  MIN(b.size.width - footprint.width / 2 - 8, c.x));
        c.y = MAX(footprint.height / 2 + 8,
                  MIN(b.size.height - footprint.height / 2 - 8, c.y));
        return c;
    };
    CGPoint center;
    if (_chromeRotation == 0) {
        // 原逻辑：卡片可下移进底部条区域（底边与底部条底边
        // 齐平），压住时底部条淡出让位，不被迫跳上方。
        CGRect bb = [self bottomBarFrame];
        CGFloat bottomLimit = CGRectIsNull(bb) ? b.size.height - 8
                                               : CGRectGetMaxY(bb);
        CGFloat x = MAX(8, MIN(b.size.width - barW - 8,
                               CGRectGetMidX(_sel) - barW / 2));
        CGFloat yBelow = CGRectGetMaxY(_sel) + gap;
        CGFloat yAbove = _sel.origin.y - gap - barH;
        CGFloat y;
        if (yBelow + barH <= bottomLimit) y = yBelow;
        else if (yAbove >= 8) y = yAbove;
        else y = MAX(8, bottomLimit - barH);
        center = CGPointMake(x + barW / 2, y + barH / 2);
    } else if (CGPointEqualToPoint(clamped(below), below)) {
        center = below;
    } else if (CGPointEqualToPoint(clamped(above), above)) {
        center = above;
    } else {
        center = clamped(below);
    }
    // 不做 frame 动画：与 alpha 入场动画叠加时会出现图标/标签双影。
    [_bar.layer removeAllAnimations];
    _bar.transform = CGAffineTransformIdentity;
    _bar.bounds = CGRectMake(0, 0, barW, barH);
    _bar.center = center;
    _bar.transform = CGAffineTransformMakeRotation(_chromeRotation);
    _cardClip.frame = _bar.bounds;
    // 按真尺寸钳圆弧（宽变窄时也不超短边一半）。
    CGFloat clampedRadius = STClampedBarCornerRadius(
        STActionCardCornerRadius(), _bar.bounds.size);
    _bar.layer.cornerRadius = clampedRadius;
    _cardClip.layer.cornerRadius = clampedRadius;
    // 卡片宽/图标缩放未变时内容 frame 不用重排（每次松手
    // showBar 都全量遍历按键设 frame 是动作卡片迟滞一环）；
    // 让位判定仍每次跑。
    if (barW == _lastBarContentW &&
        _buttonIconScale == _lastBarContentScale &&
        _buttonDisplayMode == _lastBarDisplayMode) {
        [self updateBottomBarYieldAnimated:YES];
        return;
    }
    _lastBarContentW = barW;
    _lastBarContentScale = _buttonIconScale;
    _lastBarDisplayMode = _buttonDisplayMode;

    // 顶行：左尺寸，右历史 + 关闭✕。
    CGFloat rightX = barW - 8;
    // 顶行历史/关闭同随显示模式：纯图标只图标、纯文字只文字居中
    // （字号共用图标大小缩放）、图标+文字历史图标+文字、关闭只图标。
    CGFloat headerH = STCardHeaderH - 4;
    CGFloat closeW = (_buttonDisplayMode == 1) ? 56.0 : 40.0;
    if (_cardCloseButton) {
        _cardCloseButton.frame = CGRectMake(rightX - closeW, 2, closeW, headerH);
        for (UIView *sub in _cardCloseButton.subviews) {
            if ([sub isKindOfClass:UIImageView.class]) {
                sub.hidden = (_buttonDisplayMode == 1);
                CGFloat s = 22.0 * _buttonIconScale;
                sub.frame = CGRectMake((closeW - s) / 2.0, (headerH - s) / 2.0, s, s);
            } else if ([sub isKindOfClass:UILabel.class]) {
                UILabel *lb = (UILabel *)sub;
                lb.hidden = (_buttonDisplayMode != 1);
                lb.textAlignment = NSTextAlignmentCenter;
                lb.font = [UIFont systemFontOfSize:15.0 * _buttonIconScale
                                            weight:UIFontWeightSemibold];
                lb.frame = CGRectMake(0, 0, closeW, headerH);
            }
        }
        rightX -= closeW + 4;
    }
    CGFloat histW = (_buttonDisplayMode == 0) ? 40.0 :
                    ((_buttonDisplayMode == 1) ? 56.0 : 78.0);
    if (_cardHistoryButton) {
        _cardHistoryButton.frame = CGRectMake(rightX - histW, 2, histW, headerH);
        for (UIView *sub in _cardHistoryButton.subviews) {
            if ([sub isKindOfClass:UIImageView.class]) {
                sub.hidden = (_buttonDisplayMode == 1);
                CGFloat s = 22.0 * _buttonIconScale;
                CGFloat cx = (_buttonDisplayMode == 0) ? histW / 2.0 : 15.0;
                sub.frame = CGRectMake(MAX(0.0, cx - s / 2.0),
                                       (headerH - s) / 2.0, s, s);
            } else if ([sub isKindOfClass:UILabel.class]) {
                UILabel *lb = (UILabel *)sub;
                lb.hidden = (_buttonDisplayMode == 0);
                lb.textAlignment = (_buttonDisplayMode == 1)
                    ? NSTextAlignmentCenter : NSTextAlignmentLeft;
                lb.font = [UIFont systemFontOfSize:15.0 * _buttonIconScale
                                            weight:UIFontWeightSemibold];
                lb.frame = (_buttonDisplayMode == 1)
                    ? CGRectMake(0, 0, histW, headerH)
                    : CGRectMake(30, 0, 48, headerH);
            }
        }
        rightX -= histW + 4;
    }
    _cardSizeLabel.frame = CGRectMake(18, 0, MAX(60, rightX - 18), STCardHeaderH);
    _cardDivider.frame = CGRectMake(16, STCardHeaderH, barW - 32, 0.5);

    // 工具行：按键少时居中，超出卡片宽度横向滚动。
    _barScroll.frame = CGRectMake(0, STCardHeaderH + 1, barW, STCardToolsH);
    CGFloat contentW = (CGFloat)_barButtonCount * STCardButtonW;
    CGFloat startX = contentW < barW ? (barW - contentW) / 2.0 : 8.0;
    NSUInteger slot = 0, sepSlot = 0;
    for (UIView *v in _barScroll.subviews) {
        if (![v isKindOfClass:UIButton.class]) { // 竖分隔线随按键居中偏移
            sepSlot++;
            v.frame = CGRectMake(startX + sepSlot * STCardButtonW - 0.25,
                                 10, 0.5, STCardToolsH - 20);
            continue;
        }
        v.frame = CGRectMake(startX + slot * STCardButtonW, 0,
                             STCardButtonW, STCardToolsH);
        [self layoutButtonContent:(UIButton *)v
                            width:STCardButtonW height:STCardToolsH];
        slot++;
    }
    _barScroll.contentSize = CGSizeMake(startX + contentW + 8, STCardToolsH);
    [self updateBottomBarYieldAnimated:YES];
}

- (void)showBar {
    if (_shotKeepFrameOnly) { if (_bar) _bar.hidden = YES; return; }
    if (_instant || !_hasSel) { [self hideBar]; return; }
    if (!_bar) { [self buildBar]; [self applyAppearance]; }
    BOOL wasHidden = _bar.hidden;
    if (wasHidden) {
        [_bar.layer removeAllAnimations];
        _barScroll.contentOffset = CGPointZero;
        _bar.hidden = NO; // 先显示再 layout，让位判定才看得到卡片
        _bar.alpha = 1; // 直接显示，不做 alpha 动画（防重影）
        _branch.hidden = YES; // 卡片式无分支线
    }
    [self layoutBarAnimated:!wasHidden];
}

- (void)hideBar {
    _bar.hidden = YES;
    _branch.hidden = YES;
    [self updateBottomBarYieldAnimated:YES]; // 卡片隐藏后按选区距离重算（贴近仍淡出，远离才恢复）
}

- (void)actionTapped:(UIButton *)sender {
    if (sender.tag == STActionURL && _urlLongPressFired) {
        _urlLongPressFired = NO; // 长按已触发，松手点按不重复走点按链接
        return;
    }
    if (!_hasSel && sender.tag != STActionCloseCrop &&
        sender.tag != STActionHistory) return;
    if (self.onAction) self.onAction(sender.tag, _sel);
}
- (void)recordButtonLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        if (!_hasSel) return;
        _urlLongPressFired = YES; // 松手点按不重复走点按录屏
        if (self.onAction) self.onAction(STActionRecordFramed, _sel);
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STCropView *strong = weakSelf;
            if (strong) strong->_urlLongPressFired = NO;
        });
    }
}
- (void)urlButtonLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        // 动作 URL 要选区；底部 URL 全屏作用、无选区照常。
        BOOL fromBottomBar = gesture.view.superview == _bottomBar;
        if (!_hasSel && !fromBottomBar) return;
        _urlLongPressFired = YES;
        if (self.onAction)
            self.onAction(STActionURLLong, fromBottomBar ? self.bounds : _sel);
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        // 松手后短等点按来消费标记；滑出按键无点按时清掉，
        // 免误吞下一次点按（长按多久都不提前清）。
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STCropView *strong = weakSelf;
            if (strong) strong->_urlLongPressFired = NO;
        });
    }
}

// ------------------------------------------------ 手势

- (CGPoint)boundedPoint:(CGPoint)p {
    return CGPointMake(MAX(0, MIN(self.bounds.size.width, p.x)),
                       MAX(0, MIN(self.bounds.size.height, p.y)));
}

- (STDragEdge)edgeAtPoint:(CGPoint)p {
    if (!_hasSel) return STDragNew;
    // Clippa 式：按住框内拖动移动选区，拖边/拖角才缩放。
    // 角热区 30pt 方块优先；边热区向内 20pt、向外 16pt——全屏时四边
    // 在屏内仍可抓拖小，框内其余区域（含贴近边框内侧）按住即移动。
    // 小选区边热区收窄到 12pt，中心移动优先。
    CGFloat minDim = MIN(_sel.size.width, _sel.size.height);
    CGFloat hotIn = minDim < 90.0 ? 12.0 : 20.0;
    CGFloat hotOut = 16.0;
    CGFloat corner = 30.0;
    BOOL nearCornerL = p.x >= _sel.origin.x - hotOut && p.x <= _sel.origin.x + corner;
    BOOL nearCornerR = p.x <= CGRectGetMaxX(_sel) + hotOut && p.x >= CGRectGetMaxX(_sel) - corner;
    BOOL nearCornerT = p.y >= _sel.origin.y - hotOut && p.y <= _sel.origin.y + corner;
    BOOL nearCornerB = p.y <= CGRectGetMaxY(_sel) + hotOut && p.y >= CGRectGetMaxY(_sel) - corner;
    if (nearCornerL && nearCornerT) return STDragLeft | STDragTop;
    if (nearCornerR && nearCornerT) return STDragRight | STDragTop;
    if (nearCornerL && nearCornerB) return STDragLeft | STDragBottom;
    if (nearCornerR && nearCornerB) return STDragRight | STDragBottom;
    BOOL nearL = p.x >= _sel.origin.x - hotOut && p.x <= _sel.origin.x + hotIn;
    BOOL nearR = p.x <= CGRectGetMaxX(_sel) + hotOut && p.x >= CGRectGetMaxX(_sel) - hotIn;
    BOOL nearT = p.y >= _sel.origin.y - hotOut && p.y <= _sel.origin.y + hotIn;
    BOOL nearB = p.y <= CGRectGetMaxY(_sel) + hotOut && p.y >= CGRectGetMaxY(_sel) - hotIn;
    BOOL spanX = p.x >= _sel.origin.x - hotOut && p.x <= CGRectGetMaxX(_sel) + hotOut;
    BOOL spanY = p.y >= _sel.origin.y - hotOut && p.y <= CGRectGetMaxY(_sel) + hotOut;
    if (nearL && spanY) return STDragLeft;
    if (nearR && spanY) return STDragRight;
    if (nearT && spanX) return STDragTop;
    if (nearB && spanX) return STDragBottom;
    if (CGRectContainsPoint(_sel, p)) return STDragMove;
    // 框外拖动 = 重新拉新选区，旧框作废（松手太小才恢复，见 touchesEnded）。
    return STDragNew;
}

- (void)cancelPendingTap {
    if (_pendingTap) { dispatch_block_cancel(_pendingTap); _pendingTap = nil; }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    // 落在动作条/底部常驻条区域的触摸只响应按键（含置灰键），
    // 不触发新框选/双击全屏。
    if ((!_bar.hidden &&
         CGRectContainsPoint(CGRectInset([self barFootprintRect], -4, -4), p)) ||
        (_bottomBar && !_bottomBar.hidden && !_bottomBarYielded &&
         CGRectContainsPoint(CGRectInset([self bottomBarFrame], -4, -4), p))) {
        [self cancelPendingTap];
        _ignoreTouch = YES;
        return;
    }
    NSTimeInterval now = CACurrentMediaTime();
    // 双击 = 全屏选区（先取消上一次单击的延迟动作）
    if (_lastTapTime > 0 && now - _lastTapTime < 0.35 &&
        hypot(p.x - _lastTapPoint.x, p.y - _lastTapPoint.y) < 44) {
        [self cancelPendingTap];
        _lastTapTime = 0;
        _ignoreTouch = YES;
        _sel = self.bounds;
        _hasSel = YES;
        STStoreSelection(_sel);
        [self updateLayers];
        if (_instant) { if (self.onConfirm) self.onConfirm(_sel); }
        else [self showBar];
        return;
    }
    [self cancelPendingTap];
    _ignoreTouch = NO;
    _dragStart = p;
    _dragRect = _sel;
    _hasSelBefore = _hasSel;
    _touchInside = _hasSel && CGRectContainsPoint(_sel, p);
    _edge = [self edgeAtPoint:p];
    _dragging = NO;
    _snapMask = 0;
    _lastMovedSel = CGRectNull;
}

- (void)applySnap {
    CGRect b = self.bounds;
    CGRect r = _sel;
    NSUInteger snapped = 0;
    const CGFloat t = 8;
    if (fabs(r.origin.x) <= t) {
        if (_edge == STDragMove) r.origin.x = 0;
        else { r.size.width += r.origin.x; r.origin.x = 0; }
        snapped |= 1;
    }
    CGFloat dxR = b.size.width - CGRectGetMaxX(r);
    if (fabs(dxR) <= t && r.size.width < b.size.width - 16) {
        if (_edge == STDragMove) r.origin.x += dxR;
        else r.size.width += dxR;
        snapped |= 2;
    }
    if (fabs(r.origin.y) <= t) {
        if (_edge == STDragMove) r.origin.y = 0;
        else { r.size.height += r.origin.y; r.origin.y = 0; }
        snapped |= 4;
    }
    CGFloat dyB = b.size.height - CGRectGetMaxY(r);
    if (fabs(dyB) <= t && r.size.height < b.size.height - 16) {
        if (_edge == STDragMove) r.origin.y += dyB;
        else r.size.height += dyB;
        snapped |= 8;
    }
    if (snapped & ~_snapMask) {
        static UIImpactFeedbackGenerator *gen = nil;
        if (!gen) gen = [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleLight];
        [gen impactOccurred];
        [gen prepare];
    }
    _snapMask = snapped;
    _sel = r;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_ignoreTouch || _edge == STDragNone) return;
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    CGFloat dx = p.x - _dragStart.x, dy = p.y - _dragStart.y;
    if (!_dragging) {
        if (hypot(dx, dy) <= 6) return; // 单击/拖动阈值
        _dragging = YES;
        [self hideBar]; // 拖动中隐藏动作条
        if (_edge == STDragNew) { _sel = CGRectMake(_dragStart.x, _dragStart.y, 0, 0); _hasSel = YES; }
    }
    CGRect b = self.bounds;
    if (_edge == STDragNew) {
        _sel = CGRectStandardize(CGRectMake(_dragStart.x, _dragStart.y, dx, dy));
        _sel = CGRectIntersection(_sel, b);
    } else if (_edge == STDragMove) {
        CGRect r = _dragRect;
        r.origin.x = MAX(0, MIN(b.size.width - r.size.width, r.origin.x + dx));
        r.origin.y = MAX(0, MIN(b.size.height - r.size.height, r.origin.y + dy));
        _sel = r;
    } else {
        // 调整大小：允许拖过对边翻转（normalize），最小 20pt 钳制
        CGFloat x0 = _dragRect.origin.x, x1 = CGRectGetMaxX(_dragRect);
        CGFloat y0 = _dragRect.origin.y, y1 = CGRectGetMaxY(_dragRect);
        if (_edge & STDragLeft) x0 = MAX(0, MIN(b.size.width, x0 + dx));
        if (_edge & STDragRight) x1 = MAX(0, MIN(b.size.width, x1 + dx));
        if (_edge & STDragTop) y0 = MAX(0, MIN(b.size.height, y0 + dy));
        if (_edge & STDragBottom) y1 = MAX(0, MIN(b.size.height, y1 + dy));
        if (_edge & (STDragLeft | STDragRight)) {
            CGFloat anchor = (_edge & STDragLeft) ? CGRectGetMaxX(_dragRect) : _dragRect.origin.x;
            CGFloat moving = (_edge & STDragLeft) ? x0 : x1;
            if (fabs(moving - anchor) < STMinSelection)
                moving = MAX(0, MIN(b.size.width,
                    anchor + (moving >= anchor ? STMinSelection : -STMinSelection)));
            if (_edge & STDragLeft) x0 = moving; else x1 = moving;
        }
        if (_edge & (STDragTop | STDragBottom)) {
            CGFloat anchor = (_edge & STDragTop) ? CGRectGetMaxY(_dragRect) : _dragRect.origin.y;
            CGFloat moving = (_edge & STDragTop) ? y0 : y1;
            if (fabs(moving - anchor) < STMinSelection)
                moving = MAX(0, MIN(b.size.height,
                    anchor + (moving >= anchor ? STMinSelection : -STMinSelection)));
            if (_edge & STDragTop) y0 = moving; else y1 = moving;
        }
        _sel = CGRectStandardize(CGRectMake(x0, y0, x1 - x0, y1 - y0));
    }
    CGRect selBeforeSnap = _sel;
    [self applySnap];
    if (CGRectEqualToRect(selBeforeSnap, _sel) && _dragging &&
        _hasSel) {
        // 高刷新率下同一位置的重复 move 事件：选区没变就不
        // 重建全部图层路径。
        if (CGRectEqualToRect(_lastMovedSel, _sel)) return;
        _lastMovedSel = _sel;
    }
    [self updateLayers];
    // 拖动中实时重算底部条让位：选区一贴近底部按键就淡出消失，
    // 拖远淡回（拖动中动作卡片隐藏，只看选区距离）。
    [self updateBottomBarYieldAnimated:YES];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_ignoreTouch) { _ignoreTouch = NO; return; }
    CGPoint p = [self boundedPoint:[touches.anyObject locationInView:self]];
    BOOL wasDragging = _dragging;
    _dragging = NO;
    _edge = STDragNone;
    if (!wasDragging) {
        if (_instant) {
            // 即时模式（Snapper）：松手即贴/即取消，不等双击判定。
            if (_touchInside && _hasSel) { if (self.onConfirm) self.onConfirm(_sel); }
            else if (self.onCancel) self.onCancel();
            return;
        }
        // 单击：框内确认贴图（延迟 0.32s 等双击全屏判定）；框外不取消，
        // 标准/冻结只能点关闭按键取消（用户要求）。框外单击仅记录时刻
        // 供双击全屏判定，拖动框外仍重新拉框。
        _lastTapTime = CACurrentMediaTime();
        _lastTapPoint = p;
        if (!(_touchInside && _hasSel)) return;
        CGRect rect = _sel;
        __weak typeof(self) weakSelf = self;
        _pendingTap = dispatch_block_create(0, ^{
            STCropView *strong = weakSelf;
            if (!strong) return;
            strong->_pendingTap = nil;
            if (strong.onConfirm) strong.onConfirm(rect);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), _pendingTap);
        return;
    }
    if (_sel.size.width < STMinSelection || _sel.size.height < STMinSelection) {
        if (_instant) { // 即时模式拖太小 = 取消（Snapper grabOrDismiss）
            if (self.onCancel) self.onCancel();
            return;
        }
        _sel = _dragRect; // 太小的新框选：恢复原选区
        _hasSel = _hasSelBefore;
        [self updateLayers];
        [self showBar];
        return;
    }
    _lastTapTime = 0;
    STStoreSelection(_sel);
    [self updateLayers];
    if (_instant) { if (self.onConfirm) self.onConfirm(_sel); }
    else [self showBar];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragging = NO;
    _edge = STDragNone;
    _ignoreTouch = NO;
    [self cancelPendingTap];
    _sel = _dragRect; // 取消拖动恢复拖前选区，不留半成品框
    _hasSel = _hasSelBefore;
    [self updateLayers];
    [self showBar];
}

- (void)removeFromSuperview {
    [self stopButtonGlowAnimation]; // 会话结束停流动动画，不耗电
    [self cancelPendingTap];
    [super removeFromSuperview];
}
@end

// ------------------------------------------------ 贴图视图实现

@interface STSnapPinView () <UIGestureRecognizerDelegate>
@end

@implementation STSnapPinView {
    UIImageView *_imageView;
    UILabel *_badgeLabel;
    UIButton *_edgeCloseButton;
    CGPoint _panStartCenter;
    CGSize _pinchStartSize;
    UIView *_menuOverlay; // 长按菜单遮罩（图标左/勾选右，自绘仿系统菜单）
    UIView *_menuCard;
    BOOL _edgeCloseArmed; // 松手/甩停后才允许显示，拖动中不显示
}

- (instancetype)initWithImage:(UIImage *)image frame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _image = image;
        _shadowOn = YES;
        self.backgroundColor = UIColor.clearColor;
        self.multipleTouchEnabled = YES;
        _imageView = [[UIImageView alloc] initWithImage:image];
        _imageView.frame = self.bounds;
        // 与复制/保存同一张裁图 1:1 呈现：精确铺满、不裁切、不圆角切角。
        _imageView.contentMode = UIViewContentModeScaleToFill;
        _imageView.clipsToBounds = YES;
        _imageView.layer.cornerRadius = 0;
        _imageView.layer.contentsScale = UIScreen.mainScreen.scale;
        _imageView.layer.minificationFilter = kCAFilterLinear;
        _imageView.layer.magnificationFilter = kCAFilterLinear;
        _imageView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _imageView.userInteractionEnabled = NO;
        [self addSubview:_imageView];
        _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _badgeLabel.font = [UIFont systemFontOfSize:11
                                             weight:UIFontWeightSemibold];
        _badgeLabel.textColor = UIColor.labelColor;
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.backgroundColor = UIColor.secondarySystemBackgroundColor;
        _badgeLabel.layer.cornerRadius = 9;
        _badgeLabel.layer.cornerCurve = kCACornerCurveContinuous;
        _badgeLabel.clipsToBounds = YES;
        _badgeLabel.userInteractionEnabled = NO;
        _badgeLabel.hidden = YES;
        [self addSubview:_badgeLabel];
        // 极限边缘关闭键：贴图拖/甩到屏幕极限边缘时显示，点它关闭；
        // 离开边缘自动隐藏（见 updateEdgeCloseButton）。
        _edgeCloseButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _edgeCloseButton.frame = CGRectMake(0, 0, 32, 32);
        _edgeCloseButton.backgroundColor = [UIColor colorWithRed:1.0
                                                           green:0.23
                                                            blue:0.19
                                                           alpha:0.95];
        _edgeCloseButton.layer.cornerRadius = 16;
        _edgeCloseButton.layer.borderWidth = 1.5;
        _edgeCloseButton.layer.borderColor = UIColor.whiteColor.CGColor;
        _edgeCloseButton.layer.shadowColor = UIColor.blackColor.CGColor;
        _edgeCloseButton.layer.shadowOpacity = 0.35;
        _edgeCloseButton.layer.shadowRadius = 4;
        _edgeCloseButton.layer.shadowOffset = CGSizeMake(0, 1);
        [_edgeCloseButton setImage:STResolvedButtonIcon(@"close", NULL)
                          forState:UIControlStateNormal];
        _edgeCloseButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
        _edgeCloseButton.imageEdgeInsets = UIEdgeInsetsMake(7, 7, 7, 7);
        _edgeCloseButton.hidden = YES;
        [_edgeCloseButton addTarget:self action:@selector(edgeCloseTapped)
                   forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_edgeCloseButton];
        [self applyShadow];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        [self addGestureRecognizer:pan];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePinch:)];
        pinch.delegate = self;
        [self addGestureRecognizer:pinch];

        UITapGestureRecognizer *triple = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleTripleTap:)];
        triple.numberOfTapsRequired = 3;
        [self addGestureRecognizer:triple];
        UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleDoubleTap:)];
        dbl.numberOfTapsRequired = 2;
        [dbl requireGestureRecognizerToFail:triple]; // 三击保存优先于双击关闭
        [self addGestureRecognizer:dbl];

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleLongPress:)];
        lp.minimumPressDuration = 0.45;
        lp.allowableMovement = 12;
        lp.delegate = self;
        [self addGestureRecognizer:lp];
    }
    return self;
}

- (void)applyShadow {
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = _shadowOn ? 0.35f : 0.0f;
    self.layer.shadowRadius = 12;
    self.layer.shadowOffset = CGSizeMake(0, 4);
    // 套壳显示图壳外透明：矩形 shadowPath 会在透明区投下黑块影，
    // 改按图 alpha 投影（贴图尺寸小，代价可接受）。
    self.layer.shadowPath = _displayImage ? nil
        : [UIBezierPath bezierPathWithRect:self.bounds].CGPath;
}

- (void)setDisplayImage:(UIImage *)displayImage {
    _displayImage = displayImage;
    _imageView.image = displayImage ?: _image;
    [self applyShadow];
}

- (void)setShadowOn:(BOOL)shadowOn {
    _shadowOn = shadowOn;
    [self applyShadow];
}

- (void)setBadgeText:(NSString *)badgeText {
    _badgeText = [badgeText copy];
    _badgeLabel.text = badgeText;
    _badgeLabel.hidden = badgeText.length == 0;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _imageView.frame = self.bounds;
    if (_shadowOn || self.layer.shadowOpacity > 0) [self applyShadow];
    if (!_badgeLabel.hidden) {
        [_badgeLabel sizeToFit];
        CGFloat bw = _badgeLabel.frame.size.width + 16;
        _badgeLabel.frame = CGRectMake(8, 8, bw, 20);
        [self bringSubviewToFront:_badgeLabel];
    }
    [self updateEdgeCloseButton];
}

// 拖动/捏合的中心约束（boundedCenter 式）：任一方向至少留 44pt
// 可见，贴图不被拖/缩到完全出屏找不回，极限边缘关闭图标始终可达。
- (CGPoint)boundedCenter:(CGPoint)center {
    UIView *parent = self.superview;
    if (!parent) return center;
    CGRect b = parent.bounds;
    CGFloat hw = self.bounds.size.width / 2, hh = self.bounds.size.height / 2;
    CGFloat keep = 44.0;
    center.x = MAX(-hw + keep, MIN(b.size.width + hw - keep, center.x));
    center.y = MAX(-hh + keep, MIN(b.size.height + hh - keep, center.y));
    return center;
}

- (void)edgeCloseTapped {
    if (self.onAction) self.onAction(STActionClosePin, self);
}

// 极限边缘判定（收紧）：仅当贴图某侧真正抵达拖动钳制极限——该轴
// 尺寸 >45 且只剩 <=45pt 在屏内（boundedCenter 保留 44pt）——才
// 显示关闭图标。矮/窄贴图本身 <=45 的轴不参与判定（旧版矮图高度
// <=48 在屏中央也误出关闭键）。且须松手/甩停后（_edgeCloseArmed），
// 普通拖动/捏合过程中不显示。
- (void)updateEdgeCloseButton {
    UIView *parent = self.superview;
    if (!parent || !_edgeCloseButton) return;
    CGRect b = parent.bounds;
    CGRect f = self.frame;
    CGRect visible = CGRectIntersection(f, b);
    if (!_edgeCloseArmed || CGRectIsEmpty(visible)) {
        _edgeCloseButton.hidden = YES;
        return;
    }
    CGFloat limit = 45.0; // 钳制保留 44pt + 1pt 容差
    BOOL atLimitX = f.size.width > limit &&
        visible.size.width <= limit &&
        (CGRectGetMinX(f) < 0 || CGRectGetMaxX(f) > b.size.width);
    BOOL atLimitY = f.size.height > limit &&
        visible.size.height <= limit &&
        (CGRectGetMinY(f) < 0 || CGRectGetMaxY(f) > b.size.height);
    BOOL atLimit = atLimitX || atLimitY;
    _edgeCloseButton.hidden = !atLimit;
    if (!atLimit) return;
    CGFloat side = 32.0;
    CGFloat cx = MIN(MAX(CGRectGetMidX(visible), f.origin.x + side / 2 + 4),
                     CGRectGetMaxX(f) - side / 2 - 4);
    CGFloat cy = MIN(MAX(CGRectGetMidY(visible), f.origin.y + side / 2 + 4),
                     CGRectGetMaxY(f) - side / 2 - 4);
    _edgeCloseButton.center = CGPointMake(cx - f.origin.x, cy - f.origin.y);
    [self bringSubviewToFront:_edgeCloseButton];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self.superview bringSubviewToFront:self]; // 点中置顶（不等拖动）
    [super touchesBegan:touches withEvent:event];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
       shouldReceiveTouch:(UITouch *)touch {
    if (_edgeCloseButton && !_edgeCloseButton.hidden &&
        [touch.view isDescendantOfView:_edgeCloseButton])
        return NO; // 关闭图标点按不被拖动/缩放手势抢走
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return ([g isKindOfClass:UIPanGestureRecognizer.class] &&
            [other isKindOfClass:UIPinchGestureRecognizer.class]) ||
           ([g isKindOfClass:UIPinchGestureRecognizer.class] &&
            [other isKindOfClass:UIPanGestureRecognizer.class]);
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    UIView *parent = self.superview;
    if (!parent || _menuOverlay) return; // 菜单开着不拖图
    if (g.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:self]; // 点中置顶
        _panStartCenter = self.center;
        _edgeCloseArmed = NO; // 拖动中不显示关闭键
        _edgeCloseButton.hidden = YES;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:parent];
        self.center = [self boundedCenter:
            CGPointMake(_panStartCenter.x + t.x, _panStartCenter.y + t.y)];
        _edgeCloseButton.hidden = YES; // 拖动中不显示，松手停稳再判定
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        CGPoint v = [g velocityInView:parent];
        CGRect b = parent.bounds;
        // 甩出不再直接飞走消失：按速度投影后钳到极限边缘停住，
        // 显示关闭按键图标，点它才关闭；拖回屏内图标消失。
        CGPoint target = self.center;
        if (hypot(v.x, v.y) > 900) {
            target.x += v.x * 0.22;
            target.y += v.y * 0.22;
        }
        CGFloat hw = self.bounds.size.width / 2, hh = self.bounds.size.height / 2;
        CGFloat keep = 44.0; // 极限边缘至少留 44pt 可见（含关闭图标）
        target.x = MAX(-hw + keep, MIN(b.size.width + hw - keep, target.x));
        target.y = MAX(-hh + keep, MIN(b.size.height + hh - keep, target.y));
        if (!CGPointEqualToPoint(target, self.center)) {
            [UIView animateWithDuration:0.28
                                  delay:0
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{ self.center = target; }
                             completion:^(BOOL finished) {
                                 _edgeCloseArmed = YES;
                                 [self updateEdgeCloseButton];
                             }];
        } else {
            _edgeCloseArmed = YES; // 松手停稳后才判定极限边缘
            [self updateEdgeCloseButton];
        }
    }
}

- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    UIView *parent = self.superview;
    if (!parent || _menuOverlay) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        [parent bringSubviewToFront:self];
        _pinchStartSize = self.bounds.size;
        _edgeCloseArmed = NO;
        _edgeCloseButton.hidden = YES;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (_pinchStartSize.width < 1 || _pinchStartSize.height < 1) return;
        CGFloat maxW = parent.bounds.size.width * 2;
        CGFloat w = MAX(40, MIN(maxW, _pinchStartSize.width * g.scale));
        CGFloat ratio = w / _pinchStartSize.width;
        CGPoint center = self.center; // 以中心缩放（pinchCenter/pinchSize 式）
        self.bounds = CGRectMake(0, 0, w, _pinchStartSize.height * ratio);
        self.center = [self boundedCenter:center];
        _edgeCloseButton.hidden = YES; // 捏合中不显示
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        _edgeCloseArmed = YES;
        [self updateEdgeCloseButton];
    }
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)g {
    if (self.onAction) self.onAction(STActionClosePin, self);
}

- (void)handleTripleTap:(UITapGestureRecognizer *)g {
    if (self.onAction) self.onAction(STActionSaveAndClosePin, self);
}

// 长按菜单：系统 UIMenu 图标固定在右、勾选在左，改不了左右。
// 按夕熙要求图标放文字左边、打勾放右边，改自绘仿系统菜单：
// 毛玻璃卡片、44pt 行、分隔线、destructive 红字，行为与原菜单一致
// （阴影开关保留贴图，其余动作照常经 onAction 关闭贴图）。
- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || _menuOverlay) return;
    [self.superview bringSubviewToFront:self];
    [self showPinMenuAtPoint:[g locationInView:self.superview]];
}

- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview && _menuOverlay) { // 贴图被移除，菜单一并收
        [_menuOverlay removeFromSuperview];
        _menuOverlay = nil;
        _menuCard = nil;
    }
}

- (void)showPinMenuAtPoint:(CGPoint)point {
    UIView *parent = self.superview;
    if (!parent) return;
    NSArray *items = @[
        @[@"复制", @"copy", @(STActionCopy), @NO, @NO],
        @[@"保存", @"save", @(STActionSave), @NO, @NO],
        @[@"分享", @"share", @(STActionShare), @NO, @NO],
        @[@"编辑", @"edit", @(STActionEdit), @NO, @NO],
        @[@"套壳", @"frame", @(STActionFrame), @NO, @NO],
        @[@"OCR", @"ocr", @(STActionOCR), @NO, @NO],
        @[@"扫码", @"qrcode", @(STActionScan), @NO, @NO],
        @[_shadowOn ? @"关闭阴影" : @"开启阴影", @"shadow",
          @(STActionToggleShadow), @NO, @(_shadowOn)],
        @[@"关闭此图", @"close", @(STActionClosePin), @YES, @NO],
        @[@"关闭全部", @"trash", @(STActionCloseAllPins), @YES, @NO],
    ];
    CGFloat rowH = 44, menuW = 250;
    CGFloat menuH = rowH * items.count;
    _menuOverlay = [[UIView alloc] initWithFrame:parent.bounds];
    _menuOverlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.18];
    _menuOverlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(pinMenuOverlayTapped:)];
    dismissTap.cancelsTouchesInView = NO; // 不抢行按钮的点按
    [_menuOverlay addGestureRecognizer:dismissTap];

    UIVisualEffectView *card = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect
            effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    card.layer.cornerRadius = 14;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.25;
    card.layer.shadowRadius = 18;
    card.layer.shadowOffset = CGSizeMake(0, 6);
    // 锚在长按点附近：优先下方，放不下翻上方，整体钳进屏内。
    CGFloat x = MIN(MAX(point.x - menuW / 2, 12),
                    MAX(parent.bounds.size.width - menuW - 12, 12));
    CGFloat y = point.y + 12;
    if (y + menuH > parent.bounds.size.height - 12)
        y = point.y - menuH - 12;
    y = MIN(MAX(y, 12),
            MAX(parent.bounds.size.height - menuH - 12, 12));
    card.frame = CGRectMake(x, y, menuW, menuH);
    _menuCard = card;

    for (NSUInteger i = 0; i < items.count; i++) {
        NSArray *item = items[i];
        BOOL destructive = [item[3] boolValue];
        BOOL checked = [item[4] boolValue];
        UIColor *tint = destructive ? UIColor.systemRedColor
                                    : UIColor.labelColor;
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(0, i * rowH, menuW, rowH);
        row.tag = [item[2] integerValue];
        // 图标在文字左边
        BOOL customIcon = NO;
        UIImage *raw = STResolvedButtonIcon(item[1], &customIcon);
        CGFloat menuScale = customIcon
            ? MAX(CGImageGetWidth(raw.CGImage) / 24.0, 1.0) : 3.0;
        UIImage *menuIcon = raw.CGImage
            ? [[UIImage imageWithCGImage:raw.CGImage scale:menuScale
                             orientation:UIImageOrientationUp]
                  imageWithRenderingMode:customIcon
                      ? UIImageRenderingModeAlwaysOriginal
                      : UIImageRenderingModeAlwaysTemplate]
            : nil;
        UIImageView *iconView = [[UIImageView alloc] initWithImage:menuIcon];
        iconView.frame = CGRectMake(16, (rowH - 24) / 2, 24, 24);
        iconView.contentMode = UIViewContentModeScaleAspectFit;
        iconView.tintColor = tint;
        iconView.userInteractionEnabled = NO;
        [row addSubview:iconView];
        UILabel *title = [[UILabel alloc]
            initWithFrame:CGRectMake(52, 0, menuW - 52 - 44, rowH)];
        title.text = item[0];
        title.font = [UIFont systemFontOfSize:16];
        title.textColor = tint;
        title.userInteractionEnabled = NO;
        [row addSubview:title];
        if (checked) { // 打勾在右边
            UILabel *check = [[UILabel alloc]
                initWithFrame:CGRectMake(menuW - 44, 0, 28, rowH)];
            check.text = @"✓";
            check.font = [UIFont systemFontOfSize:16
                                           weight:UIFontWeightSemibold];
            check.textColor = UIColor.labelColor;
            check.textAlignment = NSTextAlignmentRight;
            check.userInteractionEnabled = NO;
            [row addSubview:check];
        }
        if (i + 1 < items.count) {
            UIView *sep = [[UIView alloc]
                initWithFrame:CGRectMake(52, rowH - 0.5, menuW - 52, 0.5)];
            sep.backgroundColor = UIColor.separatorColor;
            sep.userInteractionEnabled = NO;
            [row addSubview:sep];
        }
        [row addTarget:self action:@selector(pinMenuRowTouchDown:)
            forControlEvents:UIControlEventTouchDown];
        [row addTarget:self action:@selector(pinMenuRowTouchUp:)
            forControlEvents:UIControlEventTouchUpInside |
                             UIControlEventTouchUpOutside |
                             UIControlEventTouchCancel];
        [row addTarget:self action:@selector(pinMenuRowTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [card.contentView addSubview:row];
    }
    [_menuOverlay addSubview:card];
    [parent addSubview:_menuOverlay];
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    _menuOverlay.alpha = 0;
    card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.2
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self->_menuOverlay.alpha = 1;
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)pinMenuRowTouchDown:(UIButton *)row {
    row.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.18];
}
- (void)pinMenuRowTouchUp:(UIButton *)row {
    row.backgroundColor = UIColor.clearColor;
}

- (void)dismissPinMenuAnimated:(BOOL)animated
                    completion:(void (^)(void))completion {
    UIView *overlay = _menuOverlay;
    if (!overlay) { if (completion) completion(); return; }
    _menuOverlay = nil;
    _menuCard = nil;
    if (!animated) {
        [overlay removeFromSuperview];
        if (completion) completion();
        return;
    }
    [UIView animateWithDuration:0.16 animations:^{
        overlay.alpha = 0;
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
        if (completion) completion();
    }];
}

- (void)pinMenuOverlayTapped:(UITapGestureRecognizer *)g {
    CGPoint p = [g locationInView:_menuOverlay];
    if (_menuCard && CGRectContainsPoint(_menuCard.frame, p)) return;
    [self dismissPinMenuAnimated:YES completion:nil];
}

- (void)pinMenuRowTapped:(UIButton *)row {
    NSInteger action = row.tag;
    __weak typeof(self) weakSelf = self;
    [self dismissPinMenuAnimated:YES completion:^{
        STSnapPinView *strong = weakSelf;
        if (strong && strong.onAction) strong.onAction(action, strong);
    }];
}
@end

// ------------------------------------------------ 管理器

@interface STSnapManager : NSObject <UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching, UIGestureRecognizerDelegate, UITextViewDelegate>
+ (instancetype)shared;
- (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode
              onFinish:(void (^)(UIImage *, CGRect))onFinish
              onCancel:(void (^)(void))onCancel;
- (void)cancelCropNotifying:(BOOL)notify;
- (BOOL)isCropActive;
- (void)pinImage:(UIImage *)image fromRect:(CGRect)rect recordHistory:(BOOL)record;
- (void)closeAllPins;
- (void)openLastSnap;
- (void)showHistory;
- (void)showFullscreenTranslate;
- (void)showFullscreenScan;
- (void)startLongCaptureDirect;
- (void)hideTranslateOverlay;
- (void)addHistoryImage:(UIImage *)image rect:(CGRect)rect kind:(NSString *)kind;
- (void)addHistoryImage:(UIImage *)image rect:(CGRect)rect kind:(NSString *)kind
                pngData:(NSData *)pngData;
- (void)prewarmSessionResources:(STCropView *)crop;
- (void)refreshFrameOverlayCache;
- (UIImage *)cachedFrameOverlayForID:(NSString *)identifier quad:(STQuad *)outQuad;
- (void)storeFrameOverlay:(UIImage *)overlay quad:(STQuad)quad
               identifier:(NSString *)identifier;
- (void)editPin:(STSnapPinView *)pin image:(UIImage *)image;
- (void)applyFrameAndSave:(UIImage *)image region:(BOOL)region;
- (void)applyFrameAndSaveLong:(UIImage *)image;
- (void)saveFramedPNGDataToAlbum:(NSData *)pngData
                      completion:(void (^)(BOOL success))completion;
- (void)registerDarwinNotifications;
- (void)stInstallSileoSailyTranslateIfNeeded;
- (NSString *)stSileoTextAtPoint:(CGPoint)point
                        inWindow:(UIWindow *)window
                         webView:(UIView **)outWebView
                   rejectedShort:(BOOL *)outRejectedShort;
- (void)handleDarwinEvent:(NSString *)event;
- (void)startScrollshotLinkage;
- (void)armScrollshotCopyHistoryWatch;
- (void)pollScrollshotCopyHistoryWatch:(NSUInteger)token left:(NSUInteger)left;
- (void)recordScrollshotCopiedImageIfTall;
- (void)showScrollshotMissingAlert;
- (BOOL)isLandscapeSession;
- (void)showScrollshotLandscapeUnsupportedAlert;
- (UIInterfaceOrientation)prepareWindowForCurrentInterface;
- (void)reconcileInterfaceOrientation;
- (void)applyViewerRotationAnimated:(BOOL)animated;
- (void)refreshViewerRotationFromContentIfIdle;
- (void)relayoutPanelForViewerRotation;
- (void)layoutTranslateChrome;
- (void)handleLockScreen;
- (void)showToast:(NSString *)text;
- (void)showSuccessToast:(NSString *)text;
- (NSAttributedString *)stOCRAttributedText:(NSString *)text;
- (NSAttributedString *)stOCRAttributedText:(NSString *)text
                                 chipsMode:(NSInteger)chipsMode;
- (CGFloat)stOCRFontSize;
- (void)stOCRApplyTranslated:(NSString *)translated
                    original:(NSString *)original
                      inCard:(UIView *)card;
- (NSArray<NSValue *> *)stOCRHighlightRangesForTextView:(UITextView *)tv;
- (void)stOCRApplyHighlights:(NSArray<NSValue *> *)ranges
                  toTextView:(UITextView *)tv
                   lastRange:(NSRange)lastRange;
- (void)stOCRUpdateMultiCopyButtonForTextView:(UITextView *)tv
                                    lastRange:(NSRange)lastRange;
- (void)stOCRLayoutToolbarInCard:(UIView *)card;
- (NSString *)stOCRJoinedSelectionTextForTextView:(UITextView *)tv;
- (void)stOCRUpdateSelectionPreviewForTextView:(UITextView *)tv;
// OCR 真 sheet（照 HammerIt 原理）：tweak 本就以 com.apple.UIKit
// filter 注入所有 UIKit App，OCR 结果由 SpringBoard 经偏好域 +
// Darwin 通知交给前台宿主 App 进程，宿主在自己的 top VC 上
// present 真 UISheetPresentationController——层级、切 App 跟随、
// 旋转、系统手势全是系统 sheet 本身，不再靠 SpringBoard 全局窗
// 降层级/轮询前台模拟。只有桌面（宿主即 SpringBoard 本身）或
// 宿主未应答（未注入/无窗口/正忙）才走本地面板兜底。
- (void)showOCRResult:(NSString *)text
           translated:(NSString *)translated
               notice:(NSString *)notice;
- (BOOL)stOCRPresentHostSheetWithText:(NSString *)text
                           translated:(NSString *)translated
                               notice:(NSString *)notice;
- (void)stOCRLayoutHostSheetCard:(UIView *)card;
- (void)stOCRHostSheetDidDismiss:(UIViewController *)sheet;
- (void)handleOCRHostSheetDarwin;
- (BOOL)stOCRDispatchToHostApp:(NSString *)owner
                          text:(NSString *)text
                    translated:(NSString *)translated
                        notice:(NSString *)notice;
- (void)stOCRClearHostSheetPayload;
- (void)stOCRHostSheetAcked;
- (void)stOCRShowLocalResult:(NSString *)text
                  translated:(NSString *)translated
                      notice:(NSString *)notice;
- (void)stOCRFillCard:(UIView *)card
             withText:(NSString *)text
           translated:(NSString *)translated
               notice:(NSString *)notice;
@end

// OCR 宿主真 sheet 的 VC：只承载卡片并跟随系统 sheet 尺寸
// （detents 拖动/旋转/切 App 全由系统管），卡片内容与交互
// 仍由 STSnapManager 统一填充，与本地兜底面板同一套。
@interface STOCRSheetViewController : UIViewController
    <UISheetPresentationControllerDelegate>
@property(nonatomic, strong) UIView *ocrCard;
// detent 按屏高算的参考尺寸（presenter 窗口尺寸，宽高
// 一起存供横屏低档保底判定）；旋转时更新并
// invalidateDetents 让 resolver 按新方向重算。
@property(nonatomic, assign) CGSize detentReferenceSize;
@end
@implementation STOCRSheetViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    if (self.ocrCard) [self.view addSubview:self.ocrCard];
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (!self.ocrCard) return;
    self.ocrCard.frame = self.view.bounds;
    [[STSnapManager shared] stOCRLayoutHostSheetCard:self.ocrCard];
}
// 旋转/分屏改尺寸：参考尺寸换新值并让系统重算 detent，
// 免 resolver 还拿旧方向屏高算 50%/90%（invalidateDetents
// 是 iOS 16 API，部署目标 15.0，运行时查再调）。
- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:
           (id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size
          withTransitionCoordinator:coordinator];
    // 注意 size 是 sheet 自己视图的新尺寸（高=当前 detent
    // 高），不是屏高，不能拿它当参考；转完读窗口尺寸才是
    // 新方向屏尺寸，再 invalidateDetents 重算。
    UISheetPresentationController *sheetController =
        self.sheetPresentationController;
    if ([sheetController respondsToSelector:
            @selector(invalidateDetents)]) {
        __weak typeof(self) weakSelf = self;
        [coordinator animateAlongsideTransition:nil
            completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
                (void)ctx;
                CGSize windowSize =
                    weakSelf.view.window.bounds.size;
                if (windowSize.height > 1)
                    weakSelf.detentReferenceSize = windowSize;
                ((void (*)(id, SEL))objc_msgSend)(sheetController,
                    @selector(invalidateDetents));
            }];
    }
}
// 下拉关闭（夕熙定：卡片关闭键去掉，照 HammerIt 下拉
// 卡片关闭）：交互式 dismiss 放行，系统 sheet 自己带
// 弹性过渡滑下；50↔90 拖档、点 sheet 外关闭同系统口径。
- (BOOL)presentationControllerShouldDismiss:
    (UIPresentationController *)presentationController {
    (void)presentationController;
    return YES;
}
// 下拉/点外关闭后清状态并作废进行中翻译回调；程序化
// dismiss（复制/链接跳转）走 dismissPanel。
- (void)presentationControllerDidDismiss:
    (UIPresentationController *)presentationController {
    (void)presentationController;
    [[STSnapManager shared] stOCRHostSheetDidDismiss:self];
}
@end

static void STSnapDarwinCallback(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef info) {
    NSString *event = [(__bridge NSString *)name copy];
    // Darwin 回调本就在主 runloop：同步直达省一帧排队（照
    // Snapper 通知即呼出），非主线程才派发。
    if ([NSThread isMainThread])
        [[STSnapManager shared] handleDarwinEvent:event];
    else
        dispatch_async(dispatch_get_main_queue(), ^{
            [[STSnapManager shared] handleDarwinEvent:event];
        });
}

// 水印/套壳素材加载串行锁：STWatermarkLoadImage 与 STBuiltinFrameShell
// 内部是无锁静态缓存，预热（后台）与套壳合成（后台）并发调用会竞态；
// 本文件所有调用都经此锁串行化，合成/编码仍在锁外并行。
static NSLock *STAssetLoadLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
static UIImage *STLoadWatermarkLocked(void) {
    [STAssetLoadLock() lock];
    UIImage *image = STWatermarkLoadImage();
    [STAssetLoadLock() unlock];
    return image;
}

// 编辑器是否已打开（其窗口/VC 在任一窗口层级中）：贴图编辑前先查，
// 已有编辑器时 STShowEditor 会静默忽略新请求，此时绝不能关闭贴图。
static BOOL STEditorIsOpen(void) {
    Class editorClass = NSClassFromString(@"STEditorViewController");
    if (!editorClass) return NO;
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (window.hidden) continue;
        UIViewController *vc = window.rootViewController;
        while (vc) {
            if ([vc isKindOfClass:editorClass]) return YES;
            vc = vc.presentedViewController;
        }
    }
    return NO;
}

@implementation STSnapManager {
    STSnapWindow *_window;
    STPassthroughView *_pinContainer;
    NSMutableArray<STSnapPinView *> *_pins;
    STCropView *_cropView;
    STCropView *_standbyCrop;    // 常驻预建框选层（照 Snapper 复用 cropOverlay）
    CGSize _standbySize;         // 预建时的会话尺寸，触发尺寸不符则弃用现建
    BOOL _standbyScheduled;
    UIImage *_sessionImage;
    CGSize _sessionBoundsSize;   // 会话坐标尺寸（横屏时为横屏尺寸，与窗口竖屏尺寸互换）
    CGFloat _sessionRotation;    // 横屏会话框选层旋转角（0 竖屏，±π/2 横屏）
    CGFloat _viewerRotation;     // 手动兜底角：系统已转窗口时为 0
    UIInterfaceOrientation _desiredInterfaceOrientation;
    BOOL _orientationReconcileScheduled;
    STSnapMode _sessionMode;
    void (^_sessionOnFinish)(UIImage *, CGRect);
    void (^_sessionOnCancel)(void);
    UIView *_panelView;          // 历史 / OCR 本地兜底面板容器（全屏压暗层）
    BOOL _panelIsHammerSheet;    // 本地兜底面板是 OCR sheet 形态（窗口降层级，见 refreshWindowVisibility）
    NSString *_ocrPanelOwnerBundleID; // 本地兜底 OCR 面板所属前台 App（切走隐藏、回来恢复）
    BOOL _ocrPanelSuspended;     // 本地兜底 OCR 面板因切 App/回桌面暂时隐藏
    NSTimer *_ocrPanelOwnerTimer; // 本地兜底 OCR 面板在场时轮询前台 App（0.25 秒）
    UIViewController *_ocrHostSheetVC; // 宿主 App 内真 sheet（仅宿主进程非空）
    NSDictionary *_ocrHostSheetPending; // SB 派发给宿主后等 ack 的兜底载荷（token/text/translated/notice/generation）
    CGFloat _ocrSheetFraction;   // OCR sheet 当前高度比例（低档 50%/横屏保底、高档 90%，拖动中连续）
    CGFloat _ocrSheetDragStartFraction; // sheet 拖动起始比例
    UICollectionView *_historyGrid;
    NSArray<NSDictionary *> *_historyShown;
    UIView *_historyViewer;          // 历史查看页（点图查看，非贴图）
    NSDictionary *_viewerEntry;
    UIImage *_viewerImage;
    UILabel *_toastLabel;
    NSUInteger _toastToken;
    NSUInteger _sessionGeneration;
    BOOL _actionInFlight;
    dispatch_queue_t _historyQueue;
    NSUInteger _lastHistoryRetainCount; // 上次已按此张数清理过（0=未清理）
    NSCache<NSString *, UIImage *> *_historyThumbCache; // 历史缩略图内存缓存
    dispatch_queue_t _historyThumbQueue;                // 缩略图降采样并发队列
    // 套壳询问模式并行状态：弹窗与合成同时进行，点选后直接交付。
    NSUInteger _frameGeneration;
    NSInteger _framePendingChoice; // -1 未选 0 相册 1 粘贴板 2 取消 3 相册与粘贴板
    UIImage *_frameReadyImage;
    NSData *_frameReadyPNG;        // 询问模式预编码 PNG（弹窗期间完成）
    BOOL _frameAskSheetUp;
    BOOL _frameAskPresentFailed;
    // OCR/翻译面板代次：关面板/新请求/新会话作废旧回调，防旧结果重开面板。
    NSUInteger _ocrGeneration;
    BOOL _ocrInFlight;        // OCR（+直达翻译）进行中，连点守卫
    BOOL _translateInFlight;  // 面板内翻译进行中，连点守卫
    BOOL _scanInFlight;       // 扫码进行中，连点守卫
    BOOL _systemTranslatePopupUp; // 系统翻译弹窗已触发（SB 全局窗保活，见 stPresentSystemTranslationPopup）
    NSUInteger _systemTranslatePopupToken; // 弹窗看守代次，防旧看守误清新弹窗标记
    NSString *_systemTranslatePopupText; // 本次弹窗原文（看守超时未弹时重试一次用，弹窗关/失败即清）
    NSDictionary *_systemTranslateDispatchPending; // SB 派发系统翻译弹窗给宿主后等 ack 的载荷（token/text/onFail）
    void (^_systemTranslatePopupFailBlock)(void); // SB 本地触发看守失败时的兜底（译文卡），无则 toast 明说
    UIView *_scanLineView;    // OCR/扫码红色扫描线容器（不挡触摸）
    UIView *_translateOverlayView; // 底部全屏翻译原位覆盖层
    NSString *_translateOwnerBundleID; // 全屏翻译所属前台 App（切走即关译文，不恢复）
    NSTimer *_translateOwnerTimer; // 全屏翻译在场时轮询前台 App（0.25 秒，仅覆盖层在场）
    BOOL _translateSwitcherVisibleBaseline; // 覆盖层上场时多任务窗是否可见（轮询只认不可见→可见的跳变，免误关）
    BOOL _translateSwitcherBaselineKnown; // 上行基线是否读到了（读不到不据此关）
    UILabel *_translateLongPressLabel; // 本次长按的段（防松手误点按它；强引用，关覆盖层时清 nil）
    NSMutableArray<UILabel *> *_translateSelectedLabels; // 已选译文段（不连续点选）
    BOOL _translateSelectMode; // 长按进入点选模式：点段逐个加/减选，不再切换原文
    NSTimeInterval _translateLongPressTime; // 防长按松手误取消选中
    BOOL _translateLongPressActive; // 长按进行中（Began→Ended），点按不许清选中
    BOOL _translateSlideRemoveMode; // 滑选方向：起手段已选一路减选，未选一路加选（长按/直接滑动共用）
    CGPoint _translateSlideLastPoint; // 滑选上次采样点（覆盖层坐标）
    BOOL _translatePanSlideActive; // 已选后直接滑动加/减选进行中（不用再长按）
    BOOL _translatePanSlideModeDecided; // 直接滑动方向已定（空白起手等首个滑到段决定加/减）
    NSInteger _translateAnchorIndex; // 拖选锚点段下标（照 Clippa picker anchor，-1 无）
    NSArray<UILabel *> *_translateSelectionBefore; // 拖选开始前选中集快照（照 Clippa before，拖回可缩选）
    BOOL _translateToolsAtTop; // 选中工具条在顶部/底部（照 Clippa toolsAtTop，拖条过中线吸附）
    // 会话预热防重复 + 套壳素材缓存（预热填充、applyFrameAndSave 复用，
    // 免每次读文件/解码壳图；identifier 变化即失效）。
    BOOL _prewarmInFlight;
    UIImage *_frameOverlayCache;
    STQuad _frameOverlayQuad;
    NSString *_frameOverlayID;
    NSTimeInterval _frameOverlayTime;
    // 滚动长截图联动预检：ping 发出后短等 alive 应答，token 防旧超时误报。
    BOOL _scrollshotPingPending;
    BOOL _scrollshotDirect; // 直达长截图（无框选会话）
    NSUInteger _scrollshotPingToken;
    BOOL _scrollshotAlertUp; // 未装弹窗在场，防连点重复弹窗
    BOOL _sileoTranslateInFlight; // Sileo/Saily 长按翻译进行中，防叠卡/重复翻译
    UILongPressGestureRecognizer *_sileoLongPress; // 只装 Sileo/Saily 进程窗口
    __weak UIWindow *_sileoWindow;
    // 长截图复制进历史守望：发 start 前记粘贴板 changeCount，
    // 之后粘贴板出现新的竖图（长截图成品复制）即记 copy。
    // token 防旧守望与新一轮叠加；10 分钟到点自停。
    NSUInteger _scrollshotCopyWatchToken;
    NSInteger _scrollshotPasteboardChangeCount;
    // AI服务卡片：选区图 + 多轮消息（首轮带图、追问纯文本），
    // 流式增量逐段进卡片；关卡片取消 task 并作废代次。
    UIImage *_aiImage;
    NSMutableArray<NSDictionary *> *_aiMessages;
    NSMutableString *_aiLastAnswer;
    NSURLSessionDataTask *_aiTask;
    NSUInteger _aiGeneration;
}

+ (instancetype)shared {
    static STSnapManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [STSnapManager new]; });
    return manager;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pins = [NSMutableArray array];
        _historyQueue = dispatch_queue_create("com.netskao.screenshottools.snaphistory",
                                              DISPATCH_QUEUE_SERIAL);
        _historyThumbCache = [NSCache new];
        _historyThumbCache.countLimit = 120;
        _historyThumbCache.totalCostLimit = 32 * 1024 * 1024;
        _historyThumbQueue = dispatch_queue_create(
            "com.netskao.screenshottools.snapthumbs",
            dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INITIATED, 0));
        _framePendingChoice = -1;
        // 方向判定读前台界面方向（内容方向），不读物理握持：
        // 桌面竖屏内容横拿触发仍是竖屏会话，横屏游戏才横屏
        // （2026-12-30 视频纠正物理优先判定）。只开启设备方向
        // 生成供抓屏图旋回时定左右符号，不监听方向变化——
        // 会话中途转手机，chrome 跟内容不动，不跟握持转。
        [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
        // 历史缩略图预热：只在 SpringBoard、延迟后台串行把落盘缩略图
        // （旧记录无缩略图则顺手生成落盘）读进内存缓存，打开历史直接
        // 上图、无空白加载。注入其它进程不跑，免每 App 启动都读盘。
        if ([NSProcessInfo.processInfo.processName
                isEqualToString:@"SpringBoard"]) {
            __weak typeof(self) weakSelf = self;
            // 2027-01-02 .ips：管理器在桌面起来前建好时，旧版
            // 1.5 秒就后台预热并碰 UIScreen，SpringBoard 直接
            // abort。跟套壳/arc 预缓存同口径：桌面起来后 15 秒
            // 再跑；管理器在桌面起来后才建（首次触发）则 1.5 秒
            // 照常。15 秒兜底覆盖通知错过（锁屏注入等），预热
            // 本身已不碰 mainScreen，兜底抢跑也不会崩。
            __block BOOL scheduled = NO;
            void (^schedule)(NSTimeInterval) = ^(NSTimeInterval delay) {
                if (scheduled) return;
                scheduled = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(delay * NSEC_PER_SEC)),
                    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        // 先按保留张数清掉超出的最早历史，再预热缩略图，
                        // 免预热刚被删的图（设置在 SpringBoard 不在场时
                        // 改小、或偏好被外部改过，这里兜底清一轮）。
                        STSnapManager *strong = weakSelf;
                        if (!strong) return;
                        dispatch_sync(strong->_historyQueue, ^{
                            [strong pruneHistoryToRetainLimitOnQueue];
                        });
                        [strong prewarmHistoryThumbnails];
                    });
            };
            if (UIApplication.sharedApplication.applicationState ==
                    UIApplicationStateActive) {
                schedule(1.5);
            } else {
                __block id observer = nil;
                observer = [NSNotificationCenter.defaultCenter
                    addObserverForName:
                        UIApplicationDidFinishLaunchingNotification
                                    object:nil
                                     queue:NSOperationQueue.mainQueue
                                usingBlock:^(__unused NSNotification *note) {
                    [NSNotificationCenter.defaultCenter
                        removeObserver:observer];
                    schedule(15.0);
                }];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(15.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [NSNotificationCenter.defaultCenter
                        removeObserver:observer];
                    schedule(0);
                });
            }
        }
    }
    return self;
}

// 当前会话是否为横屏界面：横屏游戏抓屏图为横屏尺寸，会话坐标
// 宽>高且框选层旋转 ±90°；窗口本身横屏时会话尺寸同样宽>高。
// 只看会话不看物理设备方向——竖屏 App 里把手机横过来拿，界面
// 仍是竖屏，长截图照常可用，不误拦。
- (BOOL)isLandscapeSession {
    return _sessionRotation != 0 ||
           _sessionBoundsSize.width > _sessionBoundsSize.height;
}

static CGFloat STNormalizedAngle(CGFloat angle) {
    while (angle > M_PI) angle -= 2 * M_PI;
    while (angle <= -M_PI) angle += 2 * M_PI;
    return angle;
}
// 观看者尺寸（横置时与窗口宽高互换）。
- (CGSize)viewerBoundsSize {
    CGSize size = _window.bounds.size;
    if (fabs(fabs(_viewerRotation) - M_PI_2) < 0.01)
        size = CGSizeMake(size.height, size.width);
    return size;
}

// 无框选/翻译会话时（历史面板、URL 入口、独立 toast）按当前
// 前台界面方向刷新观看者方向，免上次横屏游戏的残留角带到
// 桌面竖屏内容上。会话在场时方向已由触发时界面方向定死。
- (void)refreshViewerRotationFromContentIfIdle {
    if (_cropView || _translateOverlayView) return;
    UIInterfaceOrientation iface =
        [self prepareWindowForCurrentInterface];
    if (!iface) return;
    _viewerRotation = STManualViewerRotation(iface, _window.bounds.size);
}

// 把内容方向套到当前会话各表面：观看者方向恒等于内容方向
// （前台界面方向），框选 chrome 不相对内容旋转，面板按内容
// 尺寸重排，全屏翻译关闭/复制键在内容右上，进度胶囊与已
// 呈现系统弹窗同向。物理握持变化不触发此重排。
- (void)applyViewerRotationAnimated:(BOOL)animated {
    void (^apply)(void) = ^{
        if (self->_cropView)
            self->_cropView.chromeRotation = STNormalizedAngle(
                self->_viewerRotation - self->_sessionRotation);
        [self relayoutPanelForViewerRotation];
        [self layoutTranslateChrome];
        if (self->_toastLabel) {
            UILabel *label = self->_toastLabel;
            CGSize viewer = [self viewerBoundsSize];
            CGFloat w = label.bounds.size.width;
            CGFloat h = label.bounds.size.height;
            // 观看者下方向（窗口坐标）与底部中央位置。
            CGPoint down = CGPointMake(-sin(self->_viewerRotation),
                                       cos(self->_viewerRotation));
            CGFloat dist = viewer.height / 2 - 96 - h / 2;
            label.center = CGPointMake(
                self->_window.bounds.size.width / 2 + down.x * dist,
                self->_window.bounds.size.height / 2 + down.y * dist);
            label.transform =
                CGAffineTransformMakeRotation(self->_viewerRotation);
            (void)w;
        }
        UIViewController *presented =
            self->_window.rootViewController.presentedViewController;
        while (presented.presentedViewController)
            presented = presented.presentedViewController;
        if ([presented isKindOfClass:STSessionAlertController.class])
            ((STSessionAlertController *)presented).sessionRotation =
                (self->_cropView || self->_panelView ||
                 self->_translateOverlayView)
                    ? self->_viewerRotation : 0;
    };
    if (animated)
        [UIView animateWithDuration:0.3
                              delay:0
                            options:UIViewAnimationOptionCurveEaseInOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:apply completion:nil];
    else
        apply();
}

// 会话坐标系全屏 rect（横屏时宽高互换）；动作 rect/选区都在此坐标系。
- (CGRect)sessionBoundsRect {
    CGSize size = _sessionBoundsSize;
    if (size.width < 1 || size.height < 1) size = _window.bounds.size;
    return CGRectMake(0, 0, size.width, size.height);
}

// 会话 rect → 窗口 rect（贴图/分享/扫描线等窗口坐标消费者用）。
- (CGRect)windowRectFromSessionRect:(CGRect)rect {
    if (_sessionRotation == 0 || !_window) return rect;
    CGRect session = [self sessionBoundsRect];
    CGPoint c = CGPointMake(CGRectGetMidX(rect) - session.size.width / 2,
                            CGRectGetMidY(rect) - session.size.height / 2);
    CGFloat cosR = cos(_sessionRotation), sinR = sin(_sessionRotation);
    CGPoint wc = CGPointMake(_window.bounds.size.width / 2 +
                                 c.x * cosR - c.y * sinR,
                             _window.bounds.size.height / 2 +
                                 c.x * sinR + c.y * cosR);
    CGSize size = CGSizeMake(rect.size.height, rect.size.width);
    return CGRectMake(wc.x - size.width / 2, wc.y - size.height / 2,
                      size.width, size.height);
}

// ---------- 窗口 ----------

- (STSnapWindow *)ensureWindow {
    // 必须选前台活跃 scene（与 Overlay 一致）：选错 scene 时窗口能显示
    // 但触摸路由不到，表现为框选拖不动、触摸漏到下层 App。
    UIWindowScene *scene = nil;
    UIWindowScene *fallback = nil;
    for (UIScene *c in UIApplication.sharedApplication.connectedScenes) {
        if (![c isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *s = (UIWindowScene *)c;
        if (s.screen != UIScreen.mainScreen) continue;
        if (!fallback) fallback = s;
        if (s.activationState != UISceneActivationStateForegroundActive) continue;
        scene = s;
        if (s.keyWindow) break;
    }
    if (!scene) scene = fallback;
    if (!scene) return nil;
    if (_window) {
        if (_window.windowScene != scene) _window.windowScene = scene;
        _window.frame = scene.coordinateSpace.bounds;
        return _window;
    }
    STSnapWindow *w = [[STSnapWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 12000;
    w.backgroundColor = UIColor.clearColor;
    STSnapRootViewController *root = [STSnapRootViewController new];
    root.desiredInterfaceOrientation =
        _desiredInterfaceOrientation ?: UIInterfaceOrientationPortrait;
    w.rootViewController = root;
    STPassthroughView *rootView =
        (STPassthroughView *)root.view;
    rootView.frame = w.bounds;
    _pinContainer = [[STPassthroughView alloc] initWithFrame:rootView.bounds];
    _pinContainer.backgroundColor = UIColor.clearColor;
    _pinContainer.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [rootView addSubview:_pinContainer];
    w.pinContainer = _pinContainer;
    w.opaque = NO;
    w.hidden = YES;
    _window = w;
    return w;
}

// StayShot prepareForCurrentInterface：现读前台界面方向，
// 窗口挂当前 scene、根 VC 只声明该方向并请求 scene 几何
// 更新，让系统转窗口。返回方向供调用方算兜底角/会话尺寸。
- (UIInterfaceOrientation)prepareWindowForCurrentInterface {
    if (![self ensureWindow]) return UIInterfaceOrientationUnknown;
    UIInterfaceOrientation iface =
        STForegroundInterfaceOrientation(_window.windowScene);
    if (iface == UIInterfaceOrientationUnknown)
        iface = UIInterfaceOrientationPortrait;
    if (iface != _desiredInterfaceOrientation) {
        _desiredInterfaceOrientation = iface;
        STSnapRootViewController *root =
            (STSnapRootViewController *)_window.rootViewController;
        if ([root isKindOfClass:STSnapRootViewController.class])
            root.desiredInterfaceOrientation = iface;
        STRequestSceneOrientation(_window, iface);
        [_window setNeedsLayout];
        [_window layoutIfNeeded];
    }
    return iface;
}

// hook 到 SpringBoard 方向变化后对账（StayShot 同款）：
// 框选会话取消（选区不保留）、全屏翻译撤层（段会错位）、
// 贴图按 fixedCoordinateSpace 存中心、系统转完换算回新
// 窗口坐标保留；面板保留并按新尺寸重排。
- (void)reconcileInterfaceOrientation {
    if (_orientationReconcileScheduled) return;
    _orientationReconcileScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        strong->_orientationReconcileScheduled = NO;
        if (!strong->_window) return;
        UIInterfaceOrientation iface = STForegroundInterfaceOrientation(
            strong->_window.windowScene);
        if (iface == UIInterfaceOrientationUnknown) return;
        BOOL contentLandscape =
            iface == UIInterfaceOrientationLandscapeLeft ||
            iface == UIInterfaceOrientationLandscapeRight;
        BOOL windowLandscape =
            strong->_window.bounds.size.width >
            strong->_window.bounds.size.height;
        if (iface == strong->_desiredInterfaceOrientation &&
            contentLandscape == windowLandscape)
            return;
        NSMutableArray<NSValue *> *pinCenters = [NSMutableArray array];
        for (STSnapPinView *pin in strong->_pins) {
            CGPoint fixed = [pin.superview convertPoint:pin.center
                toCoordinateSpace:UIScreen.mainScreen.fixedCoordinateSpace];
            [pinCenters addObject:[NSValue valueWithCGPoint:fixed]];
        }
        if (strong->_cropView)
            [strong cancelCropNotifying:YES];
        // 全屏翻译在场时方向变化直接撤层：段会错位，且切到
        // 别的 App 本就该关译文（滑后台关译文口径），不保留。
        if (strong->_translateOverlayView)
            [strong hideTranslateOverlay];
        [strong prepareWindowForCurrentInterface];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *s2 = weakSelf;
            if (!s2 || !s2->_window) return;
            s2->_viewerRotation = STManualViewerRotation(
                iface, s2->_window.bounds.size);
            CGRect b = s2->_window.bounds;
            [s2->_pins enumerateObjectsUsingBlock:
                ^(STSnapPinView *pin, NSUInteger idx, BOOL *stop) {
                if (idx >= pinCenters.count) return;
                CGPoint center = [s2->_pinContainer
                    convertPoint:pinCenters[idx].CGPointValue
                    fromCoordinateSpace:
                        UIScreen.mainScreen.fixedCoordinateSpace];
                center.x = MAX(40, MIN(b.size.width - 40, center.x));
                center.y = MAX(40, MIN(b.size.height - 40, center.y));
                pin.center = center;
            }];
            [s2 applyViewerRotationAnimated:NO];
            [s2 refreshWindowVisibility];
        });
    });
}

- (UIView *)rootView { return _window.rootViewController.view; }

- (void)refreshWindowVisibility {
    // 覆盖层在场标记单点维护：fluid switcher 起手 hook 读它决定
    // 上滑起手是否先关译文。窗口还没建时覆盖层必不在场。
    gSTFullscreenTranslateActive = _translateOverlayView != nil;
    if (!_window) return;
    _window.cropActive = (_cropView != nil);
    // 本地兜底 OCR 面板切 App 暂时隐藏时按无面板算：窗口可
    // 藏、触摸不落它，回到所属 App 取消隐藏后恢复。宿主真
    // sheet 不经此窗，切 App 由系统 sheet 本身跟随。
    UIView *visiblePanel = _ocrPanelSuspended ? nil : _panelView;
    // 全屏翻译切走即销毁（不隐藏保留），在场即按可见算。
    UIView *visibleTranslate = _translateOverlayView;
    _window.panelActive = (visiblePanel != nil ||
                           visibleTranslate != nil);
    // OCR 主路已是宿主 App 内真 sheet（照 HammerIt 原理），
    // 不经此窗。此降层级只服务本地兜底面板（桌面/宿主未
    // 应答）：兜底面板可见期间把共享窗降到状态栏下一档；
    // 关卡片/切 App 隐藏/全屏翻译在场立即恢复高层，贴图/框选
    // 不受影响。淡出关闭期间 _panelView 已置空但标记未清，层
    // 级不跳变，淡完在 dismissPanel completion 里清标记恢复。
    BOOL sheetLevel = _panelIsHammerSheet && !_ocrPanelSuspended &&
                      visibleTranslate == nil;
    UIWindowLevel level = sheetLevel ? UIWindowLevelStatusBar - 1
                                     : UIWindowLevelAlert + 12000;
    if (_window.windowLevel != level) _window.windowLevel = level;
    _window.cropView = _cropView;
    _window.panelView = visibleTranslate ?: visiblePanel; // 翻译覆盖层最上层，触摸先落它
    // 全屏翻译不延后/不禁用系统边缘手势：上滑回后台、横滑
    // 切 App 照常，起手由 fluid switcher 起手 hook 关掉译文、
    // 前台轮询切走即销毁兜底，译文不带走也不恢复。
    // 面板打开时隐藏底部常驻条，面板关闭后恢复（仍在框选会话时）。
    [_cropView setBottomBarHidden:(visiblePanel != nil)];
    // 系统翻译弹窗由系统异步呈现，触发后 presented 可能
    // 还没挂上；标记在场期间按已呈现算，免全局窗被藏掉
    // 连弹窗一起没。标记由看守在弹窗关闭/超时未弹时清。
    BOOL presented = _window.rootViewController.presentedViewController != nil ||
                     _systemTranslatePopupUp;
    BOOL need = _pins.count > 0 || _cropView != nil || visiblePanel != nil ||
                _toastLabel != nil || _scanLineView != nil ||
                visibleTranslate != nil || presented;
    _window.hidden = !need;
    // 框选/面板/系统翻译弹窗期间成为 key window 保证触摸路由
    // 与系统动作呈现（弹窗触发认 key window，非 key 时
    // _translate: 被静默吞掉）；结束后交还，避免抢键盘焦点。
    if ((_cropView != nil || visiblePanel != nil ||
         visibleTranslate != nil || _systemTranslatePopupUp) &&
        !_window.isKeyWindow)
        [_window makeKeyAndVisible];
    else if (_cropView == nil && visiblePanel == nil &&
             visibleTranslate == nil && !presented &&
             _window.isKeyWindow)
        [_window resignKeyWindow];
    // 旋转/尺寸变化后把完全出屏的贴图拉回屏内。
    CGRect b = _window.bounds;
    for (STSnapPinView *pin in _pins) {
        if (!CGRectIntersectsRect(pin.frame, b)) {
            CGPoint c = pin.center;
            c.x = MAX(40, MIN(b.size.width - 40, c.x));
            c.y = MAX(40, MIN(b.size.height - 40, c.y));
            pin.center = c;
        }
    }
}

// ---------- 框选会话 ----------

// 常驻预建：Snapper 的 cropOverlay 是窗口 ivar 复用，呼出只
// setFrame+addSubview+forceActionViewToDisplay，整棵视图树与
// 图标在启动/上次会话后就建好；本插件旧版每次触发同步新建
// STCropView（8 图层+底部条约 11 键图标解析+applyAppearance
// 遍历+动作卡片延后建），首帧前全堵主线程，这就是呼出总比
// Snapper 慢一截的根源。改为空闲预建一份全新框选层待命，
// 触发领用只挂载；用完即弃、会话结束后再预建下一份（不复用
// 用过的层，免选区/炫光/手势状态残留）。设置变更（ST_CHANGED）
// 弃掉重建，免图标/顺序/颜色过期；深浅模式变化领用时补刷。
- (void)scheduleStandbyCrop {
    if (_standbyCrop || _standbyScheduled || _cropView) return;
    if (![NSProcessInfo.processInfo.processName
            isEqualToString:@"SpringBoard"]) return;
    _standbyScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        strong->_standbyScheduled = NO;
        if (strong->_standbyCrop || strong->_cropView) return;
        CGSize size = strong->_sessionBoundsSize;
        if (size.width < 1 || size.height < 1)
            size = strong->_window ? strong->_window.bounds.size
                                   : UIScreen.mainScreen.bounds.size;
        if (size.width < 1 || size.height < 1) return;
        if (![strong ensureWindow]) return;
        STCropView *crop = [[STCropView alloc]
            initWithFrame:CGRectMake(0, 0, size.width, size.height)
                    image:nil mode:STSnapStandard instant:NO];
        [crop prebuildActionBar];
        STExcludeFromSnapshotRecursive(crop);
        // 挂进隐藏窗口待命（照 Snapper 常驻窗口）：trait 跟随
        // 系统深浅，首帧颜色不靠领用时补刷；hidden 不吃触摸、
        // 不上屏，窗口可见性仍由 refreshWindowVisibility 管。
        crop.hidden = YES;
        [[strong rootView] addSubview:crop];
        strong->_standbyCrop = crop;
        strong->_standbySize = size;
    });
}
- (void)dropStandbyCrop {
    [_standbyCrop removeFromSuperview];
    _standbyCrop = nil;
    _standbySize = CGSizeZero;
}

- (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode
              onFinish:(void (^)(UIImage *, CGRect))onFinish
              onCancel:(void (^)(void))onCancel {
    // 标准模式背景不显示、动作时重抓：触发图可为空，先上屏
    // 压暗+底部条，兜底图上屏后再抓（见下方），不让整屏抓图
    // +黑检堵首帧（真机视频白色条晚 Snapper 约 6 帧/0.2s）。
    if (mode != STSnapStandard && !image.CGImage) return;
    if (![self prepareWindowForCurrentInterface]) return;
    [self dismissPanel];
    [self hideTranslateOverlay];
    if (_cropView) {
        // 会话中再次触发 = 取消框选（toggle），不叠层、不重启新会话。
        [self cancelCropNotifying:YES];
        return;
    }
    STSnapMode snapMode = (mode >= 1 && mode <= 3) ? (STSnapMode)mode : STSnapFreeze;
    CGRect bounds = _window.bounds;
    // 方向判定读前台界面方向（内容方向），不读物理握持、不看
    // 抓屏图宽高：桌面/竖屏 App 横着拿触发，界面方向仍竖屏，
    // 会话竖屏、底部条在内容底部；横屏游戏界面方向横屏，才
    // 进横屏会话（框选层旋转 ±90°，选区/动作卡片/底部条随
    // 内容方向）。抓屏图按物理握持旋转出图，与内容横竖不一
    // 致时由 STNormalizedContentImage 旋回，不裁切。
    UIInterfaceOrientation iface = _desiredInterfaceOrientation;
    BOOL contentLandscape =
        iface == UIInterfaceOrientationLandscapeLeft ||
        iface == UIInterfaceOrientationLandscapeRight;
    BOOL windowLandscape = bounds.size.width > bounds.size.height;
    // 系统已转窗口则 rotated=NO、零手动旋转；没转才兜底。
    BOOL rotated = contentLandscape && !windowLandscape;
    CGSize sessionSize = rotated
        ? CGSizeMake(bounds.size.height, bounds.size.width)
        : bounds.size;
    CGFloat rotation = rotated ? STContentRotation(iface) : 0;
    _sessionBoundsSize = sessionSize;
    _sessionRotation = rotation;
    // 观看者方向恒等于内容方向：chrome/面板/弹窗跟内容，
    // 不跟物理握持；中途转手机不转 chrome。
    _viewerRotation = rotation;
    if (snapMode != STSnapStandard)
        image = STSessionDisplayImage(image, sessionSize, rotation);
    if (snapMode != STSnapStandard && STImageIsMostlyBlack(image)) {
        // 触发图本身黑：框选层还没上屏，立即重抓一次（冻结/即时靠它裁图）。
        UIImage *retry = STSessionDisplayImage(STCaptureScreenNow(),
                                                  sessionSize, rotation);
        if (retry.CGImage && !STImageIsMostlyBlack(retry)) image = retry;
    }
    _sessionGeneration++;
    _actionInFlight = NO;

    // 即时模式（Snapper showInstantSnapper）：照样出框选界面（定格背景、
    // 无动作条/底部条），拖出选区松手立即贴图，不预置/不直贴上次选区。

    _sessionImage = image;
    _sessionMode = snapMode;
    _sessionOnFinish = [onFinish copy];
    _sessionOnCancel = [onCancel copy];
    STCropView *crop = nil;
    BOOL fromStandby = NO;
    if (_standbyCrop &&
        CGSizeEqualToSize(_standbySize, sessionSize)) {
        crop = _standbyCrop;
        _standbyCrop = nil;
        _standbySize = CGSizeZero;
        fromStandby = YES;
        crop.frame = CGRectMake(0, 0, sessionSize.width,
                                sessionSize.height);
        crop.transform = CGAffineTransformIdentity;
        // 预建后切过深浅模式：领用时补刷外观（同模式零成本）。
        if (crop.traitCollection.userInterfaceStyle !=
            _window.traitCollection.userInterfaceStyle)
            [crop applyAppearance];
        [crop adoptImage:image mode:snapMode
                 instant:(snapMode == STSnapInstant)];
    } else {
        if (_standbyCrop) [self dropStandbyCrop]; // 尺寸不符弃用
        crop = [[STCropView alloc]
            initWithFrame:CGRectMake(0, 0, sessionSize.width, sessionSize.height)
                    image:image mode:snapMode
                  instant:(snapMode == STSnapInstant)];
    }
    if (rotation != 0) {
        crop.autoresizingMask = UIViewAutoresizingNone;
        crop.center = CGPointMake(bounds.size.width / 2,
                                  bounds.size.height / 2);
        crop.transform = CGAffineTransformMakeRotation(rotation);
    }
    __weak typeof(self) weakSelf = self;
    crop.onConfirm = ^(CGRect rect) { [weakSelf performAction:STActionPin rect:rect]; };
    crop.onAction = ^(NSInteger action, CGRect rect) {
        [weakSelf performAction:action rect:rect];
    };
    crop.onCancel = ^{ [weakSelf cancelCropNotifying:YES]; };
    crop.chromeRotation =
        STNormalizedAngle(_viewerRotation - _sessionRotation);
    _cropView = crop;
    [[self rootView] addSubview:crop]; // 框选层在贴图之上
    // 预建层已整树标过排除；现建层才需现标（抓屏边框不进图）。
    if (!fromStandby) STExcludeFromSnapshotRecursive(crop);
    [self refreshWindowVisibility];
    [crop presentAnimated];
    if (snapMode == STSnapStandard && !image.CGImage) {
        // 兜底图（动作重抓两次黑图时裁它）：上屏后延一拍再抓，
        // 框选层已标 snapshot 排除，压暗/底部条不进图。
        NSUInteger gen = _sessionGeneration;
        __weak typeof(self) weakStd = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakStd;
            if (!strong || strong->_sessionGeneration != gen ||
                !strong->_cropView || strong->_sessionImage) return;
            UIImage *shot = STCaptureScreenNow();
            if (shot.CGImage && !STImageIsMostlyBlack(shot))
                strong->_sessionImage = shot;
        });
    }
    // 预热延后 0.8s：套壳/水印/历史/炫光后台渲染不与触发首帧
    // 和用户立即拉框抢 CPU（utility 队列在 SB 里照样占核）。
    __weak STCropView *weakCrop = crop;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STCropView *strongCrop = weakCrop;
        STSnapManager *strong = weakSelf;
        if (strong && strongCrop && strong->_cropView == strongCrop)
            [strong prewarmSessionResources:strongCrop];
    });
}

// 会话预热：beginWithImage 后后台并行暖缓存，用户点动作时直接命中。
// 套壳素材（壳图+quad 进本文件缓存）/水印（其自有缓存）/历史缩略图
// 前 12/OCR 工具候选探测/炫光 24 相位/编辑器图标符号。防重复：
// 进行中跳过；各子项本身多为缓存命中，重复会话成本低。主线程只做
// 缩略图尺寸计算与派发，不读文件不解码。
- (void)prewarmSessionResources:(STCropView *)crop {
    if (_prewarmInFlight) return;
    _prewarmInFlight = YES;
    // 历史缩略图固定尺寸落盘+内存缓存（启动已预热），无需按卡片宽算尺寸。
    [crop prewarmGlowPhases]; // 自带防重复，后台 utility
    dispatch_group_t group = dispatch_group_create();
    __weak typeof(self) weakSelf = self;
    // 套壳素材 + 水印
    dispatch_group_async(group,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            if (STWatermarkShotEnabled() && STWatermarkFrameEnabled() &&
                STWatermarkReady())
                (void)STLoadWatermarkLocked();
            STPrewarmActiveFrame(); // STFrame 素材缓存（路径+mtime键）
            STPrewarmWatermarkImage(); // 水印强制解码缓存
            STEditorPrewarm();      // 编辑器套壳素材/水印缓存
            STSnapManager *strong = weakSelf;
            if (strong) [strong refreshFrameOverlayCache];
        }
    });
    // 历史缩略图前 12（最新在前，与面板顺序一致）
    dispatch_group_async(group, _historyQueue, ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        NSArray<NSDictionary *> *entries = [strong loadHistoryEntries];
        NSUInteger take = MIN(entries.count, (NSUInteger)12);
        for (NSUInteger i = 0; i < take; i++) {
            NSDictionary *entry = entries[entries.count - 1 - i];
            // 缩略图异步解码也计入 group，全部落地才清防重复标记。
            dispatch_group_enter(group);
            [strong loadHistoryThumbnailForEntry:entry
                                      completion:^(UIImage *thumb) {
                dispatch_group_leave(group);
            }];
        }
    });
    // 编辑器资源预热（MingCute 图标表/系统符号缓存；编辑器预热在
    // 套壳组调 STEditorPrewarm，不预建 VC）。OCR/扫码走 stocrtool
    // 守护进程，SB 侧只发请求文件，无需在此探测。
    dispatch_group_async(group,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            for (NSString *key in @[@"pin", @"copy", @"save", @"share",
                    @"edit", @"frame", @"ocr", @"qrcode", @"history",
                    @"close", @"link", @"camera", @"longshot", @"translate", @"ai",
                    @"aitext", @"aitranslate", @"kbshot"])
                (void)STMingCuteIcon(key);
            for (NSString *symbol in @[@"pencil", @"doc.on.doc",
                    @"square.and.arrow.down", @"square.and.arrow.up",
                    @"iphone", @"xmark.circle.fill", @"checkmark",
                    @"text.viewfinder", @"qrcode.viewfinder", @"trash"])
                (void)[UIImage systemImageNamed:symbol];
        }
    });
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (strong) strong->_prewarmInFlight = NO;
    });
}

// 读当前套壳素材壳图+quad 进缓存（后台调用；串行锁护素材加载）。
// 从未选素材（ENOENT）时预热内置壳，apply 时选内置后 identifier
// 同为 builtin 直接命中；不改用户选择、不写偏好。
- (void)refreshFrameOverlayCache {
    [STAssetLoadLock() lock];
    NSError *error = nil;
    STActiveFrame *frame = [STActiveFrame openWithError:&error];
    UIImage *overlay = nil;
    STQuad quad;
    NSString *identifier = nil;
    if (frame) {
        identifier = frame.identifier;
        if (![frame readOverlayImage:&overlay quad:&quad]) overlay = nil;
    } else if (error.code == ENOENT) {
        identifier = ST_BUILTIN_ID;
        if (!STBuiltinFrameShell(&overlay, &quad)) overlay = nil;
    }
    [STAssetLoadLock() unlock];
    if (!overlay || !identifier.length) return;
    @synchronized (self) {
        _frameOverlayCache = overlay;
        _frameOverlayQuad = quad;
        _frameOverlayID = [identifier copy];
        _frameOverlayTime = CACurrentMediaTime();
    }
}

// 取缓存壳图（identifier 须与当前素材一致且未过期）；未命中返回 nil
// 由调用方走 readOverlayImage/applyOnce 并回填缓存。
- (UIImage *)cachedFrameOverlayForID:(NSString *)identifier
                                 quad:(STQuad *)outQuad {
    if (!identifier.length) return nil;
    @synchronized (self) {
        if (_frameOverlayCache &&
            [_frameOverlayID isEqualToString:identifier] &&
            CACurrentMediaTime() - _frameOverlayTime < 300) {
            if (outQuad) *outQuad = _frameOverlayQuad;
            return _frameOverlayCache;
        }
    }
    return nil;
}

- (void)storeFrameOverlay:(UIImage *)overlay quad:(STQuad)quad
                       identifier:(NSString *)identifier {
    if (!overlay || !identifier.length) return;
    @synchronized (self) {
        _frameOverlayCache = overlay;
        _frameOverlayQuad = quad;
        _frameOverlayID = [identifier copy];
        _frameOverlayTime = CACurrentMediaTime();
    }
}

- (void)clearSession {
    _sessionImage = nil;
    _sessionOnFinish = nil;
    _sessionOnCancel = nil;
}

- (void)cancelCropNotifying:(BOOL)notify {
    _sessionGeneration++; // 作废进行中的标准模式抓屏回调
    _actionInFlight = NO;
    void (^onCancel)(void) = _sessionOnCancel;
    [_cropView removeFromSuperview];
    _cropView = nil;
    [self clearSession];
    [self refreshWindowVisibility];
    [self scheduleStandbyCrop]; // 空闲预建下一份，呼出只挂载
    if (notify && onCancel) onCancel();
}

- (BOOL)isCropActive { return _cropView != nil; }

// 退出框选（不通知）；animated 时压暗层淡出，贴图在下层显现。
- (void)exitCropAnimated:(BOOL)animated {
    STCropView *crop = _cropView;
    _cropView = nil;
    crop.userInteractionEnabled = NO; // 淡出期间不再吃触摸
    [self clearSession];
    if (!crop) { [self refreshWindowVisibility]; return; }
    [self scheduleStandbyCrop];
    if (animated) {
        // 压暗层立即移除：淡出会盖在贴图上让贴图短暂变暗/偏移感。
        [crop removeFromSuperview];
        [self refreshWindowVisibility];
    } else {
        [crop removeFromSuperview];
        [self refreshWindowVisibility];
    }
}

// 取得选区裁剪图。标准模式隐藏整窗（含贴图）重新抓屏，避免贴图进截图；
// 回调时窗口可能仍隐藏，调用方处理完须 refreshWindowVisibility。
- (void)obtainCropForRect:(CGRect)rect
                     kind:(STHideStatusBarKind)kind
               completion:(void (^)(UIImage *))completion {
    UIImage *sessionImage = _sessionImage;
    CGSize boundsSize = [self sessionBoundsRect].size;
    CGFloat rotation = _sessionRotation; // 重抓图同样旋回内容方向
    if (_sessionMode == STSnapStandard) {
        // 隐藏整窗（含边框/手柄/动作条/贴图）并等合成器真正下屏后再抓，
        // 否则保存图会带选区边框。框选层另有 snapshot 排除标记兜底。
        _window.hidden = YES;
        [CATransaction flush];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = STCaptureScreenNowForKind(kind);
            if (shot.CGImage && !STImageIsMostlyBlack(shot)) {
                UIImage *crop = STCropScreenImage(shot, rect,
                                                  boundsSize, rotation);
                // 裁图也要黑检：整屏不黑不代表裁下的是真像素
                // （IOSurface 子图黑图就是整屏正常、裁图全黑，
                // 旧版标准模式不查裁图直接交付，OCR 双空）。
                // 黑裁图落到下面重试/回退，不交付。
                if (crop && !STImageIsMostlyBlack(crop)) {
                    completion(crop);
                    return;
                }
                STDiagLog(@"obtainCrop standard crop black, retry");
            }
            // 抓到黑图/空图/黑裁图：等合成器稳定后重试一次，仍黑则
            // 回退触发时已抓的整屏图裁切（画面是触发瞬间而非确认
            // 瞬间，标准模式实时变化的取舍：宁可旧一帧也不能给黑图）。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIImage *retry = STCaptureScreenNowForKind(kind);
                UIImage *crop = (retry.CGImage &&
                                 !STImageIsMostlyBlack(retry))
                    ? STCropScreenImage(retry, rect, boundsSize, rotation)
                    : nil;
                if (crop && !STImageIsMostlyBlack(crop))
                    completion(crop);
                else
                    completion(STCropImage(sessionImage, rect, boundsSize));
            });
        });
    } else {
        // 冻结/即时裁定格图；裁图黑则重抓当前画面裁一次，仍黑返回 nil
        // 由调用方 toast，绝不贴黑图/进黑编辑。
        UIImage *crop = STCropImage(sessionImage, rect, boundsSize);
        if (crop && !STImageIsMostlyBlack(crop)) { completion(crop); return; }
        UIImage *shot = STCaptureScreenNowForKind(kind);
        UIImage *retry = shot.CGImage
            ? STCropScreenImage(shot, rect, boundsSize, rotation) : nil;
        completion((retry && !STImageIsMostlyBlack(retry)) ? retry : nil);
    }
}

- (void)performAction:(NSInteger)action rect:(CGRect)rect {
    if (!_cropView) return; // 已退出框选（防动作条连点/延迟单击重复触发）
    if (action == STActionCloseCrop) {
        [self cancelCropNotifying:YES]; // 关闭按键取消，贴图保留
        return;
    }
    if (action == STActionLongCapture) {
        // 横屏界面禁止长截图：直接弹窗提示不支持此界面，不发 ping、
        // 不触发滚动长截图，框选会话/选区保留，关弹窗可继续其他动作。
        if ([self isLandscapeSession]) {
            [self showScrollshotLandscapeUnsupportedAlert];
            return;
        }
        // 长截图真联动滚动长截图插件（Darwin 通知协议，非 URL 跳转）：
        // 先发 ping 预检，短等其 alive 应答；无回应视为未安装，
        // 按键无效并弹窗提示去下载，框选会话保留不白退出。
        // 应答处理见 handleDarwinEvent:。
        if (_scrollshotPingPending || _scrollshotAlertUp) return; // 防连点/重复弹窗
        _scrollshotPingPending = YES;
        NSUInteger token = ++_scrollshotPingToken;
        STPost(ST_SCROLLSHOT_PING);
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong || !strong->_scrollshotPingPending ||
                token != strong->_scrollshotPingToken) return;
            strong->_scrollshotPingPending = NO;
            strong->_scrollshotDirect = NO;
            [strong showScrollshotMissingAlert];
        });
        return;
    }
    if (_actionInFlight) return; // 标准模式抓屏期间防连点重复动作
    if (action == STActionScreenshotFull) {
        // 底部条「截图」例外（其余底部键全屏作用不变）：
        // 已拉框：整屏入镜带选区框，窗口保持可见直接截；特殊
        // 功能「截图仅保留选区框」开：只留选区框（压暗/边框/
        // 手柄），动作卡片+底部按键不进图；关：旧口径选区框+
        // 双卡入镜。未拉框不变：纯净原生截图，
        // 整窗隐藏等合成器下屏后再截，无压暗/底部条/贴图等
        // 任何工具画面，截后恢复贴图。
        BOOL withSelection = _cropView.hasSelection;
        BOOL keepFrameOnly = withSelection &&
            STScreenshotKeepSelectionFrameEnabled();
        // 截图结果去向（套壳功能「截图结果」，与套壳结果同四档）：
        // 相册走下方系统原版截屏；粘贴板/相册与粘贴板/每次询问
        // 自抓屏交付（无系统左下预览），选区入镜口径不变。
        NSInteger screenshotDest = STScreenshotResultDestinationValue();
        _actionInFlight = YES; // 防连点叠两次系统截图
        NSUInteger generation = _sessionGeneration;
        __weak typeof(self) weakSelf = self;
        void (^finishShot)(void) = ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            strong->_actionInFlight = NO;
            if (generation != strong->_sessionGeneration || !strong->_cropView) {
                [strong refreshWindowVisibility];
                return;
            }
            [strong cancelCropNotifying:YES]; // 贴图保留，refresh 恢复其可见
        };
        // 系统截屏预览要接管 key window：先交还咱们窗口的 key 身份，
        // 避免预览呈现与框选 key window 冲突触发 SpringBoard 断言。
        if (_window.isKeyWindow) [_window resignKeyWindow];
        if (withSelection) {
            // 框选层建会话时被 STExcludeFromSnapshotRecursive 标记抓屏
            // 排除（防边框进保存图）；系统截屏同样尊重该标记，只保持
            // 窗口可见不够——必须截图前解除整树排除，框/手柄才入镜。
            STIncludeInSnapshotRecursive([self rootView]);
            // 藏卡必须在解除整树排除之后：prepare 物理隐藏+对卡
            // 重标抓屏排除双保险，系统截屏/自抓屏任一路径漏过
            // 隐藏帧被藏的卡也不入镜；0.16s 等待期布局/让位/
            // showBar 藏卡守卫不许把卡显回来。四档去向共用此摆位。
            if (keepFrameOnly)
                [_cropView prepareScreenshotKeepFrameOnly];
            [CATransaction flush];
        } else {
            _window.hidden = YES;
            [CATransaction flush];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                       (int64_t)(0.16 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            if (generation != strong->_sessionGeneration || !strong->_cropView) {
                strong->_actionInFlight = NO;
                [strong refreshWindowVisibility];
                return;
            }
            if (screenshotDest != STFrameResultAlbum) {
                // 非相册档自抓屏：可见性/抓屏排除已按选区+特殊
                // 功能口径摆好，与系统截屏同一画面；抓完先恢复
                // 排除再退出会话交付。成功退出不 restore 藏卡，
                // 免卡闪一下再消失（预建层领用时清藏卡态）。
                UIImage *shot = STCaptureScreenNowForKind(
                    STHideStatusBarKindScreenshot);
                if (!shot.CGImage) {
                    strong->_actionInFlight = NO;
                    if (withSelection && strong->_cropView) {
                        STExcludeFromSnapshotRecursive(strong->_cropView);
                        // 失败留在会话：恢复藏卡前卡显隐+让位重算。
                        [strong->_cropView restoreScreenshotChrome];
                    }
                    [strong refreshWindowVisibility];
                    [strong showToast:@"截图失败，请重试"];
                    return;
                }
                if (withSelection && strong->_cropView)
                    STExcludeFromSnapshotRecursive(strong->_cropView);
                strong->_actionInFlight = NO;
                [strong cancelCropNotifying:YES]; // 贴图保留
                void (^deliverShot)(NSInteger) = ^(NSInteger choice) {
                    STSnapManager *deliverStrong = weakSelf;
                    if (!deliverStrong) return;
                    // 历史只进成品截图一张：纯复制记 copy，相册/两者
                    // 记 save；询问取消不进交付不记。
                    [deliverStrong addHistoryImage:shot
                        rect:CGRectMake(0, 0, shot.size.width,
                                        shot.size.height)
                        kind:choice == 1 ? @"copy" : @"save"];
                    if (choice == 1 || choice == 3) {
                        UIPasteboard.generalPasteboard.image = shot;
                        if (choice == 1) {
                            [deliverStrong showSuccessToast:@"已复制"];
                            return;
                        }
                    }
                    STSaveImageToAlbum(shot, @"tk",
                        ^(BOOL success, NSError *error) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            STSnapManager *saveStrong = weakSelf;
                            if (!saveStrong) return;
                            if (success)
                                [saveStrong showSuccessToast:choice == 3
                                    ? @"已保存到相册并复制到粘贴板"
                                    : @"已保存到相册"];
                            else
                                [saveStrong showToast:choice == 3
                                    ? @"已复制到粘贴板，保存相册失败，请重试"
                                    : @"保存失败，请重试"];
                        });
                    });
                };
                if (screenshotDest == STFrameResultAsk) {
                    STSessionAlertController *sheet =
                        [STSessionAlertController
                            alertControllerWithTitle:@"截图完成"
                            message:@"成品去向"
                            preferredStyle:UIAlertControllerStyleActionSheet];
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:@"保存到相册"
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *a) { deliverShot(0); }]];
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:@"复制到粘贴板"
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *a) { deliverShot(1); }]];
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:@"相册与粘贴板"
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *a) { deliverShot(3); }]];
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:@"取消"
                        style:UIAlertActionStyleCancel handler:nil]];
                    if (sheet.popoverPresentationController) {
                        sheet.popoverPresentationController.sourceView =
                            [strong rootView];
                        sheet.popoverPresentationController.sourceRect =
                            CGRectMake(CGRectGetMidX(strong->_window.bounds),
                                       strong->_window.bounds.size.height - 80,
                                       1, 1);
                    }
                    if (![strong presentViewController:sheet])
                        [strong showToast:@"截图失败，请重试"];
                } else {
                    deliverShot(screenshotDest);
                }
                return;
            }
            BOOL shotOK = NO;
            @try { shotOK = STPerformSystemScreenshotWithPreview(); }
            @catch (__unused NSException *e) { shotOK = NO; }
            if (!shotOK) {
                strong->_actionInFlight = NO;
                // 截图失败留在会话：恢复抓屏排除免后续保存图带
                // 边框，并恢复藏卡前卡显隐+让位重算。
                if (withSelection && strong->_cropView) {
                    STExcludeFromSnapshotRecursive(strong->_cropView);
                    [strong->_cropView restoreScreenshotChrome];
                }
                [strong refreshWindowVisibility]; // 恢复窗口，留在会话
                [strong showToast:@"截图失败，请重试"];
                return;
            }
            // 成功退出不 restore 藏卡：finishShot 直接取消会话，
            // 卡不闪回（预建层领用 adoptImage 清藏卡态）。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), finishShot);
        });
        return;
    }
    if (action == STActionRecord || action == STActionRecordFramed) {
        // 区域录屏：点按跟随「启用录屏套壳」开关决定套不套壳，
        // 长按强制套区域已选套壳。先退出框选等 chrome 下屏，
        // 再开录，框选层/动作卡片不进视频。
        if ([STRegionRecorder shared].recording) {
            [self showToast:@"正在录屏"];
            return;
        }
        BOOL framed = action == STActionRecordFramed ||
            STEnabled(ST_REC_KEY);
        CGRect recordRect = rect;
        CGSize boundsSize = [self sessionBoundsRect].size;
        CGFloat rotation = _sessionRotation;
        [self cancelCropNotifying:YES];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            BOOL started = [[STRegionRecorder shared]
                startWithRect:recordRect boundsSize:boundsSize
                     rotation:rotation framed:framed
                   completion:^(BOOL success, NSString *message) {
                STSnapManager *done = weakSelf;
                if (!done) return;
                if (success) [done showSuccessToast:message];
                else [done showToast:message];
            }];
            if (started)
                [strong showSuccessToast:framed
                    ? @"区域录屏中（套壳），点红色按钮停止"
                    : @"区域录屏中，点红色按钮停止"];
        });
        return;
    }
    if (action == STActionURL || action == STActionURLLong) {
        // 动作 URL 键：点按/长按各开各的链接，与首页「URL链接」
        // 七条触发链接完全独立、不联动。空/无效链接无动作，留在会话。
        NSString *link = action == STActionURLLong
            ? STURLButtonLongLink() : STURLButtonTapLink();
        if (!STURLButtonLinkIsValid(link)) {
            [self showToast:@"未填写URL链接"];
            return;
        }
        NSURL *url = [NSURL URLWithString:link];
        if (!url) {
            NSString *encoded = [link stringByAddingPercentEncodingWithAllowedCharacters:
                NSCharacterSet.URLQueryAllowedCharacterSet];
            url = encoded.length ? [NSURL URLWithString:encoded] : nil;
        }
        if (!url) { [self showToast:@"打开URL失败"]; return; }
        [self cancelCropNotifying:YES]; // 先干净退出框选，贴图保留
        __weak typeof(self) weakSelfURL = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[UIApplication sharedApplication] openURL:url options:@{}
                completionHandler:^(BOOL success) {
                if (!success)
                    [weakSelfURL showToast:@"打开URL失败"];
            }];
        });
        return;
    }
    if (action == STActionHistory) {
        [self exitCropAnimated:NO];
        [self showHistory];
        return;
    }
    if (action == STActionKbShot) {
        // 打开键盘侠截图选区：Darwin 通知无回执，未装先查注册类降级；
        // 先干净退出咱们框选（贴图保留），延迟一拍再发通知，
        // 免它截图带上咱们框选层/双条。
        if (!STHelloKbAIInstalled()) {
            [self showToast:@"未安装或不支持键盘侠 HelloKbAI"];
            return; // 留在框选会话
        }
        [self cancelCropNotifying:YES];
        NSUInteger kbGen = _sessionGeneration;
        __weak typeof(self) weakSelfKb = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                       (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelfKb;
            if (!strong || kbGen != strong->_sessionGeneration) return;
            notify_post("cn.zqbb.hello.keyboard.ai.screenshot.notif");
        });
        return;
    }
    // 底部翻译=整屏 rect（动作条翻译=选区 rect）：整屏走原位
    // 覆盖译文不弹卡片（选系统翻译也自动换能译服务原位贴，
    // 不弹系统弹窗）；选区系统翻译直接系统弹窗、其它服务
    // 卡片。须在状态栏裁切前判定。
    BOOL fullscreenTranslate = action == STActionTranslate &&
        CGRectEqualToRect(rect, [self sessionBoundsRect]);
    // 全屏 OCR/扫码/翻译避开状态栏：底部键 rect=整屏时裁掉顶部
    // 安全区（刘海/灵动岛高度，状态栏时间电量不进识别，免误读）。
    // 只调 rect 起点/高度，像素换算由 STCropImage 按倍率处理；
    // 动作条选区（rect≠整屏）、贴图、其他底部键一律不裁。
    if ((action == STActionOCR || action == STActionScan ||
         action == STActionTranslate) &&
        CGRectEqualToRect(rect, [self sessionBoundsRect])) {
        // 横屏顶边是长边，无刘海/灵动岛，不裁；竖屏裁状态栏安全区。
        CGFloat topInset = _sessionRotation != 0 ? 0
            : MAX(_window.safeAreaInsets.top,
                  _cropView.safeAreaInsets.top);
        if (topInset > 0 && topInset < rect.size.height - 40) {
            rect.origin.y += topInset;
            rect.size.height -= topInset;
            STDiagLog([NSString stringWithFormat:
                @"fullscreen recognize crop statusbar %.0fpt", topInset]);
        }
    }
    void (^onFinish)(UIImage *, CGRect) = _sessionOnFinish;
    NSUInteger generation = _sessionGeneration;
    _actionInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [self obtainCropForRect:rect
                       kind:(action == STActionFrame
                                 ? STHideStatusBarKindFrame
                                 : STHideStatusBarKindScreenshot)
                 completion:^(UIImage *crop) {
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        strong->_actionInFlight = NO;
        if (generation != strong->_sessionGeneration) return; // 已取消/新会话
        if (!crop) {
            [strong refreshWindowVisibility]; // 标准模式抓屏时窗口被隐藏
            [strong showToast:@"截图失败，请重试"];
            return; // 保留框选会话，不贴黑图/不进黑编辑
        }
        // 历史只进成品图，一次操作只进一张：贴图/复制/保存记裁图
        // 本身即成品；套壳不在此记原图，成品由 deliverFramedImage
        // 交付时记一条（旧版两边都记，原图+套壳图进两张）。
        // 分享/编辑/OCR/扫码不记（编辑保存时由编辑器记「保存」）。
        NSString *historyKind = action == STActionPin ? @"pin" :
            action == STActionCopy ? @"copy" :
            action == STActionSave ? @"save" : nil;
        if (historyKind) [strong addHistoryImage:crop rect:rect kind:historyKind];
        switch (action) {
            case STActionPin:
                [strong addPinImage:crop frame:[strong windowRectFromSessionRect:rect] animated:YES];
                [strong exitCropAnimated:YES]; // 压暗淡出，阴影淡入
                if (onFinish) onFinish(crop, rect);
                break;
            case STActionCopy:
                UIPasteboard.generalPasteboard.image = crop;
                [strong exitCropAnimated:NO];
                [strong showSuccessToast:@"已复制"];
                break;
            case STActionSave:
                [strong exitCropAnimated:NO];
                [strong saveImage:crop];
                break;
            case STActionShare:
                [strong exitCropAnimated:NO];
                [strong shareImage:crop sourceRect:[strong windowRectFromSessionRect:rect]];
                break;
            case STActionEdit:
                [strong exitCropAnimated:NO];
                // 已拉框进编辑：套壳与拉框直点套壳一致走区域套壳；
                // 未拉框（全屏编辑）整屏 cfg+png。
                STShowEditorInWindowCapturedRegion(crop,
                    !CGRectEqualToRect(rect, [strong sessionBoundsRect]));
                break;
            case STActionFrame: {
                // 未拉框（rect=全屏）整屏截图套壳 cfg+png 原合成；
                // 已拉框区域套壳居中无背景。
                BOOL region = !CGRectEqualToRect(rect, [strong sessionBoundsRect]);
                [strong exitCropAnimated:NO];
                [strong applyFrameAndSave:crop region:region];
                break;
            }
            case STActionOCR:
                [strong exitCropAnimated:NO];
                [strong runOCR:crop inRect:[strong windowRectFromSessionRect:rect]];
                break;
            case STActionScan:
                [strong exitCropAnimated:NO];
                [strong runScan:crop inRect:[strong windowRectFromSessionRect:rect]];
                break;
            case STActionTranslate:
                [strong exitCropAnimated:NO];
                if (fullscreenTranslate)
                    [strong runFullscreenTranslate:crop inRect:rect];
                else
                    [strong runTranslate:crop inRect:[strong windowRectFromSessionRect:rect]];
                break;
            case STActionRelayAI: {
                // AI（AI服务）：未配置留在框选会话明说缺哪项，
                // 不白退出；配置齐才退框选开卡片发图。
                if (!STAIBaseURL().length || !STAIAPIKey().length ||
                    !STAIModel().length) {
                    [strong refreshWindowVisibility];
                    [strong showToast:!STAIBaseURL().length
                        ? @"未填写 AI 服务地址，请在设置→AI中转站服务填写"
                        : !STAIAPIKey().length
                        ? @"未填写 AI 服务密钥，请在设置→AI中转站服务填写"
                        : @"未选择 AI 模型，请在设置→AI中转站服务获取模型后选择"];
                    break;
                }
                [strong exitCropAnimated:NO];
                [strong runAI:crop];
                break;
            }
            case STActionAI:
            case STActionAIText:
            case STActionAITranslate: {
                // 键盘侠联动：动作条=选区图，底部条=整屏 rect 裁出的全屏图
                // （底部一律全屏规则由 bottomBarTapped 传整屏保证）。
                // AI（键盘侠）=nil 默认看图说话；取字（键盘侠）/翻译（键盘侠）带固定提示词。
                // 不可用时留在框选会话 toast，不白退出。
                id impl = nil;
                if (!STHelloKbAIKeyboardImpl(&impl)) {
                    [strong refreshWindowVisibility];
                    [strong showToast:@"未安装或不支持键盘侠 HelloKbAI"];
                    break;
                }
                NSString *prompt = action == STActionAIText
                    ? @"提取图片中的文字，保留段落，只输出文字。"
                    : action == STActionAITranslate
                    ? @"提取图片中的文字并翻译成中文，只输出译文。" : nil;
                [strong exitCropAnimated:NO];
                STHelloKbAISendImage(impl, crop, prompt);
                break;
            }
            default:
                [strong exitCropAnimated:NO];
                break;
        }
    }];
}

// ---------- 贴图管理 ----------

- (CGRect)clampedPinFrame:(CGRect)frame image:(UIImage *)image {
    CGSize bounds = _window.bounds.size;
    CGRect f = frame;
    if (image.size.width >= 1 && image.size.height >= 1) {
        // 贴图尺寸 = 裁图点尺寸（与复制/保存像素一致），中心对齐选区中心；
        // 选区 rect 因向内取整与裁图差 <1pt，用 rect 尺寸会拉伸/裁切。
        CGPoint center = (f.size.width >= 1 && f.size.height >= 1)
            ? CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f))
            : CGPointMake(bounds.width / 2, bounds.height / 2);
        f.size = image.size;
        f.origin = CGPointMake(center.x - f.size.width / 2,
                               center.y - f.size.height / 2);
    }
    // 保持原始大小；仅当超出屏幕才等比缩小到屏内
    CGFloat scale = MIN(1.0, MIN(bounds.width / MAX(1, f.size.width),
                                 bounds.height / MAX(1, f.size.height)));
    if (scale < 1.0) {
        CGPoint center = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        f.size = CGSizeMake(f.size.width * scale, f.size.height * scale);
        f.origin = CGPointMake(center.x - f.size.width / 2, center.y - f.size.height / 2);
    }
    f.origin.x = MAX(0, MIN(bounds.width - f.size.width, f.origin.x));
    f.origin.y = MAX(0, MIN(bounds.height - f.size.height, f.origin.y));
    return f;
}

// 建贴图并挂回调（阴影默认开、拖动/捏合/双击关闭/三击保存并关闭/
// 长按复制·保存·分享·编辑·套壳·OCR·扫码·阴影开关·关闭、极限边缘
// 关闭图标均在 STSnapPinView/handlePinAction 内，套壳/长图贴图共用）。
- (STSnapPinView *)makePinWithImage:(UIImage *)image frame:(CGRect)frame {
    STSnapPinView *pin = [[STSnapPinView alloc] initWithImage:image frame:frame];
    __weak typeof(self) weakSelf = self;
    pin.onAction = ^(NSInteger action, STSnapPinView *p) {
        [weakSelf handlePinAction:action pin:p];
    };
    pin.onFling = ^(STSnapPinView *p, CGPoint velocity) {
        [weakSelf removePin:p velocity:velocity];
    };
    [_pins addObject:pin];
    [_pinContainer addSubview:pin];
    [self refreshWindowVisibility];
    return pin;
}

- (void)addPinImage:(UIImage *)image frame:(CGRect)frame animated:(BOOL)animated {
    if (!image.CGImage || ![self prepareWindowForCurrentInterface]) return;
    // 贴图立即以原始大小/位置呈现，不做缩放/淡入（与选区画面一致）。
    (void)animated;
    [self makePinWithImage:image frame:[self clampedPinFrame:frame image:image]];
}


- (void)pinImage:(UIImage *)image fromRect:(CGRect)rect recordHistory:(BOOL)record {
    if (!image.CGImage) return;
    if (record) [self addHistoryImage:image rect:rect kind:@"pin"];
    [self addPinImage:image frame:rect animated:YES];
}

- (void)removePin:(STSnapPinView *)pin velocity:(CGPoint)velocity {
    if (!pin || ![_pins containsObject:pin]) return;
    [_pins removeObject:pin];
    CGPoint target = pin.center;
    if (hypot(velocity.x, velocity.y) > 10) {
        target.x += velocity.x * 0.28;
        target.y += velocity.y * 0.28;
    } else {
        // 中心已出屏但速度小：沿出屏方向推出
        CGSize b = _window.bounds.size;
        if (target.x < 0) target.x = -pin.bounds.size.width;
        else if (target.x > b.width) target.x = b.width + pin.bounds.size.width;
        if (target.y < 0) target.y = -pin.bounds.size.height;
        else if (target.y > b.height) target.y = b.height + pin.bounds.size.height;
    }
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
                         pin.center = target;
                         pin.alpha = 0;
                     } completion:^(BOOL finished) {
                         [pin removeFromSuperview];
                         [self refreshWindowVisibility];
                     }];
    [self refreshWindowVisibility];
}

- (void)closePin:(STSnapPinView *)pin {
    if (!pin || ![_pins containsObject:pin]) return;
    [_pins removeObject:pin];
    [UIView animateWithDuration:0.22 animations:^{
        pin.alpha = 0;
        pin.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL finished) {
        [pin removeFromSuperview];
        [self refreshWindowVisibility];
    }];
    [self refreshWindowVisibility];
}

- (void)closeAllPins {
    NSArray<STSnapPinView *> *all = [_pins copy];
    [_pins removeAllObjects];
    for (STSnapPinView *pin in all) {
        [UIView animateWithDuration:0.22 animations:^{
            pin.alpha = 0;
        } completion:^(BOOL finished) {
            [pin removeFromSuperview];
            [self refreshWindowVisibility];
        }];
    }
    [self refreshWindowVisibility];
}

// 立即关闭贴图（无动画）：长按菜单「做完一件事」类动作与编辑共用。
// 调用前须先取好 image/frame，摘除后不再依赖 pin。
- (void)removePinImmediately:(STSnapPinView *)pin {
    [_pins removeObject:pin];
    [pin removeFromSuperview];
    [self refreshWindowVisibility];
}

- (void)handlePinAction:(NSInteger)action pin:(STSnapPinView *)pin {
    // 先取图与位置再关贴图：关完 pin 即脱离层级，动作只用这两份数据。
    UIImage *image = pin.image;
    CGRect rect = pin.frame;
    switch (action) {
        // 复制/保存/分享/套壳/OCR/扫码：触发即立即关闭当前贴图
        //（用户 2026-12-28 定版，与编辑永久关闭同一语义，不等动作
        // 完成、取消也不恢复）。结果界面/toast 都走 present/toast
        // 自行 ensureWindow+取消隐藏，不依赖贴图在场。
        case STActionCopy:
            [self removePinImmediately:pin];
            UIPasteboard.generalPasteboard.image = image;
            [self addHistoryImage:image rect:rect kind:@"copy"];
            [self showSuccessToast:@"已复制"];
            break;
        case STActionSave:
            [self removePinImmediately:pin];
            [self addHistoryImage:image rect:rect kind:@"save"];
            [self saveImage:image];
            break;
        case STActionShare:
            [self removePinImmediately:pin];
            [self shareImage:image sourceRect:rect];
            break;
        case STActionEdit:
            [self editPin:pin image:image];
            break;
        case STActionFrame: {
            // 长图贴图（「长」角标，或历史长图宽高比>=3）走壳身
            // 纵向拉长拼接，与监控窗/贴图预览一致；普通贴图区域套壳。
            BOOL isLong = [pin.badgeText isEqualToString:@"长"] ||
                (image.size.width > 0 &&
                 image.size.height / image.size.width >= 3.0);
            [self removePinImmediately:pin];
            // 历史只进套壳成品（deliverFramedImage 记），贴图原图不进。
            if (isLong) [self applyFrameAndSaveLong:image];
            else [self applyFrameAndSave:image region:YES];
            break;
        }
        case STActionOCR:
            [self removePinImmediately:pin];
            [self runOCR:image inRect:rect];
            break;
        case STActionScan:
            [self removePinImmediately:pin];
            [self runScan:image inRect:rect];
            break;
        case STActionToggleShadow:
            // 阴影开关是对贴图本身的查看切换，贴图保留。
            pin.shadowOn = !pin.shadowOn;
            break;
        case STActionClosePin:
            [self closePin:pin];
            break;
        case STActionCloseAllPins:
            [self closeAllPins];
            break;
        case STActionSaveAndClosePin:
            [self addHistoryImage:image rect:rect kind:@"save"];
            [self saveImage:image];
            [self closePin:pin];
            break;
        default:
            break;
    }
}

// 贴图长按→编辑：编辑即永久关闭原贴图（用户 2026-12-28 定版），
// 编辑取消/保存/复制任何结局都不恢复、不贴回。进编辑器前当场摘除，
// 无待定状态、无看门狗；编辑器打开失败贴图也已关闭，不回滚。
- (void)editPin:(STSnapPinView *)pin image:(UIImage *)image {
    if (STEditorIsOpen()) {
        // 已有编辑器打开时 STShowEditor 静默忽略新请求，根本没进
        // 编辑：不关贴图，免得贴图白白消失，也不弹提示（夕熙定）。
        return;
    }
    [self removePinImmediately:pin];
    STShowEditorInWindowCapturedRegion(image, YES); // 贴图编辑按区域套壳
}

// ---------- 复制/保存/分享/套壳/toast ----------

- (void)saveImage:(UIImage *)image {
    [self saveImage:image successText:@"已保存到相册"];
}

// successText 定制成功文案（套壳路显示套壳文案）；为 nil 时
// 成功静默。
- (void)saveImage:(UIImage *)image successText:(NSString *)successText {
    __weak typeof(self) weakSelf = self;
    STSaveImageToAlbum(image, @"tk", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // 保存成功只显示自动消失小提示、不用点确定
            // （夕熙定），失败照常弹窗明说。
            if (success) {
                if (successText.length)
                    [weakSelf showSuccessToast:successText];
            } else [weakSelf showToast:@"保存失败，请重试"];
        });
    });
}

- (BOOL)stIsSpringBoardProcess {
    return [NSProcessInfo.processInfo.processName
        isEqualToString:@"SpringBoard"];
}

// 宿主 App 当前 top VC（真 sheet / 弹窗 / toast 的呈现者）：
// 前台活跃 scene 的 key window 根 VC 沿 presented 链走到顶。
- (UIViewController *)stHostTopViewController {
    UIWindow *window = nil;
    UIWindow *fallback = nil;
    for (UIScene *scene in
         UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen != UIScreen.mainScreen) continue;
        for (UIWindow *candidate in windowScene.windows) {
            if (!fallback && candidate.rootViewController)
                fallback = candidate;
            if (candidate.isKeyWindow &&
                windowScene.activationState ==
                    UISceneActivationStateForegroundActive)
                window = candidate;
        }
    }
    if (!window) window = fallback;
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController)
        top = top.presentedViewController;
    return top;
}

// 宿主进程 toast：胶囊挂在真 sheet（或宿主 top VC）视图底部，
// 跟宿主 App 走，不建全局窗、不弹系统弹窗挡 sheet。
- (void)stHostShowToast:(NSString *)text progress:(BOOL)progress {
    if (!text.length) return;
    UIViewController *top = [self stHostTopViewController];
    // sheet 正在滑下关闭时（复制后提示）胶囊挂呈现者视图，
    // 不跟 sheet 一起滑走看不见。
    if (!_ocrHostSheetVC &&
        [top isKindOfClass:STOCRSheetViewController.class] &&
        top.presentingViewController)
        top = top.presentingViewController;
    UIView *host = _ocrHostSheetVC.view ?: top.view;
    if (!host) return;
    [_toastLabel removeFromSuperview];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:14
                                   weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.backgroundColor = UIColor.secondarySystemBackgroundColor;
    label.layer.cornerRadius = 18;
    label.layer.cornerCurve = kCACornerCurveContinuous;
    label.clipsToBounds = YES;
    label.numberOfLines = 0;
    label.userInteractionEnabled = NO;
    CGSize max = CGSizeMake(host.bounds.size.width - 64, 160);
    CGSize fit = [label sizeThatFits:max];
    CGFloat w = MIN(max.width + 32, fit.width + 32);
    CGFloat h = MAX(36, fit.height + 16);
    label.bounds = CGRectMake(0, 0, w, h);
    label.center = CGPointMake(host.bounds.size.width / 2,
        host.bounds.size.height - host.safeAreaInsets.bottom - 56);
    label.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin;
    label.alpha = 0;
    [host addSubview:label];
    _toastLabel = label;
    [UIView animateWithDuration:0.2 animations:^{ label.alpha = 1; }];
    NSUInteger token = ++_toastToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)((progress ? 1.7 : 2.5) * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong || strong->_toastToken != token) return;
        [UIView animateWithDuration:0.25 animations:^{
            label.alpha = 0;
        } completion:^(BOOL finished) {
            [label removeFromSuperview];
            if (strong->_toastLabel == label)
                strong->_toastLabel = nil;
        }];
    });
}

// 系统翻译弹窗入口（服务选「系统翻译」时选区/OCR 卡片等
// 入口走这里，不走 STTranslateText 回填译文；全屏原位翻译
// 例外，自动换能译服务贴译文、不走这里）：弹窗不回传译文，
// 关掉弹窗回原界面（OCR 卡片/框选会话照常在）。SpringBoard
// 侧弹窗挂全局窗根 VC，触发前先保活全局窗、触发后看守
// presented 链，弹窗关掉/超时未弹就清标记交还窗口可见性；
// 宿主进程（OCR 真 sheet 内）直接挂卡片视图，层级跟宿主。
- (BOOL)stPresentSystemTranslationPopup:(NSString *)text
                             sourceView:(UIView *)sourceView
                                 onFail:(void (^)(void))onFail {
    if (!text.length) return NO;
    if (![self stIsSpringBoardProcess]) {
        BOOL ok = STPresentSystemTranslationPopup(text, sourceView);
        if (!ok && onFail) onFail();
        return ok;
    }
    // 选区直达（无本地面板在场）且前台是真 App：派发给宿主
    // 进程触发。根因：_translate: 在 SpringBoard 进程里触发
    // 系统翻译 UI 不呈现（#367 无弹窗、#370 看守超时报「打开
    // 失败」；设 key window/第一响应者/重试都试过，没用——
    // SB 不是普通 App 进程，系统翻译呈现不认它）；而宿主进程
    // 同一触发能弹（OCR 卡片/设置测试真机已证）。
    // 照 OCR 真 sheet 的派发路：偏好域载荷 + Darwin 通知，
    // 宿主在自己 top VC 上触发并回 ack；无 ack（宿主未注入，
    // 如 Filza/Sileo 等越狱 App 以 root 运行或注入被拦，载荷
    // 根本没人接）不再退回 SB 本地触发——SB 进程触发系统不
    // 呈现是已证死路，干等看守只会报「打开失败」（2027-01-01
    // Filza 里译「套壳解码」四字实证）。改走 onFail：调用方
    // 明说弹窗在此界面打不开、改用原生翻译译文卡，任何界面
    // 都有译文，不无声消失也不冒充弹窗成功。本地面板在场
    // （OCR 兜底卡内点翻译）同样先派发宿主，弹窗盖在宿主
    // 界面上、卡片留在 SB 层，关弹窗回卡片。
    {
        NSString *owner = [self stFrontmostBundleID];
        if (owner.length &&
            ![owner isEqualToString:@"com.apple.springboard"] &&
            [self stSystemTranslateDispatchToHostApp:owner
                                                text:text
                                             retried:NO
                                              onFail:onFail])
            return YES; // 已派发，等 ack / 失败兜底
    }
    _systemTranslatePopupFailBlock = [onFail copy];
    if (![self ensureWindow] ||
        _window.rootViewController.presentedViewController) {
        // 窗口起不来/已有弹窗在场：同样走兜底译文卡，
        // 不无声 return 把译文丢了。
        void (^fail)(void) = _systemTranslatePopupFailBlock;
        _systemTranslatePopupFailBlock = nil;
        if (fail) fail();
        return NO;
    }
    _systemTranslatePopupUp = YES;
    _systemTranslatePopupText = [text copy];
    NSUInteger token = ++_systemTranslatePopupToken;
    // 选区翻译触发时框选已退出、全局窗已交还 key window，
    // 系统翻译动作在非 key 窗口里会被静默吞掉（无弹窗、
    // 无报错）；触发前先设回 key 并保活到弹窗关闭。
    [_window makeKeyAndVisible];
    BOOL ok = STPresentSystemTranslationPopup(text,
        sourceView.window ? sourceView : [self rootView]);
    if (!ok) {
        _systemTranslatePopupUp = NO;
        _systemTranslatePopupText = nil;
        void (^fail)(void) = _systemTranslatePopupFailBlock;
        _systemTranslatePopupFailBlock = nil;
        [self refreshWindowVisibility];
        if (fail) fail();
        return NO;
    }
    [self stWatchSystemTranslationPopup:token seenPresented:NO
                               waited:0 retried:NO];
    return YES;
}

// 宿主接不到弹窗（未注入/root 运行/触发失败）时的收尾：
// 不再走 SB 本地触发死路，直接执行调用方兜底（明说 +
// 原生翻译译文卡）；无兜底才 toast 明说打开失败。
- (void)stSystemTranslateLocalFallback:(NSString *)text
                                onFail:(void (^)(void))onFail {
    (void)text;
    if (onFail) { onFail(); return; }
    [self showToast:@"Apple Translate（弹窗）打开失败"];
}

// 派发系统翻译弹窗给前台宿主 App（同 OCR 真 sheet 派发路）：
// 载荷写偏好域、Darwin 通知叫醒宿主，宿主触发后回 ack，
// SB 清载荷。无 ack 先重派一次（通知丢失/载荷竞态/宿主
// 当时正忙），两次无 ack 才退回 SB 本地触发；宿主触发
// 失败会回报 fail，SB 立即重派/兜底，不再等满 1.2 秒
// 超时才报打开失败（2026-12-31 选区弹窗视频：宿主未回
// ack，SB 等 1.2+看守 3.5 秒才弹失败框）。载荷含原文，
// ack/超时后立即清键，不在偏好里留存。
- (BOOL)stSystemTranslateDispatchToHostApp:(NSString *)owner
                                      text:(NSString *)text
                                   retried:(BOOL)retried
                                    onFail:(void (^)(void))onFail {
    NSString *token = NSUUID.UUID.UUIDString;
    NSDictionary *payload = @{
        @"token": token, @"target": owner, @"text": text,
        @"time": @([NSDate date].timeIntervalSince1970),
    };
    CFPreferencesSetAppValue(CFSTR("STSystemTranslatePopupPayload"),
        (__bridge CFPropertyListRef)payload, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 双通道载荷：偏好域经 cfprefsd，沙盒 App 可读；root
    // 运行的越狱 App（Filza 等）读的是 root 的偏好域、读不
    // 到 mobile 写的载荷，再落一份共享文件（644）供其读。
    [payload writeToFile:[self stSystemTranslatePayloadPath]
              atomically:YES];
    chmod([self stSystemTranslatePayloadPath].fileSystemRepresentation,
          0644);
    NSMutableDictionary *pending = [NSMutableDictionary dictionary];
    pending[@"token"] = token;
    pending[@"text"] = text;
    pending[@"owner"] = owner;
    pending[@"retried"] = @(retried);
    if (onFail) pending[@"onFail"] = [onFail copy];
    _systemTranslateDispatchPending = pending;
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.netskao.screenshottools.systranslatepopup"),
        NULL, NULL, YES);
    STDiagLog([NSString stringWithFormat:
        @"system translate popup dispatch target=%@ len=%lu retried=%d",
        owner, (unsigned long)text.length, retried]);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        NSDictionary *pending = strong->_systemTranslateDispatchPending;
        if (![pending[@"token"] isEqualToString:token]) return;
        if ([pending[@"acked"] boolValue]) return; // 宿主已接，等呈现结果
        if (![pending[@"retried"] boolValue]) {
            STDiagLog(@"system translate popup no ack, redispatch");
            [strong stSystemTranslateDispatchToHostApp:pending[@"owner"]
                                                  text:pending[@"text"]
                                               retried:YES
                                                onFail:pending[@"onFail"]];
            return;
        }
        strong->_systemTranslateDispatchPending = nil;
        [strong stSystemTranslateClearPayload];
        STDiagLog(@"system translate popup no ack x2, fallback card");
        [strong stSystemTranslateLocalFallback:pending[@"text"]
                                        onFail:pending[@"onFail"]];
    });
    return YES;
}

- (NSString *)stSystemTranslatePayloadPath {
    return @"/var/mobile/Library/Preferences/"
           @"com.netskao.screenshottools.frames/"
           @"system-translate-payload.plist";
}

- (void)stSystemTranslateClearPayload {
    CFPreferencesSetAppValue(CFSTR("STSystemTranslatePopupPayload"),
                             NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    [[NSFileManager defaultManager]
        removeItemAtPath:[self stSystemTranslatePayloadPath]
                   error:nil];
}

// 宿主 ack：已在宿主进程触发，取消兜底并清载荷。ack 通知
// 本身即信号（宿主触发成功后才发），token 对不上多半是宿主
// 沙盒写偏好失败，仍认 ack，免兜底再触发一次叠弹窗。
- (void)stSystemTranslatePopupAcked {
    NSDictionary *pending = _systemTranslateDispatchPending;
    if (!pending) return;
    if ([pending[@"acked"] boolValue]) {
        // 第二次 ack = 宿主看守确认弹窗已呈现，收工清载荷。
        _systemTranslateDispatchPending = nil;
        [self stSystemTranslateClearPayload];
        STDiagLog(@"system translate popup presented");
        return;
    }
    // 第一次 ack = 宿主已触发。先留 pending 等呈现结果：
    // 呈现了宿主再 ack 一次，3.5 秒没呈现宿主回报 fail，
    // SB 走兜底译文卡——旧版 ack 即收工，弹窗实际没弹时
    // 只剩宿主一句 toast，译文丢了。5 秒无下文（看守漏判
    // 等）静默清掉，不误兜底叠卡片到已弹的弹窗上。
    NSMutableDictionary *next = [pending mutableCopy];
    next[@"acked"] = @YES;
    _systemTranslateDispatchPending = next;
    [self stSystemTranslateClearPayload];
    [_toastLabel removeFromSuperview];
    _toastLabel = nil;
    ++_toastToken;
    [self refreshWindowVisibility];
    STDiagLog(@"system translate popup acked");
    NSString *token = pending[@"token"];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        if ([strong->_systemTranslateDispatchPending[@"token"]
                isEqualToString:token])
            strong->_systemTranslateDispatchPending = nil;
    });
}

// 宿主回报触发失败：未重派过立即重派一次（宿主 top VC
// 当时正忙/触发抛异常截断重试仍失败），已重派则清载荷
// 走 SB 本地兜底，不等无 ack 超时。
- (void)stSystemTranslatePopupFailed {
    NSDictionary *pending = _systemTranslateDispatchPending;
    if (!pending) return;
    STDiagLog(@"system translate popup host reported fail");
    if (![pending[@"acked"] boolValue] &&
        ![pending[@"retried"] boolValue]) {
        [self stSystemTranslateDispatchToHostApp:pending[@"owner"]
                                            text:pending[@"text"]
                                         retried:YES
                                          onFail:pending[@"onFail"]];
        return;
    }
    _systemTranslateDispatchPending = nil;
    [self stSystemTranslateClearPayload];
    [self stSystemTranslateLocalFallback:pending[@"text"]
                                  onFail:pending[@"onFail"]];
}

// 宿主进程收到派发：校验目标是自己、载荷新鲜（15 秒内）、
// App 在前台，在自己 top VC 视图上触发系统翻译弹窗（与
// OCR 卡片内点翻译同一触发路，真机已证能弹），成功回 ack。
// 触发后宿主侧看守 presented 链：1.5 秒没挂上重试一次，
// 仍没挂上在宿主内 toast 明说失败，不无声消失。
- (void)handleSystemTranslatePopupDarwin {
    if ([self stIsSpringBoardProcess]) return;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSDictionary *payload = CFBridgingRelease(
        CFPreferencesCopyAppValue(
            CFSTR("STSystemTranslatePopupPayload"), ST_DOMAIN));
    if (![payload isKindOfClass:[NSDictionary class]])
        payload = [NSDictionary dictionaryWithContentsOfFile:
            [self stSystemTranslatePayloadPath]];
    if (![payload isKindOfClass:[NSDictionary class]]) {
        // 所有注入进程都会收到通知，载荷读不到只记日志
        // （目标进程读不到时 SB 无 ack 重派兜底），不回报
        // fail，免非目标进程误触发 SB 重派。
        STDiagLog(@"system translate popup host no payload");
        return;
    }
    NSString *target = payload[@"target"];
    NSString *token = payload[@"token"];
    NSString *text = payload[@"text"];
    NSTimeInterval time = [payload[@"time"] doubleValue];
    if (![target isEqualToString:
            NSBundle.mainBundle.bundleIdentifier]) {
        STDiagLog([NSString stringWithFormat:
            @"system translate popup host not target=%@ self=%@",
            target ?: @"?",
            NSBundle.mainBundle.bundleIdentifier ?: @"?"]);
        return;
    }
    // 以下已确认是目标宿主：失败一律回报 fail 让 SB 立即
    // 重派/兜底，并记日志定位（旧版全静默 return，SB 只能
    // 等满超时报打开失败，无从分辨哪一步断的）。
    void (^reportFail)(NSString *) = ^(NSString *reason) {
        STDiagLog([NSString stringWithFormat:
            @"system translate popup host fail %@", reason]);
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.netskao.screenshottools.systranslatepopup.fail"),
            NULL, NULL, YES);
    };
    if (![token isKindOfClass:[NSString class]] || !token.length ||
        ![text isKindOfClass:[NSString class]] || !text.length) {
        reportFail(@"bad payload");
        return;
    }
    if (fabs([NSDate date].timeIntervalSince1970 - time) > 15) {
        reportFail(@"stale payload");
        return;
    }
    if (UIApplication.sharedApplication.applicationState !=
        UIApplicationStateActive) {
        reportFail(@"not active");
        return;
    }
    UIViewController *top = [self stHostTopViewController];
    if (!top.view) {
        reportFail(@"no top view");
        return;
    }
    if (!STPresentSystemTranslationPopup(text, top.view)) {
        reportFail(@"present returned NO");
        return;
    }
    CFPreferencesSetAppValue(CFSTR("STSystemTranslatePopupAckToken"),
        (__bridge CFPropertyListRef)token, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.netskao.screenshottools.systranslatepopup.ack"),
        NULL, NULL, YES);
    STDiagLog(@"system translate popup host ack sent");
    [self stHostWatchSystemTranslationPopup:text retried:NO
                                     waited:0 seenPresented:NO
                                chainBefore:[self stHostPresentedChain]];
}

// 宿主侧弹窗看守：系统弹窗挂在 top VC 的 presented 链上。
// 见过挂上即收工（关闭归系统）；1.5 秒没挂上重试触发一次；
// 3.5 秒仍没挂上 toast 明说失败。看守期间切走 App 不误报
// （applicationState 非 Active 直接收工）。
- (NSSet<UIViewController *> *)stHostPresentedChain {
    NSMutableSet<UIViewController *> *chain = [NSMutableSet set];
    UIViewController *vc = [self stHostTopViewController];
    // stHostTopViewController 已走到链顶，向上沿 presenting
    // 收集整条链作快照，看守时比对有没有新 VC 挂上来。
    while (vc) {
        [chain addObject:vc];
        vc = vc.presentingViewController;
    }
    return chain;
}

// 宿主侧弹窗看守：旧版拿 top.presentedViewController 判
// 呈现，但 top 本身就是沿 presented 链走到的链顶、该值
// 恒 nil，只剩类名含 Translation 一条判据，弹窗被导航/
// hosting 容器包住就漏判：已弹还重试触发、3.5 秒误报失败。
// 改比对触发前 presented 链快照，有新 VC 挂上即已呈现，
// 回报 SB 收工；1.5 秒没挂上重试触发一次；3.5 秒仍没挂
// 上回报 fail，SB 明说并改用原生翻译译文卡，不在宿主
// 只 toast 一句把译文丢了。看守期间切走 App 不误报。
- (void)stHostWatchSystemTranslationPopup:(NSString *)text
                                  retried:(BOOL)retried
                                   waited:(NSTimeInterval)waited
                            seenPresented:(BOOL)seenPresented
                              chainBefore:(NSSet *)chainBefore {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        if (UIApplication.sharedApplication.applicationState !=
            UIApplicationStateActive)
            return;
        NSSet *chain = [strong stHostPresentedChain];
        BOOL presented = seenPresented;
        if (!presented) {
            for (UIViewController *vc in chain) {
                if (![chainBefore containsObject:vc] ||
                    [NSStringFromClass(vc.class)
                        containsString:@"Translation"]) {
                    presented = YES;
                    break;
                }
            }
        }
        if (presented) {
            // 第二次 ack 告知 SB 弹窗确已呈现，取消兜底。
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.netskao.screenshottools.systranslatepopup.ack"),
                NULL, NULL, YES);
            return;
        }
        NSTimeInterval total = waited + 0.5;
        UIViewController *top = [strong stHostTopViewController];
        if (!retried && total >= 1.5) {
            STDiagLog(@"system translate popup host retry trigger");
            STPresentSystemTranslationPopup(text, top.view);
            [strong stHostWatchSystemTranslationPopup:text
                                              retried:YES
                                               waited:total
                                        seenPresented:NO
                                          chainBefore:chainBefore];
            return;
        }
        if (total >= 3.5) {
            STDiagLog(@"system translate popup host not presented");
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.netskao.screenshottools.systranslatepopup.fail"),
                NULL, NULL, YES);
            return;
        }
        [strong stHostWatchSystemTranslationPopup:text
                                          retried:retried
                                           waited:total
                                    seenPresented:NO
                                      chainBefore:chainBefore];
    });
}

// 弹窗看守：每 0.5 秒查全局窗根 VC 的 presented 链。见过
// 弹窗挂上后它消失 = 用户关了弹窗，清标记刷新窗口；1.5 秒
// 还没挂上先重试触发一次（key window/第一响应者竞态时首
// 次动作可能被吞）；重试后仍没挂上 = 系统没弹（动作被拒/
// 语言不支持），清标记、记日志并明说失败，不无声消失，
// 也不回退其它服务掩盖。
- (void)stWatchSystemTranslationPopup:(NSUInteger)token
                      seenPresented:(BOOL)seenPresented
                             waited:(NSTimeInterval)waited
                            retried:(BOOL)retried {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong || strong->_systemTranslatePopupToken != token ||
            !strong->_systemTranslatePopupUp)
            return;
        BOOL presented =
            strong->_window.rootViewController.presentedViewController != nil;
        if (presented) {
            [strong stWatchSystemTranslationPopup:token
                                  seenPresented:YES
                                         waited:waited + 0.5
                                        retried:retried];
            return;
        }
        if (!seenPresented && !retried && waited + 0.5 >= 1.5 &&
            strong->_systemTranslatePopupText.length) {
            STDiagLog(@"system translate popup retry trigger");
            [strong->_window makeKeyAndVisible];
            STPresentSystemTranslationPopup(
                strong->_systemTranslatePopupText, [strong rootView]);
            [strong stWatchSystemTranslationPopup:token
                                  seenPresented:NO
                                         waited:waited + 0.5
                                        retried:YES];
            return;
        }
        if (seenPresented || waited + 0.5 >= 3.5) {
            BOOL failed = !seenPresented;
            if (failed)
                STDiagLog(@"system translate popup not presented");
            strong->_systemTranslatePopupUp = NO;
            strong->_systemTranslatePopupText = nil;
            void (^fail)(void) = strong->_systemTranslatePopupFailBlock;
            strong->_systemTranslatePopupFailBlock = nil;
            [strong refreshWindowVisibility];
            if (failed && fail) fail();
            else if (failed)
                [strong showToast:@"Apple Translate（弹窗）打开失败"];
            return;
        }
        [strong stWatchSystemTranslationPopup:token
                              seenPresented:NO
                                     waited:waited + 0.5
                                    retried:retried];
    });
}

- (BOOL)presentViewController:(UIViewController *)vc {
    // 宿主进程（OCR 真 sheet 在场时切语言弹窗/链接弹窗）：
    // 直接在宿主 top VC（即 sheet 本身）上呈现，层级天然正确。
    if (![self stIsSpringBoardProcess]) {
        UIViewController *presenter = [self stHostTopViewController];
        if (!presenter || presenter.presentedViewController)
            return NO;
        if (vc.popoverPresentationController &&
            !vc.popoverPresentationController.sourceView) {
            vc.popoverPresentationController.sourceView = presenter.view;
            vc.popoverPresentationController.sourceRect = CGRectMake(
                presenter.view.bounds.size.width / 2,
                presenter.view.bounds.size.height - 80, 1, 1);
        }
        [presenter presentViewController:vc animated:YES
                              completion:nil];
        return YES;
    }
    if (![self ensureWindow]) return NO;
    // 会话在场（框选/面板/全屏翻译）弹窗跟随观看者方向；
    // 无会话不套，免残留方向让竖屏弹窗误转。
    if ([vc isKindOfClass:STSessionAlertController.class] &&
        (_cropView || _panelView || _translateOverlayView))
        ((STSessionAlertController *)vc).sessionRotation = _viewerRotation;
    UIViewController *root = _window.rootViewController;
    if (!root || root.presentedViewController) return NO;
    _window.hidden = NO; // 退出框选后窗口可能已隐藏，隐藏窗口 present 不显示
    __weak typeof(self) weakSelf = self;
    [root presentViewController:vc animated:YES completion:^{
        [weakSelf refreshWindowVisibility];
    }];
    return YES;
}

- (void)shareImage:(UIImage *)image sourceRect:(CGRect)rect {
    if (!image) return;
    // 走数据源分享：弹窗顶部显示图片预览（见 STShareImageItemSource），
    // 动作条分享与贴图长按分享共用此入口，两处一起生效。
    STShareImageItemSource *source =
        [[STShareImageItemSource alloc] initWithImage:image];
    UIActivityViewController *vc = [[UIActivityViewController alloc]
        initWithActivityItems:@[source] applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = [self rootView];
        vc.popoverPresentationController.sourceRect =
            CGRectIsEmpty(rect) ? CGRectMake(CGRectGetMidX(_window.bounds),
                                             _window.bounds.size.height - 80, 1, 1)
                                : rect;
    }
    __weak typeof(self) weakSelf = self;
    vc.completionWithItemsHandler =
        ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
            [weakSelf refreshWindowVisibility];
        };
    if (![self presentViewController:vc]) [self showToast:@"无法打开分享"];
}

// 选区套壳：取选区裁图 -> 套壳渲染 -> 按设置去向相册/粘贴板/
// 相册与粘贴板/询问
// （不再悬浮贴图，历史仍记录）；渲染失败只 toast 报错。
// 提速：询问模式进入流程即同时弹窗 + 后台合成（素材解码/水印/PNG
// 预编码都在弹窗期间并行完成），用户点选时成品多半已就绪、直接
// 交付；点选早于合成完成则记下选择、合成一好立即交付。保存相册
// 先即时 toast 再后台异步写相册（PNG 编码不在主线程），点完即完成感；
// 写失败再 toast 覆盖提示。去向四档与水印联动不变。
// 成品 PNG 数据直写相册（与 STAlbumSaver 同相册「截屏工具」、同
// tk-n.png 连续命名与计数偏好），省掉 STSaveImageToAlbum 对成品的
// 二次 PNG 编码；合成时预编码的同一份 NSData 与历史/粘贴板共用。
// 后台调用：写临时文件 + Photos 写入都在后台，completion 主线程。
- (void)saveFramedPNGDataToAlbum:(NSData *)pngData
                      completion:(void (^)(BOOL success))completion {
    void (^done)(BOOL) = ^(BOOL ok) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{
            completion(ok);
        });
    };
    if (!pngData.length) { done(NO); return; }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *key = @"STAlbumCounter.tk";
    NSNumber *stored = CFBridgingRelease(
        CFPreferencesCopyAppValue((__bridge CFStringRef)key, ST_DOMAIN));
    NSUInteger next = [stored isKindOfClass:[NSNumber class]]
        ? (NSUInteger)stored.unsignedIntegerValue + 1 : 1;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
        (__bridge CFPropertyListRef)@(next), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *filename = [NSString stringWithFormat:@"tk-%lu.png",
                          (unsigned long)next];
    NSString *tmp = [NSTemporaryDirectory()
        stringByAppendingPathComponent:filename];
    if (![pngData writeToFile:tmp atomically:YES]) { done(NO); return; }
    NSURL *fileURL = [NSURL fileURLWithPath:tmp];
    void (^performSave)(PHAssetCollection *) = ^(PHAssetCollection *album) {
        @try {
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetCreationRequest *request =
                    [PHAssetCreationRequest creationRequestForAsset];
                PHAssetResourceCreationOptions *options =
                    [PHAssetResourceCreationOptions new];
                options.originalFilename = filename;
                [request addResourceWithType:PHAssetResourceTypePhoto
                                     fileURL:fileURL options:options];
                PHObjectPlaceholder *placeholder =
                    request.placeholderForCreatedAsset;
                if (album && placeholder) {
                    PHAssetCollectionChangeRequest *albumChange =
                        [PHAssetCollectionChangeRequest
                            changeRequestForAssetCollection:album];
                    [albumChange addAssets:@[placeholder]];
                }
            } completionHandler:^(BOOL success, NSError *error) {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL
                                                          error:nil];
                done(success);
            }];
        } @catch (__unused NSException *e) {
            [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
            done(NO);
        }
    };
    PHAssetCollection *album = nil;
    @try {
        PHFetchOptions *options = [PHFetchOptions new];
        options.predicate = [NSPredicate predicateWithFormat:
            @"title == %@", @"截屏工具"];
        PHFetchResult<PHAssetCollection *> *result =
            [PHAssetCollection fetchAssetCollectionsWithType:
                PHAssetCollectionTypeAlbum
                subtype:PHAssetCollectionSubtypeAny options:options];
        for (PHAssetCollection *candidate in result)
            if (candidate.localIdentifier.length) { album = candidate; break; }
    } @catch (__unused NSException *e) {}
    if (album) { performSave(album); return; }
    @try {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetCollectionChangeRequest
                creationRequestForAssetCollectionWithTitle:@"截屏工具"];
        } completionHandler:^(BOOL success, NSError *error) {
            PHAssetCollection *created = nil;
            @try {
                PHFetchOptions *options = [PHFetchOptions new];
                options.predicate = [NSPredicate predicateWithFormat:
                    @"title == %@", @"截屏工具"];
                PHFetchResult<PHAssetCollection *> *result =
                    [PHAssetCollection fetchAssetCollectionsWithType:
                        PHAssetCollectionTypeAlbum
                        subtype:PHAssetCollectionSubtypeAny options:options];
                for (PHAssetCollection *candidate in result)
                    if (candidate.localIdentifier.length) {
                        created = candidate; break;
                    }
            } @catch (__unused NSException *e) {}
            performSave(created);
        }];
    } @catch (__unused NSException *e) {
        performSave(nil);
    }
}

- (void)deliverFramedImage:(UIImage *)out
                    choice:(NSInteger)choice
                   pngData:(NSData *)pngData {
    // choice: 0 相册 1 粘贴板 3 相册与粘贴板（两边都交付，历史只记一条）。
    // 成品 PNG 只编码一次（合成后台预编码），
    // 历史/相册/粘贴板共用同一份 NSData；无预编码时后台补编码一次
    // 再交付，主线程不做编码、粘贴板只赋现成数据。
    _frameReadyImage = nil;
    _frameReadyPNG = nil;
    _framePendingChoice = -1;
    if (!pngData.length) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *png = UIImagePNGRepresentation(out);
            dispatch_async(dispatch_get_main_queue(), ^{
                STSnapManager *strong = weakSelf;
                if (!strong) return;
                if (png.length) {
                    [strong deliverFramedImage:out choice:choice pngData:png];
                } else {
                    // PNG 编码失败兜底：choice 3 两边都交付。
                    if (choice == 1 || choice == 3)
                        UIPasteboard.generalPasteboard.image = out;
                    [strong addHistoryImage:out
                        rect:CGRectMake(0, 0, out.size.width, out.size.height)
                        kind:choice == 1 ? @"copy" : @"save"];
                    // 套壳交付成功只显示自动消失小提示（夕熙定）；
                    // 纯复制在此显示，相册路等写成功再显示套壳文案，
                    // 不提前报成功。
                    if (choice == 1)
                        [strong showSuccessToast:@"已套壳复制到粘贴板"];
                    else
                        [strong saveImage:out
                              successText:choice == 3
                                  ? @"已套壳保存到相册并复制到粘贴板"
                                  : @"已套壳保存到相册"];
                }
            });
        });
        return;
    }
    if (choice == 1 || choice == 3) {
        [UIPasteboard.generalPasteboard setData:pngData
                              forPasteboardType:@"public.png"];
        if (choice == 1) {
            [self addHistoryImage:out
                             rect:CGRectMake(0, 0, out.size.width, out.size.height)
                             kind:@"copy" pngData:pngData];
            [self showSuccessToast:@"已套壳复制到粘贴板"];
            return;
        }
        // choice 3：粘贴板已复制，继续走相册交付，历史只记一条 save。
    }
    [self addHistoryImage:out
                     rect:CGRectMake(0, 0, out.size.width, out.size.height)
                     kind:@"save" pngData:pngData];
    // 套壳交付成功只显示自动消失小提示（夕熙定）：写相册
    // 在后台，成功才显示、失败弹窗明说，不提前报成功。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [weakSelf saveFramedPNGDataToAlbum:pngData
                                completion:^(BOOL success) {
            if (success)
                [weakSelf showSuccessToast:choice == 3
                    ? @"已套壳保存到相册并复制到粘贴板"
                    : @"已套壳保存到相册"];
            else
                [weakSelf showToast:@"保存失败，请重试"];
        }];
    });
}

- (void)frameAskChose:(NSInteger)choice generation:(NSUInteger)generation {
    if (generation != _frameGeneration) return;
    _frameAskSheetUp = NO;
    _framePendingChoice = choice;
    if (choice == 2) { // 取消：成品已就绪直接丢弃，未就绪等合成完丢弃
        _frameReadyImage = nil;
        _frameReadyPNG = nil;
        return;
    }
    if (_frameReadyImage)
        [self deliverFramedImage:_frameReadyImage choice:choice
                         pngData:_frameReadyPNG];
    // 未就绪：选择已记下，合成完成回调里直接交付，不再弹窗。
}

- (void)applyFrameAndSave:(UIImage *)image region:(BOOL)region {
    [self applyFrameAndSave:image region:region long:NO];
}

// 长图套壳入口：壳身纵向拉长拼接，去向/水印/历史与普通套壳一致。
- (void)applyFrameAndSaveLong:(UIImage *)image {
    [self applyFrameAndSave:image region:YES long:YES];
}

- (void)applyFrameAndSave:(UIImage *)image region:(BOOL)region
                     long:(BOOL)isLong {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyFrameAndSave:image region:region long:isLong];
        });
        return;
    }
    NSInteger dest = STFrameResultDestinationValue();
    NSUInteger generation = ++_frameGeneration;
    _framePendingChoice = -1;
    _frameReadyImage = nil;
    _frameReadyPNG = nil;
    _frameAskSheetUp = NO;
    _frameAskPresentFailed = NO;
    __weak typeof(self) weakSelf = self;
    if (dest == STFrameResultAsk) {
        // 先弹窗、合成并行：用户看弹窗的工夫素材已在后台解码合成。
        STSessionAlertController *sheet = [STSessionAlertController
            alertControllerWithTitle:@"套壳完成" message:@"成品去向"
            preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"保存到相册"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) {
              [weakSelf frameAskChose:0 generation:generation];
          }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制到粘贴板"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) {
              [weakSelf frameAskChose:1 generation:generation];
          }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"相册与粘贴板"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) {
              [weakSelf frameAskChose:3 generation:generation];
          }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel
          handler:^(UIAlertAction *a) {
              [weakSelf frameAskChose:2 generation:generation];
          }]];
        if (sheet.popoverPresentationController) {
            sheet.popoverPresentationController.sourceView = [self rootView];
            sheet.popoverPresentationController.sourceRect =
                CGRectMake(CGRectGetMidX(_window.bounds),
                           _window.bounds.size.height - 80, 1, 1);
        }
        // 弹窗打不开时记下，合成完回退相册，不丢成品（原行为）。
        _frameAskSheetUp = [self presentViewController:sheet];
        _frameAskPresentFailed = !_frameAskSheetUp;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            // 全屏/选区/贴图套壳共用同一 cfg 素材：仅从未选过素材
            // (ENOENT) 才默认内置；custom 打开/合成失败绝不静默换内置，
            // 更不能覆盖用户已选素材（旧逻辑会把 active.stf 抹成内置，
            // 全屏图大更易合成失败，于是只有全屏看起来没用 cfg）。
            NSError *frameError = nil;
            // 选区框/贴图套壳用区域套壳素材，全屏与长图套壳用
            // 全屏素材，两套选择分开（夕熙定）；区域从未选过
            // 时 openRegion 回退全屏选定，行为不变。
            BOOL useRegionFrame = region && !isLong;
            STActiveFrame *frame = useRegionFrame
                ? [STActiveFrame openRegionWithError:&frameError]
                : [STActiveFrame openWithError:&frameError];
            if (!frame && frameError.code == ENOENT) {
                STSetSelectedFrame(ST_BUILTIN_ID, NULL);
                frame = useRegionFrame
                    ? [STActiveFrame openRegionWithError:&frameError]
                    : [STActiveFrame openWithError:&frameError];
            }
            // 与编辑套壳/URL 套壳一致的水印互动：截图水印+套壳水印
            // 开关都开且素材就绪才叠加；壳内模式先给源图加水印再套壳，
            // 壳外模式套壳后再给成品加水印（混合/不透明度/模糊/素材
            // 均由 STWatermarkApplyToImage 按设置处理）。动作卡片套壳、
            // 底部全屏套壳、贴图套壳共用本入口，一并生效。
            UIImage *watermarkImage = (STWatermarkShotEnabled() && STWatermarkFrameEnabled() && STWatermarkReady()) ? STLoadWatermarkLocked() : nil;
            BOOL watermarkAfter = STWatermarkModeValue() == STWatermarkModeAfterFrame;
            UIImage *current = image;
            if (watermarkImage && !watermarkAfter) current = STWatermarkApplyToImage(current, watermarkImage) ?: current;
            // 合成全后台（本块即后台队列）：优先用预热缓存的壳图+quad
            // 直接合成（免读文件/解码），未命中读一次并回填缓存，
            // 再不行退回 applyOnce 原路径。合成结果与 applyOnce 等价
            // （同 STComposite/STCompositeRegion + 同壳图 quad）。
            UIImage *out = nil;
            if (frame) {
                STSnapManager *strong = weakSelf;
                STQuad quad;
                UIImage *overlay = [strong cachedFrameOverlayForID:frame.identifier
                                                              quad:&quad];
                if (!overlay) {
                    [STAssetLoadLock() lock];
                    BOOL read = [frame readOverlayImage:&overlay quad:&quad];
                    [STAssetLoadLock() unlock];
                    if (read && overlay)
                        [strong storeFrameOverlay:overlay quad:quad
                                       identifier:frame.identifier];
                    else
                        overlay = nil;
                }
                STScrollshotLayout ssLayout;
                BOOL isScrollshot = overlay &&
                    STScrollshotLayoutForIdentifier(frame.identifier,
                        CGSizeMake(CGImageGetWidth(overlay.CGImage),
                                   CGImageGetHeight(overlay.CGImage)),
                        &ssLayout);
                if (overlay && isLong) {
                    // 长图套壳 preview-first：先小图验证素材/quad
                    // （透视 quad 在此快速失败），再全尺寸后台合成；
                    // 小图失败退化区域套壳并日志，不丢成品。
                    NSTimeInterval t0 = CACurrentMediaTime();
                    UIImage *preview = isScrollshot
                        ? STCompositeLongPreviewScrollshot(
                              current, overlay, quad, 570.0, ssLayout)
                        : STCompositeLongPreview(
                              current, overlay, quad, 570.0);
                    if (preview) {
                        out = isScrollshot
                            ? STCompositeLongScrollshot(current, overlay,
                                                        quad, ssLayout)
                            : STCompositeLong(current, overlay, quad);
                        NSLog(@"[ScreenshotTools] long frame preview %.0fms "
                              @"full %@",
                              (CACurrentMediaTime() - t0) * 1000,
                              out ? @"ok" : @"failed");
                    }
                    if (!out) {
                        NSLog(@"[ScreenshotTools] long frame fell back to "
                              @"region frame (preview %@)",
                              preview ? @"ok" : @"nil");
                        out = isScrollshot
                            ? STCompositeScrollshot(current, overlay, quad,
                                                    YES, ssLayout)
                            : STCompositeRegion(current, overlay, quad);
                    }
                } else if (overlay) {
                    out = isScrollshot
                        ? STCompositeScrollshot(current, overlay, quad,
                                                region, ssLayout)
                        : (region ? STCompositeRegion(current, overlay, quad)
                                  : STComposite(current, overlay, quad));
                }
                if (!out) {
                    // 回退路径同样串行素材加载（内置壳静态缓存无锁）。
                    [STAssetLoadLock() lock];
                    out = isLong ? [frame applyOnceLong:current] : nil;
                    if (!out) out = [frame applyOnce:current region:region];
                    [STAssetLoadLock() unlock];
                }
            }
            if (out && watermarkImage && watermarkAfter) out = STWatermarkApplyToImage(out, watermarkImage) ?: out;
            if (!out)
                NSLog(@"[ScreenshotTools] frame apply failed kind=%ld id=%@ err=%ld img=%.0fx%.0f",
                      (long)frame.kind, frame.identifier, (long)frameError.code,
                      image.size.width, image.size.height);
            BOOL failed = !out || STImageIsMostlyBlack(out);
            // 成品 PNG 在合成后台只编码一次：询问弹窗期间/直达交付前
            // 完成，历史/相册/粘贴板共用这份 NSData，不再各编一次。
            NSData *png = !failed ? UIImagePNGRepresentation(out) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                STSnapManager *strong = weakSelf;
                if (!strong || generation != strong->_frameGeneration)
                    return;
                if (failed) {
                    BOOL cancelled = strong->_framePendingChoice == 2;
                    BOOL sheetUp = strong->_frameAskSheetUp;
                    strong->_frameAskSheetUp = NO;
                    strong->_framePendingChoice = -1;
                    if (cancelled) return; // 用户已取消，不再打扰
                    if (sheetUp)
                        [strong->_window.rootViewController
                                .presentedViewController
                            dismissViewControllerAnimated:YES completion:nil];
                    [strong showToast:@"套壳失败：素材不可用"];
                    return;
                }
                // 套壳结果去向（设置「套壳结果」）：相册/粘贴板/
                // 相册与粘贴板/询问，不再悬浮贴图；历史仍记录。
                if (dest == STFrameResultPasteboard ||
                    dest == STFrameResultAlbumAndPasteboard) {
                    [strong deliverFramedImage:out
                                        choice:dest == STFrameResultPasteboard
                                            ? 1 : 3
                                       pngData:png];
                } else if (dest == STFrameResultAsk) {
                    NSInteger choice = strong->_framePendingChoice;
                    if (choice == 0 || choice == 1 || choice == 3) {
                        [strong deliverFramedImage:out choice:choice
                                           pngData:png];
                    } else if (choice == 2) {
                        strong->_framePendingChoice = -1; // 已取消，丢弃
                    } else if (strong->_frameAskPresentFailed) {
                        [strong deliverFramedImage:out choice:0
                                           pngData:png];
                    } else {
                        // 弹窗还在：成品+PNG 预加载就绪，点选即交付。
                        strong->_frameReadyImage = out;
                        strong->_frameReadyPNG = png;
                    }
                } else {
                    [strong deliverFramedImage:out choice:0 pngData:png];
                }
            });
        }
    });
}

// 失败/需确认提示走系统弹窗（UIAlertController）；成功提示
// 走 showSuccessToast 自动消失小胶囊、不用点确定（夕熙定）。
// 卡片面板（OCR/历史/动作条）保留。
- (void)showToast:(NSString *)text {
    if (!text.length || !STNoticeAllowedForText(text)) return;
    if ([text hasSuffix:@"…"]) { [self showProgressToast:text]; return; }
    if (![self stIsSpringBoardProcess]) {
        [self stHostShowToast:text progress:NO];
        return;
    }
    if (![self ensureWindow]) return;
    [_toastLabel removeFromSuperview];
    _toastLabel = nil;
    ++_toastToken;
    _window.hidden = NO;
    UIViewController *root = _window.rootViewController;
    if (!root) return;
    __block UIViewController *presenter = root;
    while (presenter.presentedViewController)
        presenter = presenter.presentedViewController;
    __weak typeof(self) weakSelf = self;
    void (^present)(void) = ^{
        STSessionAlertController *alert = [STSessionAlertController
            alertControllerWithTitle:text.length <= 24 ? text : @"截图工具"
                             message:text.length <= 24 ? nil : text
                      preferredStyle:UIAlertControllerStyleAlert];
        if (weakSelf) {
            STSnapManager *strong = weakSelf;
            if (strong->_cropView || strong->_panelView ||
                strong->_translateOverlayView)
                alert.sessionRotation = strong->_viewerRotation;
        }
        [alert addAction:[UIAlertAction
            actionWithTitle:@"确定"
                      style:UIAlertActionStyleDefault
                    handler:^(__unused UIAlertAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf refreshWindowVisibility];
            });
        }]];
        [presenter presentViewController:alert animated:YES completion:^{
            [weakSelf refreshWindowVisibility];
        }];
    };
    // 上一个单键提示弹窗还在：先收掉再弹新的，不叠两层。
    if ([presenter isKindOfClass:UIAlertController.class] &&
        ((UIAlertController *)presenter).actions.count == 1 &&
        presenter.presentingViewController) {
        presenter = presenter.presentingViewController;
        [presenter dismissViewControllerAnimated:NO completion:present];
    } else {
        present();
    }
    [self refreshWindowVisibility];
}

// 成功小提示：复用自动消失胶囊（宿主进程挂宿主视图、
// SpringBoard 挂全局窗），只显示、不用点确定（夕熙定）。
- (void)showSuccessToast:(NSString *)text {
    [self showProgressToast:text];
}

// 进行中提示（识别中…/翻译中…）是 HUD 不是弹窗：保留小胶囊，
// 免得系统弹窗挡住随后打开的 OCR/翻译卡片面板（面板保留自绘）。
- (void)showProgressToast:(NSString *)text {
    if (!text.length || !STNoticeAllowedForText(text)) return;
    if (![self stIsSpringBoardProcess]) {
        [self stHostShowToast:text progress:YES];
        return;
    }
    if (![self ensureWindow]) return;
    [_toastLabel removeFromSuperview];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.textAlignment = NSTextAlignmentCenter;
    // 系统原生次级背景胶囊（无毛玻璃），深浅自动。
    label.backgroundColor = UIColor.secondarySystemBackgroundColor;
    label.layer.cornerRadius = 18;
    label.layer.cornerCurve = kCACornerCurveContinuous;
    label.clipsToBounds = YES;
    label.numberOfLines = 2;
    label.userInteractionEnabled = NO;
    [self refreshViewerRotationFromContentIfIdle];
    // 胶囊跟随内容方向：内容底部中央、文字正对内容。
    CGSize viewer = [self viewerBoundsSize];
    CGSize max = CGSizeMake(viewer.width - 64, 72);
    CGSize fit = [label sizeThatFits:max];
    CGFloat w = MIN(max.width + 32, fit.width + 32);
    CGFloat h = MAX(36, fit.height + 16);
    label.bounds = CGRectMake(0, 0, w, h);
    CGPoint down = CGPointMake(-sin(_viewerRotation),
                               cos(_viewerRotation));
    CGFloat dist = viewer.height / 2 - 96 - h / 2;
    label.center = CGPointMake(_window.bounds.size.width / 2 +
                                   down.x * dist,
                               _window.bounds.size.height / 2 +
                                   down.y * dist);
    label.transform = CGAffineTransformMakeRotation(_viewerRotation);
    label.autoresizingMask = UIViewAutoresizingNone;
    label.alpha = 0;
    [[self rootView] addSubview:label];
    _toastLabel = label;
    [self refreshWindowVisibility];
    [UIView animateWithDuration:0.2 animations:^{ label.alpha = 1; }];
    NSUInteger token = ++_toastToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.7 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong || strong->_toastToken != token) return;
        [UIView animateWithDuration:0.25 animations:^{
            label.alpha = 0;
        } completion:^(BOOL finished) {
            [label removeFromSuperview];
            if (strong->_toastLabel == label) strong->_toastLabel = nil;
            [strong refreshWindowVisibility];
        }];
    });
}

// ---------- 历史 ----------

- (NSString *)historyDirectory {
    // 历史贴图在素材根「历史贴图」夹（/var/mobile/ScreenshotTools/历史贴图，
    // 必可写）：更旧目录在 <jb前缀>/Library/Application Support/
    // ScreenshotTools/snap-history，打包后常为 root 0755，
    // SpringBoard(mobile) 建不了目录写不了文件且失败全静默 -> 历史永远空。
    NSString *dir = STHistoryFolder();
    STEnsureAssetFolders();
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir])
        NSLog(@"[ScreenshotTools] history dir create failed %@", dir);
    // 一次性迁移旧目录已有记录（只复制缺失、不覆盖、不删源）：
    // 旧素材根「历史记录」与 snap-history。index.plist 已有新版时
    // 不覆盖，旧图文件补进来也不会串索引。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        STCopyMissingAssetItems(
            @"/var/mobile/Documents/截图工具素材/历史记录", dir);
        NSString *oldBase = STSharedSupportFolder();
        if (oldBase.length)
            STCopyMissingAssetItems(
                [oldBase stringByAppendingPathComponent:@"snap-history"],
                dir);
    });
    return dir;
}

- (NSArray<NSDictionary *> *)loadHistoryEntries {
    NSString *dir = [self historyDirectory];
    if (!dir) return @[];
    NSString *index = [dir stringByAppendingPathComponent:@"index.plist"];
    NSArray *raw = [NSArray arrayWithContentsOfFile:index];
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (id item in raw) {
        if (![item isKindOfClass:NSDictionary.class] ||
            ![item[@"file"] isKindOfClass:NSString.class]) continue;
        NSString *file = item[@"file"];
        if (![file isEqualToString:file.lastPathComponent]) continue;
        // 过滤图片文件已丢失的条目，避免面板空白格。
        if (![[NSFileManager defaultManager]
                fileExistsAtPath:[dir stringByAppendingPathComponent:file]])
            continue;
        [entries addObject:item];
    }
    return entries;
}

// 按保留张数清理：超过时删日期（time）最早的条目，原图+缩略图
// +内存缓存一起删。entries 原地修改，调用方负责写回 index。
// 历史队列调用。例：保留 2 张、现有 2026/12/29 与 2027/01/01
// 两张再新增一张，删 2026/12/29 那张。
- (void)pruneHistoryEntries:(NSMutableArray<NSDictionary *> *)entries
                  directory:(NSString *)dir {
    NSUInteger limit = STHistoryRetainCount();
    _lastHistoryRetainCount = limit;
    if (entries.count <= limit) return;
    // 按日期升序排（同日期保持原序），最前面 excess 张就是要删的；
    // 不只按 index 顺序删，迁移/去重挪动后顺序与日期可能不一致。
    NSArray<NSDictionary *> *byDate =
        [entries sortedArrayWithOptions:NSSortStable
                       usingComparator:^NSComparisonResult(
                           NSDictionary *a, NSDictionary *b) {
        NSTimeInterval ta = [a[@"time"] doubleValue];
        NSTimeInterval tb = [b[@"time"] doubleValue];
        if (ta < tb) return NSOrderedAscending;
        if (ta > tb) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSUInteger excess = entries.count - limit;
    for (NSUInteger i = 0; i < excess; i++) {
        NSDictionary *entry = byDate[i];
        NSString *file = entry[@"file"];
        if ([file isKindOfClass:NSString.class] &&
            [file isEqualToString:file.lastPathComponent]) {
            [[NSFileManager defaultManager]
                removeItemAtPath:[dir stringByAppendingPathComponent:file]
                           error:nil];
            NSString *thumbPath = [self historyThumbPathForFile:file];
            if (thumbPath)
                [[NSFileManager defaultManager]
                    removeItemAtPath:thumbPath error:nil];
            [_historyThumbCache removeObjectForKey:file];
        }
        [entries removeObject:entry];
    }
}
// 设置里改小保留张数后立刻清理存量（不等下次新增）。历史队列调用。
- (void)pruneHistoryToRetainLimitOnQueue {
    NSString *dir = [self historyDirectory];
    if (!dir) return;
    NSMutableArray<NSDictionary *> *entries =
        [[self loadHistoryEntries] mutableCopy];
    if (entries.count <= STHistoryRetainCount()) {
        _lastHistoryRetainCount = STHistoryRetainCount();
        return;
    }
    [self pruneHistoryEntries:entries directory:dir];
    if (![entries writeToFile:
            [dir stringByAppendingPathComponent:@"index.plist"]
                   atomically:YES])
        NSLog(@"[ScreenshotTools] history index write failed");
}

- (void)addHistoryImage:(UIImage *)image rect:(CGRect)rect kind:(NSString *)kind {
    [self addHistoryImage:image rect:rect kind:kind pngData:nil];
}

// pngData 非空时历史文件直接写这份数据（套壳成品与相册/粘贴板共用
// 一次编码），不再对同一张图二次编码。指纹计算也移入历史队列，
// 主线程只派发。
- (void)addHistoryImage:(UIImage *)image rect:(CGRect)rect kind:(NSString *)kind
                pngData:(NSData *)pngData {
    if (!image.CGImage) return;
    if (!kind.length) kind = @"pin";
    NSString *rectString = NSStringFromCGRect(rect);
    NSString *centerString = NSStringFromCGPoint(
        CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect)));
    dispatch_async(_historyQueue, ^{
        // 内容指纹（缩略图指纹 + 像素尺寸）作去重键（后台算）。
        NSData *print = STSourceFingerprint(image);
        NSString *hash = print.length
            ? [NSString stringWithFormat:@"%@-%zux%zu",
                  [print base64EncodedStringWithOptions:0],
                  (size_t)CGImageGetWidth(image.CGImage),
                  (size_t)CGImageGetHeight(image.CGImage)]
            : nil;
        NSString *dir = [self historyDirectory];
        if (!dir) return;
        NSMutableArray<NSDictionary *> *entries =
            [[self loadHistoryEntries] mutableCopy];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        // 去重：同图在 10 分钟内重复操作（贴图后又复制/保存等）不新增条目，
        // 只更新来源类型与时间并移到最新。
        if (hash.length) {
            for (NSInteger i = (NSInteger)entries.count - 1; i >= 0; i--) {
                NSDictionary *entry = entries[(NSUInteger)i];
                if (![entry[@"hash"] isEqualToString:hash]) continue;
                NSTimeInterval t = [entry[@"time"] doubleValue];
                if (now - t > 600) break;
                // 去重命中但图片文件已丢失：落到正常写图路径重写，
                // 否则条目永久指向不存在的文件、面板空白。
                NSString *oldFile = entry[@"file"];
                if (![oldFile isKindOfClass:NSString.class] ||
                    ![[NSFileManager defaultManager] fileExistsAtPath:
                        [dir stringByAppendingPathComponent:oldFile]]) {
                    [entries removeObjectAtIndex:(NSUInteger)i];
                    break;
                }
                NSMutableDictionary *updated = [entry mutableCopy];
                updated[@"kind"] = kind;
                updated[@"time"] = @(now);
                if (rectString.length) updated[@"rect"] = rectString;
                if (centerString.length) updated[@"center"] = centerString;
                [entries removeObjectAtIndex:(NSUInteger)i];
                [entries addObject:updated];
                [self ensureHistoryThumbnailForFile:oldFile image:image];
                // 去重不新增也照样按保留张数清理（改小后第一次
                // 操作恰好去重命中时不漏清）。
                [self pruneHistoryEntries:entries directory:dir];
                if (![entries writeToFile:
                        [dir stringByAppendingPathComponent:@"index.plist"]
                               atomically:YES])
                    NSLog(@"[ScreenshotTools] history index write failed");
                return;
            }
        }
        NSData *png = pngData.length ? pngData
            : UIImagePNGRepresentation(image); // 编码放后台，不卡主线程
        if (!png.length) return;
        NSString *name = [NSString stringWithFormat:@"snap-%lld-%u.png",
            (long long)(now * 1000),
            (unsigned)arc4random_uniform(100000)];
        NSError *writeError = nil;
        if (![png writeToFile:[dir stringByAppendingPathComponent:name]
                      options:NSDataWritingAtomic error:&writeError]) {
            NSLog(@"[ScreenshotTools] history png write failed: %@",
                  writeError.localizedDescription);
            return;
        }
        // 记录时就生成缩略图落盘+进内存，打开历史不用再解原图加载。
        [self ensureHistoryThumbnailForFile:name image:image];
        NSMutableDictionary *entry = [@{
            @"file": name,
            @"time": @(now),
            @"rect": rectString ?: @"",
            @"center": centerString ?: @"",
            @"kind": kind,
        } mutableCopy];
        if (hash.length) entry[@"hash"] = hash;
        [entries addObject:entry];
        // 超过保留张数自动清理日期最早的（原图+缩略图）。
        [self pruneHistoryEntries:entries directory:dir];
        if (![entries writeToFile:
                [dir stringByAppendingPathComponent:@"index.plist"]
                       atomically:YES])
            NSLog(@"[ScreenshotTools] history index write failed");
    });
}

- (UIImage *)historyImageForEntry:(NSDictionary *)entry {
    NSString *dir = [self historyDirectory];
    NSString *file = entry[@"file"];
    if (!dir || ![file isKindOfClass:NSString.class]) return nil;
    // 只接受纯文件名，防路径穿越
    if (![file isEqualToString:file.lastPathComponent]) return nil;
    UIImage *img = [UIImage imageWithContentsOfFile:
        [dir stringByAppendingPathComponent:file]];
    if (img.CGImage) // PNG 无 scale 信息，按屏幕 scale 还原点尺寸
        img = [UIImage imageWithCGImage:img.CGImage
                                  scale:STHistoryDisplayScale()
                            orientation:UIImageOrientationUp];
    return img;
}

// 历史缩略图：记录时生成固定尺寸 PNG 落盘（历史贴图/缩略图/，在素材
// 根下重装不丢）+ NSCache 内存缓存，SpringBoard 启动后台预热进内存。
// 打开历史直接命中内存上图，不解原图、不空白等待；落盘缺失（旧记录）
// 才降采样原图并补写落盘，之后同样免加载。只显示图，不显示来源标签。
- (NSString *)historyThumbDirectory {
    NSString *dir = [[self historyDirectory]
        stringByAppendingPathComponent:@"缩略图"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
- (NSString *)historyThumbPathForFile:(NSString *)file {
    if (![file isKindOfClass:NSString.class] || !file.length ||
        ![file isEqualToString:file.lastPathComponent]) return nil;
    return [[self historyThumbDirectory]
        stringByAppendingPathComponent:file];
}
- (void)cacheHistoryThumbnail:(UIImage *)thumb forFile:(NSString *)file {
    if (!thumb || !file.length) return;
    CGFloat scale = STHistoryDisplayScale();
    NSUInteger cost = (NSUInteger)(thumb.size.width * scale) *
                      (NSUInteger)(thumb.size.height * scale) * 4;
    [_historyThumbCache setObject:thumb forKey:file cost:cost];
}
// ImageIO 降采样解码（缩略图文件与原图共用，不解全图）。
- (UIImage *)decodeHistoryThumbnailAtPath:(NSString *)path {
    if (!path.length) return nil;
    UIImage *thumb = nil;
    CGImageSourceRef src = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (src) {
        NSDictionary *options = @{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(STHistoryThumbMaxPixel),
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(
            src, 0, (__bridge CFDictionaryRef)options);
        if (cg) {
            thumb = [UIImage imageWithCGImage:cg
                                        scale:STHistoryDisplayScale()
                                  orientation:UIImageOrientationUp];
            CGImageRelease(cg);
        }
        CFRelease(src);
    }
    return thumb;
}
// 由原图生成缩略图落盘+进内存；已落盘只补内存。历史队列/预热线程调用。
- (void)ensureHistoryThumbnailForFile:(NSString *)file image:(UIImage *)image {
    NSString *thumbPath = [self historyThumbPathForFile:file];
    if (!thumbPath) return;
    if ([[NSFileManager defaultManager] fileExistsAtPath:thumbPath]) {
        if (![_historyThumbCache objectForKey:file])
            [self cacheHistoryThumbnail:
                [self decodeHistoryThumbnailAtPath:thumbPath] forFile:file];
        return;
    }
    if (!image.CGImage) return;
    CGFloat w = image.size.width * image.scale;
    CGFloat h = image.size.height * image.scale;
    CGFloat ratio = MIN(1.0, STHistoryThumbMaxPixel / MAX(w, h));
    CGSize size = CGSizeMake(MAX(1, floor(w * ratio)),
                             MAX(1, floor(h * ratio)));
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = NO; // 保留透明（套壳图四角不填黑/白）
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *thumb = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
            [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }];
    NSData *png = UIImagePNGRepresentation(thumb);
    if (png.length)
        [png writeToFile:thumbPath options:NSDataWritingAtomic error:nil];
    if (!thumb.CGImage) return;
    // 内存里放按屏幕 scale 还原点尺寸的版本，与落盘解码口径一致。
    [self cacheHistoryThumbnail:
        [UIImage imageWithCGImage:thumb.CGImage
                            scale:STHistoryDisplayScale()
                      orientation:UIImageOrientationUp]
                        forFile:file];
}
// 启动预热：最新在前串行读落盘缩略图进内存，缺失的由原图生成补落盘；
// 顺手清掉已删记录的孤儿缩略图。后台 utility 线程，不卡启动/主线程。
- (void)prewarmHistoryThumbnails {
    @autoreleasepool {
        NSArray<NSDictionary *> *entries = [self loadHistoryEntries];
        NSMutableSet<NSString *> *live = [NSMutableSet set];
        for (NSDictionary *entry in entries.reverseObjectEnumerator) {
            @autoreleasepool {
                NSString *file = entry[@"file"];
                if (![file isKindOfClass:NSString.class]) continue;
                [live addObject:file];
                if ([_historyThumbCache objectForKey:file]) continue;
                NSString *thumbPath = [self historyThumbPathForFile:file];
                UIImage *thumb = [self decodeHistoryThumbnailAtPath:thumbPath];
                if (thumb) {
                    [self cacheHistoryThumbnail:thumb forFile:file];
                } else {
                    NSString *path = [[self historyDirectory]
                        stringByAppendingPathComponent:file];
                    thumb = [self decodeHistoryThumbnailAtPath:path];
                    if (thumb) {
                        NSData *png = UIImagePNGRepresentation(thumb);
                        if (png.length && thumbPath)
                            [png writeToFile:thumbPath
                                     options:NSDataWritingAtomic error:nil];
                        [self cacheHistoryThumbnail:thumb forFile:file];
                    }
                }
            }
        }
        NSString *thumbDir = [self historyThumbDirectory];
        for (NSString *name in [[NSFileManager defaultManager]
                contentsOfDirectoryAtPath:thumbDir error:nil])
            if (![live containsObject:name])
                [[NSFileManager defaultManager]
                    removeItemAtPath:[thumbDir
                        stringByAppendingPathComponent:name] error:nil];
    }
}
- (UIImage *)cachedHistoryThumbnailForEntry:(NSDictionary *)entry {
    NSString *file = entry[@"file"];
    return [file isKindOfClass:NSString.class]
        ? [_historyThumbCache objectForKey:file] : nil;
}
- (void)loadHistoryThumbnailForEntry:(NSDictionary *)entry
                          completion:(void (^)(UIImage *))completion {
    NSString *file = entry[@"file"];
    if (![file isKindOfClass:NSString.class] ||
        ![file isEqualToString:file.lastPathComponent]) {
        if (completion) completion(nil);
        return;
    }
    UIImage *cached = [_historyThumbCache objectForKey:file];
    if (cached) {
        if (completion) completion(cached);
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(_historyThumbQueue, ^{
        @autoreleasepool {
            STSnapManager *strong = weakSelf;
            UIImage *thumb = nil;
            if (strong) {
                // 先读落盘小缩略图；缺失才降采样原图并补落盘。
                NSString *thumbPath = [strong historyThumbPathForFile:file];
                thumb = [strong decodeHistoryThumbnailAtPath:thumbPath];
                if (!thumb) {
                    NSString *path = [[strong historyDirectory]
                        stringByAppendingPathComponent:file];
                    thumb = [strong decodeHistoryThumbnailAtPath:path];
                    if (thumb && thumbPath) {
                        NSData *png = UIImagePNGRepresentation(thumb);
                        if (png.length)
                            [png writeToFile:thumbPath
                                     options:NSDataWritingAtomic error:nil];
                    }
                }
                [strong cacheHistoryThumbnail:thumb forFile:file];
            }
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(thumb);
                });
            }
        }
    });
}

- (CGRect)historyRectForEntry:(NSDictionary *)entry image:(UIImage *)image {
    NSString *s = entry[@"rect"];
    if ([s isKindOfClass:NSString.class] && s.length) {
        CGRect r = CGRectFromString(s);
        if (r.size.width >= 1 && r.size.height >= 1) return r;
    }
    CGSize size = image.size;
    return CGRectMake((_window.bounds.size.width - size.width) / 2,
                      (_window.bounds.size.height - size.height) / 2,
                      size.width, size.height);
}

- (void)openLastSnap {
    if (![self ensureWindow]) return;
    dispatch_sync(_historyQueue, ^{}); // 排空异步写入，刚记录的也能打开
    NSDictionary *last = [self loadHistoryEntries].lastObject;
    UIImage *image = last ? [self historyImageForEntry:last] : nil;
    if (!image) {
        [self showToast:@"没有历史记录"];
        return;
    }
    [self addPinImage:image frame:[self historyRectForEntry:last image:image]
             animated:YES];
}

- (void)deleteHistoryEntry:(NSDictionary *)entry {
    NSString *file = entry[@"file"];
    if ([file isKindOfClass:NSString.class])
        [_historyThumbCache removeObjectForKey:file];
    dispatch_async(_historyQueue, ^{
        NSString *dir = [self historyDirectory];
        if (!dir) return;
        NSMutableArray<NSDictionary *> *entries =
            [[self loadHistoryEntries] mutableCopy];
        [entries removeObject:entry];
        if ([file isKindOfClass:NSString.class] &&
            [file isEqualToString:file.lastPathComponent]) {
            [[NSFileManager defaultManager]
                removeItemAtPath:[dir stringByAppendingPathComponent:file] error:nil];
            NSString *thumbPath = [self historyThumbPathForFile:file];
            if (thumbPath)
                [[NSFileManager defaultManager]
                    removeItemAtPath:thumbPath error:nil];
        }
        [entries writeToFile:[dir stringByAppendingPathComponent:@"index.plist"]
                  atomically:YES];
    });
}

// ---------- 面板（历史 / OCR） ----------

// OCR sheet 图标下注释小字（复制原文/翻译/看原文/字号），
// 让用户一眼知道每个图标作用；不收触摸，点按仍落图标本身。
static UILabel *STOCRCaptionLabel(NSString *text, CGRect frame,
                                  NSInteger tag) {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.tag = tag;
    label.text = text;
    label.font = [UIFont systemFontOfSize:10];
    label.textColor = UIColor.secondaryLabelColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.adjustsFontSizeToFitWidth = YES; // 「复制10行」等长注释不截断
    label.minimumScaleFactor = 0.8;
    label.userInteractionEnabled = NO;
    return label;
}

// 当前前台 App bundle id（SpringBoard 私有
// _accessibilityFrontMostApplication 动态调用）：桌面/锁屏返回
// 空串，API 不存在返回 nil（未知，不据此隐藏卡片）。
- (NSString *)stFrontmostBundleID {
    UIApplication *app = UIApplication.sharedApplication;
    SEL sel = NSSelectorFromString(@"_accessibilityFrontMostApplication");
    if (![app respondsToSelector:sel]) return nil;
    id front = ((id (*)(id, SEL))objc_msgSend)(app, sel);
    if (!front) return @"";
    if (![front respondsToSelector:@selector(bundleIdentifier)])
        return nil;
    NSString *bundleID = ((NSString * (*)(id, SEL))objc_msgSend)(
        front, @selector(bundleIdentifier));
    return bundleID ?: @"";
}

// 本地兜底 OCR 面板跟所属 App 走：上滑回桌面/切到别的
// App 时卡片不跟走、暂时隐藏，回到原 App 继续显示；点
// 下拉/复制等主动关闭才销毁。面板在场时 0.25 秒轮询前台
// App。宿主真 sheet 不需要轮询，系统本身跟 App 走。
- (void)stOCRPanelOwnerTimerFired:(NSTimer *)timer {
    (void)timer;
    if (!_panelView || !_ocrPanelOwnerBundleID) return;
    NSString *current = [self stFrontmostBundleID];
    if (!current) return; // 读不到前台不乱藏
    BOOL suspended = ![current isEqualToString:_ocrPanelOwnerBundleID];
    if (suspended == _ocrPanelSuspended) return;
    _ocrPanelSuspended = suspended;
    _panelView.hidden = suspended;
    if (!suspended) [self relayoutPanelForViewerRotation];
    [self refreshWindowVisibility];
}

- (void)stOCRStartPanelOwnerTracking {
    [_ocrPanelOwnerTimer invalidate];
    _ocrPanelOwnerTimer = nil;
    _ocrPanelOwnerBundleID = [self stFrontmostBundleID];
    _ocrPanelSuspended = NO;
    if (!_ocrPanelOwnerBundleID) return; // 前台未知就不跟随隐藏
    _ocrPanelOwnerTimer = [NSTimer
        timerWithTimeInterval:0.25 target:self
                     selector:@selector(stOCRPanelOwnerTimerFired:)
                     userInfo:nil repeats:YES];
    _ocrPanelOwnerTimer.tolerance = 0.05;
    [[NSRunLoop mainRunLoop] addTimer:_ocrPanelOwnerTimer
                              forMode:NSRunLoopCommonModes];
}

- (void)stOCRStopPanelOwnerTracking {
    [_ocrPanelOwnerTimer invalidate];
    _ocrPanelOwnerTimer = nil;
    _ocrPanelOwnerBundleID = nil;
    _ocrPanelSuspended = NO;
}

// OCR sheet 按高度比例贴底排版（全宽、只上两角圆角），
// 文本区随高度伸缩（stOCRLayoutToolbarInCard 重排）。
- (void)stOCRLayoutSheetCard:(UIView *)card fraction:(CGFloat)fraction {
    if (!card || !_panelView) return;
    CGSize bounds = _panelView.bounds.size;
    CGFloat cardH = bounds.height * fraction;
    card.frame = CGRectMake(0, bounds.height - cardH,
                            bounds.width, cardH);
    UIView *grabber = [card viewWithTag:9120];
    if (grabber)
        grabber.frame = CGRectMake((bounds.width - 36) / 2, 6, 36, 5);
    if ([card viewWithTag:9109])
        [self stOCRLayoutToolbarInCard:card];
}

// OCR sheet 上下滑拖动（detents 两档 + 下拉关闭）：标题行
// 整行（预览下方、模式分段上方，图标/字号滑杆区）与顶部
// 把手都可上下拉——上拉低档→90、下拉 90→低档、低档再下拉
// 整卡跟手下移，拉够/快甩关闭，不够弹簧回弹。预览内滚/
// 文本区滚动/滑选不受影响（手势只收把手+标题行，见
// shouldReceiveTouch；
// 竖直占优才起手，滑杆横拖/图标点按照常，见
// gestureRecognizerShouldBegin）。
- (void)ocrSheetPanned:(UIPanGestureRecognizer *)gesture {
    UIView *card = [_panelView viewWithTag:9001];
    if (!card || _panelView.bounds.size.height < 1) return;
    CGFloat panelH = _panelView.bounds.size.height;
    // 低档比例随方向走（竖屏 50%、横屏保底 300pt 换算），
    // 面板 bounds 已是观看者方向尺寸。
    CGFloat lowFraction =
        STOCRSheetLowFraction(_panelView.bounds.size);
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _ocrSheetDragStartFraction = _ocrSheetFraction;
        [card.layer removeAllAnimations];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGFloat raw = _ocrSheetDragStartFraction -
            [gesture translationInView:_panelView].y / panelH;
        if (raw >= lowFraction) {
            // 低档↔90 拖档：卡片贴底改高，90% 以上橡皮筋封顶。
            _ocrSheetFraction = MIN(0.92, raw);
            card.transform = CGAffineTransformIdentity;
            [self stOCRLayoutSheetCard:card
                              fraction:_ocrSheetFraction];
        } else {
            // 低档再往下拖 = 下拉关闭跟手：卡高保持低档，
            // 整卡随手指下移（照系统 sheet，不压缩内容）。
            // 必须先清 transform 再排版设 frame：transform
            // 非 identity 时设 frame 会反算 center 把位移吃掉，
            // 下一次 Changed 再设新 transform 只剩相邻两帧的
            // 位移差，卡片原地卡住不跟手、松手才直接消失
            // （2026-12-31 真机录屏实证）。清掉再排版、最后
            // 设回全量 excess，卡片才逐帧跟手指下移。
            _ocrSheetFraction = lowFraction;
            card.transform = CGAffineTransformIdentity;
            [self stOCRLayoutSheetCard:card fraction:lowFraction];
            CGFloat excess = (lowFraction - raw) * panelH;
            card.transform =
                CGAffineTransformMakeTranslation(0, excess);
        }
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled) {
        CGFloat velocity = [gesture velocityInView:_panelView].y;
        CGFloat raw = _ocrSheetDragStartFraction -
            [gesture translationInView:_panelView].y / panelH;
        CGFloat excess = MAX(0, (lowFraction - raw) * panelH);
        // 下拉够远或快速下甩 = 关闭，滑下动画在 dismissPanel
        // 弹性续上当前位移；不够则弹簧回弹低档。
        if (gesture.state == UIGestureRecognizerStateEnded &&
            (excess > 120 || (excess > 24 && velocity > 900))) {
            [self dismissPanel];
            return;
        }
        CGFloat detents[] = {lowFraction, 0.90};
        CGFloat target = detents[0];
        CGFloat best = CGFLOAT_MAX;
        for (int i = 0; i < 2; i++) {
            CGFloat diff = fabs(detents[i] - raw);
            if (diff < best) { best = diff; target = detents[i]; }
        }
        if (velocity < -500 && target < 0.90)
            target = 0.90;
        else if (velocity > 500 && target > lowFraction)
            target = lowFraction;
        _ocrSheetFraction = target;
        // 吸附/回弹带弹性（照 HammerIt 系统 sheet 手感）：
        // 弹簧阻尼 0.82 略过冲，初速随甩动速度。
        CGFloat springVelocity =
            MAX(0, MIN(2.0, fabs(velocity) / 400.0));
        [UIView animateWithDuration:0.45
                              delay:0
             usingSpringWithDamping:0.82
              initialSpringVelocity:springVelocity
                            options:UIViewAnimationOptionAllowUserInteraction |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            card.transform = CGAffineTransformIdentity;
            [self stOCRLayoutSheetCard:card fraction:target];
        } completion:nil];
    }
}



// OCR sheet 卡片外壳（宿主真 sheet 与本地兜底面板共用同一张
// 卡）：整卡一层 Prominent 毛玻璃满强度、无边线、无关闭键
// （下拉关闭）。
// hostSheet=YES 时把手/上下滑/圆角全交系统 sheet，不自绘；
// 本地兜底才自绘把手 + 拖动手势模拟 detents。
- (UIView *)stOCRMakeSheetCardWithFrame:(CGRect)frame
                              hostSheet:(BOOL)hostSheet {
    UIView *card = [[UIView alloc] initWithFrame:frame];
    card.tag = 9001;
    card.backgroundColor = UIColor.clearColor;
    card.clipsToBounds = YES;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    if (!hostSheet) {
        card.layer.cornerRadius = 20;
        card.layer.maskedCorners = kCALayerMinXMinYCorner |
                                   kCALayerMaxXMinYCorner;
    }
    // 整卡背景一层（夕熙定）：整张卡 Prominent 满强度
    // （alpha 1.0，同 HammerIt Prominent 档程度），不再
    // Thick 分区 mask 挖洞。选中预览与原文/译文正文区
    // 在此层上叠半透灰区分（tag 9141/9142）。不叠白。
    // 系统 sheet 本身不给材质——宿主 VC 与卡片都是透明
    // 底时底下内容会锐利透出来（#367 真机图实证），
    // 不能指望系统 sheet 垫底。
    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect
            effectWithStyle:UIBlurEffectStyleProminent]];
    blur.alpha = 1.0;
    blur.frame = card.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    blur.tag = 9002;
    blur.userInteractionEnabled = NO;
    [card addSubview:blur];
    // 卡内图标键透明直接露整卡 Prominent 毛玻璃，不叠白；
    // 选中预览/正文区叠半透灰层区分（见 selPreview/tv 处）。
    CGFloat cardW = frame.size.width;
    if (!hostSheet) {
        // 本地兜底把手 + 上下滑拖动（真 sheet 用系统把手）。
        UIView *grabber = [[UIView alloc]
            initWithFrame:CGRectMake((cardW - 36) / 2, 6, 36, 5)];
        grabber.tag = 9120;
        grabber.backgroundColor =
            [UIColor.secondaryLabelColor colorWithAlphaComponent:0.45];
        grabber.layer.cornerRadius = 2.5;
        grabber.userInteractionEnabled = NO;
        [card addSubview:grabber];
        UIPanGestureRecognizer *sheetPan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(ocrSheetPanned:)];
        sheetPan.name = @"stOCRSheetPan";
        sheetPan.maximumNumberOfTouches = 1;
        sheetPan.delegate = self;
        [card addGestureRecognizer:sheetPan];
    }
    // 无关闭键（夕熙定）：下拉卡片关闭，标题行整行可拖
    // （宿主真 sheet 系统拖动、本地兜底 ocrSheetPanned），
    // 字号滑杆因此可吃满标题行右侧宽度。
    return card;
}

// 历史：居中系统原生背景卡片。OCR：照 HammerIt 底部 sheet
// ——全宽贴底、从底部滑出、把手上下拖两档 detents、整卡
// 一层背景、文本/预览/图标同层叠底、无边框线条；
// 切 App 不跟走、回来继续显示。
// 返回卡片本身，内容由调用方填充，深浅模式由语义色自动适配。
- (UIView *)presentPanelWithTitle:(NSString *)title cardHeight:(CGFloat)cardHeight {
    return [self presentPanelWithTitle:title cardHeight:cardHeight cardWidth:0];
}
- (UIView *)presentPanelWithTitle:(NSString *)title
                       cardHeight:(CGFloat)cardHeight
                        cardWidth:(CGFloat)requestedWidth {
    return [self presentPanelWithTitle:title cardHeight:cardHeight
                             cardWidth:requestedWidth hammerSheet:NO];
}
- (UIView *)presentPanelWithTitle:(NSString *)title
                       cardHeight:(CGFloat)cardHeight
                        cardWidth:(CGFloat)requestedWidth
                      hammerSheet:(BOOL)hammerSheet {
    [self dismissPanel];
    if (![self ensureWindow]) return nil;
    [self refreshViewerRotationFromContentIfIdle];
    // 面板跟随内容方向：按内容尺寸排版、整层转正。
    CGSize viewerSize = [self viewerBoundsSize];
    CGRect bounds = CGRectMake(0, 0, viewerSize.width, viewerSize.height);
    UIView *dim = [[UIView alloc] initWithFrame:bounds];
    dim.center = CGPointMake(_window.bounds.size.width / 2,
                             _window.bounds.size.height / 2);
    dim.transform = CGAffineTransformMakeRotation(_viewerRotation);
    // HammerIt 真 sheet 只有一层模糊、无额外压暗层；这里留
    // 2% 黑仅为整层像素非透明、触摸不穿透到下层（肉眼无压暗）。
    // 历史卡片保持原压暗。
    dim.backgroundColor = [UIColor colorWithWhite:0
                                            alpha:hammerSheet ? 0.02 : 0.45];
    dim.autoresizingMask = UIViewAutoresizingNone;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(panelDimTapped:)];
    tap.delegate = (id<UIGestureRecognizerDelegate>)self;
    [dim addGestureRecognizer:tap];

    CGFloat cardW = hammerSheet ? bounds.size.width
        : (requestedWidth > 0
            ? MIN(bounds.size.width - 16, requestedWidth)
            : MIN(bounds.size.width - 32, 430));
    // 调用方按竖屏高传 cardHeight；横置观看时换算成同比例
    // 观看者高，免得卡片占满横屏高。OCR sheet 默认低档
    // （竖屏 50%、横屏保底 300pt，见 STOCRSheetLowHeight）。
    CGFloat heightFraction = _window.bounds.size.height > 0
        ? cardHeight / _window.bounds.size.height : 0.50;
    if (hammerSheet) {
        _ocrSheetFraction = STOCRSheetLowFraction(viewerSize);
        heightFraction = _ocrSheetFraction;
    }
    CGFloat cardH = hammerSheet ? bounds.size.height * heightFraction
        : MIN(bounds.size.height * heightFraction,
              bounds.size.height - 40);
    CGRect cardFrame = hammerSheet
        ? CGRectMake(0, bounds.size.height - cardH, cardW, cardH)
        : CGRectMake((bounds.size.width - cardW) / 2,
                     (bounds.size.height - cardH) / 2,
                     cardW, cardH);
    UIView *card = nil;
    if (hammerSheet) {
        card = [self stOCRMakeSheetCardWithFrame:cardFrame
                                      hostSheet:NO];
    } else {
        card = [[UIView alloc] initWithFrame:cardFrame];
        card.tag = 9001;
        card.backgroundColor = UIColor.systemBackgroundColor;
        card.clipsToBounds = YES;
        card.layer.cornerRadius = 22;
        card.layer.cornerCurve = kCACornerCurveContinuous;
    }
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleBottomMargin;
    [dim addSubview:card];

    UILabel *titleLabel = [[UILabel alloc]
        initWithFrame:CGRectMake(20, 14, cardW - 80, 26)];
    titleLabel.tag = 9003;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.labelColor;
    [card addSubview:titleLabel];

    if (!hammerSheet) {
        UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
        close.tag = 9005;
        close.frame = CGRectMake(cardW - 48, 10, 36, 36);
        [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
               forState:UIControlStateNormal];
        close.tintColor = UIColor.secondaryLabelColor;
        [close addTarget:self action:@selector(dismissPanel)
        forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:close];
    }

    _panelView = dim;
    _panelIsHammerSheet = hammerSheet;
    [[self rootView] addSubview:dim];
    if (hammerSheet) [self stOCRStartPanelOwnerTracking];
    [self refreshWindowVisibility];
    dim.alpha = 0;
    // OCR sheet 从底部滑出（照 HammerIt 系统 sheet 弹性：
    // 弹簧阻尼 0.80 略过冲再柔柔落位），历史卡片缩放淡入。
    card.transform = hammerSheet
        ? CGAffineTransformMakeTranslation(0, cardH)
        : CGAffineTransformMakeScale(0.96, 0.96);
    if (hammerSheet) {
        [UIView animateWithDuration:0.55
                              delay:0
             usingSpringWithDamping:0.80
              initialSpringVelocity:0.5
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            dim.alpha = 1;
            card.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.32
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            dim.alpha = 1;
            card.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    return card;
}

// 面板中途旋转重排：dim 按观看者尺寸转正，卡片居中
// （OCR 毛玻璃/历史实色），标题/关闭/OCR 工具栏/历史
// 网格/查看页随新宽高修正。内容与选中不动。
- (void)relayoutPanelForViewerRotation {
    if (!_panelView || !_window) return;
    // 保留当前卡片高度比例，旋转不重置。
    UIView *oldCard = [_panelView viewWithTag:9001];
    CGFloat oldFraction = (_panelView.bounds.size.height > 0 && oldCard)
        ? oldCard.bounds.size.height / _panelView.bounds.size.height
        : 0;
    CGSize viewer = [self viewerBoundsSize];
    _panelView.transform = CGAffineTransformIdentity;
    _panelView.bounds = CGRectMake(0, 0, viewer.width, viewer.height);
    _panelView.center = CGPointMake(_window.bounds.size.width / 2,
                                    _window.bounds.size.height / 2);
    _panelView.transform =
        CGAffineTransformMakeRotation(_viewerRotation);
    UIView *card = [_panelView viewWithTag:9001];
    if (card) {
        BOOL hammerSheet = [card viewWithTag:9002] != nil;
        // 旋转后低档比例随新方向变（竖 50%↔横保底约 70%），
        // 当前比例吸附到新方向最近档，免竖屏低档转横屏只剩
        // 50% 横屏高正文挤没、横屏低档转竖屏停在约 70%。
        CGFloat lowFraction = STOCRSheetLowFraction(viewer);
        CGFloat fraction;
        if (hammerSheet) {
            CGFloat cur = _ocrSheetFraction > 0.3
                ? _ocrSheetFraction : lowFraction;
            fraction = fabs(cur - 0.90) < fabs(cur - lowFraction)
                ? 0.90 : lowFraction;
            _ocrSheetFraction = fraction;
        } else {
            fraction = oldFraction > 0.3 ? oldFraction : 0.72;
        }
        CGFloat cardW = hammerSheet ? viewer.width
                                    : MIN(viewer.width - 32, 430);
        CGFloat cardH = hammerSheet ? viewer.height * fraction
            : MIN(viewer.height * fraction, viewer.height - 40);
        card.frame = hammerSheet
            ? CGRectMake(0, viewer.height - cardH, cardW, cardH)
            : CGRectMake((viewer.width - cardW) / 2,
                         (viewer.height - cardH) / 2, cardW, cardH);
        UIView *title = [card viewWithTag:9003];
        if (title) title.frame = CGRectMake(20, 14, cardW - 80, 26);
        // 历史卡片关闭键（OCR 卡片无关闭键，下拉关闭）。
        UIView *close = [card viewWithTag:9005];
        if (close) close.frame = CGRectMake(cardW - 48, 10, 36, 36);
        UIView *grabber = [card viewWithTag:9120];
        if (grabber)
            grabber.frame = CGRectMake((cardW - 36) / 2, 6, 36, 5);
        if ([card viewWithTag:9109])
            [self stOCRLayoutToolbarInCard:card];
        if ([card viewWithTag:9301])
            [self stAILayoutCard:card];
        if (_historyGrid) {
            UICollectionViewFlowLayout *layout =
                (UICollectionViewFlowLayout *)
                    _historyGrid.collectionViewLayout;
            CGFloat itemW = (cardW - 16 * 2 - 6 * 2) / 3.0;
            if ([layout isKindOfClass:
                    UICollectionViewFlowLayout.class] && itemW > 1) {
                layout.itemSize = CGSizeMake(itemW, itemW);
                [layout invalidateLayout];
            }
        }
    }
    if (_historyViewer) {
        _historyViewer.frame = _panelView.bounds;
        UIScrollView *scroll =
            (UIScrollView *)[_historyViewer viewWithTag:9201];
        UIImageView *iv =
            (UIImageView *)[_historyViewer viewWithTag:9202];
        if ([scroll isKindOfClass:[UIScrollView class]]) {
            scroll.frame = _panelView.bounds;
            scroll.contentSize = _panelView.bounds.size;
            if ([iv isKindOfClass:[UIImageView class]] &&
                scroll.zoomScale <= 1.01 && _viewerImage) {
                CGFloat scale = MIN(
                    viewer.width / MAX(_viewerImage.size.width, 1),
                    viewer.height / MAX(_viewerImage.size.height, 1));
                iv.frame = CGRectMake(0, 0,
                    _viewerImage.size.width * scale,
                    _viewerImage.size.height * scale);
                iv.center = CGPointMake(viewer.width / 2,
                                        viewer.height / 2);
            }
        }
        UIView *bar = [_historyViewer viewWithTag:9203];
        if (bar) {
            CGFloat barH = 76;
            bar.frame = CGRectMake(0, viewer.height - barH,
                                   viewer.width, barH);
            NSUInteger count = 0;
            for (UIView *v in bar.subviews)
                if ([v isKindOfClass:[UIButton class]]) count++;
            if (count) {
                CGFloat itemW = viewer.width / count;
                NSUInteger i = 0;
                for (UIView *v in bar.subviews) {
                    if (![v isKindOfClass:[UIButton class]]) continue;
                    v.frame = CGRectMake(itemW * i, 6,
                                         itemW, barH - 18);
                    for (UIView *sub in v.subviews) {
                        if ([sub isKindOfClass:[UIImageView class]])
                            sub.frame = CGRectMake((itemW - 28) / 2,
                                                   2, 28, 28);
                        else if ([sub isKindOfClass:[UILabel class]])
                            sub.frame = CGRectMake(0, 32, itemW, 18);
                    }
                    i++;
                }
            }
        }
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
       shouldReceiveTouch:(UITouch *)touch {
    // Sileo/Saily 长按翻译：不再先验取字决定收不收触摸——旧版
    // 取字只沿 hitTest 链向上找 UILabel，标签默认不可交互被
    // hitTest 跳过、且标签是命中视图的子/兄弟不是祖先，SwiftUI
    // Text 又根本没有 UILabel，先验永远取不到字、手势不收触摸，
    // 长按全程无震动无提示像功能没装。现在除开关关/总开关关/
    // 翻译中/已有卡片/控件外都收触摸，Began 立刻震动再取字，
    // 取不到 toast 明说；包列表短文本在 Began 静默拒绝并与
    // Sileo 自带长按 simultaneous 并行，菜单照常出、不被抢。
    if (g == _sileoLongPress) {
        if (_sileoTranslateInFlight || _ocrHostSheetVC) return NO;
        STSyncPreferences();
        if (!STMasterEnabled() || !STSileoSailyTranslateEnabled())
            return NO;
        UIWindow *window = touch.window ?: _sileoWindow;
        if (!window) return NO;
        // 控件（按钮/开关/输入框）不译也不震：沿 hitTest 链判，
        // 控件内标签不可交互、hitTest 落到控件本身，链上有即拒。
        CGPoint point = [touch locationInView:window];
        for (UIView *view = [window hitTest:point withEvent:nil];
             view && view != window; view = view.superview)
            if ([view isKindOfClass:UIControl.class]) return NO;
        return YES;
    }
    // OCR 逐行/逐词滑选 pan 挂在卡片上（照 HammerIt：
    // pan 挂容器、collectionView 在容器内原生滚动，两者
    // 靠系统手势仲裁分工）。卡片还装预览/标题行，只收
    // 文本区内的触摸，预览内滚、标题行拉卡不被抢；
    // 整段模式不收，长按选字/链接原样。
    if ([g.name isEqualToString:@"stOCRSelectPan"]) {
        UITextView *tv = (UITextView *)[g.view viewWithTag:9101];
        if (![tv isKindOfClass:[UITextView class]]) return NO;
        NSInteger mode = [objc_getAssociatedObject(tv,
            &STOCRSelectModeKey) integerValue];
        if (mode == 0 || !tv.text.length) return NO;
        CGPoint point = [touch locationInView:tv];
        return CGRectContainsPoint(tv.bounds, point);
    }
    // OCR sheet 上下滑收标题行整行（标题行已移到预览下方、
    // 模式分段上方，图标/字号滑杆区仍整行可上下拉）+
    // 顶部把手区；预览内滚、文本滚动与滑选不被抢。图标
    // 点按、滑杆横拖靠竖直占优判定放行
    // （gestureRecognizerShouldBegin）。
    if ([g.name isEqualToString:@"stOCRSheetPan"]) {
        UIView *sheetCard = [_panelView viewWithTag:9001];
        if (!sheetCard) return NO;
        CGPoint point = [touch locationInView:sheetCard];
        if (point.y < 16) return YES; // 把手区
        UIView *bar = [sheetCard viewWithTag:9109];
        if (!bar || bar.bounds.size.height < 1)
            return point.y < 62; // 未排版兜底
        CGFloat titleY = CGRectGetMaxY(bar.frame) + 8;
        return point.y >= titleY && point.y < titleY + 52;
    }
    // 全屏翻译手势（整屏 pan/长按/工具条拖动）整屏收触摸，
    // 不走下面面板卡片判定。底边上滑是系统手势、不经这里，
    // 放行回后台并由 fluid switcher 起手 hook 关掉译文。
    if ([g.name hasPrefix:@"stTranslate"]) return YES;
    // 点卡片外压暗区关闭，点卡片/历史查看页内不关闭
    if (_historyViewer && [touch.view isDescendantOfView:_historyViewer])
        return NO;
    UIView *card = [_panelView viewWithTag:9001];
    return ![touch.view isDescendantOfView:card];
}

// 全屏翻译手势彼此可同时判定：整屏 pan 与段长按
// 并行（长按滑选靠 Changed 采样），与段点按不并行。
// 其余手势维持默认互斥——OCR 滑选 pan 与文本区原生滚动
// pan 正是靠默认互斥+系统仲裁分工（照 HammerIt，它没有
// simultaneous delegate、没有方向/速度判定、从不关
// scrollEnabled），不要给它开同时识别。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)other {
    // Sileo 长按与网页/滚动自带长按、滚动 pan 并行：不抢
    // Sileo 包列表菜单与网页长按，咱们 Began 取字判定照常。
    if (g == _sileoLongPress)
        return [other isKindOfClass:UILongPressGestureRecognizer.class] ||
               [other isKindOfClass:UIPanGestureRecognizer.class];
    return [g.name hasPrefix:@"stTranslate"] &&
           [other.name hasPrefix:@"stTranslate"];
}

- (void)panelDimTapped:(UITapGestureRecognizer *)g {
    // 点卡片外关闭（OCR sheet 与宿主真 sheet 点外关闭同
    // 口径，下拉关闭为主路）；历史卡片照常。
    (void)g;
    [self dismissPanel];
}

- (void)dismissPanel {
    // AI 卡片关闭/被新面板顶替：取消流式请求、清会话，
    // 旧增量不再往已关卡片写（代次作废双保险）。
    _aiGeneration++;
    [_aiTask cancel];
    _aiTask = nil;
    _aiImage = nil;
    _aiMessages = nil;
    _aiLastAnswer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:UIKeyboardWillChangeFrameNotification object:nil];
    [self stOCRStopPanelOwnerTracking];
    // 关面板（或新面板顶替，presentPanel 先走这里）作废进行中的
    // OCR/翻译回调：旧结果不再重开面板、不再 toast。注意 OCR 结果
    // 呈现时 presentPanel 也会走到这里，调用方须先清 inFlight 再呈现。
    _ocrGeneration++;
    _ocrInFlight = NO;
    _translateInFlight = NO;
    [self hideScanLine];
    // 宿主真 sheet（下拉/复制/链接跳转）：dismiss 宿主 VC，
    // 系统 sheet 自己弹性滑下，宿主 App 内容随之恢复。
    if (_ocrHostSheetVC) {
        UIViewController *sheet = _ocrHostSheetVC;
        _ocrHostSheetVC = nil;
        [sheet dismissViewControllerAnimated:YES completion:nil];
        if (!_panelView) return;
    }
    if (!_panelView) return;
    UIView *panel = _panelView;
    BOOL hammerSheet = _panelIsHammerSheet;
    _panelView = nil;
    _historyGrid = nil;
    _historyShown = nil;
    _historyViewer = nil;
    _viewerEntry = nil;
    _viewerImage = nil;
    UIView *card = [panel viewWithTag:9001];
    if (hammerSheet && card) {
        // OCR 本地卡片弹性滑下结束（照 HammerIt 系统 sheet：
        // 下拉关闭时续上手指位移整卡滑出屏，阻尼 0.90
        // 柔收尾不回弹过头；复制/点外关闭同样滑下）。
        // 不叠 panel.alpha 淡出：panel 是卡片父层，整层淡出
        // 会把滑下动画一起淡没，看着像松手直接消失
        // （2026-12-31 真机录屏）；只滑卡片，滑出屏再移除。
        CGFloat exitY = card.bounds.size.height + 40;
        [UIView animateWithDuration:0.42
                              delay:0
             usingSpringWithDamping:0.90
              initialSpringVelocity:0.4
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            card.transform =
                CGAffineTransformMakeTranslation(0, exitY);
        } completion:^(BOOL finished) {
            [panel removeFromSuperview];
            if (!self->_panelView) self->_panelIsHammerSheet = NO;
            [self refreshWindowVisibility];
        }];
    } else {
        [UIView animateWithDuration:0.2 animations:^{
            panel.alpha = 0;
        } completion:^(BOOL finished) {
            [panel removeFromSuperview];
            // 淡完且无新面板顶替才清 sheet 标记，窗口层级随之恢复
            // 高层（淡出期间保持 sheet 层级不跳变）。
            if (!self->_panelView) self->_panelIsHammerSheet = NO;
            [self refreshWindowVisibility];
        }];
    }
    [self refreshWindowVisibility];
}

// 宿主真 sheet 尺寸变化（detents 拖动/旋转/分屏）时卡片
// 内部重排：工具栏/预览/文本区同一布局函数。
- (void)stOCRLayoutHostSheetCard:(UIView *)card {
    if (!card) return;
    if ([card viewWithTag:9109])
        [self stOCRLayoutToolbarInCard:card];
}

// 真 sheet 被下拉/点外关闭后清状态并作废进行中翻译回调。
- (void)stOCRHostSheetDidDismiss:(UIViewController *)sheet {
    if (_ocrHostSheetVC != sheet) return;
    _ocrHostSheetVC = nil;
    _ocrGeneration++;
    _translateInFlight = NO;
}

// 跳转外部 App 前先关面板+结束框选会话（贴图保留）：面板立即移除
// 不等淡出动画，免得跳转后窗口还盖在目标 App 上。
- (void)closePanelAndCropForExternalJump {
    UIView *panel = _panelView;
    [self dismissPanel];
    [panel removeFromSuperview];
    if (_cropView) [self cancelCropNotifying:YES];
    [self refreshWindowVisibility];
}

- (void)showHistory {
    if (![self ensureWindow]) return;
    if (_cropView) [self exitCropAnimated:NO];
    dispatch_sync(_historyQueue, ^{}); // 排空异步写入，刚贴/复制/保存的立刻可见
    NSArray<NSDictionary *> *entries = [self loadHistoryEntries];
    UIView *card = [self presentPanelWithTitle:@"历史记录"
                                    cardHeight:_window.bounds.size.height * 0.72];
    if (!card) return;
    _historyShown = [[entries reverseObjectEnumerator] allObjects]; // 最新在前
    CGRect cardBounds = card.bounds;
    if (_historyShown.count == 0) {
        UILabel *empty = [[UILabel alloc]
            initWithFrame:CGRectMake(20, 60, cardBounds.size.width - 40, 40)];
        empty.text = @"暂无历史记录";
        empty.numberOfLines = 0;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.font = [UIFont systemFontOfSize:15];
        empty.textColor = UIColor.secondaryLabelColor;
        empty.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:empty];
        return;
    }
    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    CGFloat itemW = (cardBounds.size.width - 16 * 2 - 6 * 2) / 3.0;
    // 缩略图已落盘+预热进内存（固定尺寸），打开直接上图。
    layout.itemSize = CGSizeMake(itemW, itemW); // 干净方形网格（系统相册感），点图查看
    layout.minimumInteritemSpacing = 6;
    layout.minimumLineSpacing = 6;
    layout.sectionInset = UIEdgeInsetsMake(6, 16, 16, 16);
    UICollectionView *grid = [[UICollectionView alloc]
        initWithFrame:CGRectMake(0, 52, cardBounds.size.width,
                                 cardBounds.size.height - 52)
        collectionViewLayout:layout];
    grid.backgroundColor = UIColor.clearColor;
    grid.dataSource = self;
    grid.delegate = self;
    grid.prefetchDataSource = self; // 滚动前预取缩略图进缓存
    grid.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [grid registerClass:UICollectionViewCell.class
        forCellWithReuseIdentifier:@"snap"];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(historyLongPress:)];
    [grid addGestureRecognizer:lp];
    [card addSubview:grid];
    _historyGrid = grid;
}

- (NSInteger)collectionView:(UICollectionView *)cv
     numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_historyShown.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell =
        [cv dequeueReusableCellWithReuseIdentifier:@"snap" forIndexPath:indexPath];
    UIImageView *iv = [cell.contentView viewWithTag:1];
    if (!iv) {
        // 系统相册式卡片：连续圆角 + 发丝描边 + 占位底色。
        iv = [[UIImageView alloc] initWithFrame:cell.contentView.bounds];
        iv.tag = 1;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.layer.cornerRadius = 10;
        iv.layer.cornerCurve = kCACornerCurveContinuous;
        iv.layer.borderWidth = 0.5;
        iv.layer.borderColor = UIColor.separatorColor.CGColor;
        iv.backgroundColor = UIColor.secondarySystemBackgroundColor;
        iv.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView addSubview:iv];
    }
    iv.frame = cell.contentView.bounds;
    iv.image = nil;
    if (indexPath.item < 0 || (NSUInteger)indexPath.item >= _historyShown.count) {
        objc_setAssociatedObject(iv, &STHistoryThumbTokenKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return cell;
    }
    // 只显示图，不显示贴图/复制/保存来源标签。
    NSDictionary *entry = _historyShown[(NSUInteger)indexPath.item];
    cell.accessibilityLabel = @"历史图片";
    // 缓存命中直接上图；未命中异步降采样，token 防 cell 复用错位。
    NSString *token = entry[@"file"];
    objc_setAssociatedObject(iv, &STHistoryThumbTokenKey, token,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIImage *cached = [self cachedHistoryThumbnailForEntry:entry];
    if (cached) {
        iv.image = cached;
    } else {
        __weak UIImageView *weakIV = iv;
        [self loadHistoryThumbnailForEntry:entry
                                completion:^(UIImage *thumb) {
            UIImageView *strongIV = weakIV;
            if (!thumb || !strongIV) return;
            NSString *current = objc_getAssociatedObject(
                strongIV, &STHistoryThumbTokenKey);
            if ([current isEqualToString:token])
                strongIV.image = thumb;
        }];
    }
    return cell;
}

// 预取：cell 露出前先把缩略图降采样进缓存，滚动时只剩上图。
- (void)collectionView:(UICollectionView *)cv
    prefetchItemsAtIndexPaths:(NSArray<NSIndexPath *> *)indexPaths {
    for (NSIndexPath *path in indexPaths) {
        if (path.item < 0 || (NSUInteger)path.item >= _historyShown.count)
            continue;
        [self loadHistoryThumbnailForEntry:_historyShown[(NSUInteger)path.item]
                                completion:nil];
    }
}
- (void)collectionView:(UICollectionView *)cv
    cancelPrefetchingForItemsAtIndexPaths:(NSArray<NSIndexPath *> *)indexPaths {
    // 降采样便宜且结果进缓存可复用，不取消。
}

// 历史查看页：点图查看（系统相册感）——深色底、图片居中可缩放、
// 顶部关闭、底部系统样式按键（复制/保存/贴图/删除）。不再点图即贴。
- (void)showHistoryViewerForEntry:(NSDictionary *)entry image:(UIImage *)image {
    if (!_panelView || !image) return;
    [_historyViewer removeFromSuperview];
    _viewerEntry = entry;
    _viewerImage = image;
    CGRect bounds = _panelView.bounds;
    UIView *viewer = [[UIView alloc] initWithFrame:bounds];
    viewer.backgroundColor = UIColor.blackColor;
    viewer.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:bounds];
    scroll.minimumZoomScale = 1.0;
    scroll.maximumZoomScale = 4.0;
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.showsVerticalScrollIndicator = NO;
    scroll.delegate = (id<UIScrollViewDelegate>)self;
    scroll.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.tag = 9201;
    UIImageView *iv = [[UIImageView alloc] initWithImage:image];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.tag = 9202;
    // 系统相册式适配：按宽高比贴合屏幕（缩略图先行、原图后换时
    // 尺寸一致不跳动）；双击/捏合缩放照常。
    CGFloat scale = MIN(bounds.size.width / MAX(image.size.width, 1),
                        bounds.size.height / MAX(image.size.height, 1));
    iv.frame = CGRectMake(0, 0, image.size.width * scale,
                          image.size.height * scale);
    iv.center = CGPointMake(bounds.size.width / 2, bounds.size.height / 2);
    [scroll addSubview:iv];
    scroll.contentSize = bounds.size;
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(historyViewerDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [scroll addGestureRecognizer:doubleTap];
    [viewer addSubview:scroll];

    // 顶部：关闭（回历史网格）
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(16, 54, 36, 36);
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1 alpha:0.85];
    close.accessibilityLabel = @"关闭";
    [close addTarget:self action:@selector(historyViewerClose)
        forControlEvents:UIControlEventTouchUpInside];
    [viewer addSubview:close];

    // 底部四键：纯色工具条（无毛玻璃模糊，省 GPU）+ 顶部发丝线，
    // 复制/保存/贴图/删除。查看页恒黑底，工具条恒深色。
    CGFloat barH = 76;
    UIView *bar = [[UIView alloc] initWithFrame:CGRectZero];
    bar.tag = 9203;
    bar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1];
    bar.frame = CGRectMake(0, bounds.size.height - barH,
                           bounds.size.width, barH);
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleTopMargin;
    [viewer addSubview:bar];
    UIView *hairline = [[UIView alloc]
        initWithFrame:CGRectMake(0, 0, bounds.size.width, 0.5)];
    hairline.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
    hairline.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [bar addSubview:hairline];
    // 带底砖双调彩色图标（不要纯 logo），与设置行同风格。
    NSArray<NSArray<NSString *> *> *items = @[
        @[@"copy", @"复制"],
        @[@"save", @"保存"],
        @[@"pin", @"贴图"],
        @[@"danger", @"删除"],
    ];
    NSArray<UIColor *> *iconColors = @[
        UIColor.systemBlueColor, UIColor.systemGreenColor,
        UIColor.systemOrangeColor, UIColor.systemRedColor,
    ];
    CGFloat itemW = bounds.size.width / items.count;
    for (NSUInteger i = 0; i < items.count; i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(itemW * i, 6, itemW, barH - 18);
        btn.tag = (NSInteger)i;
        BOOL destructive = i == items.count - 1;
        btn.tintColor = destructive ? UIColor.systemRedColor
                                    : UIColor.whiteColor;
        UIImageView *icon = [[UIImageView alloc] initWithImage:
            STSettingIconNamedTinted(items[i][0], 28.0, iconColors[i])];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.frame = CGRectMake((itemW - 28) / 2, 2, 28, 28);
        icon.userInteractionEnabled = NO;
        [btn addSubview:icon];
        UILabel *label = [[UILabel alloc]
            initWithFrame:CGRectMake(0, 32, itemW, 18)];
        label.text = items[i][1];
        label.font = [UIFont systemFontOfSize:12];
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = btn.tintColor;
        label.userInteractionEnabled = NO;
        [btn addSubview:label];
        btn.accessibilityLabel = items[i][1];
        [btn addTarget:self action:@selector(historyViewerAction:)
            forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:btn];
    }
    _historyViewer = viewer;
    [_panelView addSubview:viewer];
    viewer.alpha = 0;
    [UIView animateWithDuration:0.2 animations:^{ viewer.alpha = 1; }];
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return [scrollView viewWithTag:9202];
}
- (void)historyViewerDoubleTap:(UITapGestureRecognizer *)g {
    UIScrollView *scroll = (UIScrollView *)g.view;
    if (![scroll isKindOfClass:UIScrollView.class]) return;
    [scroll setZoomScale:scroll.zoomScale > 1.01 ? 1.0 : 2.5 animated:YES];
}
- (void)historyViewerClose {
    UIView *viewer = _historyViewer;
    _historyViewer = nil;
    _viewerEntry = nil;
    _viewerImage = nil;
    [UIView animateWithDuration:0.2 animations:^{ viewer.alpha = 0; }
        completion:^(BOOL finished) { [viewer removeFromSuperview]; }];
}
- (void)historyViewerAction:(UIButton *)sender {
    UIImage *image = _viewerImage;
    NSDictionary *entry = _viewerEntry;
    if (!image) { [self showToast:@"图片已不存在"]; return; }
    switch (sender.tag) {
        case 0:
            UIPasteboard.generalPasteboard.image = image;
            [self showSuccessToast:@"已复制"];
            break;
        case 1:
            [self saveImage:image];
            break;
        case 2: {
            CGRect rect = [self historyRectForEntry:entry image:image];
            [self dismissPanel];
            [self addPinImage:image frame:rect animated:YES];
            break;
        }
        case 3: {
            STSessionAlertController *sheet = [STSessionAlertController
                alertControllerWithTitle:nil message:nil
                preferredStyle:UIAlertControllerStyleActionSheet];
            __weak typeof(self) weakSelf = self;
            [sheet addAction:[UIAlertAction actionWithTitle:@"删除"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *a) {
                    STSnapManager *strong = weakSelf;
                    if (!strong) return;
                    [strong deleteHistoryEntry:entry];
                    NSMutableArray *shown =
                        [strong->_historyShown mutableCopy];
                    [shown removeObject:entry];
                    strong->_historyShown = shown;
                    [strong historyViewerClose];
                    [strong->_historyGrid reloadData];
                    [strong showSuccessToast:@"已删除"];
                    if (strong->_historyShown.count == 0)
                        [strong showHistory];
                }]];
            [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            if (sheet.popoverPresentationController) {
                sheet.popoverPresentationController.sourceView = sender;
                sheet.popoverPresentationController.sourceRect = sender.bounds;
            }
            if (![self presentViewController:sheet])
                [self showToast:@"无法打开菜单"];
            break;
        }
        default: break;
    }
}

- (void)collectionView:(UICollectionView *)cv
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item < 0 || (NSUInteger)indexPath.item >= _historyShown.count) return;
    NSDictionary *entry = _historyShown[(NSUInteger)indexPath.item];
    UIImage *thumb = [self cachedHistoryThumbnailForEntry:entry];
    if (!thumb) {
        // 无缓存缩略图时同步读原图（少见），行为与旧版一致。
        UIImage *image = [self historyImageForEntry:entry];
        if (!image) {
            [self showToast:@"图片已不存在"];
            return;
        }
        [self showHistoryViewerForEntry:entry image:image];
        return;
    }
    // 缩略图先行打开查看页（点按即响应），原图后台解码后无缝替换；
    // 复制/保存/贴图在替换前用缩略图、替换后用原图。
    [self showHistoryViewerForEntry:entry image:thumb];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *full = [weakSelf historyImageForEntry:entry];
        if (full && [full respondsToSelector:@selector(prepareForDisplay)]) full = [full performSelector:@selector(prepareForDisplay)] ?: full;
        dispatch_async(dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong || !full) return;
            if (![strong->_viewerEntry isEqual:entry] ||
                !strong->_historyViewer) return;
            strong->_viewerImage = full;
            UIImageView *iv = [strong->_historyViewer viewWithTag:9202];
            if ([iv isKindOfClass:UIImageView.class]) iv.image = full;
        });
    });
}

- (void)historyLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || !_historyGrid) return;
    NSIndexPath *path = [_historyGrid indexPathForItemAtPoint:
        [g locationInView:_historyGrid]];
    if (!path || path.item < 0 ||
        (NSUInteger)path.item >= _historyShown.count) return;
    NSDictionary *entry = _historyShown[(NSUInteger)path.item];
    // 长按只删除，不解码原图（点图查看，复制/保存/贴图在查看页底部）。
    STSessionAlertController *sheet = [STSessionAlertController
        alertControllerWithTitle:nil message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            [strong deleteHistoryEntry:entry];
            NSMutableArray *shown = [strong->_historyShown mutableCopy];
            NSUInteger idx = [shown indexOfObject:entry];
            if (idx != NSNotFound) {
                [shown removeObjectAtIndex:idx];
                strong->_historyShown = shown;
                [strong->_historyGrid deleteItemsAtIndexPaths:
                    @[[NSIndexPath indexPathForItem:(NSInteger)idx inSection:0]]];
            }
            [strong showSuccessToast:@"已删除"];
            if (strong->_historyShown.count == 0) [strong showHistory];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        UICollectionViewCell *cell = [_historyGrid cellForItemAtIndexPath:path];
        sheet.popoverPresentationController.sourceView = cell ?: _historyGrid;
        sheet.popoverPresentationController.sourceRect =
            cell ? cell.bounds : CGRectMake(0, 0, 1, 1);
    }
    if (![self presentViewController:sheet]) [self showToast:@"无法打开菜单"];
}

// ---------- 红色扫描线（OCR/翻译/扫码进行中） ----------
// 选区内上下往返；全屏（底部键）走中央区域；贴图按原位置。
// 纯 transform 动画（GPU 合成，不重绘），不挡触摸、不抢 key window。
- (void)showScanLineInRect:(CGRect)rect {
    [self hideScanLine];
    if (![self ensureWindow]) return;
    // 全屏 OCR/扫码/翻译（底部键）不显示扫描线；只有选区/贴图原位才扫。
    if (CGRectIsNull(rect)) return;
    CGRect bounds = _window.bounds;
    CGRect area = CGRectIntersection(rect, bounds);
    BOOL full = CGRectIsEmpty(area) ||
        (area.size.width >= bounds.size.width * 0.9 &&
         area.size.height >= bounds.size.height * 0.9);
    if (full) return;
    area = CGRectInset(area, 4, 4);
    if (area.size.width < 40 || area.size.height < 30) return;
    UIView *box = [[UIView alloc] initWithFrame:area];
    box.userInteractionEnabled = NO;
    box.clipsToBounds = YES;
    box.backgroundColor = UIColor.clearColor;
    // 光晕层：竖向渐变透明→淡红→透明，随线一起移动。
    UIView *line = [[UIView alloc]
        initWithFrame:CGRectMake(0, -9, area.size.width, 18)];
    line.userInteractionEnabled = NO;
    CAGradientLayer *glow = [CAGradientLayer layer];
    glow.frame = line.bounds;
    glow.colors = @[(id)[UIColor colorWithRed:1 green:0.15 blue:0.15 alpha:0].CGColor,
                    (id)[UIColor colorWithRed:1 green:0.15 blue:0.15 alpha:0.28].CGColor,
                    (id)[UIColor colorWithRed:1 green:0.15 blue:0.15 alpha:0].CGColor];
    glow.locations = @[@0, @0.5, @1];
    [line.layer addSublayer:glow];
    // 核心细线 2pt 实红，居光晕中央。
    UIView *core = [[UIView alloc]
        initWithFrame:CGRectMake(0, 8, area.size.width, 2)];
    core.backgroundColor = [UIColor colorWithRed:1 green:0.12 blue:0.12 alpha:0.95];
    core.userInteractionEnabled = NO;
    [line addSubview:core];
    [box addSubview:line];
    _scanLineView = box;
    [[self rootView] addSubview:box];
    [self refreshWindowVisibility];
    CABasicAnimation *move =
        [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
    move.fromValue = @0;
    move.toValue = @(area.size.height);
    move.duration = MAX(0.7, MIN(1.6, area.size.height / 420.0));
    move.autoreverses = YES;
    move.repeatCount = HUGE_VALF;
    move.timingFunction =
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [line.layer addAnimation:move forKey:@"stScanLine"];
}

- (void)hideScanLine {
    if (!_scanLineView) return;
    [_scanLineView removeFromSuperview];
    _scanLineView = nil;
    [self refreshWindowVisibility];
}

// ---------- AI服务（中转站）：选区图 + 输入框/预设，流式回卡片 ----------
// 卡片走本地面板（不派发宿主）：流式增量与键盘输入都在
// SpringBoard 全局窗内更新，关卡片即取消请求（dismissPanel）。
// 多轮追问保留消息历史，图片只首轮带（省流量/首字快）。

- (void)stAILayoutCard:(UIView *)card {
    CGFloat w = card.bounds.size.width;
    CGFloat h = card.bounds.size.height;
    if (w < 1 || h < 1) return;
    [[card viewWithTag:9305] setFrame:CGRectMake(16, 52, 64, 64)];
    [[card viewWithTag:9306] setFrame:CGRectMake(90, 52, w - 106, 64)];
    CGFloat presetW = (w - 32 - 24) / 4.0;
    for (NSInteger i = 0; i < 4; i++)
        [[card viewWithTag:9310 + i] setFrame:
            CGRectMake(16 + i * (presetW + 8), 126, presetW, 34)];
    [[card viewWithTag:9301] setFrame:
        CGRectMake(16, 170, w - 32, MAX(60, h - 170 - 64))];
    [[card viewWithTag:9302] setFrame:
        CGRectMake(16, h - 52, w - 32 - 76, 40)];
    [[card viewWithTag:9303] setFrame:
        CGRectMake(w - 16 - 68, h - 52, 68, 40)];
    [[card viewWithTag:9304] setFrame:
        CGRectMake(w - 116, 10, 56, 36)];
}

- (void)runAI:(UIImage *)image {
    if (!image.CGImage) { [self showToast:@"图片无效，无法 AI"]; return; }
    STDiagLog(@"runAI tap");
    CGFloat cardHeight = _window.bounds.size.height * 0.72;
    UIView *card = [self presentPanelWithTitle:@"AI"
                                    cardHeight:cardHeight];
    if (!card) return;
    // presentPanel 先 dismissPanel 清了 AI 状态，之后再装新会话。
    _aiImage = image;
    _aiMessages = [NSMutableArray array];
    _aiLastAnswer = [NSMutableString string];
    NSUInteger generation = ++_aiGeneration;

    UIImageView *thumb = [[UIImageView alloc] initWithImage:image];
    thumb.tag = 9305;
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.clipsToBounds = YES;
    thumb.layer.cornerRadius = 10;
    thumb.layer.cornerCurve = kCACornerCurveContinuous;
    [card addSubview:thumb];

    UILabel *modelLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    modelLabel.tag = 9306;
    modelLabel.numberOfLines = 0;
    modelLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    modelLabel.textColor = UIColor.secondaryLabelColor;
    modelLabel.text = [NSString stringWithFormat:@"模型：%@\n点预设或输入问题发送，回答流式显示。",
                       STAIModel()];
    [card addSubview:modelLabel];

    UIButton *copy = [UIButton buttonWithType:UIButtonTypeSystem];
    copy.tag = 9304;
    [copy setTitle:@"复制" forState:UIControlStateNormal];
    copy.titleLabel.font = [UIFont systemFontOfSize:15
                                             weight:UIFontWeightSemibold];
    [copy addTarget:self action:@selector(aiCopyTapped:)
        forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:copy];

    NSArray<NSString *> *presets = @[@"翻译", @"总结", @"答题", @"取字"];
    for (NSInteger i = 0; i < (NSInteger)presets.count; i++) {
        UIButton *preset = [UIButton buttonWithType:UIButtonTypeSystem];
        preset.tag = 9310 + i;
        [preset setTitle:presets[(NSUInteger)i]
                forState:UIControlStateNormal];
        preset.titleLabel.font = [UIFont systemFontOfSize:15
                                                   weight:UIFontWeightMedium];
        preset.backgroundColor = UIColor.secondarySystemFillColor;
        preset.layer.cornerRadius = 17;
        preset.layer.cornerCurve = kCACornerCurveContinuous;
        [preset addTarget:self action:@selector(aiPresetTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:preset];
    }

    UITextView *answer = [[UITextView alloc] initWithFrame:CGRectZero];
    answer.tag = 9301;
    answer.editable = NO;
    answer.selectable = YES;
    answer.font = [UIFont systemFontOfSize:16];
    answer.textColor = UIColor.labelColor;
    answer.backgroundColor = UIColor.secondarySystemFillColor;
    answer.layer.cornerRadius = 12;
    answer.layer.cornerCurve = kCACornerCurveContinuous;
    answer.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    answer.text = @"点预设或输入问题发送。";
    [card addSubview:answer];

    UITextField *input = [[UITextField alloc] initWithFrame:CGRectZero];
    input.tag = 9302;
    input.placeholder = @"输入问题…";
    input.font = [UIFont systemFontOfSize:16];
    input.textColor = UIColor.labelColor;
    input.backgroundColor = UIColor.secondarySystemFillColor;
    input.layer.cornerRadius = 12;
    input.layer.cornerCurve = kCACornerCurveContinuous;
    input.returnKeyType = UIReturnKeySend;
    input.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
    input.leftViewMode = UITextFieldViewModeAlways;
    [input addTarget:self action:@selector(aiSendTapped:)
        forControlEvents:UIControlEventEditingDidEndOnExit];
    [card addSubview:input];

    UIButton *send = [UIButton buttonWithType:UIButtonTypeSystem];
    send.tag = 9303;
    [send setTitle:@"发送" forState:UIControlStateNormal];
    [send setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    send.titleLabel.font = [UIFont systemFontOfSize:16
                                             weight:UIFontWeightSemibold];
    send.backgroundColor = UIColor.systemBlueColor;
    send.layer.cornerRadius = 12;
    send.layer.cornerCurve = kCACornerCurveContinuous;
    [send addTarget:self action:@selector(aiSendTapped:)
        forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:send];

    [self stAILayoutCard:card];
    // 键盘升起把卡片上移避让，收起恢复居中（竖屏口径；
    // 横屏观看旋转时按窗口坐标近似，不精确也不挡输入框）。
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(aiKeyboardFrameChanged:)
            name:UIKeyboardWillChangeFrameNotification object:nil];
    (void)generation;
}

- (void)aiKeyboardFrameChanged:(NSNotification *)note {
    UIView *card = [_panelView viewWithTag:9001];
    if (!card || ![card viewWithTag:9301]) return;
    CGRect keyboard = [note.userInfo[UIKeyboardFrameEndUserInfoKey]
        CGRectValue];
    CGFloat overlap = MAX(0, CGRectGetMaxY(_window.bounds) -
                             keyboard.origin.y);
    if (keyboard.origin.y >= CGRectGetMaxY(_window.bounds)) overlap = 0;
    NSTimeInterval duration =
        [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    CGFloat dimH = _panelView.bounds.size.height;
    CGFloat targetY = (dimH - card.bounds.size.height) / 2 - overlap / 2;
    targetY = MAX(8, targetY);
    [UIView animateWithDuration:duration > 0 ? duration : 0.25
                     animations:^{
        CGRect frame = card.frame;
        frame.origin.y = targetY;
        card.frame = frame;
    }];
}

- (UITextView *)aiAnswerView {
    UIView *card = [_panelView viewWithTag:9001];
    UITextView *answer = (UITextView *)[card viewWithTag:9301];
    return [answer isKindOfClass:UITextView.class] ? answer : nil;
}

- (void)aiAppendTranscript:(NSString *)text {
    UITextView *answer = [self aiAnswerView];
    if (!answer || !text.length) return;
    answer.text = [answer.text stringByAppendingString:text];
    NSRange bottom = NSMakeRange(answer.text.length, 0);
    [answer scrollRangeToVisible:bottom];
}

- (void)aiPresetTapped:(UIButton *)sender {
    NSArray<NSString *> *prompts = @[
        @"提取图片中的文字并翻译：中文译成英文，其余译成简体中文。只输出译文。",
        @"总结图片内容，列出要点。",
        @"解答图片中的题目，给出答案和简要过程。",
        @"提取图片中的文字，保留段落，只输出文字。",
    ];
    NSInteger index = sender.tag - 9310;
    if (index < 0 || index >= (NSInteger)prompts.count) return;
    [self stAISendPrompt:prompts[(NSUInteger)index]];
}

- (void)aiSendTapped:(id)sender {
    UIView *card = [_panelView viewWithTag:9001];
    UITextField *input = (UITextField *)[card viewWithTag:9302];
    NSString *prompt = [input.text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    input.text = nil;
    [input resignFirstResponder];
    [self stAISendPrompt:prompt.length ? prompt : @"描述这张图片。"];
}

- (void)aiCopyTapped:(UIButton *)sender {
    if (!_aiLastAnswer.length) {
        [self showToast:@"暂无回答可复制"];
        return;
    }
    UIPasteboard.generalPasteboard.string = _aiLastAnswer;
    [self showSuccessToast:@"已复制"];
}

- (void)stAISendPrompt:(NSString *)prompt {
    if (_aiTask) return; // 回答中不叠新请求
    UITextView *answer = [self aiAnswerView];
    if (!answer || !_aiMessages) return;
    BOOL firstTurn = _aiMessages.count == 0;
    [_aiMessages addObject:STAIUserMessage(prompt,
                                           firstTurn ? _aiImage : nil)];
    [_aiLastAnswer setString:@""];
    if (firstTurn) answer.text = @"";
    [self aiAppendTranscript:
        [NSString stringWithFormat:@"%@问：%@\n\n",
            firstTurn ? @"" : @"\n\n", prompt]];
    UIView *card = [_panelView viewWithTag:9001];
    UIButton *send = (UIButton *)[card viewWithTag:9303];
    send.enabled = NO;
    [send setTitle:@"回答中…" forState:UIControlStateNormal];
    NSUInteger generation = _aiGeneration;
    __weak typeof(self) weakSelf = self;
    _aiTask = STAIChatStream([_aiMessages copy],
        ^(NSString *delta) {
            STSnapManager *strong = weakSelf;
            if (!strong || generation != strong->_aiGeneration) return;
            [strong->_aiLastAnswer appendString:delta];
            [strong aiAppendTranscript:delta];
        },
        ^(NSString *errorMessage) {
            STSnapManager *strong = weakSelf;
            if (!strong || generation != strong->_aiGeneration) return;
            strong->_aiTask = nil;
            UIView *doneCard = [strong->_panelView viewWithTag:9001];
            UIButton *doneSend = (UIButton *)[doneCard viewWithTag:9303];
            doneSend.enabled = YES;
            [doneSend setTitle:@"发送" forState:UIControlStateNormal];
            if (strong->_aiLastAnswer.length)
                [strong->_aiMessages addObject:@{
                    @"role": @"assistant",
                    @"content": [strong->_aiLastAnswer copy]}];
            if (errorMessage.length)
                [strong aiAppendTranscript:
                    [NSString stringWithFormat:@"\n\n⚠ %@", errorMessage]];
            else if (!strong->_aiLastAnswer.length)
                [strong aiAppendTranscript:@"\n\n⚠ AI 未返回回答"];
        });
    if (!_aiTask) { // 配置缺失同步报错已走 onDone，按钮状态已恢复
        send.enabled = YES;
        [send setTitle:@"发送" forState:UIControlStateNormal];
    }
}

// ---------- OCR（服务见设置「OCR服务」）/ 扫码（stocrtool 守护进程） ----------

- (void)runOCR:(UIImage *)image inRect:(CGRect)rect {
    if (!image.CGImage) { [self showToast:@"图片无效，无法 OCR"]; return; }
    if (_ocrInFlight) return; // 连点守卫：识别中不叠新请求
    STDiagLog(@"runOCR tap");
    _ocrInFlight = YES;
    NSUInteger generation = ++_ocrGeneration; // 新请求作废旧回调
    [self showScanLineInRect:rect];
    [self showToast:@"识别中…"];
    __weak typeof(self) weakSelf = self;
    STOCRRecognize(image, ^(NSString *text, NSString *message) {
        STSnapManager *strong = weakSelf;
        if (!strong || generation != strong->_ocrGeneration) return;
        [strong hideScanLine];
        strong->_ocrInFlight = NO; // 先清再呈现（呈现会作废代次）
        if (text.length && STOCRAutoCopyEnabled()) {
            // 识别自动复制（夕熙定）：直接复制不弹卡片。
            // 只在 OCR 入口生效，翻译入口 runTranslate 不走
            // 这里、照常弹卡片。回退说明（百度/腾讯没密钥或
            // 失败回退系统 Vision）不许吞：先出「已复制」
            // 胶囊，说明随后接上（各自受复制/回退提示开关管）。
            UIPasteboard.generalPasteboard.string = text;
            [strong showSuccessToast:@"已复制"];
            if (message.length) {
                NSString *notice = message;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(1.8 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    [weakSelf showProgressToast:notice];
                });
            }
        } else if (text.length)
            [strong showOCRResult:text translated:nil notice:message];
        else if (message.length) [strong showToast:message];
    });
}

// 动作条翻译键（选区，非全屏）：选区 OCR 后直接翻译。系统翻译
// 直接弹系统弹窗、不弹卡片；其它服务展示原文/译文卡片；翻译
// 服务关闭时 toast 提示开启并仍展示 OCR 原文卡片。
- (void)runTranslate:(UIImage *)image inRect:(CGRect)rect {
    if (!image.CGImage) { [self showToast:@"图片无效，无法翻译"]; return; }
    if (_ocrInFlight) return; // 连点守卫（与 OCR 共用进行中标记）
    STDiagLog(@"runTranslate tap");
    _ocrInFlight = YES;
    NSUInteger generation = ++_ocrGeneration; // 新请求作废旧回调
    [self showScanLineInRect:rect];
    [self showToast:@"识别中…"];
    __weak typeof(self) weakSelf = self;
    STOCRRecognize(image, ^(NSString *text, NSString *message) {
        STSnapManager *strong = weakSelf;
        if (!strong || generation != strong->_ocrGeneration) return;
        if (!text.length) {
            [strong hideScanLine];
            strong->_ocrInFlight = NO;
            if (message.length) [strong showToast:message];
            return;
        }
        // OCR 回退说明（百度/腾讯没密钥或失败回退系统
        // Vision）不许在翻译路上被吞：各分支提示都带上它
        // （夕熙定回退要给说明，测试/实际识别一致）。
        NSString *ocrNotice = message.length ? message : nil;
        if (STTranslateServiceValue() == STTranslateServiceOff) {
            [strong hideScanLine];
            strong->_ocrInFlight = NO;
            [strong showOCRResult:text translated:nil
                           notice:ocrNotice
                ? [NSString stringWithFormat:
                    @"%@；翻译服务未开启，请在设置→翻译服务开启",
                    ocrNotice]
                : @"翻译服务未开启，请在设置→翻译服务开启"];
            return;
        }
        if (STTranslateServiceValue() == STTranslateServiceSystem) {
            // 选区翻译选系统翻译：直接弹系统翻译弹窗，不再
            // 垫 OCR 卡片（夕熙定；全屏翻译不走这里、不受
            // 影响）。弹窗不回传译文，关掉回原 App；弹窗
            // 没打开只 toast 明说，不回退其它服务掩盖，也
            // 不改弹卡片兜底。
            [strong hideScanLine];
            strong->_ocrInFlight = NO;
            // 弹窗在此界面打不开（宿主未注入/root 运行/桌面）：
            // 明说并改用原生翻译译文卡（原生失败进兜底链、
            // 原因随卡片提示），任何界面都有译文，不只报
            // 一句「打开失败」把原文丢了。
            void (^popupFail)(void) = ^{
                STSnapManager *mgr = weakSelf;
                if (!mgr) return;
                [mgr showToast:@"Apple Translate（弹窗）在此界面打不开，已改用原生翻译"];
                STTranslateTextInPlace(text,
                    ^(NSString *result, NSString *error) {
                    STSnapManager *mgr2 = weakSelf;
                    if (!mgr2) return;
                    NSString *notice = ocrNotice;
                    NSString *extra = result.length
                        ? @"弹窗在此界面打不开，已用原生/兜底翻译"
                        : (error.length ? error : @"翻译失败");
                    notice = notice.length
                        ? [NSString stringWithFormat:@"%@；%@", notice, extra]
                        : extra;
                    [mgr2 showOCRResult:text
                             translated:result.length ? result : nil
                                 notice:notice];
                });
            };
            BOOL popupOK = [strong stPresentSystemTranslationPopup:text
                                                        sourceView:[strong rootView]
                                                            onFail:popupFail];
            if (popupOK) {
                // 清「识别中…」胶囊，免它压在系统弹窗上残留。
                [strong->_toastLabel removeFromSuperview];
                strong->_toastLabel = nil;
                ++strong->_toastToken;
                // OCR 回退说明照常给：胶囊提示不抢系统弹窗
                // 呈现（弹窗在上、胶囊在下短暂露出）。
                if (ocrNotice) [strong showProgressToast:ocrNotice];
            } else {
                [strong showToast:ocrNotice
                    ? [NSString stringWithFormat:
                        @"%@；系统翻译弹窗打开失败", ocrNotice]
                    : @"Apple Translate（弹窗）打开失败"];
            }
            return;
        }
        [strong showToast:@"翻译中…"];
        STTranslateText(text, ^(NSString *result, NSString *errorMessage) {
            STSnapManager *strong2 = weakSelf;
            if (!strong2 || generation != strong2->_ocrGeneration) return;
            [strong2 hideScanLine];
            strong2->_ocrInFlight = NO; // 先清再呈现
            // 译文随结果一起进 sheet：默认显示译文，标题行看
            // 原文键亮起，翻译按钮切为复制译文；失败原因随
            // sheet 提示，不在 SpringBoard 另弹盖住宿主 sheet。
            // OCR 回退说明与翻译提示合并，不互相吞。
            NSString *notice = errorMessage.length ? errorMessage
                : (result.length ? nil : @"翻译失败");
            if (ocrNotice)
                notice = notice.length
                    ? [NSString stringWithFormat:@"%@；%@",
                        ocrNotice, notice]
                    : ocrNotice;
            [strong2 showOCRResult:text
                        translated:result.length ? result : nil
                            notice:notice];
        });
    });
}

// ---------- 底部全屏翻译：原位覆盖译文（不弹卡片） ----------
// 全屏 OCR 带坐标行段 → 逐段判是否需译（已是目标语言/纯数字
// 符号跳过）→ 全部段合并成一次翻译请求（换行分隔，省逐段
// 请求往返；回行数对不上才逐段补译）→ 译文标签盖回原位置，
// 每段先用采样底色擦除片（边缘羽化融进背景）擦掉原文笔画，
// 再写译文字，译文与原文不重叠、不见背景色块。点右上
// 关闭键消失，点任意处不关；上滑回后台/横滑切 App 也
// 关掉译文（放行手势、起手销毁，不带走不恢复）；
// 再触发底部翻译同样先消失（toggle）。
// 点某段在译文/原文间切换，只换文字不见背景条。覆盖层整屏
// 拦截触摸，滑动/点按不穿透下层 App/桌面（识别翻译等待期
// 同样先上拦截层）；拦截靠覆盖层近透明底色，见下。
// 长按某段进入点选模式选中该段（蓝框），之后逐个点其他段
// 加选/再点减选，可不连续选（如只选第 1、5 段，不带中间段），
// 也可长按不松手上下滑选多段；已选后松手再直接上下滑动同样
// 多选/多段取消（不用再长按：起手未选滑过加选，起手已选
// 滑过逐段取消，空白起手由首个滑到段决定方向）；
// 「复制」键固定右上关闭键旁、随点选
// 更新段数，不贴段浮动挡相邻词，
// 点复制按原顺序换行拼起一起复制、覆盖层不关；点空白处取消
// 全部选中退出点选模式，不关闭覆盖层。系统编辑菜单被高层级
// 窗口压住，故不用系统菜单。

// 全屏翻译滑后台关译文（夕熙定版）：上滑回桌面/横滑切到
// 别的 App 放行，但译文直接关掉销毁，不隐藏保留、回原
// App 不恢复。fluid switcher 手势起手 hook 在起手就关
// （见 Tweak.xm）；这里 0.25 秒轮询兜底——通知跳转、锁
// 屏后解锁进别的 App 等非手势切走，或起手 hook 没命中
// 时，前台一离开所属 App 立即销毁覆盖层（含等待期拦截
// 层，hideTranslateOverlay 作废旧回调，译完不重开）。
// 多任务界面里前台仍报所属 App（贴片残留叠卡片真机实
// 证），故轮询再认多任务窗可见跳变：覆盖层上场时记基
// 线，只在基线不可见→后来可见时关；基线本就可见（桌
// 面翻译/读法不准）不据此关，免误杀。
- (BOOL)stSwitcherWindowVisible:(BOOL *)known {
    if (known) *known = NO;
    @try {
        id scene = _window.windowScene;
        SEL controllerSel = NSSelectorFromString(@"switcherController");
        if (!scene || ![scene respondsToSelector:controllerSel])
            return NO;
        id controller = ((id (*)(id, SEL))objc_msgSend)(
            scene, controllerSel);
        if (!controller) return NO;
        id contentVC = nil;
        for (NSString *name in @[@"contentViewController",
                                 @"switcherContentController",
                                 @"fluidSwitcherViewController",
                                 @"_contentViewController",
                                 @"contentController"]) {
            SEL sel = NSSelectorFromString(name);
            if (![controller respondsToSelector:sel]) continue;
            contentVC = ((id (*)(id, SEL))objc_msgSend)(
                controller, sel);
            if (contentVC) break;
        }
        SEL visibleSel = NSSelectorFromString(@"isWindowVisible");
        if (!contentVC ||
            ![contentVC respondsToSelector:visibleSel])
            return NO;
        if (known) *known = YES;
        return ((BOOL (*)(id, SEL))objc_msgSend)(
            contentVC, visibleSel);
    } @catch (__unused NSException *e) {
        if (known) *known = NO;
        return NO;
    }
}

- (BOOL)stTranslateOwnerLeft {
    if (!_translateOverlayView || !_translateOwnerBundleID)
        return NO;
    NSString *current = [self stFrontmostBundleID];
    // 读不到前台不据此乱关，但多任务跳变照查（见下）。
    if (current &&
        ![current isEqualToString:_translateOwnerBundleID])
        return YES;
    BOOL ownerIsApp = _translateOwnerBundleID.length &&
        ![_translateOwnerBundleID
            isEqualToString:@"com.apple.springboard"];
    if (ownerIsApp && _translateSwitcherBaselineKnown &&
        !_translateSwitcherVisibleBaseline) {
        BOOL known = NO;
        if ([self stSwitcherWindowVisible:&known] && known)
            return YES;
    }
    return NO;
}

- (void)stTranslateOwnerTimerFired:(NSTimer *)timer {
    (void)timer;
    if (![self stTranslateOwnerLeft]) return;
    STDiagLog(@"fullscreen translate closed: owner app left");
    [self hideTranslateOverlay];
}

- (void)stTranslateStartOwnerTrackingWithOwner:(NSString *)owner {
    // 等待层→译文层重建同所属 App 时保留原基线，免重建
    // 时已在多任务界面把可见记成基线、轮询再也认不出跳变。
    BOOL sameOwner = _translateOwnerBundleID.length &&
        [_translateOwnerBundleID isEqualToString:owner ?: @""];
    [_translateOwnerTimer invalidate];
    _translateOwnerTimer = nil;
    _translateOwnerBundleID = owner;
    if (!sameOwner) {
        BOOL known = NO;
        _translateSwitcherVisibleBaseline =
            [self stSwitcherWindowVisible:&known];
        _translateSwitcherBaselineKnown = known;
    }
    if (!_translateOwnerBundleID) return; // 前台未知靠手势起手 hook 关
    _translateOwnerTimer = [NSTimer
        timerWithTimeInterval:0.25 target:self
                     selector:@selector(stTranslateOwnerTimerFired:)
                     userInfo:nil repeats:YES];
    _translateOwnerTimer.tolerance = 0.05;
    [[NSRunLoop mainRunLoop] addTimer:_translateOwnerTimer
                              forMode:NSRunLoopCommonModes];
}

- (void)stTranslateStopOwnerTracking {
    [_translateOwnerTimer invalidate];
    _translateOwnerTimer = nil;
    _translateOwnerBundleID = nil;
    _translateSwitcherVisibleBaseline = NO;
    _translateSwitcherBaselineKnown = NO;
}

- (void)hideTranslateOverlay {
    if (!_translateOverlayView) return;
    [self stTranslateStopOwnerTracking];
    [_translateOverlayView removeFromSuperview];
    _translateOverlayView = nil;
    _translateLongPressLabel = nil;
    _translateSelectMode = NO;
    _translateLongPressActive = NO;
    _translatePanSlideActive = NO;
    _translatePanSlideModeDecided = NO;
    _translateAnchorIndex = -1;
    _translateSelectionBefore = nil;
    _translateToolsAtTop = NO;
    [_translateSelectedLabels removeAllObjects];
    // 识别/翻译等待期关掉拦截层 = 取消本次全屏翻译，
    // 旧回调作废，不再把覆盖层开回来。
    _ocrGeneration++;
    _ocrInFlight = NO;
    // 等待期「翻译中…」胶囊一并关掉，滑后台后不残留在
    // 桌面/别的 App 上；普通结果提示（已复制等）不碰。
    if (_toastLabel && [_toastLabel.text hasSuffix:@"…"]) {
        [_toastLabel removeFromSuperview];
        _toastLabel = nil;
        _toastToken++;
    }
    [self refreshWindowVisibility];
}

// 取消译文选中：去全部蓝框、藏复制键，覆盖层保留。
- (void)clearTranslateSelection {
    for (UILabel *label in _translateSelectedLabels) {
        label.layer.borderWidth = 0;
        label.backgroundColor = UIColor.clearColor;
    }
    [_translateSelectedLabels removeAllObjects];
    _translateSelectMode = NO;
    _translatePanSlideActive = NO;
    _translatePanSlideModeDecided = NO;
    _translateAnchorIndex = -1;
    _translateSelectionBefore = nil;
    [[_translateOverlayView viewWithTag:9106] setHidden:YES];
    [[_translateOverlayView viewWithTag:9127] setHidden:YES];
}

// 照 Clippa CLPTranslationPicker swipe:：拖选是锚点到当前段的
// 连续范围，每次 Changed 都从拖选前快照（before）重算——
// 拖过头再拖回来范围自动缩回，不像沿路加选那样选上就摘不掉；
// 起手锚点段原本已选则整段范围减选，未选则整段范围加选，
// 范围外的不连续选中（点选的）原样保留。
- (void)applyTranslateRangeToIndex:(NSInteger)current
                        removeMode:(BOOL)removeMode {
    if (_translateAnchorIndex < 0 || current < 0) return;
    NSArray<UILabel *> *order = [self translateOverlayLabels];
    if (_translateAnchorIndex >= (NSInteger)order.count ||
        current >= (NSInteger)order.count) return;
    NSInteger lo = MIN(_translateAnchorIndex, current);
    NSInteger hi = MAX(_translateAnchorIndex, current);
    NSSet<UILabel *> *before =
        [NSSet setWithArray:_translateSelectionBefore ?: @[]];
    for (NSInteger i = 0; i < (NSInteger)order.count; i++) {
        BOOL desired = [before containsObject:order[i]];
        if (i >= lo && i <= hi) desired = !removeMode;
        [self setTranslateLabel:order[i] selected:desired];
    }
}

// 直接滑动空白起手的沿路采样：按 6pt 步进采样整条路径，
// 快滑不跳段；方向未定时首个滑到段决定——它已选则一路
// 多段取消，未选则一路加选，之后滑过哪段按此方向处理，
// 滑过空白不清除、不误选，路径外不连续选中保留。
- (void)translateSlideFromPoint:(CGPoint)from
                        toPoint:(CGPoint)to {
    CGFloat dx = to.x - from.x;
    CGFloat dy = to.y - from.y;
    NSUInteger steps = MAX(1, (NSUInteger)ceil(
        sqrt(dx * dx + dy * dy) / 6.0));
    for (NSUInteger i = 1; i <= steps; i++) {
        CGPoint sample = CGPointMake(from.x + dx * i / steps,
                                     from.y + dy * i / steps);
        UILabel *hit = [self translateLabelAtPoint:sample];
        if (!hit) continue;
        if (!_translatePanSlideModeDecided) {
            _translatePanSlideModeDecided = YES;
            _translateSlideRemoveMode =
                [_translateSelectedLabels containsObject:hit];
        }
        [self setTranslateLabel:hit
                       selected:!_translateSlideRemoveMode];
    }
}

// 全屏翻译滑动拦截：只消费手势，不滚动、不穿透下层。
// 已选进入点选模式后，直接上下滑动即多选/多段取消，
// 不用再长按：起手未选一路加选，起手已选一路逐段取消，
// 空白起手由首个滑到段决定方向（同逐行/逐词滑选口径）。
// 未选时覆盖层内滑动仍只拦截不选段；底边上滑回后台是
// 系统手势，放行并关译文，不经这里。
- (void)translateOverlayPanned:(UIPanGestureRecognizer *)pan {
    if (![pan.name isEqualToString:@"stTranslateBlockPan"]) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        if (!_translateSelectMode ||
            !_translateSelectedLabels.count ||
            _translateLongPressActive) return;
        CGPoint point = [pan locationInView:_translateOverlayView];
        CGPoint translation = [pan translationInView:_translateOverlayView];
        CGPoint start = CGPointMake(point.x - translation.x,
                                    point.y - translation.y);
        // 起手在关闭/复制键上不滑选，免按键滑动误选下层段。
        for (UIView *sub in _translateOverlayView.subviews)
            if ([sub isKindOfClass:[UIButton class]] && !sub.hidden &&
                CGRectContainsPoint(sub.frame, start))
                return;
        // 起手在选中工具条上是拖条换位，不滑选。
        UIView *tools = [_translateOverlayView viewWithTag:9127];
        if (tools && !tools.hidden &&
            CGRectContainsPoint(tools.frame, start))
            return;
        _translatePanSlideActive = YES;
        _translateSlideLastPoint = start;
        // 照 Clippa 锚点范围拖选：起手压段记锚点+快照，
        // 拖到哪段处理到哪段、拖回缩回（起手未选整段范围
        // 加选，起手已选整段范围取消）；起手空白无锚点，
        // 退回沿路采样，首个滑到段决定加/减方向。
        _translateSelectionBefore =
            [_translateSelectedLabels copy] ?: @[];
        UILabel *hit = [self translateLabelAtPoint:start];
        _translateAnchorIndex = hit
            ? (NSInteger)[[self translateOverlayLabels]
                  indexOfObject:hit]
            : -1;
        _translatePanSlideModeDecided = hit != nil;
        _translateSlideRemoveMode = hit &&
            [_translateSelectedLabels containsObject:hit];
        if (hit)
            [self applyTranslateRangeToIndex:_translateAnchorIndex
                                  removeMode:_translateSlideRemoveMode];
        else
            [self translateSlideFromPoint:start toPoint:point];
        _translateSlideLastPoint = point;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (!_translatePanSlideActive) return;
        CGPoint point = [pan locationInView:_translateOverlayView];
        UILabel *hit = _translateAnchorIndex >= 0
            ? [self translateLabelAtPoint:point] : nil;
        if (hit)
            [self applyTranslateRangeToIndex:
                (NSInteger)[[self translateOverlayLabels]
                    indexOfObject:hit]
                                  removeMode:_translateSlideRemoveMode];
        else if (_translateAnchorIndex < 0)
            [self translateSlideFromPoint:_translateSlideLastPoint
                                  toPoint:point];
        _translateSlideLastPoint = point;
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        if (!_translatePanSlideActive) return;
        _translatePanSlideActive = NO;
        _translatePanSlideModeDecided = NO;
        _translateAnchorIndex = -1;
        _translateSelectionBefore = nil;
        // 松手顺带点按落在守卫内，免点空白把选中全清掉。
        _translateLongPressTime = CACurrentMediaTime();
        if (_translateSelectedLabels.count)
            [self showTranslateCopyButton];
    }
}

- (void)translateOverlayTapped:(UITapGestureRecognizer *)tap {
    // 点空白处不关闭覆盖层（只右上关闭键关）；点选模式下
    // 点空白取消全部选中。点在段/按键上不算点空白（段点按
    // 自己处理加/减选，冒泡到这里不能把选中全清掉）。
    // 长按松手可能顺带触发覆盖层点按，0.6 秒内忽略；
    // 长按进行中点按一律忽略。
    CGPoint point = [tap locationInView:_translateOverlayView];
    UIView *tools = [_translateOverlayView viewWithTag:9127];
    if (tools && !tools.hidden &&
        CGRectContainsPoint(tools.frame, point))
        return; // 点选中工具条不算点空白，不清选中
    for (UIView *sub in _translateOverlayView.subviews)
        if (!sub.hidden && CGRectContainsPoint(sub.frame, point) &&
            ([sub isKindOfClass:[UILabel class]] ||
             [sub isKindOfClass:[UIButton class]]))
            return;
    if (_translateLongPressActive) return;
    if (CACurrentMediaTime() - _translateLongPressTime < 0.6) return;
    if (_translateSelectedLabels.count) {
        [self clearTranslateSelection];
        _translateLongPressTime = CACurrentMediaTime();
    }
}

// 点某段切换原文/译文：切原文不重绘原文文字（重绘的
// 字形/位置与下层原本原文对不齐会双影重叠），只藏擦除
// 片+译文字色透明，直接露下层 App 原本的原文，原样
// 展示；标签本体保留（透明字仍可点）再点切回译文。
// 长按进入点选模式后，点段
// 改为逐个加选/减选（不连续），不切换原文；点空白才取消
// 全部。长按松手 0.6 秒内点回长按那段忽略，免松手误减选，
// 点其他段不受守卫影响，可马上接着点选。
- (void)translateLabelTapped:(UITapGestureRecognizer *)tap {
    UILabel *label = (UILabel *)tap.view;
    if (![label isKindOfClass:[UILabel class]]) return;
    if (_translateLongPressActive) return;
    if (label == _translateLongPressLabel &&
        CACurrentMediaTime() - _translateLongPressTime < 0.6) return;
    if (_translateSelectMode) {
        [self toggleTranslateLabelSelection:label];
        return;
    }
    NSString *original =
        objc_getAssociatedObject(label, &STTranslateOriginalKey);
    NSString *translated =
        objc_getAssociatedObject(label, &STTranslateTranslatedKey);
    if (!original.length || !translated.length ||
        [original isEqualToString:translated]) return;
    BOOL showingOriginal =
        [objc_getAssociatedObject(label,
            &STTranslateShowingOriginalKey) boolValue];
    showingOriginal = !showingOriginal;
    objc_setAssociatedObject(label, &STTranslateShowingOriginalKey,
                             @(showingOriginal),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // label.text 恒为译文（复制/长按判定读它），切原文
    // 只把字色变透明+藏擦除片，露下层原本原文，不重绘；
    // 切回译文恢复字色+擦除片重新盖住原文。列表段带
    // 悬挂缩进段落样式，恢复时重建免折行缩进丢失。
    CGFloat headIndent = [objc_getAssociatedObject(label,
        &STTranslateHeadIndentKey) doubleValue];
    UIColor *fg = objc_getAssociatedObject(label,
                                           &STTranslateTextColorKey);
    UIColor *shownColor = showingOriginal ? UIColor.clearColor
                                          : (fg ?: UIColor.labelColor);
    NSAttributedString *display = STTranslateDisplayText(
        translated, label.font, headIndent, shownColor);
    if (display) label.attributedText = display;
    else label.text = translated;
    label.textColor = shownColor;
    UIView *erase = objc_getAssociatedObject(label,
                                             &STTranslateEraseViewKey);
    erase.hidden = showingOriginal;
}

// 覆盖层内全部译文段（添加顺序即段顺序，复制按此拼）。
- (NSArray<UILabel *> *)translateOverlayLabels {
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    for (UIView *sub in _translateOverlayView.subviews)
        if ([sub isKindOfClass:[UILabel class]])
            [labels addObject:(UILabel *)sub];
    return labels;
}

// 设某段选中态（点选/滑选共用）：蓝框、按原顺序排、
// 复制键段数同步；减到零退出点选模式藏复制键。
- (void)setTranslateLabel:(UILabel *)label selected:(BOOL)selected {
    if (!label) return;
    if (!_translateSelectedLabels)
        _translateSelectedLabels = [NSMutableArray array];
    BOOL contains = [_translateSelectedLabels containsObject:label];
    if (selected == contains) return;
    if (selected) {
        [_translateSelectedLabels addObject:label];
        label.layer.borderWidth = 2;
        label.layer.borderColor = UIColor.systemBlueColor.CGColor;
        // 照 Clippa picker 选中行：系统蓝半透底，一眼看出
        // 哪几段在选中集里（只蓝框在彩色背景上不够明显）。
        label.backgroundColor =
            [UIColor.systemBlueColor colorWithAlphaComponent:0.22];
    } else {
        [_translateSelectedLabels removeObject:label];
        label.layer.borderWidth = 0;
        label.backgroundColor = UIColor.clearColor;
    }
    NSArray<UILabel *> *order = [self translateOverlayLabels];
    [_translateSelectedLabels sortUsingComparator:
        ^NSComparisonResult(UILabel *a, UILabel *b) {
            NSUInteger ia = [order indexOfObject:a];
            NSUInteger ib = [order indexOfObject:b];
            return ia < ib ? NSOrderedAscending
                 : ia > ib ? NSOrderedDescending : NSOrderedSame;
        }];
    _translateSelectMode = _translateSelectedLabels.count > 0;
    if (_translateSelectMode)
        [self showTranslateCopyButton];
    else {
        [[_translateOverlayView viewWithTag:9106] setHidden:YES];
        [[_translateOverlayView viewWithTag:9127] setHidden:YES];
    }
}

// 滑选命中：段框外扩容差（上下 6、左右 16，段间小缝
// 也能滑到），多段重叠取中心最近的；空白返回 nil 不误选。
- (UILabel *)translateLabelAtPoint:(CGPoint)point {
    UILabel *best = nil;
    CGFloat bestDist = CGFLOAT_MAX;
    for (UILabel *label in [self translateOverlayLabels]) {
        if (!CGRectContainsPoint(CGRectInset(label.frame, -16, -6),
                                 point))
            continue;
        CGFloat dx = CGRectGetMidX(label.frame) - point.x;
        CGFloat dy = CGRectGetMidY(label.frame) - point.y;
        CGFloat dist = dx * dx + dy * dy;
        if (dist < bestDist) { bestDist = dist; best = label; }
    }
    return best;
}

// 点选模式逐段加/减选：已选再点取消、未选点上加入，
// 选中集始终按段原顺序排，复制不带未点的中间段。
// 减到零段自动退出点选模式，之后点段恢复切换原文/译文。
- (void)toggleTranslateLabelSelection:(UILabel *)label {
    [self setTranslateLabel:label
                   selected:![_translateSelectedLabels containsObject:label]];
}

// 全屏翻译 chrome（关闭/复制键）跟随观看者方向：固定在
// 观看者右上角同一行，译文段跟原文对齐不动。中途转手机
// 由 applyViewerRotationAnimated: 调此重排。
- (void)layoutTranslateChrome {
    if (!_translateOverlayView) return;
    UIButton *close =
        (UIButton *)[_translateOverlayView viewWithTag:9112];
    UIButton *copy =
        (UIButton *)[_translateOverlayView viewWithTag:9106];
    if (![close isKindOfClass:[UIButton class]]) return;
    CGFloat delta = STNormalizedAngle(_viewerRotation -
                                      _sessionRotation);
    BOOL sideways = fabs(fabs(delta) - M_PI_2) < 0.01;
    CGRect bounds = _translateOverlayView.bounds;
    CGFloat viewerW = sideways ? bounds.size.height : bounds.size.width;
    CGFloat viewerH = sideways ? bounds.size.width : bounds.size.height;
    CGPoint right = CGPointMake(cos(delta), sin(delta));
    CGPoint down = CGPointMake(-sin(delta), cos(delta));
    CGFloat topInset = (_sessionRotation == 0 && delta == 0)
        ? MAX(_window.safeAreaInsets.top, 12) + 20 : 32;
    CGPoint center = CGPointMake(bounds.size.width / 2,
                                 bounds.size.height / 2);
    CGPoint closeCenter = CGPointMake(
        center.x + right.x * (viewerW / 2 - 32) +
            down.x * (-(viewerH / 2 - topInset)),
        center.y + right.y * (viewerW / 2 - 32) +
            down.y * (-(viewerH / 2 - topInset)));
    close.transform = CGAffineTransformIdentity;
    close.bounds = CGRectMake(0, 0, 40, 40);
    close.center = closeCenter;
    close.transform = CGAffineTransformMakeRotation(delta);
    [_translateOverlayView bringSubviewToFront:close];
    // 翻译中加载圈贴关闭键左侧同一行，随观看者方向转；
    // 与复制键同位但互斥（加载期无段可选、选中时已译完）。
    UIView *loading = [_translateOverlayView viewWithTag:9133];
    if (loading && !loading.hidden) {
        loading.transform = CGAffineTransformIdentity;
        loading.bounds = CGRectMake(0, 0, 40, 40);
        loading.center = CGPointMake(closeCenter.x - right.x * 48,
                                     closeCenter.y - right.y * 48);
        loading.transform = CGAffineTransformMakeRotation(delta);
        [_translateOverlayView bringSubviewToFront:loading];
        // 切 App 隐藏期间动画可能被系统停掉，恢复显示续转。
        for (UIView *sub in loading.subviews)
            if ([sub isKindOfClass:[UIActivityIndicatorView class]] &&
                _ocrInFlight)
                [(UIActivityIndicatorView *)sub startAnimating];
    }
    if ([copy isKindOfClass:[UIButton class]] && !copy.hidden) {
        CGFloat bw = copy.bounds.size.width > 1
            ? copy.bounds.size.width : 64;
        copy.transform = CGAffineTransformIdentity;
        copy.bounds = CGRectMake(0, 0, bw, 40);
        copy.center = CGPointMake(
            closeCenter.x - right.x * (20 + 8 + bw / 2),
            closeCenter.y - right.y * (20 + 8 + bw / 2));
        copy.transform = CGAffineTransformMakeRotation(delta);
        [_translateOverlayView bringSubviewToFront:copy];
    }
    // 选中工具条（取消/全选/复制，照 Clippa picker 的
    // edit 工具条）：观看者底部居中，拖过中线吸附顶部
    // （toolsAtTop），免工具条挡住要选的段。段本身不动。
    UIView *tools = [_translateOverlayView viewWithTag:9127];
    if (tools && !tools.hidden) {
        CGFloat barW = MIN(viewerW - 32, 360);
        CGFloat barH = 52;
        CGFloat offsetY = _translateToolsAtTop
            ? -(viewerH / 2 - topInset - 52)
            : (viewerH / 2 - 58);
        tools.transform = CGAffineTransformIdentity;
        tools.bounds = CGRectMake(0, 0, barW, barH);
        tools.center = CGPointMake(center.x + down.x * offsetY,
                                   center.y + down.y * offsetY);
        tools.transform = CGAffineTransformMakeRotation(delta);
        CGFloat itemW = barW / 3;
        for (UIView *sub in tools.subviews) {
            if ([sub isKindOfClass:[UIButton class]]) {
                NSInteger idx = sub.tag - 9128;
                if (idx >= 0 && idx < 3)
                    sub.frame = CGRectMake(itemW * idx, 0,
                                           itemW, barH);
            } else if (sub.tag == 9131 || sub.tag == 9132) {
                CGFloat x = itemW * (sub.tag - 9130);
                sub.frame = CGRectMake(x - 0.5, 12, 1, barH - 24);
            }
        }
        [_translateOverlayView bringSubviewToFront:tools];
        [_translateOverlayView bringSubviewToFront:close];
    }
}

// 选中工具条（照 Clippa CLPTranslationPicker 的 edit 条：
// 取消 / 全选（全选时变取消全选）/ 复制N段）：长按拖选或
// 点选一有选中就出现在观看者底部，复制不用再够右上小键；
// 旧右上复制键退役隐藏，关闭键仍只它关覆盖层。
- (void)showTranslateCopyButton {
    if (!_translateSelectedLabels.count) return;
    [[_translateOverlayView viewWithTag:9106] setHidden:YES];
    UIView *tools = [_translateOverlayView viewWithTag:9127];
    if (!tools) return;
    NSUInteger count = _translateSelectedLabels.count;
    NSUInteger total = [self translateOverlayLabels].count;
    UIButton *allBtn = (UIButton *)[tools viewWithTag:9129];
    [allBtn setTitle:(total && count >= total)
        ? @"取消全选" : @"全选" forState:UIControlStateNormal];
    UIButton *accept = (UIButton *)[tools viewWithTag:9130];
    [accept setTitle:count > 1
        ? [NSString stringWithFormat:@"复制%lu段",
              (unsigned long)count]
        : @"复制" forState:UIControlStateNormal];
    tools.hidden = NO;
    [self layoutTranslateChrome];
}

- (void)translateSelectionCancelTapped:(UIButton *)sender {
    (void)sender;
    [self clearTranslateSelection]; // 覆盖层保留，点段恢复切原文
    _translateLongPressTime = CACurrentMediaTime();
}

// 全选/取消全选（照 Clippa selectAll：已全选再点清空，
// 否则全段加入选中集，工具条标题随状态翻转）。
- (void)translateSelectAllTapped:(UIButton *)sender {
    (void)sender;
    NSArray<UILabel *> *labels = [self translateOverlayLabels];
    if (!labels.count) return;
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    if (_translateSelectedLabels.count >= labels.count) {
        [self clearTranslateSelection];
    } else {
        for (UILabel *label in labels)
            [self setTranslateLabel:label selected:YES];
        [self showTranslateCopyButton];
    }
    _translateLongPressTime = CACurrentMediaTime();
}

// 拖选中工具条换位（照 Clippa moveTools:）：拖过观看者
// 中线吸附到顶部、拖回下半吸附底部，免工具条挡段。
- (void)translateToolsPanned:(UIPanGestureRecognizer *)pan {
    if (pan.state != UIGestureRecognizerStateChanged &&
        pan.state != UIGestureRecognizerStateEnded) return;
    if (!_translateOverlayView) return;
    CGFloat delta = STNormalizedAngle(_viewerRotation -
                                      _sessionRotation);
    CGPoint down = CGPointMake(-sin(delta), cos(delta));
    CGPoint point = [pan locationInView:_translateOverlayView];
    CGRect bounds = _translateOverlayView.bounds;
    CGFloat along = (point.x - bounds.size.width / 2) * down.x +
                    (point.y - bounds.size.height / 2) * down.y;
    BOOL atTop = along < 0;
    if (atTop == _translateToolsAtTop &&
        pan.state == UIGestureRecognizerStateChanged) return;
    _translateToolsAtTop = atTop;
    [UIView animateWithDuration:0.2 animations:^{
        [self layoutTranslateChrome];
    }];
}

- (void)translateLabelLongPressed:(UILongPressGestureRecognizer *)press {
    // 每个状态都记时间：长按再久，松手那下点按也落在
    // 0.6 秒守卫内，不会误减选/误取消。
    _translateLongPressTime = CACurrentMediaTime();
    if (press.state == UIGestureRecognizerStateBegan) {
        // 已选后直接滑动加/减选中慢滑触发的长按不介入，
        // 免把起手段的加/减方向翻掉。
        if (_translatePanSlideActive) return;
        UILabel *label = (UILabel *)press.view;
        if (![label isKindOfClass:[UILabel class]] || !label.text.length)
            return;
        _translateLongPressActive = YES;
        _translateLongPressLabel = label;
        _translateSlideLastPoint =
            [press locationInView:_translateOverlayView];
        // 长按 = 进入点选模式并选上这段，选中工具条出现；
        // 不松手拖动照 Clippa 锚点范围拖选：锚点到当前段
        // 整段加选（起手已选则整段减选），拖回自动缩选，
        // 范围外点选的不连续选中保留。松手后仍可逐个点
        // 其他段加/减选，或直接滑动继续范围加/减选。
        BOOL wasSelected =
            [_translateSelectedLabels containsObject:label];
        _translateSlideRemoveMode = wasSelected && _translateSelectMode;
        _translateSelectionBefore =
            [_translateSelectedLabels copy] ?: @[];
        _translateAnchorIndex = (NSInteger)
            [[self translateOverlayLabels] indexOfObject:label];
        [[[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        [self applyTranslateRangeToIndex:_translateAnchorIndex
                              removeMode:_translateSlideRemoveMode];
        if (_translateSelectedLabels.count)
            [self showTranslateCopyButton];
    } else if (press.state == UIGestureRecognizerStateChanged) {
        if (!_translateLongPressActive) return;
        // 范围拖选：当前段与锚点之间整段按起手模式加/减，
        // 从拖选前快照重算，拖回缩选；滑过空白保持上次
        // 范围不清除、不误选。
        CGPoint point = [press locationInView:_translateOverlayView];
        UILabel *hit = [self translateLabelAtPoint:point];
        if (hit)
            [self applyTranslateRangeToIndex:
                (NSInteger)[[self translateOverlayLabels]
                    indexOfObject:hit]
                                  removeMode:_translateSlideRemoveMode];
        _translateSlideLastPoint = point;
    } else if (press.state == UIGestureRecognizerStateEnded ||
               press.state == UIGestureRecognizerStateCancelled ||
               press.state == UIGestureRecognizerStateFailed) {
        _translateLongPressActive = NO;
        _translateAnchorIndex = -1;
        _translateSelectionBefore = nil;
        if (_translateSelectedLabels.count)
            [self showTranslateCopyButton];
    }
}

- (void)translateCopyTapped:(UIButton *)sender {
    (void)sender;
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (UILabel *label in _translateSelectedLabels) {
        // 复制所见：段正露原文时复制原文，否则译文
        // （label.text 恒译文，切原文只藏字不换文）。
        BOOL showingOriginal =
            [objc_getAssociatedObject(label,
                &STTranslateShowingOriginalKey) boolValue];
        NSString *text = showingOriginal
            ? objc_getAssociatedObject(label, &STTranslateOriginalKey)
            : label.text;
        if (text.length) [texts addObject:text];
    }
    if (!texts.count) { [self clearTranslateSelection]; return; }
    UIPasteboard.generalPasteboard.string =
        [texts componentsJoinedByString:@"\n"];
    [self clearTranslateSelection]; // 覆盖层保留，可再长按点选别的段
    [self showSuccessToast:texts.count > 1
        ? [NSString stringWithFormat:@"已复制 %lu 段",
              (unsigned long)texts.count]
        : @"已复制"];
}

// 段是否需译：无字母汉字假名谚文（纯数字/符号/时间）不译；
// 目标简/繁中且段内无假名谚文拉丁词（已是中文）不译；目标
// 英文且段内无汉字假名谚文（已是英文）不译。自动中英时
// 中文段译英文、其余段译简中，凡有文字的段都需译。其余
// 都译，源语言由翻译服务自动识别。
static BOOL STSegmentNeedsTranslate(NSString *text) {
    BOOL cjk = NO, kana = NO, hangul = NO, latin = NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= 0x4E00 && c <= 0x9FFF) cjk = YES;
        else if (c >= 0x3040 && c <= 0x30FF) kana = YES;
        else if (c >= 0xAC00 && c <= 0xD7AF) hangul = YES;
        else if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                 (c >= 0x00C0 && c <= 0x024F) ||
                 (c >= 0x0400 && c <= 0x04FF) ||
                 (c >= 0x0E00 && c <= 0x0E7F) ||
                 (c >= 0x0600 && c <= 0x06FF)) latin = YES;
    }
    if (!cjk && !kana && !hangul && !latin) return NO;
    STTranslateTarget target = STTranslateTargetValue();
    if (target == STTranslateTargetAutoZhEn) return YES;
    if ((target == STTranslateTargetZhHans ||
         target == STTranslateTargetZhHant) &&
        cjk && !kana && !hangul && !latin) return NO;
    if (target == STTranslateTargetEnglish &&
        latin && !cjk && !kana && !hangul) return NO;
    if (target == STTranslateTargetJapanese &&
        kana && !hangul && !latin) return NO;
    if (target == STTranslateTargetKorean &&
        hangul && !kana && !latin) return NO;
    return YES;
}

// 采样原图归一化区域（Vision 坐标原点左下）的底色与字色，
// 照 Clippa prepareBlocks:image: 参数：段矩形在原图像素坐标
// 外扩 6px 后裁图，沿裁图四条边框线采样 128 点（每边 32
// 点，位置 (i+0.5)/32，边线取距边 1px 与末行/末列），
// 边框上基本是背景、不沾字迹；RGB 各量化 5 位分桶，最大
// 桶即背景，底色取桶内每通道中位数（不是平均，不被邻行
// 文字/图标/分隔线拉偏）。字色照 Clippa showPreparedBlocks:
// 按底色亮度 >0.5 取黑、否则取白，不采样字迹色。
static void STSampleSegmentColors(UIImage *image, CGRect norm,
                                  UIColor **bgOut, UIColor **fgOut) {
    UIColor *bg = UIColor.systemBackgroundColor;
    UIColor *fg = UIColor.labelColor;
    if (image.CGImage) {
        CGFloat pw = (CGFloat)CGImageGetWidth(image.CGImage);
        CGFloat ph = (CGFloat)CGImageGetHeight(image.CGImage);
        CGRect px = CGRectMake(norm.origin.x * pw,
                               (1.0 - norm.origin.y - norm.size.height) * ph,
                               MAX(1, norm.size.width * pw),
                               MAX(1, norm.size.height * ph));
        CGRect grown = CGRectIntegral(CGRectIntersection(
            CGRectInset(px, -6, -6), CGRectMake(0, 0, pw, ph)));
        CGImageRef part = CGRectIsEmpty(grown) ? NULL
            : CGImageCreateWithImageInRect(image.CGImage, grown);
        if (part) {
            // 裁图按原生像素绘制采样（超大段等比压到长边
            // 1024，边框采样位置按比例不变，免大块内存）。
            NSUInteger cw = CGImageGetWidth(part);
            NSUInteger ch = CGImageGetHeight(part);
            CGFloat cap = 1024.0 / MAX(cw, ch);
            if (cap < 1.0) {
                cw = MAX(1, (NSUInteger)(cw * cap));
                ch = MAX(1, (NSUInteger)(ch * cap));
            }
            uint8_t *rgba = calloc(cw * ch, 4);
            CGColorSpaceRef cs =
                CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef ctx = rgba ? CGBitmapContextCreate(
                rgba, cw, ch, 8, cw * 4, cs,
                (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
            if (cs) CGColorSpaceRelease(cs);
            if (ctx) {
                CGContextDrawImage(ctx, CGRectMake(0, 0, cw, ch),
                                   part);
                CGContextRelease(ctx);
                // 四边框线 128 点：上/下边 y=1 与末行，
                // 左/右边 x=1 与末列，沿边 32 等分。
                uint8_t samples[128][3];
                int n = 0;
                for (int i = 0; i < 32; i++) {
                    NSUInteger alongX = MIN(cw - 1, (NSUInteger)
                        ((i + 0.5) / 32.0 * cw));
                    NSUInteger alongY = MIN(ch - 1, (NSUInteger)
                        ((i + 0.5) / 32.0 * ch));
                    NSUInteger pts[4][2] = {
                        {alongX, MIN(1, ch - 1)},
                        {alongX, ch - 1},
                        {MIN(1, cw - 1), alongY},
                        {cw - 1, alongY},
                    };
                    for (int j = 0; j < 4; j++) {
                        uint8_t *pxl = rgba +
                            (pts[j][1] * cw + pts[j][0]) * 4;
                        samples[n][0] = pxl[0];
                        samples[n][1] = pxl[1];
                        samples[n][2] = pxl[2];
                        n++;
                    }
                }
                // 5 位量化分桶，最大桶为背景。
                enum { STBuckets = 32 * 32 * 32 };
                static uint16_t counts[STBuckets];
                memset(counts, 0, sizeof(counts));
                for (int i = 0; i < n; i++)
                    counts[((samples[i][0] >> 3) << 10) |
                           ((samples[i][1] >> 3) << 5) |
                           (samples[i][2] >> 3)]++;
                int bestKey = 0;
                for (int k = 1; k < STBuckets; k++)
                    if (counts[k] > counts[bestKey]) bestKey = k;
                // 桶内每通道中位数为底色。
                uint8_t chan[3][128];
                int m = 0;
                for (int i = 0; i < n; i++) {
                    int key = ((samples[i][0] >> 3) << 10) |
                              ((samples[i][1] >> 3) << 5) |
                              (samples[i][2] >> 3);
                    if (key != bestKey) continue;
                    chan[0][m] = samples[i][0];
                    chan[1][m] = samples[i][1];
                    chan[2][m] = samples[i][2];
                    m++;
                }
                double rgb[3] = {0, 0, 0};
                for (int c = 0; c < 3; c++) {
                    // 插入排序取中位（m<=128，开销可忽略）。
                    for (int a = 1; a < m; a++) {
                        uint8_t v = chan[c][a];
                        int b = a - 1;
                        while (b >= 0 && chan[c][b] > v) {
                            chan[c][b + 1] = chan[c][b];
                            b--;
                        }
                        chan[c][b + 1] = v;
                    }
                    rgb[c] = m ? chan[c][m / 2] : 0;
                }
                bg = [UIColor colorWithRed:rgb[0] / 255.0
                                     green:rgb[1] / 255.0
                                      blue:rgb[2] / 255.0
                                     alpha:1.0];
                CGFloat lum = (rgb[0] * 0.299 + rgb[1] * 0.587 +
                               rgb[2] * 0.114) / 255.0;
                fg = lum > 0.5 ? UIColor.blackColor
                               : UIColor.whiteColor;
            }
            free(rgba);
            CGImageRelease(part);
        }
    }
    if (bgOut) *bgOut = bg;
    if (fgOut) *fgOut = fg;
}

// 擦原文片，照 Clippa showPreparedBlocks: 参数：采样底色
// 实色矩形（alpha 1、无圆角、无羽化遮罩、
// allowsEdgeAntialiasing=NO），铺满外扩 2pt 并按显示倍率
// 像素对齐的原段矩形，原文笔画整段擦掉再写译文。底色是
// 边框采样中位数，与周围背景同色，实色边也融进画面；
// 羽化反而让笔画从半透明边缘透出来显乱，故不用。
static UIView *STTranslateEraseView(CGRect frame, UIColor *bg) {
    UIView *erase = [[UIView alloc] initWithFrame:frame];
    erase.backgroundColor = bg;
    erase.opaque = YES;
    erase.userInteractionEnabled = NO; // 点按穿到译文段/覆盖层
    erase.layer.allowsEdgeAntialiasing = NO;
    return erase;
}

- (void)showTranslateOverlaySegments:(NSArray<NSDictionary *> *)segments
                        translations:(NSArray<NSString *> *)translations
                               image:(UIImage *)image
                              inRect:(CGRect)rect {
    // 等待期拦截层→译文层是整层重建：所属 App 必须跨重建
    // 保留。切走期间译完时若按当前前台重新认主，译文就会
    // 显示到别的 App 上（正是要防的带走）；正常切走时等待
    // 层已被轮询/手势起手销毁、回调作废，走不到这里。
    // 译文与原文相同的段不盖贴片：整页翻译时少数语言段/
    // 专有名词原样返回，盖一层同文贴片只会换字体糊原文。
    if (segments.count && segments.count == translations.count) {
        NSMutableArray<NSDictionary *> *keepSegs = [NSMutableArray array];
        NSMutableArray<NSString *> *keepTexts = [NSMutableArray array];
        NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
        for (NSUInteger i = 0; i < segments.count; i++) {
            NSString *orig = [segments[i][@"t"] ?: @""
                stringByTrimmingCharactersInSet:ws];
            NSString *tran = [translations[i] ?: @""
                stringByTrimmingCharactersInSet:ws];
            if ([orig isEqualToString:tran]) continue;
            [keepSegs addObject:segments[i]];
            [keepTexts addObject:translations[i]];
        }
        segments = keepSegs;
        translations = keepTexts;
    }
    NSString *prevOwner = _translateOwnerBundleID;
    BOOL hadOverlay = _translateOverlayView != nil;
    [self hideTranslateOverlay];
    if (![self ensureWindow]) return;
    // 横屏会话时覆盖层同框选层旋转，译文段/关闭键随横屏方向；
    // rect 为会话坐标，段位置直接映射。
    CGRect overlayBounds = _sessionRotation != 0
        ? [self sessionBoundsRect] : _window.bounds;
    UIView *overlay = [[STTranslateOverlayView alloc] initWithFrame:overlayBounds];
    // 整屏拦截的关键：覆盖层绝不能全透明。咱们窗口在 SpringBoard
    // 里压在前台 App/桌面之上，窗口服务器按像素 alpha 路由触摸
    // ——全透明区域的滑动/点按直接放行到下层（下层列表照滚、
    // 桌面照翻页，译文段与原文错位），hitTest/pointInside 写得
    // 再对也轮不到咱们。框选层（压暗 0.35）和面板 dim（压暗
    // 0.45/0.08）能拦住正因为整层有底色。给覆盖层 2% 黑底：
    // 肉眼看不出压暗，但整屏像素非透明，触摸全落覆盖层，
    // 覆盖层内滑动只被 pan 手势吞掉；关闭靠右上关闭键，
// 或上滑回后台/切 App 起手自动关译文。
    overlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.02];
    overlay.opaque = NO;
    overlay.userInteractionEnabled = YES;
    if (_sessionRotation != 0) {
        overlay.center = CGPointMake(_window.bounds.size.width / 2,
                                     _window.bounds.size.height / 2);
        overlay.transform =
            CGAffineTransformMakeRotation(_sessionRotation);
    } else {
        overlay.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self
                action:@selector(translateOverlayTapped:)]];
    // 滑动吞掉：pan 只消费不动作，下层 App 不滚动、
    // 译文段不与原文错位；点按/长按点选不受影响。
    UIPanGestureRecognizer *blockPan =
        [[UIPanGestureRecognizer alloc]
            initWithTarget:self
                    action:@selector(translateOverlayPanned:)];
    blockPan.name = @"stTranslateBlockPan";
    blockPan.delegate = self;
    blockPan.maximumNumberOfTouches = 2;
    blockPan.cancelsTouchesInView = YES;
    blockPan.delaysTouchesBegan = NO;
    blockPan.delaysTouchesEnded = NO;
    [overlay addGestureRecognizer:blockPan];
    // 不装边缘 pan、不延后系统手势：底边上滑回后台、横滑
    // 切 App 照常放行，起手由 fluid switcher 起手 hook 关译文；
    // 覆盖层内普通滑动仍被 blockPan 吞掉，下层不滚动。
    // 字号先分组统一算：原文同大小的段，Vision 字形框高
    // 因升/降部不同略有差异，逐段按框高定字号再逐段塞
    // 不下各自缩小，会出现同大小原文译文一大一小（1. 小
    // 2. 大实证）。按原文行高聚类（差 ≤18% 或 ≤1.5pt
    // 同组），组内同一字号（中位行高×0.80，框高含外扩
    // 4pt、约合原文视觉字号）；塞不下整组一起 0.5 一档
    // 缩，不单段缩。单段折行先吃行距空隙（标签向下
    // 扩高到排版高），不为一段长译文拖小整组。
    NSMutableDictionary *fontByIndex = [NSMutableDictionary dictionary];
    NSMutableDictionary *fitHeightByIndex =
        [NSMutableDictionary dictionary];
    NSMutableDictionary *headIndentByIndex =
        [NSMutableDictionary dictionary];
    {
        NSMutableArray<NSMutableDictionary *> *entries =
            [NSMutableArray array];
        for (NSUInteger i = 0; i < segments.count &&
             i < translations.count; i++) {
            NSDictionary *seg = segments[i];
            NSString *text = STTranslateTextWithMarkerSpace(
                seg[@"t"] ?: @"", translations[i]);
            if (!text.length) continue;
            CGRect norm = CGRectMake([seg[@"x"] doubleValue],
                                     [seg[@"y"] doubleValue],
                                     [seg[@"w"] doubleValue],
                                     [seg[@"h"] doubleValue]);
            if (norm.size.width <= 0 || norm.size.height <= 0)
                continue;
            CGFloat frameW = norm.size.width * rect.size.width + 4;
            CGFloat frameH = norm.size.height * rect.size.height + 4;
            if (frameW < 8 || frameH < 6) continue;
            NSString *origText = seg[@"t"] ?: @"";
            NSUInteger origLines =
                [origText componentsSeparatedByString:@"\n"].count;
            CGFloat lineH = frameH / MAX(1, (NSInteger)origLines);
            // 可用高：到下一段顶的行距空隙可吃，封顶 1.6 倍
            // 段高；下一段同行/太远则只给 1.35 倍。
            CGFloat availH = frameH * 1.35;
            if (i + 1 < segments.count) {
                NSDictionary *next = segments[i + 1];
                CGFloat curTop = 1.0 - norm.origin.y -
                    norm.size.height;
                CGFloat nextTop = 1.0 - [next[@"y"] doubleValue] -
                    [next[@"h"] doubleValue];
                CGFloat dy = (nextTop - curTop) * rect.size.height;
                if (dy > frameH * 0.8 && dy < frameH * 2.2)
                    availH = MIN(dy - 2, frameH * 1.6);
            }
            NSUInteger markerEnd = STTranslateListMarkerEnd(text);
            CGFloat bodyIndent = 0;
            if (markerEnd && i + 1 < segments.count) {
                NSDictionary *next = segments[i + 1];
                CGFloat dx = ([next[@"x"] doubleValue] -
                    norm.origin.x) * rect.size.width;
                CGFloat curTop = 1.0 - norm.origin.y -
                    norm.size.height;
                CGFloat nextTop = 1.0 - [next[@"y"] doubleValue] -
                    [next[@"h"] doubleValue];
                CGFloat dy = (nextTop - curTop) * rect.size.height;
                if (dx > 4 && dx < frameW * 0.5 &&
                    dy > 0 && dy < frameH * 3)
                    bodyIndent = dx;
            }
            [entries addObject:[@{
                @"i": @(i), @"text": text, @"lineH": @(lineH),
                @"frameW": @(frameW), @"frameH": @(frameH),
                @"availH": @(availH), @"markerEnd": @(markerEnd),
                @"bodyIndent": @(bodyIndent)} mutableCopy]];
        }
        NSArray<NSMutableDictionary *> *sorted = [entries
            sortedArrayUsingComparator:
                ^NSComparisonResult(id a, id b) {
                    return [a[@"lineH"] compare:b[@"lineH"]];
                }];
        NSUInteger pos = 0;
        while (pos < sorted.count) {
            CGFloat firstH = [sorted[pos][@"lineH"] doubleValue];
            NSUInteger end = pos + 1;
            while (end < sorted.count) {
                CGFloat h = [sorted[end][@"lineH"] doubleValue];
                if (h - firstH > 1.5 && h > firstH * 1.18) break;
                end++;
            }
            NSArray<NSMutableDictionary *> *group =
                [sorted subarrayWithRange:NSMakeRange(pos, end - pos)];
            CGFloat medianH =
                [group[group.count / 2][@"lineH"] doubleValue];
            CGFloat fontSize = round(medianH * 0.80 * 2) / 2;
            fontSize = MAX(10.0, MIN(48.0, fontSize));
            while (YES) {
                UIFont *font = [UIFont
                    systemFontOfSize:fontSize
                              weight:UIFontWeightRegular];
                BOOL allFit = YES;
                for (NSMutableDictionary *e in group) {
                    NSString *text = e[@"text"];
                    CGFloat frameW = [e[@"frameW"] doubleValue];
                    NSUInteger markerEnd =
                        [e[@"markerEnd"] unsignedIntegerValue];
                    CGFloat headIndent = 0;
                    if (markerEnd) {
                        NSString *prefix = [text substringToIndex:
                            MIN(text.length, markerEnd + 1)];
                        CGFloat markerWidth = [prefix
                            sizeWithAttributes:
                                @{NSFontAttributeName: font}].width;
                        CGFloat bodyIndent =
                            [e[@"bodyIndent"] doubleValue];
                        headIndent = bodyIndent > markerWidth * 0.5
                            ? bodyIndent : markerWidth;
                        headIndent = MIN(headIndent, frameW * 0.45);
                    }
                    e[@"headIndent"] = @(headIndent);
                    NSAttributedString *attr = STTranslateDisplayText(
                        text, font, headIndent, nil);
                    if (!attr) {
                        NSMutableParagraphStyle *style =
                            [[NSMutableParagraphStyle alloc] init];
                        style.lineBreakMode =
                            NSLineBreakByWordWrapping;
                        attr = [[NSAttributedString alloc]
                            initWithString:text attributes:@{
                                NSFontAttributeName: font,
                                NSParagraphStyleAttributeName: style}];
                    }
                    CGSize fit = [attr boundingRectWithSize:
                        CGSizeMake(frameW - 2, CGFLOAT_MAX)
                        options:NSStringDrawingUsesLineFragmentOrigin |
                                NSStringDrawingUsesFontLeading
                        context:nil].size;
                    e[@"fitH"] = @(ceil(fit.height));
                    if (fit.height > [e[@"availH"] doubleValue] + 0.5)
                        allFit = NO;
                }
                if (allFit || fontSize <= 8.0) break;
                fontSize -= 0.5;
            }
            for (NSMutableDictionary *e in group) {
                fontByIndex[e[@"i"]] = @(fontSize);
                fitHeightByIndex[e[@"i"]] = e[@"fitH"] ?: @0;
                headIndentByIndex[e[@"i"]] =
                    e[@"headIndent"] ?: @0;
            }
            pos = end;
        }
    }
    for (NSUInteger i = 0; i < segments.count &&
         i < translations.count; i++) {
        NSDictionary *seg = segments[i];
        // 列表段序号后补空格（译文常吞掉，1.前往挤一起）；
        // 序号被吞则补回原文序号。存档/复制同此口径。
        NSString *translated =
            STTranslateTextWithMarkerSpace(seg[@"t"] ?: @"",
                                           translations[i]);
        if (!translated.length) continue;
        CGRect norm = CGRectMake([seg[@"x"] doubleValue],
                                 [seg[@"y"] doubleValue],
                                 [seg[@"w"] doubleValue],
                                 [seg[@"h"] doubleValue]);
        if (norm.size.width <= 0 || norm.size.height <= 0) continue;
        // Vision 左下原点 → 窗口左上原点，rect 为裁切区（已避
        // 状态栏），坐标按 rect 映射回原位置。
        CGRect frame = CGRectMake(
            rect.origin.x + norm.origin.x * rect.size.width,
            rect.origin.y + (1.0 - norm.origin.y - norm.size.height) *
                rect.size.height,
            norm.size.width * rect.size.width,
            norm.size.height * rect.size.height);
        // 照 Clippa showPreparedBlocks:：段矩形外扩 2pt，
        // 按显示倍率放大取整再缩回做像素对齐，钳回覆盖层；
        // 擦除片与段同框实色铺满，标签内缩 dx=1、dy=0。
        frame = CGRectInset(frame, -2, -2);
        CGFloat displayScale =
            overlay.traitCollection.displayScale;
        if (displayScale <= 1.0)
            displayScale = MAX(1.0, UIScreen.mainScreen.scale);
        frame = CGRectApplyAffineTransform(frame,
            CGAffineTransformMakeScale(displayScale, displayScale));
        frame = CGRectIntegral(frame);
        frame = CGRectApplyAffineTransform(frame,
            CGAffineTransformMakeScale(1.0 / displayScale,
                                       1.0 / displayScale));
        frame = CGRectIntersection(frame, overlayBounds);
        if (frame.size.width < 8 || frame.size.height < 6) continue;
        UIColor *bg = nil, *fg = nil;
        STSampleSegmentColors(image, norm, &bg, &fg);
        UILabel *label = [[UILabel alloc]
            initWithFrame:CGRectInset(frame, 1, 0)];
        label.text = translated;
        label.numberOfLines = 0; // 照 Clippa 多行，译文长可折行
        label.textAlignment = NSTextAlignmentLeft; // 左边缘对齐原文
        label.backgroundColor = UIColor.clearColor; // 无背景色块
        label.textColor = fg; // 底色亮度黑/白，见采样函数
        label.alpha = 1.0;
        label.opaque = NO;
        label.layer.cornerRadius = 0;
        label.layer.masksToBounds = NO;
        // 字号/悬挂缩进/排版高取分组统一算的结果（见上
        // 预计算）：同原文行高段同字号，不逐段缩小；
        // 折行排版高超段高时标签向下扩高吃行距空隙，
        // 擦除片仍按原文段框铺满不扩。
        CGFloat fontSize = [fontByIndex[@(i)] doubleValue];
        if (fontSize <= 0) {
            fontSize = round(frame.size.height * 0.80 * 2) / 2;
            fontSize = MAX(10.0, MIN(48.0, fontSize));
        }
        CGFloat headIndent = [headIndentByIndex[@(i)] doubleValue];
        CGFloat fitHeight = [fitHeightByIndex[@(i)] doubleValue];
        UIFont *font = [UIFont systemFontOfSize:fontSize
                                       weight:UIFontWeightRegular];
        label.font = font;
        if (headIndent > 0.5)
            label.attributedText = STTranslateDisplayText(
                translated, font, headIndent, fg);
        if (fitHeight > label.frame.size.height) {
            CGRect lf = label.frame;
            lf.size.height = fitHeight;
            label.frame = lf;
        }
        // 擦除片必须按原文段宽铺满（frame 已外扩 2pt 并像素
        // 对齐）：译文常比原文短，若按译文实际排版宽收窄
        // 贴片，原文尾部笔画会露在译文右侧残留、视觉很烂
        // （真机实证）。同行左右两栏被并成一段拖长色带的
        // 问题由守护端按大间隙拆栏解决，段框本就紧贴原文，
        // 此处不再收窄；标签同框，点按/选中范围与原文一致。
        // 擦除片插到最底层，后段擦除片不盖前段译文字。
        UIView *erase = STTranslateEraseView(frame, bg);
        [overlay insertSubview:erase atIndex:0];
        // 存原文/译文供点按切换（初始显示译文）。
        objc_setAssociatedObject(label, &STTranslateOriginalKey,
                                 seg[@"t"] ?: @"",
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(label, &STTranslateTranslatedKey,
                                 translated,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(label,
                                 &STTranslateShowingOriginalKey, @NO,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(label, &STTranslateEraseViewKey,
                                 erase,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(label, &STTranslateTextColorKey,
                                 fg ?: UIColor.labelColor,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(label, &STTranslateHeadIndentKey,
                                 @(headIndent),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // 点按切换原文/译文；长按进入点选模式，之后逐个
        // 点段加/减选不连续复制。短点冒泡到覆盖层（不关闭）。
        label.userInteractionEnabled = YES;
        [label addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self
                    action:@selector(translateLabelTapped:)]];
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(translateLabelLongPressed:)];
        longPress.name = @"stTranslateLongPress"; // 与拦截 pan 并行，滑选不被吞
        longPress.minimumPressDuration = 0.35; // 静止长按单段也灵敏触发
        longPress.allowableMovement = 30; // 识别前容差，手指微动不误判失败
        [label addGestureRecognizer:longPress];
        [overlay addSubview:label];
    }
    // 关闭键（右上，红色醒目底）；只此键关闭覆盖层。红底
    // 白✕加白描边与阴影，浅底、深底、红色背景上都一眼
    // 可见，免全屏翻译时找不到退出入口。
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.tag = 9112;
    close.accessibilityLabel = @"关闭";
    CGFloat top = _sessionRotation != 0
        ? 12 : MAX(_window.safeAreaInsets.top, 12);
    close.frame = CGRectMake(overlayBounds.size.width - 52, top, 40, 40);
    close.backgroundColor = UIColor.systemRedColor;
    close.tintColor = UIColor.whiteColor;
    close.layer.cornerRadius = 20;
    close.layer.borderWidth = 2;
    close.layer.borderColor = UIColor.whiteColor.CGColor;
    close.layer.shadowColor = UIColor.blackColor.CGColor;
    close.layer.shadowOpacity = 0.35;
    close.layer.shadowRadius = 6;
    close.layer.shadowOffset = CGSizeMake(0, 2);
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor
                forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor
                forState:UIControlStateHighlighted];
    close.titleLabel.font = [UIFont systemFontOfSize:20
                                               weight:UIFontWeightBold];
    [close addTarget:self action:@selector(hideTranslateOverlay)
        forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:close];
    // 翻译中加载圈：紧贴关闭键左侧（layoutTranslateChrome
    // 落位、随观看者方向转），识别/翻译等待期一直转，
    // 免 toast 淡掉后看不出还在翻译。显隐跟 _ocrInFlight
    // 走：等待层创建时为 YES 显示转圈，结果层重建前已清
    // NO 自动隐藏，失败/取消整层撤掉不残留。系统底色圆底
    // +阴影，深浅/彩色背景上都看得见；不收触摸，点按/
    // 滑动照常落覆盖层拦截。
    UIView *loading = [[UIView alloc] initWithFrame:CGRectZero];
    loading.tag = 9133;
    loading.userInteractionEnabled = NO;
    loading.backgroundColor =
        [UIColor.systemBackgroundColor colorWithAlphaComponent:0.94];
    loading.layer.cornerRadius = 20;
    loading.layer.shadowColor = UIColor.blackColor.CGColor;
    loading.layer.shadowOpacity = 0.25;
    loading.layer.shadowRadius = 6;
    loading.layer.shadowOffset = CGSizeMake(0, 2);
    loading.accessibilityLabel = @"翻译中";
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = UIColor.labelColor;
    spinner.hidesWhenStopped = YES;
    spinner.center = CGPointMake(20, 20);
    [loading addSubview:spinner];
    loading.hidden = !_ocrInFlight;
    if (_ocrInFlight) [spinner startAnimating];
    [overlay addSubview:loading];
    // 长按选中译文的复制键（默认隐藏）：固定右上关闭键左侧，
    // 不贴段浮动，免挡相邻段点选；始终清晰可点。
    UIButton *selCopy = [UIButton buttonWithType:UIButtonTypeSystem];
    selCopy.tag = 9106;
    selCopy.hidden = YES;
    [selCopy setTitle:@"复制" forState:UIControlStateNormal];
    selCopy.titleLabel.font = [UIFont systemFontOfSize:15
                                                weight:UIFontWeightSemibold];
    [selCopy setTitleColor:UIColor.whiteColor
                  forState:UIControlStateNormal];
    selCopy.backgroundColor = UIColor.systemBlueColor;
    selCopy.layer.cornerRadius = 20;
    selCopy.layer.shadowColor = UIColor.blackColor.CGColor;
    selCopy.layer.shadowOpacity = 0.25;
    selCopy.layer.shadowRadius = 6;
    selCopy.layer.shadowOffset = CGSizeMake(0, 2);
    [selCopy addTarget:self action:@selector(translateCopyTapped:)
      forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:selCopy];
    // 选中工具条（照 Clippa picker edit 条）：取消/全选/
    // 复制N段，默认隐藏，有选中才出现（showTranslateCopyButton
    // 更新标题并经 layoutTranslateChrome 落位底部/顶部）。
    // 系统底色胶囊+阴影，深浅模式自动；整条可拖过中线
    // 吸附顶/底，免挡要选的段。
    UIView *tools = [[UIView alloc] initWithFrame:CGRectZero];
    tools.tag = 9127;
    tools.hidden = YES;
    tools.backgroundColor =
        [UIColor.systemBackgroundColor colorWithAlphaComponent:0.94];
    tools.layer.cornerRadius = 26;
    tools.layer.cornerCurve = kCACornerCurveContinuous;
    tools.layer.shadowColor = UIColor.blackColor.CGColor;
    tools.layer.shadowOpacity = 0.22;
    tools.layer.shadowRadius = 12;
    tools.layer.shadowOffset = CGSizeMake(0, 4);
    NSArray<NSString *> *toolTitles = @[@"取消", @"全选", @"复制"];
    SEL toolSelectors[3] = {
        @selector(translateSelectionCancelTapped:),
        @selector(translateSelectAllTapped:),
        @selector(translateCopyTapped:)};
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = 9128 + i;
        [btn setTitle:toolTitles[i] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:16
                                                weight:i == 2
            ? UIFontWeightSemibold : UIFontWeightRegular];
        btn.titleLabel.adjustsFontSizeToFitWidth = YES;
        btn.titleLabel.minimumScaleFactor = 0.8;
        [btn setTitleColor:i == 2 ? UIColor.systemBlueColor
                                  : UIColor.labelColor
                  forState:UIControlStateNormal];
        [btn addTarget:self action:toolSelectors[i]
            forControlEvents:UIControlEventTouchUpInside];
        [tools addSubview:btn];
        if (i < 2) {
            UIView *divider = [[UIView alloc] initWithFrame:CGRectZero];
            divider.tag = 9131 + i;
            divider.backgroundColor = UIColor.separatorColor;
            divider.userInteractionEnabled = NO;
            [tools addSubview:divider];
        }
    }
    UIPanGestureRecognizer *toolsPan =
        [[UIPanGestureRecognizer alloc]
            initWithTarget:self
                    action:@selector(translateToolsPanned:)];
    toolsPan.name = @"stTranslateToolsPan";
    toolsPan.delegate = self;
    [tools addGestureRecognizer:toolsPan];
    [overlay addSubview:tools];
    [[self rootView] addSubview:overlay];
    _translateOverlayView = overlay;
    if (hadOverlay) {
        // 重建层继承原所属 App，切走由轮询销毁、不重新认主。
        [self stTranslateStartOwnerTrackingWithOwner:prevOwner];
    } else {
        [self stTranslateStartOwnerTrackingWithOwner:
            [self stFrontmostBundleID]];
    }
    [self layoutTranslateChrome]; // 关闭键按当前观看者方向落位
    [self refreshWindowVisibility];
}

// URL翻译入口：无框选会话直接全屏翻译当前画面。覆盖层已在
// 时再触发=关闭（同底部翻译 toggle）；框选/面板先干净退出
// （贴图保留），隐藏整窗抓屏免贴图/面板进识别图，状态栏
// 安全区裁切与底部全屏翻译一致，之后走同一覆盖层路径。
- (void)showFullscreenTranslate {
    if (![self prepareWindowForCurrentInterface]) return;
    // 覆盖层在场时再触发=关闭（toggle）。切走即销毁，
    // 不存在隐藏保留的旧译文，在新 App 触发直接译新画面。
    if (_translateOverlayView) {
        [self hideTranslateOverlay];
        return;
    }
    if (_ocrInFlight) return;
    [self dismissPanel];
    if (_cropView) [self exitCropAnimated:NO];
    // 同框选会话：读前台界面方向，竖屏内容横拿仍竖屏翻译，
    // 横屏游戏才横屏覆盖层；不看物理握持。
    UIInterfaceOrientation iface = _desiredInterfaceOrientation;
    BOOL contentLandscape =
        iface == UIInterfaceOrientationLandscapeLeft ||
        iface == UIInterfaceOrientationLandscapeRight;
    BOOL windowLandscape =
        _window.bounds.size.width > _window.bounds.size.height;
    BOOL rotated = contentLandscape && !windowLandscape;
    _sessionRotation = rotated ? STContentRotation(iface) : 0;
    _viewerRotation = _sessionRotation;
    _sessionBoundsSize = rotated
        ? CGSizeMake(_window.bounds.size.height,
                     _window.bounds.size.width)
        : _window.bounds.size;
    CGRect bounds = CGRectMake(0, 0, _sessionBoundsSize.width,
                               _sessionBoundsSize.height);
    CGRect rect = bounds;
    // 横屏不裁状态栏（同横屏会话口径）；竖屏避状态栏安全区。
    CGFloat topInset = rotated ? 0 : _window.safeAreaInsets.top;
    if (topInset > 0 && topInset < rect.size.height - 40) {
        rect.origin.y += topInset;
        rect.size.height -= topInset;
    }
    CGFloat rotation = _sessionRotation;
    _window.hidden = YES;
    [CATransaction flush];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(0.16 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        UIImage *shot = STNormalizedContentImage(STCaptureScreenNowForKind(STHideStatusBarKindScreenshot),
                                                 bounds.size, rotation);
        UIImage *crop = shot.CGImage
            ? STCropImage(shot, rect, bounds.size) : nil;
        if (!crop || STImageIsMostlyBlack(crop)) {
            [strong refreshWindowVisibility];
            [strong showToast:@"无法获取当前画面"];
            return;
        }
        [strong runFullscreenTranslate:crop inRect:rect];
    });
}

- (void)runFullscreenTranslate:(UIImage *)image inRect:(CGRect)rect {
    if (_translateOverlayView) {
        // 再点翻译消失（toggle）。切走即销毁，无隐藏旧层。
        [self hideTranslateOverlay];
        return;
    }
    if (!image.CGImage) { [self showToast:@"图片无效，无法翻译"]; return; }
    if (_ocrInFlight) return;
    if (STTranslateServiceValue() == STTranslateServiceOff) {
        [self showToast:@"翻译服务未开启，请在设置→翻译服务开启"];
        return;
    }
    STDiagLog(@"runFullscreenTranslate tap");
    _ocrInFlight = YES;
    NSUInteger generation = ++_ocrGeneration;
    // 识别/翻译等待期先上整屏拦截层（右上关闭键+其旁
    // 翻译中加载圈一直转）：
    // 这段时间滑动/点按也不穿透下层 App，免页面滚走后
    // 译文段与原文错位；点关闭取消本次翻译。结果回来
    // showTranslateOverlaySegments 会整层重建为译文段。
    [self showTranslateOverlaySegments:@[] translations:@[]
                                 image:nil inRect:rect];
    [self showToast:@"翻译中…"];
    __weak typeof(self) weakSelf = self;
    STOCRRecognizeBoxes(image, ^(NSArray<NSDictionary *> *segments,
                                 NSString *message) {
        STSnapManager *strong = weakSelf;
        if (!strong || generation != strong->_ocrGeneration) return;
        NSMutableArray<NSDictionary *> *todo = [NSMutableArray array];
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        // 整页全部段都传给整页翻译判定分组（见
        // STTranslatePageInPlace）：自动中英混排只送非中文
        // 段译简中、中文段原样保留，贴回时译文与原文相同
        // 的段不盖贴片、不动原文呈现。
        NSMutableArray<NSString *> *allTexts = [NSMutableArray array];
        NSMutableArray<NSNumber *> *todoIndices = [NSMutableArray array];
        for (NSUInteger i = 0; i < segments.count; i++) {
            NSString *text = segments[i][@"t"] ?: @"";
            [allTexts addObject:text];
            if (!STSegmentNeedsTranslate(text)) continue;
            [todo addObject:segments[i]];
            [texts addObject:text];
            [todoIndices addObject:@(i)];
        }
        if (!todo.count) {
            strong->_ocrInFlight = NO;
            // 等待期已滑后台/切走：关译文且不把提示带到别的 App。
            BOOL ownerLeft = [strong stTranslateOwnerLeft];
            [strong hideTranslateOverlay]; // 撤等待期拦截层
            if (!ownerLeft)
                [strong showToast:segments.count
                    ? @"屏幕文字已是目标语言，无需翻译"
                    : (message.length ? message
                        : @"屏幕文字已是目标语言，无需翻译")];
            return;
        }
        NSString *joined = [allTexts componentsJoinedByString:@"\n"];
        if (STTranslateServiceValue() == STTranslateServiceSystem) {
            // 全屏翻译选系统翻译：系统弹窗不回传译文、贴不
            // 回原文位置（夕熙：这样就无法贴译文），不弹弹窗，
            // 自动换能回传译文的服务原位覆盖（原生→DeepL→
            // 有道免API→Google→百度/有道兜底链，见
            // STTranslateTextInPlace），
            // 设置里选的服务不改；选区翻译/OCR 卡片选系统
            // 翻译仍直接弹系统弹窗，不受影响。等待层/加载圈/
            // 关闭键/滑后台关译文口径与其它服务完全一致，
            // 兜底换服务的原因照常随 error toast 明说。
            [strong showToast:@"Apple Translate（弹窗）无法原位贴译文，已走 Apple Translate（原生）翻译中…"];
        }
        // 整页一次请求：全部段段间换行分隔送入，译文按段
        // 标记拆回、与全部段等行数，再抽需译段贴回；行数
        // 对不上才逐段补译需译段（慢但不错位）。
        STTranslateTextInPlace(joined, ^(NSString *result, NSString *error) {
            STSnapManager *strong2 = weakSelf;
            if (!strong2 || generation != strong2->_ocrGeneration) return;
            NSArray<NSString *> *allLines = result.length
                ? [result componentsSeparatedByString:@"\n"] : @[];
            NSArray<NSString *> *lines = nil;
            if (allLines.count == segments.count) {
                NSMutableArray<NSString *> *picked =
                    [NSMutableArray arrayWithCapacity:todo.count];
                for (NSNumber *idx in todoIndices)
                    [picked addObject:allLines[idx.unsignedIntegerValue]];
                lines = picked;
            }
            if (lines.count == todo.count) {
                strong2->_ocrInFlight = NO;
                if ([strong2 stTranslateOwnerLeft]) {
                    // 等待期已滑后台/切走（轮询还没来得及关）：
                    // 直接关译文，不把译文/提示带到别的 App。
                    [strong2 hideTranslateOverlay];
                    return;
                }
                // 整页译文与原文全同（整页已是目标语言）：
                // 不上空白覆盖层，明说无需翻译。
                BOOL anyDifferent = NO;
                NSCharacterSet *ws =
                    NSCharacterSet.whitespaceCharacterSet;
                for (NSUInteger i = 0; i < lines.count; i++) {
                    if (![[lines[i]
                            stringByTrimmingCharactersInSet:ws]
                            isEqualToString:[texts[i]
                                stringByTrimmingCharactersInSet:ws]]) {
                        anyDifferent = YES;
                        break;
                    }
                }
                if (!anyDifferent) {
                    [strong2 hideTranslateOverlay];
                    [strong2 showToast:error.length
                        ? error
                        : @"屏幕文字已是目标语言，无需翻译"];
                    return;
                }
                if (error.length)
                    [strong2 showToast:error];
                [strong2 showTranslateOverlaySegments:todo
                    translations:lines image:image inRect:rect];
                return;
            }
            if (!result.length) {
                // 整页全失败：STTranslateTextInPlace 内已整页
                // 请求+标记丢失段补译过，再逐段重跑同一条链
                // 只会重复超时
                // （旧逻辑几十段串行重跑、全屏永远翻不完）。
                // 直接撤等待层并把原因报出来，不静默留原文。
                strong2->_ocrInFlight = NO;
                BOOL ownerLeft = [strong2 stTranslateOwnerLeft];
                [strong2 hideTranslateOverlay]; // 撤等待期拦截层
                if (!ownerLeft)
                    [strong2 showToast:
                        error.length ? error : @"翻译失败"];
                return;
            }
            // 逐段补译：串行递归，单段失败留原文不挡其余。
            NSMutableArray<NSString *> *out =
                [texts mutableCopy];
            __block NSUInteger idx = 0;
            __block NSUInteger segSucceeded = 0;
            __block NSString *segError = error;
            __block void (^next)(void) = nil;
            void (^step)(void) = ^{
                __attribute__((objc_precise_lifetime)) void (^keepAlive)(void) = next;
                (void)keepAlive;
                STSnapManager *s = weakSelf;
                if (!s || generation != s->_ocrGeneration) {
                    next = nil;
                    return;
                }
                if (idx >= texts.count) {
                    s->_ocrInFlight = NO;
                    if ([s stTranslateOwnerLeft]) {
                        [s hideTranslateOverlay]; // 已切走不带译文过去
                    } else if (!segSucceeded) {
                        [s hideTranslateOverlay];
                        [s showToast:
                            segError.length ? segError
                                : @"翻译失败"];
                    } else {
                        if (segError.length)
                            [s showToast:segError];
                        [s showTranslateOverlaySegments:todo
                            translations:out image:image inRect:rect];
                    }
                    next = nil;
                    return;
                }
                NSUInteger cur = idx++;
                STTranslateTextInPlace(texts[cur],
                    ^(NSString *one, NSString *oneError) {
                    if (one.length) {
                        out[cur] = one;
                        segSucceeded++;
                    }
                    if (!segError.length && oneError.length)
                        segError = oneError;
                    if (next) next();
                });
            };
            next = step;
            step();
        });
    });
}

// OCR 文字标注：普通数字（至少 2 位，含小数/千分位/百分号，如
// 3.14、1,234、12%）标系统蓝+下划线，点按复制该数字；单字数字
// 不标免得满屏蓝。链接/手机号里的数字不抢标注，仍走系统检测
// （点开 Safari/拨号确认）。长按选字复制不受影响。
- (NSAttributedString *)stOCRAttributedText:(NSString *)text {
    return [self stOCRAttributedText:text chipsMode:0];
}

// chipsMode=选择模式同口径：1 逐行每行一块更白背景、
// 2 逐词每个未选中词/标点一块（照 HammerIt 逐词图），
// 行距拉开让块间露出文本区叠底成分隔缝；逐词空格不涂
// 底、相邻词再加真实字距物理隔开（中文/符号无空格也
// 分得清），逐行整行涂底含行内空格、不加字距免排版
// 漂移；选中行/词随后由同款蓝块覆盖。0 整段无块。
- (NSAttributedString *)stOCRAttributedText:(NSString *)text
                                 chipsMode:(NSInteger)chipsMode {
    CGFloat fontSize = [self stOCRFontSize];
    // 基础标注单条缓存（文本+模式+字号）：旧版滑选每步都
    // 重跑分词/链接检测/数字正则/逐字扫描重建整段标注，
    // 长文本选字明显跟不上手指（HammerIt 逐词是 cell 切换
    // 态、无整段重排）。同文本只建一次，选中涂色走增量。
    static NSString *baseCacheText;
    static NSInteger baseCacheMode = -1;
    static CGFloat baseCacheFont = 0;
    static NSAttributedString *baseCacheAttr;
    if (baseCacheAttr && baseCacheMode == chipsMode &&
        baseCacheFont == fontSize &&
        [baseCacheText isEqualToString:text ?: @""])
        return baseCacheAttr;
    NSMutableDictionary *baseAttrs = [@{
        NSFontAttributeName: [UIFont systemFontOfSize:fontSize],
        NSForegroundColorAttributeName: UIColor.labelColor,
    } mutableCopy];
    if (chipsMode == 1 || chipsMode == 2) {
        NSMutableParagraphStyle *style =
            [[NSMutableParagraphStyle alloc] init];
        style.lineSpacing = fontSize * 0.45; // 行/词块行间分隔
        baseAttrs[NSParagraphStyleAttributeName] = style;
    }
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc]
        initWithString:text ?: @"" attributes:baseAttrs];
    if (!text.length) return attr;
    if (chipsMode == 1) {
        // 逐行背景（夕熙定同逐词白块）：按逻辑行整行一块，
        // 范围与逐行点选单元一致（去首尾空白，空行不涂），
        // 值带行序号防相邻行同色属性段合并成一整片；折行
        // 的续行片段由绘制层逐片段各画一块。行内空格在
        // 范围内一并涂底（整行一块），不加 kern。
        UIColor *chipColor = STOCRWordChipColor();
        NSCharacterSet *ws =
            NSCharacterSet.whitespaceAndNewlineCharacterSet;
        NSUInteger lineIndex = 0;
        NSUInteger idx = 0;
        while (idx < text.length) {
            NSRange line = [text lineRangeForRange:
                NSMakeRange(idx, 0)];
            NSRange unit = line;
            while (unit.length && [ws characterIsMember:
                       [text characterAtIndex:unit.location]]) {
                unit.location++;
                unit.length--;
            }
            while (unit.length && [ws characterIsMember:
                       [text characterAtIndex:
                           NSMaxRange(unit) - 1]])
                unit.length--;
            if (unit.length) {
                lineIndex++;
                [attr addAttribute:STOCRWordChipAttributeName
                             value:@[chipColor, @(lineIndex)]
                             range:unit];
            }
            NSUInteger next = NSMaxRange(line);
            if (next <= idx) break;
            idx = next;
        }
    }
    if (chipsMode == 2) {
        // 分词范围按文本缓存：滑选每移动一格都重建标注，
        // 每回重跑 tagger 长文本会卡；同文本只分一次。
        static NSString *chipCacheText;
        static NSArray<NSValue *> *chipCacheRanges;
        NSArray<NSValue *> *chipRanges = nil;
        if ([chipCacheText isEqualToString:text])
            chipRanges = chipCacheRanges;
        if (!chipRanges) {
            NSLinguisticTagger *tagger = [[NSLinguisticTagger alloc]
                initWithTagSchemes:@[NSLinguisticTagSchemeTokenType]
                           options:0];
            tagger.string = text;
            NSMutableArray<NSValue *> *all = [NSMutableArray array];
            // 只省略空白（空格留作词块间隔），标点单独成块
            // 与逐词点选口径一致（图里 ; , : 也各一块）。
            [tagger enumerateTagsInRange:NSMakeRange(0, text.length)
                                    unit:NSLinguisticTaggerUnitWord
                                  scheme:NSLinguisticTagSchemeTokenType
                                 options:NSLinguisticTaggerOmitWhitespace
                              usingBlock:^(NSLinguisticTag tag,
                                           NSRange tokenRange,
                                           BOOL *stop) {
                if (tokenRange.length)
                    [all addObject:[NSValue valueWithRange:tokenRange]];
            }];
            chipRanges = [all copy];
            chipCacheText = [text copy];
            chipCacheRanges = chipRanges;
        }
        UIColor *chipColor = STOCRWordChipColor();
        // 词间间隔随字号走：原 15 号约 7.5pt、扣内边距只剩
        // 约 3.5pt 缝，白块落在白色页毛玻璃上缝与块同色、
        // 真机看着连片。拉大到 15 号约 11pt，扣各扩 2pt
        // 内边距仍留约 7pt 空白缝，每词独立一块一眼分得清。
        CGFloat chipGap = MAX(10.0, fontSize * 0.75);
        NSUInteger chipIndex = 0;
        for (NSValue *v in chipRanges) {
            chipIndex++;
            NSRange token = v.rangeValue;
            if (!token.length || NSMaxRange(token) > text.length)
                continue;
            // 值带词序号：相邻词同色同对象会被属性段合并成
            // 一整段绘制、多词共用一块（见绘制处注释）。空格
            // 不在 token 范围内，不涂背景（空格无法选中）。
            [attr addAttribute:STOCRWordChipAttributeName
                         value:@[chipColor, @(chipIndex)]
                         range:token];
            // 词尾加 kern 把下一个词推开：原文无空格（中文、
            // dawd=当前温度 这类）也真实隔开；已有空格时少加
            // 一点免英文词距过宽；行尾/文末不加免撑宽折行。
            NSUInteger after = NSMaxRange(token);
            if (after >= text.length) continue;
            unichar next = [text characterAtIndex:after];
            if (next == '\n' || next == '\r') continue;
            // 有空格时空格本身约 0.25 字号宽，kern 只补到与
            // 无空格同等总间隔，免英文词距忽宽忽窄。
            CGFloat kern = (next == ' ' || next == '\t')
                ? MAX(0.0, chipGap - fontSize * 0.25) : chipGap;
            NSRange lastChar = [text
                rangeOfComposedCharacterSequenceAtIndex:after - 1];
            if (lastChar.location != NSNotFound && lastChar.length &&
                NSMaxRange(lastChar) <= text.length)
                [attr addAttribute:NSKernAttributeName
                             value:@(kern) range:lastChar];
        }
    }
    // 先圈出链接/手机号范围，数字标注避开它们。
    NSMutableArray<NSValue *> *reserved = [NSMutableArray array];
    NSDataDetector *detector = [NSDataDetector
        dataDetectorWithTypes:NSTextCheckingTypeLink | NSTextCheckingTypePhoneNumber
                        error:nil];
    [detector enumerateMatchesInString:text options:0
                                 range:NSMakeRange(0, text.length)
                            usingBlock:^(NSTextCheckingResult *m,
                                         NSMatchingFlags flags, BOOL *stop) {
        [reserved addObject:[NSValue valueWithRange:m.range]];
        // 链接/手机号也自己标注（系统检测对 attributedText 不可靠，
        // 还可能冲掉 stnum 自定义链接）；点按由 delegate 先关会话再跳转。
        NSURL *url = m.URL;
        if (!url && m.phoneNumber.length) {
            NSString *digits = [[m.phoneNumber componentsSeparatedByCharactersInSet:
                [[NSCharacterSet characterSetWithCharactersInString:@"+0123456789"]
                    invertedSet]] componentsJoinedByString:@""];
            if (digits.length)
                url = [NSURL URLWithString:[@"tel:" stringByAppendingString:digits]];
        }
        if (url) [attr addAttributes:@{
            NSLinkAttributeName: url,
            NSForegroundColorAttributeName: UIColor.systemBlueColor,
            NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
        } range:m.range];
    }];
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"\\d+(?:[.,]\\d+)*%?"
                             options:0 error:nil];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    NSCharacterSet *urlSafe = [NSCharacterSet
        characterSetWithCharactersInString:
            @"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.,-"];
    [regex enumerateMatchesInString:text options:0
                              range:NSMakeRange(0, text.length)
                         usingBlock:^(NSTextCheckingResult *m,
                                      NSMatchingFlags flags, BOOL *stop) {
        NSString *num = [text substringWithRange:m.range];
        NSUInteger digitCount = 0;
        for (NSUInteger i = 0; i < num.length; i++)
            if ([digits characterIsMember:[num characterAtIndex:i]]) digitCount++;
        if (digitCount < 2) return; // 单字数字不标
        for (NSValue *v in reserved)
            if (NSIntersectionRange(v.rangeValue, m.range).length) return;
        NSString *encoded = [num stringByAddingPercentEncodingWithAllowedCharacters:urlSafe];
        NSURL *url = [NSURL URLWithString:
            [@"stnum://" stringByAppendingString:encoded ?: num]];
        if (!url) return;
        [attr addAttributes:@{
            NSLinkAttributeName: url,
            NSForegroundColorAttributeName: UIColor.systemBlueColor,
            NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
        } range:m.range];
    }];
    // 空格不带下划线（夕熙定）：电话/链接检测范围常含空格
    // （如 21,2025 01 : 40），整段标注会把空格也划上；
    // 逐个空白字符摘掉下划线样式/颜色，只划实字。逐词
    // 词尾 kern 间隔拖出的下划线尾巴在 LayoutManager
    // drawUnderline 里另行裁掉（kern 属前一字 advance，
    // 改空格属性拦不住）。
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c == ' ' || c == '\t' || c == 0x00A0) {
            [attr removeAttribute:NSUnderlineStyleAttributeName
                            range:NSMakeRange(i, 1)];
            [attr removeAttribute:NSUnderlineColorAttributeName
                            range:NSMakeRange(i, 1)];
        }
    }
    NSAttributedString *result = [attr copy];
    baseCacheText = [text copy];
    baseCacheMode = chipsMode;
    baseCacheFont = fontSize;
    baseCacheAttr = result;
    return result;
}

// OCR 卡片选择模式切换（参考视频工具键切粒度）：整段=长按自由选字
// （原样，链接/数字点按照常）；逐行=点/滑行多选；逐词=点/滑词多选
// （HammerIt 式系统分词：中文按词、英文/数字整词、符号单独）。逐行/逐词可点选多个不连续单元，
// 选中蓝色背景+白字，顶部预览栏复制键一起复制（同整段长按
// 选字共用，不浮在文本上挡下一行）；再点已选单元减选，点空白处取消全部。
// 模式存偏好下次记住。
- (NSInteger)stOCRSelectMode {
    STSyncPreferences();
    NSNumber *stored = CFBridgingRelease(CFPreferencesCopyAppValue(
        CFSTR("STOCRSelectMode"), ST_DOMAIN));
    NSInteger mode = [stored isKindOfClass:[NSNumber class]]
        ? stored.integerValue : 0;
    return MIN(2, MAX(0, mode));
}

// 逐行/逐词已选范围数组（按文本顺序）；兼容旧单 NSValue 存法。
- (NSArray<NSValue *> *)stOCRHighlightRangesForTextView:(UITextView *)tv {
    id stored = objc_getAssociatedObject(tv, &STOCRHighlightRangeKey);
    if ([stored isKindOfClass:[NSArray class]]) return stored;
    if ([stored isKindOfClass:[NSValue class]]) return @[stored];
    return @[];
}

// OCR 卡片查找：复制键的 superview 是顶部预览栏（tag 9109），
// 不再是卡片本身，统一向上找到卡片（tag 9001）。
- (UIView *)stOCRCardForView:(UIView *)view {
    UIView *v = view;
    while (v && v.tag != 9001) v = v.superview;
    return v ?: view.superview;
}

// OCR 卡片排版（夕熙定新顺序）：选中预览置顶（把手下方），
// 标题行改到模式分段（整段/逐行/逐词）上方，文本区在
// 分段下方。标题行未翻译时为复制原文/翻译/复制选中；
// 点翻译回填译文后不保留复制原文独立键：看原文/看译文
// 切换键在前，单个复制键紧跟其右边跟当前显示走（看译文
// 时复制译文、看原文时复制原文），其后才是复制选中（夕熙定）。
// 标题行整行仍可上下拉卡片（本地兜底拖动手势收触范围
// 同步到标题行新位置，见 shouldReceiveTouch；宿主真 sheet
// 系统拖动）。复制选中只在有选中文字时出现、看原文/复制
// 译文只在已有译文时出现，没出现的键不占位；字号组
// （小A—滑杆—大A）紧跟图标右侧吃满剩余宽度，键少滑杆
// 长、键多滑杆短。
- (void)stOCRLayoutToolbarInCard:(UIView *)card {
    CGFloat cardW = card.bounds.size.width;
    CGFloat cardH = card.bounds.size.height;
    UIView *bar = [card viewWithTag:9109];
    if (!bar) return;
    UIButton *selCopy = (UIButton *)[card viewWithTag:9105];
    BOOL showCopy = [selCopy isKindOfClass:[UIButton class]] &&
                    !selCopy.hidden;
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    UITextView *preview = (UITextView *)[bar viewWithTag:9113];
    // 布局签名缓存：滑选/拖把手每步都调到这里，旧版每步
    // boundingRect 量预览+十几次 viewWithTag 全树扫描+全量
    // 设 frame。拖动中预览高冻结、键显隐不变时签名不变，
    // 直接返回；松手/展开/字号/卡高/键显隐变化签名必变。
    {
        BOOL frozen = [tv isKindOfClass:[UITextView class]] &&
            (objc_getAssociatedObject(tv, &STOCRDragSelectKey) ||
             objc_getAssociatedObject(tv, &STOCRPreviewLayoutTimerKey));
        BOOL expandedSig = showCopy &&
            [objc_getAssociatedObject(bar,
                &STOCRPreviewExpandedKey) boolValue];
        NSString *sig = [NSString stringWithFormat:
            @"%.0fx%.0f|%d%d%d%d|%d|%.0f|%@",
            cardW, cardH, (int)showCopy,
            (int)[card viewWithTag:9102].hidden,
            (int)[card viewWithTag:9107].hidden,
            (int)[card viewWithTag:9108].hidden,
            (int)expandedSig,
            [tv isKindOfClass:[UITextView class]] && tv.font
                ? tv.font.pointSize : 0,
            frozen
                ? [NSString stringWithFormat:@"frozen%.0f",
                      bar.bounds.size.height]
                : [NSString stringWithFormat:@"%lu-%lu",
                      (unsigned long)preview.text.length,
                      (unsigned long)preview.text.hash]];
        if ([sig isEqualToString:objc_getAssociatedObject(card,
                &STOCRToolbarLayoutSigKey)])
            return;
        objc_setAssociatedObject(card, &STOCRToolbarLayoutSigKey, sig,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // 选中预览置顶展示（照 HammerIt：把手下方常驻预览框，
    // 无选中显示「选中文字在此处预览」占位，有选中实时显示
    // 将要复制的全部文字）。预览高度自适应选中文本：字号跟
    // 正文自定义字号同步，按实际排版行数算高，选中少就矮、
    // 省下的高度全给正文区；选中多到上限才在框内滚动。
    // 上限随卡片高度走（卡高 30%：默认低档约占屏 15%，
    // 拉到 90% 档约占屏 27%），点按展开上限放宽到约卡高
    // 55% 看更多，再点收回；标题行/模式切换/文本区随预览
    // 高低同步移位，不遮正文。无选中复位展开态。
    BOOL expanded = showCopy &&
        [objc_getAssociatedObject(bar, &STOCRPreviewExpandedKey) boolValue];
    if (!showCopy)
        objc_setAssociatedObject(bar, &STOCRPreviewExpandedKey, @NO,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat barW = MAX(0, cardW - 24);
    CGFloat previewW = MAX(40, barW); // 预览整宽
    UIFont *previewFont = [tv isKindOfClass:[UITextView class]] && tv.font
        ? tv.font : [UIFont systemFontOfSize:[self stOCRFontSize]];
    if ([preview isKindOfClass:[UITextView class]] &&
        preview.font.pointSize != previewFont.pointSize)
        preview.font = previewFont;
    CGFloat minBarH = MAX(42, ceil(previewFont.lineHeight) + 16);
    // 上限同时给正文区留底（预览顶距 16 + 预览下标题行
    // 56 + 分段行 40 + 底部边距 16 + 正文至少约 80）。
    CGFloat fitCap = MAX(minBarH, cardH - 208);
    CGFloat normalCap = MIN(fitCap, MAX(minBarH, cardH * 0.30));
    CGFloat expandedCap = MIN(fitCap, MAX(normalCap, cardH * 0.55));
    CGFloat cap = expanded ? expandedCap : normalCap;
    NSString *previewText = [preview isKindOfClass:[UITextView class]]
        ? preview.text : @"";
    CGFloat neededH = minBarH;
    if (previewText.length) {
        CGRect textRect = [previewText
            boundingRectWithSize:CGSizeMake(MAX(20, previewW - 20), cap)
                         options:NSStringDrawingUsesLineFragmentOrigin |
                                 NSStringDrawingUsesFontLeading
                      attributes:@{NSFontAttributeName: previewFont}
                         context:nil];
        neededH = ceil(CGRectGetHeight(textRect)) + 16;
    }
    CGFloat barH = MIN(cap, MAX(minBarH, neededH));
    // 滑选/整段拖把手期间冻结预览高度：预览变高会把标题行/
    // 正文区往下推，手指下的行/词/选区把手跟着变，范围会
    // 来回跳；拖动中预览先在原高度内滚动，逐行/逐词松手
    // （stOCRDragSelectEnd）、整段选区稳定且手指离开
    // （stOCRSchedulePreviewLayoutForTextView 防抖定时器）
    // 后再动画自适应。
    if ([tv isKindOfClass:[UITextView class]] &&
        (objc_getAssociatedObject(tv, &STOCRDragSelectKey) ||
         objc_getAssociatedObject(tv, &STOCRPreviewLayoutTimerKey)) &&
        bar.bounds.size.height > 0)
        barH = MIN(fitCap, MAX(minBarH, bar.bounds.size.height));
    bar.frame = CGRectMake(12, 16, barW, barH);
    bar.hidden = NO;
    // 预览框占满顶部栏整宽：保留换行原样显示，内容超出
    // 自适应上限才滚动，点按展开/收回。预览恒可内滚，不按
    // 估算高度关滚动：neededH 是 boundingRect 估算，实际
    // 排版常比估算高一点，关滚动时末行被裁掉又滚不出来，
    // 拖动还被 sheet 拖档抢走。内容放得下时只橡皮筋回弹。
    if ([preview isKindOfClass:[UITextView class]]) {
        preview.frame = CGRectMake(0, 0, previewW, barH);
        preview.scrollEnabled = YES;
        preview.alwaysBounceVertical = YES;
    }
    // 选中预览灰叠层与预览框同 frame 同步
    // （展开/收回/字号变化都走这里）。
    UIView *previewGray = [bar viewWithTag:9141];
    if (previewGray)
        previewGray.frame = CGRectMake(0, 0, previewW, barH);
    // 标题行在预览下方、模式分段上方（整行可上下拉卡片）。
    CGFloat titleY = CGRectGetMaxY(bar.frame) + 8;
    CGFloat iconX = 12;
    // 图标键与注释成对排位，隐藏的键连注释一起不占位。
    // 已有译文（看原文键已亮出）时换序：看原文/看译文在前，
    // 复制键（原翻译键 tag 9102）紧跟其右边跟当前显示走，
    // 复制选中再往后；复制原文独立键（9107）隐藏不占位。
    // 未翻译时复制原文/翻译在原位、看原文键隐藏。
    UIView *toggleIcon = [card viewWithTag:9108];
    BOOL hasTranslated = toggleIcon && !toggleIcon.hidden;
    NSArray<NSArray<NSNumber *> *> *titleIcons = hasTranslated ? @[
        @[@9108, @9123], // 看原文/看译文
        @[@9102, @9122], // 复制所见（译文/原文随显示）
        @[@9105, @9140], // 复制选中（有选中才出现）
        @[@9107, @9121], // 复制原文独立键（已翻译时隐藏）
    ] : @[
        @[@9107, @9121], // 复制原文
        @[@9102, @9122], // 翻译
        @[@9105, @9140], // 复制选中（有选中才出现）
        @[@9108, @9123], // 看原文/看译文（未翻译时隐藏）
    ];
    for (NSArray<NSNumber *> *pair in titleIcons) {
        UIView *icon = [card viewWithTag:pair[0].integerValue];
        if (!icon) continue;
        UIView *caption = [card viewWithTag:pair[1].integerValue];
        if (caption) caption.hidden = icon.hidden;
        if (icon.hidden) continue;
        icon.frame = CGRectMake(iconX, titleY, 42, 34);
        if (caption)
            caption.frame = CGRectMake(iconX - 2, titleY + 34, 46, 12);
        iconX += 46;
    }
    CGFloat left = iconX + 2;
    CGFloat right = cardW - 12; // 无关闭键，滑杆吃满右缘
    CGFloat groupW = MAX(0, right - left);
    CGFloat aW = groupW < 110 ? 20 : (cardW < 360 ? 22 : 26);
    CGFloat x = left;
    CGFloat sliderW = MAX(20, groupW - aW * 2);
    UIButton *smallA = (UIButton *)[card viewWithTag:9110];
    UISlider *slider = (UISlider *)[card viewWithTag:9103];
    UIButton *bigA = (UIButton *)[card viewWithTag:9111];
    if ([smallA isKindOfClass:[UIButton class]])
        smallA.frame = CGRectMake(x, titleY, aW, 34);
    if ([slider isKindOfClass:[UISlider class]])
        slider.frame = CGRectMake(x + aW, titleY + 2, sliderW, 34);
    if ([bigA isKindOfClass:[UIButton class]])
        bigA.frame = CGRectMake(x + aW + sliderW, titleY, aW, 34);
    UIView *sliderCaption = [card viewWithTag:9126];
    if (sliderCaption)
        sliderCaption.frame =
            CGRectMake(x + aW, titleY + 34, sliderW, 12);
    UIView *modeSeg = [card viewWithTag:9104];
    CGFloat segY = titleY + 52;
    if (modeSeg)
        modeSeg.frame = CGRectMake(16, segY, cardW - 32, 32);
    if ([tv isKindOfClass:[UITextView class]]) {
        CGFloat tvY = segY + 40;
        tv.frame = CGRectMake(16, tvY, cardW - 32,
            MAX(30, cardH - 16 - tvY));
    }
    // 原文/译文正文区灰叠层与正文框同 frame 同步。
    UIView *bodyGray = [card viewWithTag:9142];
    if (bodyGray && [tv isKindOfClass:[UITextView class]])
        bodyGray.frame = tv.frame;
}

// 复制选中键（tag 9105，标题行复制所见键右边，与整段长按选字共用）：
// 逐行/逐词多选时注释「复制N行/N词」，无选中隐藏不占位。
// 不再浮贴选中行——浮键会盖住下一行，选完第一行点不到第二行。
// 选中文字预览：卡片顶部可滚动文本框实时显示将要复制的
// 全部内容（逐行/逐词多选与整段长按选字共用同一拼接结果，
// 预览即复制所得）；保留换行原样，拖动滚动/点按展开看全，
// 不再两行截断。内容变化时滚回顶部。
- (void)stOCRUpdateSelectionPreviewForTextView:(UITextView *)tv {
    UIView *card = tv.superview;
    UITextView *preview = (UITextView *)[card viewWithTag:9113];
    if (![preview isKindOfClass:[UITextView class]]) return;
    NSString *joined = [self stOCRJoinedSelectionTextForTextView:tv];
    // 无选中照 HammerIt 显示占位「选中文字在此处预览」（灰字），
    // 有选中显示将要复制的全部文字（正文色）。
    NSString *shown = joined.length ? joined : @"选中文字在此处预览";
    // 预览字号跟正文自定义字号同步，高度在布局时按此字号
    // 与选中文本实际行数自适应。
    if (tv.font && preview.font.pointSize != tv.font.pointSize)
        preview.font = tv.font;
    if (![preview.text isEqualToString:shown]) {
        // 换文前先开滚动，免得关滚动状态下 contentSize 按
        // 旧框高算、换完滚不动；布局里亦恒开（见上）。
        preview.scrollEnabled = YES;
        preview.text = shown;
        preview.contentOffset = CGPointZero;
        if (joined.length) {
            // 选中超出预览框时闪一下滚动条，提示框内可上下滚。
            dispatch_async(dispatch_get_main_queue(), ^{
                if (preview.window &&
                    preview.contentSize.height >
                        preview.bounds.size.height + 1)
                    [preview flashScrollIndicators];
            });
        }
    }
    preview.textColor = joined.length ? UIColor.labelColor
                                      : UIColor.secondaryLabelColor;
    preview.accessibilityLabel = joined.length
        ? [@"已选文字：" stringByAppendingString:joined] : nil;
    preview.accessibilityHint = @"拖动滚动查看全部，点按展开或收回";
}

// 点按选中预览展开/收回（拖动滚动不受影响，tap 只在无位移时触发）。
- (void)ocrPreviewTapped:(UITapGestureRecognizer *)sender {
    UIView *bar = sender.view.superview;
    if (!bar) return;
    BOOL expanded =
        [objc_getAssociatedObject(bar, &STOCRPreviewExpandedKey) boolValue];
    objc_setAssociatedObject(bar, &STOCRPreviewExpandedKey, @(!expanded),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [UIView animateWithDuration:0.25 animations:^{
        [self stOCRLayoutToolbarInCard:[self stOCRCardForView:bar]];
    }];
}

- (void)stOCRUpdateMultiCopyButtonForTextView:(UITextView *)tv
                                    lastRange:(NSRange)lastRange {
    (void)lastRange;
    UIView *card = tv.superview;
    UIButton *btn = (UIButton *)[card viewWithTag:9105];
    if (![btn isKindOfClass:[UIButton class]]) return;
    NSArray<NSValue *> *ranges = [self stOCRHighlightRangesForTextView:tv];
    NSInteger mode = [objc_getAssociatedObject(tv, &STOCRSelectModeKey)
        integerValue];
    if (mode == 0 || !ranges.count) {
        btn.hidden = YES;
        [self stOCRUpdateSelectionPreviewForTextView:tv];
        [self stOCRLayoutToolbarInCard:card];
        return;
    }
    // 标题行图标键只放图标，计数写图标下注释（复制N行/N词）。
    [btn setTitle:nil forState:UIControlStateNormal];
    UILabel *caption = (UILabel *)[card viewWithTag:9140];
    if ([caption isKindOfClass:[UILabel class]])
        caption.text = [NSString stringWithFormat:@"复制%lu%@",
            (unsigned long)ranges.count, mode == 1 ? @"行" : @"词"];
    btn.accessibilityLabel = [NSString stringWithFormat:@"复制%lu%@",
        (unsigned long)ranges.count, mode == 1 ? @"行" : @"词"];
    btn.hidden = NO;
    [self stOCRUpdateSelectionPreviewForTextView:tv];
    [self stOCRLayoutToolbarInCard:card];
}

// 按已选范围数组重建文本标注（全部蓝底白字），保留滚动位置。
// 空数组 = 无选中，清掉蓝底恢复原标注并藏工具栏复制键。
// 选中涂色增量版：基础标注来自缓存，只对新增/移除的范围
// 在 textStorage 上改属性，不再整段重建标注+赋 attributedText
// 触发全量 TextKit 重排（滑选每步全量是选字不跟手主因，
// 对比 HammerIt 逐词 cell 只切换选中态）。基础标注变了
// （切模式/字号/文本）或整段自由选区涂过色时才全量重建。
- (void)stOCRApplyHighlights:(NSArray<NSValue *> *)ranges
                  toTextView:(UITextView *)tv
                   lastRange:(NSRange)lastRange {
    if (![tv isKindOfClass:[UITextView class]]) return;
    NSMutableArray<NSValue *> *valid = [NSMutableArray array];
    for (NSValue *v in ranges) {
        NSRange range = v.rangeValue;
        if (range.location != NSNotFound && range.length &&
            NSMaxRange(range) <= tv.text.length &&
            ![valid containsObject:v])
            [valid addObject:v];
    }
    [valid sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        if (a.rangeValue.location < b.rangeValue.location)
            return NSOrderedAscending;
        if (a.rangeValue.location > b.rangeValue.location)
            return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSArray<NSValue *> *previous =
        [self stOCRHighlightRangesForTextView:tv];
    objc_setAssociatedObject(tv, &STOCRHighlightRangeKey,
        valid.count ? [valid copy] : nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BOOL hadFreePaint = objc_getAssociatedObject(tv,
        &STOCRFreeSelPaintKey) != nil;
    objc_setAssociatedObject(tv, &STOCRFreeSelPaintKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSInteger highlightMode =
        [objc_getAssociatedObject(tv, &STOCRSelectModeKey) integerValue];
    NSAttributedString *base =
        [self stOCRAttributedText:tv.text chipsMode:highlightMode];
    UIColor *selectedColor =
        [UIColor colorWithRed:0 green:0.32 blue:0.85 alpha:1];
    // 给一个范围涂选中色（target 为 textStorage 或全量副本）。
    void (^paintRange)(NSMutableAttributedString *, NSRange) =
        ^(NSMutableAttributedString *target, NSRange range) {
        [target removeAttribute:NSLinkAttributeName range:range];
        NSMutableDictionary *selectedAttrs = [@{
            NSForegroundColorAttributeName: UIColor.whiteColor,
            NSUnderlineColorAttributeName: UIColor.whiteColor,
        } mutableCopy];
        if (highlightMode == 1 || highlightMode == 2) {
            [target addAttributes:selectedAttrs range:range];
            NSMutableArray<NSValue *> *chipPieces =
                [NSMutableArray array];
            [base enumerateAttribute:STOCRWordChipAttributeName
                             inRange:range options:0
                          usingBlock:^(id value, NSRange chipRange,
                                       BOOL *stop) {
                if (value && chipRange.length)
                    [chipPieces addObject:
                        [NSValue valueWithRange:chipRange]];
            }];
            NSUInteger selectedIndex = 0;
            for (NSValue *piece in chipPieces) {
                selectedIndex++;
                [target addAttribute:STOCRWordSelectedAttributeName
                             value:@[selectedColor, @(selectedIndex)]
                             range:piece.rangeValue];
            }
        } else {
            selectedAttrs[NSBackgroundColorAttributeName] =
                selectedColor;
            [target addAttributes:selectedAttrs range:range];
        }
    };
    id appliedBase = objc_getAssociatedObject(tv, &STOCRAppliedBaseKey);
    BOOL incremental = appliedBase == base && !hadFreePaint &&
        tv.textStorage.length == tv.text.length &&
        base.length == tv.text.length;
    if (incremental) {
        NSTextStorage *storage = tv.textStorage;
        [storage beginEditing];
        for (NSValue *v in previous) {
            if ([valid containsObject:v]) continue;
            NSRange range = v.rangeValue;
            if (NSMaxRange(range) > storage.length) continue;
            // 恢复基础标注：逐段把 base 属性原样设回
            // （链接标蓝/词块/字距一并回来）。
            [base enumerateAttributesInRange:range options:0
                usingBlock:^(NSDictionary *attrs, NSRange seg,
                             BOOL *stop) {
                [storage setAttributes:attrs range:seg];
            }];
        }
        for (NSValue *v in valid)
            if (![previous containsObject:v])
                paintRange(storage, v.rangeValue);
        [storage endEditing];
    } else {
        NSMutableAttributedString *attr = [base mutableCopy];
        for (NSValue *v in valid) paintRange(attr, v.rangeValue);
        CGPoint offset = tv.contentOffset;
        tv.attributedText = attr;
        tv.contentOffset = offset;
        objc_setAssociatedObject(tv, &STOCRAppliedBaseKey, base,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self stOCRUpdateMultiCopyButtonForTextView:tv lastRange:lastRange];
}

- (void)stOCRApplyHighlight:(NSRange)range toTextView:(UITextView *)tv {
    BOOL valid = range.location != NSNotFound && range.length;
    [self stOCRApplyHighlights:valid ? @[[NSValue valueWithRange:range]] : @[]
                    toTextView:tv lastRange:range];
}

- (void)ocrSelectModeChanged:(UISegmentedControl *)sender {
    NSInteger mode = MIN(2, MAX(0, sender.selectedSegmentIndex));
    CFPreferencesSetAppValue(CFSTR("STOCRSelectMode"),
        (__bridge CFPropertyListRef)@(mode), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    UIView *card = sender.superview;
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return;
    objc_setAssociatedObject(tv, &STOCRSelectModeKey, @(mode),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 点选/滑选复制手势只在逐行/逐词启用；整段关掉，链接/数字
    // 点按与长按选字完全走原路径不被手势吞掉。逐行/逐词关系统
    // 选字，免长按拖选与滑选抢手势；整段恢复。
    [self stOCRDragSelectEndForTextView:tv];
    tv.selectable = mode == 0;
    for (UIGestureRecognizer *g in tv.gestureRecognizers)
        if ([g.name isEqualToString:@"stOCRSelectTap"])
            g.enabled = mode != 0;
    // 滑选 pan 常开、靠 shouldReceiveTouch 按模式收触摸：
    // 整段不收；逐行/逐词与原生滚动 pan 系统仲裁分工
    // （照 HammerIt），滚动不被滑选拖累。
    // 切模式清掉旧选中（蓝底+自由选区+工具栏复制键）。
    [self stOCRApplyHighlight:NSMakeRange(NSNotFound, 0) toTextView:tv];
    tv.selectedRange = NSMakeRange(0, 0);
    UIButton *selCopy = (UIButton *)[card viewWithTag:9105];
    if ([selCopy isKindOfClass:[UIButton class]]) selCopy.hidden = YES;
    [self stOCRLayoutToolbarInCard:card];
    // 切模式闪一下滚动条，长文本提示右边能拖/能甩动滚动。
    if (tv.contentSize.height > tv.bounds.size.height + 1)
        [tv flashScrollIndicators];
}

// 点中位置对应的选择单元范围：逐行=整行（去首尾空白），
// 逐词=HammerIt 式 NSLinguisticTagger 分词（中文按词），
// tagger 无果时手写兜底：韩文连字、英文数字整词（含词内
// . , ' - @ 连接符与 % 后缀、电话 + 前缀），其余符号单个。
- (NSRange)stOCRUnitRangeInText:(NSString *)text
                        atIndex:(NSUInteger)index mode:(NSInteger)mode {
    if (!text.length || index >= text.length)
        return NSMakeRange(NSNotFound, 0);
    if (mode == 1) {
        NSRange line = [text lineRangeForRange:NSMakeRange(index, 0)];
        NSCharacterSet *ws =
            NSCharacterSet.whitespaceAndNewlineCharacterSet;
        while (line.length &&
               [ws characterIsMember:[text characterAtIndex:line.location]]) {
            line.location++;
            line.length--;
        }
        while (line.length &&
               [ws characterIsMember:
                   [text characterAtIndex:NSMaxRange(line) - 1]])
            line.length--;
        return line.length ? line : NSMakeRange(NSNotFound, 0);
    }
    unichar c = [text characterAtIndex:index];
    if ([NSCharacterSet.whitespaceAndNewlineCharacterSet
            characterIsMember:c])
        return NSMakeRange(NSNotFound, 0);
    // 抄 HammerIt 分词：NSLinguisticTagger tokenType 方案按
    // word 单元枚举（其 bigBangNew 即 initWithTagSchemes +
    // enumerateTagsInRange:unit:scheme:，token 带 hasBlankBefore/
    // isSymbolOrEmoji）。中文按词选（内存/控制），不再逐字；
    // 英文整词、数字整段同走它。标点/符号/表情单独成块
    // （isSymbolOrEmoji），不粘进词里。tagger 无结果才落回
    // 下面手写词体规则兜底。
    if (![NSCharacterSet.punctuationCharacterSet characterIsMember:c] &&
        ![NSCharacterSet.symbolCharacterSet characterIsMember:c]) {
        // 分词结果按文本缓存：滑选时手指逐点查词，每次重跑
        // tagger 从头枚举会卡；同文本只分一次，查表二分定位。
        // 缓存挂当前 OCR 文本视图（切原文/译文文本变即失效重分）。
        NSArray<NSValue *> *tokens = nil;
        UITextView *cacheHost = nil;
        UIView *card = [_panelView viewWithTag:9001];
        UITextView *panelTV = (UITextView *)[card viewWithTag:9101];
        if ([panelTV isKindOfClass:[UITextView class]] &&
            [panelTV.text isEqualToString:text]) {
            cacheHost = panelTV;
            NSDictionary *cache = objc_getAssociatedObject(
                cacheHost, &STOCRTokenCacheKey);
            if ([cache[@"text"] isEqualToString:text])
                tokens = cache[@"tokens"];
        }
        if (!tokens) {
            NSLinguisticTagger *tagger = [[NSLinguisticTagger alloc]
                initWithTagSchemes:@[NSLinguisticTagSchemeTokenType]
                           options:0];
            tagger.string = text;
            NSMutableArray<NSValue *> *all = [NSMutableArray array];
            [tagger enumerateTagsInRange:NSMakeRange(0, text.length)
                                    unit:NSLinguisticTaggerUnitWord
                                  scheme:NSLinguisticTagSchemeTokenType
                                 options:NSLinguisticTaggerOmitWhitespace |
                                         NSLinguisticTaggerOmitPunctuation
                              usingBlock:^(NSLinguisticTag tag,
                                           NSRange tokenRange,
                                           BOOL *stop) {
                if (tokenRange.length)
                    [all addObject:[NSValue valueWithRange:tokenRange]];
            }];
            tokens = [all copy];
            if (cacheHost)
                objc_setAssociatedObject(cacheHost, &STOCRTokenCacheKey,
                    @{@"text": text, @"tokens": tokens},
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSRange found = NSMakeRange(NSNotFound, 0);
        NSInteger lo = 0, hi = (NSInteger)tokens.count - 1;
        while (lo <= hi) {
            NSInteger mid = (lo + hi) / 2;
            NSRange r = tokens[mid].rangeValue;
            if (index < r.location) hi = mid - 1;
            else if (index >= NSMaxRange(r)) lo = mid + 1;
            else { found = r; break; }
        }
        if (found.location != NSNotFound && found.length &&
            found.length < text.length)
            return found;
        // tagger 把整段当一词（无空格长串）时落回手写规则切分。
    }
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    BOOL hangul = c >= 0xAC00 && c <= 0xD7AF;
    if (!hangul && ![alnum characterIsMember:c])
        return [text rangeOfComposedCharacterSequenceAtIndex:index];
    // 词体：字母数字（韩文只连韩文）；连接符两侧都是词体才并入，
    // 句末标点、斜杠（29/192）不粘连。
    NSCharacterSet *connectors = [NSCharacterSet
        characterSetWithCharactersInString:@".,'’-_@"];
    BOOL (^isBody)(unichar) = ^BOOL(unichar ch) {
        return hangul ? (ch >= 0xAC00 && ch <= 0xD7AF)
                      : [alnum characterIsMember:ch];
    };
    NSUInteger start = index, end = index + 1;
    while (start > 0) {
        unichar prev = [text characterAtIndex:start - 1];
        if (isBody(prev)) { start--; continue; }
        if (!hangul && start >= 2 &&
            [connectors characterIsMember:prev] &&
            isBody([text characterAtIndex:start - 2])) {
            start -= 2;
            continue;
        }
        break;
    }
    while (end < text.length) {
        unichar next = [text characterAtIndex:end];
        if (isBody(next)) { end++; continue; }
        if (!hangul && end + 1 < text.length &&
            [connectors characterIsMember:next] &&
            isBody([text characterAtIndex:end + 1])) {
            end += 2;
            continue;
        }
        break;
    }
    if (!hangul && end < text.length &&
        [text characterAtIndex:end] == '%')
        end++; // 百分号跟数字走
    if (!hangul && start > 0 &&
        [text characterAtIndex:start - 1] == '+' &&
        [NSCharacterSet.decimalDigitCharacterSet
            characterIsMember:[text characterAtIndex:start]])
        start--; // 国际电话 + 前缀
    return NSMakeRange(start, end - start);
}

// 触摸点（tv 内容坐标）对应的选择单元，分精准/宽松两档：
// 点选精准——先由最近字算出单元，再拿单元本身的实际字形
// 矩形逐视觉行校验，点必须落在文字实际占的范围里（仅留
// 4×2pt 手指容差），点空白不选、点空白清选口径不变。
// 滑选宽松——上下滑动多选不要求准确触到文字：行尾右侧、
// 行首缩进、行间/词间空白、文本上下方空白都吸附到最近的
// 行/词，起手在空白也能启动滑选，滑过空白范围照常跟随
// 伸缩，不再冻结等回到文字上。
- (NSRange)stOCRUnitRangeAtPoint:(CGPoint)point
                      inTextView:(UITextView *)tv mode:(NSInteger)mode
                         precise:(BOOL)precise {
    if (!tv.text.length) return NSMakeRange(NSNotFound, 0);
    // locationInView 为内容坐标（bounds 原点即滚动偏移），
    // 减 textContainerInset 换到 layoutManager 容器坐标。
    point.x -= tv.textContainerInset.left;
    point.y -= tv.textContainerInset.top;
    NSLayoutManager *lm = tv.layoutManager;
    NSUInteger index = [lm
        characterIndexForPoint:point inTextContainer:tv.textContainer
        fractionOfDistanceBetweenInsertionPoints:NULL];
    if (index >= tv.text.length) {
        if (precise) return NSMakeRange(NSNotFound, 0);
        index = tv.text.length - 1; // 滑到文本下方吸附末行/末词
    }
    NSRange unit = [self stOCRUnitRangeInText:tv.text
                                      atIndex:index mode:mode];
    if (unit.location == NSNotFound || !unit.length) {
        if (precise) return NSMakeRange(NSNotFound, 0);
        // 最近字是空白/换行（词间空格、空行等）：按几何找
        // 纵向最近的非空视觉行，再在行内找横向最近的非空
        // 字，吸附到它所属的行/词。
        NSRange allGlyphs = [lm
            glyphRangeForCharacterRange:NSMakeRange(0, tv.text.length)
                    actualCharacterRange:NULL];
        NSCharacterSet *ws =
            NSCharacterSet.whitespaceAndNewlineCharacterSet;
        __block CGFloat bestDy = CGFLOAT_MAX;
        __block NSRange bestChars = NSMakeRange(NSNotFound, 0);
        [lm enumerateLineFragmentsForGlyphRange:allGlyphs
            usingBlock:^(CGRect rect, CGRect usedRect,
                         NSTextContainer *container,
                         NSRange fragmentGlyphRange, BOOL *stop) {
            NSRange chars = [lm
                characterRangeForGlyphRange:fragmentGlyphRange
                        actualGlyphRange:NULL];
            BOOL hasText = NO;
            for (NSUInteger i = chars.location;
                 i < NSMaxRange(chars) && i < tv.text.length; i++)
                if (![ws characterIsMember:
                        [tv.text characterAtIndex:i]]) {
                    hasText = YES;
                    break;
                }
            if (!hasText) return;
            CGFloat dy = point.y < CGRectGetMinY(rect)
                ? CGRectGetMinY(rect) - point.y
                : (point.y > CGRectGetMaxY(rect)
                       ? point.y - CGRectGetMaxY(rect) : 0);
            if (dy < bestDy) {
                bestDy = dy;
                bestChars = chars;
            }
        }];
        if (bestChars.location == NSNotFound)
            return NSMakeRange(NSNotFound, 0);
        CGFloat bestDx = CGFLOAT_MAX;
        NSUInteger bestIndex = NSNotFound;
        for (NSUInteger i = bestChars.location;
             i < NSMaxRange(bestChars) && i < tv.text.length; i++) {
            if ([ws characterIsMember:[tv.text characterAtIndex:i]])
                continue;
            NSRange glyph = [lm
                glyphRangeForCharacterRange:NSMakeRange(i, 1)
                        actualCharacterRange:NULL];
            if (!glyph.length) continue;
            CGRect r = [lm boundingRectForGlyphRange:glyph
                                       inTextContainer:tv.textContainer];
            CGFloat dx = point.x < CGRectGetMinX(r)
                ? CGRectGetMinX(r) - point.x
                : (point.x > CGRectGetMaxX(r)
                       ? point.x - CGRectGetMaxX(r) : 0);
            if (dx < bestDx) {
                bestDx = dx;
                bestIndex = i;
                if (dx == 0) break;
            }
        }
        if (bestIndex == NSNotFound)
            return NSMakeRange(NSNotFound, 0);
        return [self stOCRUnitRangeInText:tv.text
                                  atIndex:bestIndex mode:mode];
    }
    if (!precise) return unit; // 滑选吸附最近单元，不验字形
    // 单元字符范围换字形范围（旧代码把字符下标直接当字形
    // 下标用，组合字/表情处还会错位），再按视觉行片段切开
    // 逐段取实际矩形：逻辑行折成多视觉行时，折行处右侧/
    // 左侧空白不算命中，不能拿整单元并集矩形糊弄。
    NSRange glyphRange = [lm glyphRangeForCharacterRange:unit
                                       actualCharacterRange:NULL];
    if (!glyphRange.length) return NSMakeRange(NSNotFound, 0);
    __block BOOL hit = NO;
    [lm enumerateLineFragmentsForGlyphRange:glyphRange
        usingBlock:^(CGRect rect, CGRect usedRect,
                     NSTextContainer *container,
                     NSRange fragmentGlyphRange, BOOL *stop) {
        NSRange part = NSIntersectionRange(glyphRange,
                                           fragmentGlyphRange);
        if (!part.length) return;
        CGRect partRect = [lm boundingRectForGlyphRange:part
                                        inTextContainer:container];
        if (CGRectContainsPoint(CGRectInset(partRect, -4, -2),
                                point)) {
            hit = YES;
            *stop = YES;
        }
    }];
    return hit ? unit : NSMakeRange(NSNotFound, 0);
}

// 逐行/逐词点选多选：点单元加选（蓝底白字）、再点减选，可选
// 多个不连续行/词，顶部预览栏复制键一起复制，不再点选即
// 复制；点空白取消全部选中并藏复制键。
- (void)ocrTextTapped:(UITapGestureRecognizer *)gesture {
    UITextView *tv = (UITextView *)gesture.view;
    if (![tv isKindOfClass:[UITextView class]]) return;
    NSInteger mode = [objc_getAssociatedObject(tv, &STOCRSelectModeKey)
        integerValue];
    if (mode == 0 || !tv.text.length) return;
    // 点选精准：必须点到文字才加/减选，点空白清选。
    NSRange unit = [self stOCRUnitRangeAtPoint:[gesture locationInView:tv]
                                    inTextView:tv mode:mode precise:YES];
    if (unit.location == NSNotFound || !unit.length) {
        [self stOCRApplyHighlights:@[] toTextView:tv
                         lastRange:NSMakeRange(NSNotFound, 0)];
        return;
    }
    NSMutableArray<NSValue *> *ranges =
        [[self stOCRHighlightRangesForTextView:tv] mutableCopy];
    NSValue *unitValue = [NSValue valueWithRange:unit];
    if ([ranges containsObject:unitValue])
        [ranges removeObject:unitValue]; // 再点已选 = 减选
    else
        [ranges addObject:unitValue];
    [self stOCRApplyHighlights:ranges toTextView:tv lastRange:unit];
    tv.selectedRange = NSMakeRange(unit.location, 0);
}

// 逐行/逐词滑选多选（照 HammerIt 锚点范围拖选，其
// beginIndexPath + beginSelectState）：起手单元记为锚点，
// 选中范围 = 锚点到手指当前单元之间的整段连续行/词，每次
// 移动都从拖选前快照重算——拖过头再拖回来范围自动缩回，
// 不再是沿路逐个加选、选上摘不掉。起手未选整段加选、
// 起手已选整段减选；范围外的不连续选中保留。滑选不要求
// 准确触到文字：起手/滑过空白都吸附最近行/词，范围照常
// 跟随伸缩（精准只管点选）。整段模式不放行。
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if ([g.name isEqualToString:@"stOCRSheetPan"]) {
        // 标题行整行可上下拉，但须竖直占优才起手：字号
        // 滑杆横拖、图标点按不被 sheet 拖动抢走；竖直拖
        // 起手后 pan 取消按键/滑杆触摸，不误触发。
        UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)g;
        CGPoint translation = [pan translationInView:g.view];
        return fabs(translation.y) > fabs(translation.x) * 1.2;
    }
    if (![g.name isEqualToString:@"stOCRSelectPan"]) return YES;
    UITextView *tv = (UITextView *)[g.view viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return NO;
    NSInteger mode = [objc_getAssociatedObject(tv, &STOCRSelectModeKey)
        integerValue];
    if (mode == 0 || !tv.text.length) return NO;
    // 照 HammerIt 抄明白的滚动分工（反汇编实证）：选词区
    // 是 UICollectionView 原生滚动，滑选是挂在容器上的
    // UIPan（delaysTouchesBegan=YES），全二进制没有
    // setScrollEnabled、没有 simultaneous delegate、没有
    // 方向/速度/边缘判定——滚动与滑选靠系统手势仲裁：
    // 上下拖滚动 pan 赢、文本跟手滚带惯性且不改选中
    // （录屏实证），滑选 pan 赢时按锚点范围选。旧的速度
    // 门槛/右边缘/按住 0.25 秒/滑选锁滚动全是自创分工，
    // 录屏实证滚动难受，已删。起手/滑过空白吸附最近
    // 行/词不要求触字，点选精准口径不变。
    // 唯一例外（下拉关闭让路）：正文已滚到顶、竖直向下
    // 占优拖 = 关卡片意图，滑选 pan 不起手，免它与系统
    // sheet 下拉 pan（宿主真 sheet）/本地 sheetPan 互斥
    // 把下拉判失败、卡片卡住不跟手。横向/斜向滑选、
    // 正文未到顶的上下滑选不受影响。
    UIPanGestureRecognizer *selectPan = (UIPanGestureRecognizer *)g;
    CGPoint translation = [selectPan translationInView:g.view];
    if (translation.y > 0 &&
        translation.y > fabs(translation.x) * 1.2 &&
        tv.contentOffset.y <= 0)
        return NO;
    CGPoint start = [g locationInView:tv];
    NSRange unit = [self stOCRUnitRangeAtPoint:start
                                    inTextView:tv mode:mode precise:NO];
    return unit.location != NSNotFound && unit.length > 0;
}

- (void)stOCRDragSelectEndForTextView:(UITextView *)tv {
    // 滑选从不锁滚动（照 HammerIt），结束只清状态。
    NSMutableDictionary *state = objc_getAssociatedObject(
        tv, &STOCRDragSelectKey);
    objc_setAssociatedObject(tv, &STOCRDragSelectKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 拖动中冻结的预览高度松手后自适应到选中文本实际行数。
    UIView *card = tv.superview;
    if (state && [card viewWithTag:9109])
        [UIView animateWithDuration:0.25 animations:^{
            [self stOCRLayoutToolbarInCard:card];
        }];
}

// 锚点单元到当前单元之间（含两端）的全部行/词单元，按
// 文本顺序。逐行按逻辑行枚举（空行跳过），逐词逐 token
// 步进（空白跳过），范围中间不漏。
- (NSArray<NSValue *> *)stOCRUnitsFrom:(NSRange)anchor
                                    to:(NSRange)current
                            inTextView:(UITextView *)tv
                                  mode:(NSInteger)mode {
    NSString *text = tv.text;
    NSUInteger lo = MIN(anchor.location, current.location);
    NSUInteger hi = MAX(NSMaxRange(anchor), NSMaxRange(current));
    NSMutableArray<NSValue *> *units = [NSMutableArray array];
    NSUInteger idx = lo;
    while (idx < hi && idx < text.length) {
        if (mode == 1) {
            NSRange line = [text lineRangeForRange:NSMakeRange(idx, 0)];
            NSRange unit = [self stOCRUnitRangeInText:text
                                              atIndex:idx mode:mode];
            if (unit.location != NSNotFound && unit.length)
                [units addObject:[NSValue valueWithRange:unit]];
            NSUInteger next = NSMaxRange(line);
            if (next <= idx) break;
            idx = next;
        } else {
            NSRange unit = [self stOCRUnitRangeInText:text
                                              atIndex:idx mode:mode];
            if (unit.location == NSNotFound || !unit.length) {
                idx++;
                continue;
            }
            [units addObject:[NSValue valueWithRange:unit]];
            NSUInteger next = NSMaxRange(unit);
            if (next <= idx) break;
            idx = next;
        }
    }
    return units;
}

// 把锚点到当前单元的整段范围置为加选/减选：每次都从拖选
// 前快照重算，拖回时范围外恢复快照原样（缩回自动摘选、
// 减选拖回自动恢复），范围外不连续选中不受影响。当前单元
// 没变不重绘。
- (void)stOCRDragSelectApplyToUnit:(NSRange)current
                        inTextView:(UITextView *)tv
                              mode:(NSInteger)mode
                             state:(NSMutableDictionary *)state {
    NSRange last = [state[@"lastUnit"] rangeValue];
    if (NSEqualRanges(last, current)) return;
    state[@"lastUnit"] = [NSValue valueWithRange:current];
    NSRange anchor = [state[@"anchor"] rangeValue];
    BOOL adding = [state[@"adding"] boolValue];
    NSMutableArray<NSValue *> *ranges =
        [state[@"before"] mutableCopy] ?: [NSMutableArray array];
    for (NSValue *value in [self stOCRUnitsFrom:anchor to:current
                                     inTextView:tv mode:mode]) {
        if (adding) {
            if (![ranges containsObject:value]) [ranges addObject:value];
        } else {
            [ranges removeObject:value];
        }
    }
    NSSet *now = [NSSet setWithArray:
        [self stOCRHighlightRangesForTextView:tv]];
    if (![now isEqualToSet:[NSSet setWithArray:ranges]])
        [self stOCRApplyHighlights:ranges toTextView:tv
                         lastRange:current];
}

- (void)ocrTextPanned:(UIPanGestureRecognizer *)gesture {
    // pan 挂卡片（照 HammerIt 挂容器），文本区按 tag 取；
    // locationInView:tv 是内容坐标（含 contentOffset），
    // 与 HammerIt locationInView:collectionView 同口径。
    UITextView *tv = (UITextView *)[gesture.view viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return;
    NSInteger mode = [objc_getAssociatedObject(tv, &STOCRSelectModeKey)
        integerValue];
    if (mode == 0 || !tv.text.length) {
        [self stOCRDragSelectEndForTextView:tv];
        return;
    }
    CGPoint now = [gesture locationInView:tv];
    if (gesture.state == UIGestureRecognizerStateBegan) {
        // pan 赢下仲裁才进这里（照 HammerIt panRecognizer:
        // state Began 取 beginIndexPath）；滚动赢时本手势
        // 直接失败、选中不动。滑选期间不锁滚动——仲裁已
        // 分工，原生滚动 pan 本轮不会再抢。
        CGPoint start = now;
        NSRange first = [self stOCRUnitRangeAtPoint:start
                                         inTextView:tv mode:mode
                                            precise:NO];
        if (first.location == NSNotFound || !first.length) return;
        // 起手单元记锚点 + 拖选前快照（照 HammerIt
        // beginIndexPath/beginSelectState）：起手未选整段
        // 加选、起手已选整段减选，范围随手指伸缩重算。
        NSArray<NSValue *> *before =
            [self stOCRHighlightRangesForTextView:tv];
        BOOL adding = ![before containsObject:
            [NSValue valueWithRange:first]];
        NSMutableDictionary *state = [@{
            @"adding": @(adding),
            @"anchor": [NSValue valueWithRange:first],
            @"before": before,
            @"lastUnit": [NSValue valueWithRange:
                NSMakeRange(NSNotFound, 0)],
        } mutableCopy];
        objc_setAssociatedObject(tv, &STOCRDragSelectKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSRange unitNow = [self stOCRUnitRangeAtPoint:now
                                           inTextView:tv mode:mode
                                              precise:NO];
        [self stOCRDragSelectApplyToUnit:
            (unitNow.location != NSNotFound && unitNow.length)
                ? unitNow : first
            inTextView:tv mode:mode state:state];
        // 无边缘自动滚动定时器（照 HammerIt）：续选靠手指
        // 继续拖，滚动靠原生滚动 pan，互不叠加速度。
        return;
    }
    NSMutableDictionary *state = objc_getAssociatedObject(
        tv, &STOCRDragSelectKey);
    if (!state) return;
    if (gesture.state == UIGestureRecognizerStateChanged) {
        // 范围 = 锚点到当前单元整段，拖回自动缩回；手指在
        // 空白处吸附最近行/词，范围照常跟随不冻结。
        NSRange unit = [self stOCRUnitRangeAtPoint:now
                                        inTextView:tv mode:mode
                                           precise:NO];
        if (unit.location != NSNotFound && unit.length)
            [self stOCRDragSelectApplyToUnit:unit inTextView:tv
                                        mode:mode state:state];
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        [self stOCRDragSelectEndForTextView:tv];
    }
}

// 点普通数字复制它（不关面板）；逐行/逐词模式点链接/数字只
// 选中不跳转（点选/滑选手势接管，delegate 直接放行 NO）；
// 整段模式点链接/手机号弹系统弹窗选打开/复制，不再直接跳转
// 害得想复制却跳进 App；长按预览/选字不跳转不关闭。
- (BOOL)textView:(UITextView *)textView
    shouldInteractWithURL:(NSURL *)URL
                  inRange:(NSRange)characterRange
              interaction:(UITextItemInteraction)interaction {
    if (interaction != UITextItemInteractionInvokeDefaultAction)
        return NO; // 长按预览不复制、不跳转、不关闭
    NSInteger mode = [objc_getAssociatedObject(textView,
        &STOCRSelectModeKey) integerValue];
    if (mode != 0) return NO; // 逐行/逐词只选中，绝不跳转/复制
    if ([URL.scheme isEqualToString:@"stnum"]) {
        NSString *num = [[URL.absoluteString
            substringFromIndex:@"stnum://".length]
            stringByRemovingPercentEncoding];
        if (num.length) {
            UIPasteboard.generalPasteboard.string = num;
            [self showSuccessToast:@"已复制数字"];
        }
        return NO;
    }
    NSString *shown = (characterRange.location != NSNotFound &&
        NSMaxRange(characterRange) <= textView.text.length)
        ? [textView.text substringWithRange:characterRange]
        : URL.absoluteString;
    BOOL isTel = [URL.scheme.lowercaseString isEqualToString:@"tel"];
    STSessionAlertController *alert = [STSessionAlertController
        alertControllerWithTitle:isTel ? @"识别到电话号码" : @"识别到链接"
                         message:shown
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction
        actionWithTitle:isTel ? @"拨打" : @"打开"
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *a) {
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong) return;
        [strong closePanelAndCropForExternalJump];
        [UIApplication.sharedApplication openURL:URL options:@{}
            completionHandler:^(BOOL ok) {
                if (!ok) [strong showToast:@"未安装该软件"];
                [strong refreshWindowVisibility];
            }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制"
        style:UIAlertActionStyleDefault
      handler:^(UIAlertAction *a) {
        UIPasteboard.generalPasteboard.string = shown;
        [weakSelf showSuccessToast:isTel ? @"已复制电话号码" : @"已复制链接"];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    if (![self presentViewController:alert]) {
        // 弹窗呈不出也不能直接跳转，退回复制保住用户意图。
        UIPasteboard.generalPasteboard.string = shown;
        [self showSuccessToast:isTel ? @"已复制电话号码" : @"已复制链接"];
    }
    return NO;
}

// 整段选区手指是否还压在文本上（长按拖选/拖把手/滚动中）：
// 系统选区手势挂在文本视图或其子视图上，逐层查手势状态；
// isTracking/isDragging 兜底滚动触摸。手指没离开就不许
// 预览变高推正文，免选区把手跟着跳、范围来回抖。
- (BOOL)stOCRTextViewTouchActive:(UIView *)view {
    for (UIGestureRecognizer *g in view.gestureRecognizers)
        if (g.state == UIGestureRecognizerStateBegan ||
            g.state == UIGestureRecognizerStateChanged)
            return YES;
    for (UIView *sub in view.subviews)
        if ([self stOCRTextViewTouchActive:sub]) return YES;
    return NO;
}

// 整段预览高度自适应防抖：拖把手时选区每变一次就重算高度
// 会把正文区上下推、手指下文字跟着跳。选区变化只更新预览
// 文字与复制键，高度冻结在当前值（预览内滚动看全）；选区
// 稳定 0.4 秒且手指已离开后，才动画自适应到实际行数。
// 定时器挂默认 runloop mode，触摸跟踪期间不触发；到点手指
// 还压着（停住没松手）就顺延重排，绝不在拖动中变高。
- (void)stOCRSchedulePreviewLayoutForTextView:(UITextView *)tv {
    NSTimer *old = objc_getAssociatedObject(tv,
        &STOCRPreviewLayoutTimerKey);
    [old invalidate];
    __weak typeof(self) weakSelf = self;
    __weak UITextView *weakTV = tv;
    NSTimer *timer = [NSTimer
        scheduledTimerWithTimeInterval:0.4 repeats:NO
        block:^(NSTimer *t) {
        __strong typeof(weakSelf) strong = weakSelf;
        UITextView *textView = weakTV;
        if (!strong || !textView) return;
        if (textView.isTracking || textView.isDragging ||
            [strong stOCRTextViewTouchActive:textView]) {
            [strong stOCRSchedulePreviewLayoutForTextView:textView];
            return;
        }
        objc_setAssociatedObject(textView,
            &STOCRPreviewLayoutTimerKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIView *card = textView.superview;
        if (![card viewWithTag:9109]) return;
        [UIView animateWithDuration:0.25 animations:^{
            [strong stOCRLayoutToolbarInCard:card];
        }];
    }];
    objc_setAssociatedObject(tv, &STOCRPreviewLayoutTimerKey, timer,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)stOCRCancelPreviewLayoutForTextView:(UITextView *)tv {
    NSTimer *timer = objc_getAssociatedObject(tv,
        &STOCRPreviewLayoutTimerKey);
    [timer invalidate];
    objc_setAssociatedObject(tv, &STOCRPreviewLayoutTimerKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 长按选字复制：复制键在顶部预览栏（图标键），不浮在文本
// 上挡字；宿主真 sheet 里系统编辑菜单层级正常。
- (void)textViewDidChangeSelection:(UITextView *)textView {
    UIView *card = textView.superview;
    UIButton *btn = (UIButton *)[card viewWithTag:9105];
    if (![btn isKindOfClass:[UIButton class]]) return;
    // 逐行/逐词多选时复制键归多选管（图标+N行/词），点选造成的
    // 零长度选区变化不许把它藏掉；整段才走长按自由选区逻辑。
    if ([objc_getAssociatedObject(textView, &STOCRSelectModeKey)
            integerValue] != 0)
        return;
    NSRange sel = textView.selectedRange;
    BOOL show = sel.length && NSMaxRange(sel) <= textView.text.length;
    // 整段长按选字：系统选区是浅蓝底，白字/蓝字都看不清。
    // 把选区涂深蓝底+白字（摘链接属性免 linkTextAttributes 盖色），
    // 选区变化/取消时先按原标注恢复再涂新选区。改 textStorage
    // 不动选区本身；涂色范围存关联对象防重复涂/漏恢复。
    NSValue *painted = objc_getAssociatedObject(textView,
        &STOCRFreeSelPaintKey);
    NSRange want = show ? sel : NSMakeRange(NSNotFound, 0);
    if (!painted || !NSEqualRanges(painted.rangeValue, want)) {
        // 增量涂色：只恢复旧范围、涂新范围，不再拖把手每步
        // 整段重建标注+setAttributedString 全量重排。
        NSAttributedString *base =
            [self stOCRAttributedText:textView.text];
        NSTextStorage *storage = textView.textStorage;
        // 先记涂色范围再改属性，防回调重入死循环。
        objc_setAssociatedObject(textView, &STOCRFreeSelPaintKey,
            [NSValue valueWithRange:want],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (storage.length == base.length) {
            [storage beginEditing];
            NSRange old = painted ? painted.rangeValue
                                  : NSMakeRange(NSNotFound, 0);
            if (old.location != NSNotFound && old.length &&
                NSMaxRange(old) <= storage.length)
                [base enumerateAttributesInRange:old options:0
                    usingBlock:^(NSDictionary *attrs, NSRange seg,
                                 BOOL *stop) {
                    [storage setAttributes:attrs range:seg];
                }];
            if (show) {
                [storage removeAttribute:NSLinkAttributeName range:sel];
                [storage addAttributes:@{
                    NSBackgroundColorAttributeName:
                        [UIColor colorWithRed:0 green:0.32 blue:0.85 alpha:1],
                    NSForegroundColorAttributeName: UIColor.whiteColor,
                    NSUnderlineColorAttributeName: UIColor.whiteColor,
                } range:sel];
            }
            [storage endEditing];
            objc_setAssociatedObject(textView, &STOCRAppliedBaseKey,
                base, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    [btn setTitle:nil forState:UIControlStateNormal];
    UILabel *caption = (UILabel *)[card viewWithTag:9140];
    if ([caption isKindOfClass:[UILabel class]])
        caption.text = @"复制选中";
    btn.accessibilityLabel = @"复制选中文字";
    btn.hidden = !show;
    [self stOCRUpdateSelectionPreviewForTextView:textView];
    // 有选中：先排防抖定时器再布局，布局读到定时器即冻结
    // 当前预览高（复制键/预览宽照常就位，正文区不移位），
    // 拖把手全程不跳，稳定松手后动画长高/缩回。取消选中
    // 是点按动作、非拖动，立即收回不拖沓。
    if (show) [self stOCRSchedulePreviewLayoutForTextView:textView];
    else [self stOCRCancelPreviewLayoutForTextView:textView];
    [self stOCRLayoutToolbarInCard:card];
}

// 将要复制的选中文字（预览与复制共用同一结果）：逐行/逐词
// 多选按文本顺序拼接（逐行同句折行并一句、逐词跨行保留换行）；
// 整段长按选字取自由选区。无选中返回空串。
- (NSString *)stOCRJoinedSelectionTextForTextView:(UITextView *)tv {
    NSInteger mode = [objc_getAssociatedObject(tv, &STOCRSelectModeKey)
        integerValue];
    NSArray<NSValue *> *ranges = [self stOCRHighlightRangesForTextView:tv];
    if (mode != 0 && ranges.count) {
        NSMutableString *joined = [NSMutableString string];
        NSRange prev = NSMakeRange(NSNotFound, 0);
        for (NSValue *v in ranges) {
            NSRange range = v.rangeValue;
            if (NSMaxRange(range) > tv.text.length) continue;
            if (joined.length) {
                if (mode == 1) {
                    BOOL wrapped = NO;
                    if (prev.location != NSNotFound &&
                        range.location == NSMaxRange(prev) + 1 &&
                        NSMaxRange(prev) < tv.text.length &&
                        [tv.text characterAtIndex:NSMaxRange(prev)] == '\n') {
                        NSString *prevPiece =
                            [tv.text substringWithRange:prev];
                        unichar last = prevPiece.length
                            ? [prevPiece characterAtIndex:
                               prevPiece.length - 1] : 0;
                        BOOL terminal = last == 0x3002 ||
                            last == 0xFF01 || last == 0xFF1F ||
                            last == '!' || last == '?' ||
                            last == 0xFF1B || last == ';' ||
                            last == 0x2026 || last == '.';
                        NSUInteger latin = 0, cjk = 0, words = 0;
                        for (NSUInteger i = 0; i < prevPiece.length; i++) {
                            unichar c = [prevPiece characterAtIndex:i];
                            if ((c >= 'A' && c <= 'Z') ||
                                (c >= 'a' && c <= 'z')) latin++;
                            else if (c >= 0x4E00 && c <= 0x9FFF) cjk++;
                        }
                        for (NSString *w in [prevPiece
                                 componentsSeparatedByCharactersInSet:
                                 [NSCharacterSet whitespaceCharacterSet]])
                            if (w.length) words++;
                        BOOL shortPhrase = latin && !cjk && words <= 3;
                        wrapped = prevPiece.length >= 8 && !terminal &&
                            !shortPhrase;
                    }
                    if (!wrapped) {
                        [joined appendString:@"\n"];
                    } else {
                        unichar last =
                            [joined characterAtIndex:joined.length - 1];
                        unichar first =
                            [tv.text characterAtIndex:range.location];
                        // 拉丁/数字/谚文折行处补空格（韩文靠
                        // 空格分词），中文/假名直接连。
                        BOOL ll = (last >= '0' && last <= '9') ||
                            (last >= 'A' && last <= 'Z') ||
                            (last >= 'a' && last <= 'z') ||
                            (last >= 0xAC00 && last <= 0xD7A3) ||
                            (last >= 0x1100 && last <= 0x11FF) ||
                            (last >= 0x3130 && last <= 0x318F);
                        BOOL fl = (first >= '0' && first <= '9') ||
                            (first >= 'A' && first <= 'Z') ||
                            (first >= 'a' && first <= 'z') ||
                            (first >= 0xAC00 && first <= 0xD7A3) ||
                            (first >= 0x1100 && first <= 0x11FF) ||
                            (first >= 0x3130 && first <= 0x318F);
                        if (ll && fl) [joined appendString:@" "];
                    }
                } else if (prev.location != NSNotFound &&
                           NSMaxRange(prev) < range.location) {
                    NSString *gap = [tv.text substringWithRange:
                        NSMakeRange(NSMaxRange(prev),
                                    range.location - NSMaxRange(prev))];
                    if ([gap containsString:@"\n"]) {
                        [joined appendString:@"\n"];
                    } else {
                        unichar last =
                            [joined characterAtIndex:joined.length - 1];
                        unichar first =
                            [tv.text characterAtIndex:range.location];
                        BOOL lastLatin = (last >= '0' && last <= '9') ||
                            (last >= 'A' && last <= 'Z') ||
                            (last >= 'a' && last <= 'z') ||
                            (last >= 0xAC00 && last <= 0xD7A3) ||
                            (last >= 0x1100 && last <= 0x11FF) ||
                            (last >= 0x3130 && last <= 0x318F);
                        BOOL firstLatin = (first >= '0' && first <= '9') ||
                            (first >= 'A' && first <= 'Z') ||
                            (first >= 'a' && first <= 'z') ||
                            (first >= 0xAC00 && first <= 0xD7A3) ||
                            (first >= 0x1100 && first <= 0x11FF) ||
                            (first >= 0x3130 && first <= 0x318F);
                        if (lastLatin && firstLatin &&
                            [gap containsString:@" "])
                            [joined appendString:@" "];
                    }
                }
            }
            [joined appendString:[tv.text substringWithRange:range]];
            prev = range;
        }
        return joined;
    }
    NSRange sel = tv.selectedRange;
    if (mode == 0 && sel.length && NSMaxRange(sel) <= tv.text.length)
        return [tv.text substringWithRange:sel];
    return @"";
}

- (void)ocrCopySelectionTapped:(UIButton *)sender {
    UIView *card = [self stOCRCardForView:sender];
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return;
    NSString *joined = [self stOCRJoinedSelectionTextForTextView:tv];
    if (!joined.length) {
        sender.hidden = YES;
        [self stOCRUpdateSelectionPreviewForTextView:tv];
        [self stOCRLayoutToolbarInCard:card];
        return;
    }
    UIPasteboard.generalPasteboard.string = joined;
    NSInteger mode = [objc_getAssociatedObject(tv, &STOCRSelectModeKey)
        integerValue];
    // 复制成功自动消失小提示（夕熙定）：多选时选中与复制键
    // 保留可继续加选，整段同样只显示不用点确定。
    (void)mode;
    [self showSuccessToast:@"已复制"];
}

// OCR 面板文字大小：滑杆 12–22pt，默认 16，存偏好下次记住。
// 旧版存的 4–11 / 23–26 读取时钳回新范围，不用清偏好。
- (CGFloat)stOCRFontSize {
    STSyncPreferences(); // 滑选/重标注热路径不跨进程同步
    NSNumber *stored = CFBridgingRelease(CFPreferencesCopyAppValue(
        CFSTR("STOCRFontSize"), ST_DOMAIN));
    CGFloat size = [stored isKindOfClass:[NSNumber class]]
        ? stored.doubleValue : 16;
    return MIN(22, MAX(12, llround(size)));
}

// 字号注释动态显示当前档位（滑杆下方「字号 16」），拖滑杆 /
// 点小A大A步进时实时跟变，不用猜现在多大。
- (void)stOCRUpdateFontCaptionInCard:(UIView *)card size:(CGFloat)size {
    UILabel *caption = (UILabel *)[card viewWithTag:9126];
    if ([caption isKindOfClass:[UILabel class]])
        caption.text = [NSString stringWithFormat:@"字号 %ld",
                        (long)llround(size)];
    UISlider *slider = (UISlider *)[card viewWithTag:9103];
    if ([slider isKindOfClass:[UISlider class]])
        slider.accessibilityValue =
            [NSString stringWithFormat:@"%ld", (long)llround(size)];
}

- (void)ocrFontSliderChanged:(UISlider *)sender {
    CGFloat size = MIN(22, MAX(12, llround(sender.value)));
    sender.value = size;
    UIView *card = [self stOCRCardForView:sender];
    [self stOCRUpdateFontCaptionInCard:card size:size];
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    if ([tv isKindOfClass:[UITextView class]] &&
        tv.font.pointSize == size)
        return; // 同档位不重复重标注，拖动不卡
    CFPreferencesSetAppValue(CFSTR("STOCRFontSize"),
        (__bridge CFPropertyListRef)@(size), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    if ([tv isKindOfClass:[UITextView class]]) {
        // 实时生效：同文本重标注（链接/数字标蓝字体同步），
        // 保留滚动位置与选区。
        CGPoint offset = tv.contentOffset;
        NSRange selection = tv.selectedRange;
        tv.font = [UIFont systemFontOfSize:size];
        // 重标注后恢复逐行/逐词多选蓝底（无选中即普通重标注），
        // 工具栏复制键计数同步。
        [self stOCRApplyHighlights:[self stOCRHighlightRangesForTextView:tv]
                        toTextView:tv
                         lastRange:NSMakeRange(NSNotFound, 0)];
        tv.contentOffset = offset;
        if (selection.location != NSNotFound &&
            NSMaxRange(selection) <= tv.text.length)
            tv.selectedRange = selection;
    }
}

// 标题行小A/大A 点按步进字号（与拖滑杆同一入口）。
- (void)ocrFontStepTapped:(UIButton *)sender {
    UIView *card = [self stOCRCardForView:sender];
    UISlider *slider = (UISlider *)[card viewWithTag:9103];
    if (![slider isKindOfClass:[UISlider class]]) return;
    slider.value = MIN(22, MAX(12, llround(slider.value) +
                                   (sender.tag == 9111 ? 1 : -1)));
    [self ocrFontSliderChanged:slider];
}

// OCR 结果呈现总入口（SpringBoard 侧）：前台是宿主 App 时把
// 结果派发给宿主进程 present 真 sheet（照 HammerIt 原理，
// 见 stOCRDispatchToHostApp），等 ack；桌面（宿主即
// SpringBoard）或宿主未应答才本地面板兜底。
- (void)showOCRResult:(NSString *)text
           translated:(NSString *)translated
               notice:(NSString *)notice {
    if (!text.length) return;
    if (![self stIsSpringBoardProcess]) {
        [self stOCRPresentHostSheetWithText:text
                                 translated:translated
                                     notice:notice];
        return;
    }
    NSString *owner = [self stFrontmostBundleID];
    if (owner.length &&
        ![owner isEqualToString:@"com.apple.springboard"] &&
        [self stOCRDispatchToHostApp:owner text:text
                          translated:translated notice:notice])
        return; // 已派发，等 ack / 超时兜底
    [self stOCRShowLocalResult:text translated:translated
                        notice:notice];
}

// 派发 OCR 结果给前台宿主 App：载荷写偏好域（cfprefsd 介导，
// 宿主进程可读，同 URL 链接/开关在各 App 读偏好的既有路），
// Darwin 通知叫醒宿主；宿主 present 真 sheet 后回 ack，
// SpringBoard 清载荷。1 秒无 ack（宿主未注入/无窗口/正忙/
// 已切走）走本地兜底面板，结果不丢。载荷含 OCR 原文，
// ack/超时后立即清键，不在偏好里留存。
- (BOOL)stOCRDispatchToHostApp:(NSString *)owner
                          text:(NSString *)text
                    translated:(NSString *)translated
                        notice:(NSString *)notice {
    NSString *token = NSUUID.UUID.UUIDString;
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"token"] = token;
    payload[@"target"] = owner;
    payload[@"text"] = text;
    if (translated.length) payload[@"translated"] = translated;
    if (notice.length) payload[@"notice"] = notice;
    payload[@"time"] = @([NSDate date].timeIntervalSince1970);
    CFPreferencesSetAppValue(CFSTR("STOCRHostSheetPayload"),
        (__bridge CFPropertyListRef)payload, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    _ocrHostSheetPending = @{
        @"token": token, @"text": text,
        @"translated": translated ?: @"",
        @"notice": notice ?: @"",
        @"generation": @(_ocrGeneration),
    };
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.netskao.screenshottools.ocrhostsheet"),
        NULL, NULL, YES);
    STDiagLog([NSString stringWithFormat:
        @"ocr host sheet dispatch target=%@", owner]);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        NSDictionary *pending = strong->_ocrHostSheetPending;
        if (![pending[@"token"] isEqualToString:token]) return;
        strong->_ocrHostSheetPending = nil;
        [strong stOCRClearHostSheetPayload];
        STDiagLog(@"ocr host sheet no ack, local fallback");
        // 期间用户已触发新会话/关面板（代次变）就不重开旧结果。
        if ([pending[@"generation"] unsignedIntegerValue] !=
            strong->_ocrGeneration)
            return;
        NSString *pendingTranslated = pending[@"translated"];
        NSString *pendingNotice = pending[@"notice"];
        [strong stOCRShowLocalResult:pending[@"text"]
                          translated:pendingTranslated.length
                              ? pendingTranslated : nil
                              notice:pendingNotice.length
                              ? pendingNotice : nil];
    });
    return YES;
}

- (void)stOCRClearHostSheetPayload {
    CFPreferencesSetAppValue(CFSTR("STOCRHostSheetPayload"),
                             NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}

// 宿主 ack：真 sheet 已 present，取消兜底并清载荷。
- (void)stOCRHostSheetAcked {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *ack = CFBridgingRelease(CFPreferencesCopyAppValue(
        CFSTR("STOCRHostSheetAckToken"), ST_DOMAIN));
    // ack 通知本身即宿主已 present 的信号（只有宿主 present
    // 成功后才发）；token 对不上多半是宿主沙盒写偏好失败，
    // 仍认 ack，免兜底面板叠到真 sheet 上出双面板。
    if (!_ocrHostSheetPending) return;
    if ([ack isKindOfClass:[NSString class]] && ack.length &&
        ![_ocrHostSheetPending[@"token"] isEqualToString:ack])
        STDiagLog(@"ocr host sheet ack token mismatch, accept");
    _ocrHostSheetPending = nil;
    [self stOCRClearHostSheetPayload];
    [_toastLabel removeFromSuperview];
    _toastLabel = nil;
    ++_toastToken;
    [self refreshWindowVisibility];
    STDiagLog(@"ocr host sheet acked");
}

// 宿主进程收到派发：校验目标是自己、载荷新鲜（15 秒内，
// 防切走后迟到通知在别的时机弹出），present 真 sheet 后回
// ack。present 不成不 ack，SpringBoard 超时走本地兜底。
- (void)handleOCRHostSheetDarwin {
    if ([self stIsSpringBoardProcess]) return;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSDictionary *payload = CFBridgingRelease(
        CFPreferencesCopyAppValue(CFSTR("STOCRHostSheetPayload"),
                                  ST_DOMAIN));
    if (![payload isKindOfClass:[NSDictionary class]]) return;
    NSString *target = payload[@"target"];
    NSString *token = payload[@"token"];
    NSString *text = payload[@"text"];
    NSTimeInterval time = [payload[@"time"] doubleValue];
    if (![target isEqualToString:
            NSBundle.mainBundle.bundleIdentifier] ||
        ![token isKindOfClass:[NSString class]] || !token.length ||
        ![text isKindOfClass:[NSString class]] || !text.length ||
        fabs([NSDate date].timeIntervalSince1970 - time) > 15)
        return;
    if (UIApplication.sharedApplication.applicationState !=
        UIApplicationStateActive)
        return;
    NSString *translated = payload[@"translated"];
    NSString *notice = payload[@"notice"];
    BOOL presented = [self stOCRPresentHostSheetWithText:text
        translated:[translated isKindOfClass:[NSString class]]
            ? translated : nil
            notice:[notice isKindOfClass:[NSString class]]
            ? notice : nil];
    if (!presented) return;
    CFPreferencesSetAppValue(CFSTR("STOCRHostSheetAckToken"),
        (__bridge CFPropertyListRef)token, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.netskao.screenshottools.ocrhostsheet.ack"),
        NULL, NULL, YES);
}

// 宿主 App 内 present 真 sheet（照 HammerIt）：系统
// UISheetPresentationController，detents 按屏高 50%/90%
// 两档（90% 封顶系统最大 detent，实际约屏高 89%；横屏
// 低档保底 300pt，见 STOCRSheetLowHeight），默认低档
// （iOS 16 自定义 detent；iOS 15 无自定义 detent，退
// medium/large 两档近似 50%/90%），系统把手；无
// 关闭键，标题行整行下拉关闭、出现/结束全是系统 sheet
// 弹性过渡（照 HammerIt）。层级在宿主
// 内容之上、状态栏/控制中心/通知之下，
// 切 App 跟宿主走、回来
// 还在，旋转跟宿主界面——全是系统 sheet 本身行为。
- (BOOL)stOCRPresentHostSheetWithText:(NSString *)text
                           translated:(NSString *)translated
                               notice:(NSString *)notice {
    UIViewController *presenter = [self stHostTopViewController];
    if (!presenter) return NO;
    // 已有咱们的 sheet 在场（sheet 开着又触发 OCR）：先无动画
    // 收掉旧的再 present 新的；top 是别的弹窗则不抢，返回
    // NO 让 SpringBoard 兜底。
    if (_ocrHostSheetVC && presenter == _ocrHostSheetVC) {
        UIViewController *old = _ocrHostSheetVC;
        _ocrHostSheetVC = nil;
        _ocrGeneration++;
        __weak typeof(self) weakSelf = self;
        [old dismissViewControllerAnimated:NO completion:^{
            [weakSelf stOCRPresentHostSheetWithText:text
                                         translated:translated
                                             notice:notice];
        }];
        return YES;
    }
    if (presenter.presentedViewController ||
        [presenter isKindOfClass:UIAlertController.class])
        return NO;
    _ocrGeneration++; // 作废旧 sheet 的翻译回调
    _translateInFlight = NO;
    CGSize size = presenter.view.bounds.size;
    if (size.width < 1 || size.height < 1)
        size = UIScreen.mainScreen.bounds.size;
    UIView *card = [self stOCRMakeSheetCardWithFrame:
        CGRectMake(0, 0, size.width, STOCRSheetLowHeight(size))
                                          hostSheet:YES];
    STOCRSheetViewController *sheet =
        [STOCRSheetViewController new];
    sheet.ocrCard = card;
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    [sheet setModalInPresentation:NO]; // 下拉/点外关闭（夕熙定删关闭键）；50↔90 拖档照常
    UISheetPresentationController *sheetController =
        sheet.sheetPresentationController;
    if (sheetController) {
        sheetController.delegate = sheet;
        sheetController.prefersGrabberVisible = YES;
        // 滚动到边交还 sheet（系统默认 YES）：预览/正文是
        // scroll view，设 NO 时在它们上面下拉被滚动 pan
        // 吃掉，sheet 不跟手；YES 时滚到顶再下拉由系统
        // sheet 接管跟手下拉关闭、上拉扩档。
        sheetController.prefersScrollingExpandsWhenScrolledToEdge = YES;
        // 自定义 detent 是 iOS 16 API，部署目标 15.0：运行时
        // 查类方法再用，不写 @available(iOS 16) 免链接失败。
        Class detentClass = NSClassFromString(
            @"UISheetPresentationControllerDetent");
        SEL customSel = NSSelectorFromString(
            @"customDetentWithIdentifier:resolver:");
        BOOL customDetents = NO;
        if (detentClass &&
            [detentClass respondsToSelector:customSel]) {
            // 按屏高算，不按 maximumDetentValue 算：后者本身
            // 只有约屏高 89%，再乘 0.90 最高档只剩约 80%
            // 屏高（真机实测到不了 90%）。参考尺寸取
            // presenter 窗口尺寸（无窗口退 presenter 视图
            // 尺寸），存 sheet 上供 resolver 读、旋转时更新
            // 重算；低档走 STOCRSheetLowHeight（竖屏 50%、
            // 横屏保底 300pt），高档 90% 封顶
            // maximumDetentValue，实际约屏高 89%，那是系统
            // 真 sheet 上限，再高上不去。
            CGSize referenceSize =
                presenter.view.window.bounds.size;
            if (referenceSize.height < 1) referenceSize = size;
            sheet.detentReferenceSize = referenceSize;
            __weak STOCRSheetViewController *weakSheet = sheet;
            NSMutableArray *detents = [NSMutableArray array];
            for (NSNumber *fraction in @[@0.50, @0.90]) {
                CGFloat value = fraction.doubleValue;
                BOOL isLow = value < 0.90;
                CGFloat (^resolver)(id) = ^CGFloat(id context) {
                    CGFloat maxH = ((CGFloat (*)(id, SEL))objc_msgSend)(
                        context, @selector(maximumDetentValue));
                    CGSize reference =
                        weakSheet.detentReferenceSize;
                    if (reference.height < 1)
                        reference = referenceSize;
                    CGFloat want = isLow
                        ? STOCRSheetLowHeight(reference)
                        : reference.height * value;
                    return MIN(maxH, want);
                };
                id detent = ((id (*)(id, SEL, NSString *, id))
                    objc_msgSend)(detentClass, customSel,
                        [NSString stringWithFormat:@"stocr%.0f",
                            value * 100], resolver);
                if (detent) [detents addObject:detent];
            }
            if (detents.count == 2) {
                sheetController.detents = detents;
                sheetController.selectedDetentIdentifier =
                    @"stocr50";
                customDetents = YES;
            }
        }
        if (!customDetents) {
            // iOS 15 无自定义 detent：medium/large 近似
            // 50%/90% 两档，默认 medium 低档。
            sheetController.detents = @[
                UISheetPresentationControllerDetent.mediumDetent,
                UISheetPresentationControllerDetent.largeDetent];
            sheetController.selectedDetentIdentifier =
                UISheetPresentationControllerDetentIdentifierMedium;
        }
    }
    _ocrHostSheetVC = sheet;
    [presenter presentViewController:sheet animated:YES
                          completion:nil];
    [self stOCRFillCard:card withText:text
             translated:translated notice:notice];
    return YES;
}

// 本地兜底（桌面/宿主未应答）：SpringBoard 全局窗底部面板，
// 形态与真 sheet 一致（全宽贴底、低档、把手拖两档）。
- (void)stOCRShowLocalResult:(NSString *)text
                  translated:(NSString *)translated
                      notice:(NSString *)notice {
    UIView *card = [self presentPanelWithTitle:@""
        cardHeight:_window.bounds.size.height * 0.50
         cardWidth:560 hammerSheet:YES];
    if (!card) return;
    [self stOCRFillCard:card withText:text
             translated:translated notice:notice];
}

// OCR 卡片内容填充（宿主真 sheet / 本地兜底共用）：选中
// 预览置顶（照 HammerIt），标题行（图标+字号滑杆，图标下
// 带注释，整行可上下拉卡片）在模式切换上方，文本区在
// 模式切换下方。实际排版统一走 stOCRLayoutToolbarInCard。
- (void)stOCRFillCard:(UIView *)card
             withText:(NSString *)text
           translated:(NSString *)translated
               notice:(NSString *)notice {
    CGRect cardBounds = card.bounds;
    // 选择模式切换（整段/逐行/逐词，系统分段控件）：逐行/逐词
    // 点选+滑选多选、蓝底+顶部预览栏复制键；整段保持长按选字+链接/数字点按。
    UISegmentedControl *modeSeg = [[UISegmentedControl alloc]
        initWithItems:@[@"整段", @"逐行", @"逐词"]];
    modeSeg.tag = 9104;
    modeSeg.frame = CGRectMake(16, 118, cardBounds.size.width - 32, 32);
    modeSeg.selectedSegmentIndex = [self stOCRSelectMode];
    modeSeg.selectedSegmentTintColor = UIColor.systemBlueColor;
    modeSeg.backgroundColor = UIColor.clearColor; // 整卡一层背景，分段不另叠底
    [modeSeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSFontAttributeName: [UIFont systemFontOfSize:14
                                               weight:UIFontWeightSemibold],
    } forState:UIControlStateSelected];
    [modeSeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.labelColor,
        NSFontAttributeName: [UIFont systemFontOfSize:14],
    } forState:UIControlStateNormal];
    modeSeg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [modeSeg addTarget:self action:@selector(ocrSelectModeChanged:)
      forControlEvents:UIControlEventValueChanged];
    [card addSubview:modeSeg];
    // 逐词词块专用 LayoutManager（圆角块+间隔缝绘制）必须
    // 走正规 TextKit 栈构造（storage->layoutManager->container
    // ->initWithFrame:textContainer:）。#370 用
    // replaceLayoutManager 硬换 UITextView 自建栈的
    // layoutManager，真机正文整段/逐行/逐词全不画字、只剩
    // 白底（预览框没换所以占位字正常，#367 换之前正文
    // 正常）——硬换后新 layoutManager 与 textStorage 的
    // 连接不成立，glyph 根本没画。容器宽跟随文本视图、
    // 高不跟随（长文本滚动），与系统自建栈口径一致。
    NSTextStorage *ocrStorage = [[NSTextStorage alloc] init];
    STOCRWordChipLayoutManager *ocrLayoutManager =
        [[STOCRWordChipLayoutManager alloc] init];
    [ocrStorage addLayoutManager:ocrLayoutManager];
    NSTextContainer *ocrContainer = [[NSTextContainer alloc]
        initWithSize:CGSizeMake(cardBounds.size.width - 32,
                                CGFLOAT_MAX)];
    ocrContainer.widthTracksTextView = YES;
    ocrContainer.heightTracksTextView = NO;
    [ocrLayoutManager addTextContainer:ocrContainer];
    UITextView *tv = [[UITextView alloc]
        initWithFrame:CGRectMake(16, 158, cardBounds.size.width - 32,
                                 cardBounds.size.height - 158 - 16)
        textContainer:ocrContainer];
    // 栈保活：storage/layoutManager 挂 tv 关联对象，卡片
    // 在场期间不释放，免局部变量出作用域后正文又变空白。
    objc_setAssociatedObject(tv, &STOCRTextStackKey,
        @[ocrStorage, ocrLayoutManager],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    tv.tag = 9101;
    tv.editable = NO;
    tv.selectable = YES;
    // 链接/手机号/普通数字标蓝可点（系统蓝+下划线）；
    // 整段点链接/电话弹窗选打开/复制，普通数字点按复制；逐行/逐词只选中。
    // 须在赋 text 前设好，赋文本时才跑检测；长按选字复制不受影响。
    // 链接/电话/普通数字全由 stOCRAttributedText 标注，系统检测关掉
    // 免得冲掉自定义 stnum 链接。
    // 选区手柄/系统选区色调深蓝，配合选区深蓝底白字更明显。
    tv.tintColor = [UIColor colorWithRed:0 green:0.32 blue:0.85 alpha:1];
    tv.dataDetectorTypes = UIDataDetectorTypeNone;
    tv.linkTextAttributes = @{
        NSForegroundColorAttributeName: UIColor.systemBlueColor,
        NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
    };
    tv.delegate = self; // 整段点链接弹窗打开/复制，逐行/逐词只选中不跳转
    tv.font = [UIFont systemFontOfSize:[self stOCRFontSize]];
    // 正文色双保险：attributed 已带 labelColor，textColor 再
    // 明写一遍，免任何路径重标注漏前景色时默认色在白叠底
    // 上看不见（浅色黑字/深色白字跟系统）。
    tv.textColor = UIColor.labelColor;
    tv.attributedText = [self stOCRAttributedText:text
        chipsMode:[self stOCRSelectMode]];
    objc_setAssociatedObject(tv, &STOCRSelectModeKey,
                             @([self stOCRSelectMode]),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 原文存 tv 上，翻译后原文/译文切换键靠它切回原文。
    objc_setAssociatedObject(tv, &STOCRTextKey, text,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(tv, &STOCRShowingTranslatedKey, @NO,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UITapGestureRecognizer *selectTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(ocrTextTapped:)];
    selectTap.name = @"stOCRSelectTap";
    selectTap.enabled = [self stOCRSelectMode] != 0;
    selectTap.cancelsTouchesInView = YES; // 逐行/逐词点选不触发链接跳转
    [tv addGestureRecognizer:selectTap];
    // 逐行/逐词滑选照 HammerIt 原机制（反汇编实证）：
    // UIPan 挂容器（这里是卡片）、delaysTouchesBegan=YES，
    // 其余全默认——不设 delegate 同时识别、不关
    // scrollEnabled、不判方向/速度/边缘。文本区原生滚动
    // pan 与滑选 pan 靠系统仲裁：上下拖滚动赢、跟手带
    // 惯性不改选中，滑选赢按锚点范围选（空白吸附最近
    // 行/词，拖回缩回）。旧的速度门槛/右边缘/按住
    // 0.25 秒/锁滚动/边缘定时器全删。
    // 逐行/逐词关系统选字免抢手势，
    // 整段 selectable 恢复、滑选不收触摸，长按选字/链接原样。
    UIPanGestureRecognizer *selectPan =
        [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(ocrTextPanned:)];
    selectPan.name = @"stOCRSelectPan";
    selectPan.delaysTouchesBegan = YES; // HammerIt 唯一非默认项
    selectPan.delegate = self; // 只做收触摸范围/模式门控
    [card addGestureRecognizer:selectPan];
    tv.selectable = [self stOCRSelectMode] == 0;
    // 正文区不叠白：透明底露下面灰叠层（tag 9142）+
    // 整卡 Prominent；逐词纯白词块浮在上面分得开。
    tv.backgroundColor = UIColor.clearColor;
    // 长文本滚动条常开、指示条贴右缘不压文字；打开卡片
    // 闪一下提示能滚。直接上下滑即滚，不用找滚动条。
    tv.showsVerticalScrollIndicator = YES;
    tv.showsHorizontalScrollIndicator = NO;
    tv.verticalScrollIndicatorInsets = UIEdgeInsetsMake(2, 0, 2, 1);
    tv.decelerationRate = UIScrollViewDecelerationRateNormal;
    tv.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    tv.layer.cornerRadius = 12;
    tv.layer.cornerCurve = kCACornerCurveContinuous;
    tv.layer.borderWidth = 0;
    tv.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // 原文/译文正文区灰叠层（夕熙定：整卡 Prominent，
    // 正文区叠一层灰点区分，不挖洞）：正文框下垫一层
    // 半透灰，frame 由 stOCRLayoutToolbarInCard 同步。
    UIView *bodyGray = [[UIView alloc] initWithFrame:tv.frame];
    bodyGray.tag = 9142;
    bodyGray.backgroundColor = STOCRPreviewGrayColor();
    bodyGray.userInteractionEnabled = NO;
    bodyGray.clipsToBounds = YES;
    bodyGray.layer.cornerRadius = 12;
    bodyGray.layer.cornerCurve = kCACornerCurveContinuous;
    bodyGray.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [card addSubview:bodyGray];
    [card addSubview:tv];
    // 成为 first responder，系统复制菜单尽量也能正常出；
    // 长文本闪一下滚动条，让用户知道右边能拖、能甩动滚动。
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!tv.window) return;
        [tv becomeFirstResponder];
        if (tv.contentSize.height > tv.bounds.size.height + 1)
            [tv flashScrollIndicators];
    });

    // 顶部预览栏（tag 9109）：选中预览置顶整宽显示（无选中
    // 显示占位照常）；标题行（未翻译：复制原文/翻译/复制选中；
    // 已翻译：看原文·看译文/复制所见/复制选中，
    // 加自适应长度的字号滑杆）在预览下方、模式分段
    // 上方，整行可上下拉卡片。
    UIView *bar = [[UIView alloc] initWithFrame:CGRectZero];
    bar.tag = 9109;
    bar.backgroundColor = UIColor.clearColor; // 透明，毛玻璃透出
    bar.layer.cornerRadius = 14;
    bar.layer.cornerCurve = kCACornerCurveContinuous;
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [card addSubview:bar];

    UIButton *smallA = [UIButton buttonWithType:UIButtonTypeSystem];
    smallA.tag = 9110;
    [smallA setTitle:@"A" forState:UIControlStateNormal];
    smallA.titleLabel.font =
        [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [smallA setTitleColor:UIColor.secondaryLabelColor
                 forState:UIControlStateNormal];
    smallA.accessibilityLabel = @"减小字号";
    [smallA addTarget:self action:@selector(ocrFontStepTapped:)
     forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:smallA];
    UISlider *fontSlider = [[UISlider alloc] initWithFrame:CGRectZero];
    fontSlider.tag = 9103;
    fontSlider.minimumValue = 12;
    fontSlider.maximumValue = 22;
    fontSlider.value = [self stOCRFontSize];
    fontSlider.minimumTrackTintColor = UIColor.systemBlueColor;
    fontSlider.accessibilityLabel = @"文字大小";
    fontSlider.accessibilityValue =
        [NSString stringWithFormat:@"%ld",
         (long)llround(fontSlider.value)];
    [fontSlider addTarget:self action:@selector(ocrFontSliderChanged:)
         forControlEvents:UIControlEventValueChanged];
    [card addSubview:fontSlider];
    UIButton *bigA = [UIButton buttonWithType:UIButtonTypeSystem];
    bigA.tag = 9111;
    [bigA setTitle:@"A" forState:UIControlStateNormal];
    bigA.titleLabel.font =
        [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    [bigA setTitleColor:UIColor.secondaryLabelColor
               forState:UIControlStateNormal];
    bigA.accessibilityLabel = @"增大字号";
    [bigA addTarget:self action:@selector(ocrFontStepTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:bigA];
    [card addSubview:STOCRCaptionLabel(
        [NSString stringWithFormat:@"字号 %ld",
         (long)llround(fontSlider.value)], CGRectZero, 9126)];

    // 复制选中键（标题行、复制所见键右边，默认隐藏、有选中文字
    // 才出现）：与整行图标同款（透明底+蓝双调图标+注释），
    // 逐行/逐词注释带「复制N行/N词」计数，整段注释「复制选中」。
    // 位置由 stOCRLayoutToolbarInCard 按可见键依次排。
    UIButton *selCopy = [UIButton buttonWithType:UIButtonTypeSystem];
    selCopy.tag = 9105;
    selCopy.hidden = YES;
    [selCopy setImage:STOCRDuotoneIcon(@"copy", UIColor.systemBlueColor)
             forState:UIControlStateNormal];
    selCopy.tintColor = UIColor.systemBlueColor;
    selCopy.backgroundColor = UIColor.clearColor; // 图标键透明底，与卡片毛玻璃一致（夕熙定，不要白背景）
    selCopy.layer.cornerRadius = 10;
    selCopy.layer.cornerCurve = kCACornerCurveContinuous;
    selCopy.accessibilityLabel = @"复制选中文字";
    [selCopy addTarget:self action:@selector(ocrCopySelectionTapped:)
      forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:selCopy];
    UILabel *selCopyCaption = STOCRCaptionLabel(
        @"复制选中", CGRectZero, 9140);
    selCopyCaption.hidden = YES; // 与复制选中键同步出现/隐藏
    [card addSubview:selCopyCaption];
    // 选中文字预览（照 HammerIt）：卡片顶部常驻可滚动文本框，
    // 无选中显示占位「选中文字在此处预览」，有选中实时显示
    // 将要复制的全部文字；拖动滚动看全，点按展开/收回，
    // 不再两行截断看不全。
    // 选中预览灰叠层（夕熙定：整卡 Prominent，预览区
    // 叠一层灰点区分，不挖洞）：预览框下垫一层半透灰，
    // 与看原文/看译文共用此框此层；frame 由
    // stOCRLayoutToolbarInCard 与预览框同步。
    UIView *previewGray = [[UIView alloc] initWithFrame:CGRectZero];
    previewGray.tag = 9141;
    previewGray.backgroundColor = STOCRPreviewGrayColor();
    previewGray.userInteractionEnabled = NO;
    previewGray.clipsToBounds = YES;
    previewGray.layer.cornerRadius = 10;
    previewGray.layer.cornerCurve = kCACornerCurveContinuous;
    [bar addSubview:previewGray];
    UITextView *selPreview = [[UITextView alloc] initWithFrame:CGRectZero];
    selPreview.tag = 9113;
    selPreview.font = [UIFont systemFontOfSize:[self stOCRFontSize]];
    selPreview.text = @"选中文字在此处预览";
    selPreview.textColor = UIColor.secondaryLabelColor;
    // 预览无边框线条、不叠白，透明底露下面灰叠层，
    // 圆角 10 与灰叠层同形定界。
    selPreview.backgroundColor = UIColor.clearColor;
    selPreview.layer.cornerRadius = 10;
    selPreview.layer.cornerCurve = kCACornerCurveContinuous;
    selPreview.layer.borderWidth = 0;
    selPreview.editable = NO;
    selPreview.selectable = NO;
    selPreview.scrollEnabled = YES;
    // 框内拖动恒归预览自己滚动/回弹，不被 sheet 拖档抢走。
    selPreview.alwaysBounceVertical = YES;
    selPreview.showsVerticalScrollIndicator = YES;
    selPreview.textContainerInset = UIEdgeInsetsMake(8, 10, 8, 10);
    selPreview.textContainer.lineFragmentPadding = 0;
    UITapGestureRecognizer *previewTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(ocrPreviewTapped:)];
    previewTap.name = @"stOCRPreviewTap";
    // 点按展开不取消/延迟预览的滚动触摸：拖动即滚动，
    // 无位移松手才算点按展开/收回。
    previewTap.cancelsTouchesInView = NO;
    previewTap.delaysTouchesBegan = NO;
    [selPreview addGestureRecognizer:previewTap];
    [bar addSubview:selPreview];

    BOOL translateOn = STTranslateServiceValue() != STTranslateServiceOff;
    // 标题行图标（原「识别文字」标题已删）：复制原文（全选复制）/
    // 翻译（回填后看原文·看译文在前、此键变复制所见在其右边，
    // 复制原文独立键隐藏），
    // 从左排起，无关闭键（下拉关闭）。
    UIButton *copy = [UIButton buttonWithType:UIButtonTypeSystem];
    copy.tag = 9107;
    copy.frame = CGRectMake(12, 14, 42, 34);
    [copy setImage:STOCRDuotoneIcon(@"copy", UIColor.systemBlueColor)
          forState:UIControlStateNormal];
    copy.backgroundColor = UIColor.clearColor; // 图标键透明底，与卡片毛玻璃一致（夕熙定，不要白背景）
    copy.layer.cornerRadius = 10;
    copy.layer.cornerCurve = kCACornerCurveContinuous;
    copy.accessibilityLabel = translateOn ? @"复制原文" : @"复制全部";
    objc_setAssociatedObject(copy, &STOCRTextKey, text,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    [copy addTarget:self action:@selector(ocrCopyTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:copy];
    [card addSubview:STOCRCaptionLabel(
        translateOn ? @"复制原文" : @"复制全部",
        CGRectMake(10, 48, 46, 12), 9121)];

    if (translateOn) {
        // 翻译图标键（蓝）：点按翻译，长按弹系统弹窗切换目标语言；
        // 翻译成功后此键改复制所见（随显示复制译文/原文）并排到
        // 看原文/看译文右边（长按切语言仍可用，选完重译）。
        UIButton *translate = [UIButton buttonWithType:UIButtonTypeSystem];
        translate.tag = 9102;
        translate.frame = CGRectMake(58, 14, 42, 34);
        [translate setImage:STOCRDuotoneIcon(@"translate",
                                             UIColor.systemGreenColor)
                   forState:UIControlStateNormal];
        translate.backgroundColor = UIColor.clearColor; // 图标键透明底，与卡片毛玻璃一致（夕熙定，不要白背景）
        translate.layer.cornerRadius = 10;
        translate.layer.cornerCurve = kCACornerCurveContinuous;
        translate.accessibilityLabel = @"翻译";
        translate.accessibilityHint = @"长按切换目标语言";
        objc_setAssociatedObject(translate, &STOCRTextKey, text,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        [translate addTarget:self action:@selector(ocrTranslateTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        UILongPressGestureRecognizer *translateLongPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(ocrTranslateLongPressed:)];
        translateLongPress.minimumPressDuration = 0.45;
        translateLongPress.cancelsTouchesInView = YES;
        [translate addGestureRecognizer:translateLongPress];
        [card addSubview:translate];
        [card addSubview:STOCRCaptionLabel(
            @"翻译", CGRectMake(56, 48, 46, 12), 9122)];
        // 看原文/看译文切换图标键：没翻译时不出现、不占位
        // （字号滑杆随之拉长），翻译成功后排标题行首位出现，
        // 复制所见键紧跟其右边。
        UIButton *toggle = [UIButton buttonWithType:UIButtonTypeSystem];
        toggle.tag = 9108;
        toggle.frame = CGRectMake(104, 14, 42, 34);
        // 粗体双调 move-horizontal，与整行图标同风格。
        [toggle setImage:STOCRDuotoneIcon(@"moveh",
                                          UIColor.systemBlueColor)
                forState:UIControlStateNormal];
        toggle.hidden = YES;
        toggle.enabled = NO;
        toggle.backgroundColor = UIColor.clearColor; // 图标键透明底，与卡片毛玻璃一致（夕熙定，不要白背景）
        toggle.layer.cornerRadius = 10;
        toggle.layer.cornerCurve = kCACornerCurveContinuous;
        toggle.accessibilityLabel = @"看原文";
        [toggle addTarget:self action:@selector(ocrToggleOriginalTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:toggle];
        UILabel *toggleCaption = STOCRCaptionLabel(
            @"看原文", CGRectMake(102, 48, 46, 12), 9123);
        toggleCaption.hidden = YES; // 与看原文键同步出现/隐藏
        [card addSubview:toggleCaption];
    }
    [self stOCRLayoutToolbarInCard:card];
    // 动作条翻译直达：默认显示译文、看原文键在前、复制所见
    // （复制译文）在其右边。提示（翻译失败原因等）随 sheet 出。
    if (translated.length)
        [self stOCRApplyTranslated:translated original:text
                            inCard:card];
    if (notice.length) [self showToast:notice];
}

// OCR 卡片原文/译文切换：显示哪边只显示哪边（不再原文译文
// 拼一段），切换图标键无障碍名写目标边（看原文/看译文）。
- (void)stOCRShowTranslated:(BOOL)showTranslated inCard:(UIView *)card {
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return;
    NSString *original = objc_getAssociatedObject(tv, &STOCRTextKey);
    NSString *translated = objc_getAssociatedObject(tv, &STOCRTranslatedKey);
    NSString *shown = showTranslated ? translated : original;
    if (!shown.length) return;
    objc_setAssociatedObject(tv, &STOCRShowingTranslatedKey,
                             @(showTranslated),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 切边清逐行/逐词蓝底、自由选区与工具栏复制键，免得旧范围
    // 落到另一边文本上错位；滑选状态与分词缓存一并清。
    [self stOCRDragSelectEndForTextView:tv];
    objc_setAssociatedObject(tv, &STOCRTokenCacheKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tv, &STOCRHighlightRangeKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tv, &STOCRFreeSelPaintKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    tv.attributedText = [self stOCRAttributedText:shown
        chipsMode:[objc_getAssociatedObject(tv, &STOCRSelectModeKey)
                      integerValue]];
    tv.selectedRange = NSMakeRange(0, 0);
    tv.contentOffset = CGPointZero;
    UIButton *selCopy = (UIButton *)[card viewWithTag:9105];
    if ([selCopy isKindOfClass:[UIButton class]]) selCopy.hidden = YES;
    UIButton *toggle = (UIButton *)[card viewWithTag:9108];
    if ([toggle isKindOfClass:[UIButton class]]) {
        // 已有译文：看原文键这才出现（没翻译时隐藏不占位）。
        toggle.hidden = NO;
        toggle.enabled = YES;
        toggle.alpha = 1;
        toggle.tintColor = UIColor.systemBlueColor;
        toggle.accessibilityLabel = showTranslated ? @"看原文" : @"看译文";
        UILabel *toggleCaption = (UILabel *)[card viewWithTag:9123];
        if ([toggleCaption isKindOfClass:[UILabel class]])
            toggleCaption.text = toggle.accessibilityLabel;
    }
    // 复制键跟当前显示走：看译文时复制译文、看原文时复制
    // 原文；复制原文独立键隐藏不保留（夕熙定）。
    UIButton *copyFollow = (UIButton *)[card viewWithTag:9102];
    if ([copyFollow isKindOfClass:[UIButton class]] &&
        [objc_getAssociatedObject(copyFollow, &STOCRTranslatedKey) length]) {
        copyFollow.accessibilityLabel =
            showTranslated ? @"复制译文" : @"复制原文";
        UILabel *copyCaption = (UILabel *)[card viewWithTag:9122];
        if ([copyCaption isKindOfClass:[UILabel class]])
            copyCaption.text = copyFollow.accessibilityLabel;
    }
    UIView *copyOriginal = [card viewWithTag:9107];
    if (copyOriginal) copyOriginal.hidden = YES;
    [self stOCRLayoutToolbarInCard:card];
}

- (void)ocrToggleOriginalTapped:(UIButton *)sender {
    UIView *card = [self stOCRCardForView:sender];
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return;
    BOOL showingTranslated =
        [objc_getAssociatedObject(tv, &STOCRShowingTranslatedKey) boolValue];
    [self stOCRShowTranslated:!showingTranslated inCard:card];
}

// 翻译成功统一回填（面板内翻译键、动作条翻译键两路共用）：
// 原文/译文存 tv，默认显示译文，标题行看原文键在前出现、
// 原翻译键改复制所见排其右边，复制原文独立键隐藏；复制键
// 跟当前显示走（看译文复制译文、看原文复制原文）。
- (void)stOCRApplyTranslated:(NSString *)translated
                    original:(NSString *)original
                      inCard:(UIView *)card {
    if (!card || !translated.length) return;
    UITextView *tv = (UITextView *)[card viewWithTag:9101];
    if (![tv isKindOfClass:[UITextView class]]) return;
    objc_setAssociatedObject(tv, &STOCRTextKey, original,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(tv, &STOCRTranslatedKey, translated,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    UIButton *translate = (UIButton *)[card viewWithTag:9102];
    if ([translate isKindOfClass:[UIButton class]]) {
        objc_setAssociatedObject(translate, &STOCRTranslatedKey, translated,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        // 原翻译键改复制所见（默认显示译文即复制译文，切换
        // 显示时 stOCRShowTranslated 同步改注释），排看原文右边。
        [translate setImage:STOCRDuotoneIcon(@"copy",
                                             UIColor.systemBlueColor)
                   forState:UIControlStateNormal];
        translate.accessibilityLabel = @"复制译文";
        UILabel *translateCaption = (UILabel *)[card viewWithTag:9122];
        if ([translateCaption isKindOfClass:[UILabel class]])
            translateCaption.text = @"复制译文";
        translate.alpha = 1;
    }
    UIButton *toggle = (UIButton *)[card viewWithTag:9108];
    if ([toggle isKindOfClass:[UIButton class]]) {
        toggle.hidden = NO; // 有译文才出现看原文键（标题行首位）
        toggle.enabled = YES;
        toggle.alpha = 1;
        toggle.tintColor = UIColor.systemBlueColor;
    }
    // 标题行换位带动画：看原文/看译文滑到首位、复制所见
    // 滑到其右边、复制原文独立键隐藏、滑杆同步，不硬跳。
    [UIView animateWithDuration:0.25 animations:^{
        [self stOCRLayoutToolbarInCard:card];
        [self stOCRShowTranslated:YES inCard:card];
    }];
}

- (void)ocrCopyTapped:(UIButton *)sender {
    NSString *text = objc_getAssociatedObject(sender, &STOCRTextKey);
    if (text.length) UIPasteboard.generalPasteboard.string = text;
    [self dismissPanel];
    if (text.length) [self showSuccessToast:@"已复制"];
}

// 翻译图标长按：系统弹窗（action sheet）切换目标语言，自动
// 中英（默认，第一项）+ 19 种固定语言带 ✓ 标当前，存同一
// 偏好与设置页同步；已翻译过则选完按新
// 语言立即重译，没翻译只存语言等点按翻译时生效。
- (void)ocrTranslateLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIButton *button = (UIButton *)gesture.view;
    if (![button isKindOfClass:[UIButton class]] || !button.enabled ||
        _translateInFlight)
        return;
    // 记长按时刻：松手若仍触发点按，ocrTranslateTapped: 凭此忽略。
    objc_setAssociatedObject(button, &STOCRLongPressKey, [NSDate date],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    STSessionAlertController *sheet = [STSessionAlertController
        alertControllerWithTitle:@"目标语言"
                         message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSString *> *titles = STTranslateTargetTitles();
    NSInteger current = STTranslateTargetValue();
    __weak typeof(self) weakSelf = self;
    __weak UIButton *weakButton = button;
    for (NSNumber *value in STTranslateTargetDisplayOrder()) {
        NSInteger i = value.integerValue;
        NSString *title = i == current
            ? [@"✓ " stringByAppendingString:titles[(NSUInteger)i]]
            : titles[(NSUInteger)i];
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) {
                CFPreferencesSetAppValue(ST_TRANSLATE_TARGET_KEY,
                    (__bridge CFPropertyListRef)@(i), ST_DOMAIN);
                CFPreferencesAppSynchronize(ST_DOMAIN);
                STSnapManager *strong = weakSelf;
                UIButton *btn = weakButton;
                if (!strong || !btn) return;
                [strong showProgressToast:[NSString stringWithFormat:
                    @"目标语言：%@", titles[(NSUInteger)i]]];
                // 已有译文：清掉旧译文标记、图标恢复翻译，按新语言重译。
                if ([objc_getAssociatedObject(btn, &STOCRTranslatedKey)
                        length]) {
                    objc_setAssociatedObject(btn, &STOCRTranslatedKey, nil,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(btn, &STOCRLongPressKey, nil,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [btn setImage:STOCRDuotoneIcon(@"translate",
                                                   UIColor.systemGreenColor)
                         forState:UIControlStateNormal];
                    btn.accessibilityLabel = @"翻译";
                    UILabel *caption = (UILabel *)
                        [[strong stOCRCardForView:btn] viewWithTag:9122];
                    if ([caption isKindOfClass:[UILabel class]])
                        caption.text = @"翻译";
                    [strong ocrTranslateTapped:btn];
                }
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = button;
        sheet.popoverPresentationController.sourceRect = button.bounds;
    }
    if (![self presentViewController:sheet])
        [self showToast:@"无法打开菜单"];
}

- (void)ocrTranslateTapped:(UIButton *)sender {
    // 长按切语言松手误触的点按忽略（1 秒内）。
    NSDate *longPressedAt =
        objc_getAssociatedObject(sender, &STOCRLongPressKey);
    if (longPressedAt &&
        [longPressedAt timeIntervalSinceNow] > -1.0)
        return;
    // 翻译完成后该按钮变为复制所见：跟当前显示走，看译文
    // 复制译文、看原文复制原文（夕熙定，不保留独立复制键）。
    NSString *translated = objc_getAssociatedObject(sender, &STOCRTranslatedKey);
    if (translated.length) {
        UIView *card = [self stOCRCardForView:sender];
        UITextView *tv = (UITextView *)[card viewWithTag:9101];
        BOOL showingTranslated = ![tv isKindOfClass:[UITextView class]] ||
            [objc_getAssociatedObject(tv, &STOCRShowingTranslatedKey)
                boolValue];
        NSString *original =
            objc_getAssociatedObject(sender, &STOCRTextKey);
        UIPasteboard.generalPasteboard.string =
            showingTranslated ? translated : original;
        [self dismissPanel];
        [self showSuccessToast:showingTranslated ? @"已复制译文" : @"已复制原文"];
        return;
    }
    NSString *text = objc_getAssociatedObject(sender, &STOCRTextKey);
    if (!text.length || !sender.enabled || _translateInFlight) return;
    if (STTranslateServiceValue() == STTranslateServiceSystem) {
        // 系统翻译走系统弹窗（不回传译文）：弹窗盖在卡片
        // 上看/复制译文，关掉回卡片原文；按钮不切「复制
        // 译文」、看原文键不出现（没有回填译文），长按切的
        // 目标语言对弹窗不生效（弹窗记自己上次的语言）。
        // 弹窗打不开（本地兜底卡/宿主未注入等）：明说并改用
        // 原生翻译回填本卡（原生失败进兜底链、原因 toast），
        // 不只报一句打开失败。
        __weak typeof(self) weakSelf = self;
        __weak UIButton *weakSender = sender;
        void (^popupFail)(void) = ^{
            STSnapManager *mgr = weakSelf;
            if (!mgr) return;
            [mgr showToast:@"Apple Translate（弹窗）在此界面打不开，已改用原生翻译"];
            STTranslateTextInPlace(text,
                ^(NSString *result, NSString *error) {
                STSnapManager *mgr2 = weakSelf;
                UIButton *btn = weakSender;
                if (!mgr2 || !btn) return;
                if (result.length) {
                    if (error.length) [mgr2 showToast:error];
                    [mgr2 stOCRApplyTranslated:result original:text
                                        inCard:[mgr2 stOCRCardForView:btn]];
                } else {
                    [mgr2 showToast:error.length ? error : @"翻译失败"];
                }
            });
        };
        [self stPresentSystemTranslationPopup:text
                                   sourceView:[self stOCRCardForView:sender] ?: sender
                                       onFail:popupFail];
        return;
    }
    _translateInFlight = YES; // 连点守卫（按钮禁用之外再加一层）
    sender.enabled = NO;
    sender.alpha = 0.35; // 图标键翻译中变淡
    sender.accessibilityLabel = @"翻译中";
    UILabel *translateCaption = (UILabel *)
        [[self stOCRCardForView:sender] viewWithTag:9122];
    if ([translateCaption isKindOfClass:[UILabel class]])
        translateCaption.text = @"翻译中";
    // 代次 + 面板身份双防护：关面板/新请求后旧回调不回填、不 toast。
    NSUInteger generation = _ocrGeneration;
    UIView *panel = _panelView ?: _ocrHostSheetVC.view;
    __weak typeof(self) weakSelf = self;
    __weak UIButton *weakButton = sender;
    STTranslateText(text, ^(NSString *result, NSString *errorMessage) {
        STSnapManager *strong = weakSelf;
        UIButton *button = weakButton;
        if (!strong || generation != strong->_ocrGeneration ||
            (strong->_panelView ?: strong->_ocrHostSheetVC.view) != panel)
            return;
        strong->_translateInFlight = NO;
        if (!button) return;
        button.enabled = YES;
        button.alpha = 1;
        if (result.length && errorMessage.length)
            [strong showToast:errorMessage];
        if (!result.length) {
            // 长按重译失败且旧译文还在：恢复复制所见键（注释随
            // 当前显示），不把标题行留在无复制键状态；无旧译文
            // 才恢复「翻译」。
            UIView *failCard = [strong stOCRCardForView:button];
            UITextView *failTV =
                (UITextView *)[failCard viewWithTag:9101];
            NSString *oldTranslated =
                [failTV isKindOfClass:[UITextView class]]
                ? objc_getAssociatedObject(failTV, &STOCRTranslatedKey)
                : nil;
            UILabel *caption = (UILabel *)[failCard viewWithTag:9122];
            if (oldTranslated.length) {
                objc_setAssociatedObject(button, &STOCRTranslatedKey,
                                         oldTranslated,
                                         OBJC_ASSOCIATION_COPY_NONATOMIC);
                [button setImage:STOCRDuotoneIcon(@"copy",
                                                  UIColor.systemBlueColor)
                        forState:UIControlStateNormal];
                BOOL showingTranslated =
                    [objc_getAssociatedObject(failTV,
                        &STOCRShowingTranslatedKey) boolValue];
                button.accessibilityLabel =
                    showingTranslated ? @"复制译文" : @"复制原文";
                if ([caption isKindOfClass:[UILabel class]])
                    caption.text = button.accessibilityLabel;
            } else {
                button.accessibilityLabel = @"翻译";
                if ([caption isKindOfClass:[UILabel class]])
                    caption.text = @"翻译";
            }
            [strong showToast:errorMessage.length ? errorMessage : @"翻译失败"];
            return;
        }
        [strong stOCRApplyTranslated:result original:text
                              inCard:[strong stOCRCardForView:button]];
    });
}

- (void)runScan:(UIImage *)image inRect:(CGRect)rect {
    if (!image.CGImage || _scanInFlight) return; // 连点守卫
    _scanInFlight = YES;
    [self showScanLineInRect:rect];
    // 扫码走 stocrtool 守护进程（串行队列+单飞，反色兜底在守护
    // 子进程内，守护不在只 toast）。
    __weak typeof(self) weakSelf = self;
    STScanBarcodes(image, ^(NSArray<NSString *> *payloads, NSString *message) {
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        [strong hideScanLine];
        strong->_scanInFlight = NO;
        if (!payloads.count) {
            [strong showToast:message ?: @"未识别到条码/二维码，请框住完整的码再试"];
            return;
        }
        NSString *payload = [payloads componentsJoinedByString:@"\n"];
        UIPasteboard.generalPasteboard.string = payload;
        NSString *first = [payloads.firstObject
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        // 所有 App scheme 都可跳转，不设白名单：单个码内容形如
        // scheme:...（scheme 以字母开头、后接字母/数字/+.-，至少
        // 2 字符，冒号后非空，整体无空白）即弹窗打开/仅复制，
        // 网页/支付宝/微信/任意第三方 App scheme 一视同仁，跳转
        // 失败（没装对应 App）toast 已复制。纯文本、纯数字只复制：
        // 12:30 以数字开头、"说明: 文字"含空白，都不会误判。
        // 仅排除非 App 链接的结构化载荷（WIFI:/BEGIN:/MECARD:，
        // 复制更合适）与危险/内部 scheme（file/data/javascript/
        // blob/about/stnum），其余一律放行。
        NSString *scanScheme = nil;
        NSRange colon = [first rangeOfString:@":"];
        BOOL hasWhitespace = [first rangeOfCharacterFromSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound;
        if (payloads.count == 1 && !hasWhitespace &&
            colon.location != NSNotFound && colon.location >= 2 &&
            colon.location + 1 < first.length) {
            NSString *candidate = [first substringToIndex:colon.location];
            BOOL valid = YES;
            for (NSUInteger i = 0; i < candidate.length; i++) {
                unichar c = [candidate characterAtIndex:i];
                BOOL alpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
                BOOL digit = (c >= '0' && c <= '9');
                if (i == 0 ? !alpha
                           : !(alpha || digit || c == '+' || c == '.' || c == '-')) {
                    valid = NO;
                    break;
                }
            }
            if (valid) {
                NSString *lower = candidate.lowercaseString;
                static NSSet<NSString *> *excludedSchemes;
                static dispatch_once_t onceExcluded;
                dispatch_once(&onceExcluded, ^{
                    excludedSchemes = [NSSet setWithObjects:
                        @"wifi", @"begin", @"mecard",
                        @"file", @"data", @"javascript",
                        @"blob", @"about", @"stnum", nil];
                });
                if (![excludedSchemes containsObject:lower])
                    scanScheme = lower;
            }
        }
        NSURL *scanURL = scanScheme ? [NSURL URLWithString:first] : nil;
        if (scanScheme && !scanURL) {
            NSString *encoded = [first
                stringByAddingPercentEncodingWithAllowedCharacters:
                    NSCharacterSet.URLQueryAllowedCharacterSet];
            if (encoded) scanURL = [NSURL URLWithString:encoded];
        }
        BOOL isURL = scanScheme && scanURL &&
            [scanURL.scheme.lowercaseString isEqualToString:scanScheme];
        if (!isURL) {
            NSString *shown = payload.length > 40
                ? [[payload substringToIndex:40] stringByAppendingString:@"…"]
                : payload;
            [strong showSuccessToast:[NSString stringWithFormat:@"已复制：%@", shown]];
            return;
        }
        STSessionAlertController *alert = [STSessionAlertController
            alertControllerWithTitle:@"识别到链接"
                             message:first
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"打开"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *a) {
              // 点打开先结束框选会话（贴图保留）再跳转；内容已先
              // 复制到粘贴板，跳转失败 toast 未安装该软件。
              [strong closePanelAndCropForExternalJump];
              if (!scanURL) {
                  [strong showToast:@"未安装该软件，已复制链接"];
                  [strong refreshWindowVisibility];
                  return;
              }
              [UIApplication.sharedApplication openURL:scanURL
                                               options:@{}
                                     completionHandler:^(BOOL ok) {
                  if (!ok) [strong showToast:@"未安装该软件，已复制链接"];
                  [strong refreshWindowVisibility];
              }];
          }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"仅复制"
            style:UIAlertActionStyleCancel
          handler:^(UIAlertAction *a) {
              [strong showSuccessToast:@"已复制链接"];
          }]];
        if (![strong presentViewController:alert])
            [strong showSuccessToast:@"已复制链接"];
    });
}

// ---------- Darwin 通知入口（CC 模块等价物） ----------


// ------------------------------------------------ Sileo/Saily 长按翻译
// 夕熙 2027-01-02 恢复（2026-12-31 曾删）：在 Sileo/Saily 里
// 长按插件描述/更新日志，译文用 OCR 同款卡片显示（真 sheet
// 50%/90% 两档、看原文/看译文、整段/逐行/逐词、复制所见、
// 字号滑杆全复用 stOCRPresentHostSheet），翻译走已选服务、
// 回退明说（STTranslateTextForCard）。开关在翻译服务页
// 「SILEO/SAILY」组默认开，关掉立即失效，总开关关不触发；
// 其它 App 不装手势、不受影响。
- (BOOL)stIsSileoSailyProcess {
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier
        .lowercaseString ?: @"";
    NSString *process = NSProcessInfo.processInfo.processName
        .lowercaseString ?: @"";
    return [bundle containsString:@"sileo"] ||
           [bundle containsString:@"saily"] ||
           [process containsString:@"sileo"] ||
           [process containsString:@"saily"];
}
- (void)stInstallSileoSailyTranslateIfNeeded {
    if (![self stIsSileoSailyProcess]) return;
    // +load 时窗口还没建：App 活跃/窗口成 key/窗口可见三路
    // 复查挂载（任一命中即查，已挂对窗不重复挂）。旧版只等
    // DidBecomeActive 且经 stHostTopViewController fallback
    // latch 到非 key 窗，之后真 key 窗出现也不重挂，长按
    // 落在没手势的窗上全程无反应。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center =
            NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[
                 UIApplicationDidBecomeActiveNotification,
                 UIWindowDidBecomeKeyNotification,
                 UIWindowDidBecomeVisibleNotification])
            [center addObserver:self
                selector:@selector(stAttachSileoSailyLongPress)
                    name:name object:nil];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [self stAttachSileoSailyLongPress];
    });
}
// 只认前台活跃 scene 的 key window，不 fallback 到任意窗：
// 非 key 窗（键盘/弹窗/过渡窗）latch 住就再也挂不到主窗。
- (UIWindow *)stSileoKeyWindow {
    for (UIScene *scene in
         UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen != UIScreen.mainScreen ||
            windowScene.activationState !=
                UISceneActivationStateForegroundActive)
            continue;
        for (UIWindow *candidate in windowScene.windows)
            if (candidate.isKeyWindow) return candidate;
    }
    return nil;
}
- (void)stAttachSileoSailyLongPress {
    if (![self stIsSileoSailyProcess]) return;
    UIWindow *window = [self stSileoKeyWindow];
    if (!window) return; // 等 DidBecomeKey/Visible/Active 复查
    if (_sileoLongPress && _sileoLongPress.view == window &&
        _sileoWindow == window)
        return; // 已挂对窗不重复挂
    if (!_sileoLongPress) {
        _sileoLongPress = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self
                    action:@selector(stSileoSailyLongPress:)];
        _sileoLongPress.minimumPressDuration = 0.45;
        _sileoLongPress.name = @"stSileoTranslate";
        // 收触摸不再先验取字（见 shouldReceiveTouch）；识别后
        // 吞掉松手免误点进包，与 Sileo/网页自带长按及滚动
        // pan simultaneous 并行，菜单照常出、不被抢。
        _sileoLongPress.cancelsTouchesInView = YES;
        _sileoLongPress.delegate = self;
    }
    [_sileoLongPress.view removeGestureRecognizer:_sileoLongPress];
    [window addGestureRecognizer:_sileoLongPress];
    _sileoWindow = window;
}
// 长按点下的可译文本（原生视图同步取）：递归全窗找包含触点
// 的 UILabel/UITextView（非编辑）与无障碍 label/value。旧版
// 只沿 hitTest 链向上找：UILabel 默认不可交互、hitTest 直接
// 跳过它，标签是命中视图的子/兄弟不是祖先，永远找不到；
// Sileo 新版描述是 SwiftUI Text、根本没有 UILabel，只能从
// 无障碍 label/value 取（frame 是屏幕坐标，换算回窗，按钮
// trait 排除）。候选取触点下最小面积者（最贴合长按位置）；
// cell 内 <80 字单行仍拒绝（outRejectedShort 标记，调用方
// 静默不抢包列表菜单）；控件拒绝；网页 depiction 返回 nil
// 并经 outWebView 交调用方异步 JS 取字。
- (NSString *)stSileoTextAtPoint:(CGPoint)point
                        inWindow:(UIWindow *)window
                         webView:(UIView **)outWebView
                   rejectedShort:(BOOL *)outRejectedShort {
    if (outWebView) *outWebView = nil;
    if (outRejectedShort) *outRejectedShort = NO;
    UIView *hit = [window hitTest:point withEvent:nil];
    Class webClass = NSClassFromString(@"WKWebView");
    for (UIView *view = hit; view && view != window;
         view = view.superview) {
        if (webClass && [view isKindOfClass:webClass]) {
            if (outWebView) *outWebView = view;
            return nil;
        }
        if ([view isKindOfClass:UIControl.class]) {
            if (outRejectedShort) *outRejectedShort = YES;
            return nil; // 控件不译（shouldReceiveTouch 已先拒）
        }
    }
    CGPoint screenPoint = [window convertPoint:point toWindow:nil];
    __block NSString *best = nil;
    __block CGFloat bestArea = CGFLOAT_MAX;
    __block BOOL rejectedShort = NO;
    void (^consider)(NSString *, CGRect, BOOL) =
        ^(NSString *raw, CGRect frame, BOOL inCell) {
        if (!raw.length || CGRectIsEmpty(frame) ||
            !CGRectContainsPoint(frame, point))
            return;
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!trimmed.length) return;
        if (inCell && trimmed.length < 80 &&
            ![trimmed containsString:@"\n"]) {
            rejectedShort = YES; // 包列表短简介：不抢长按菜单
            return;
        }
        if (trimmed.length < 8) return;
        CGFloat area = frame.size.width * frame.size.height;
        // 触点下最小的文字块最贴合长按位置；同面积取更长。
        if (area < bestArea ||
            (area == bestArea && trimmed.length > best.length)) {
            bestArea = area;
            best = trimmed.length > 8000
                ? [trimmed substringToIndex:8000] : trimmed;
        }
    };
    // 无障碍元素（SwiftUI Text）：frame 是屏幕坐标，换算回窗。
    void (^considerAX)(id, BOOL) = ^(id element, BOOL inCell) {
        if (![element respondsToSelector:
                @selector(accessibilityLabel)])
            return;
        CGRect axFrame = [element respondsToSelector:
            @selector(accessibilityFrame)]
            ? [element accessibilityFrame] : CGRectZero;
        if (CGRectIsEmpty(axFrame) ||
            !CGRectContainsPoint(axFrame, screenPoint))
            return;
        CGRect frame = [window convertRect:axFrame fromWindow:nil];
        NSString *label = [element accessibilityLabel];
        consider(label, frame, inCell);
        NSString *value = [element respondsToSelector:
            @selector(accessibilityValue)]
            ? [element accessibilityValue] : nil;
        if (value.length > label.length)
            consider(value, frame, inCell);
    };
    __block void (^walkAX)(id, BOOL, NSInteger);
    void (^walkAXImpl)(id, BOOL, NSInteger) =
        ^(id element, BOOL inCell, NSInteger depth) {
        if (!element || depth > 12) return;
        UIAccessibilityTraits traits = [element
            respondsToSelector:@selector(accessibilityTraits)]
            ? [element accessibilityTraits] : 0;
        if (traits & UIAccessibilityTraitButton)
            return; // 按钮元素及其子文字不译
        considerAX(element, inCell);
        NSArray *children = [element respondsToSelector:
            @selector(accessibilityElements)]
            ? [element accessibilityElements] : nil;
        for (id child in children)
            walkAX(child, inCell, depth + 1);
    };
    walkAX = walkAXImpl;
    __block void (^walk)(UIView *, BOOL, NSInteger);
    void (^walkImpl)(UIView *, BOOL, NSInteger) =
        ^(UIView *view, BOOL inCell, NSInteger depth) {
        if (!view || depth > 40 || view.hidden ||
            view.alpha < 0.01 || view == self->_toastLabel)
            return; // 咱们自己的 toast 胶囊不算可译文字
        CGRect frame = [view convertRect:view.bounds
                                   toView:window];
        BOOL contains = CGRectContainsPoint(frame, point);
        // 控件/可编辑文本框整棵子树拒绝（按钮内标签不译）。
        if (contains && view != window &&
            ([view isKindOfClass:UIControl.class] ||
             ([view isKindOfClass:UITextView.class] &&
              ((UITextView *)view).editable)))
            return;
        BOOL isCell = [view isKindOfClass:UITableViewCell.class] ||
            [view isKindOfClass:UICollectionViewCell.class];
        BOOL cell = inCell || isCell;
        if (webClass && [view isKindOfClass:webClass] && contains) {
            if (outWebView && !*outWebView) *outWebView = view;
            return;
        }
        NSString *text = nil;
        if ([view isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)view;
            text = label.text.length ? label.text
                                     : label.attributedText.string;
        } else if ([view isKindOfClass:UITextView.class]) {
            UITextView *textView = (UITextView *)view;
            text = textView.text.length
                ? textView.text : textView.attributedText.string;
        }
        if (text.length) consider(text, frame, cell);
        // SwiftUI/自绘文字走无障碍；原生标签已取到就不重复，
        // cell 本身的合并无障碍 label 不取（整行拼读会误译
        // 包列表），cell 内子视图/子元素照常。
        if (!text.length && !isCell) walkAX(view, cell, 0);
        for (UIView *sub in view.subviews)
            walk(sub, cell, depth + 1);
    };
    walk = walkImpl;
    walk(window, NO, 0);
    if (outRejectedShort) *outRejectedShort = rejectedShort;
    if (best.length) {
        if (outWebView) *outWebView = nil;
        return best;
    }
    return nil;
}
- (void)stSileoSailyLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    // 翻译中/已有卡片不重复震动（shouldReceiveTouch 已先拒，
    // 这里再守一层防手势已收触摸后状态变化）。
    if (_sileoTranslateInFlight || _ocrHostSheetVC) return;
    STSyncPreferences();
    if (!STMasterEnabled() || !STSileoSailyTranslateEnabled())
        return;
    UIWindow *window = _sileoWindow ?:
        ([gesture.view isKindOfClass:UIWindow.class]
            ? (UIWindow *)gesture.view : gesture.view.window);
    if (!window) return;
    // Began 立刻 medium 震动给反馈，不等取字/翻译（旧版震动
    // 在 stSileoTranslateText 里，取不到字就全程无声无息，
    // 主人以为功能没装）。
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    UIView *webView = nil;
    BOOL rejectedShort = NO;
    NSString *text = [self stSileoTextAtPoint:
        [gesture locationInView:window] inWindow:window
        webView:&webView rejectedShort:&rejectedShort];
    if (text.length) {
        [self stSileoTranslateText:text];
        return;
    }
    if (!webView) {
        // 包列表短文本静默拒绝（菜单 simultaneous 照常出）；
        // 其余取不到字明说，不无声无息。
        if (!rejectedShort)
            [self showToast:@"没取到可翻译的文字"];
        return;
    }
    // 网页 depiction：按触点元素取字，向上爬到够长的段落为止
    // （整页 innerText 太长不取）；不链 WebKit，运行时调 JS。
    CGPoint point = [gesture locationInView:webView];
    CGFloat scaleX = webView.bounds.size.width > 0
        ? point.x / webView.bounds.size.width : 0;
    CGFloat scaleY = webView.bounds.size.height > 0
        ? point.y / webView.bounds.size.height : 0;
    NSString *js = [NSString stringWithFormat:
        @"(function(){var x=%f*window.innerWidth,"
        @"y=%f*window.innerHeight;"
        @"var el=document.elementFromPoint(x,y);"
        @"for(var i=0;el&&i<7;i++){"
        @"var t=(el.innerText||'').trim();"
        @"if(t.length>=40)return t.slice(0,8000);"
        @"el=el.parentElement;}return '';})()",
        scaleX, scaleY];
    SEL sel = NSSelectorFromString(
        @"evaluateJavaScript:completionHandler:");
    if (![webView respondsToSelector:sel]) {
        [self showToast:@"没取到可翻译的文字"];
        return;
    }
    _sileoTranslateInFlight = YES; // 取字期间防重复长按叠单
    __weak typeof(self) weakSelf = self;
    void (^done)(id, NSError *) = ^(id result, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            strong->_sileoTranslateInFlight = NO;
            NSString *webText = [result isKindOfClass:NSString.class]
                ? [result stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet]
                : nil;
            if (webText.length >= 8)
                [strong stSileoTranslateText:webText];
            else
                [strong showToast:@"没取到可翻译的文字"];
        });
    };
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))
        objc_msgSend)(webView, sel, js, done);
}
- (void)stSileoTranslateText:(NSString *)text {
    if (!text.length || _sileoTranslateInFlight ||
        _ocrHostSheetVC)
        return;
    _sileoTranslateInFlight = YES;
    // 震动已在长按 Began 立刻发，此处不重复震。
    [self showProgressToast:@"翻译中…"];
    __weak typeof(self) weakSelf = self;
    // 已选服务 + 回退明说；选弹窗时卡片改走原生并明说
    // （STTranslateTextForCard），译文进 OCR 同款卡片。
    STTranslateTextForCard(text,
        ^(NSString *translated, NSString *errorMessage) {
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        strong->_sileoTranslateInFlight = NO;
        if (translated.length) {
            BOOL presented = [strong
                stOCRPresentHostSheetWithText:text
                                   translated:translated
                                       notice:errorMessage];
            if (!presented)
                [strong showToast:@"翻译卡片打开失败"];
        } else {
            // 全失败明说原因，不把原文当译文开卡冒充成功。
            [strong showToast:errorMessage.length
                ? errorMessage : @"翻译失败"];
        }
    });
}

- (void)registerDarwinNotifications {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
        // 宿主 App 进程（tweak 以 com.apple.UIKit filter 注入，
        // 照 HammerIt）：只监听 OCR 结果派发，在自己进程里
        // present 真 sheet；框选/贴图等其余入口仍只在
        // SpringBoard 注册，宿主不建全局窗。
        if (![NSProcessInfo.processInfo.processName
                isEqualToString:@"SpringBoard"]) {
            CFNotificationCenterAddObserver(
                darwin, NULL, STSnapDarwinCallback,
                CFSTR("com.netskao.screenshottools.ocrhostsheet"),
                NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
            // 选区系统翻译弹窗派发：宿主进程触发 _translate:
            // （SB 进程触发系统不呈现，见 stPresentSystem-
            // TranslationPopup 根因注释）。
            CFNotificationCenterAddObserver(
                darwin, NULL, STSnapDarwinCallback,
                CFSTR("com.netskao.screenshottools.systranslatepopup"),
                NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
            // Sileo/Saily 长按描述翻译（仅这两个进程装手势）。
            [self stInstallSileoSailyTranslateIfNeeded];
            return;
        }
        NSArray<NSString *> *names = @[
            @"com.netskao.screenshottools.snap.normal",
            @"com.netskao.screenshottools.snap.instant",
            @"com.netskao.screenshottools.snap.freeze",
            @"com.netskao.screenshottools.snap.closeall",
            @"com.netskao.screenshottools.snap.openlast",
            @"com.netskao.screenshottools.snap.history",
            (__bridge NSString *)ST_SCROLLSHOT_ALIVE,
            (__bridge NSString *)ST_SCROLLSHOT_COPIED,
            @"com.netskao.screenshottools.ocrhostsheet.ack",
            @"com.netskao.screenshottools.systranslatepopup.ack",
            @"com.netskao.screenshottools.systranslatepopup.fail",
            (__bridge NSString *)ST_CHANGED,
        ];
        for (NSString *name in names) {
            CFNotificationCenterAddObserver(
                darwin, NULL, STSnapDarwinCallback,
                (__bridge CFStringRef)name, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }
        // 锁屏自动退出框选：Darwin 锁屏状态通知 + 受保护数据不可用
        // 双路监听（任一命中即清会话，解锁不残留冻结画面/选区）。
        for (NSString *name in @[@"com.apple.springboard.lockstate",
                                 @"com.apple.springboard.lockcomplete"]) {
            CFNotificationCenterAddObserver(
                darwin, NULL, STSnapDarwinCallback,
                (__bridge CFStringRef)name, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }
        [[NSNotificationCenter defaultCenter] addObserverForName:
            UIApplicationProtectedDataWillBecomeUnavailable
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) {
                [[STSnapManager shared] handleLockScreen];
            }];
        // 启动空闲预建首份框选层（延后避开开机忙碌期），
        // 第一次呼出也只挂载、不现建。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[STSnapManager shared] scheduleStandbyCrop];
        });
    });
}

- (void)handleLockScreen {
    // 锁屏：退出框选会话、清冻结画面/选区/卡片底部条与面板；
    // 贴图保留（解锁后仍在），选区绝不残留。
    if (_cropView) [self cancelCropNotifying:YES];
    [self hideTranslateOverlay];
    [self hideScanLine];
    [self dismissPanel];
    _sessionImage = nil;
    [self refreshWindowVisibility];
}

- (void)showScrollshotMissingAlert {
    if (!STNoticeEnabled(@"failure")) return;
    // 未装滚动长截图：弹窗提示去下载。框选会话不退出，关弹窗后
    // 可继续其他动作；_scrollshotAlertUp 防连点重复弹窗，呈现失败
    // （已有弹窗在场等）清标记并退回 toast，不无反应。
    if (_scrollshotAlertUp) return;
    _scrollshotAlertUp = YES;
    __weak typeof(self) weakSelf = self;
    STSessionAlertController *alert = [STSessionAlertController
        alertControllerWithTitle:@"未安装滚动长截图"
                         message:@"请先下载安装滚动长截图后，再使用长截图功能。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
        style:UIAlertActionStyleDefault
      handler:^(UIAlertAction *a) {
          STSnapManager *strong = weakSelf;
          if (!strong) return;
          strong->_scrollshotAlertUp = NO;
          [strong refreshWindowVisibility];
      }]];
    if (![self presentViewController:alert]) {
        _scrollshotAlertUp = NO;
        [self showToast:@"未安装滚动长截图，请先下载安装"];
    }
}

- (void)showScrollshotLandscapeUnsupportedAlert {
    if (!STNoticeEnabled(@"failure")) return;
    // 横屏点长截图：系统弹窗提示不支持此界面。框选会话不退出、
    // 选区保留，关弹窗后可继续其他动作或点关闭退出；与未装弹窗
    // 共用 _scrollshotAlertUp 防连点重复弹窗，呈现失败退回 toast。
    if (_scrollshotAlertUp) return;
    _scrollshotAlertUp = YES;
    __weak typeof(self) weakSelf = self;
    STSessionAlertController *alert = [STSessionAlertController
        alertControllerWithTitle:@"不支持此界面"
                         message:@"横屏状态下不支持长截图，请切回竖屏后再试。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
        style:UIAlertActionStyleDefault
      handler:^(UIAlertAction *a) {
          STSnapManager *strong = weakSelf;
          if (!strong) return;
          strong->_scrollshotAlertUp = NO;
          [strong refreshWindowVisibility];
      }]];
    if (![self presentViewController:alert]) {
        _scrollshotAlertUp = NO;
        [self showToast:@"不支持此界面：横屏状态下不支持长截图"];
    }
}

- (void)startScrollshotLinkage {
    // alive 应答确认滚动长截图在场：干净退出框选（贴图保留）后
    // 延迟一拍发 start，等窗口可见性落定，免它首帧抓到框选层。
    BOOL direct = _scrollshotDirect;
    _scrollshotDirect = NO;
    if (!_cropView && !direct) return; // 预检期间用户已退出会话，不再触发
    // 二次守卫：横屏绝不发 start（入口已拦，这里防将来新入口绕过）。
    // 直达无会话时 isLandscapeSession 读旧会话状态不可信，入口已按
    // 前台界面方向拦过，这里只查会话路。
    if (!direct && [self isLandscapeSession]) {
        [self showScrollshotLandscapeUnsupportedAlert];
        return;
    }
    if (_cropView) [self cancelCropNotifying:YES];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // 发 start 前先布守望记基线，长截图复制成品进历史。
        [weakSelf armScrollshotCopyHistoryWatch];
        STPost(ST_SCROLLSHOT_START);
    });
}

// 长截图复制进历史：长截图是另一插件，复制在它进程里写粘贴板，
// 截图工具无从直接知道。经咱们入口（底部长截图键/状态栏
// 动作）触发时布守望：记下粘贴板 changeCount 基线，1 秒一查
// （只读整数，不读图），变化且是新的竖图才读图记 copy。
// 守望 10 分钟（滚动+编辑+复制够用），到点自停；期间复制的
// 其它竖图也会记，同图 10 分钟去重不重复占条。直达触发
// （长截图自己的入口）靠它发 ST_SCROLLSHOT_COPIED 通知补记。
- (void)armScrollshotCopyHistoryWatch {
    NSUInteger token = ++_scrollshotCopyWatchToken;
    _scrollshotPasteboardChangeCount =
        UIPasteboard.generalPasteboard.changeCount;
    [self pollScrollshotCopyHistoryWatch:token left:600];
}

- (void)pollScrollshotCopyHistoryWatch:(NSUInteger)token
                                  left:(NSUInteger)left {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong || token != strong->_scrollshotCopyWatchToken)
            return;
        UIPasteboard *pb = UIPasteboard.generalPasteboard;
        if (pb.changeCount != strong->_scrollshotPasteboardChangeCount) {
            strong->_scrollshotPasteboardChangeCount = pb.changeCount;
            if (pb.hasImages) {
                [strong recordScrollshotCopiedImageIfTall];
                // 复制完成即恢复状态栏：成品未必是竖图（短页/
                // 套壳后可能横方），不能只认竖图才恢复。
                STHideStatusBarLongSessionEnd();
            }
        }
        if (left > 1)
            [strong pollScrollshotCopyHistoryWatch:token left:left - 1];
    });
}

// 读粘贴板成品图记历史：只认竖图（高>宽，长截图/长套壳成品
// 都是竖长；横图/方图不是长截图成品不记）。守望与 copied
// 通知共用，同图去重由 addHistoryImage 兜底。
- (void)recordScrollshotCopiedImageIfTall {
    UIImage *image = UIPasteboard.generalPasteboard.image;
    if (!image.CGImage) return;
    NSUInteger w = CGImageGetWidth(image.CGImage);
    NSUInteger h = CGImageGetHeight(image.CGImage);
    if (!w || h <= w) return;
    [self addHistoryImage:image
                     rect:CGRectMake(0, 0, image.size.width,
                                     image.size.height)
                     kind:@"copy"];
    STHideStatusBarLongSessionEnd(); // 长截图完成，恢复状态栏
    NSLog(@"[ScreenshotTools] scrollshot copy recorded to history %zux%zu",
          w, h);
}

// 长截图直达（状态栏动作）：无框选会话，
// 同底部长截图键 ping 预检口径（未装弹窗、横屏弹窗）。
- (void)startLongCaptureDirect {
    if (_scrollshotPingPending || _scrollshotAlertUp) return;
    [self prepareWindowForCurrentInterface];
    UIInterfaceOrientation iface = _desiredInterfaceOrientation;
    if (iface == UIInterfaceOrientationLandscapeLeft ||
        iface == UIInterfaceOrientationLandscapeRight) {
        [self showScrollshotLandscapeUnsupportedAlert];
        return;
    }
    if (_cropView) [self exitCropAnimated:NO];
    _scrollshotDirect = YES;
    _scrollshotPingPending = YES;
    NSUInteger token = ++_scrollshotPingToken;
    STPost(ST_SCROLLSHOT_PING);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong || !strong->_scrollshotPingPending ||
            token != strong->_scrollshotPingToken) return;
        strong->_scrollshotPingPending = NO;
        strong->_scrollshotDirect = NO;
        [strong showScrollshotMissingAlert];
    });
}

// 全屏扫码直达：同 showFullscreenTranslate
// 抓屏口径（隐藏整窗、避状态栏、横屏内容旋转），抓完走 runScan。
- (void)showFullscreenScan {
    if (_scanInFlight) return;
    if (![self prepareWindowForCurrentInterface]) return;
    [self dismissPanel];
    if (_cropView) [self exitCropAnimated:NO];
    UIInterfaceOrientation iface = _desiredInterfaceOrientation;
    BOOL contentLandscape =
        iface == UIInterfaceOrientationLandscapeLeft ||
        iface == UIInterfaceOrientationLandscapeRight;
    BOOL windowLandscape =
        _window.bounds.size.width > _window.bounds.size.height;
    BOOL rotated = contentLandscape && !windowLandscape;
    _sessionRotation = rotated ? STContentRotation(iface) : 0;
    _viewerRotation = _sessionRotation;
    _sessionBoundsSize = rotated
        ? CGSizeMake(_window.bounds.size.height,
                     _window.bounds.size.width)
        : _window.bounds.size;
    CGRect bounds = CGRectMake(0, 0, _sessionBoundsSize.width,
                               _sessionBoundsSize.height);
    CGRect rect = bounds;
    CGFloat topInset = rotated ? 0 : _window.safeAreaInsets.top;
    if (topInset > 0 && topInset < rect.size.height - 40) {
        rect.origin.y += topInset;
        rect.size.height -= topInset;
    }
    CGFloat rotation = _sessionRotation;
    _window.hidden = YES;
    [CATransaction flush];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(0.16 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        UIImage *shot = STNormalizedContentImage(STCaptureScreenNowForKind(STHideStatusBarKindScreenshot),
                                                 bounds.size, rotation);
        UIImage *crop = shot.CGImage
            ? STCropImage(shot, rect, bounds.size) : nil;
        [strong refreshWindowVisibility];
        if (!crop || STImageIsMostlyBlack(crop)) {
            [strong showToast:@"无法获取当前画面"];
            return;
        }
        [strong runScan:crop inRect:rect];
    });
}

- (void)handleDarwinEvent:(NSString *)event {
    if ([event isEqualToString:
            @"com.netskao.screenshottools.ocrhostsheet"]) {
        [self handleOCRHostSheetDarwin];
        return;
    }
    if ([event isEqualToString:
            @"com.netskao.screenshottools.ocrhostsheet.ack"]) {
        [self stOCRHostSheetAcked];
        return;
    }
    if ([event isEqualToString:
            @"com.netskao.screenshottools.systranslatepopup"]) {
        [self handleSystemTranslatePopupDarwin];
        return;
    }
    if ([event isEqualToString:
            @"com.netskao.screenshottools.systranslatepopup.ack"]) {
        [self stSystemTranslatePopupAcked];
        return;
    }
    if ([event isEqualToString:
            @"com.netskao.screenshottools.systranslatepopup.fail"]) {
        [self stSystemTranslatePopupFailed];
        return;
    }
    if ([event isEqualToString:(__bridge NSString *)ST_SCROLLSHOT_COPIED]) {
        // 长截图复制完成（它写完粘贴板后发）：成品图记历史。
        // 延后一拍读粘贴板，免通知先于粘贴板落定到达读到旧图；
        // 基线同步推进，守望路不再重复读同一张（去重亦兜底）。
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            STSnapManager *strong = weakSelf;
            if (!strong) return;
            strong->_scrollshotPasteboardChangeCount =
                UIPasteboard.generalPasteboard.changeCount;
            [strong recordScrollshotCopiedImageIfTall];
        });
        return;
    }
    if ([event isEqualToString:(__bridge NSString *)ST_SCROLLSHOT_ALIVE]) {
        if (!_scrollshotPingPending) return; // 非预检期应答忽略
        _scrollshotPingPending = NO;
        _scrollshotPingToken++; // 作废预检超时
        [self startScrollshotLinkage];
        return;
    }
    if ([event isEqualToString:(__bridge NSString *)ST_CHANGED]) {
        // 设置变了：预建层图标/顺序/颜色可能过期，弃掉空闲重建。
        [self dropStandbyCrop];
        [self scheduleStandbyCrop];
        // 贴图历史保留张数改了才清理存量（改小立刻删最早的）；
        // 其它设置变更不读盘。张数没变时新增路径自会按上限清。
        if (STHistoryRetainCount() != _lastHistoryRetainCount)
            dispatch_async(_historyQueue, ^{
                [self pruneHistoryToRetainLimitOnQueue];
            });
        return;
    }
    if ([event hasPrefix:@"com.apple.springboard.lock"]) {
        [self handleLockScreen];
        return;
    }
    if ([event hasSuffix:@".snap.closeall"]) { [self closeAllPins]; return; }
    if ([event hasSuffix:@".snap.openlast"]) { [self openLastSnap]; return; }
    if ([event hasSuffix:@".snap.history"]) { [self showHistory]; return; }
    NSInteger mode = 0;
    if ([event hasSuffix:@".snap.normal"]) mode = STSnapStandard;
    else if ([event hasSuffix:@".snap.instant"]) mode = STSnapInstant;
    else if ([event hasSuffix:@".snap.freeze"]) mode = STSnapFreeze;
    if (mode == 0) return;
    if (mode == STSnapStandard) {
        [self beginWithImage:nil mode:mode onFinish:nil onCancel:nil];
        return;
    }
    // 抓屏前隐藏整窗，避免已有贴图进截图
    BOOL wasHidden = _window ? _window.hidden : YES;
    if (_window) _window.hidden = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        STSnapManager *strong = weakSelf;
        if (!strong) return;
        UIImage *shot = STCaptureScreenNow();
        if (shot.CGImage) {
            [strong beginWithImage:shot mode:mode onFinish:nil onCancel:nil];
        } else {
            if (!wasHidden) [strong refreshWindowVisibility];
            [strong showToast:@"无法获取当前画面"];
        }
    });
}

@end

// ------------------------------------------------ 公开 API

@interface STFreezeSelectController ()
@property(nonatomic, strong) UIImage *image;
@property(nonatomic) NSInteger mode;
@end

@implementation STFreezeSelectController

+ (void)load {
    // +load 时机只注册通知（SB 注册框选入口、宿主 App 注册
    // OCR 真 sheet 派发），不建窗口
    [[STSnapManager shared] registerDarwinNotifications];
}

- (instancetype)initWithImage:(UIImage *)image {
    if ((self = [super init])) {
        _image = image;
        _mode = STSnapFreeze;
    }
    return self;
}

- (void)present {
    [[STSnapManager shared] beginWithImage:self.image mode:self.mode
                                  onFinish:self.onFinish onCancel:self.onCancel];
}

+ (void)beginWithImage:(UIImage *)image mode:(NSInteger)mode {
    [[STSnapManager shared] beginWithImage:image mode:mode
                                  onFinish:nil onCancel:nil];
}

+ (void)beginStandardCrop {
    [[STSnapManager shared] beginWithImage:nil mode:STSnapStandard
                                  onFinish:nil onCancel:nil];
}

+ (void)beginWithImage:(UIImage *)image pinImmediately:(BOOL)pin {
    [self beginWithImage:image mode:pin ? STSnapInstant : STSnapFreeze];
}

+ (BOOL)isCropActive {
    return [[STSnapManager shared] isCropActive];
}

+ (void)cancelCrop {
    [[STSnapManager shared] cancelCropNotifying:YES];
}

+ (void)showToast:(NSString *)text {
    [[STSnapManager shared] showToast:text];
}

+ (void)showSuccessToast:(NSString *)text {
    [[STSnapManager shared] showSuccessToast:text];
}

+ (void)recordHistoryImage:(UIImage *)image kind:(NSString *)kind {
    [self recordHistoryImage:image kind:kind pngData:nil];
}

+ (void)recordHistoryImage:(UIImage *)image kind:(NSString *)kind
                   pngData:(NSData *)pngData {
    if (!image.CGImage) return;
    CGRect rect = CGRectMake(0, 0, image.size.width, image.size.height);
    [[STSnapManager shared] addHistoryImage:image rect:rect kind:kind
                                    pngData:pngData];
}

+ (void)showHistory {
    [[STSnapManager shared] showHistory];
}

@end

@implementation STPinView

+ (void)pinImage:(UIImage *)image fromRect:(CGRect)rectInWindow {
    [[STSnapManager shared] pinImage:image fromRect:rectInWindow recordHistory:YES];
}

+ (void)openLastSnap {
    [[STSnapManager shared] openLastSnap];
}

+ (void)closeAllPins {
    [[STSnapManager shared] closeAllPins];
}

+ (void)showHistory {
    [[STSnapManager shared] showHistory];
}

+ (void)showFullscreenTranslate {
    [[STSnapManager shared] showFullscreenTranslate];
}

+ (void)showFullscreenScan {
    [[STSnapManager shared] showFullscreenScan];
}

+ (void)startLongCapture {
    [[STSnapManager shared] startLongCaptureDirect];
}

@end

void STSnapHandleInterfaceOrientationChanged(void) {
    [[STSnapManager shared] reconcileInterfaceOrientation];
}

// fluid switcher 起手 hook 调用：上滑回后台/横滑切 App 起手先关
// 译文（含等待期拦截层，旧回调作废），手势本身放行。
// 覆盖层不在场时 hideTranslateOverlay 直接返回，重复调用无碍。
void STFullscreenTranslateCloseForSystemGesture(void) {
    if (!gSTFullscreenTranslateActive) return;
    STDiagLog(@"fullscreen translate closed: system gesture");
    [[STSnapManager shared] hideTranslateOverlay];
}
