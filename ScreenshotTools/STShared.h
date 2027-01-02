#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/file.h>
#import <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <dlfcn.h>

#define ST_DOMAIN CFSTR("com.netskao.screenshottools")
// 偏好同步节流：触发建卡/拖动布局一帧内几十个 getter 各自
// CFPreferencesAppSynchronize（跨进程同步）是动作卡片触发
// 不顺畅的主因之一。0.25s 内只真同步一次：触发首读仍拿到
// 设置最新值，同一突发内后续读走进程缓存；拖动中最多 4 次/秒。
static inline void STSyncPreferences(void) {
    static NSTimeInterval lastSync = 0;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - lastSync < 0.25) return;
    lastSync = now;
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
// 用户素材根目录（夕熙定）：/var/mobile/ScreenshotTools/，下分
// 缓存 / BGM / 图标素材 / 水印素材 / 历史贴图 / 套壳素材 /
// 服务注册教程 / 滚动长截图素材（名称长度短到长）等文件夹。
// 旧根 /var/mobile/截图工具 由
// STMigrateAssetRootRenameIfNeeded 一次性改名/合并过来（见下）。
// 内部跨进程共享文件（OCR 守护 IPC、开关镜像、当前水印副本等）
// 不在此目录，仍走各自的共享支持目录/Preferences，不随素材迁移。
static inline NSString *STAssetRootFolder(void) {
    return @"/var/mobile/ScreenshotTools";
}
static inline NSString *STLegacyAssetRootFolder(void) {
    return @"/var/mobile/截图工具";
}
static inline NSString *STFrameLibraryFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"套壳素材"];
}
// 滚动长截图素材（与长截图插件共用一份，夕熙定统一目录）：
// manifest.json + 平铺 PNG + thumbs/。截图工具在套壳功能里
// 单独入口列出，不与自有套壳素材混排。
static inline NSString *STScrollshotMockupFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"滚动长截图素材"];
}
static inline NSString *STWatermarkLibraryFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"水印素材"];
}
static inline NSString *STHistoryFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"历史贴图"];
}
static inline NSString *STCustomIconFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"图标素材"];
}
static inline NSString *STBGMFolderPath(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"BGM"];
}
// 服务注册教程图（夕熙定）：教程长图不嵌二进制，放素材根
// 「服务注册教程」夹，用户同名替换即可换图。默认图随设置包
// 资源发布，postinst/打开教程时只补缺失、绝不覆盖用户已换的图；
// 删掉某张再打开教程会自动补回默认图。
static inline NSString *STServiceTutorialFolder(void) {
    return [STAssetRootFolder()
        stringByAppendingPathComponent:@"服务注册教程"];
}
// 落盘缓存统一收进素材根「缓存」夹、按分类分子夹（夕熙定）：
// 用户在 Filza 里一眼能看到缓存占多少、删夹即清缓存（删了
// 自动重建/重算，不丢素材）。历史贴图不是缓存，不进这里。
// 内存缓存（LRU/NSCache）、临时文件、跨进程 IPC 文件
// （active.stf/watermark.png/守护请求）不是落盘缓存，不收。
static inline NSString *STCacheRootFolder(void) {
    return [STAssetRootFolder() stringByAppendingPathComponent:@"缓存"];
}
static inline NSString *STCacheFolder(NSString *category) {
    return [STCacheRootFolder() stringByAppendingPathComponent:category];
}
// 套壳素材解码缓存（.rgba 原始 BGRA，STFrame 落盘/mmap）。
static inline NSString *STFrameDecodedCacheFolder(void) {
    return STCacheFolder(@"套壳解码");
}
// 「图标素材」夹不能是空的（夕熙定）：用户在 Filza 里看到空夹
// 不知道该怎么命名丢素材。夹内常驻一份命名说明，postinst 安装时
// 先写一份（装完立刻可见），运行时 STEnsureAssetFolders 自愈补回/
// 更新到最新版；「全部恢复默认图标」只清 PNG、不删说明。
// 说明正文与 postinst 里那份必须逐字一致，改一处同步另一处。
static inline NSString *STCustomIconGuideFileName(void) {
    return @"00-命名说明.txt";
}
static inline NSString *STCustomIconGuideText(void) {
    return
        @"ScreenshotTools · 图标素材命名说明\n"
        @"\n"
        @"把 PNG 图片直接放进本文件夹，英文名或中文名都可以。例如：编辑图标可改名为 edit.png，也可以改名为 编辑.png。\n"
        @"中文名就是下表右侧的功能名加 .png，例如 复制.png、套壳.png、长截图.png；英文名按下表左侧，大小写要一致。英文名和中文名同时存在时，优先使用英文名。\n"
        @"\n"
        @"使用说明：\n"
        @"1. 建议使用正方形透明 PNG，144×144 或更大。直接丢文件不会自动裁切，非正方形图片可能被拉伸。\n"
        @"2. 同名功能共用一张图，改一处会同步到其他界面。例如 frame.png 同时用于动作条、底部条和贴图菜单的「套壳」。\n"
        @"3. 编辑界面的 mk 开头图标相互独立，不与动作条、底部条同名图标同步。编辑界面的复制、保存、套壳若用中文名，要写成 编辑-复制.png、编辑-保存.png、编辑-套壳.png；直接写 复制.png、保存.png、套壳.png 指的是动作条、底部条、贴图菜单。编辑界面其他图标直接用中文名即可，例如 移动.png、涂鸦.png、已套壳.png。\n"
        @"4. 放好后重新触发截图或重新打开对应界面即可生效；没生效时检查文件权限是否为 644、所有者是否为 mobile。\n"
        @"5. 不想用了，删除对应英文名或中文名 PNG 即可；也可以在「设置 → 图标更改」里恢复默认，英文名和中文名会一起清除。\n"
        @"6. 也可以在「设置 → 图标更改」里从相册或文件选图，插件会自动按英文名存到本文件夹，并清除同一功能的旧中文名文件，避免旧图残留。\n"
        @"7. 本说明由插件自动生成；删除后，下次点「素材跳转」、保存自定义图标或重新安装会自动补回。「全部恢复默认图标」不会删除本说明。\n"
        @"\n"
        @"【动作条】\n"
        @"pin.png          贴图\n"
        @"copy.png         复制\n"
        @"save.png         保存\n"
        @"share.png        分享\n"
        @"edit.png         编辑\n"
        @"frame.png        套壳\n"
        @"ocr.png          OCR\n"
        @"qrcode.png       扫码\n"
        @"history.png      历史\n"
        @"close.png        关闭\n"
        @"link.png         URL\n"
        @"translate.png    翻译\n"
        @"ai.png           AI / AI（键盘侠）\n"
        @"aitext.png       取字（键盘侠）\n"
        @"aitranslate.png  翻译（键盘侠）\n"
        @"kbshot.png       截图（键盘侠）\n"
        @"record.png       录屏\n"
        @"\n"
        @"【底部条】\n"
        @"camera.png       截图\n"
        @"frame.png        套壳\n"
        @"longshot.png     长截图\n"
        @"ocr.png          OCR\n"
        @"close.png        关闭\n"
        @"edit.png         编辑\n"
        @"translate.png    翻译\n"
        @"ai.png           AI（键盘侠）\n"
        @"aitext.png       取字（键盘侠）\n"
        @"aitranslate.png  翻译（键盘侠）\n"
        @"kbshot.png       截图（键盘侠）\n"
        @"\n"
        @"【贴图长按菜单】\n"
        @"copy.png         复制\n"
        @"save.png         保存\n"
        @"share.png        分享\n"
        @"edit.png         编辑\n"
        @"frame.png        套壳\n"
        @"ocr.png          OCR\n"
        @"qrcode.png       扫码\n"
        @"shadow.png       阴影\n"
        @"close.png        关闭此图\n"
        @"trash.png        关闭全部\n"
        @"\n"
        @"【编辑界面】\n"
        @"mkMove.png       移动\n"
        @"mkDoodle.png     涂鸦\n"
        @"mkArrow.png      箭头\n"
        @"mkMosaic.png     打码\n"
        @"mkRect.png       方框\n"
        @"mkHighlight.png  高亮\n"
        @"mkText.png       文字\n"
        @"mkMagnifier.png  放大镜\n"
        @"mkEditCrop.png   裁切\n"
        @"mkUndo.png       撤销\n"
        @"mkRedo.png       重做\n"
        @"mkCopy.png       复制\n"
        @"editorFrame.png  套壳\n"
        @"editorCheck.png  已套壳\n"
        @"mkSave.png       保存\n"
        @"mkCancel.png     取消\n"
        @"\n"
        @"【OCR 卡片补充】\n"
        @"copy.png         复制原文 / 复制译文 / 选中复制\n"
        @"translate.png    翻译\n"
        @"moveh.png        看原文 / 看译文（中文名：看原文.png 或 看译文.png）\n";
}
static inline void STEnsureCustomIconGuide(void) {
    NSString *path = [STCustomIconFolder()
        stringByAppendingPathComponent:STCustomIconGuideFileName()];
    NSData *expected = [STCustomIconGuideText()
        dataUsingEncoding:NSUTF8StringEncoding];
    NSData *current = [NSData dataWithContentsOfFile:path];
    if (![current isEqualToData:expected] &&
        [expected writeToFile:path atomically:YES])
        chmod(path.fileSystemRepresentation, 0644);
}
// 「服务注册教程」夹运行时兜底（与 postinst 同口径）：postinst
// 源路径探错/没跑到时，任何调 STEnsureAssetFolders 的进程
// （设置素材跳转、触发建夹）都把说明+两张默认图补齐，不再只
// 建空夹等用户打开教程页才补。只补缺失/零字节，用户同名换过
// 的非空图绝不覆盖。说明正文与 postinst、Settings.m
// STEnsureServiceTutorialGuide 逐字一致，改一处同步三处。
static inline NSString *STServiceTutorialGuideText(void) {
    return
        @"ScreenshotTools · 服务注册教程说明\n"
        @"\n"
        @"本文件夹放服务注册/获取教程长图，设置里点「注册教程」「获取教程」时读取这里的图片：\n"
        @"百度翻译注册教程.jpg\n"
        @"百度OCR获取教程.jpg\n"
        @"\n"
        @"想换图：用自己的图片同名覆盖对应文件即可（JPG/PNG 内容都可以，文件名不要改），重新打开教程生效。\n"
        @"想恢复默认：删掉对应图片，再打开一次教程，插件会自动补回默认图。\n"
        @"图片打不开时先检查文件权限是否为 644、所有者是否为 mobile。\n";
}
// 设置包候选路径（新到旧/可信到兜底）：已加载的设置类所在包、
// 本二进制路径反推的 jbroot（无根 /var/jb、隐根随机根、设置包
// 内运行三种身份同一口径，绝不写死 RootHide 路径）、/var/jb、
// 空前缀、.jbroot-* 目录搜索（按修改时间新到旧，旧根残留的
// 旧设置包不抢先）。只在教程图缺失时才算，补齐后不再搜索。
static inline NSArray<NSString *> *STSettingsBundleCandidatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *path) {
        if (path.length && ![paths containsObject:path])
            [paths addObject:path];
    };
    Class settingsClass =
        NSClassFromString(@"ScreenshotToolsSettingsController");
    if (settingsClass)
        add([NSBundle bundleForClass:settingsClass].bundlePath);
    Dl_info info;
    if (dladdr((const void *)STSettingsBundleCandidatePaths, &info) &&
        info.dli_fname) {
        NSString *own = [NSString stringWithUTF8String:info.dli_fname];
        for (NSString *marker in @[@"/Library/PreferenceBundles/",
                                   @"/Library/MobileSubstrate/",
                                   @"/usr/lib/TweakInject/",
                                   @"/Library/TweakInject/"]) {
            NSRange r = [own rangeOfString:marker];
            if (r.location != NSNotFound) {
                add([[own substringToIndex:r.location]
                    stringByAppendingString:
                        @"/Library/PreferenceBundles/"
                        @"ScreenshotToolsSettings.bundle"]);
                break;
            }
        }
    }
    add(@"/var/jb/Library/PreferenceBundles/"
        @"ScreenshotToolsSettings.bundle");
    add(@"/Library/PreferenceBundles/ScreenshotToolsSettings.bundle");
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *searched = [NSMutableArray array];
    for (NSString *base in @[@"/var/containers/Bundle/Application",
                             @"/private/var/containers/Bundle/Application",
                             @"/var", @"/"]) {
        for (NSString *name in
             [fm contentsOfDirectoryAtPath:base error:nil]) {
            if (![name hasPrefix:@".jbroot-"]) continue;
            NSString *bundle = [[base stringByAppendingPathComponent:name]
                stringByAppendingString:
                    @"/Library/PreferenceBundles/"
                    @"ScreenshotToolsSettings.bundle"];
            if (![searched containsObject:bundle])
                [searched addObject:bundle];
        }
    }
    [searched sortUsingComparator:
        ^NSComparisonResult(NSString *a, NSString *b) {
            NSDate *da = [fm attributesOfItemAtPath:a error:nil]
                [NSFileModificationDate];
            NSDate *db = [fm attributesOfItemAtPath:b error:nil]
                [NSFileModificationDate];
            if (!da && !db) return NSOrderedSame;
            if (!da) return NSOrderedDescending;
            if (!db) return NSOrderedAscending;
            return [db compare:da];
        }];
    for (NSString *bundle in searched) add(bundle);
    return paths;
}
static inline void STEnsureServiceTutorialFiles(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *folder = STServiceTutorialFolder();
    [fm createDirectoryAtPath:folder withIntermediateDirectories:YES
                   attributes:@{NSFilePosixPermissions: @0755}
                        error:nil];
    chmod(folder.fileSystemRepresentation, 0755);
    NSString *guide = [folder
        stringByAppendingPathComponent:@"00-说明.txt"];
    NSData *expected = [STServiceTutorialGuideText()
        dataUsingEncoding:NSUTF8StringEncoding];
    if (![[NSData dataWithContentsOfFile:guide] isEqualToData:expected] &&
        [expected writeToFile:guide atomically:YES])
        chmod(guide.fileSystemRepresentation, 0644);
    NSArray<NSString *> *names = @[@"百度翻译注册教程.jpg",
                                   @"百度OCR获取教程.jpg"];
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *dst = [folder stringByAppendingPathComponent:name];
        NSNumber *size = [fm attributesOfItemAtPath:dst error:nil]
            [NSFileSize];
        if (!size || size.unsignedLongLongValue == 0)
            [missing addObject:name];
    }
    if (!missing.count) return;
    NSArray<NSString *> *candidates = STSettingsBundleCandidatePaths();
    for (NSString *name in missing) {
        NSString *dst = [folder stringByAppendingPathComponent:name];
        for (NSString *bundle in candidates) {
            NSString *src = [bundle
                stringByAppendingPathComponent:name];
            NSNumber *size = [fm attributesOfItemAtPath:src error:nil]
                [NSFileSize];
            if (!size || size.unsignedLongLongValue == 0) continue;
            // 零字节残骸先删，copyItem 不覆盖已存在目标。
            [fm removeItemAtPath:dst error:nil];
            if ([fm copyItemAtPath:src toPath:dst error:nil]) {
                chmod(dst.fileSystemRepresentation, 0644);
                break;
            }
        }
    }
}
// 建齐素材根+各素材夹+缓存/套壳解码（755 跨进程可读）并补齐
// 图标命名说明与服务注册教程说明/默认图；已存在不动作，
// 失败静默（沙盒进程可能建不了，postinst/设置/SpringBoard 会建）。
// 建夹顺序按名称长度短到长（夕熙定）：缓存/BGM/图标素材/
// 水印素材/历史贴图/套壳素材/服务注册教程/滚动长截图素材，
// 缓存/套壳解码子夹最后；与 postinst 清单顺序一致。
static inline void STMigrateAssetRootRenameIfNeeded(void);
static inline void STEnsureAssetFolders(void) {
    // 先做旧根改名迁移，再建新根：顺序反了新根先被建成空夹，
    // 旧根只能合并复制、改名不干净。
    STMigrateAssetRootRenameIfNeeded();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *dirs = @[STAssetRootFolder(),
        STCacheRootFolder(), STBGMFolderPath(),
        STCustomIconFolder(), STWatermarkLibraryFolder(),
        STHistoryFolder(), STFrameLibraryFolder(),
        STServiceTutorialFolder(), STScrollshotMockupFolder(),
        STFrameDecodedCacheFolder()];
    for (NSString *dir in dirs) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755}
                            error:nil];
        chmod(dir.fileSystemRepresentation, 0755);
    }
    STEnsureCustomIconGuide();
    STEnsureServiceTutorialFiles();
}
// 旧素材迁移用：把 srcDir 下缺失的文件/子目录递归复制到 dstDir，
// 已有文件不覆盖、源不删除（幂等，可回滚）。跳过隐藏文件。
static inline void STCopyMissingAssetItems(NSString *srcDir,
                                           NSString *dstDir);
static inline void STCopyMissingAssetItems(NSString *srcDir,
                                           NSString *dstDir) {
    if (!srcDir.length || !dstDir.length ||
        [srcDir isEqualToString:dstDir]) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:srcDir isDirectory:&isDir] || !isDir)
        return;
    [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES
                   attributes:@{NSFilePosixPermissions: @0755}
                        error:nil];
    chmod(dstDir.fileSystemRepresentation, 0755);
    for (NSString *name in [fm contentsOfDirectoryAtPath:srcDir
                                                    error:nil]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *src = [srcDir stringByAppendingPathComponent:name];
        NSString *dst = [dstDir stringByAppendingPathComponent:name];
        BOOL subIsDir = NO;
        [fm fileExistsAtPath:src isDirectory:&subIsDir];
        if (subIsDir) {
            STCopyMissingAssetItems(src, dst);
        } else if (![fm fileExistsAtPath:dst]) {
            if ([fm copyItemAtPath:src toPath:dst error:nil])
                chmod(dst.fileSystemRepresentation, 0644);
        }
    }
}
// 素材根改名迁移（一次性）：/var/mobile/截图工具 ->
// /var/mobile/ScreenshotTools。新根不存在时整夹改名（真改名，
// Filza 里只剩新名、素材一份不丢）；新根已被建出时只补复制
// 缺失项合并、旧根保留不删（不覆盖、不删源，与旧素材迁移
// 同口径）。标记在内部 Preferences frames 目录（与 postinst
// 同一路径 $SHARED/asset-root-renamed），不在素材根里；标记
// 写下后永不再跑，用户之后删掉的素材不会被旧根补复制复活，
// 滚动长截图插件若仍在旧根建夹也不会被反复合并。postinst
// 安装时先做同一迁移，运行时这里兜底（postinst 失败/手动
// 拷文件时，开设置/触发建夹前先迁）。
static inline NSString *STAssetRootRenameMarkerPath(void) {
    return @"/var/mobile/Library/Preferences/"
           @"com.netskao.screenshottools.frames/asset-root-renamed";
}
static inline void STMigrateAssetRootRenameIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *marker = STAssetRootRenameMarkerPath();
        if ([fm fileExistsAtPath:marker]) return;
        NSString *oldRoot = STLegacyAssetRootFolder();
        NSString *newRoot = STAssetRootFolder();
        BOOL oldIsDir = NO;
        BOOL oldExists = [fm fileExistsAtPath:oldRoot
                                  isDirectory:&oldIsDir] && oldIsDir;
        if (oldExists) {
            BOOL newIsDir = NO;
            BOOL newExists = [fm fileExistsAtPath:newRoot
                                      isDirectory:&newIsDir] && newIsDir;
            if (!newExists &&
                [fm moveItemAtPath:oldRoot toPath:newRoot error:nil]) {
                chmod(newRoot.fileSystemRepresentation, 0755);
            } else {
                // 新根已存在（或整夹改名失败）：合并补缺失，
                // 旧根保留，用户确认素材齐了可自行删旧夹。
                STCopyMissingAssetItems(oldRoot, newRoot);
            }
        }
        [fm createDirectoryAtPath:marker.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES
                             attributes:@{NSFilePosixPermissions: @0755}
                                  error:nil];
        if ([@"1\n" writeToFile:marker atomically:YES
                        encoding:NSUTF8StringEncoding error:nil])
            chmod(marker.fileSystemRepresentation, 0644);
    });
}
#define ST_CHANGED CFSTR("com.netskao.screenshottools.settingschanged")
#define ST_MASTER_KEY CFSTR("STPluginEnabled")
#define ST_SILEO_SAILY_TRANSLATE_KEY CFSTR("STSileoSailyTranslate")
#define ST_SCREENSHOT_KEEP_SELECTION_FRAME_KEY CFSTR("STScreenshotKeepSelectionFrame")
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
#define ST_URL_STANDARD_KEY CFSTR("STURLStandardEnabled")
#define ST_URL_STANDARD_LINK_KEY CFSTR("STURLStandardLink")
#define ST_URL_INSTANT_KEY CFSTR("STURLInstantEnabled")
#define ST_URL_INSTANT_LINK_KEY CFSTR("STURLInstantLink")
#define ST_URL_FREEZE_KEY CFSTR("STURLFreezeEnabled")
#define ST_URL_FREEZE_LINK_KEY CFSTR("STURLFreezeLink")
// 动作按键 URL 键的点按/长按链接：与首页「URL链接」七条触发链接
// 完全独立、互不联动；默认空，空链接按键无动作。
#define ST_URL_BUTTON_TAP_LINK_KEY CFSTR("STURLButtonTapLink")
#define ST_URL_BUTTON_LONG_LINK_KEY CFSTR("STURLButtonLongLink")
#define ST_SOURCE_COUNT_KEY CFSTR("STSourceScreenshotCount")
#define ST_SOURCE_ASSET_IDS_KEY CFSTR("STSourceAssetIdentifiers")
#define ST_SOURCE_FINGERPRINTS_KEY CFSTR("STSourceFingerprints")
// Stamped into every persisted fingerprint; readers ignore entries without the
// tag so a stale or foreign dump can never trigger the delete-original prompt.
static const char kSTSourceFingerprintTag[] = "STF3";
#define ST_PREFIX "com.netskao.screenshottools."
#define ST_URL_FRAME CFSTR(ST_PREFIX "urlframe")   // URL 套壳触发（URL 处理 App 发出）
#define ST_URL_EDIT CFSTR(ST_PREFIX "urledit")     // URL 编辑触发（URL 处理 App 发出）
#define ST_URL_HISTORY CFSTR(ST_PREFIX "urlhistory") // URL 历史触发（URL 处理 App 发出）
#define ST_URL_TRANSLATE CFSTR(ST_PREFIX "urltranslate") // URL 翻译触发（URL 处理 App 发出）
#define ST_URL_STANDARD CFSTR(ST_PREFIX "urlstandard") // URL 标准模式框选触发
#define ST_URL_INSTANT CFSTR(ST_PREFIX "urlinstant")   // URL 即时模式框选触发
#define ST_URL_FREEZE CFSTR(ST_PREFIX "urlfreeze")     // URL 冻结模式框选触发
// 滚动长截图真联动协议（Darwin 通知，非 URL 跳转）：
// 长截图键发 ping 预检，滚动长截图回 alive 应答，确认在场后发 start 触发。
#define ST_SCROLLSHOT_PING CFSTR("com.netskao.scrollshot.ping")
#define ST_SCROLLSHOT_ALIVE CFSTR("com.netskao.scrollshot.alive")
#define ST_SCROLLSHOT_START CFSTR("com.netskao.scrollshot.start")
// 长截图复制完成通知（滚动长截图写完粘贴板后发）：截图工具收到后
// 读粘贴板成品图记入历史。长截图直达触发（不经截图工具入口）靠
// 这条；经截图工具入口触发的另有粘贴板变化守望兜底，两路同图去重。
#define ST_SCROLLSHOT_COPIED CFSTR("com.netskao.scrollshot.copied")
#define ST_TRIGGER_MODE_KEY CFSTR("STTriggerMode")
// 自定义触发（触发模式页）：锁屏键长按，默认关，秒数 0.1–1.0；
// 长按进哪种框选模式独立选择（1 标准 / 2 即时 / 3 冻结，默认标准），
// 不跟随触发模式——触发模式选 iOS 原生时锁屏长按照样按所选模式框选。
#define ST_LOCK_LONG_TRIGGER_ENABLED_KEY CFSTR("STLockLongTriggerEnabled")
#define ST_LOCK_LONG_DURATION_KEY CFSTR("STLockLongDuration")
#define ST_LOCK_LONG_MODE_KEY CFSTR("STLockLongMode")
// 状态栏区域触发（触发模式页「状态栏」组，夕熙定）：左右区域
// 各自开关+宽度自定义，调试红框显示区域范围；左右区域各自
// 独立选四种手势（点击/长按/左滑/右滑）的动作，互不影响，
// 默认左右全关；打开区域后长按=标准模式，其余手势默认关闭
// 不抢系统行为（点状态栏回顶、下拉通知照常，只观察不拦截）。
// 动作值：0 关闭 / 1 标准 / 2 即时 / 3 冻结 / 4 套壳 /
// 5 编辑 / 6 历史 / 7 全屏翻译 / 8 全屏扫码 / 9 长截图。
#define ST_STATUS_BAR_LEFT_ENABLED_KEY CFSTR("STStatusBarLeftEnabled")
#define ST_STATUS_BAR_RIGHT_ENABLED_KEY CFSTR("STStatusBarRightEnabled")
#define ST_STATUS_BAR_LEFT_WIDTH_KEY CFSTR("STStatusBarLeftWidth")
#define ST_STATUS_BAR_RIGHT_WIDTH_KEY CFSTR("STStatusBarRightWidth")
#define ST_STATUS_BAR_DURATION_KEY CFSTR("STStatusBarLongDuration")
#define ST_STATUS_BAR_DEBUG_KEY CFSTR("STStatusBarDebugFrame")
// 旧版四手势全局动作键：只作左右独立键未写过时的初始兜底，
// 升级后两边先沿用旧选择，之后在设置里改哪边只写哪边。
#define ST_STATUS_BAR_TAP_ACTION_KEY CFSTR("STStatusBarTapAction")
#define ST_STATUS_BAR_LONG_ACTION_KEY CFSTR("STStatusBarLongAction")
#define ST_STATUS_BAR_SWIPE_LEFT_ACTION_KEY CFSTR("STStatusBarSwipeLeftAction")
#define ST_STATUS_BAR_SWIPE_RIGHT_ACTION_KEY CFSTR("STStatusBarSwipeRightAction")
#define ST_STATUS_BAR_LEFT_TAP_ACTION_KEY CFSTR("STStatusBarLeftTapAction")
#define ST_STATUS_BAR_LEFT_LONG_ACTION_KEY CFSTR("STStatusBarLeftLongAction")
#define ST_STATUS_BAR_LEFT_SWIPE_LEFT_ACTION_KEY CFSTR("STStatusBarLeftSwipeLeftAction")
#define ST_STATUS_BAR_LEFT_SWIPE_RIGHT_ACTION_KEY CFSTR("STStatusBarLeftSwipeRightAction")
#define ST_STATUS_BAR_RIGHT_TAP_ACTION_KEY CFSTR("STStatusBarRightTapAction")
#define ST_STATUS_BAR_RIGHT_LONG_ACTION_KEY CFSTR("STStatusBarRightLongAction")
#define ST_STATUS_BAR_RIGHT_SWIPE_LEFT_ACTION_KEY CFSTR("STStatusBarRightSwipeLeftAction")
#define ST_STATUS_BAR_RIGHT_SWIPE_RIGHT_ACTION_KEY CFSTR("STStatusBarRightSwipeRightAction")
// 编辑工具（设置首页「编辑工具」页）：工具栏顺序存 STTool 代码排列
// （默认 移动/涂鸦/箭头/打码/方框/高亮/文字/放大镜/裁切/撤销/重做/复制）；
// 涂鸦自动修正默认开（苹果备忘录式）：手指按住停顿满设定秒数才把
// 近似直线/方框/椭圆的笔画修正成标准图形，松手保留原笔迹；
// 范围 0–1 秒，默认 0.3 秒，0 秒按最短停顿 0.1 秒处理。
#define ST_EDITOR_TOOL_ORDER_KEY CFSTR("STEditorToolOrder")
#define ST_DOODLE_AUTO_CORRECT_KEY CFSTR("STDoodleAutoCorrectEnabled")
#define ST_DOODLE_AUTO_CORRECT_DELAY_KEY CFSTR("STDoodleAutoCorrectDelay")
static inline NSArray<NSNumber *> *STEditorDefaultToolOrder(void) {
    return @[@11, @1, @0, @2, @3, @4, @5, @6, @10, @7, @8, @9];
}
static inline NSArray<NSNumber *> *STEditorToolOrder(void) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(
        ST_EDITOR_TOOL_ORDER_KEY, ST_DOMAIN));
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)value) {
            if (![item isKindOfClass:NSNumber.class]) continue;
            NSNumber *code = @([(NSNumber *)item integerValue]);
            if (![STEditorDefaultToolOrder() containsObject:code] ||
                [order containsObject:code]) continue;
            [order addObject:code];
        }
    }
    // 无偏好/损坏/缺项：缺失工具按默认顺序补末尾，保证完整排列。
    for (NSNumber *code in STEditorDefaultToolOrder())
        if (![order containsObject:code]) [order addObject:code];
    return order;
}
static inline void STEditorSaveToolOrder(NSArray<NSNumber *> *order) {
    CFPreferencesSetAppValue(ST_EDITOR_TOOL_ORDER_KEY,
        (__bridge CFPropertyListRef)order, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
// 按键条选择（动作条/底部条共用）：bit i = 1 表示隐藏第 i 个按键，默认全部显示；
// 顺序偏好存按键 id 的排列数组，设置页拖动排序后写入。
static inline NSUInteger STBarHiddenMask(CFStringRef key, NSInteger count) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSUInteger mask = [value isKindOfClass:NSNumber.class] ? (NSUInteger)[value unsignedIntegerValue] : 0;
    mask &= (NSUInteger)((1u << (NSUInteger)count) - 1u);
    // 全关回退为全部显示，避免按键条无键可用。
    if (mask == (NSUInteger)((1u << (NSUInteger)count) - 1u)) mask = 0;
    return mask;
}
static inline NSArray<NSNumber *> *STBarOrder(CFStringRef key, NSInteger count) {
    STSyncPreferences();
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
// 动作条按键：0贴图 1复制 2保存 3分享 4编辑 5套壳 6OCR 7扫码 8历史 9关闭 10URL 11翻译 12AI（键盘侠） 13取字（键盘侠） 14翻译（键盘侠） 15截图（键盘侠）（12-15 键盘侠联动）16AI（AI服务中转站） 17录屏（区域录屏，长按套已选套壳）。
// 历史（8）/关闭（9）固定在动作卡片顶行（尺寸右侧）：不可隐藏、
// 不可排序，动作按键设置页不列出（与底部条关闭同口径）；id 保留
// 占位兼容旧顺序/隐藏位，STActionBarOrder/HiddenMask 统一过滤，
// 旧偏好里关掉的历史/关闭也恢复顶行显示。其余 16 键可开关+排序。
#define ST_ACTION_BAR_HIDDEN_KEY CFSTR("STActionBarHiddenMask")
#define ST_ACTION_BAR_ORDER_KEY CFSTR("STActionBarOrder")
#define ST_ACTION_BAR_COUNT 18
#define ST_ACTION_BAR_HISTORY_ID 8 // 卡片顶行历史（固定，不在动作按键页列出）
#define ST_ACTION_BAR_CLOSE_ID 9 // 卡片顶行关闭（固定，不在动作按键页列出）
#define ST_ACTION_BAR_URL_ID 10 // 动作 URL 键 id（点按/长按链接独立于首页 URL链接）
static inline NSUInteger STActionBarHiddenMask(void) {
    NSUInteger mask = STBarHiddenMask(ST_ACTION_BAR_HIDDEN_KEY,
                                      ST_ACTION_BAR_COUNT);
    mask &= ~((1u << ST_ACTION_BAR_HISTORY_ID) |
              (1u << ST_ACTION_BAR_CLOSE_ID));
    // 旧偏好只留历史/关闭、工具键全关时回退工具键全显，
    // 避免卡片只剩顶行（设置页关最后一个工具键本就拒绝）。
    NSUInteger toolMask = (NSUInteger)((1u << ST_ACTION_BAR_COUNT) - 1u) &
        ~((1u << ST_ACTION_BAR_HISTORY_ID) |
          (1u << ST_ACTION_BAR_CLOSE_ID));
    if ((mask & toolMask) == toolMask) mask = 0;
    return mask;
}
static inline NSArray<NSNumber *> *STActionBarOrder(void) {
    NSMutableArray<NSNumber *> *order =
        [STBarOrder(ST_ACTION_BAR_ORDER_KEY, ST_ACTION_BAR_COUNT) mutableCopy];
    [order removeObject:@(ST_ACTION_BAR_HISTORY_ID)]; // 顶行固定，不进工具行顺序
    [order removeObject:@(ST_ACTION_BAR_CLOSE_ID)];
    return order;
}
static inline void STActionBarSaveOrder(NSArray<NSNumber *> *order) {
    NSMutableArray<NSNumber *> *full = [order mutableCopy];
    [full removeObject:@(ST_ACTION_BAR_HISTORY_ID)]; // 历史/关闭不回写旧顺序
    [full removeObject:@(ST_ACTION_BAR_CLOSE_ID)];
    STBarSaveOrder(ST_ACTION_BAR_ORDER_KEY, full);
}
// 底部常驻条按键：0截图 1套壳 2长截图 3OCR 4URL 5关闭 6编辑 7翻译 8AI（键盘侠） 9取字（键盘侠） 10翻译（键盘侠） 11截图（键盘侠）（8-11 键盘侠联动）12扫码（全屏扫码）
// （新键补末尾，旧顺序兼容）。4URL 曾删除、现恢复（夕熙定）：
// 与动作 URL 键共用点按/长按链接，旧顺序/隐藏位直接沿用。
// 关闭（5）固定在底部条最后：不可隐藏、不可排序，设置页不列出；
// 其余 12 键可开关+排序。底部按键全部按全屏作用，不受选区影响
// （与动作卡片的选区作用区分）。
#define ST_BOTTOM_BAR_HIDDEN_KEY CFSTR("STBottomBarHiddenMask")
#define ST_BOTTOM_BAR_ORDER_KEY CFSTR("STBottomBarOrder")
#define ST_BOTTOM_BAR_COUNT 13
#define ST_BOTTOM_BAR_CLOSE_ID 5
#define ST_BOTTOM_BAR_URL_ID 4 // 底部 URL 键 id（与动作 URL 共用点按/长按链接）
static inline NSUInteger STBottomBarHiddenMask(void) {
    return STBarHiddenMask(ST_BOTTOM_BAR_HIDDEN_KEY, ST_BOTTOM_BAR_COUNT);
}
static inline NSArray<NSNumber *> *STBottomBarOrder(void) {
    return STBarOrder(ST_BOTTOM_BAR_ORDER_KEY, ST_BOTTOM_BAR_COUNT);
}
static inline void STBottomBarSaveOrder(NSArray<NSNumber *> *order) {
    STBarSaveOrder(ST_BOTTOM_BAR_ORDER_KEY, order);
}
// 动作/底部按键自定义名称：长按设置页行身改名，动作与底部
// 各存一份（id 口径不同、同名功能可分别命名）；字典键为 id
// 字符串。留空/等于默认/点恢复默认即删该项，实际按键与设置页
// 都回默认名。固定顶行历史/关闭、底部固定关闭不在设置页列出，
// 不参与改名。
#define ST_ACTION_BAR_CUSTOM_NAMES_KEY CFSTR("STActionBarCustomNames")
#define ST_BOTTOM_BAR_CUSTOM_NAMES_KEY CFSTR("STBottomBarCustomNames")
#define ST_EDITOR_TOOL_CUSTOM_NAMES_KEY CFSTR("STEditorToolCustomNames")
#define ST_BAR_CUSTOM_NAME_MAX_LENGTH 16
static inline NSString *STBarCustomName(CFStringRef key, NSInteger action) {
    if (action < 0) return nil;
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    id name = [(NSDictionary *)value objectForKey:
        [NSString stringWithFormat:@"%ld", (long)action]];
    if (![name isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [(NSString *)name stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length ||
        trimmed.length > ST_BAR_CUSTOM_NAME_MAX_LENGTH) return nil;
    return trimmed;
}
static inline void STBarSaveCustomName(CFStringRef key, NSInteger action,
                                       NSString *name) {
    if (action < 0) return;
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSMutableDictionary *names = [value isKindOfClass:NSDictionary.class]
        ? [(NSDictionary *)value mutableCopy]
        : [NSMutableDictionary dictionary];
    NSString *idKey = [NSString stringWithFormat:@"%ld", (long)action];
    NSString *trimmed = [name stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length &&
        trimmed.length <= ST_BAR_CUSTOM_NAME_MAX_LENGTH)
        names[idKey] = trimmed;
    else
        [names removeObjectForKey:idKey]; // 留空/恢复默认
    CFPreferencesSetAppValue(key, names.count
        ? (__bridge CFPropertyListRef)names : NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
static inline NSString *STActionBarCustomName(NSInteger action) {
    return STBarCustomName(ST_ACTION_BAR_CUSTOM_NAMES_KEY, action);
}
static inline NSString *STBottomBarCustomName(NSInteger action) {
    return STBarCustomName(ST_BOTTOM_BAR_CUSTOM_NAMES_KEY, action);
}
// 编辑工具自定义名称：设置「编辑工具」页长按行身改名，键为
// STTool 代码；编辑器工具栏与设置页同步显示，恢复口径同上。
static inline NSString *STEditorToolCustomName(NSInteger tool) {
    return STBarCustomName(ST_EDITOR_TOOL_CUSTOM_NAMES_KEY, tool);
}
// 框选外观：动作卡片/底部条背景色、选区框色（边框/圆点/尺寸文字），存 6 位 hex。
#define ST_CARD_BG_COLOR_KEY CFSTR("STActionCardBackgroundColor")
#define ST_SELECTION_COLOR_KEY CFSTR("STSelectionFrameColor")
#define ST_CARD_BG_ALPHA_KEY CFSTR("STActionCardBackgroundAlpha")
#define ST_SELECTION_ALPHA_KEY CFSTR("STSelectionFrameAlpha")
#define ST_SELECTION_GLOW_KEY CFSTR("STSelectionFrameGlow")
#define ST_SELECTION_STYLE_KEY CFSTR("STSelectionFrameStyle")
#define ST_BUTTON_GLOW_KEY CFSTR("STButtonTextGlow")
#define ST_BUTTON_GLOW_TIER_KEY CFSTR("STButtonGlowTier")
#define ST_BUTTON_ICON_COLOR_KEY CFSTR("STButtonIconCustomColor")
#define ST_BUTTON_ICON_SCALE_KEY CFSTR("STButtonIconScale")
#define ST_CARD_CORNER_RADIUS_KEY CFSTR("STActionCardCornerRadius")
#define ST_BUTTON_DISPLAY_MODE_KEY CFSTR("STButtonDisplayMode")
// 颜色存 6 位 RRGGBB 或 8 位 RRGGBBAA；不透明度另存滑杆值 0.1-1.0，
// 两者相乘为最终 alpha（取色器 alpha 与滑杆都生效）。
static inline UIColor *STHexColorValue(CFStringRef key, UIColor *fallback) {
    STSyncPreferences();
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
    STSyncPreferences();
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
    STSyncPreferences();
    id legacy = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_GLOW_KEY, ST_DOMAIN));
    // 炫光启用开关（图标炫光页）：明确关=0 档，档位值保留，
    // 再打开恢复原档。未写过开关时按旧口径（有档位用档位）。
    if ([legacy isKindOfClass:NSNumber.class] && ![legacy boolValue])
        return 0;
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_GLOW_TIER_KEY, ST_DOMAIN));
    if ([stored isKindOfClass:NSNumber.class])
        return MAX(0, MIN(9, [stored integerValue]));
    return ([legacy isKindOfClass:NSNumber.class] && [legacy boolValue]) ? 8 : 0;
}
static inline BOOL STButtonGlowEnabled(void) {
    return STButtonGlowTier() > 0;
}
// 动作/底部图标自定义颜色：未设置返回 nil。优先级
// 炫光档位 > 自定义色 > 默认前景：炫光开启覆盖自定义色
// （自定义值保留，关炫光恢复），炫光关时图标主体染该色
// （双调次层半透明保留），流光带照常扫过。
static inline UIColor *STButtonIconCustomColor(void) {
    return STHexColorValue(ST_BUTTON_ICON_COLOR_KEY, nil);
}
// 动作条/底部条图标大小缩放（外观滑杆 0.6–1.4，默认 1.0，基准 26pt）。
static inline CGFloat STButtonIconScale(void) {
    STSyncPreferences();
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ICON_SCALE_KEY, ST_DOMAIN));
    CGFloat scale = [stored isKindOfClass:NSNumber.class] ? [stored doubleValue] : 1.0;
    return MAX(0.6, MIN(1.4, scale));
}
// 动作/底部按键显示模式：0 纯图标，1 纯文字（居中，字号共用
// 图标大小缩放），2 图标+文字（默认，保持旧版观感）。
static inline NSInteger STButtonDisplayMode(void) {
    STSyncPreferences();
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_DISPLAY_MODE_KEY, ST_DOMAIN));
    if ([stored isKindOfClass:NSNumber.class])
        return MAX(0, MIN(2, [stored integerValue]));
    return 2;
}
static inline NSString *STButtonDisplayModeTitle(NSInteger mode) {
    if (mode == 0) return @"纯图标";
    if (mode == 1) return @"纯文字";
    return @"图标+文字";
}
// 动作卡片/底部条背景圆弧半径（口味调节滑杆 0–36pt，默认 24 现值；
// 0 = 方角，36 = 大圆弧。设定值可超底部条半高 28，套用时须按
// 各条实际尺寸钳到短边一半，否则连续圆角交叉成尖眼形，
// 见 STFreezeSelect.m STClampedBarCornerRadius）。
static inline CGFloat STActionCardCornerRadius(void) {
    STSyncPreferences();
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_CARD_CORNER_RADIUS_KEY, ST_DOMAIN));
    CGFloat radius = [stored isKindOfClass:NSNumber.class] ? [stored doubleValue] : 24.0;
    return MAX(0.0, MIN(36.0, radius));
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
// 套壳结果去向：0 相册（默认）1 粘贴板 2 每次询问
// 3 相册与粘贴板（成品同时存相册+复制到粘贴板）。不再悬浮贴图。
// 值 2 保留给每次询问兼容已选用户，新增双交付用 3。
#define ST_FRAME_RESULT_KEY CFSTR("STFrameResultDestination")
// 截图结果去向与套壳结果同四档、同值序，独立偏好键互不影响：
// 0 相册（默认，底部「截图」键走系统原版截屏+左下预览）
// 1 粘贴板 2 每次询问 3 相册与粘贴板（非相册档自抓屏交付，
// 无系统预览）。设置在「套壳功能」套壳结果下一行（夕熙定）。
#define ST_SCREENSHOT_RESULT_KEY CFSTR("STScreenshotResultDestination")
typedef NS_ENUM(NSInteger, STFrameResultDestination) {
    STFrameResultAlbum = 0,
    STFrameResultPasteboard = 1,
    STFrameResultAsk = 2,
    STFrameResultAlbumAndPasteboard = 3
};
static inline NSInteger STResultDestinationValue(CFStringRef key) {
    STSyncPreferences();
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSInteger v = [stored isKindOfClass:NSNumber.class] ? [stored integerValue] : 0;
    return MAX(0, MIN(3, v));
}
static inline NSInteger STFrameResultDestinationValue(void) {
    return STResultDestinationValue(ST_FRAME_RESULT_KEY);
}
static inline NSInteger STScreenshotResultDestinationValue(void) {
    return STResultDestinationValue(ST_SCREENSHOT_RESULT_KEY);
}
static inline NSString *STFrameResultDestinationTitle(NSInteger v) {
    return v == 1 ? @"粘贴板" :
        (v == 2 ? @"每次询问" :
        (v == 3 ? @"相册与粘贴板" : @"相册"));
}
static inline NSString *STScreenshotResultDestinationTitle(NSInteger v) {
    return STFrameResultDestinationTitle(v);
}
static inline NSArray<NSString *> *STButtonGlowTierNames(void) {
    return @[@"关闭", @"雪白", @"翠绿", @"冰蓝", @"芋紫", @"焰红", @"纯金",
             @"双色", @"彩色", @"亮彩"];
}
// 选区框样式：0 经典实线（整框细实线 1pt+八圆点，默认），
// 1 四边实线（四边整框实线 1.2pt、无圆点，贴选区边缘，
// 颜色/发光跟随框色与发光开关；样式值 1 不变，兼容此前已选该项的用户），
// 2 四角直线（四角直角 L 形直线，臂长 28pt、方头尖角、无圆点）。
// 三者靠路径几何+线宽+圆点区分，不只靠线帽。
typedef NS_ENUM(NSInteger, STSelectionFrameStyle) {
    STSelectionFrameStyleClassic = 0,
    STSelectionFrameStyleFourSides = 1,
    STSelectionFrameStyleCornerLines = 2
};
static inline NSInteger STSelectionFrameStyleValue(void) {
    STSyncPreferences();
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_SELECTION_STYLE_KEY, ST_DOMAIN));
    NSInteger v = [stored isKindOfClass:NSNumber.class] ? [stored integerValue] : 0;
    return MAX(0, MIN(2, v));
}
static inline NSString *STSelectionFrameStyleTitle(NSInteger v) {
    return v == STSelectionFrameStyleCornerLines ? @"四角直线" : (v == STSelectionFrameStyleFourSides ? @"四边实线" : @"经典实线");
}
// 选区框发光开关，默认开（辉光跟随框色）。
static inline BOOL STSelectionFrameGlowEnabled(void) {
    STSyncPreferences();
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
#define ST_OCR_AUTO_COPY_KEY CFSTR("STOCRAutoCopy")
#define ST_TRANSLATE_SERVICE_KEY CFSTR("STTranslateService")
#define ST_TRANSLATE_TARGET_KEY CFSTR("STTranslateTarget")
#define ST_TRANSLATE_TARGET_AUTO_DEFAULT_KEY CFSTR("STTranslateTargetAutoDefaultV1")
#define ST_TRANSLATE_YOUDAO_APP_KEY CFSTR("STTranslateYoudaoAppKey")
#define ST_TRANSLATE_YOUDAO_APP_SECRET_KEY CFSTR("STTranslateYoudaoAppSecret")
#define ST_TRANSLATE_BAIDU_APP_ID_KEY CFSTR("STTranslateBaiduAppId")
#define ST_TRANSLATE_BAIDU_SECRET_KEY CFSTR("STTranslateBaiduSecret")
// AI服务（中转站，OpenAI 兼容接口）：地址/密钥/模型只存本机
// CFPreferences 同域；框选图与问题发到用户填的中转站地址。
#define ST_AI_BASE_URL_KEY CFSTR("STAIBaseURL")
#define ST_AI_API_KEY_KEY CFSTR("STAIAPIKey")
#define ST_AI_MODEL_KEY CFSTR("STAIModel")
typedef NS_ENUM(NSInteger, STOCRService) {
    STOCRServiceVision = 0,   // 系统 Vision 本地（默认）
    STOCRServiceBaidu = 1,    // 百度 OCR
    STOCRServiceTencent = 2   // 腾讯 OCR
};
typedef NS_ENUM(NSInteger, STTranslateService) {
    STTranslateServiceOff = 0,    // 关闭（旧值，列表已删，读到按 Google）
    STTranslateServiceGoogle = 1, // Google（免API，免密钥）
    STTranslateServiceYoudao = 2, // 有道翻译
    STTranslateServiceBaidu = 3,  // 百度翻译
    STTranslateServiceSystem = 4, // Apple Translate（弹窗，不回传译文）
    STTranslateServiceDeepL = 5,  // DeepL（免API，网页免费接口，失败回退 Google）
    STTranslateServiceTencent = 6, // 已删占位（原腾讯翻译免API，数值保留防旧偏好串位，读到按 Google）
    STTranslateServiceYoudaoFree = 7, // 有道翻译（免API，网页版接口，免密钥）
    STTranslateServiceAppleNative = 8 // Apple Translate（原生，直连引擎回填译文）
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
    STTranslateTargetUkrainian = 18,
    // 自动中英追加尾部不改旧序号：中文译英文、其余译简中，
    // 有效目标按文本解析（见 STTranslateEffectiveTargetForText）。
    STTranslateTargetAutoZhEn = 19
};
static inline NSInteger STPrefInteger(CFStringRef key, NSInteger fallback, NSInteger maxValue) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    NSInteger result = [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value integerValue] : fallback;
    return MAX(0, MIN(maxValue, result));
}
static inline NSString *STPrefString(CFStringRef key) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if (![value isKindOfClass:NSString.class]) return @"";
    return [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
static inline NSString *STAIBaseURL(void) { return STPrefString(ST_AI_BASE_URL_KEY); }
static inline NSString *STAIAPIKey(void) { return STPrefString(ST_AI_API_KEY_KEY); }
static inline NSString *STAIModel(void) { return STPrefString(ST_AI_MODEL_KEY); }
static inline STOCRService STOCRServiceValue(void) {
    return (STOCRService)STPrefInteger(ST_OCR_SERVICE_KEY, STOCRServiceVision, STOCRServiceTencent);
}
static inline STTranslateService STTranslateServiceValue(void) {
    // 列表已删「关闭」与腾讯翻译：没存过/旧值停在关闭或
    // 腾讯（占位 6）都按 Google（免API），保证翻译入口永远
    // 有服务可用，不再报「未开启」出不了译文。
    NSInteger value = STPrefInteger(ST_TRANSLATE_SERVICE_KEY,
                                    STTranslateServiceGoogle,
                                    STTranslateServiceAppleNative);
    return (value <= 0 || value == STTranslateServiceTencent)
               ? STTranslateServiceGoogle
               : (STTranslateService)value;
}
static inline STTranslateTarget STTranslateTargetValue(void) {
    // 默认选择自动中英（夕熙定）：一次性迁移把目标切到自动
    // 中英并落标记，升级前显式选过的语言也先归到默认自动；
    // 迁移后用户再手动选的语言照常保存、不再被覆盖。沙盒
    // 宿主进程写偏好失败时标记落不下，本次仍返回自动中英，
    // 设置进程下次读到会把迁移真正落盘。
    STSyncPreferences();
    id migrated = CFBridgingRelease(CFPreferencesCopyAppValue(
        ST_TRANSLATE_TARGET_AUTO_DEFAULT_KEY, ST_DOMAIN));
    if (![migrated isKindOfClass:NSNumber.class] ||
        ![(NSNumber *)migrated boolValue]) {
        CFPreferencesSetAppValue(ST_TRANSLATE_TARGET_KEY,
            (__bridge CFPropertyListRef)@(STTranslateTargetAutoZhEn),
            ST_DOMAIN);
        CFPreferencesSetAppValue(ST_TRANSLATE_TARGET_AUTO_DEFAULT_KEY,
            (__bridge CFPropertyListRef)@YES, ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        return STTranslateTargetAutoZhEn;
    }
    return (STTranslateTarget)STPrefInteger(ST_TRANSLATE_TARGET_KEY,
        STTranslateTargetAutoZhEn, STTranslateTargetAutoZhEn);
}
// 文本是否中文占优（自动中英判定）：汉字加权——一个汉字信息
// 量约抵三个拉丁字母，中英混排的中文段（iPhone 设置、
// Face ID 与密码）不被英文品牌词带偏；英文整句夹少量汉字
// 仍判非中文。带假名/谚文且汉字不到其六倍判日/韩文
// （設定を変更 这类汉字重的日本语也不误判中文；中文整段
// 偶夹一两个假名仍判中文），其余译简中。
static inline BOOL STTextIsChineseDominant(NSString *text) {
    NSUInteger cjk = 0, kana = 0, hangul = 0, other = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 0x3400 && c <= 0x4DBF) ||
            (c >= 0x4E00 && c <= 0x9FFF) ||
            (c >= 0xF900 && c <= 0xFAFF)) cjk++;
        else if ((c >= 0x3040 && c <= 0x30FF) ||
                 (c >= 0x31F0 && c <= 0x31FF) ||
                 (c >= 0xFF66 && c <= 0xFF9D)) kana++;
        else if ((c >= 0x1100 && c <= 0x11FF) ||
                 (c >= 0x3130 && c <= 0x318F) ||
                 (c >= 0xAC00 && c <= 0xD7AF)) hangul++;
        else if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                 (c >= 0x00C0 && c <= 0x024F && c != 0x00D7 && c != 0x00F7) ||
                 (c >= 0x0370 && c <= 0x03FF) ||
                 (c >= 0x0400 && c <= 0x04FF) ||
                 (c >= 0x0590 && c <= 0x05FF) ||
                 (c >= 0x0600 && c <= 0x06FF) ||
                 (c >= 0x0900 && c <= 0x097F) ||
                 (c >= 0x0E00 && c <= 0x0E7F)) other++;
    }
    if (!cjk) return NO;
    if ((kana && cjk < kana * 6) ||
        (hangul && cjk < hangul * 6)) return NO;
    return cjk * 3 >= other;
}
// 有效目标解析：选自动中英时中文译英文、其余译简中；选了
// 固定语言原样返回。调用方按粒度传文本——全屏逐段传每段、
// 卡片/选区整段传全文（见 STTextServices 翻译管线）。
static inline STTranslateTarget STTranslateEffectiveTargetForText(
        STTranslateTarget configured, NSString *text) {
    if (configured != STTranslateTargetAutoZhEn) return configured;
    return STTextIsChineseDominant(text)
        ? STTranslateTargetEnglish : STTranslateTargetZhHans;
}
static inline NSArray<NSString *> *STOCRServiceTitles(void) {
    return @[@"系统 Vision", @"百度 OCR", @"腾讯 OCR"];
}
static inline NSArray<NSString *> *STTranslateServiceTitles(void) {
    // 下标与枚举对齐：0 关闭、6 腾讯均为已删占位，不显示。
    return @[@"关闭", @"Google（免API）", @"有道翻译", @"百度翻译", @"Apple Translate（弹窗）", @"DeepL（免API）", @"", @"有道翻译（免API）", @"Apple Translate（原生）"];
}
static inline NSArray<NSString *> *STTranslateTargetTitles(void) {
    return @[@"简体中文", @"English", @"日本語", @"한국어", @"繁體中文",
             @"Tiếng Việt", @"Français", @"Deutsch", @"Español", @"Русский",
             @"ไทย", @"العربية", @"Português", @"Italiano", @"Bahasa Indonesia",
             @"Nederlands", @"Polski", @"Türkçe", @"Українська",
             @"自动中英"];
}
// 目标语言弹窗显示顺序：自动中英（默认）排第一，其余按枚举
// 序；枚举值本身尾部追加不串旧偏好，显示序与存储值解耦。
static inline NSArray<NSNumber *> *STTranslateTargetDisplayOrder(void) {
    NSMutableArray<NSNumber *> *order =
        [NSMutableArray arrayWithObject:@(STTranslateTargetAutoZhEn)];
    for (NSInteger i = STTranslateTargetZhHans;
         i <= STTranslateTargetUkrainian; i++)
        [order addObject:@(i)];
    return order;
}
#define ST_EDIT_CLOSED CFSTR(ST_PREFIX "overlay.editclosed")
#define ST_REC_STATUS CFSTR(ST_PREFIX "rec.status")
#define ST_REC_STATUS_CLEAR CFSTR(ST_PREFIX "rec.status.clear")
#define ST_REC_BGM_CHOICE_KEY CFSTR("STRecBGMChoiceMade")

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
static inline id STPreferenceNumber(CFStringRef key) {
    id mirrored = [STSharedFlagsMirror() objectForKey:(__bridge NSString *)key];
    if ([mirrored isKindOfClass:NSNumber.class]) return mirrored;
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}
// 贴图历史保留张数（动作按键页点「贴图」行自定义填入，夕熙定）：
// 历史贴图（贴图/复制/保存/编辑共用一份历史）最多保留多少张，
// 超过自动清理日期最早的（原图+缩略图一起删）。默认 50
// （旧写死上限），可填 1–10000。读偏好域为准、镜像只兜底：
// 设置改完发 ST_CHANGED，SpringBoard 立刻按新张数清理，
// 若先读旧镜像会漏清这一轮（镜像由另一观察者刷新，顺序不定）。
#define ST_HISTORY_RETAIN_COUNT_KEY CFSTR("STHistoryRetainCount")
#define ST_HISTORY_RETAIN_DEFAULT 50
#define ST_HISTORY_RETAIN_MAX 10000
static inline NSUInteger STHistoryRetainCount(void) {
    STSyncPreferences();
    id value = CFBridgingRelease(
        CFPreferencesCopyAppValue(ST_HISTORY_RETAIN_COUNT_KEY, ST_DOMAIN));
    if (![value isKindOfClass:NSNumber.class])
        value = STPreferenceNumber(ST_HISTORY_RETAIN_COUNT_KEY);
    if (![value isKindOfClass:NSNumber.class])
        return ST_HISTORY_RETAIN_DEFAULT;
    NSInteger count = [value integerValue];
    if (count < 1) return ST_HISTORY_RETAIN_DEFAULT; // 损坏值不误删历史
    return (NSUInteger)MIN(count, ST_HISTORY_RETAIN_MAX);
}
static inline void STHistorySaveRetainCount(NSUInteger count) {
    count = MAX(1, MIN(count, (NSUInteger)ST_HISTORY_RETAIN_MAX));
    CFPreferencesSetAppValue(ST_HISTORY_RETAIN_COUNT_KEY,
        (__bridge CFPropertyListRef)@(count), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
static inline NSArray<NSString *> *STWatermarkFallbackDirs(void);
static inline id STWatermarkConfigValue(NSString *name) {
    // 兼容无根环境：依次在共享支持目录 / Preferences frames / /var/tmp 查找 wm.cfg。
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
    STSyncPreferences();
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
static inline NSString *STURLStandardLink(void) { return STURLPreferenceLink(ST_URL_STANDARD_LINK_KEY, @"ntonia://bzms"); }
static inline NSString *STURLInstantLink(void) { return STURLPreferenceLink(ST_URL_INSTANT_LINK_KEY, @"ntonia://jsms"); }
static inline NSString *STURLFreezeLink(void) { return STURLPreferenceLink(ST_URL_FREEZE_LINK_KEY, @"ntonia://djms"); }
// 动作 URL 键链接（默认空）：不读首页 URL链接的任何偏好，不联动。
static inline NSString *STURLButtonTapLink(void) { return STPrefString(ST_URL_BUTTON_TAP_LINK_KEY); }
static inline NSString *STURLButtonLongLink(void) { return STPrefString(ST_URL_BUTTON_LONG_LINK_KEY); }
static inline BOOL STURLButtonLinkIsValid(NSString *link) {
    NSRange sep = [link rangeOfString:@"://"];
    return sep.location != NSNotFound && sep.location > 0 &&
        link.length > sep.location + 3;
}
static inline BOOL STFlag(CFStringRef key, BOOL defaultValue) {
    BOOL found = NO;
    BOOL value = STPreferenceBool(key, &found);
    return found ? value : defaultValue;
}
static inline BOOL STRawEnabled(CFStringRef key) {
    return STFlag(key, YES);
}
// 放大镜形状（编辑功能设置里切圆形/方形，编辑界面长按放大镜
// 工具键切换并同步写回这里）：默认方形。圆形 A/B 固定正圆、
// 不可拉椭圆，大小靠 A 区滑杆/拖角调。读偏好域为准不走共享
// 镜像（编辑器内长按切换后镜像未刷新会读回旧形状）。
#define ST_MAGNIFIER_CIRCLE_KEY CFSTR("STMagnifierCircle")
static inline BOOL STMagnifierCircleEnabled(void) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(
        ST_MAGNIFIER_CIRCLE_KEY, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}
static inline void STSetMagnifierCircleEnabled(BOOL circle) {
    CFPreferencesSetAppValue(ST_MAGNIFIER_CIRCLE_KEY,
        (__bridge CFPropertyListRef)@(circle), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}
// OCR 自动过滤空格（默认关）：开时结果去掉全部空格（含英文词间空格、
// 全角空格、制表符），保留换行。过滤在 STOCRRecognize 出口统一做，
// 面板显示/复制/翻译/识别测试拿到的都是过滤后文本。
static inline BOOL STOCRFilterSpacesEnabled(void) {
    return STFlag(ST_OCR_FILTER_SPACES_KEY, NO);
}
// OCR 识别自动复制（默认关，夕熙定）：开时点 OCR 识别完直接
// 把文字复制到粘贴板、不弹结果卡片。只管 OCR 入口
// （runOCR：动作条/底部/贴图长按），翻译入口（runTranslate
// 选区翻译、全屏翻译）照常弹卡片/原位译文，不受影响；
// 设置页识别测试也不受影响。识别失败/回退说明照常提示。
static inline BOOL STOCRAutoCopyEnabled(void) {
    return STFlag(ST_OCR_AUTO_COPY_KEY, NO);
}
// 状态栏隐藏（特殊功能入口进子页面三开关，默认关，夕熙定）：
// 截图/套壳/长截图各一个开关，互不影响。截图开关沿用旧键，
// 套壳/长截图新键未写过时继承旧开关值（老用户开着的不丢），
// 子页面里拨动任一开关即写各自键、从此独立。
// 实现口径照 ScreenshotNoStatusBar：跟踪 _UIStatusBar/STUIStatusBar
// 视图，抓屏瞬间 hidden+alpha 0 并 flush，抓完恢复原值。
typedef NS_ENUM(NSInteger, STHideStatusBarKind) {
    STHideStatusBarKindScreenshot = 0, // 截图（复制/保存/原生/底部截图键）
    STHideStatusBarKindFrame = 1,      // 套壳（动作/底部/URL 套壳源图）
    STHideStatusBarKindLong = 2,       // 长截图（联动会话期隐藏）
    // 框选会话源图截图与套壳共用同一张：任一开关开就藏，
    // 保证套壳成品干净；标准模式动作时重抓按动作类别分流，
    // 冻结/即时定格图两类同图（见 Overlay.m/STFreezeSelect.m）。
    STHideStatusBarKindSession = 3,
};
#define ST_HIDE_STATUS_BAR_KEY CFSTR("STHideStatusBarInScreenshot")
#define ST_HIDE_STATUS_BAR_FRAME_KEY CFSTR("STHideStatusBarInFrame")
#define ST_HIDE_STATUS_BAR_LONG_KEY CFSTR("STHideStatusBarInLongshot")
static inline CFStringRef STHideStatusBarKeyForKind(STHideStatusBarKind kind) {
    switch (kind) {
        case STHideStatusBarKindFrame: return ST_HIDE_STATUS_BAR_FRAME_KEY;
        case STHideStatusBarKindLong: return ST_HIDE_STATUS_BAR_LONG_KEY;
        default: return ST_HIDE_STATUS_BAR_KEY;
    }
}
static inline BOOL STHideStatusBarEnabled(STHideStatusBarKind kind) {
    // 偏好域为准、镜像兜底（同总开关口径）：镜像优先时设置里
    // 刚打开、镜像还是旧关值，动作按键截图就不隐藏状态栏。
    STSyncPreferences();
    if (kind == STHideStatusBarKindSession)
        return STHideStatusBarEnabled(STHideStatusBarKindScreenshot) ||
               STHideStatusBarEnabled(STHideStatusBarKindFrame);
    CFStringRef key = STHideStatusBarKeyForKind(kind);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if ([value isKindOfClass:NSNumber.class])
        return [value boolValue];
    if (kind != STHideStatusBarKindScreenshot) {
        // 套壳/长截图键未写过：继承旧单开关值。
        id legacy = CFBridgingRelease(
            CFPreferencesCopyAppValue(ST_HIDE_STATUS_BAR_KEY, ST_DOMAIN));
        if ([legacy isKindOfClass:NSNumber.class])
            return [legacy boolValue];
    }
    return STFlag(key, NO);
}
static inline BOOL STHideStatusBarInScreenshotEnabled(void) {
    return STHideStatusBarEnabled(STHideStatusBarKindScreenshot);
}
// 让当前进程 applicationState 临时报告 Active（SpringBoard 编辑器弹键盘需要），
// 实现在 Tweak.xm 的 UIApplication hook；默认 NO，不改变正常状态。
FOUNDATION_EXPORT void STSetForcedActiveState(BOOL forced);
// Sileo/Saily 长按描述翻译开关（翻译服务页「SILEO/SAILY」组，
// 默认开）：宿主进程触发前现读偏好域，设置里关掉立即失效、
// 不等镜像刷新；偏好域无值（从未写过）默认开。
static inline BOOL STSileoSailyTranslateEnabled(void) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(
        ST_SILEO_SAILY_TRANSLATE_KEY, ST_DOMAIN));
    if ([value isKindOfClass:NSNumber.class])
        return [value boolValue];
    return YES;
}
// 特殊功能开关（默认关，夕熙定）：截图仅保留选区框开时，
// 选区中点底部截图键整屏入镜只留选区框（压暗/边框/手柄），
// 动作卡片与底部按键不进图；关时保持旧口径（选区框+双卡
// 入镜）。触发前现读偏好域，设置里拨完立即生效；偏好域
// 无值退镜像、再退默认关。
static inline BOOL STScreenshotKeepSelectionFrameEnabled(void) {
    STSyncPreferences();
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(
        ST_SCREENSHOT_KEEP_SELECTION_FRAME_KEY, ST_DOMAIN));
    if ([value isKindOfClass:NSNumber.class])
        return [value boolValue];
    return STFlag(ST_SCREENSHOT_KEEP_SELECTION_FRAME_KEY, NO);
}
static inline BOOL STMasterEnabled(void) {
    // 总开关以偏好域为准，不走 STPreferenceBool 的共享镜像优先：
    // 镜像只在 ST_CHANGED/装监听时刷新，通知漏掉时旧镜像（关）
    // 会压过设置里已打开的开关，触发全失效还查不出。调用方
    // 触发前已 STSyncPreferences，设置页读前已同步；偏好域无值
    // 才退镜像、再退默认开。
    id value = CFBridgingRelease(
        CFPreferencesCopyAppValue(ST_MASTER_KEY, ST_DOMAIN));
    if ([value isKindOfClass:NSNumber.class])
        return [value boolValue];
    return STRawEnabled(ST_MASTER_KEY);
}
static inline CGFloat STFloatValue(CFStringRef key, CGFloat defaultValue) {
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : defaultValue;
}
// 自定义触发参数（读出统一钳制，设置滑杆与 SpringBoard 触发共用）。
static inline BOOL STLockLongTriggerEnabled(void) {
    return STFlag(ST_LOCK_LONG_TRIGGER_ENABLED_KEY, NO);
}
static inline CGFloat STLockLongDuration(void) {
    return MAX(0.1, MIN(1.0,
        STFloatValue(ST_LOCK_LONG_DURATION_KEY, 0.8)));
}
// 锁屏长按模式：1 标准 / 2 即时 / 3 冻结，默认标准，越界回标准。
static inline NSInteger STLockLongMode(void) {
    NSInteger mode = (NSInteger)STFloatValue(ST_LOCK_LONG_MODE_KEY, 1);
    return (mode >= 1 && mode <= 3) ? mode : 1;
}
static inline BOOL STStatusBarLeftEnabled(void) {
    return STFlag(ST_STATUS_BAR_LEFT_ENABLED_KEY, NO);
}
static inline BOOL STStatusBarRightEnabled(void) {
    return STFlag(ST_STATUS_BAR_RIGHT_ENABLED_KEY, NO);
}
static inline CGFloat STStatusBarLeftWidth(void) {
    return MAX(40.0, MIN(200.0,
        STFloatValue(ST_STATUS_BAR_LEFT_WIDTH_KEY, 110.0)));
}
static inline CGFloat STStatusBarRightWidth(void) {
    return MAX(40.0, MIN(200.0,
        STFloatValue(ST_STATUS_BAR_RIGHT_WIDTH_KEY, 110.0)));
}
static inline CGFloat STStatusBarDuration(void) {
    return MAX(0.1, MIN(1.0,
        STFloatValue(ST_STATUS_BAR_DURATION_KEY, 0.5)));
}
static inline BOOL STStatusBarDebugFrame(void) {
    return STFlag(ST_STATUS_BAR_DEBUG_KEY, NO);
}
static inline NSInteger STStatusBarAction(CFStringRef key,
                                          NSInteger defaultAction) {
    NSInteger action = (NSInteger)STFloatValue(key, defaultAction);
    return (action >= 0 && action <= 9) ? action : defaultAction;
}
// side：0 左 / 1 右；gesture：0 点击 / 1 长按 / 2 左滑 / 3 右滑。
static inline CFStringRef STStatusBarSideActionKey(NSInteger side,
                                                   NSInteger gesture) {
    CFStringRef keys[2][4] = {
        {ST_STATUS_BAR_LEFT_TAP_ACTION_KEY,
         ST_STATUS_BAR_LEFT_LONG_ACTION_KEY,
         ST_STATUS_BAR_LEFT_SWIPE_LEFT_ACTION_KEY,
         ST_STATUS_BAR_LEFT_SWIPE_RIGHT_ACTION_KEY},
        {ST_STATUS_BAR_RIGHT_TAP_ACTION_KEY,
         ST_STATUS_BAR_RIGHT_LONG_ACTION_KEY,
         ST_STATUS_BAR_RIGHT_SWIPE_LEFT_ACTION_KEY,
         ST_STATUS_BAR_RIGHT_SWIPE_RIGHT_ACTION_KEY}};
    if (side < 0 || side > 1 || gesture < 0 || gesture > 3)
        return ST_STATUS_BAR_LEFT_TAP_ACTION_KEY;
    return keys[side][gesture];
}
static inline NSInteger STStatusBarSideAction(NSInteger side,
                                              NSInteger gesture) {
    NSInteger defaultAction = gesture == 1 ? 1 : 0;
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(
        STStatusBarSideActionKey(side, gesture), ST_DOMAIN));
    if ([value isKindOfClass:NSNumber.class]) {
        NSInteger action = [value integerValue];
        return (action >= 0 && action <= 9) ? action : defaultAction;
    }
    // 独立键没写过：沿用旧全局选择，两边初始一致，改一边后
    // 另一边仍读旧值不受影响。
    CFStringRef legacyKeys[4] = {
        ST_STATUS_BAR_TAP_ACTION_KEY, ST_STATUS_BAR_LONG_ACTION_KEY,
        ST_STATUS_BAR_SWIPE_LEFT_ACTION_KEY,
        ST_STATUS_BAR_SWIPE_RIGHT_ACTION_KEY};
    if (gesture < 0 || gesture > 3) return defaultAction;
    return STStatusBarAction(legacyKeys[gesture], defaultAction);
}
static inline NSArray<NSString *> *STStatusBarActionTitles(void) {
    return @[@"关闭", @"标准模式", @"即时模式", @"冻结模式",
             @"套壳", @"编辑", @"历史", @"全屏翻译",
             @"全屏扫码", @"长截图"];
}
static inline BOOL STDoodleAutoCorrectEnabled(void) {
    return STFlag(ST_DOODLE_AUTO_CORRECT_KEY, YES);
}
static inline CGFloat STDoodleAutoCorrectDelay(void) {
    return MAX(0.0, MIN(1.0,
        STFloatValue(ST_DOODLE_AUTO_CORRECT_DELAY_KEY, 0.3)));
}
// 提示开关（口味调节最下面「提示」卡片，夕熙定）：插件的
// 弹窗/胶囊提示按类可关，默认全开。分类口径：
// copy 复制（已复制/已复制译文/原文/链接/电话/数字/N段）、
// save 保存（已保存到相册）、frame 套壳（已套壳…/录屏套壳
// 完成/已取消套壳）、fallback 回退（已改用/已走/失败已用…）、
// failure 失败（失败/
// 无法/未安装/不支持/未填写等）、ocr OCR识别（识别中…）、
// translate 翻译识别（翻译中…）、delete 历史贴图删除（已删除）、
// other 已是目标语言无需翻译（目标语言等没归类的）。其余进行中
// 提示（处理中…/生成中…等）不设开关、照常显示。需用户选择的
// 弹窗（套壳去向/扫码打开/目标语言选择/BGM 选择）和设置页里
// 的测试结果不算提示，不受开关管。
// 顺序与口味调节「提示」卡片行序一致：标题字数短上长下
// （夕熙定），OCR识别/翻译识别排失败提示正下方（夕熙定），
// 设置页标题/图标/颜色数组按同序对齐，改行名长度或增删
// 开关时两边一起调。
static inline NSArray<NSString *> *STNoticeCategoryKeys(void) {
    return @[@"copy", @"save", @"frame",
             @"fallback", @"failure", @"ocr", @"translate",
             @"delete", @"other"];
}
static inline BOOL STNoticeEnabled(NSString *category) {
    STSyncPreferences();
    NSString *key = [@"STNotice_" stringByAppendingString:category];
    return STFlag((__bridge CFStringRef)key, YES);
}
static inline NSString *STNoticeCategoryForText(NSString *text) {
    if (!text.length) return @"other";
    // 回退先判：文案常带「失败」二字（X失败，已用Y）。
    if ([text containsString:@"已改用"] ||
        [text containsString:@"已走"] ||
        [text containsString:@"回退"] ||
        [text containsString:@"失败，已用"] ||
        [text containsString:@"失败,已用"] ||
        [text containsString:@"未走"])
        return @"fallback";
    // OCR/翻译识别进行中胶囊各有开关（夕熙定）：只认以
    // 识别中…/翻译中…结尾的进行中文案；带回退措辞的
    // （已走…翻译中…）已在上面归回退，不被这里抢走。
    if ([text hasSuffix:@"识别中…"]) return @"ocr";
    if ([text hasSuffix:@"翻译中…"]) return @"translate";
    // progress 仅作内部识别（无开关，见 STNoticeAllowedForText）。
    if ([text hasSuffix:@"…"] ||
        [text containsString:@"处理中"] ||
        [text containsString:@"识别中"] ||
        [text containsString:@"翻译中"] ||
        [text containsString:@"生成中"])
        return @"progress";
    // 未安装…已复制链接是失败告知，不算复制成功。
    if ([text hasPrefix:@"未安装"] || [text containsString:@"失败"] ||
        [text containsString:@"无法"] || [text containsString:@"不支持"] ||
        [text containsString:@"未填写"] || [text containsString:@"未识别"] ||
        [text containsString:@"没有"] || [text containsString:@"暂无"] ||
        [text containsString:@"无效"] || [text containsString:@"不存在"] ||
        [text containsString:@"请先"] || [text containsString:@"请在设置"] ||
        [text containsString:@"未开启"] || [text containsString:@"未选择"] || [text containsString:@"打不开"] ||
        [text containsString:@"权限"])
        return @"failure";
    if ([text containsString:@"已复制"]) return @"copy";
    if ([text containsString:@"套壳"]) return @"frame";
    if ([text containsString:@"已保存"]) return @"save";
    if ([text containsString:@"已删除"]) return @"delete";
    return @"other";
}
static inline BOOL STNoticeAllowedForText(NSString *text) {
    if (!text.length) return NO;
    NSString *category = STNoticeCategoryForText(text);
    if ([category isEqualToString:@"progress"]) return YES;
    return STNoticeEnabled(category);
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
// 贴图长按菜单共用同一 key 即自动同步。存素材根「图标素材」夹
// （STCustomIconFolder，见文件头；设置进程 mobile 写入、SpringBoard
// mobile 读取，rootless/roothide 均为真实 /var/mobile 路径；
// 目录 755、文件 644 保证跨进程可读。宿主 App 沙盒可能读不到，
// 读不到时回退内置图标，与旧 Preferences 路径同口径）。
static inline NSString *STCustomIconPath(NSString *key) {
    if (!key.length) return nil;
    NSCharacterSet *bad = [[NSCharacterSet alphanumericCharacterSet] invertedSet];
    if ([key rangeOfCharacterFromSet:bad].location != NSNotFound) return nil;
    return [STCustomIconFolder() stringByAppendingPathComponent:
            [key stringByAppendingPathExtension:@"png"]];
}
// 中文文件名也认（夕熙定）：用户在 Filza 里直接丢「编辑.png」
// 与丢 edit.png 等效。中文名以图标更改页的功能名为准；编辑界面
// 与动作条/底部条重名的复制/保存/套壳用「编辑-」前缀区分，
// 保持编辑图标独立、不被普通中文名串改。英文名优先于中文名：
// 设置里选图存英文名并清掉同功能中文名，恢复默认两边一起清，
// 避免旧中文图在英文图删除后又冒出来。
static inline NSArray<NSString *> *STCustomIconChineseNames(NSString *key) {
    if ([key isEqualToString:@"pin"]) return @[@"贴图"];
    if ([key isEqualToString:@"copy"]) return @[@"复制"];
    if ([key isEqualToString:@"save"]) return @[@"保存"];
    if ([key isEqualToString:@"share"]) return @[@"分享"];
    if ([key isEqualToString:@"edit"]) return @[@"编辑"];
    if ([key isEqualToString:@"frame"]) return @[@"套壳"];
    if ([key isEqualToString:@"ocr"]) return @[]; // OCR.png 即 ocr.png
    if ([key isEqualToString:@"qrcode"]) return @[@"扫码", @"二维码"];
    if ([key isEqualToString:@"history"]) return @[@"历史", @"历史记录"];
    if ([key isEqualToString:@"close"]) return @[@"关闭", @"关闭此图"];
    if ([key isEqualToString:@"link"]) return @[@"URL", @"url", @"链接"];
    if ([key isEqualToString:@"translate"]) return @[@"翻译"];
    if ([key isEqualToString:@"ai"])
        return @[@"AI（键盘侠）", @"AI键盘侠"]; // AI.png 即 ai.png
    if ([key isEqualToString:@"aitext"])
        return @[@"取字（键盘侠）", @"取字键盘侠", @"取字"];
    if ([key isEqualToString:@"aitranslate"])
        return @[@"翻译（键盘侠）", @"翻译键盘侠"];
    if ([key isEqualToString:@"kbshot"])
        return @[@"截图（键盘侠）", @"截图键盘侠"];
    if ([key isEqualToString:@"record"]) return @[@"录屏", @"区域录屏"];
    if ([key isEqualToString:@"camera"]) return @[@"截图"];
    if ([key isEqualToString:@"longshot"]) return @[@"长截图"];
    if ([key isEqualToString:@"shadow"]) return @[@"阴影"];
    if ([key isEqualToString:@"trash"]) return @[@"关闭全部", @"全部关闭"];
    if ([key isEqualToString:@"mkMove"]) return @[@"移动", @"编辑-移动"];
    if ([key isEqualToString:@"mkDoodle"]) return @[@"涂鸦", @"编辑-涂鸦"];
    if ([key isEqualToString:@"mkArrow"]) return @[@"箭头", @"编辑-箭头"];
    if ([key isEqualToString:@"mkMosaic"])
        return @[@"打码", @"马赛克", @"编辑-打码"];
    if ([key isEqualToString:@"mkRect"]) return @[@"方框", @"编辑-方框"];
    if ([key isEqualToString:@"mkHighlight"])
        return @[@"高亮", @"编辑-高亮"];
    if ([key isEqualToString:@"mkText"]) return @[@"文字", @"编辑-文字"];
    if ([key isEqualToString:@"mkMagnifier"])
        return @[@"放大镜", @"编辑-放大镜"];
    if ([key isEqualToString:@"mkEditCrop"])
        return @[@"裁切", @"裁剪", @"编辑-裁切"];
    if ([key isEqualToString:@"mkUndo"]) return @[@"撤销", @"编辑-撤销"];
    if ([key isEqualToString:@"mkRedo"]) return @[@"重做", @"编辑-重做"];
    if ([key isEqualToString:@"mkCopy"])
        return @[@"编辑-复制", @"编辑复制"];
    if ([key isEqualToString:@"editorFrame"])
        return @[@"编辑-套壳", @"编辑套壳"];
    if ([key isEqualToString:@"editorCheck"])
        return @[@"已套壳", @"编辑-已套壳"];
    if ([key isEqualToString:@"mkSave"])
        return @[@"编辑-保存", @"编辑保存"];
    if ([key isEqualToString:@"mkCancel"]) return @[@"取消", @"编辑-取消"];
    if ([key isEqualToString:@"moveh"]) return @[@"看原文", @"看译文"];
    return @[];
}
static inline NSArray<NSString *> *STCustomIconCandidatePaths(NSString *key) {
    NSString *english = STCustomIconPath(key);
    if (!english) return @[];
    NSMutableArray<NSString *> *paths =
        [NSMutableArray arrayWithObject:english];
    for (NSString *name in STCustomIconChineseNames(key)) {
        for (NSString *ext in @[@"png", @"PNG"]) {
            [paths addObject:[STCustomIconFolder()
                stringByAppendingPathComponent:
                    [name stringByAppendingPathExtension:ext]]];
        }
    }
    return paths;
}
static inline UIImage *STCustomButtonIcon(NSString *key) {
    // 建卡时每键探一遍候选路径（英文+中文名×2 扩展名，约 7 次
    // 文件打开/键，动作+底部约 25 键）同步堵主线程。按 key 缓存
    // 命中与未命中，图标素材夹 mtime 变了（增删/原子替换）整表失效，
    // 设置里换图标下次触发照常生效；每 call 只剩一次 stat。
    static NSMutableDictionary *cache = nil;
    static NSTimeInterval folderStamp = -1;
    static NSTimeInterval lastStampCheck = 0;
    if (!cache) cache = [NSMutableDictionary dictionary];
    // 建卡一突发约 25 键逐个 stat 同一文件夹纯浪费：0.25s 内
    // 只查一次 mtime（与偏好同步同节流口径），换图标后下次
    // 触发照常生效。
    NSTimeInterval nowCheck = [NSDate timeIntervalSinceReferenceDate];
    if (nowCheck - lastStampCheck >= 0.25) {
        lastStampCheck = nowCheck;
        struct stat st;
        NSTimeInterval stamp =
            stat(STCustomIconFolder().fileSystemRepresentation, &st) == 0
                ? (NSTimeInterval)st.st_mtimespec.tv_sec +
                      st.st_mtimespec.tv_nsec / 1e9
                : 0;
        if (stamp != folderStamp) {
            folderStamp = stamp;
            [cache removeAllObjects];
        }
    }
    id hit = cache[key];
    if (hit) return hit == NSNull.null ? nil : (UIImage *)hit;
    UIImage *found = nil;
    for (NSString *path in STCustomIconCandidatePaths(key)) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
        if (image.CGImage) { found = image; break; }
    }
    cache[key] = found ?: NSNull.null;
    return found;
}
static inline BOOL STHasCustomButtonIcon(NSString *key) {
    for (NSString *path in STCustomIconCandidatePaths(key)) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:path])
            return YES;
    }
    return NO;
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
    STEnsureAssetFolders();
    if (![png writeToFile:path atomically:YES]) return NO;
    chmod(path.fileSystemRepresentation, 0644);
    // 设置里选的新图以英文名落地，清掉同功能旧中文名文件，
    // 免得以后删英文名时旧中文图又被认回来。
    NSArray<NSString *> *paths = STCustomIconCandidatePaths(key);
    for (NSUInteger i = 1; i < paths.count; i++)
        [[NSFileManager defaultManager] removeItemAtPath:paths[i]
                                                   error:nil];
    return YES;
}
static inline void STRemoveCustomButtonIcon(NSString *key) {
    // 恢复默认：英文名与中文名一起清，只清一边会立刻被另一边顶上。
    for (NSString *path in STCustomIconCandidatePaths(key))
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}
static inline void STRemoveAllCustomButtonIcons(void) {
    // 只清「图标素材」夹内自定义图标，文件夹与命名说明保留
    // （素材根五夹常驻，说明删了用户又不知道怎么命名）。
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in [fm contentsOfDirectoryAtPath:STCustomIconFolder()
                                                    error:nil]) {
        if ([name isEqualToString:STCustomIconGuideFileName()]) continue;
        [fm removeItemAtPath:[STCustomIconFolder()
            stringByAppendingPathComponent:name] error:nil];
    }
    STEnsureCustomIconGuide();
}

static inline NSArray<NSString *> *STLiveMarkerPaths(void) {
    return @[@"/var/tmp/STLiveFramed", @"/private/var/tmp/STLiveFramed",
             @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames/liveframed"];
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
    STSyncPreferences();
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
    STSyncPreferences();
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
    return [NSURL fileURLWithPath:STBGMFolderPath() isDirectory:YES];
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

// 录屏套壳不保留原视频（套壳不保留原图已删，有套壳结果管去向）。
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
static inline void STDiagLog(NSString *message) {
    @try {
        // formatter/候选路径缓存：每条日志现建 formatter+
        // 拼路径+建目录+fsync，OCR 派发链上串行堵主线程。
        // 诊断日志不 fsync（崩溃至多丢最后一行，可接受）。
        static NSDateFormatter *fmt = nil;
        static NSArray<NSString *> *paths = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            fmt = [NSDateFormatter new];
            fmt.dateFormat = @"HH:mm:ss.SSS";
            paths = STDiagLogCandidatePaths();
            for (NSString *path in paths)
                [[NSFileManager defaultManager]
                    createDirectoryAtPath:path.stringByDeletingLastPathComponent
                    withIntermediateDirectories:YES attributes:nil error:nil];
        });
        NSString *line = [NSString stringWithFormat:@"[%@][%@] %@\n", [fmt stringFromDate:[NSDate date]],
                          NSProcessInfo.processInfo.processName, message ?: @""];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in paths) {
            int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0666);
            if (fd < 0) continue;
            BOOL wrote = NO;
            if (flock(fd, LOCK_EX) == 0) {
                struct stat st = {0};
                if (fstat(fd, &st) == 0 && st.st_size > 65536) { ftruncate(fd, 0); lseek(fd, 0, SEEK_SET); }
                const uint8_t *bytes = (const uint8_t *)data.bytes; size_t left = data.length;
                while (left) { ssize_t n = write(fd, bytes, left); if (n <= 0) break; bytes += n; left -= (size_t)n; }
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
typedef NS_ENUM(NSInteger, STWatermarkMode) {
    STWatermarkModeBeforeFrame = 0,   // watermark the source photo/video first, then frame it
    STWatermarkModeAfterFrame = 1     // frame first, then overlay the watermark over the whole output
};
static inline NSString *STWatermarkPath(void) {
    // 必须放在截图服务进程可读的共享支持目录（与 active.stf 同目录）。
    return [STSharedSupportFolder() stringByAppendingPathComponent:@"watermark.png"];
}
#define ST_WATERMARK_ACTIVE_KEY CFSTR("STWatermarkActiveFile")
// 把旧版素材复制到新素材根 /var/mobile/ScreenshotTools/ 各夹（只复制
// 不删除、已有不覆盖）：旧根 /var/mobile/Documents/截图工具素材
// 下的套壳/水印/BGM素材/历史记录，以及更旧的 Preferences frames
// 里的 UUID 套壳夹、watermark_library、custom-icons 与 .bgm 目录。
// postinst 安装时也会做同一迁移，装完不用先开设置素材就在。
// 迁移只做一次：内部标记文件写下后永不再跑。旧逻辑每次开设置/
// 重装都重跑「只补缺失」——UUID 套壳夹复制进素材库后会被
// STMigrateLegacyFrameFolders 改名成素材名，目标 UUID 夹随即
// 缺失，下次又复制一份、改名时重名加序号，越积越多（5、5 2、
// 5 3…）；用户删掉的素材也会被旧根补复制回来。标记在内部
// Preferences frames 目录（与 postinst 同一路径），不在用户素材
// 根里，用户删素材不会误删标记；标记被清掉时至多重跑一次，
// FrameLibrary 的同内容去重兜底不再生成序号副本。
static inline NSString *STLegacyAssetMigrationMarkerPath(void) {
    return @"/var/mobile/Library/Preferences/"
           @"com.netskao.screenshottools.frames/legacy-assets-migrated";
}
static inline void STMigrateLegacyAssetFoldersIfNeeded(void) {
    STMigrateAssetRootRenameIfNeeded();
    STEnsureAssetFolders();
    NSFileManager *markerFM = NSFileManager.defaultManager;
    NSString *marker = STLegacyAssetMigrationMarkerPath();
    if ([markerFM fileExistsAtPath:marker]) return;
    NSString *oldRoot = @"/var/mobile/Documents/截图工具素材";
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"套壳素材"],
        STFrameLibraryFolder());
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"水印素材"],
        STWatermarkLibraryFolder());
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"BGM素材"],
        STBGMFolderPath());
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"BGM"],
        STBGMFolderPath());
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"历史记录"],
        STHistoryFolder());
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"历史贴图"],
        STHistoryFolder());
    STCopyMissingAssetItems(
        [oldRoot stringByAppendingPathComponent:@"图标素材"],
        STCustomIconFolder());
    NSString *oldFrames =
        @"/var/mobile/Library/Preferences/com.netskao.screenshottools.frames";
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *sub in [fm contentsOfDirectoryAtPath:oldFrames
                                                  error:nil]) {
        if (![[NSUUID alloc] initWithUUIDString:sub]) continue;
        STCopyMissingAssetItems(
            [oldFrames stringByAppendingPathComponent:sub],
            [STFrameLibraryFolder() stringByAppendingPathComponent:sub]);
    }
    STCopyMissingAssetItems(
        [oldFrames stringByAppendingPathComponent:@"watermark_library"],
        STWatermarkLibraryFolder());
    STCopyMissingAssetItems(
        [oldFrames stringByAppendingPathComponent:@"custom-icons"],
        STCustomIconFolder());
    STCopyMissingAssetItems(
        @"/var/mobile/Library/Preferences/com.netskao.screenshottools.bgm",
        STBGMFolderPath());
    // 旧素材根里可能落过水印开关标记/wm.cfg（内部文件）：补复制到
    // Preferences frames 回退目录，素材根不再作回退目录免内部文件
    // 混进用户素材夹。
    for (NSString *name in @[@"wm.cfg", @"wm.shot", @"wm.frame",
                             @"wm.long", @"wm.rec"]) {
        NSString *src = [oldRoot stringByAppendingPathComponent:name];
        NSString *dst = [oldFrames stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:src] && ![fm fileExistsAtPath:dst])
            [fm copyItemAtPath:src toPath:dst error:nil];
    }
    STEnsureAssetFolders();
    // 写一次性标记：之后开设置/重装都不再从旧目录补复制，
    // 用户在新素材根删掉的素材不会复活、UUID 夹不会反复生成。
    [fm createDirectoryAtPath:marker.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES
                         attributes:@{NSFilePosixPermissions: @0755}
                              error:nil];
    if ([@"1\n" writeToFile:marker atomically:YES
                    encoding:NSUTF8StringEncoding error:nil])
        chmod(marker.fileSystemRepresentation, 0644);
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
#define ST_WATERMARK_LONG_KEY CFSTR("STWatermarkLongEnabled")
#define ST_WATERMARK_REC_KEY CFSTR("STWatermarkRecEnabled")
// 共享目录里的开关标记文件（截图服务一定能读到；由 SpringBoard/设置写入）
static inline NSString *STWatermarkMarkerPath(CFStringRef key) {
    NSString *name = nil;
    if (CFEqual(key, ST_WATERMARK_SHOT_KEY)) name = @"wm.shot";
    else if (CFEqual(key, ST_WATERMARK_FRAME_KEY)) name = @"wm.frame";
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
    // 素材根 /var/mobile/ScreenshotTools 不作回退目录：wm.cfg/标记是内部
    // 文件，不混进用户素材夹（旧根里的已由迁移补到 Preferences）。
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
    STSyncPreferences();
    BOOL legacyFound = NO;
    id legacyValue = CFBridgingRelease(CFPreferencesCopyAppValue(ST_WATERMARK_ENABLED_KEY, ST_DOMAIN));
    BOOL legacy = NO;
    if ([legacyValue isKindOfClass:NSNumber.class]) { legacyFound = YES; legacy = [legacyValue boolValue]; }
    CFStringRef keys[] = {ST_WATERMARK_SHOT_KEY, ST_WATERMARK_FRAME_KEY, ST_WATERMARK_LONG_KEY, ST_WATERMARK_REC_KEY};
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
        NSString *namesBool[] = {@"shot", @"frame", @"long", @"rec"};
        for (size_t i = 0; i < 4; i++) {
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
static inline BOOL STWatermarkLongEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_LONG_KEY); }
static inline BOOL STWatermarkRecEnabled(void) { return STWatermarkFeatureEnabled(ST_WATERMARK_REC_KEY); }
static inline NSInteger STWatermarkModeValue(void) {
    id value = STPreferenceNumber(ST_WATERMARK_MODE_KEY);
    if (![value isKindOfClass:NSNumber.class]) value = STWatermarkConfigValue(@"mode");
    NSInteger mode = [value isKindOfClass:NSNumber.class] ? [value integerValue] : STWatermarkModeBeforeFrame;
    return mode == STWatermarkModeAfterFrame ? STWatermarkModeAfterFrame : STWatermarkModeBeforeFrame;
}
static inline CGFloat STWatermarkOpacityValue(void) {
    id value = STPreferenceNumber(ST_WATERMARK_OPACITY_KEY);
    if (![value isKindOfClass:NSNumber.class]) value = STWatermarkConfigValue(@"opacity");
    CGFloat opacity = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0.70;
    return MAX(0.0, MIN(1.0, opacity));
}
// ---- watermark extras: blend modes, blur strength
#define ST_WATERMARK_BLEND_KEY CFSTR("STWatermarkBlendMode")
#define ST_WATERMARK_BLUR_KEY CFSTR("STWatermarkBlurRadius")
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

FOUNDATION_EXPORT void STInstallScreenshotOverlayObservers(void);
FOUNDATION_EXPORT void STInstallFloatingViewSortTools(void); // 设置进程：八工具进 floatingView arc 排序
// URL 触发直达入口（kind 口径见 Tweak.xm STURLMatchKind：1 套壳
// 2 编辑 3 历史 4 翻译 5 标准 6 即时 7 冻结）。SpringBoard 进程内
// 拦截到链接时直接调它，不再绕 Darwin 通知往返；其它进程仍发
// Darwin 通知由 STNotify 转调。实现见 Overlay.m。
FOUNDATION_EXPORT void STHandleURLKind(NSInteger kind);
// 底部条「截图」键：走系统原版截屏（闪光+左下预览+进相册），一次性
// bypass 标记让源头拦截 hook 放行本次调用。仅 SpringBoard 有效，
// 入口不可用返回 NO（调用方 toast 兜底）。实现见 Overlay.m。
FOUNDATION_EXPORT BOOL STPerformSystemScreenshotWithPreview(void);
// 状态栏隐藏：抓屏前按类别 Begin、抓完 End（可嵌套计数，
// 该类开关关时 Begin 直接返回 NO 且 End 无副作用，调用方
// 无条件成对调用即可）。长截图会话期隐藏走 LongSessionBegin/End
// （联动 start 通知自动开始，首帧落定/复制完成自动恢复）。
// 实现见 Overlay.m，仅 SpringBoard。
FOUNDATION_EXPORT BOOL STHideStatusBarForCaptureBegin(STHideStatusBarKind kind);
FOUNDATION_EXPORT void STHideStatusBarForCaptureEnd(void);
FOUNDATION_EXPORT void STHideStatusBarLongSessionEnd(void);
FOUNDATION_EXPORT void STShowOverlayToast(NSString *text, BOOL ok);
// 区域录屏（系统录屏版）：锁定选区后直接触发系统录屏模块开关
// 自动开始（不拉控制中心）；录的时候只留选区框，框上暂停/继续
// （停段/起新段，结束拼段）、结束键（真结束，先撤框停录屏，
// BGM 选择只在停稳后出现不进录屏），框和按键排除录制画面。
// 录完走录屏套壳同一管线（BGM 选择/
// 混音/原声保留），最终只保留选区内容，framed 时套区域已选
// 套壳（未选区域回退全屏选定）aspect-fit 居中不拉伸，成功后
// 全屏原录屏删除只留成品。已在系统录屏中则锁定当前这段。
// 返回 NO 时 message 说明原因；YES 时 message 为下一步提示。
// 实现见 STRecord.m，仅 SpringBoard 主线程调用。
FOUNDATION_EXPORT BOOL STArmRegionSystemRecording(CGRect rect,
    CGSize boundsSize, CGFloat rotation, BOOL framed,
    NSString **message);
FOUNDATION_EXPORT void STExcludeFromSnapshotRecursive(UIView *view);
FOUNDATION_EXPORT void STIncludeInSnapshotRecursive(UIView *view);
