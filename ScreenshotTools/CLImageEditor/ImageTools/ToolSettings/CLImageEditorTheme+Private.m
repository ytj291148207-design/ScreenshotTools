//
//  CLImageEditorTheme+Private.m
//
//  Created by sho yakushiji on 2013/12/07.
//  Copyright (c) 2013年 CALACULU. All rights reserved.
//

#import "CLImageEditorTheme+Private.h"
#import <dlfcn.h>

#import "CLImageEditor.h"
#import "UIImage+Utility.h"

@implementation CLImageEditorTheme (Private)

#pragma mark- instance methods

- (NSBundle*)bundle
{
    static NSBundle *cachedBundle;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        [candidates addObject:@"/var/jb/Library/Application Support/STEditorBundle/CLImageEditor.bundle"];
        Dl_info info;
        if (dladdr((__bridge void *)[CLImageEditorTheme class], &info) && info.dli_fname) {
            NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
            NSString *current = dylibPath.stringByDeletingLastPathComponent;
            for (int i = 0; i < 5; i++) {
                NSString *candidate = [current stringByAppendingPathComponent:@"Library/Application Support/STEditorBundle/CLImageEditor.bundle"];
                [candidates addObject:candidate];
                current = current.stringByDeletingLastPathComponent;
            }
        }
        NSString *mainPath = [[NSBundle mainBundle] pathForResource:self.bundleName ofType:@"bundle"];
        if (mainPath) [candidates addObject:mainPath];
        for (NSString *candidate in candidates) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                cachedBundle = [NSBundle bundleWithPath:candidate];
                if (cachedBundle) break;
            }
        }
        if (!cachedBundle) {
            NSString *path = [[NSBundle bundleForClass:self.class] pathForResource:self.bundleName ofType:@"bundle"];
            if (path) cachedBundle = [NSBundle bundleWithPath:path];
        }
    });
    return cachedBundle;
}

#pragma mark- class methods

+ (NSString*)bundleName
{
    return self.theme.bundleName;
}

+ (NSBundle*)bundle
{
    return self.theme.bundle;
}

+ (UIImage*)imageNamed:(Class)path image:(NSString*)image
{
    CLImageEditorTheme *theme = [CLImageEditorTheme theme];
    NSBundle *bundle = self.bundle;
    UIImage *result = nil;
    if (bundle) {
        NSString *imagePath = [bundle.bundlePath stringByAppendingString:[NSString stringWithFormat:@"/%@/%@/%@", path, theme.toolIconColor, image]];
        result = [UIImage fastImageWithContentsOfFile:imagePath];
    }
    if (!result) {
        static UIImage *placeholder;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
            fmt.scale = 1;
            UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(1, 1) format:fmt];
            placeholder = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {}];
        });
        result = placeholder;
    }
    return result;
}

+ (NSString*)localizedString:(NSString*)key withDefault:defaultValue
{
    NSString *str = NSLocalizedString(key, @"");
    if(str && ![str isEqualToString:key]){ return str; }
    NSBundle *bundle = [CLImageEditorTheme bundle];
    if(bundle){
        str = [bundle localizedStringForKey:key value:(defaultValue ?: @"") table:nil];
        if(str) return str;
    }
    return defaultValue ?: @"";
}

#pragma mark color settings

+ (UIColor*)backgroundColor
{
    return self.theme.backgroundColor;
}

+ (UIColor*)toolbarColor
{
    return self.theme.toolbarColor;
}

+ (UIColor*)toolbarTextColor
{
    return self.theme.toolbarTextColor;
}

+ (UIColor*)toolbarSelectedButtonColor
{
    return self.theme.toolbarSelectedButtonColor;
}

#pragma mark font settings

+ (UIFont*)toolbarTextFont
{
    return self.theme.toolbarTextFont;
}

#pragma mark UI components

+ (UIActivityIndicatorView*)indicatorView
{
    if([self.theme.delegate respondsToSelector:@selector(imageEditorThemeActivityIndicatorView)]){
        return [self.theme.delegate imageEditorThemeActivityIndicatorView];
    }
    
    // default indicator view
    UIActivityIndicatorView *indicatorView = [[UIActivityIndicatorView alloc] initWithFrame:CGRectMake(0, 0, 80, 80)];
    indicatorView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
    indicatorView.layer.cornerRadius = 5;
    indicatorView.activityIndicatorViewStyle = UIActivityIndicatorViewStyleWhiteLarge;
    
    return indicatorView;
}

+ (CLToolbarMenuItem*)menuItemWithFrame:(CGRect)frame target:(id)target action:(SEL)action toolInfo:(CLImageToolInfo*)toolInfo;
{
    return [[CLToolbarMenuItem alloc] initWithFrame:frame target:target action:action toolInfo:toolInfo];
}

@end
