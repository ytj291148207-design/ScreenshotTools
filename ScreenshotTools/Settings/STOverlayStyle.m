#import "STOverlayStyle.h"
#import "../STShared.h"

@interface STOverlayStyleController () <UIColorPickerViewControllerDelegate>
@end

@implementation STOverlayStyleController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键外观";
    self.tableView.rowHeight = 54;
}
- (void)saveFloat:(CGFloat)value forKey:(CFStringRef)key {
    NSNumber *number = @(value);
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)number, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return section == 0 ? 3 : 3; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"按键位置" : @"按键背景";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"水平位置：从左到右；垂直位置：从屏幕底部到顶部；按键大小可按 75%–140% 调节。调整即时生效，按键会自动避开屏幕边缘。";
    return @"背景颜色默认跟随系统深浅色；点「背景颜色」可自定义颜色，不透明度对自定义颜色和默认背景都生效。";
}
- (UISlider *)sliderMin:(CGFloat)min max:(CGFloat)max value:(CGFloat)value action:(SEL)action {
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 130, 32)];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    [slider addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    return slider;
}
- (NSString *)colorDescription {
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_OVERLAY_BG_KEY, ST_DOMAIN));
    if ([stored isKindOfClass:NSString.class] && [stored length] == 6) return [@"自定义 #" stringByAppendingString:[stored uppercaseString]];
    return @"系统默认（跟随深浅色）";
}
- (void)hexColor:(UIColor *)color {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return;
    NSString *hex = [NSString stringWithFormat:@"%02X%02X%02X", (int)round(r * 255), (int)round(g * 255), (int)round(b * 255)];
    CFPreferencesSetAppValue(ST_OVERLAY_BG_KEY, (__bridge CFPropertyListRef)hex, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
    [self.tableView reloadData];
}
- (void)sliderChanged:(UISlider *)slider {
    NSInteger section = slider.tag / 20, row = slider.tag % 20;
    if (section == 0) {
        if (row == 0) [self saveFloat:slider.value forKey:ST_OVERLAY_X_KEY];
        else if (row == 1) [self saveFloat:slider.value forKey:ST_OVERLAY_Y_KEY];
        else [self saveFloat:slider.value forKey:ST_OVERLAY_SCALE_KEY];
    } else [self saveFloat:slider.value forKey:ST_OVERLAY_ALPHA_KEY];
    UILabel *valueLabel = (UILabel *)[slider.superview viewWithTag:900];
    if (valueLabel) valueLabel.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    if ((path.section == 0 && path.row <= 2) || (path.section == 1 && path.row == 0)) {
        BOOL isPosition = path.section == 0;
        UISlider *slider = nil;
        if (isPosition && path.row < 2) {
            content.text = path.row == 0 ? @"水平位置" : @"垂直位置";
            content.image = [UIImage systemImageNamed:path.row == 0 ? @"arrow.left.and.right" : @"arrow.up.and.down"];
            content.imageProperties.tintColor = path.row == 0 ? UIColor.systemBlueColor : UIColor.systemIndigoColor;
            content.secondaryText = path.row == 0 ? @"从左到右" : @"从底部到顶部";
            slider = [self sliderMin:0 max:1 value:STFloatValue(path.row == 0 ? ST_OVERLAY_X_KEY : ST_OVERLAY_Y_KEY, path.row == 0 ? 0.42 : 0.0)
                             action:@selector(sliderChanged:)];
            slider.tag = path.row;
        } else if (isPosition) {
            content.text = @"按键大小";
            content.image = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"];
            content.imageProperties.tintColor = UIColor.systemPurpleColor;
            content.secondaryText = @"75% – 140%";
            slider = [self sliderMin:0.75 max:1.40 value:STOverlayButtonScale() action:@selector(sliderChanged:)];
            slider.tag = 2;
        } else {
            content.text = @"背景不透明度";
            content.image = [UIImage systemImageNamed:@"circle.lefthalf.filled"];
            content.imageProperties.tintColor = UIColor.systemTealColor;
            content.secondaryText = @"对自定义颜色和默认背景都生效";
            slider = [self sliderMin:0.05 max:1.0 value:STFloatValue(ST_OVERLAY_ALPHA_KEY, 0.84) action:@selector(sliderChanged:)];
            slider.tag = 20;
        }
        cell.contentConfiguration = content;
        slider.frame = CGRectMake(0, 0, 130, 32);
        UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 32)];
        [box addSubview:slider];
        UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(134, 0, 46, 32)];
        value.tag = 900;
        value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        value.textColor = UIColor.secondaryLabelColor;
        value.textAlignment = NSTextAlignmentRight;
        value.text = [NSString stringWithFormat:@"%d%%", (int)round(slider.value * 100)];
        [box addSubview:value];
        cell.accessoryView = box;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (path.row == 1) {
        content.text = @"背景颜色";
        content.image = [UIImage systemImageNamed:@"paintpalette"];
        content.imageProperties.tintColor = UIColor.systemPinkColor;
        content.secondaryText = [self colorDescription];
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    content.text = @"恢复默认外观";
    content.image = [UIImage systemImageNamed:@"arrow.counterclockwise"];
    content.imageProperties.tintColor = UIColor.systemRedColor;
    content.textProperties.color = UIColor.systemRedColor;
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section != 1) return;
    if (path.row == 1) {
        UIColorPickerViewController *picker = [UIColorPickerViewController new];
        picker.selectedColor = STOverlayButtonBackgroundColor();
        picker.supportsAlpha = NO;
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    } else if (path.row == 2) {
        CFPreferencesSetAppValue(ST_OVERLAY_BG_KEY, NULL, ST_DOMAIN);
        CFPreferencesSetAppValue(ST_OVERLAY_SCALE_KEY, NULL, ST_DOMAIN);
        [self saveFloat:0.42 forKey:ST_OVERLAY_X_KEY];
        [self saveFloat:0.0 forKey:ST_OVERLAY_Y_KEY];
        [self saveFloat:0.84 forKey:ST_OVERLAY_ALPHA_KEY];
        [self.tableView reloadData];
    }
}
- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)controller {
    [self hexColor:controller.selectedColor];
}
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)controller {
    [self hexColor:controller.selectedColor];
}
@end
