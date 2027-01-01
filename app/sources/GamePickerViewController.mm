#import "GamePickerViewController.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "GameOffsets.h"
#import "HUDHelper.h"
#import "ESPPrefs.h"
#import "MDShield.h"

@interface GamePickerViewController ()
@property (nonatomic, copy) NSArray<NSString *> *ids;
@property (nonatomic, copy) NSArray<NSString *> *titles;
@property (nonatomic, copy) NSArray<NSString *> *subtitles;
@property (nonatomic, copy) NSArray<NSString *> *icons;
@end

@implementation GamePickerViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = MDText(MD_OBF_STR("Target Game"), MD_OBF_STR("Trò chơi mục tiêu"));
        _ids = @[ MD_OBF_STR("ff"), MD_OBF_STR("ffglobal") ];
        _titles = @[ MD_OBF_STR("Free Fire Vn"), MD_OBF_STR("Free Fire Global") ];
        _subtitles = @[ MD_OBF_STR("vn.vng.freefireth"), MD_OBF_STR("com.dts.freefireth") ];
        _icons = @[ MD_OBF_STR("flame.fill"), MD_OBF_STR("globe") ];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDThemeBg();
    self.tableView.backgroundColor = MDThemeBg();
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    self.tableView.separatorColor = MDThemeLine();
    self.tableView.separatorInset = UIEdgeInsetsMake(0.0f, 60.0f, 0.0f, 16.0f);
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0f;
    [self.tableView registerClass:[MDIconRowCell class] forCellReuseIdentifier:MD_OBF_STR("game")];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = MDText(MD_OBF_STR("Target Game"), MD_OBF_STR("Trò chơi mục tiêu"));
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_ids.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return MDText(MD_OBF_STR("SELECT TARGET"), MD_OBF_STR("CHỌN MỤC TIÊU"));
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return MDText(MD_OBF_STR("Switching targets requires starting a new session."),
                  MD_OBF_STR("Đổi trò chơi cần khởi động lại phiên."));
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    MDIconRowCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("game")
                                                        forIndexPath:indexPath];
    NSInteger i = indexPath.row;
    NSString *selectedId = GameTargetSelectedId();
    BOOL selected = [_ids[i] isEqualToString:selectedId];

    [cell applyIconNamed:_icons[i] color:(selected ? MDThemeAccent() : MDThemeMuted())];
    [cell applyTitle:_titles[i] subtitle:_subtitles[i] value:nil showsChevron:NO tappable:YES];
    cell.titleLabel.textColor = selected ? MDThemeText() : MDThemeMuted();
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = MDThemeAccent();
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *gameId = _ids[indexPath.row];
    if ([gameId isEqualToString:GameTargetSelectedId()]) return;

    GameTargetSetSelectedId(gameId);
    [tableView reloadData];

    if (IsESPSessionRunning()) {
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:MDText(MD_OBF_STR("Restart session?"), MD_OBF_STR("Khởi động lại phiên?"))
                                                message:MDText(MD_OBF_STR("ESP is active on the previous target. Stop it now to switch?"),
                                                               MD_OBF_STR("ESP đang chạy trên mục tiêu trước. Dừng ngay để chuyển?"))
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:MDText(MD_OBF_STR("Cancel"), MD_OBF_STR("Hủy"))
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:MDText(MD_OBF_STR("Stop Session"), MD_OBF_STR("Dừng phiên"))
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *action) {
            StopESPSession();
            ESPPrefsSetBool(MD_OBF_STR("App_LocalHUDState"), NO);
            ESPPrefsSync();
            [self.navigationController popViewControllerAnimated:YES];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

@end
