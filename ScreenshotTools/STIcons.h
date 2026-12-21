#import <UIKit/UIKit.h>
FOUNDATION_EXPORT UIImage *STIconNamed(NSString *name);
FOUNDATION_EXPORT UIImage *STIconNamedSized(NSString *name, CGFloat pointSize);
FOUNDATION_EXPORT UIImage *STSettingIconNamed(NSString *name, CGFloat pointSize);
// 设置列表通用右侧配件：Solar Bold Duotone 箭头 / info 按钮（替代系统 DisclosureIndicator / DetailButton）
FOUNDATION_EXPORT UIView *STDisclosureAccessoryView(void);
FOUNDATION_EXPORT UIButton *STDetailAccessoryButton(id target, SEL action);
