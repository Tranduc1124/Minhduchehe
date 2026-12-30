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
        self.title = @"Target Game";
        _ids = @[ @"ff" ];
        _titles = @[ @"Free Fire Vn" ];
        _subtitles = @[ @"vn.vng.freefireth" ];
        _icons = @[ @"flame.fill" ];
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
    [self.tableView registerClass:[MDIconRowCell class] forCellReuseIdentifier:@"game"];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_ids.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"SELECT TARGET";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"Switching targets requires starting a new session.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    MDIconRowCell *cell = [tableView dequeueReusableCellWithIdentifier:@"game"
                                                        forIndexPath:indexPath];
    NSInteger i = indexPath.row;
    BOOL selected = GameTargetIsMax() == ([_ids[i] isEqualToString:@"ffmax"]);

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
    BOOL wasMax = GameTargetIsMax();
    if (wasMax == [gameId isEqualToString:@"ffmax"]) return;

    GameTargetSetSelectedId(gameId);
    [tableView reloadData];

    if (IsESPSessionRunning()) {
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:MD_OBF_STR("Restart session?")
                                                message:MD_OBF_STR("ESP is active on the previous target. Stop it now to switch?")
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:MD_OBF_STR("Stop Session")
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
