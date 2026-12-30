#import "LaunchOptionsViewController.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "ESPPrefs.h"
#import "MDShield.h"

static NSArray<NSArray *> *LORows(void) {
    return @[
        @[ MDText(MD_OBF_STR("Auto boot on launch"),      MD_OBF_STR("Tự chạy khi mở app")),  MD_OBF_STR("AutoBootOnLaunch"), @NO ],
        @[ MDText(MD_OBF_STR("Keep alive in background"), MD_OBF_STR("Giữ chạy nền")),       MD_OBF_STR("KeepAliveOn"),      @YES ],
    ];
}

@implementation LaunchOptionsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.title = MDText(MD_OBF_STR("Launch Options"), MD_OBF_STR("Tùy chọn khởi chạy"));
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = MDText(MD_OBF_STR("Launch Options"), MD_OBF_STR("Tùy chọn khởi chạy"));
    self.view.backgroundColor = MDThemeBg();
    self.tableView.backgroundColor = MDThemeBg();
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    self.tableView.separatorColor = MDThemeLine();
    self.tableView.separatorInset = UIEdgeInsetsMake(0.0f, 16.0f, 0.0f, 16.0f);
    self.tableView.rowHeight = 54.0f;
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = MDText(MD_OBF_STR("Launch Options"), MD_OBF_STR("Tùy chọn khởi chạy"));
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)LORows().count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return MDText(MD_OBF_STR("STARTUP & BACKGROUND"), MD_OBF_STR("KHỞI ĐỘNG & CHẠY NỀN"));
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return MDText(MD_OBF_STR("Auto boot prepares runtime access on startup (tap Start ESP to draw). Keep alive prevents iOS from suspending the overlay."),
                  MD_OBF_STR("Tự chạy chuẩn bị quyền hệ thống khi mở app (chạm Bắt đầu ESP để vẽ). Giữ chạy nền ngăn iOS tạm dừng lớp phủ."));
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *ident = MD_OBF_STR("lo");
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ident];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:ident];
        cell.backgroundColor = MDThemePanel();
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectZero];
        sw.onTintColor = MDThemeAccent();
        [sw addTarget:self
                action:@selector(switchChanged:)
      forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    }

    NSArray *row = LORows()[indexPath.row];
    cell.textLabel.text = row[0];
    cell.textLabel.font = MDThemeFont(15.5f, UIFontWeightMedium);
    cell.textLabel.textColor = MDThemeText();
    cell.detailTextLabel.text = nil;

    UISwitch *sw = (UISwitch *)cell.accessoryView;
    sw.accessibilityIdentifier = row[1];
    sw.on = ESPPrefsBool(row[1], [row[2] boolValue]);
    return cell;
}

- (void)switchChanged:(UISwitch *)sender {
    if (!MDShieldInlineCapCheck()) return;
    NSString *key = sender.accessibilityIdentifier;
    if (key.length == 0) return;
    ESPPrefsSetBool(key, sender.isOn);
    ESPPrefsSync();
}

@end
