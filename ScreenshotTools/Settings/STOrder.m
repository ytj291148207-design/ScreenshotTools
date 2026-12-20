#import "STOrder.h"
#import "../STShared.h"
#import "../STIcons.h"

@interface STButtonOrderController ()
@property(nonatomic,strong) NSMutableArray<NSString *> *order;
@end

@implementation STButtonOrderController
- (NSArray<NSString *> *)defaultOrder {
    return @[@"frame", @"edit", @"long", @"pair"];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按键排序";
    self.navigationItem.rightBarButtonItem = self.editButtonItem;
    self.tableView.rowHeight = 52;
    self.tableView.editing = YES;
    CFPreferencesAppSynchronize(ST_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue(ST_BUTTON_ORDER_KEY, ST_DOMAIN));
    NSMutableArray *order = [NSMutableArray array];
    NSArray *defaults = [self defaultOrder];
    if ([stored isKindOfClass:NSArray.class]) {
        for (id key in stored) {
            if ([key isKindOfClass:NSString.class] && [defaults containsObject:key] && ![order containsObject:key]) [order addObject:key];
        }
    }
    for (NSString *key in defaults) if (![order containsObject:key]) [order addObject:key];
    self.order = order;

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"恢复默认排序" forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    reset.frame = CGRectMake(0, 0, self.tableView.bounds.size.width, 50);
    [reset addTarget:self action:@selector(resetOrder) forControlEvents:UIControlEventTouchUpInside];
    self.tableView.tableFooterView = reset;
}
- (NSString *)nameFor:(NSString *)key {
    NSDictionary *names = @{@"frame": @"套壳", @"edit": @"编辑", @"long": @"长截图", @"pair": @"左右拼图"};
    return names[key] ?: key;
}
- (NSString *)iconFor:(NSString *)key {
    // 与悬浮按键使用同一套图标（编辑键 = 裁切样式图标）。
    NSDictionary *icons = @{@"frame": @"frame", @"edit": @"mkEditCrop", @"long": @"long", @"pair": @"pair"};
    return icons[key] ?: @"rect";
}
- (UIColor *)tintFor:(NSString *)key {
    NSDictionary *colors = @{
        @"frame": UIColor.systemIndigoColor,
        @"edit": UIColor.systemOrangeColor,
        @"long": UIColor.systemTealColor,
        @"pair": UIColor.systemPurpleColor
    };
    return colors[key] ?: UIColor.systemGrayColor;
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return self.order.count; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section { return nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section { return nil; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSString *key = self.order[path.row];
    UIListContentConfiguration *content = [cell defaultContentConfiguration];
    content.text = [self nameFor:key];
    content.image = STIconNamedSized([self iconFor:key], 26.0);
    content.imageProperties.tintColor = [self tintFor:key];
    cell.contentConfiguration = content;
    cell.showsReorderControl = YES;
    return cell;
}
- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}
- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path { return YES; }
- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {
    NSString *key = self.order[source.row];
    [self.order removeObjectAtIndex:source.row];
    [self.order insertObject:key atIndex:destination.row];
    [self saveOrder];
}
- (void)saveOrder {
    NSArray *copy = [self.order copy];
    CFPreferencesSetAppValue(ST_BUTTON_ORDER_KEY, (__bridge CFPropertyListRef)copy, ST_DOMAIN);
    CFPreferencesAppSynchronize(ST_DOMAIN);
    STPost(ST_CHANGED);
}
- (void)resetOrder {
    self.order = [[self defaultOrder] mutableCopy];
    [self saveOrder];
    [self.tableView reloadData];
}
@end
