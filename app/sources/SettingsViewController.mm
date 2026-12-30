#import "SettingsViewController.h"
#import "GamePickerViewController.h"
#import "ESPAimViewController.h"
#import "LaunchOptionsViewController.h"
#import "MainApplicationDelegate.h"
#import "MDLicenseManager.h"
#import "MDBrand.h"
#import "MDShield.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "MDLog.h"
#import "GameOffsets.h"
#import "HUDHelper.h"
#import "ESPPrefs.h"
#import "../../kexploit/terminus_bridge.h"

#import <SafariServices/SafariServices.h>

static NSString *const kMDGameSessionKey = @"App_LocalHUDState";

static BOOL MDCurrentDeviceIsSupported(void) {
    NSString *version = [[UIDevice currentDevice] systemVersion] ?: @"0";
    NSArray<NSString *> *parts = [version componentsSeparatedByString:@"."];
    if (parts.count == 0) return NO;
    NSInteger major = [parts.firstObject integerValue];
    if (major >= 27) {
        return terminus_is_supported_device();
    }
    return (major >= 16 && major < 19) || (major == 26);
}

typedef NS_ENUM(NSInteger, SettingsSection) {
    SectionLicense = 0,
    SectionTweaks,
    SectionSession,
    SectionAbout,
    SettingsSectionCount
};

@interface SettingsViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@end

@implementation SettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Settings";
    self.view.backgroundColor = MDThemeBg();
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);

    _tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    _tableView.backgroundColor = MDThemeBg();
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    _tableView.separatorColor = MDThemeLine();
    _tableView.separatorInset = UIEdgeInsetsMake(0.0f, 60.0f, 0.0f, 16.0f);
    _tableView.rowHeight = UITableViewAutomaticDimension;
    _tableView.estimatedRowHeight = 58.0f;
    [_tableView registerClass:[MDIconRowCell class] forCellReuseIdentifier:@"row"];
    _tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_tableView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_tableView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_tableView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_tableView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [_tableView reloadData];
}

#pragma mark - Table shape

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return SettingsSectionCount; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case SectionLicense: return 2;
        case SectionTweaks:  return 3;
        case SectionSession: return MDBrandShowContact() ? 2 : 1;
        case SectionAbout:   return 4;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case SectionLicense: return @"LICENSE & DEVICE";
        case SectionTweaks:  return @"CONFIGURATION";
        case SectionSession: return @"SESSION";
        case SectionAbout:   return @"ABOUT";
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    MDIconRowCell *cell = [tableView dequeueReusableCellWithIdentifier:@"row"
                                                        forIndexPath:indexPath];
    NSInteger row = indexPath.row;

    switch (indexPath.section) {
        case SectionLicense: {
            MDLicenseManager *lic = [MDLicenseManager shared];
            if (row == 0) {
                [cell applyIconNamed:@"key.fill" color:MDThemeAccent()];
                [cell applyTitle:@"License Key"
                         subtitle:[NSString stringWithFormat:@"%@ · Chạm để đổi", [lic remainingDisplayString]]
                            value:[lic maskedCurrentKey]
                     showsChevron:YES
                         tappable:YES];
            } else {
                NSString *uuid = lic.deviceUUID ?: @"";
                NSString *shortUuid = (uuid.length > 14)
                    ? [NSString stringWithFormat:@"%@...%@", [uuid substringToIndex:8], [uuid substringFromIndex:uuid.length - 4]]
                    : uuid;
                [cell applyIconNamed:@"cpu" color:MDThemePurple()];
                [cell applyTitle:@"Device UUID"
                         subtitle:@"Chạm để copy UUID"
                            value:shortUuid
                     showsChevron:NO
                         tappable:YES];
            }
            break;
        }

        case SectionTweaks: {
            if (row == 0) {
                [cell applyIconNamed:@"flame.fill" color:MDThemeOrange()];
                [cell applyTitle:@"Target Game"
                         subtitle:nil
                            value:(GameTargetIsMax() ? @"Free Fire Max" : @"Free Fire Vn")
                     showsChevron:YES
                         tappable:YES];
            } else if (row == 1) {
                BOOL espOn = ESPPrefsBool(@"EnableESP", NO);
                [cell applyIconNamed:@"slider.horizontal.3" color:MDThemeTeal()];
                [cell applyTitle:@"ESP & Aim"
                         subtitle:nil
                            value:(espOn ? @"ON" : @"OFF")
                     showsChevron:YES
                         tappable:YES];
            } else {
                [cell applyIconNamed:@"bolt.fill" color:MDThemeBlue()];
                [cell applyTitle:@"Launch Options"
                         subtitle:nil
                            value:nil
                     showsChevron:YES
                         tappable:YES];
            }
            break;
        }

        case SectionSession:
            if (row == 0) {
                BOOL hudOn = IsESPSessionRunning();
                [cell applyIconNamed:(hudOn ? @"stop.fill" : @"power")
                               color:(hudOn ? MDThemeRed() : MDThemeMuted())];
                [cell applyTitle:@"Stop ESP"
                         subtitle:(hudOn ? @"Session is active." : @"No active session.")
                            value:nil
                     showsChevron:YES
                         tappable:YES];
            } else {
                [cell applyIconNamed:@"paperplane.fill" color:MDThemeBlue()];
                [cell applyTitle:@"Contact" subtitle:nil value:nil showsChevron:YES tappable:YES];
            }
            break;

        case SectionAbout: {
            NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
            if (row == 0) {
                NSString *ver = info[@"CFBundleShortVersionString"] ?: @"—";
                NSString *bld = info[@"CFBundleVersion"] ?: @"—";
                [cell applyIconNamed:@"number" color:MDThemeBlue()];
                [cell applyTitle:@"Version"
                         subtitle:nil
                            value:[NSString stringWithFormat:@"%@ (%@)", ver, bld]
                     showsChevron:NO
                         tappable:NO];
            } else if (row == 1) {
                [cell applyIconNamed:@"shippingbox.fill" color:MDThemeMuted()];
                [cell applyTitle:@"Bundle"
                         subtitle:nil
                            value:(info[@"CFBundleIdentifier"] ?: @"—")
                     showsChevron:NO
                         tappable:NO];
            } else if (row == 2) {
                [cell applyIconNamed:@"checkmark.seal.fill" color:MDThemeGreen()];
                [cell applyTitle:@"Supported"
                         subtitle:@"iPhone: iOS 17.0–18.7.1, 26.0–26.0.1, 27.0.1–27.2.1"
                            value:nil
                     showsChevron:NO
                         tappable:NO];
            } else {
                BOOL ok = MDCurrentDeviceIsSupported();
                [cell applyIconNamed:@"iphone" color:(ok ? MDThemeGreen() : MDThemeRed())];
                [cell applyTitle:@"Current Device"
                         subtitle:[NSString stringWithFormat:@"%@ · iOS %@",
                                   (ok ? @"Supported" : @"Not supported"),
                                   [[UIDevice currentDevice] systemVersion]]
                            value:nil
                     showsChevron:NO
                         tappable:NO];
            }
            break;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    switch (indexPath.section) {
        case SectionLicense:
            if (indexPath.row == 0) {
                [self confirmSwitchKey];
            } else {
                NSString *uuid = [MDLicenseManager shared].deviceUUID ?: @"";
                [UIPasteboard generalPasteboard].string = uuid;
                UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Đã copy UUID"
                                                                           message:uuid
                                                                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            }
            break;
        case SectionTweaks:
            if (indexPath.row == 0) {
                [self push:[[GamePickerViewController alloc] init]];
            } else if (indexPath.row == 1) {
                [self push:[[ESPAimViewController alloc] init]];
            } else {
                [self push:[[LaunchOptionsViewController alloc] init]];
            }
            break;
        case SectionSession:
            if (indexPath.row == 0) {
                [self confirmStopESP];
            } else {
                [self contact];
            }
            break;
        default:
            break;
    }
}

- (void)push:(UIViewController *)vc {
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)confirmSwitchKey {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"Đổi License Key?"
                                            message:@"Thoát về màn hình nhập Key mới (UUID thiết bị vẫn giữ nguyên)."
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Huỷ" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Đổi Key"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        StopESPSession();
        [[MDLicenseManager shared] clearAuthorizationAndKeepSavedKey:NO];
        id<UIApplicationDelegate> del = [UIApplication sharedApplication].delegate;
        if ([del respondsToSelector:@selector(showLicenseScreenWithReason:autoVerify:)]) {
            [(MainApplicationDelegate *)del showLicenseScreenWithReason:nil autoVerify:NO];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Stop ESP

- (void)confirmStopESP {
    if (!IsESPSessionRunning()) {
        [MDLog appendLine:@"— Nothing to stop, no session is running."];
        [_tableView reloadData];
        return;
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"Stop ESP?"
                                            message:@"ESP is running. Stop it?"
                                     preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    __weak __typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Stop ESP"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        [weakSelf stopESP];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)stopESP {
    [MDLog appendLine:@"— Stopping session (from Settings)."];
    StopESPSession();
    ESPPrefsSetBool(kMDGameSessionKey, NO);
    ESPPrefsSync();
    [MDLog appendLine:@"OK Session stopped."];
    [_tableView reloadData];
}

#pragma mark - Contact

- (void)contact {
    if (!MDBrandShowContact()) return;
    NSString *handle = MDBrandContactHandle();
    if (handle.length == 0) return;
    NSURL *appURL = [NSURL URLWithString:
        [NSString stringWithFormat:@"%@%@", MD_OBF_STR("tg://resolve?domain="), handle]];
    if (appURL && [[UIApplication sharedApplication] canOpenURL:appURL]) {
        [[UIApplication sharedApplication] openURL:appURL options:@{} completionHandler:nil];
        return;
    }

    NSURL *webURL = [NSURL URLWithString:
        [NSString stringWithFormat:@"%@%@", MD_OBF_STR("https://t.me/"), handle]];
    if (!webURL) return;
    if (@available(iOS 15.0, *)) {
        [self presentViewController:[[SFSafariViewController alloc] initWithURL:webURL]
                           animated:YES
                         completion:nil];
    } else {
        [[UIApplication sharedApplication] openURL:webURL options:@{} completionHandler:nil];
    }
}

@end
