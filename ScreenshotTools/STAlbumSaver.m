#import "STAlbumSaver.h"
#import "STShared.h"

static NSString *const kSTAlbumSaverTitle = @"截屏工具";

static NSString *STAlbumNextFileName(NSString *prefix, NSString *ext) {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    NSString *key = [@"STAlbumCounter." stringByAppendingString:prefix];
    NSNumber *stored = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, ST_DOMAIN));
    NSUInteger next = [stored isKindOfClass:NSNumber.class] ? (NSUInteger)stored.unsignedIntegerValue + 1 : 1;
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)@(next), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    return [NSString stringWithFormat:@"%@-%lu.%@", prefix, (unsigned long)next, ext];
}

static PHAssetCollection *STAlbumFind(void) {
    @try {
        PHFetchOptions *options = [PHFetchOptions new];
        options.predicate = [NSPredicate predicateWithFormat:@"title == %@", kSTAlbumSaverTitle];
        PHFetchResult<PHAssetCollection *> *result = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum subtype:PHAssetCollectionSubtypeAny options:options];
        for (PHAssetCollection *album in result) if (album.localIdentifier.length) return album;
    } @catch (__unused NSException *e) {}
    return nil;
}

static void STAlbumPerformSave(NSURL *fileURL, NSString *filename, PHAssetResourceType type, PHAssetCollection * _Nullable album, void (^completion)(BOOL, NSError *)) {
    @try {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAsset];
            PHAssetResourceCreationOptions *options = [PHAssetResourceCreationOptions new];
            options.originalFilename = filename;
            [request addResourceWithType:type fileURL:fileURL options:options];
            PHObjectPlaceholder *placeholder = request.placeholderForCreatedAsset;
            if (album && placeholder) {
                PHAssetCollectionChangeRequest *albumChange = [PHAssetCollectionChangeRequest changeRequestForAssetCollection:album];
                [albumChange addAssets:@[placeholder]];
            }
        } completionHandler:^(BOOL success, NSError *error) {
            completion(success, error);
        }];
    } @catch (NSException *e) {
        completion(NO, [NSError errorWithDomain:@"ScreenshotTools" code:1 userInfo:@{NSLocalizedDescriptionKey: e.reason ?: @"save failed"}]);
    }
}

static void STAlbumSaveFile(NSURL *fileURL, NSString *filename, PHAssetResourceType type, void (^completion)(BOOL, NSError *)) {
    PHAssetCollection *album = STAlbumFind();
    if (album) { STAlbumPerformSave(fileURL, filename, type, album, completion); return; }
    @try {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetCollectionChangeRequest creationRequestForAssetCollectionWithTitle:kSTAlbumSaverTitle];
        } completionHandler:^(BOOL success, NSError *error) {
            PHAssetCollection *created = STAlbumFind();
            if (created) STAlbumPerformSave(fileURL, filename, type, created, completion);
            else STAlbumPerformSave(fileURL, filename, type, nil, completion);
        }];
    } @catch (NSException *e) {
        STAlbumPerformSave(fileURL, filename, type, nil, completion);
    }
}

void STSaveImageToAlbum(UIImage *image, NSString *prefix, void (^completion)(BOOL, NSError *)) {
    if (!image) { if (completion) completion(NO, nil); return; }
    NSString *filename = STAlbumNextFileName(prefix, @"png");
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:filename];
    NSData *data = UIImagePNGRepresentation(image) ?: UIImageJPEGRepresentation(image, 0.95);
    if (!data.length || ![data writeToFile:tmp atomically:YES]) { if (completion) completion(NO, nil); return; }
    NSURL *url = [NSURL fileURLWithPath:tmp];
    STAlbumSaveFile(url, filename, PHAssetResourceTypePhoto, ^(BOOL success, NSError *error) {
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        if (completion) completion(success, error);
    });
}

void STSaveVideoToAlbum(NSURL *fileURL, NSString *prefix, void (^completion)(BOOL, NSError *)) {
    if (!fileURL || ![[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) { if (completion) completion(NO, nil); return; }
    NSString *filename = STAlbumNextFileName(prefix, @"mp4");
    STAlbumSaveFile(fileURL, filename, PHAssetResourceTypeVideo, completion);
}
