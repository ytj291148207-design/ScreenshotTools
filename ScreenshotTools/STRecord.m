#import "STRecord.h"
#import "STWatermark.h"
#import "STShared.h"
#import "STAlbumSaver.h"
#import "STFrame.h"
#import "STIcons.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>

// ---------------------------------------------------------------- alert window
static UIWindow *gAlertWindow;
static UIViewController *gAlertRoot;

static UIWindowScene *STActiveScene(void) {
    UIWindowScene *fallback = nil;
    UIWindowScene *anyScene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen) continue;
        if (!anyScene) anyScene = scene;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (!fallback) fallback = scene;
        for (UIWindow *w in scene.windows) {
            NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            if ([cls containsString:@"Screenshot"]) continue;
            if (!w.hidden) return scene;
        }
    }
    return fallback ?: anyScene;
}
void STDismissSystemAlert(void) {
    if (!gAlertWindow) return;
    UIWindow *window = gAlertWindow;
    gAlertWindow = nil;
    gAlertRoot = nil;
    [window.rootViewController dismissViewControllerAnimated:NO completion:nil];
    window.hidden = YES;
}

void STPresentSystemAlert(UIAlertController *alert) {
    STDismissSystemAlert();
    UIWindowScene *scene = STActiveScene();
    gAlertWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    if (scene) gAlertWindow.frame = scene.coordinateSpace.bounds;
    gAlertWindow.windowLevel = UIWindowLevelAlert + 20000;
    gAlertWindow.backgroundColor = UIColor.clearColor;
    gAlertRoot = [UIViewController new];
    gAlertRoot.view.backgroundColor = UIColor.clearColor;
    gAlertRoot.view.frame = gAlertWindow.bounds;
    gAlertWindow.rootViewController = gAlertRoot;
    [gAlertWindow makeKeyAndVisible];
    [gAlertRoot presentViewController:alert animated:YES completion:nil];
}

static void STShowResultAlert(NSString *title, NSString *message);
typedef void (^STBGMChoiceHandler)(BOOL useBGM, NSURL *bgmURL);

// BGM card: plain views laid out by hand instead of a table view. Every entry is
// a fixed-height row (the imported tracks first, then "no BGM / keep original
// audio"), so the card height is exactly entries*rowHeight + chrome and nothing
// ever scrolls, jumps or clips. Touching the dim area does nothing on purpose.
static const CGFloat kSTBGMRowHeight = 52.0;
static const CGFloat kSTBGMCardPadding = 16.0;
static const NSInteger kSTBGMRowNoBGM = -1000;

@interface STBGMChooserController : UIViewController
@property(nonatomic,copy) NSArray<NSURL *> *bgms;
@property(nonatomic,copy) STBGMChoiceHandler choice;
- (void)cancel;
- (void)rowTapped:(UIControl *)sender;
@end
@implementation STBGMChooserController
- (void)cancel {
    // Closing the card without choosing = keep the original audio; never leave
    // the recorder waiting forever on a dismissed prompt.
    STBGMChoiceHandler handler = self.choice;
    self.choice = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        STDismissSystemAlert();
        @try { if (handler) handler(NO, nil); }
        @catch (__unused NSException *e) {}
    });
}
- (void)rowTapped:(UIControl *)sender {
    if (sender.tag == kSTBGMRowNoBGM) { [self cancel]; return; }
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)self.bgms.count) return;
    STBGMChoiceHandler handler = self.choice;
    NSURL *url = self.bgms[(NSUInteger)row];
    self.choice = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        STDismissSystemAlert();
        @try { if (handler) handler(YES, url); }
        @catch (__unused NSException *e) { STShowResultAlert(@"录屏套壳", @"读取 BGM 失败，请换一首音乐。"); }
    });
}
@end

static void STPresentBGMChooser(NSArray<NSURL *> *bgms, STBGMChoiceHandler handler) {
    STDismissSystemAlert();
    @try {
        STBGMChooserController *list = [[STBGMChooserController alloc] initWithNibName:nil bundle:nil];
        list.bgms = bgms ?: @[];
        list.choice = handler;
        UIWindowScene *scene = STActiveScene();
        CGRect screen = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
        BOOL landscape = screen.size.width > screen.size.height;

        UIFont *titleFont = [UIFont systemFontOfSize:16.5 weight:UIFontWeightBold];
        UIFont *nameFont = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
        UIFont *subFont = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        UIFont *actionFont = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        CGFloat actionHeight = MAX(44.0, ceil(actionFont.lineHeight) + 18.0);
        CGFloat titleHeight = ceil(titleFont.lineHeight);
        NSInteger entryCount = (NSInteger)list.bgms.count + 1;   // + "keep original"
        const CGFloat rowGap = 6.0;
        const CGFloat actionGap = 16.0;   // 最后一行卡片与「确定并关闭」按钮之间的间距
        // 固定高度：上边距 + 标题 + 小标题 + (间距-行间距) + 按钮 + 下边距
        CGFloat fixedChrome = kSTBGMCardPadding + titleHeight + 10.0 + 24.0
                            + (actionGap - rowGap) + actionHeight + kSTBGMCardPadding;
        CGFloat chrome = fixedChrome + (kSTBGMRowHeight + rowGap) * (CGFloat)entryCount;

        CGFloat usable = screen.size.height - (landscape ? 40.0 : 120.0);
        CGFloat rowHeight = kSTBGMRowHeight;
        if (chrome > usable) {
            // Only when dozens of tracks are imported: squeeze row height evenly so
            // every entry is still on screen, never hidden behind a scroll view.
            rowHeight = MAX(34.0, (usable - fixedChrome) / (CGFloat)MAX(entryCount, 1) - rowGap);
            chrome = fixedChrome + (rowHeight + rowGap) * (CGFloat)entryCount;
        }
        CGFloat cardHeight = MIN(chrome, usable);
        CGFloat cardWidth = MIN(landscape ? 500.0 : 460.0, screen.size.width - 36.0);
        CGFloat innerWidth = cardWidth - kSTBGMCardPadding * 2.0;

        gAlertWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:screen];
        gAlertWindow.frame = screen;
        gAlertWindow.windowLevel = UIWindowLevelAlert + 20000;
        gAlertWindow.backgroundColor = UIColor.clearColor;
        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        root.view.frame = screen;
        gAlertRoot = root;
        gAlertWindow.rootViewController = root;
        // Tapping outside does nothing: the choice is mandatory once recording stopped.
        UIView *dimmer = [[UIView alloc] initWithFrame:root.view.bounds];
        dimmer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        dimmer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.34];
        dimmer.userInteractionEnabled = YES;
        [root.view addSubview:dimmer];

        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(round((screen.size.width - cardWidth) / 2.0),
                                                                round((screen.size.height - cardHeight) / 2.0),
                                                                cardWidth, cardHeight)];
        card.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin |
                                UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        card.layer.cornerRadius = 20.0;
        card.layer.cornerCurve = kCACornerCurveContinuous;
        card.clipsToBounds = YES;
        card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(kSTBGMCardPadding, kSTBGMCardPadding, innerWidth - 34.0, titleHeight)];
        title.text = @"选择录屏 BGM";
        title.font = titleFont;
        title.textAlignment = NSTextAlignmentCenter;
        title.textColor = UIColor.labelColor;
        [card addSubview:title];

        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        close.frame = CGRectMake(cardWidth - 42.0, kSTBGMCardPadding - 6.0, 34.0, 34.0);
        close.tintColor = UIColor.secondaryLabelColor;
        UIImage *closeImage = STIconNamedSized(@"mkCancel", 22.0);
        if (!closeImage) closeImage = [UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold]];
        if (closeImage) [close setImage:closeImage forState:UIControlStateNormal];
        else [close setTitle:@"✕" forState:UIControlStateNormal];
        [close addTarget:list action:@selector(cancel) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:close];

        __block CGFloat y = kSTBGMCardPadding + titleHeight + 10.0;
        UILabel *section = [[UILabel alloc] initWithFrame:CGRectMake(kSTBGMCardPadding, y, innerWidth, 20.0)];
        section.text = list.bgms.count ? [NSString stringWithFormat:@"已导入 BGM（%lu 首）", (unsigned long)list.bgms.count]
                                       : @"还没有导入 BGM";
        section.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        section.textColor = UIColor.secondaryLabelColor;
        [card addSubview:section];
        y += 24.0;

        CGFloat nameLine = nameFont.lineHeight, subLine = subFont.lineHeight;
        CGFloat textTop = MAX(3.0, (rowHeight - (nameLine + subLine)) / 2.0 - 1.0);
        CGFloat iconSide = MIN(24.0, MAX(16.0, rowHeight - 14.0));
        void (^addRow)(NSInteger, NSString *, NSString *, NSArray<NSString *> *, UIColor *) =
        ^(NSInteger tag, NSString *name, NSString *subtitle, NSArray<NSString *> *icons, UIColor *tint) {
            UIControl *row = [[UIControl alloc] initWithFrame:CGRectMake(kSTBGMCardPadding, y, innerWidth, rowHeight)];
            row.tag = tag;
            row.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.06];
            row.layer.cornerRadius = 11.0;
            row.layer.cornerCurve = kCACornerCurveContinuous;
            [row addTarget:list action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];

            UIImage *iconImage = nil;
            for (NSString *iconName in icons) {
                iconImage = STIconNamedSized(iconName, iconSide);
                if (iconImage) break;
                if (@available(iOS 13.0, *)) iconImage = [UIImage systemImageNamed:iconName withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:iconSide - 4.0 weight:UIImageSymbolWeightRegular]];
                if (iconImage) break;
            }
            UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(12.0, (rowHeight - iconSide) / 2.0, iconSide, iconSide)];
            icon.image = iconImage;
            icon.tintColor = tint;
            icon.contentMode = UIViewContentModeScaleAspectFit;
            [row addSubview:icon];

            CGFloat textX = 12.0 + iconSide + 8.0;
            CGFloat textW = innerWidth - textX - 34.0;
            UILabel *nameLabel = [[UILabel alloc] initWithFrame:CGRectMake(textX, textTop, textW, nameLine)];
            nameLabel.text = name;
            nameLabel.font = nameFont;
            nameLabel.textColor = UIColor.labelColor;
            nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
            [row addSubview:nameLabel];

            UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(textX, CGRectGetMaxY(nameLabel.frame) + 1.0, textW, subLine)];
            sub.text = subtitle;
            sub.font = subFont;
            sub.textColor = UIColor.secondaryLabelColor;
            [row addSubview:sub];

            UIImageView *chevron = [[UIImageView alloc] initWithFrame:CGRectMake(innerWidth - 26.0, (rowHeight - 16.0) / 2.0, 16.0, 16.0)];
            chevron.image = STIconNamedSized(@"chevronRight", 15.0);
            if (!chevron.image) {
                if (@available(iOS 13.0, *)) chevron.image = [UIImage systemImageNamed:@"chevron.right" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold]];
            }
            chevron.tintColor = UIColor.tertiaryLabelColor;
            chevron.contentMode = UIViewContentModeScaleAspectFit;
            [row addSubview:chevron];

            [card addSubview:row];
            y += rowHeight + rowGap;
        };

        for (NSUInteger i = 0; i < list.bgms.count; i++) {
            NSURL *url = list.bgms[i];
            NSString *name = url.lastPathComponent.stringByDeletingPathExtension;
            if (!name.length) name = url.lastPathComponent;
            addRow((NSInteger)i, name, @"使用这首音乐", @[@"music"], UIColor.systemBlueColor);
        }
        // The "no BGM" choice lives in the same list, so it can never be missed.
        addRow(kSTBGMRowNoBGM, @"不使用 BGM（保留原声）", @"视频里的声音原样保留", @[@"volumeoff", @"speaker.slash.fill"], UIColor.secondaryLabelColor);

        y += (actionGap - rowGap);   // 上一步已加 rowGap，这里补足到 actionGap
        UIButton *keep = [UIButton buttonWithType:UIButtonTypeSystem];
        keep.frame = CGRectMake(kSTBGMCardPadding, y, innerWidth, actionHeight);
        [keep setTitle:@"确定并关闭" forState:UIControlStateNormal];
        keep.titleLabel.font = actionFont;
        keep.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.12];
        keep.layer.cornerRadius = 12.0;
        keep.tintColor = UIColor.secondaryLabelColor;
        [keep addTarget:list action:@selector(cancel) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:keep];

        [root addChildViewController:list];
        list.view.frame = card.bounds;
        list.view.backgroundColor = UIColor.clearColor;
        [root.view addSubview:card];
        [list didMoveToParentViewController:root];

        card.alpha = 0.0;
        card.transform = CGAffineTransformMakeScale(0.95, 0.95);
        [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            card.alpha = 1.0;
            card.transform = CGAffineTransformIdentity;
        } completion:nil];
        [gAlertWindow makeKeyAndVisible];
    } @catch (__unused NSException *e) {
        STDismissSystemAlert();
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择录屏 BGM" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        NSInteger limit = MIN((NSInteger)bgms.count, 24);
        for (NSInteger i = 0; i < limit; i++) {
            NSURL *url = bgms[(NSUInteger)i];
            [sheet addAction:[UIAlertAction actionWithTitle:url.lastPathComponent style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { if (handler) handler(YES,url); }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"不使用 BGM（保留原声）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { if (handler) handler(NO,nil); }]];
        STPresentSystemAlert(sheet);
    }
}

static void STShowResultAlert(NSString *title, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        STDismissSystemAlert();
    }]];
    STPresentSystemAlert(alert);
}

// ---------------------------------------------------------------- delete originals
void STDeleteSourceAssetIdentifiers(NSArray<NSString *> *identifiers, void (^completion)(BOOL ok, NSString *message)) {
    NSMutableArray<NSString *> *valid=[NSMutableArray array];
    for(id value in identifiers) if([value isKindOfClass:NSString.class] && [(NSString *)value length]) [valid addObject:value];
    if(!valid.count){ if(completion) completion(NO,@"没有记录到原截图资产ID。"); return; }
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithLocalIdentifiers:valid options:nil];
    NSMutableArray<PHAsset *> *assets=[NSMutableArray arrayWithCapacity:result.count];
    for(PHAsset *asset in result) {
        // IDs captured before the framed output is created are authoritative;
        // accept the exact asset even when this iOS build does not set the
        // PhotoScreenshot subtype bit.
        [assets addObject:asset];
    }
    if(assets.count < valid.count){
        if(completion) completion(NO,[NSString stringWithFormat:@"只找到 %lu/%lu 个原截图资产。",(unsigned long)assets.count,(unsigned long)valid.count]);
        return;
    }
    @try {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{ [PHAssetChangeRequest deleteAssets:assets]; } completionHandler:^(BOOL success,NSError *error){
            dispatch_async(dispatch_get_main_queue(),^{
                if(success){ STClearSourceFingerprints(); if(completion) completion(YES,@""); }
                else if(completion) completion(NO,error ? [NSString stringWithFormat:@"删除失败(%ld) %@",(long)error.code,error.localizedDescription ?: @""] : @"删除请求失败，原图仍保留。");
            });
        }];
    } @catch (NSException *e) {
        if(completion) completion(NO,@"删除请求失败，原图仍保留。");
    }
}

void STDeleteSourceFingerprints(NSArray<NSData *> *fingerprints, void (^completion)(BOOL ok, NSString *message)) {
    STDeleteSourceFingerprintsExcluding(fingerprints, nil, completion);
}

void STDeleteSourceFingerprintsExcluding(NSArray<NSData *> *fingerprints, NSArray<NSString *> *excludedIdentifiers, void (^completion)(BOOL ok, NSString *message)) {
    if (!fingerprints.count) {
        if(completion) completion(NO,@"没有记录到本次截图的来源图片。");
        return;
    }
    PHAuthorizationStatus status=[PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if(status==PHAuthorizationStatusNotDetermined && [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"] length]){
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen){
            dispatch_async(dispatch_get_main_queue(),^{ if(chosen==PHAuthorizationStatusAuthorized||chosen==PHAuthorizationStatusLimited) STDeleteSourceFingerprintsExcluding(fingerprints,excludedIdentifiers,completion); else if(completion)completion(NO,@"需要相册读写权限，原图仍保留。"); });
        }]; return;
    }
    // System processes (ScreenshotServicesService / SpringBoard) have photo-library
    // entitlements but do not expose a usage-description string, so their ReadWrite
    // authorization status can read NotDetermined/Denied even though PHPhotoLibrary
    // will accept the change. Attempt the deletion first instead of giving up on
    // the status check; the completion handler reports any real permission error.
    NSArray<NSValue *> *probeSizes = @[[NSValue valueWithCGSize:CGSizeMake(256, 256)],
                                       [NSValue valueWithCGSize:CGSizeMake(512, 512)],
                                       [NSValue valueWithCGSize:CGSizeMake(1024, 1024)]];
    PHFetchOptions *options=[PHFetchOptions new]; options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSMutableArray<PHAsset *> *targets=[NSMutableArray array];
    NSMutableArray<NSData *> *unmatched=[NSMutableArray arrayWithArray:fingerprints];
    NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-3600];
    for(PHAsset *asset in result){
        if(!unmatched.count) break;
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        if(excludedIdentifiers.count && asset.localIdentifier && [excludedIdentifiers containsObject:asset.localIdentifier]) continue;
        BOOL matched=NO;
        for(NSValue *sizeValue in probeSizes){
            PHImageRequestOptions *req=[PHImageRequestOptions new];
            req.networkAccessAllowed=NO; req.synchronous=YES; req.resizeMode=PHImageRequestOptionsResizeModeExact;
            req.deliveryMode=PHImageRequestOptionsDeliveryModeHighQualityFormat;
            __block UIImage *image=nil;
            [[PHImageManager defaultManager] requestImageForAsset:asset targetSize:sizeValue.CGSizeValue contentMode:PHImageContentModeAspectFit options:req resultHandler:^(UIImage *r,NSDictionary *info){ image=r; }];
            if(!image.CGImage) continue;
            NSData *fingerprint=STSourceFingerprint(image);
            if(!fingerprint) continue;
            for(NSUInteger i=0;i<unmatched.count;i++){
                if(STFingerprintsMatch(fingerprint, unmatched[i])){ matched=YES; [unmatched removeObjectAtIndex:i]; break; }
            }
            if(matched) break;
        }
        if(matched) [targets addObject:asset];
    }
    if(targets.count<fingerprints.count){
        // Never delete "the latest N screenshots": that can hit album items the
        // user chose to keep. Exact match only, otherwise delete nothing.
        if(completion)completion(NO,[NSString stringWithFormat:@"只匹配到 %lu/%lu 张本次原截图，未删除任何照片。",(unsigned long)targets.count,(unsigned long)fingerprints.count]);
        return;
    }
    @try {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{ [PHAssetChangeRequest deleteAssets:targets]; } completionHandler:^(BOOL success,NSError *error){
            dispatch_async(dispatch_get_main_queue(),^{
                if(success){ STClearSourceFingerprints(); if(completion)completion(YES,@""); }
                else {
                    NSLog(@"[ScreenshotTools] delete originals failed: %@", error.localizedDescription);
                    if(completion)completion(NO,error.localizedDescription.length ? [NSString stringWithFormat:@"删除请求失败：%@", error.localizedDescription] : @"删除请求失败，原图仍保留。");
                }
            });
        }];
    } @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] delete originals exception: %@", e.reason);
        if(completion)completion(NO,@"删除请求失败，原图仍保留。");
    }
}

void STResolveSourceAssetIdentifiersFromFingerprints(NSInteger retries) {
    NSArray<NSData *> *fingerprints=STReadSourceFingerprints();
    if(!fingerprints.count){ NSLog(@"[ScreenshotTools] prepare delete: no source fingerprints"); return; }
    NSArray<NSValue *> *sizes=@[[NSValue valueWithCGSize:CGSizeMake(256,256)],
                                [NSValue valueWithCGSize:CGSizeMake(512,512)],
                                [NSValue valueWithCGSize:CGSizeMake(1024,1024)]];
    PHFetchOptions *options=[PHFetchOptions new];
    options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit=16;
    PHFetchResult<PHAsset *> *assets=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-300.0];
    NSMutableArray<NSData *> *remaining=[NSMutableArray arrayWithArray:fingerprints];
    NSMutableArray<NSString *> *ids=[NSMutableArray array];
    for(PHAsset *asset in assets){
        if(!remaining.count) break;
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        BOOL matched=NO;
        for(NSValue *v in sizes){
            PHImageRequestOptions *ro=[PHImageRequestOptions new];
            ro.networkAccessAllowed=NO; ro.synchronous=YES; ro.deliveryMode=PHImageRequestOptionsDeliveryModeHighQualityFormat; ro.resizeMode=PHImageRequestOptionsResizeModeExact;
            __block UIImage *thumb=nil;
            [[PHImageManager defaultManager] requestImageForAsset:asset targetSize:v.CGSizeValue contentMode:PHImageContentModeAspectFit options:ro resultHandler:^(UIImage *image,NSDictionary *info){
                if([info[PHImageResultIsDegradedKey] boolValue]) return; thumb=image;
            }];
            if(!thumb.CGImage) continue;
            NSData *candidate=STSourceFingerprint(thumb);
            for(NSUInteger i=0;i<remaining.count;i++) if(STFingerprintsMatch(candidate,remaining[i])) { [remaining removeObjectAtIndex:i]; matched=YES; break; }
            if(matched) break;
        }
        if(matched && asset.localIdentifier.length) [ids addObject:asset.localIdentifier];
    }
    if(ids.count==fingerprints.count){
        STWriteSourceAssetIdentifiers(ids);
        NSLog(@"[ScreenshotTools] resolved source asset IDs=%lu",(unsigned long)ids.count);
        return;
    }
    NSLog(@"[ScreenshotTools] source resolver matched=%lu/%lu retry=%ld",(unsigned long)ids.count,(unsigned long)fingerprints.count,(long)retries);
    if(retries>0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.35*NSEC_PER_SEC)),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{ STResolveSourceAssetIdentifiersFromFingerprints(retries-1); });
}

void STDeleteNewestScreenshotWithin(NSTimeInterval seconds, void (^completion)(BOOL ok, NSString *message)) {
    STDeleteNewestScreenshotWithinExcluding(seconds, nil, completion);
}

void STDeleteNewestScreenshotWithinExcluding(NSTimeInterval seconds, NSArray<NSString *> *excludedIdentifiers, void (^completion)(BOOL ok, NSString *message)) {
    PHFetchOptions *options=[PHFetchOptions new];
    options.sortDescriptors=@[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit=20;
    PHFetchResult<PHAsset *> *result=[PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    NSDate *cutoff=[NSDate dateWithTimeIntervalSinceNow:-MAX(1.0,seconds)];
    PHAsset *target=nil;
    for(PHAsset *asset in result){
        if(asset.creationDate && [asset.creationDate compare:cutoff]==NSOrderedAscending) break;
        if(excludedIdentifiers.count && asset.localIdentifier && [excludedIdentifiers containsObject:asset.localIdentifier]) continue;
        // Restrict fallback to screenshot assets so we never delete the framed
        // output image or an unrelated photo just because it was saved recently.
        if((asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) == 0) continue;
        target=asset; break;
    }
    if(!target){
        if(completion)completion(NO,@"没有找到最近的截图资产（超过设定时间或系统未标记为截图）。");
        return;
    }
    @try {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{ [PHAssetChangeRequest deleteAssets:@[target]]; } completionHandler:^(BOOL success,NSError *error){
            dispatch_async(dispatch_get_main_queue(),^{
                if(success){ STClearSourceFingerprints(); if(completion)completion(YES,@""); }
                else if(completion)completion(NO,error.localizedDescription ?: @"删除请求失败，原图仍保留。");
            });
        }];
    } @catch (NSException *e) {
        if(completion)completion(NO,@"删除请求失败，原图仍保留。");
    }
}

void STAskDeleteScreenshotsWithInfo(NSUInteger count, NSArray<NSData *> *fingerprints) {
    // 是否允许询问已由调用方（各功能的独立开关）决定，这里不再用旧统一开关拦截。
    // Prefer the set we were given; otherwise read the shared exchange file the
    // screenshot service wrote before saving.
    NSArray<NSData *> *fps = fingerprints.count ? [fingerprints copy] : STReadSourceFingerprints();
    NSUInteger sourceCount = fps.count;
    if (sourceCount < 1) {
        NSLog(@"[ScreenshotTools] delete prompt skipped: no fingerprints (count=%lu)", (unsigned long)count);
        return;
    }
    NSString *message = sourceCount == 1 ? @"是否删除这张原截图？"
        : [NSString stringWithFormat:@"是否删除本次使用的 %lu 张原截图？", (unsigned long)sourceCount];
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"截图已保存"
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
                STDismissSystemAlert();
                STClearSourceFingerprints();
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                STDismissSystemAlert();
                STDeleteSourceFingerprints(fps, ^(BOOL ok, NSString *msg) {
                    if (!ok) STShowResultAlert(@"无法删除原图", msg);
                });
            }]];
            STPresentSystemAlert(alert);
        } @catch (__unused NSException *e) {
            NSLog(@"[ScreenshotTools] delete prompt failed: %@", e.reason);
        }
    });
}
void STAskDeleteScreenshots(NSUInteger count) {
    STAskDeleteScreenshotsWithInfo(count, STReadSourceFingerprints());
}

@interface STHUDWindow : UIWindow
@property (nonatomic, weak) UIView *hitBox;
@end
@implementation STHUDWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *view = [super hitTest:point withEvent:event];
    if (self.hitBox && view && (view == self.hitBox || [view isDescendantOfView:self.hitBox])) return view;
    return nil;
}
@end

@interface STRecordManager : NSObject
@property (nonatomic) BOOL recording;
@property (nonatomic) BOOL processing;
@property (nonatomic) BOOL waitingVideo;
@property (nonatomic,strong) NSDate *recordStartDate;
@property (nonatomic,copy) NSString *baselineVideoID;
@property (nonatomic, strong) AVAssetExportSession *exportSession;
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, copy) NSString *failDetail;
@property (nonatomic) BOOL audioPassthroughUsed;
@property (nonatomic) CFTimeInterval exportStartTime;
@property (nonatomic) CFTimeInterval readerStartTime;
@property (nonatomic) CFTimeInterval videoDoneTime;
@property (nonatomic) CFTimeInterval audioDoneTime;
@property (nonatomic, strong) AVAssetReader *videoReader;
@property (nonatomic, strong) AVAssetWriter *videoWriter;
@property (nonatomic, strong) AVAssetReader *audioReader;
@property (nonatomic, strong) NSURL *tempVideoURL;
@property (nonatomic, strong) NSURL *tempFinalURL;
@property (nonatomic) CVPixelBufferRef fastHoleBuffer;
@property (nonatomic, strong) UIImage *rasterizedTemplate;
@property (nonatomic, copy) NSURL *chosenBGMURL;
@property (nonatomic) BOOL cancelled;
@property (nonatomic) BOOL recordPromptShown;
@property (nonatomic, strong) NSURL *pendingDCIMURL;
@property (nonatomic, strong) PHAsset *pendingPhotoAsset;
@property (nonatomic, strong) NSDate *originalVideoStartDate;
@property (nonatomic, copy) NSString *originalVideoAssetID;
@property (nonatomic) BOOL bgmChoiceDone;
@property (nonatomic) NSUInteger captureGeneration;
@property (nonatomic) NSUInteger bgmPromptToken;
@property (nonatomic) BOOL recUIShown;
@property (nonatomic) BOOL noFrameBGMOnly;   // 仅“询问 BGM”模式：录屏套壳关闭时不套壳，只处理 BGM
+ (instancetype)shared;
- (void)captureChanged;
- (void)hudTapped;
- (void)cancelProcessing;
- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM;
- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA;
- (void)releaseFastHoleBuffer;
- (void)st_runExportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA;
- (void)st_finishAudioAndExport:(NSURL *)videoOnlyURL sourceAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM;
- (void)resetRecordingSessionState;
- (void)abortPendingCaptureProcessing;
- (void)finishRecordingAndBeginProcessing;
- (void)ensureRecordUI;
- (void)abortSilentNoRecording;
- (void)finishBGMOnlyCancelled;
@end
// ---------------------------------------------------------------- progress HUD
// Compact liquid-flow progress pill (height ~ text height, dark glass + animated liquid fill).
@interface STHUDProgressView : UIView
@property(nonatomic) float progress;
- (void)stopWaveAnimation;
- (void)setTitleText:(NSString *)text;
@end
@implementation STHUDProgressView {
    UIView *_fillClip;
    CAGradientLayer *_liquid;
    CAGradientLayer *_edgeGlow;
    CAShapeLayer *_edgeMask;
    CAShapeLayer *_fillMask;
    CAShapeLayer *_crestFoam;
    CADisplayLink *_waveDisplayLink;
    CFTimeInterval _waveStartTime;
    UILabel *_titleLabel;
    UILabel *_percentLabel;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.055 alpha:0.90];
        self.layer.cornerRadius = frame.size.height / 2.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0;
        _fillClip = [[UIView alloc] initWithFrame:self.bounds];
        _fillClip.clipsToBounds = NO;
        _fillClip.backgroundColor = UIColor.clearColor;
        _fillMask = [CAShapeLayer layer];
        _fillMask.frame = self.bounds;
        _fillClip.layer.mask = _fillMask;
        [self addSubview:_fillClip];
        _liquid = [CAGradientLayer layer];
        _liquid.frame = CGRectMake(-frame.size.width, 0, frame.size.width * 2.0, frame.size.height);
        _liquid.colors = @[(id)[UIColor colorWithRed:0.025 green:0.10 blue:0.30 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.03 green:0.28 blue:0.78 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.00 green:0.53 blue:0.79 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.00 green:0.72 blue:0.72 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.26 green:0.90 blue:0.83 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.02 green:0.42 blue:0.73 alpha:1].CGColor,
                           (id)[UIColor colorWithRed:0.025 green:0.10 blue:0.30 alpha:1].CGColor];
        _liquid.locations = @[@0, @0.16, @0.34, @0.48, @0.58, @0.78, @1.0];
        _liquid.startPoint = CGPointMake(0, 0.5);
        _liquid.endPoint = CGPointMake(1, 0.5);
        [_fillClip.layer addSublayer:_liquid];
        CABasicAnimation *flow = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        flow.fromValue = @(0);
        flow.toValue = @(frame.size.width);
        flow.duration = 3.2;
        flow.repeatCount = HUGE_VALF;
        flow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [_liquid addAnimation:flow forKey:@"liquidFlow"];

        _edgeGlow = [CAGradientLayer layer];
        _edgeGlow.colors = @[(id)[UIColor colorWithWhite:1 alpha:0].CGColor,
                             (id)[UIColor colorWithWhite:1 alpha:0.62].CGColor,
                             (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
        _edgeGlow.startPoint = CGPointMake(0, 0.5);
        _edgeGlow.endPoint = CGPointMake(1, 0.5);
        _edgeGlow.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
        _edgeMask = [CAShapeLayer layer];
        _edgeMask.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
        CGFloat eh = frame.size.height;
        UIBezierPath *wave = [UIBezierPath bezierPath];
        [wave moveToPoint:CGPointMake(11, 0)];
        [wave addCurveToPoint:CGPointMake(10, eh * 0.32) controlPoint1:CGPointMake(2, eh * 0.10) controlPoint2:CGPointMake(15, eh * 0.19)];
        [wave addCurveToPoint:CGPointMake(8, eh * 0.68) controlPoint1:CGPointMake(1, eh * 0.43) controlPoint2:CGPointMake(15, eh * 0.53)];
        [wave addCurveToPoint:CGPointMake(10, eh) controlPoint1:CGPointMake(2, eh * 0.83) controlPoint2:CGPointMake(14, eh * 0.92)];
        [wave addLineToPoint:CGPointMake(0, eh)];
        [wave addLineToPoint:CGPointMake(0, 0)];
        [wave closePath];
        _edgeMask.path = wave.CGPath;
        _edgeGlow.mask = _edgeMask;
        [self.layer addSublayer:_edgeGlow];

        _crestFoam = [CAShapeLayer layer];
        _crestFoam.frame = self.bounds;
        _crestFoam.strokeColor = [UIColor colorWithWhite:1 alpha:0.95].CGColor;
        _crestFoam.fillColor = UIColor.clearColor.CGColor;
        _crestFoam.lineWidth = 1.6;
        _crestFoam.lineCap = kCALineCapRound;
        [self.layer addSublayer:_crestFoam];
        _waveStartTime = CACurrentMediaTime();
        _waveDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updateWave:)];
        if (@available(iOS 15.0, *)) _waveDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 30, 30);
        else _waveDisplayLink.preferredFramesPerSecond = 30;
        [_waveDisplayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @(0.55); pulse.toValue = @(1.0); pulse.duration = 0.9;
        pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
        [_edgeGlow addAnimation:pulse forKey:@"edgePulse"];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 120, frame.size.height)];
        _titleLabel.text = @"套壳中 · 点按取消";
        _titleLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
        _titleLabel.textColor = [UIColor colorWithWhite:1 alpha:0.94];
        _titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [self addSubview:_titleLabel];
        _percentLabel = [[UILabel alloc] initWithFrame:CGRectMake(frame.size.width - 64, 0, 52, frame.size.height)];
        _percentLabel.text = @"0%";
        _percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightBold];
        _percentLabel.textColor = UIColor.whiteColor;
        _percentLabel.textAlignment = NSTextAlignmentRight;
        _percentLabel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [self addSubview:_percentLabel];
        [self setProgress:0.0f];
    }
    return self;
}
- (void)dealloc {
    [_waveDisplayLink invalidate];
    _waveDisplayLink = nil;
}
- (void)stopWaveAnimation {
    [_waveDisplayLink invalidate];
    _waveDisplayLink = nil;
}
- (void)setTitleText:(NSString *)text {
    _titleLabel.text = text;
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window == nil) [self stopWaveAnimation];
}
// Liquid "sea surface" geometry: the crest line stands up on its side, so a
// travelling sine wave reads as a rolling water surface crossing the bar.
// Amplitude tapers to 0 at both ends so the fill edge never clips the pill caps,
// and the surface drifts vertically slowly (tide) instead of a rigid wobble.
static CGFloat STLiquidSurfaceX(CGFloat y, CGFloat height, CGFloat amp, CGFloat phase) {
    if (height <= 0.5) return 0.0;
    CGFloat u = MAX(0.0, MIN(1.0, y / height));
    CGFloat taper = sin(u * M_PI);
    taper = taper * taper;
    CGFloat wave = 1.00 * sin(u * M_PI * 2.0 - phase)
                 + 0.34 * sin(u * M_PI * 4.0 - phase * 1.9 + 0.8)
                 + 0.11 * sin(u * M_PI * 7.0 - phase * 3.1 + 1.9);
    return amp * taper * wave / 1.45;
}

- (void)updateWave:(CADisplayLink *)displayLink {
    if (self.hidden || _progress <= 0.01f || _progress >= 0.995f || self.window == nil) return;
    CGFloat height = self.bounds.size.height;
    CGFloat width = self.bounds.size.width;
    CGFloat fillWidth = width * _progress;
    CGFloat radius = MIN(height/2.0, MAX(0.0, fillWidth/2.0));
    if (fillWidth <= radius + 0.5) return;
    CFTimeInterval t = CACurrentMediaTime() - _waveStartTime;
    CGFloat phase = t * 3.4;
    CGFloat amp = MIN(4.8, height * 0.20);
    CGFloat tide = 1.1 * sin(t * 0.85);

    const NSInteger steps = 40;
    UIBezierPath *fillPath=[UIBezierPath bezierPath];
    CGFloat lastX = fillWidth;
    [fillPath moveToPoint:CGPointMake(radius,0)];
    for(NSInteger i=0;i<=steps;i++){
        CGFloat y = height * (CGFloat)i / (CGFloat)steps;
        CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase) + tide;
        x = MAX(radius, x);
        [fillPath addLineToPoint:CGPointMake(x, y)];
        lastX = x;
    }
    [fillPath addLineToPoint:CGPointMake(radius,height)];
    [fillPath addArcWithCenter:CGPointMake(radius,height-radius) radius:radius startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
    [fillPath addLineToPoint:CGPointMake(0,radius)];
    [fillPath addArcWithCenter:CGPointMake(radius,radius) radius:radius startAngle:M_PI endAngle:M_PI*1.5 clockwise:YES];
    [fillPath closePath];

    // Crest highlight: same surface offset by a thin band, so the glow rides on
    // the wave instead of hanging as a straight bar at the fill edge.
    CGFloat band = 5.0;
    UIBezierPath *edgePath=[UIBezierPath bezierPath];
    for(NSInteger i=0;i<=steps;i++){
        CGFloat y = height * (CGFloat)i / (CGFloat)steps;
        CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase) + tide;
        x = MAX(0.5, x);
        if (i == 0) [edgePath moveToPoint:CGPointMake(x, y)];
        else [edgePath addLineToPoint:CGPointMake(x, y)];
    }
    for(NSInteger i=steps;i>=0;i--){
        CGFloat y = height * (CGFloat)i / (CGFloat)steps;
        CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase) + tide - band * 2.0;
        [edgePath addLineToPoint:CGPointMake(MAX(0.0, x), y)];
    }
    [edgePath closePath];

    // Foam specks breaking on the crest, following the same wave.
    UIBezierPath *foamPath=[UIBezierPath bezierPath];
    for (NSInteger k = 0; k < 3; k++) {
        CGFloat y0 = height * (0.24 + 0.24 * (CGFloat)k) + 2.6 * sin(t * 1.7 + (CGFloat)k * 1.3);
        CGFloat y1 = MIN(height - 2.0, y0 + 3.4);
        CGFloat x0 = fillWidth + STLiquidSurfaceX(y0, height, amp, phase) + tide - 5.2;
        CGFloat x1 = fillWidth + STLiquidSurfaceX(y1, height, amp, phase) + tide - 5.2;
        [foamPath moveToPoint:CGPointMake(MAX(1.0,x0), y0)];
        [foamPath addLineToPoint:CGPointMake(MAX(1.0,x1), y1)];
    }

    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _fillMask.path=fillPath.CGPath;
    _edgeMask.path=edgePath.CGPath;
    _edgeGlow.frame=CGRectMake(0, 0, width, height);
    CGFloat head = MAX(lastX, 12.0) / MAX(width, 1.0);
    _edgeGlow.startPoint = CGPointMake(MAX(0.0, head - 0.10), 0.5);
    _edgeGlow.endPoint = CGPointMake(MIN(1.0, head + 0.02), 0.5);
    [_edgeGlow setLocations:@[@0.0, @0.80, @1.0]];
    _crestFoam.path = foamPath.CGPath;
    _crestFoam.opacity = 0.26 + 0.16 * (0.5 + 0.5 * sin(t * 2.3));
    [CATransaction commit];
}

- (void)setProgress:(float)progress {
    progress = MIN(1.0f, MAX(0.0f, progress));
    _progress = progress;
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    CGFloat fillWidth = MAX(0.0, width * progress);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fillClip.frame = self.bounds;
    _fillMask.frame = self.bounds;
    UIBezierPath *maskPath = [UIBezierPath bezierPath];
    CGFloat radius = MIN(height / 2.0, MAX(0.0, fillWidth / 2.0));
    if (fillWidth <= radius + 0.5) {
        [maskPath appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, fillWidth, height) cornerRadius:radius]];
    } else {
        CGFloat phase = (CACurrentMediaTime() - _waveStartTime) * 3.4;
        CGFloat amp = MIN(4.8, height * 0.20);
        const NSInteger steps = 24;
        [maskPath moveToPoint:CGPointMake(radius, 0)];
        for (NSInteger i = 0; i <= steps; i++) {
            CGFloat y = height * (CGFloat)i / (CGFloat)steps;
            CGFloat x = fillWidth + STLiquidSurfaceX(y, height, amp, phase);
            [maskPath addLineToPoint:CGPointMake(MAX(radius, x), y)];
        }
        [maskPath addLineToPoint:CGPointMake(radius, height)];
        [maskPath addArcWithCenter:CGPointMake(radius, height-radius) radius:radius startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
        [maskPath addLineToPoint:CGPointMake(0, radius)];
        [maskPath addArcWithCenter:CGPointMake(radius, radius) radius:radius startAngle:M_PI endAngle:M_PI*1.5 clockwise:YES];
        [maskPath closePath];
    }
    _fillMask.path = maskPath.CGPath;
    if(self.window && progress>0.01f && progress<0.995f) [self updateWave:nil];
    _edgeGlow.hidden = progress < 0.025f || progress > 0.995f;
    _crestFoam.hidden = _edgeGlow.hidden;
    _percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)lroundf(progress * 100.0f)];
    [CATransaction commit];
}
@end

static STHUDWindow *gHUDWindow;
static STHUDProgressView *gHUDView;

static void STHideHUD(void) {
    gHUDWindow.hitBox = nil;
    [gHUDView stopWaveAnimation];          // 停掉 CADisplayLink，释放 HUD 视图
    gHUDWindow.rootViewController = nil;
    gHUDWindow.hidden = YES;
    gHUDWindow = nil;
    gHUDView = nil;
}

static void STUpdateHUD(float progress) {
    if (!gHUDView) return;
    gHUDView.progress = MIN(1.0f, MAX(0.0f, progress));
}
static void STSetHUDTitle(NSString *title) {
    if (!title.length) return;
    if (gHUDView && [gHUDView respondsToSelector:@selector(setTitleText:)]) [gHUDView setTitleText:title];
}

static void STShowHUD(void) {
    STHideHUD();
    UIWindowScene *scene = STActiveScene();
    CGRect screen = UIScreen.mainScreen.bounds;
    gHUDWindow = scene ? [[STHUDWindow alloc] initWithWindowScene:scene] : [[STHUDWindow alloc] initWithFrame:screen];
    gHUDWindow.frame = screen;
    gHUDWindow.windowLevel = UIWindowLevelAlert + 15000;
    gHUDWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    CGFloat statusTop = 54;
    if (scene && scene.statusBarManager) statusTop = MAX(scene.statusBarManager.statusBarFrame.size.height, 24);
    CGSize size = CGSizeMake(200, 32);
    STHUDProgressView *hud = [[STHUDProgressView alloc] initWithFrame:CGRectMake((screen.size.width - size.width) / 2.0, statusTop + 8, size.width, size.height)];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[STRecordManager shared] action:@selector(hudTapped)];
    [hud addGestureRecognizer:tap];
    [root.view addSubview:hud];
    gHUDView = hud;
    gHUDWindow.rootViewController = root;
    gHUDWindow.hitBox = hud;
    gHUDWindow.hidden = NO;
    gHUDWindow.userInteractionEnabled = YES;
    STExcludeFromSnapshotRecursive(gHUDWindow);
}

// ---------------------------------------------------------------- frame window
@interface STRecFrameWindow : UIWindow
@end
@implementation STRecFrameWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
@end

static UIWindow *gFrameWindow;

// ---------------------------------------------------------------- manager


// Recorder-side method declarations (implemented inside the class below).
@interface STRecordManager (STRecordPipeline)
- (void)setRecordStatus:(NSString *)text;
- (void)scanDCIMWithAttempts:(NSInteger)attempts previousSize:(long long)previousSize sameCount:(NSInteger)sameCount;
- (void)findRecentVideoWithAttempts:(NSInteger)attempts;
- (void)startExportWithURL:(NSURL *)url;
- (void)startExportWithAsset:(PHAsset *)asset;
- (void)processAssetURL:(NSURL *)fileURL useBGM:(BOOL)useBGM;
- (void)processAsset:(AVAsset *)asset useBGM:(BOOL)useBGM;
- (BOOL)hasUsableFrame:(NSString **)message;
- (BOOL)bgmChoiceMade;
- (void)promptAudioBeforeScan;
- (void)resumeAfterBGMChoice;
- (void)failWithMessage:(NSString *)message;
- (void)notifyMessage:(NSString *)message;
- (void)presentAudioChooser:(void (^)(BOOL useBGM, NSURL *bgmURL))choice;
@end

// ---------------------------------------------------------------- original recording cleanup
static NSSet<NSString *> *STLocalOutputAlbumAssetIDs(void) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    @try {
        PHFetchOptions *options = [PHFetchOptions new];
        options.predicate = [NSPredicate predicateWithFormat:@"title == %@", @"截屏工具"];
        PHFetchResult<PHAssetCollection *> *albums = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum subtype:PHAssetCollectionSubtypeAny options:options];
        for (PHAssetCollection *album in albums) {
            PHFetchResult<PHAsset *> *assets = [PHAsset fetchAssetsInAssetCollection:album options:nil];
            for (PHAsset *asset in assets) if (asset.localIdentifier.length) [ids addObject:asset.localIdentifier];
        }
    } @catch (__unused NSException *e) {}
    return ids;
}
static BOOL STVideoAssetIsOurOutput(PHAsset *asset) {
    NSArray<PHAssetResource *> *resources = [PHAssetResource assetResourcesForAsset:asset];
    for (PHAssetResource *resource in resources) {
        NSString *name = resource.originalFilename ?: @"";
        if ([name hasPrefix:@"lptk-"]) return YES;
    }
    return NO;
}

@implementation STRecordManager


+ (instancetype)shared {
    static STRecordManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [STRecordManager new]; });
    return manager;
}

- (void)hideFrameWindow {
    gFrameWindow.hidden = YES;
    gFrameWindow = nil;
}

- (void)showFrameWindow {
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    UIImage *shell = nil;
    STQuad quad;
    if (!active || ![active readOverlayImage:&shell quad:&quad]) return;
    UIWindowScene *scene = STActiveScene();
    STRecFrameWindow *window = scene ? [[STRecFrameWindow alloc] initWithWindowScene:scene] : [[STRecFrameWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    window.backgroundColor = UIColor.clearColor;
    window.windowLevel = UIWindowLevelAlert + 5000;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    // Use the CFG quad's bounding box to align the shell's screen hole to the display.
    CGFloat minX = quad.p[0].x, maxX = quad.p[0].x, minY = quad.p[0].y, maxY = quad.p[0].y;
    for (int i = 1; i < 4; i++) {
        minX = MIN(minX, quad.p[i].x); maxX = MAX(maxX, quad.p[i].x);
        minY = MIN(minY, quad.p[i].y); maxY = MAX(maxY, quad.p[i].y);
    }
    CGFloat quadW = MAX(maxX - minX, 1.0), quadH = MAX(maxY - minY, 1.0);
    CGFloat shellW = shell.size.width, shellH = shell.size.height;
    CGRect bounds = window.bounds;
    CGFloat sx = bounds.size.width / quadW, sy = bounds.size.height / quadH;
    root.view.clipsToBounds = YES;
    UIImageView *imageView = [[UIImageView alloc] initWithImage:shell];
    imageView.contentMode = UIViewContentModeScaleToFill;
    imageView.frame = CGRectMake(-minX * sx, -minY * sy, shellW * sx, shellH * sy);
    [root.view addSubview:imageView];
    window.rootViewController = root;
    window.hidden = NO;
    // Hide from screenshots but keep visible in screen recordings.
    STExcludeFromSnapshotRecursive(window);
    gFrameWindow = window;
}

// ---------------------------------------------------------------- record pipeline
// Flow: recording stops -> status pill "正在处理" -> poll DCIM (cheap, one stat per
// folder) until the file is stable -> BGM card (opens immediately) -> export.
// The user picks BGM while the file is still being written, so the choice never
// waits for the photo library; the picked track is applied to every snapshot.

- (void)setRecordStatus:(NSString *)text {
    // The recording pipeline already shows the liquid progress pill (STHUDProgressView)
    // with percentage + "点按取消". Posting ST_REC_STATUS here used to make the
    // SpringBoard overlay show its own spinner status pill at the same time, i.e.
    // two progress indicators on screen. Keep only the liquid HUD pill.
    (void)text;
}

- (void)resetRecordingSessionState {
    self.recordStartDate = [NSDate date];
    self.originalVideoStartDate = nil;
    self.originalVideoAssetID = nil;
    self.baselineVideoID = nil;
    self.cancelled = NO;
    self.waitingVideo = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    self.noFrameBGMOnly = NO;
    self.bgmPromptToken++;
    for (NSString *marker in STLiveMarkerPaths()) {
        [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
    }
    // A record-time BGM decision must never leak into the next session.
    CFPreferencesSetAppValue(ST_REC_BGM_CHOICE_KEY, NULL, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
}

// A capture that ends because another app was launched / the recording picked an
// app can briefly flip isCaptured to NO and back to YES mid-recording. If that
// blip were treated as the end of the recording, the HUD + BGM card would start
// while still recording and then sit at the progress pill forever waiting for a
// track. Any post-process that started before the capture really ended is
// aborted as soon as isCaptured becomes YES again.
- (void)abortPendingCaptureProcessing {
    if (!self.waitingVideo || self.processing) return;
    self.waitingVideo = NO;
    self.bgmPromptToken++;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    STDismissSystemAlert();
    STHideHUD();
    [self setRecordStatus:@""];
}

- (void)finishRecordingAndBeginProcessing {
    [self hideFrameWindow];
    BOOL liveFramed = NO;
    for (NSString *marker in STLiveMarkerPaths()) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:marker]) {
            liveFramed = YES;
            [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
        }
    }
    if (liveFramed) {
        self.waitingVideo = NO;
        return;
    }
    CFPreferencesAppSynchronize(ST_DOMAIN);
    // 录屏套壳关闭时，只要「询问 BGM」还开着且有 BGM 素材，录屏结束后仍然弹出 BGM 选择（只处理 BGM，不套壳）。
    BOOL recFramed = STEnabled(ST_REC_KEY);
    BOOL askBGM = STEnabled(ST_REC_ASK_KEY) && STBGMURLs().count > 0;
    if ((recFramed || askBGM) && !self.processing) {
        [self beginFastPostProcess];
    }
}

- (void)captureChanged {
    BOOL captured = UIScreen.mainScreen.isCaptured;
    if (captured) {
        // Capture came back: a provisional "recording ended" was a transient blip
        // during an app-picker hand-off. Abort its pending UI first.
        if (!self.recording) {
            [self abortPendingCaptureProcessing];
            self.recording = YES;
            [self resetRecordingSessionState];
        } else {
            [self abortPendingCaptureProcessing];
        }
        self.captureGeneration++;
        return;
    }
    if (self.recording) {
        self.recording = NO;
        NSUInteger generation = ++self.captureGeneration;
        // Wait a beat before treating the capture as finished; app-specific
        // recordings (选择 App 录屏) can blink isCaptured during hand-off.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != self.captureGeneration) return;
            if (UIScreen.mainScreen.isCaptured) {
                self.recording = YES;
                return;
            }
            [self finishRecordingAndBeginProcessing];
        });
    }
}

- (void)hudTapped {
    [self cancelProcessing];
}

- (void)cancelProcessing {
    self.cancelled = YES;
    self.bgmPromptToken++;
    self.recUIShown = NO;
    self.noFrameBGMOnly = NO;
    [self releaseFastHoleBuffer];
    self.processing = NO;
    self.waitingVideo = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    [self.exportSession cancelExport];
    self.exportSession = nil;
    @try { [self.videoReader cancelReading]; } @catch (__unused NSException *e) {}
    self.videoReader = nil;
    @try { [self.audioReader cancelReading]; } @catch (__unused NSException *e) {}
    self.audioReader = nil;
    if (self.videoWriter && self.videoWriter.status == AVAssetWriterStatusWriting) {
        @try { [self.videoWriter cancelWriting]; } @catch (__unused NSException *e) {}
    }
    self.videoWriter = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (self.tempVideoURL) { [fm removeItemAtURL:self.tempVideoURL error:nil]; self.tempVideoURL = nil; }
    if (self.tempFinalURL) { [fm removeItemAtURL:self.tempFinalURL error:nil]; self.tempFinalURL = nil; }
    STDismissSystemAlert();
    STHideHUD();
    [self notifyMessage:@"已取消套壳。"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.processing && !self.waitingVideo) [self releaseFastHoleBuffer];
    });
}

- (BOOL)hasUsableFrame:(NSString **)message {
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    if (!active) { STSetSelectedFrame(ST_BUILTIN_ID, NULL); active = [STActiveFrame openWithError:NULL]; }
    UIImage *shell = nil;
    STQuad quad;
    if (active && [active readOverlayImage:&shell quad:&quad]) return YES;
    if (message) *message = @"请先在「套壳选择」中选用一套自定义素材。";
    return NO;
}

- (void)beginPostProcess {
    if (self.processing || self.waitingVideo) return;
    NSString *problem = nil;
    if (![self hasUsableFrame:&problem]) { STShowResultAlert(@"录屏套壳", problem); return; }
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusNotDetermined) {
        NSString *usage = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"];
        if (usage.length) {
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) [self beginPostProcess];
                    else [self failWithMessage:@"没有相册读取权限，无法处理录屏。"];
                });
            }];
        } else {
            [self failWithMessage:@"没有相册读取权限，无法读取刚录制的视频。"];
        }
        return;
    }
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        [self failWithMessage:@"没有相册读取权限，无法读取刚录制的视频。"];
        return;
    }
    self.waitingVideo = YES;
    STShowHUD();
    STUpdateHUD(0.02f);
    [self findRecentVideoWithAttempts:60];
}

- (void)beginFastPostProcess {
    if (self.processing || self.waitingVideo) return;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    BOOL recFramed = STEnabled(ST_REC_KEY);
    BOOL askBGM = STEnabled(ST_REC_ASK_KEY) && STBGMURLs().count > 0;
    if (!recFramed && !askBGM) return;
    self.noFrameBGMOnly = !recFramed;
    if (recFramed) {
        NSString *problem = nil;
        if (![self hasUsableFrame:&problem]) { STShowResultAlert(@"录屏套壳", problem); return; }
    }
    self.waitingVideo = YES;
    self.processing = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    // 套了壳：按「询问 BGM」开关决定是否询问；没套壳（仅 BGM 模式）：必然询问
    BOOL needAsk = recFramed ? askBGM : YES;
    self.bgmChoiceDone = !needAsk;
    if (!needAsk) self.chosenBGMURL = nil;
    // Scan quietly first. A normal screen recording leaves a video in DCIM as
    // soon as it starts, so it is found within a fraction of a second after the
    // stop. A "直播屏幕"/broadcast to another app (Picsew and friends) never
    // creates a recording file: without this guard the HUD and BGM card would
    // appear and wait forever for a file that does not exist.
    [self scanDCIMWithAttempts:80 previousSize:-1 sameCount:0];
}

- (void)ensureRecordUI {
    if (self.recUIShown) return;
    self.recUIShown = YES;
    [self setRecordStatus:@"准备处理录屏"];
    STShowHUD();
    STUpdateHUD(0.02f);
    if (self.noFrameBGMOnly) STSetHUDTitle(@"处理 BGM 中 · 点按取消");
    if (!self.bgmChoiceDone) [self promptAudioBeforeScan];
}

- (void)abortSilentNoRecording {
    if (!self.waitingVideo || self.processing) return;
    self.waitingVideo = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    self.bgmPromptToken++;
    STDismissSystemAlert();
    STHideHUD();
    [self setRecordStatus:@""];
    NSLog(@"[ScreenshotTools] no recording file found after capture ended; skip framing (app broadcast?)");
}

- (void)promptAudioBeforeScan {
    if (!STEnabled(ST_REC_ASK_KEY)) return;
    NSArray<NSURL *> *bgms = STBGMURLs();
    if (!bgms.count) return;
    NSUInteger token = ++self.bgmPromptToken;
    __weak typeof(self) weakSelf = self;
    [self presentAudioChooser:^(BOOL useBGM, NSURL *bgmURL) {
        STRecordManager *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.bgmPromptToken != token) return;
        strongSelf.bgmPromptToken++;
        strongSelf.chosenBGMURL = useBGM ? bgmURL : nil;
        strongSelf.bgmChoiceDone = YES;
        CFPreferencesSetAppValue(ST_REC_BGM_CHOICE_KEY, (__bridge CFPropertyListRef)@(YES), ST_DOMAIN);
        CFPreferencesAppSynchronize(ST_DOMAIN);
        [strongSelf resumeAfterBGMChoice];
    }];
    // Never let a missed/invisible chooser (e.g. recording stopped inside another
    // app) freeze the progress pill forever: fall back to the original audio.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        STRecordManager *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.bgmPromptToken != token) return;
        strongSelf.bgmPromptToken++;
        strongSelf.chosenBGMURL = nil;
        strongSelf.bgmChoiceDone = YES;
        STDismissSystemAlert();
        [strongSelf resumeAfterBGMChoice];
    });
}

- (void)resumeAfterBGMChoice {
    if (self.cancelled) return;
    if (self.pendingDCIMURL) {
        NSURL *url = self.pendingDCIMURL;
        self.pendingDCIMURL = nil;
        [self startExportWithURL:url];
        return;
    }
    if (self.pendingPhotoAsset) {
        PHAsset *asset = self.pendingPhotoAsset;
        self.pendingPhotoAsset = nil;
        [self startExportWithAsset:asset];
        return;
    }
    // The scan is still running; it will see bgmChoiceDone when the file settles.
    [self setRecordStatus:self.chosenBGMURL ? @"已选好背景音乐，等待录屏写入" : @"保留原声，等待录屏写入"];
}

- (NSURL *)newestDCIMRecordingWithSize:(long long *)outSize {
    NSDate *since = self.recordStartDate ? [self.recordStartDate dateByAddingTimeInterval:-3] : [NSDate dateWithTimeIntervalSinceNow:-180];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *best = nil;
    NSDate *bestDate = nil;
    long long bestSize = 0;
    NSArray<NSString *> *roots = @[@"/var/mobile/Media/DCIM", @"/var/mobile/Media/Photos"];
    for (NSString *root in roots) {
        NSArray<NSString *> *top = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *name in top) {
            if (name.length == 0 || [name hasPrefix:@"."]) continue;
            NSString *full = [root stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if (!attrs) continue;
            BOOL isDir = [attrs[NSFileType] isEqualToString:NSFileTypeDirectory];
            if (isDir) {
                // Creating a recording updates its immediate DCIM/Photos folder's mtime.
                NSDate *dirMod = attrs[NSFileModificationDate];
                if (!dirMod || [dirMod compare:since] == NSOrderedAscending) continue;
                NSArray<NSString *> *subs = [fm contentsOfDirectoryAtPath:full error:nil];
                for (NSString *sub in subs) {
                    if (sub.length == 0 || [sub hasPrefix:@"."]) continue;
                    NSString *ext = sub.pathExtension.lowercaseString;
                    if (![ext isEqualToString:@"mov"] && ![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"m4v"]) continue;
                    NSString *subFull = [full stringByAppendingPathComponent:sub];
                    NSDictionary *a = [fm attributesOfItemAtPath:subFull error:nil];
                    if (!a) continue;
                    long long size = [a[NSFileSize] longLongValue];
                    if (size < 20000) continue;
                    NSDate *mod = a[NSFileModificationDate];
                    if (!mod || [mod compare:since] == NSOrderedAscending) continue;
                    if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
                        best = [NSURL fileURLWithPath:subFull]; bestDate = mod; bestSize = size;
                    }
                }
            } else {
                NSString *ext = name.pathExtension.lowercaseString;
                if (![ext isEqualToString:@"mov"] && ![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"m4v"]) continue;
                long long size = [attrs[NSFileSize] longLongValue];
                if (size < 20000) continue;
                NSDate *mod = attrs[NSFileModificationDate];
                if (!mod || [mod compare:since] == NSOrderedAscending) continue;
                if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
                    best = [NSURL fileURLWithPath:full]; bestDate = mod; bestSize = size;
                }
            }
        }
    }
    if (outSize) *outSize = bestSize;
    return best;
}

- (void)scanDCIMWithAttempts:(NSInteger)attempts previousSize:(long long)previousSize sameCount:(NSInteger)sameCount {
    if (self.cancelled || !self.waitingVideo) return;
    long long size = 0;
    NSURL *url = [self newestDCIMRecordingWithSize:&size];
    if (url && size > 20000) {
        // Wait for the size to stop growing for three consecutive polls; a
        // single equal-size sample is not enough because writes can pause.
        NSInteger streak = (size == previousSize) ? sameCount + 1 : 0;
        if (streak >= 2) {
            NSLog(@"[ScreenshotTools][Perf] dcimStable size=%lld wait=%.2fs", size,
                  self.recordStartDate ? -[self.recordStartDate timeIntervalSinceNow] : -1);
            [self ensureRecordUI];
            if (!self.bgmChoiceDone) {
                // File is ready but the BGM card is still up: hold the URL and
                // export as soon as the user answers.
                self.pendingDCIMURL = url;
                [self setRecordStatus:@"等待选择 BGM"];
                return;
            }
            [self startExportWithURL:url];
            return;
        }
        if (attempts > 0) {
            if (self.recUIShown) [self setRecordStatus:@"正在写入录屏文件"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self scanDCIMWithAttempts:attempts - 1 previousSize:size sameCount:streak];
            });
            return;
        }
    } else if (attempts > 0) {
        if (attempts % 40 == 0 && self.recUIShown) [self setRecordStatus:@"等待录屏保存"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self scanDCIMWithAttempts:attempts - 1 previousSize:-1 sameCount:0];
        });
        return;
    }
    // DCIM gave nothing: quickly check the Photos library, otherwise give up silently.
    [self findRecentVideoWithAttempts:10];
}

- (BOOL)bgmChoiceMade {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(ST_REC_BGM_CHOICE_KEY, ST_DOMAIN));
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

- (void)startExportWithURL:(NSURL *)url {
    if (self.cancelled) return;
    if (!self.bgmChoiceDone) { self.pendingDCIMURL = url; return; }
    if (!self.originalVideoStartDate) self.originalVideoStartDate = self.recordStartDate ?: [NSDate dateWithTimeIntervalSinceNow:-120];
    self.waitingVideo = NO;
    [self setRecordStatus:@"开始套壳"];
    [self processAssetURL:url useBGM:(self.chosenBGMURL != nil)];
}

- (void)presentAudioChooser:(void (^)(BOOL useBGM, NSURL *bgmURL))choice {
    STPresentBGMChooser(STBGMURLs(),choice);
}

- (void)finishBGMOnlyCancelled {
    // 仅 BGM 模式下选择了「保留原声」/关闭卡片：不做任何处理，安静收尾。
    self.waitingVideo = NO;
    self.processing = NO;
    self.pendingDCIMURL = nil;
    self.pendingPhotoAsset = nil;
    self.recUIShown = NO;
    self.noFrameBGMOnly = NO;
    self.bgmChoiceDone = NO;
    self.chosenBGMURL = nil;
    self.bgmPromptToken++;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    STDismissSystemAlert();
    STHideHUD();
    [self setRecordStatus:@""];
}

- (void)processAssetURL:(NSURL *)fileURL useBGM:(BOOL)useBGM {
    NSLog(@"[ScreenshotTools][Perf] userAudioChoice useBGM=%@", useBGM ? @"YES" : @"NO");
    if (self.noFrameBGMOnly) {
        // 仅 BGM 模式：保留原声 = 什么都不做；选了 BGM = 只把 BGM 混进原视频，不套壳。
        if (!useBGM) { [self finishBGMOnlyCancelled]; return; }
        if (self.processing) return;
        self.processing = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.processing || self.cancelled) return;
            @try {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
                STUpdateHUD(0.05f);
                [self st_finishAudioAndExport:fileURL sourceAsset:asset useBGM:YES];
            } @catch (NSException *e) {
                NSLog(@"[ScreenshotTools] processAssetURL exception: %@", e.reason);
                [self failWithMessage:@"BGM 处理失败，请重试。"];
            }
        });
        return;
    }
    if (self.processing) return;
    self.processing = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.processing || self.cancelled) return;
        @try {
            CFTimeInterval assetStart = CACurrentMediaTime();
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
            NSLog(@"[ScreenshotTools][Perf] createURLAsset=%.3fs file=%@", CACurrentMediaTime()-assetStart, fileURL.lastPathComponent);
            [self exportAsset:asset useBGM:useBGM];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] processAssetURL exception: %@", e.reason);
            [self failWithMessage:@"录屏套壳处理失败，请重试。"];
        }
    });
}

- (void)findRecentVideoWithAttempts:(NSInteger)attempts {
    if (self.cancelled || !self.waitingVideo) return;
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    options.fetchLimit = 1;
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options];
    PHAsset *asset = result.firstObject;
    BOOL fresh = NO;
    if (asset && asset.creationDate) {
        if (self.baselineVideoID && [asset.localIdentifier isEqualToString:self.baselineVideoID]) fresh = NO;
        else if (self.recordStartDate) fresh = [asset.creationDate compare:[self.recordStartDate dateByAddingTimeInterval:-3]] != NSOrderedAscending;
        else fresh = (-[asset.creationDate timeIntervalSinceNow] <= 600);
    }
    if (fresh) {
        self.originalVideoStartDate = self.recordStartDate ?: [NSDate dateWithTimeIntervalSinceNow:-60];
        if (asset.localIdentifier.length) self.originalVideoAssetID = asset.localIdentifier;
        self.recordStartDate = nil;
        self.baselineVideoID = nil;
        [self ensureRecordUI];
        if (!self.bgmChoiceDone) {
            self.pendingPhotoAsset = asset;
            [self setRecordStatus:@"等待选择 BGM"];
            return;
        }
        self.waitingVideo = NO;
        [self startExportWithAsset:asset];
        return;
    }
    if (attempts > 0) {
        if (self.recUIShown) [self setRecordStatus:@"等待系统保存录屏"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self findRecentVideoWithAttempts:attempts - 1];
        });
    } else {
        // No real recording showed up: likely an app broadcast. Do not leave a
        // stuck progress pill or an error alert behind.
        [self abortSilentNoRecording];
    }
}

- (void)startExportWithAsset:(PHAsset *)asset {
    if (self.cancelled) return;
    if (!self.bgmChoiceDone) { self.pendingPhotoAsset = asset; return; }
    self.waitingVideo = NO;
    PHVideoRequestOptions *options = [PHVideoRequestOptions new];
    options.networkAccessAllowed = NO;
    options.version = PHVideoRequestOptionsVersionCurrent;
    options.deliveryMode = PHVideoRequestOptionsDeliveryModeHighQualityFormat;
    __weak typeof(self) weakSelf = self;
    [[PHImageManager defaultManager] requestAVAssetForVideo:asset options:options resultHandler:^(AVAsset *video, AVAudioMix *audioMix, NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!video) { [weakSelf failWithMessage:@"无法读取录屏视频。"]; return; }
            [weakSelf processAsset:video useBGM:(weakSelf.chosenBGMURL != nil)];
        });
    }];
}

- (void)processAsset:(AVAsset *)asset useBGM:(BOOL)useBGM {
    if (self.noFrameBGMOnly) {
        if (!useBGM) { [self finishBGMOnlyCancelled]; return; }
        if (self.processing) return;
        self.processing = YES;
        if ([asset isKindOfClass:AVURLAsset.class] && ((AVURLAsset *)asset).URL) {
            STUpdateHUD(0.05f);
            [self st_finishAudioAndExport:((AVURLAsset *)asset).URL sourceAsset:asset useBGM:YES];
            return;
        }
        // 没有文件 URL：先 passthrough 导出到临时文件，再合并 BGM。
        NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"STRecBGM_%@.mp4", NSUUID.UUID.UUIDString]];
        NSURL *tmpURL = [NSURL fileURLWithPath:tmpPath];
        [[NSFileManager defaultManager] removeItemAtURL:tmpURL error:nil];
        AVAssetExportSession *passthrough = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetPassthrough];
        if (!passthrough) { self.processing = NO; [self finishBGMOnlyCancelled]; return; }
        passthrough.outputURL = tmpURL;
        passthrough.outputFileType = AVFileTypeMPEG4;
        __weak typeof(self) weakSelf = self;
        [passthrough exportAsynchronouslyWithCompletionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                STRecordManager *strongSelf = weakSelf;
                if (!strongSelf) return;
                if (passthrough.status == AVAssetExportSessionStatusCompleted) {
                    [strongSelf st_finishAudioAndExport:tmpURL sourceAsset:asset useBGM:YES];
                } else {
                    strongSelf.processing = NO;
                    strongSelf.noFrameBGMOnly = NO;
                    STHideHUD();
                    [strongSelf failWithMessage:@"无法读取录屏视频。"];
                }
            });
        }];
        return;
    }
    if (self.processing) return;
    self.processing = YES;
    @try { [self exportAsset:asset useBGM:useBGM]; }
    @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] processAsset exception: %@", e.reason);
        [self failWithMessage:@"录屏套壳处理失败，请重试。"];
    }
}

- (void)failWithMessage:(NSString *)message {
    if (self.cancelled) return;
    self.rasterizedTemplate = nil;
    [self releaseFastHoleBuffer];
    self.processing = NO;
    self.exportSession = nil;
    STHideHUD();
    [self notifyMessage:message];
}

- (void)notifyMessage:(NSString *)message {
    [self setRecordStatus:@""];
    // Plain UIAlertController while the record HUD/overlay windows are still
    // around crashed into safe mode after a BGM export; present from a clean
    // turn of the runloop and never let it take the process down.
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { STShowResultAlert(@"录屏套壳", message); }
        @catch (__unused NSException *e) { NSLog(@"[ScreenshotTools] notify failed: %@", message); }
    });
}

- (void)saveVideoAtURL:(NSURL *)url {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        [self writeVideoAtURL:url];
        return;
    }
    if (status == PHAuthorizationStatusNotDetermined &&
        [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) [self writeVideoAtURL:url];
                else {
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                    [self failWithMessage:@"没有照片写入权限，无法保存视频。"];
                }
            });
        }];
        return;
    }
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    [self failWithMessage:@"没有照片写入权限，无法保存视频。"];
}

- (void)releaseFastHoleBuffer {
    if (self.fastHoleBuffer) {
        CVPixelBufferRelease(self.fastHoleBuffer);
        self.fastHoleBuffer = NULL;
    }
}

- (void)writeVideoAtURL:(NSURL *)url {
    // 录屏套壳视频保存到「截屏工具」相簿，命名为 lptk-n.mp4。
    STSaveVideoToAlbum(url, @"lptk", ^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            STHideHUD();
            self.processing = NO;
            self.exportSession = nil;
            self.rasterizedTemplate = nil;
            [self releaseFastHoleBuffer];
            NSLog(@"[ScreenshotTools][Perf] photoSave completion success=%@", success ? @"YES" : @"NO");
            if (success) {
                [self notifyMessage:@"录屏套壳完成，已保存到照片。"];
                [self deleteOriginalRecordingIfNeeded];
            } else [self failWithMessage:@"保存视频失败，请重试。"];
        });
    });
}

- (void)deleteOriginalRecordingIfNeeded {
    if (!STFlag(ST_REC_NO_KEEP_VIDEO_KEY, NO)) return;
    NSString *savedID = [self.originalVideoAssetID copy];
    NSDate *start = [self.originalVideoStartDate copy] ?: [NSDate dateWithTimeIntervalSinceNow:-600];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSMutableArray<PHAsset *> *targets = [NSMutableArray array];
        @try {
            if (savedID.length) {
                PHFetchResult<PHAsset *> *res = [PHAsset fetchAssetsWithLocalIdentifiers:@[savedID] options:nil];
                for (PHAsset *asset in res) if (asset.mediaType == PHAssetMediaTypeVideo) [targets addObject:asset];
            }
            if (!targets.count) {
                // DCIM 路径没有拿到 PHAsset：按录制开始时间找最新的一段视频（排除我们的 lptk- 输出）。
                NSSet<NSString *> *outputIDs = STLocalOutputAlbumAssetIDs();
                PHFetchOptions *options = [PHFetchOptions new];
                options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
                options.fetchLimit = 30;
                PHFetchResult<PHAsset *> *res = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:options];
                NSDate *cutoff = [start dateByAddingTimeInterval:-5.0];
                for (PHAsset *asset in res) {
                    if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) break;
                    if (!asset.localIdentifier.length) continue;
                    if ([outputIDs containsObject:asset.localIdentifier]) continue;
                    if (STVideoAssetIsOurOutput(asset)) continue;
                    [targets addObject:asset];
                    break;
                }
            }
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] original recording lookup failed: %@", e.reason);
        }
        if (!targets.count) {
            NSLog(@"[ScreenshotTools] original recording video not found for deletion");
            return;
        }
        @try {
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetChangeRequest deleteAssets:targets];
            } completionHandler:^(BOOL ok, NSError *error) {
                NSLog(@"[ScreenshotTools] original recording video delete ok=%@ err=%@", ok ? @"YES" : @"NO", error.localizedDescription ?: @"");
            }];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] original recording delete exception: %@", e.reason);
        }
    });
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:NO];
}

- (void)exportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA {
    @try {
        [self st_runExportAsset:sourceAsset useBGM:useBGM forceBGRA:forceBGRA];
    } @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] export exception: %@ %@", e.name, e.reason);
        [self failWithMessage:@"录屏套壳处理失败，请重试。"];
    }
}

- (void)st_runExportAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM forceBGRA:(BOOL)forceBGRA {
    self.cancelled = NO;
    [self releaseFastHoleBuffer];
    self.exportStartTime = CACurrentMediaTime();
    self.readerStartTime = CACurrentMediaTime(); self.videoDoneTime = 0; self.audioDoneTime = 0;
    self.failDetail = nil;
    STActiveFrame *active = [STActiveFrame openWithError:NULL];
    if (!active) { STSetSelectedFrame(ST_BUILTIN_ID, NULL); active = [STActiveFrame openWithError:NULL]; }
    UIImage *shell = nil;
    STQuad quad;
    if (!active || ![active readOverlayImage:&shell quad:&quad]) {
        [self failWithMessage:@"套壳素材不可用，无法处理录屏。"];
        return;
    }
    AVAssetTrack *sourceVideo = [[sourceAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!sourceVideo) {
        [self failWithMessage:@"录屏中没有视频轨道。"];
        return;
    }
    double sourceSeconds = CMTimeGetSeconds(sourceAsset.duration);
    if (!isfinite(sourceSeconds) || sourceSeconds <= 0.05) {
        [self failWithMessage:@"录屏视频时长无效，无法套壳。"];
        return;
    }
    CGFloat shellW = shell.size.width, shellH = shell.size.height;
    if (shellW <= 0 || shellH <= 0) {
        [self failWithMessage:@"套壳素材尺寸无效。"];
        return;
    }
    // Same canvas as screenshot framing: template PNG dimensions, uniformly
    // scaled down only if too large for H.264.
    CGFloat scale = MIN(1.0, 1920.0 / MAX(shellW, shellH));
    size_t outW = (size_t)lround(shellW * scale), outH = (size_t)lround(shellH * scale);
    if (outW & 1) outW--;
    if (outH & 1) outH--;
    if (outW < 16 || outH < 16) { [self failWithMessage:@"套壳素材尺寸无效。"]; return; }

    NSString *tempDir = NSTemporaryDirectory();
    NSURL *videoOnlyURL = [NSURL fileURLWithPath:[tempDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STRecVideo_%@.mp4", NSUUID.UUID.UUIDString]]];
    [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:sourceAsset error:&error];
    if (!reader) { [self failWithMessage:@"无法读取录屏视频。"]; return; }
    // Same decode path as SnapFrame-Lite: ask AVAssetReader for IOSurface/Metal-backed
    // BGRA frames so CIImage can consume the decoded frame directly on the GPU without
    // an extra YUV->RGB pass. If the enhanced settings fail, retry with plain BGRA.
    NSDictionary *readerSettings;
    if (forceBGRA) {
        readerSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    } else {
        readerSettings = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES
        };
    }
    AVAssetReaderTrackOutput *videoOut = [[AVAssetReaderTrackOutput alloc] initWithTrack:sourceVideo outputSettings:readerSettings];
    videoOut.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:videoOut]) { [self failWithMessage:@"无法读取录屏视频轨道。"]; return; }
    [reader addOutput:videoOut];
    self.videoReader = reader;
    self.tempVideoURL = videoOnlyURL;

    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:videoOnlyURL fileType:AVFileTypeMPEG4 error:&error];
    if (!writer) { [self failWithMessage:@"无法创建录屏套壳文件。"]; return; }
    double sourceFPS = sourceVideo.nominalFrameRate;
    double minFrameFPS = 0.0;
    double frameDur = CMTimeGetSeconds(sourceVideo.minFrameDuration);
    if (frameDur > 0.0001) minFrameFPS = 1.0 / frameDur;
    if (sourceFPS < 15.0 && minFrameFPS >= 15.0 && minFrameFPS <= 120.0) sourceFPS=minFrameFPS;
    if (sourceFPS < 15.0 || sourceFPS > 120.0) sourceFPS=30.0;
    int expectedFPS=MAX(15,MIN(120,(int)lround(sourceFPS)));
    // Normalize to fixed 30/60fps to prevent VFR/phone editor timestamps from
    // advertising a very low average rate in Photos. Preserve every decoded frame
    // by sampling onto a deterministic output timeline.
    int outputFPS=expectedFPS>=50?60:30;
    // Bitrate: follow the source rate with headroom; higher caps so re-encoding
    // doesn't visibly degrade the recording (was capped at 12 Mbps).
    double estimatedRate = sourceVideo.estimatedDataRate;
    double bitrateCap = (MIN(outW, outH) >= 1080) ? 30000000.0 : 10000000.0;
    double targetRate = estimatedRate > 0.0 ? MIN(MAX(estimatedRate * 1.10, 6000000.0), bitrateCap) : bitrateCap;
    long long averageBitRate = (long long)MAX(2000000.0, targetRate);
    NSDictionary *compression = @{
        AVVideoAverageBitRateKey: @(averageBitRate),
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
        AVVideoMaxKeyFrameIntervalKey: @(MAX(30, expectedFPS * 2)),
        AVVideoExpectedSourceFrameRateKey: @(expectedFPS)
    };
    NSDictionary *writerSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(outW),
        AVVideoHeightKey: @(outH),
        AVVideoCompressionPropertiesKey: compression
    };
    AVAssetWriterInput *videoIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:writerSettings];
    videoIn.expectsMediaDataInRealTime = NO;
    NSDictionary *bufferAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(outW),
        (id)kCVPixelBufferHeightKey: @(outH),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferPoolMinimumBufferCountKey: @4
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:videoIn sourcePixelBufferAttributes:bufferAttrs];
    if (![writer canAddInput:videoIn]) { [self failWithMessage:@"无法写入录屏套壳视频。"]; return; }
    [writer addInput:videoIn];
    if ([videoIn respondsToSelector:NSSelectorFromString(@"setPerformsMultiPassEncodingIfSupported:")]) {
        @try { [videoIn setValue:@NO forKey:@"performsMultiPassEncodingIfSupported"]; } @catch (__unused NSException *e) {}
    }
    self.videoWriter = writer;

    // Fast path: when using the original audio only, pass compressed audio samples
    // directly through AVAssetReader -> AVAssetWriter (no PCM decode/AAC re-encode).
    NSURL *audioBgmURL = useBGM ? (self.chosenBGMURL ?: STBGMFileURL()) : nil;
    AVURLAsset *audioBgmAsset = (useBGM && audioBgmURL) ? [AVURLAsset URLAssetWithURL:audioBgmURL options:nil] : nil;
    AVAssetTrack *audioBgmTrack = [[audioBgmAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    double bgmSeconds = audioBgmAsset ? CMTimeGetSeconds(audioBgmAsset.duration) : 0.0;
    BOOL bgmDurationValid = isfinite(bgmSeconds) && bgmSeconds > 0.2;
    BOOL bgmFileValid = audioBgmURL && [[NSFileManager defaultManager] isReadableFileAtPath:audioBgmURL.path];
    BOOL audioBgmActive = (useBGM && bgmFileValid && audioBgmTrack && bgmDurationValid);
    BOOL audioKeepOriginal = !audioBgmActive || !STFlag(ST_REC_BGM_MUTE_KEY, NO);
    // BGM mixing is deferred to a separate AVAssetExportSession stage after the
    // video render finishes. Mixing inside the AVAssetWriter pass meant two
    // requestMediaData blocks touching a writer that can fail mid-way; any
    // exception there aborted SpringBoard. This keeps the proven video-only
    // writer path untouched for BGM recordings.
    BOOL deferAudioToExportSession = audioBgmActive;
    AVAssetTrack *sourceAudio = [[sourceAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    AVAssetReader *audioReader = nil;
    AVAssetReaderAudioMixOutput *audioOut = nil;
    AVAssetReaderTrackOutput *audioPassthroughOut = nil;
    AVAssetWriterInput *audioIn = nil;
    BOOL hasAudio = NO;
    BOOL audioPassthrough = NO;

    if (!deferAudioToExportSession && !audioBgmActive && audioKeepOriginal && sourceAudio) {
        NSArray *descriptions = sourceAudio.formatDescriptions;
        CMFormatDescriptionRef formatHint = descriptions.count ? (__bridge CMFormatDescriptionRef)descriptions.firstObject : NULL;
        AVAssetReaderTrackOutput *passOut = [[AVAssetReaderTrackOutput alloc] initWithTrack:sourceAudio outputSettings:nil];
        passOut.alwaysCopiesSampleData = NO;
        if ([reader canAddOutput:passOut] && formatHint) {
            AVAssetWriterInput *passIn = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:nil sourceFormatHint:formatHint];
            passIn.expectsMediaDataInRealTime = NO;
            if ([writer canAddInput:passIn]) {
                [reader addOutput:passOut];
                [writer addInput:passIn];
                audioPassthroughOut = passOut;
                audioIn = passIn;
                hasAudio = YES;
                audioPassthrough = YES;
            }
        }
    }

    // BGM needs mixing, so decode only this branch to PCM and encode AAC once in the same writer.
    if (!deferAudioToExportSession && !audioPassthrough && ((audioKeepOriginal && sourceAudio) || audioBgmActive)) {
        @try {
        AVMutableComposition *audioComp = [AVMutableComposition composition];
        NSMutableArray<AVAudioMixInputParameters *> *mixParams = [NSMutableArray array];
        if (audioKeepOriginal && sourceAudio) {
            AVMutableCompositionTrack *track = [audioComp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            if (track) {
                [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceAudio atTime:kCMTimeZero error:&error];
                AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                [params setVolume:1.0f atTime:kCMTimeZero];
                [mixParams addObject:params];
            }
        }
        if (audioBgmActive) {
            AVMutableCompositionTrack *track = [audioComp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            if (track) {
                CMTime total = sourceAsset.duration, cursor = kCMTimeZero;
                int segments = 0;
                while (CMTimeCompare(cursor, total) < 0 && segments < 240) {
                    CMTime remaining = CMTimeSubtract(total, cursor);
                    CMTime segment = CMTimeMinimum(audioBgmAsset.duration, remaining);
                    double seconds = CMTimeGetSeconds(segment);
                    if (!isfinite(seconds) || seconds <= 0.02) break;
                    [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, segment) ofTrack:audioBgmTrack atTime:cursor error:&error];
                    cursor = CMTimeAdd(cursor, segment);
                    segments++;
                }
                AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                [params setVolume:1.0f atTime:kCMTimeZero];
                [mixParams addObject:params];
            }
        }
        AVAssetReader *aReader = audioComp.tracks.count ? [[AVAssetReader alloc] initWithAsset:audioComp error:&error] : nil;
        if (aReader) {
            NSDictionary *pcmSettings = @{
                (id)AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @2,
                AVLinearPCMBitDepthKey: @16,
                AVLinearPCMIsFloatKey: @NO,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsNonInterleaved: @NO
            };
            AVAssetReaderAudioMixOutput *aOut = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:audioComp.tracks audioSettings:pcmSettings];
            AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
            audioMix.inputParameters = mixParams;
            aOut.audioMix = audioMix;
            if ([aReader canAddOutput:aOut]) {
                [aReader addOutput:aOut];
                if ([aReader startReading]) { audioReader = aReader; audioOut = aOut; hasAudio = YES; }
            }
        }
        if (hasAudio) {
            NSDictionary *aacSettings = @{
                (id)AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @2,
                AVEncoderBitRateKey: @128000
            };
            audioIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aacSettings];
            audioIn.expectsMediaDataInRealTime = NO;
            if ([writer canAddInput:audioIn]) [writer addInput:audioIn];
            else { audioIn = nil; hasAudio = NO; audioReader = nil; audioOut = nil; }
        }
            } @catch (__unused NSException *audioException) {
            if (audioIn) { @try { [audioIn markAsFinished]; } @catch (__unused NSException *e2) {} audioIn = nil; }
            audioReader = nil; audioOut = nil; hasAudio = NO;
        }
}
    self.audioReader = audioReader;
    self.audioPassthroughUsed = audioPassthrough;

    @try {
        if (![reader startReading]) { [self failWithMessage:@"无法开始读取录屏视频。"]; return; }
        if (![writer startWriting]) { @try { [reader cancelReading]; } @catch (__unused NSException *e1) {} [self failWithMessage:@"无法开始写入录屏套壳视频。"]; return; }
        [writer startSessionAtSourceTime:kCMTimeZero];
    } @catch (NSException *startException) {
        NSLog(@"[ScreenshotTools] start exception: %@", startException.reason);
        [self failWithMessage:@"无法开始写入录屏套壳视频。"];
        return;
    }

    static CIContext *ciContext;
    static CGColorSpaceRef srgbSpace;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        srgbSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!srgbSpace) srgbSpace = CGColorSpaceCreateDeviceRGB();
        NSDictionary *ciOptions = @{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO,
            kCIContextWorkingColorSpace: (__bridge id)srgbSpace,
            kCIContextOutputColorSpace: (__bridge id)srgbSpace
        };
        id<MTLDevice> metalDevice = MTLCreateSystemDefaultDevice();
        ciContext = metalDevice
            ? [CIContext contextWithMTLDevice:metalDevice options:ciOptions]
            : [CIContext contextWithOptions:ciOptions];
    });
    // Rasterize the static shell once at output size (SnapFrame-Lite does the same via
    // UIGraphicsImageRenderer). Wrapping a huge shell PNG in a per-frame CIImage scale
    // transform forces Core Image to re-evaluate the large source every frame.
    UIImage *templateImage = nil;
    {
        UIGraphicsImageRendererFormat *templateFormat = [UIGraphicsImageRendererFormat defaultFormat];
        templateFormat.scale = 1;
        templateFormat.opaque = NO;
        templateFormat.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *templateRenderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH) format:templateFormat];
        templateImage = [templateRenderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
            CGContextSetInterpolationQuality(rendererContext.CGContext, kCGInterpolationHigh);
            [shell drawInRect:CGRectMake(0, 0, outW, outH)];
        }];
    }
    self.rasterizedTemplate = templateImage;
    CIImage *shellImage = templateImage ? [CIImage imageWithCGImage:templateImage.CGImage] : nil;
    if (!shellImage) { [self failWithMessage:@"套壳素材不可用，无法处理录屏。"]; return; }
    // Optional watermark: either composited onto each source frame before it is
    // placed inside the phone screen, or over the whole rendered canvas after framing.
    UIImage *watermarkImage = (STWatermarkRecEnabled() && STWatermarkReady()) ? STWatermarkLoadImage() : nil;
    BOOL watermarkAfterFrame = STWatermarkModeValue() == STWatermarkModeAfterFrame;
    // Precompute the screen hole in output pixels (top-left origin) and in Core Image coordinates (bottom-left).
    double qminX = quad.p[0].x, qmaxX = quad.p[0].x, qminY = quad.p[0].y, qmaxY = quad.p[0].y;
    for (int i = 1; i < 4; i++) {
        qminX = fmin(qminX, quad.p[i].x); qmaxX = fmax(qmaxX, quad.p[i].x);
        qminY = fmin(qminY, quad.p[i].y); qmaxY = fmax(qmaxY, quad.p[i].y);
    }
    double tolQ = fmax(4.0, 0.02 * fmax(outW, outH));
    BOOL rectangular = fabs(quad.p[0].x - qminX) * scale < tolQ && fabs(quad.p[0].y - qminY) * scale < tolQ &&
                       fabs(quad.p[1].x - qmaxX) * scale < tolQ && fabs(quad.p[1].y - qminY) * scale < tolQ &&
                       fabs(quad.p[2].x - qmaxX) * scale < tolQ && fabs(quad.p[2].y - qmaxY) * scale < tolQ &&
                       fabs(quad.p[3].x - qminX) * scale < tolQ && fabs(quad.p[3].y - qmaxY) * scale < tolQ;
    CGFloat holeX = (CGFloat)(qminX * scale), holeW = (CGFloat)((qmaxX - qminX) * scale);
    CGFloat holeH = (CGFloat)((qmaxY - qminY) * scale);
    CGFloat holeCIY = (CGFloat)outH - (CGFloat)(qmaxY * scale);
    if (holeW < 8 || holeH < 8) rectangular = NO;
    STQuad quadCopy = quad;
    CGColorSpaceRef colorSpace = srgbSpace;
    double duration = CMTimeGetSeconds(sourceAsset.duration);
    if (duration <= 0.01) duration = 1;

    STShowHUD();
    STUpdateHUD(0);
    dispatch_queue_t finishQueue = dispatch_queue_create("com.netskao.screenshottools.recfinish", DISPATCH_QUEUE_SERIAL);
    __block NSUInteger processedFrameCount = 0;
    __block NSUInteger encodedFrameCount = 0;
    __block int64_t lastOutputFrameIndex = -1;
    __block CVPixelBufferRef heldOutputBuffer = NULL;
    __block double videoReadSeconds = 0;
    __block double videoWorkSeconds = 0;
    __block double audioReadSeconds = 0;
    __block double audioWorkSeconds = 0;
    __block NSInteger pendingInputs = hasAudio ? 2 : 1;
    __block BOOL finishStarted = NO;
    __block BOOL attemptAborted = NO;
    __block BOOL writerAborted = NO;
    // AVAssetWriterInput raises an ObjC exception when a pixel buffer is appended
    // after the writer was cancelled/finished (prepareToEndSession). Inside a
    // dispatch block that exception terminates the whole process — this is what
    // aborted SpringBoard. Every append goes through these guarded helpers.
    __block BOOL (^appendLoupeFrame)(CVPixelBufferRef, int64_t) = ^BOOL(CVPixelBufferRef buf, int64_t index) {
        if (writerAborted || self.cancelled) return NO;
        if (writer.status != AVAssetWriterStatusWriting) { writerAborted = YES; return NO; }
        @try {
            return [adaptor appendPixelBuffer:buf withPresentationTime:CMTimeMake(index, outputFPS)];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] appendPixelBuffer exception: %@", e.reason);
            writerAborted = YES;
            self.failDetail = [NSString stringWithFormat:@"writer-abort: %@", e.reason ?: @"-"];
            return NO;
        }
    };
    __block BOOL (^appendLoupeAudio)(CMSampleBufferRef) = ^BOOL(CMSampleBufferRef sbuf) {
        if (writerAborted || self.cancelled) return NO;
        if (writer.status != AVAssetWriterStatusWriting) { writerAborted = YES; return NO; }
        @try {
            return [audioIn appendSampleBuffer:sbuf];
        } @catch (NSException *e) {
            NSLog(@"[ScreenshotTools] appendSampleBuffer exception: %@", e.reason);
            writerAborted = YES;
            self.failDetail = [NSString stringWithFormat:@"writer-abort: %@", e.reason ?: @"-"];
            return NO;
        }
    };
    void (^safeMarkFinished)(AVAssetWriterInput *) = ^(AVAssetWriterInput *input) {
        if (!input) return;
        @try { [input markAsFinished]; } @catch (NSException *e) { NSLog(@"[ScreenshotTools] markAsFinished exception: %@", e.reason); }
    };
    void (^safeCancelWriting)(void) = ^{
        @try { [writer cancelWriting]; } @catch (NSException *e) { NSLog(@"[ScreenshotTools] cancelWriting exception: %@", e.reason); }
    };
    void (^safeCancelReader)(AVAssetReader *target) = ^(AVAssetReader *target) {
        if (!target) return;
        @try { [target cancelReading]; } @catch (NSException *e) { NSLog(@"[ScreenshotTools] cancelReading exception: %@", e.reason); }
    };
    CMSampleBufferRef (^safeCopyVideoSample)(void) = ^CMSampleBufferRef(void) {
        @try { return [videoOut copyNextSampleBuffer]; }
        @catch (NSException *e) { NSLog(@"[ScreenshotTools] video copyNextSampleBuffer exception: %@", e.reason); return NULL; }
    };
    CMSampleBufferRef (^safeCopyAudioSample)(void) = ^CMSampleBufferRef(void) {
        @try {
            return audioPassthrough ? [audioPassthroughOut copyNextSampleBuffer] : [audioOut copyNextSampleBuffer];
        } @catch (NSException *e) { NSLog(@"[ScreenshotTools] audio copyNextSampleBuffer exception: %@", e.reason); return NULL; }
    };
    void (^finishWriterIfReady)(void) = ^{
        dispatch_async(finishQueue, ^{
            if (attemptAborted) return;
            pendingInputs -= 1;
            if (pendingInputs > 0 || finishStarted) return;
            finishStarted = YES;
            if (writer.status != AVAssetWriterStatusWriting) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    [self failWithMessage:@"录屏套壳视频渲染失败。"];
                });
                return;
            }
            @try {
            [writer finishWritingWithCompletionHandler:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    CFTimeInterval completedAt = CACurrentMediaTime();
                    NSLog(@"[ScreenshotTools][Perf] total=%.2fs video=%.2fs audio=%.2fs readV=%.2fs workV=%.2fs readA=%.2fs workA=%.2fs inputFrames=%lu outputFrames=%lu processFPS=%.1f outputFPS=%.2f sourceFPS=%.2f audioPass=%@ output=%zux%zu",
                          completedAt - self.exportStartTime,
                          self.videoDoneTime > 0 && self.readerStartTime > 0 ? self.videoDoneTime - self.readerStartTime : -1,
                          self.audioDoneTime > 0 && self.readerStartTime > 0 ? self.audioDoneTime - self.readerStartTime : -1,
                          videoReadSeconds, videoWorkSeconds, audioReadSeconds, audioWorkSeconds,
                          (unsigned long)processedFrameCount, (unsigned long)encodedFrameCount,
                          (self.videoDoneTime > self.readerStartTime) ? processedFrameCount / (self.videoDoneTime-self.readerStartTime) : 0,
                          outputFPS, sourceFPS, audioPassthrough ? @"YES" : @"NO", outW, outH);
                    if (writer.status != AVAssetWriterStatusCompleted) {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:@"录屏套壳视频渲染失败。"];
                        return;
                    }
                    if (deferAudioToExportSession) {
                        [self finishAudioAndExport:videoOnlyURL sourceAsset:sourceAsset useBGM:useBGM];
                    } else {
                        [self saveVideoAtURL:videoOnlyURL];
                    }
                });
            }];
            } @catch (NSException *finishException) {
                NSLog(@"[ScreenshotTools] finishWriting exception: %@", finishException.reason);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled || attemptAborted) return;
                    [self failWithMessage:@"录屏套壳视频渲染失败。"];
                });
            }
        });
    };

    dispatch_queue_t videoQueue = dispatch_queue_create("com.netskao.screenshottools.recvideo", DISPATCH_QUEUE_SERIAL);
    __block BOOL videoFinished = NO;
    __block BOOL videoDraining = NO;
    __block int64_t tailEndIndex = -1;
    __block CVPixelBufferRef pendingOutputBuffer = NULL;
    __block int64_t pendingOutputIndex = -1;
    __block CFTimeInterval lastHUD = 0;
    __block CMTime firstVideoPTS = kCMTimeInvalid;
    __block CMTime lastVideoPTS = kCMTimeInvalid;
    [videoIn requestMediaDataWhenReadyOnQueue:videoQueue usingBlock:^{
        while (videoIn.isReadyForMoreMediaData && !videoFinished) {
            @autoreleasepool {

            if (self.cancelled || writerAborted) {
                videoFinished = YES;
                if (pendingOutputBuffer) { CVPixelBufferRelease(pendingOutputBuffer); pendingOutputBuffer = NULL; }
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                safeMarkFinished(videoIn);
                return;
            }
            BOOL hardFail = NO;

            // A rendered frame may still be waiting for the encoder to become ready
            // again. appendPixelBuffer: must only be called while the input reports
            // isReadyForMoreMediaData == YES; calling it while the encoder queue is
            // full returns NO with writer.status still Writing (which is exactly the
            // "writer=1 err=-" failure seen on-device).
            if (pendingOutputBuffer && pendingOutputIndex <= lastOutputFrameIndex) {
                // Frame lands inside an already-covered CFR tick: drop it.
                CVPixelBufferRelease(pendingOutputBuffer);
                pendingOutputBuffer = NULL;
            }
            if (pendingOutputBuffer) {
                if (heldOutputBuffer && pendingOutputIndex - lastOutputFrameIndex > (int64_t)(outputFPS * 2.0)) {
                    pendingOutputIndex = lastOutputFrameIndex + 1;
                }
                while (heldOutputBuffer && lastOutputFrameIndex + 1 < pendingOutputIndex) {
                    if (!videoIn.isReadyForMoreMediaData) break;
                    int64_t nextIndex = lastOutputFrameIndex + 1;
                    if (!appendLoupeFrame(heldOutputBuffer, nextIndex)) {
                        if (!videoIn.isReadyForMoreMediaData) break;
                        hardFail = YES; break;
                    }
                    lastOutputFrameIndex = nextIndex; encodedFrameCount++;
                }
                if (!hardFail && pendingOutputBuffer && (!heldOutputBuffer || lastOutputFrameIndex + 1 == pendingOutputIndex) && videoIn.isReadyForMoreMediaData) {
                    if (appendLoupeFrame(pendingOutputBuffer, pendingOutputIndex)) {
                        CVPixelBufferRetain(pendingOutputBuffer);
                        if (heldOutputBuffer) CVPixelBufferRelease(heldOutputBuffer);
                        heldOutputBuffer = pendingOutputBuffer;
                        lastOutputFrameIndex = pendingOutputIndex; encodedFrameCount++;
                        CVPixelBufferRelease(pendingOutputBuffer);
                        pendingOutputBuffer = NULL;
                    } else if (videoIn.isReadyForMoreMediaData) {
                        hardFail = YES;
                    }
                }
                if (!hardFail && pendingOutputBuffer) {
                    if (!videoIn.isReadyForMoreMediaData) break;   // encoder busy: wait for the next callback
                    continue;                                        // ready again: retry the pending frame first
                }
            }
            if (hardFail) {
                if (self.failDetail.length == 0) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                if (pendingOutputBuffer) { CVPixelBufferRelease(pendingOutputBuffer); pendingOutputBuffer = NULL; }
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                videoFinished = YES;
                attemptAborted = YES;
                writerAborted = YES;
                safeCancelReader(reader);
                safeCancelWriting();
                self.videoReader = nil;
                self.videoWriter = nil;
                self.audioReader = nil;
                NSString *detail = self.failDetail ?: @"";
                BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled) return;
                    if (retryWithBGRA) {
                        NSLog(@"[ScreenshotTools][Perf] GPU BGRA render failed (%@), retry plain BGRA", detail);
                        [self releaseFastHoleBuffer];
                        [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                    } else {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                    }
                });
                break;
            }

            // The reader gave us no more samples; pad the held frame to the end
            // duration, but only in slices while the encoder is ready.
            if (videoDraining) {
                NSUInteger guardCount = 0;
                NSUInteger guardLimit = (NSUInteger)(outputFPS * 2);
                while (lastOutputFrameIndex < tailEndIndex && guardCount++ < guardLimit) {
                    if (!videoIn.isReadyForMoreMediaData) break;
                    int64_t nextIndex = lastOutputFrameIndex + 1;
                    if (!appendLoupeFrame(heldOutputBuffer, nextIndex)) {
                        if (!videoIn.isReadyForMoreMediaData) break;
                        hardFail = YES; break;
                    }
                    lastOutputFrameIndex = nextIndex; encodedFrameCount++;
                }
                if (hardFail) {
                    if (self.failDetail.length == 0) self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                    if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                    videoFinished = YES;
                    attemptAborted = YES;
                    writerAborted = YES;
                    safeCancelReader(reader);
                    safeCancelWriting();
                    self.videoReader = nil; self.videoWriter = nil; self.audioReader = nil;
                    NSString *detail = self.failDetail ?: @"";
                    BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self.cancelled) return;
                        if (retryWithBGRA) {
                            [self releaseFastHoleBuffer];
                            [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                        } else {
                            [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                            [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                        }
                    });
                    break;
                }
                if (lastOutputFrameIndex < tailEndIndex && guardCount < guardLimit) break; // encoder busy: resume on next callback
                if (heldOutputBuffer) { CVPixelBufferRelease(heldOutputBuffer); heldOutputBuffer = NULL; }
                self.videoDoneTime = CACurrentMediaTime();
                videoFinished = YES;
                safeMarkFinished(videoIn);
                finishWriterIfReady();
                break;
            }

            CFTimeInterval videoReadStart = CACurrentMediaTime();
            CMSampleBufferRef sample = safeCopyVideoSample();
            videoReadSeconds += CACurrentMediaTime() - videoReadStart;
            if (!sample) {
                CMTime assetDuration = sourceAsset.duration;
                double seconds = CMTimeGetSeconds(assetDuration);
                int64_t endIndex = isfinite(seconds) && seconds > 0 ? (int64_t)ceil(seconds * outputFPS) - 1 : lastOutputFrameIndex;
                if (endIndex < lastOutputFrameIndex) endIndex = lastOutputFrameIndex;
                tailEndIndex = endIndex;
                videoDraining = YES;
                continue;
            }
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
            if (!CMTIME_IS_VALID(pts)) pts = processedFrameCount == 0 ? kCMTimeZero : CMTimeAdd(lastVideoPTS, sourceVideo.minFrameDuration);
            if (!CMTIME_IS_VALID(firstVideoPTS)) firstVideoPTS = pts;
            pts = CMTimeSubtract(pts, firstVideoPTS);
            if (CMTIME_IS_VALID(lastVideoPTS) && CMTimeCompare(pts,lastVideoPTS) <= 0) {
                CMTime step = sourceVideo.minFrameDuration;
                if (!CMTIME_IS_VALID(step) || CMTimeGetSeconds(step) <= 0) step = CMTimeMake(1, expectedFPS);
                pts = CMTimeAdd(lastVideoPTS, step);
            }
            lastVideoPTS = pts;
            double ptsSeconds = CMTimeGetSeconds(pts);
            CFTimeInterval videoWorkStart = CACurrentMediaTime();
            CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sample);
            CVPixelBufferRef outputBuffer = NULL;
            BOOL rendered = NO;
            int64_t targetIndex = 0;
            if (pixelBuffer && adaptor.pixelBufferPool) {
                if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool, &outputBuffer) == kCVReturnSuccess && outputBuffer) {
                    CGRect canvas = CGRectMake(0, 0, outW, outH);
                    CIImage *source = [CIImage imageWithCVPixelBuffer:pixelBuffer options:@{kCIImageColorSpace: (__bridge id)colorSpace}];
                    CGRect extent = source.extent;
                    if (extent.size.width > 0 && extent.size.height > 0) {
                        CGFloat sw = extent.size.width, sh = extent.size.height;
                        CGFloat scaleX = holeW / sw, scaleY = holeH / sh;
                        CIImage *normalized = (extent.origin.x == 0 && extent.origin.y == 0)
                            ? source
                            : [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
                        if (watermarkImage && !watermarkAfterFrame) {
                            CIImage *combined = STWatermarkCompositeCIImage(normalized, watermarkImage);
                            if (combined) normalized = combined;
                        }
                        CIImage *render = nil;
                        if (rectangular) {
                            CIImage *scaled = [normalized imageByApplyingTransform:CGAffineTransformMakeScale(scaleX, scaleY)];
                            if (scaled) {
                                CIImage *placed = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(holeX, holeCIY)];
                                render = [shellImage imageByCompositingOverImage:[placed imageByCroppingToRect:canvas]];
                            }
                        } else {
                            CIFilter *warp = [CIFilter filterWithName:@"CIPerspectiveTransform"];
                            [warp setValue:normalized forKey:kCIInputImageKey];
                            NSArray<NSString *> *keys = @[@"inputTopLeft", @"inputTopRight", @"inputBottomRight", @"inputBottomLeft"];
                            for (int i = 0; i < 4; i++) {
                                CGFloat x = quadCopy.p[i].x * scale;
                                CGFloat y = (shellH - quadCopy.p[i].y) * scale;
                                [warp setValue:[CIVector vectorWithX:x Y:y] forKey:keys[i]];
                            }
                            CIImage *background = warp.outputImage;
                            if (background) render = [shellImage imageByCompositingOverImage:[background imageByCroppingToRect:canvas]];
                        }
                        if (render && watermarkImage && watermarkAfterFrame) {
                            CIImage *combined = STWatermarkCompositeCIImage(render, watermarkImage);
                            if (combined) render = combined;
                        }
                        if (render) {
                            [ciContext render:render toCVPixelBuffer:outputBuffer bounds:canvas colorSpace:colorSpace];
                            double sec = CMTimeGetSeconds(pts);
                            targetIndex = isfinite(sec) && sec > 0 ? (int64_t)llround(sec * outputFPS) : 0;
                            if (targetIndex < 0) targetIndex = 0;
                            rendered = YES;
                        }
                    }
                }
            }
            CFRelease(sample);
            videoWorkSeconds += CACurrentMediaTime() - videoWorkStart;
            if (!rendered) {
                if (outputBuffer) CVPixelBufferRelease(outputBuffer);
                self.failDetail = [NSString stringWithFormat:@"writer=%@ err=%@", @(writer.status), writer.error.localizedDescription ?: @"-"];
                videoFinished = YES;
                attemptAborted = YES;
                writerAborted = YES;
                safeCancelReader(reader);
                safeCancelWriting();
                self.videoReader = nil; self.videoWriter = nil; self.audioReader = nil;
                NSString *detail = self.failDetail ?: @"";
                BOOL retryWithBGRA = !forceBGRA && !self.cancelled;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.cancelled) return;
                    if (retryWithBGRA) {
                        [self releaseFastHoleBuffer];
                        [self exportAsset:sourceAsset useBGM:useBGM forceBGRA:YES];
                    } else {
                        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                        [self failWithMessage:detail.length ? [NSString stringWithFormat:@"录屏套壳渲染失败（%@）", detail] : @"录屏套壳渲染失败。"];
                    }
                });
                break;
            }
            // Hand the buffer to the state machine at the top of the loop; it will
            // be appended once videoIn reports ready again.
            pendingOutputBuffer = outputBuffer;
            pendingOutputIndex = targetIndex;
            processedFrameCount++;
            CFTimeInterval now = CACurrentMediaTime();
            if (now - lastHUD > 0.1) {
                lastHUD = now;
                float progress = (float)MIN(1.0, ptsSeconds / duration) * 0.96f;
                dispatch_async(dispatch_get_main_queue(), ^{ STUpdateHUD(progress); });
            }
        
            }
        }
    }];
    if (hasAudio && audioIn && (audioOut || audioPassthroughOut)) {
        dispatch_queue_t audioQueue = dispatch_queue_create("com.netskao.screenshottools.recaudio", DISPATCH_QUEUE_SERIAL);
        __block BOOL audioFinished = NO;
        [audioIn requestMediaDataWhenReadyOnQueue:audioQueue usingBlock:^{
            while (audioIn.isReadyForMoreMediaData && !audioFinished) {
                if (self.cancelled || attemptAborted || writerAborted) { audioFinished = YES; safeMarkFinished(audioIn); return; }
                CFTimeInterval audioReadStart = CACurrentMediaTime();
                CMSampleBufferRef sample = safeCopyAudioSample();
                audioReadSeconds += CACurrentMediaTime() - audioReadStart;
                if (!sample) {
                    audioFinished = YES;
                    self.audioDoneTime = CACurrentMediaTime();
                    safeMarkFinished(audioIn);
                    finishWriterIfReady();
                    break;
                }
                CFTimeInterval audioWorkStart = CACurrentMediaTime();
                BOOL ok = appendLoupeAudio(sample);
                CFRelease(sample);
                audioWorkSeconds += CACurrentMediaTime() - audioWorkStart;
                if (!ok) {
                    audioFinished = YES;
                    safeMarkFinished(audioIn);
                    finishWriterIfReady();
                    break;
                }
            }
        }];
    }
    // colorSpace is retained by the block usage above; release after copy in block? keep alive via static leak-safe
    // (tiny one-off color space; harmless to leak per export)
}

- (void)finishAudioAndExport:(NSURL *)videoOnlyURL sourceAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    @try {
        [self st_finishAudioAndExport:videoOnlyURL sourceAsset:sourceAsset useBGM:useBGM];
    } @catch (NSException *e) {
        NSLog(@"[ScreenshotTools] audio export exception: %@ %@", e.name, e.reason);
        [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
        [self failWithMessage:@"录屏套壳音频合成失败，请重试。"];
    }
}

- (void)st_finishAudioAndExport:(NSURL *)videoOnlyURL sourceAsset:(AVAsset *)sourceAsset useBGM:(BOOL)useBGM {
    if (self.cancelled) return;
    AVURLAsset *videoAsset = [AVURLAsset URLAssetWithURL:videoOnlyURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *videoTrackSrc = [[videoAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!videoTrackSrc) { [self failWithMessage:@"录屏套壳视频生成失败。"]; return; }
    NSURL *bgmURL = self.chosenBGMURL ?: STBGMFileURL();
    AVURLAsset *bgmAsset = (useBGM && bgmURL) ? [AVURLAsset URLAssetWithURL:bgmURL options:nil] : nil;
    AVAssetTrack *bgmAudio = [[bgmAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    BOOL bgmActive = (useBGM && bgmAudio && CMTimeGetSeconds(bgmAsset.duration) > 0.05);
    BOOL keepOriginal = !bgmActive || !STFlag(ST_REC_BGM_MUTE_KEY, NO);
    AVAssetTrack *sourceAudio = [[sourceAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!bgmActive && !sourceAudio) {
        // No audio at all: the rendered video is final.
        [self saveVideoAtURL:videoOnlyURL];
        return;
    }
    NSError *error = nil;
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *vTrack = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![vTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, videoAsset.duration) ofTrack:videoTrackSrc atTime:kCMTimeZero error:&error]) {
        [self failWithMessage:@"无法合成录屏套壳视频。"];
        return;
    }
    NSInteger audioTracks = 0;
    if (keepOriginal && sourceAudio) {
        AVMutableCompositionTrack *aTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        if ([aTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, sourceAsset.duration) ofTrack:sourceAudio atTime:kCMTimeZero error:&error]) audioTracks++;
    }
    if (bgmActive) {
        AVMutableCompositionTrack *bTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        CMTime total = composition.duration, cursor = kCMTimeZero;
        while (CMTimeCompare(cursor, total) < 0) {
            CMTime remaining = CMTimeSubtract(total, cursor);
            CMTime segment = CMTimeMinimum(bgmAsset.duration, remaining);
            if (CMTimeGetSeconds(segment) <= 0.02) break;
            if ([bTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, segment) ofTrack:bgmAudio atTime:cursor error:&error]) audioTracks++;
            cursor = CMTimeAdd(cursor, segment);
        }
    }
    NSMutableArray<AVAudioMixInputParameters *> *mixParams = [NSMutableArray array];
    for (AVCompositionTrack *track in composition.tracks) {
        if (![track.mediaType isEqualToString:AVMediaTypeAudio]) continue;
        AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
        [params setVolume:1.0f atTime:kCMTimeZero];
        [mixParams addObject:params];
    }
    AVMutableAudioMix *audioMix = nil;
    if (mixParams.count > 1) {
        audioMix = [AVMutableAudioMix audioMix];
        audioMix.inputParameters = mixParams;
    }
    NSString *finalPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STRecFrame_%@.mp4", NSUUID.UUID.UUIDString]];
    NSURL *finalURL = [NSURL fileURLWithPath:finalPath];
    [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
    self.tempFinalURL = finalURL;
    // 只有需要真正混音（多条音轨）才重新编码；单音轨（仅原声或仅 BGM）直接 passthrough，避免视频被二次压缩。
    NSString *preset = (audioMix || audioTracks > 1) ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough;
    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition presetName:preset];
    if (!exportSession) { [self failWithMessage:@"无法创建录屏套壳导出任务。"]; return; }
    exportSession.outputURL = finalURL;
    exportSession.outputFileType = AVFileTypeMPEG4;
    exportSession.shouldOptimizeForNetworkUse = NO;
    if (audioMix) exportSession.audioMix = audioMix;
    self.exportSession = exportSession;
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *timer) {
        float base = self.noFrameBGMOnly ? 0.05f : 0.72f;
        STUpdateHUD(base + (float)exportSession.progress * (1.0f - base));
    }];
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                if (self.cancelled) return;
                [self.progressTimer invalidate];
                self.progressTimer = nil;
                // 仅 BGM 模式传入的是原始录屏文件，不能删；临时副本（在 tmp 目录）才删。
                BOOL isTempCopy = [videoOnlyURL.path hasPrefix:NSTemporaryDirectory()];
                if (!self.noFrameBGMOnly || isTempCopy) [[NSFileManager defaultManager] removeItemAtURL:videoOnlyURL error:nil];
                if (exportSession.status == AVAssetExportSessionStatusCompleted) {
                    STUpdateHUD(1.0f);
                    [self saveVideoAtURL:finalURL];
                } else {
                    [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
                    [self failWithMessage:[NSString stringWithFormat:@"录屏套壳导出失败（%ld）。", (long)exportSession.status]];
                }
            } @catch (NSException *e) {
                NSLog(@"[ScreenshotTools] export completion exception: %@", e.reason);
                [self failWithMessage:@"录屏套壳导出失败，请重试。"];
            }
        });
    }];
}
@end

void STStartRecordingFrameMonitor(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenCapturedDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        [STRecordManager.shared captureChanged];
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        [STRecordManager.shared captureChanged];
    });
}
