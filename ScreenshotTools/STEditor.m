#import "STEditor.h"
#import "STShared.h"
#import "STFrame.h"
#import "STIMKBridge.h"
#import <Photos/Photos.h>

static UIImage *STEditorNormalizeImage(UIImage *image) {
    if (!image.CGImage) return nil;
    CGFloat w = CGImageGetWidth(image.CGImage), h = CGImageGetHeight(image.CGImage);
    if (w <= 0 || h <= 0) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1; fmt.opaque = YES;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor blackColor] setFill];
        CGContextFillRect(ctx.CGContext, CGRectMake(0, 0, w, h));
        [image drawInRect:CGRectMake(0, 0, w, h)];
    }];
}

@interface STEditorViewController ()
@property(nonatomic,strong) UIImage *originalImage;
@property(nonatomic,copy) void (^completion)(void);
@property(nonatomic,strong) UIViewController *editorController;
- (void)editorFinishedWithImage:(UIImage *)image;
@property(nonatomic,strong) UIButton *frameButton;
@property(nonatomic,assign) BOOL frameOn;
@property(nonatomic,assign) BOOL finished;
@end

@implementation STEditorViewController
- (instancetype)initWithImage:(UIImage *)image completion:(void (^)(void))completion {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _originalImage = STEditorNormalizeImage(image);
        _completion = [completion copy];
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    __weak typeof(self) weakSelf = self;
    self.editorController = [STIMKBridge makeEditorWithImage:self.originalImage
        onFinish:^(UIImage *editedImage) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf editorFinishedWithImage:editedImage]; });
        }
        onCancel:^{
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf finishEditor]; });
        }];
    [self addChildViewController:self.editorController];
    self.editorController.view.frame = self.view.bounds;
    self.editorController.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.editorController.view];
    [self.editorController didMoveToParentViewController:self];

    self.frameButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.frameButton addTarget:self action:@selector(framePressed) forControlEvents:UIControlEventTouchUpInside];
    self.frameButton.layer.shadowColor = UIColor.blackColor.CGColor;
    self.frameButton.layer.shadowOpacity = 0.18;
    self.frameButton.layer.shadowRadius = 6;
    self.frameButton.layer.shadowOffset = CGSizeMake(0, 2);
    [self.view addSubview:self.frameButton];
    [self refreshFrameButton];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat size = 52;
    self.frameButton.frame = CGRectMake(self.view.bounds.size.width - size - 12,
                                        self.view.bounds.size.height - safeBottom - 92 - size,
                                        size, size);
}
- (void)refreshFrameButton {
    UIButtonConfiguration *style = [UIButtonConfiguration filledButtonConfiguration];
    style.image = [UIImage systemImageNamed:self.frameOn ? @"checkmark" : @"iphone"];
    style.title = self.frameOn ? @"已套壳" : @"套壳";
    style.imagePlacement = NSDirectionalRectEdgeTop;
    style.imagePadding = 0;
    style.contentInsets = NSDirectionalEdgeInsetsMake(5, 4, 4, 4);
    style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    style.baseForegroundColor = UIColor.whiteColor;
    style.baseBackgroundColor = self.frameOn ? UIColor.systemGreenColor : UIColor.systemBlueColor;
    style.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:9 weight:UIFontWeightBold];
        return d;
    };
    self.frameButton.configuration = style;
}
- (void)framePressed {
    if (!self.frameOn) {
        STActiveFrame *active = [STActiveFrame openWithError:NULL];
        if (!active) {
            [self showAlertTitle:@"套壳" message:@"请先在 设置 → 截图工具 → 套壳选择 中选用素材。"];
            return;
        }
    }
    self.frameOn = !self.frameOn;
    [self refreshFrameButton];
}
- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)finishEditor {
    if (self.finished) return;
    self.finished = YES;
    void (^done)(void) = ^{
        if (self.completion) {
            void (^callback)(void) = self.completion;
            self.completion = nil;
            callback();
        }
    };
    if (self.presentingViewController) [self dismissViewControllerAnimated:YES completion:done];
    else done();
}
#pragma mark - Editor result
- (void)editorFinishedWithImage:(UIImage *)image {
    UIImage *output = image ?: self.originalImage;
    if (self.frameOn) {
        STActiveFrame *active = [STActiveFrame openWithError:NULL];
        UIImage *framed = nil;
        if (active && active.kind == STFrameCustom) framed = [active applyOnce:output];
        else if (active && active.kind == STFrameBuiltin) framed = STApplyBuiltinDeviceFrame(output);
        if (!framed) {
            [self showAlertTitle:@"套壳失败" message:@"当前套壳素材无法合成，将保存未套壳图片。"];
        } else {
            output = framed;
        }
    }
    [self saveImage:output];
}
#pragma mark - Save
- (void)saveImage:(UIImage *)image {
    NSData *png = image ? UIImagePNGRepresentation(image) : nil;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"STEdit_%@.png", NSUUID.UUID.UUIDString]];
    if (!png.length || ![png writeToFile:path atomically:YES]) {
        [self showAlertTitle:@"保存失败" message:@"无法生成图片文件。"];
        return;
    }
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    __weak typeof(self) weakSelf = self;
    void (^performSave)(void) = ^{
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:fileURL];
        } completionHandler:^(BOOL success, NSError *error) {
            [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!success) { [weakSelf showAlertTitle:@"保存失败" message:@"写入相册失败，请重试。"]; return; }
                [weakSelf promptDeleteOriginal];
            });
        }];
    };
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        performSave();
    } else if (status == PHAuthorizationStatusNotDetermined &&
               [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) performSave();
                else [weakSelf showAlertTitle:@"无法保存" message:@"没有照片写入权限。"];
            });
        }];
    } else {
        [self showAlertTitle:@"无法保存" message:@"没有照片写入权限。"];
    }
}
- (void)promptDeleteOriginal {
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"图片已保存" message:@"是否删除原图？" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留原图" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [weakSelf finishEditor];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除原图" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf deleteOriginalScreenshotWithCompletion:^(BOOL ok, NSString *message) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) { [weakSelf finishEditor]; return; }
                UIAlertController *fail = [UIAlertController alertControllerWithTitle:@"无法删除原图" message:message preferredStyle:UIAlertControllerStyleAlert];
                [fail addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [weakSelf finishEditor]; }]];
                [weakSelf presentViewController:fail animated:YES completion:nil];
            });
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)deleteOriginalScreenshotWithCompletion:(void (^)(BOOL ok, NSString *message))completion {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusNotDetermined &&
        [[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"] length]) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus chosen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (chosen == PHAuthorizationStatusAuthorized || chosen == PHAuthorizationStatusLimited) [self deleteOriginalScreenshotWithCompletion:completion];
                else completion(NO, @"需要相册读写权限，当前未授权，原图仍保留。");
            });
        }];
        return;
    }
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        completion(NO, @"需要相册读写权限，当前未授权，原图仍保留。");
        return;
    }
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeImage options:options];
    PHAsset *target = nil;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-600];
    for (PHAsset *asset in result) {
        if (asset.creationDate && [asset.creationDate compare:cutoff] == NSOrderedAscending) break;
        if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoScreenshot) { target = asset; break; }
    }
    if (!target) { completion(NO, @"没有找到最近的系统截图。"); return; }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest deleteAssets:@[target]];
    } completionHandler:^(BOOL success, NSError *error) {
        completion(success, success ? @"" : @"删除请求失败，原图仍保留。");
    }];
}
@end

static UIWindow *gEditorWindow;
static STEditorViewController *gEditorVC;

static void STIncludeInSnapshotRecursive(UIView *view) {
    static NSString *const key = @"disableUpdateMask";
    SEL selector = NSSelectorFromString(key);
    if (view.layer && [view.layer respondsToSelector:selector]) {
        @try { [view.layer setValue:@0 forKey:key]; } @catch (__unused NSException *e) {}
    }
    for (UIView *sub in view.subviews) STIncludeInSnapshotRecursive(sub);
}

static UIWindowScene *STEditorPersistentScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *scene = (UIWindowScene *)candidate;
        if (scene.screen != UIScreen.mainScreen || scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (!fallback) fallback = scene;
        for (UIWindow *w in scene.windows) {
            NSString *cls = w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"";
            if ([cls containsString:@"Screenshot"]) continue;
            if (!w.hidden) return scene;
        }
    }
    return fallback;
}

void STShowEditorInWindowWithScene(UIImage *image, UIWindowScene *scene) {
    if (!image) return;
    if (!scene) scene = STEditorPersistentScene();
    gEditorWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    gEditorWindow.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    gEditorWindow.windowLevel = UIWindowLevelAlert + 9000;
    gEditorWindow.backgroundColor = UIColor.blackColor;
    gEditorVC = [[STEditorViewController alloc] initWithImage:image completion:^{
        UIWindow *closing = gEditorWindow;
        [UIView animateWithDuration:0.18 animations:^{ closing.alpha = 0; } completion:^(BOOL finished) {
            closing.hidden = YES;
            if (gEditorWindow == closing) { gEditorWindow = nil; gEditorVC = nil; }
            STPost(ST_EDIT_CLOSED);
            STPost(ST_SHOW);
        }];
    }];
    gEditorWindow.rootViewController = gEditorVC;
    gEditorWindow.alpha = 0;
    [gEditorWindow makeKeyAndVisible];
    STIncludeInSnapshotRecursive(gEditorWindow);
    [UIView animateWithDuration:0.2 animations:^{ gEditorWindow.alpha = 1; }];
}

void STShowEditorInWindow(UIImage *image) {
    STShowEditorInWindowWithScene(image, nil);
}
