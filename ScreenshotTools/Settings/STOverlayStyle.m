#import "STOverlayStyle.h"
#import "../STShared.h"
#import "../STIcons.h"

@interface STAnimationSettingsController : UITableViewController
@end

@implementation STAnimationSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键动画";
    self.tableView.rowHeight = 52;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 1; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return 4; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSInteger style = path.row;
    cell.textLabel.text = STOverlayAnimationStyleTitle(style);
    cell.accessoryType = STOverlayAnimationStyleValue() == style ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    CFPreferencesSetAppValue(ST_OVERLAY_ANIM_KEY, (__bridge CFPropertyListRef)@((NSInteger)path.row), ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [table reloadData];
}
@end

@interface STOverlayStyleController () <UIColorPickerViewControllerDelegate>
@property(nonatomic) NSInteger colorTarget; // 0 = 背景颜色, 1 = 文字颜色
@end

@implementation STOverlayStyleController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键位置与背景";
    self.tableView.rowHeight = 54;
}
- (void)saveFloat:(CGFloat)value forKey:(CFStringRef)key {
    NSNumber *number = @(value);
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)number, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 3; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return 5;
    return 1;
}
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UISlider *)sliderMin:(CGFloat)min max:(CGFloat)max value:(CGFloat)value tag:(NSInteger)tag {
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 130, 32)];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    slider.tag = tag;
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    return slider;
}
- (UIView *)sliderBox:(UISlider *)slider {
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 32)];
    [box addSubview:slider];
    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(134, 0, 46, 32)];
    value.tag = 900;
    value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    value.textColor = UIColor.secondaryLabelColor;
    value.textAlignment = NSTextAlignmentRight;
    value.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
    [box addSubview:value];
    return box;
}
- (NSString *)hexDescriptionForKey:(CFStringRef)key {
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(key, ST_DOMAIN));
    if ([stored isKindOfClass:NSString.class] && [stored length] == 6) return [@"自定义 #" stringByAppendingString:[(NSString *)stored uppercaseString]];
    return @"系统默认";
}
- (void)saveHexColor:(UIColor *)color forKey:(CFStringRef)key {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return;
    NSString *hex = [NSString stringWithFormat:@"%02X%02X%02X", (int)round(r * 255), (int)round(g * 255), (int)round(b * 255)];
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)hex, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.tableView reloadData];
}
- (void)sliderChanged:(UISlider *)slider {
    switch (slider.tag) {
        case 0: [self saveFloat:slider.value forKey:ST_OVERLAY_X_KEY]; break;
        case 1: [self saveFloat:slider.value forKey:ST_OVERLAY_Y_KEY]; break;
        case 2: [self saveFloat:slider.value forKey:ST_OVERLAY_SCALE_KEY]; break;
        case 3: [self saveFloat:slider.value forKey:ST_OVERLAY_ALPHA_KEY]; break;
        default: [self saveFloat:slider.value forKey:ST_OVERLAY_TEXT_SCALE_KEY]; break;
    }
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel) valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if (path.section == 0) {
        UISlider *slider = nil;
        if (path.row == 0) {
            content.text = @"水平位置";
            content.image = STSettingIconNamed(@"moveh", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            content.secondaryText = @"从左到右";
            slider = [self sliderMin:0 max:1 value:STFloatValue(ST_OVERLAY_X_KEY, 0.42) tag:0];
        } else if (path.row == 1) {
            content.text = @"垂直位置";
            content.image = STSettingIconNamed(@"movev", 26.0);
            content.imageProperties.tintColor = UIColor.systemIndigoColor;
            content.secondaryText = @"从底部到顶部";
            slider = [self sliderMin:0 max:1 value:STFloatValue(ST_OVERLAY_Y_KEY, 0.0) tag:1];
        } else {
            content.text = @"按键大小";
            content.image = STSettingIconNamed(@"tuning", 26.0);
            content.imageProperties.tintColor = UIColor.systemPurpleColor;
            content.secondaryText = @"75% – 140%";
            slider = [self sliderMin:0.75 max:1.40 value:STOverlayButtonScale() tag:2];
        }
        cell.contentConfiguration = content;
        cell.accessoryView = [self sliderBox:slider];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.section == 1) {
        if (path.row == 0) {
            content.text = @"背景透明度";
            content.image = STSettingIconNamed(@"circle", 26.0);
            content.imageProperties.tintColor = UIColor.systemTealColor;
            content.secondaryText = @"对自定义颜色和默认背景都生效";
            UISlider *slider = [self sliderMin:0.05 max:1.0 value:STFloatValue(ST_OVERLAY_ALPHA_KEY, 0.84) tag:3];
            cell.contentConfiguration = content;
            cell.accessoryView = [self sliderBox:slider];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (path.row == 1) {
            content.text = @"背景颜色";
            content.image = STSettingIconNamed(@"palette", 26.0);
            content.imageProperties.tintColor = UIColor.systemPinkColor;
            content.secondaryText = [self hexDescriptionForKey:ST_OVERLAY_BG_KEY];
        } else if (path.row == 2) {
            content.text = @"文字颜色";
            content.image = STSettingIconNamed(@"palette", 26.0);
            content.imageProperties.tintColor = UIColor.systemOrangeColor;
            content.secondaryText = [self hexDescriptionForKey:ST_OVERLAY_TEXT_COLOR_KEY];
        } else if (path.row == 3) {
            content.text = @"文字大小";
            content.image = STSettingIconNamed(@"text", 26.0);
            content.imageProperties.tintColor = UIColor.systemBlueColor;
            content.secondaryText = @"75% – 140%";
            UISlider *slider = [self sliderMin:0.75 max:1.40 value:STOverlayButtonTextScale() tag:4];
            cell.contentConfiguration = content;
            cell.accessoryView = [self sliderBox:slider];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        } else {
            content.text = @"按键动画";
            content.image = STSettingIconNamed(@"progress", 26.0);
            content.imageProperties.tintColor = UIColor.systemPurpleColor;
            content.secondaryText = STOverlayAnimationStyleTitle(STOverlayAnimationStyleValue());
        }
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    content.text = @"恢复默认外观";
    content.image = STSettingIconNamed(@"reset", 26.0);
    content.imageProperties.tintColor = UIColor.systemRedColor;
    content.textProperties.color = UIColor.systemRedColor;
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 1) {
        if (path.row == 1) {
            self.colorTarget = 0;
            UIColorPickerViewController *picker = [UIColorPickerViewController new];
            picker.selectedColor = STOverlayButtonBackgroundColor();
            picker.supportsAlpha = NO;
            picker.delegate = self;
            [self presentViewController:picker animated:YES completion:nil];
        } else if (path.row == 2) {
            self.colorTarget = 1;
            UIColorPickerViewController *picker = [UIColorPickerViewController new];
            picker.selectedColor = STOverlayButtonTextColor();
            picker.supportsAlpha = NO;
            picker.delegate = self;
            [self presentViewController:picker animated:YES completion:nil];
        } else if (path.row == 4) {
            STAnimationSettingsController *animation = [[STAnimationSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
            [self.navigationController pushViewController:animation animated:YES];
        }
    } else if (path.section == 2 && path.row == 0) {
        CFPreferencesSetAppValue(ST_OVERLAY_BG_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_OVERLAY_TEXT_COLOR_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_OVERLAY_SCALE_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_OVERLAY_TEXT_SCALE_KEY, NULL, ST_DOMAIN);
        [self saveFloat:0.42 forKey:ST_OVERLAY_X_KEY];
        [self saveFloat:0.0 forKey:ST_OVERLAY_Y_KEY];
        [self saveFloat:0.84 forKey:ST_OVERLAY_ALPHA_KEY];
        [self.tableView reloadData];
    }
}
- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)controller {
    if (self.colorTarget == 1) [self saveHexColor:controller.selectedColor forKey:ST_OVERLAY_TEXT_COLOR_KEY];
    else [self saveHexColor:controller.selectedColor forKey:ST_OVERLAY_BG_KEY];
}
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)controller {
    if (self.colorTarget == 1) [self saveHexColor:controller.selectedColor forKey:ST_OVERLAY_TEXT_COLOR_KEY];
    else [self saveHexColor:controller.selectedColor forKey:ST_OVERLAY_BG_KEY];
}
@end
