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
    SectionPreferences,
    SectionSession,
    SectionAbout,
    SettingsSectionCount
};

@interface SettingsViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *brandHeaderCard;
@property (nonatomic, strong) UIView *brandIconWrap;
@property (nonatomic, strong) MDAdaptiveAuraView *brandAuraView;
@property (nonatomic, strong) UILabel *themeBadgeLabel;
@end

@implementation SettingsViewController {
    id _themeObserver;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = MDText(@"Settings", @"Cài đặt");
    self.view.backgroundColor = MDThemeBg();
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);

    _tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    _tableView.backgroundColor = MDThemeBg();
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    _tableView.separatorColor = MDThemeLine();
    _tableView.separatorInset = UIEdgeInsetsMake(0.0f, 62.0f, 0.0f, 16.0f);
    _tableView.rowHeight = UITableViewAutomaticDimension;
    _tableView.estimatedRowHeight = 58.0f;
    [_tableView registerClass:[MDIconRowCell class] forCellReuseIdentifier:@"row"];
    _tableView.tableHeaderView = [self buildBrandHeaderView];
    _tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_tableView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_tableView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_tableView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_tableView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];

    __weak __typeof(self) weakSelf = self;
    _themeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:MDThemeDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        __strong __typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.title = MDText(@"Settings", @"Cài đặt");
        MDUIApplyNavigationBarStyle(s.navigationController.navigationBar);
        [s syncHeaderVisuals];
        [s.tableView reloadData];
    }];
}

- (void)dealloc {
    if (_themeObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_themeObserver];
    }
}

- (UIView *)buildBrandHeaderView {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0.0f, 0.0f, 360.0f, 114.0f)];
    container.backgroundColor = [UIColor clearColor];

    _brandHeaderCard = [[UIView alloc] init];
    _brandHeaderCard.backgroundColor = MDThemePanel();
    _brandHeaderCard.layer.cornerRadius = 20.0f;
    _brandHeaderCard.layer.borderWidth = 1.0f;
    _brandHeaderCard.clipsToBounds = YES;
    _brandHeaderCard.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:_brandHeaderCard];

    _brandAuraView = [[MDAdaptiveAuraView alloc] initWithFrame:CGRectZero];
    _brandAuraView.alpha = 0.28f;
    _brandAuraView.translatesAutoresizingMaskIntoConstraints = NO;
    [_brandHeaderCard addSubview:_brandAuraView];

    _brandIconWrap = [[UIView alloc] init];
    _brandIconWrap.backgroundColor = MDThemePanel2();
    _brandIconWrap.layer.cornerRadius = 15.0f;
    _brandIconWrap.layer.borderWidth = 1.0f;
    _brandIconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [_brandHeaderCard addSubview:_brandIconWrap];

    UIImageView *iconImg = [[UIImageView alloc] initWithImage:(MDUIImageNamed(@"icon") ?: MDUISymbol(@"sparkles", 24.0f, UIFontWeightSemibold))];
    iconImg.contentMode = UIViewContentModeScaleAspectFill;
    iconImg.layer.cornerRadius = 14.0f;
    iconImg.clipsToBounds = YES;
    iconImg.tintColor = MDThemeAccent();
    iconImg.translatesAutoresizingMaskIntoConstraints = NO;
    [_brandIconWrap addSubview:iconImg];

    UIImage *wm = MDUIImageNamed(@"md_wordmark");
    UIView *titleEl = nil;
    if (wm) {
        UIImageView *wmImg = [[UIImageView alloc] initWithImage:wm];
        wmImg.contentMode = UIViewContentModeScaleAspectFit;
        wmImg.translatesAutoresizingMaskIntoConstraints = NO;
        [_brandHeaderCard addSubview:wmImg];
        titleEl = wmImg;
        [NSLayoutConstraint activateConstraints:@[
            [wmImg.widthAnchor constraintEqualToConstant:114.0f],
            [wmImg.heightAnchor constraintEqualToConstant:23.0f],
        ]];
    } else {
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = MDBrandDisplayName();
        lbl.font = MDThemeFont(18.0f, UIFontWeightBold);
        lbl.textColor = MDThemeText();
        lbl.translatesAutoresizingMaskIntoConstraints = NO;
        [_brandHeaderCard addSubview:lbl];
        titleEl = lbl;
    }

    NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
    NSString *ver = info[@"CFBundleShortVersionString"] ?: @"1.3.9";
    UILabel *subLabel = [[UILabel alloc] init];
    subLabel.text = [NSString stringWithFormat:@"%@ · v%@", MDBrandFooterLeft(), ver];
    subLabel.font = MDThemeFont(12.5f, UIFontWeightMedium);
    subLabel.textColor = MDThemeMuted();
    subLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_brandHeaderCard addSubview:subLabel];

    UIView *badgePill = [[UIView alloc] init];
    badgePill.backgroundColor = MDThemeAccentSoft(0.14f);
    badgePill.layer.cornerRadius = 9.0f;
    badgePill.translatesAutoresizingMaskIntoConstraints = NO;
    [_brandHeaderCard addSubview:badgePill];

    _themeBadgeLabel = [[UILabel alloc] init];
    _themeBadgeLabel.font = MDThemeFont(10.5f, UIFontWeightBold);
    _themeBadgeLabel.textColor = MDThemeAccent();
    _themeBadgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [badgePill addSubview:_themeBadgeLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_brandHeaderCard.topAnchor constraintEqualToAnchor:container.topAnchor constant:14.0f],
        [_brandHeaderCard.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:20.0f],
        [_brandHeaderCard.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-20.0f],
        [_brandHeaderCard.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-4.0f],

        [_brandAuraView.leadingAnchor constraintEqualToAnchor:_brandHeaderCard.leadingAnchor],
        [_brandAuraView.trailingAnchor constraintEqualToAnchor:_brandHeaderCard.trailingAnchor],
        [_brandAuraView.bottomAnchor constraintEqualToAnchor:_brandHeaderCard.bottomAnchor],
        [_brandAuraView.heightAnchor constraintEqualToConstant:68.0f],

        [_brandIconWrap.leadingAnchor constraintEqualToAnchor:_brandHeaderCard.leadingAnchor constant:16.0f],
        [_brandIconWrap.centerYAnchor constraintEqualToAnchor:_brandHeaderCard.centerYAnchor],
        [_brandIconWrap.widthAnchor constraintEqualToConstant:58.0f],
        [_brandIconWrap.heightAnchor constraintEqualToConstant:58.0f],

        [iconImg.topAnchor constraintEqualToAnchor:_brandIconWrap.topAnchor constant:1.0f],
        [iconImg.leadingAnchor constraintEqualToAnchor:_brandIconWrap.leadingAnchor constant:1.0f],
        [iconImg.trailingAnchor constraintEqualToAnchor:_brandIconWrap.trailingAnchor constant:-1.0f],
        [iconImg.bottomAnchor constraintEqualToAnchor:_brandIconWrap.bottomAnchor constant:-1.0f],

        [titleEl.topAnchor constraintEqualToAnchor:_brandIconWrap.topAnchor constant:6.0f],
        [titleEl.leadingAnchor constraintEqualToAnchor:_brandIconWrap.trailingAnchor constant:14.0f],

        [subLabel.topAnchor constraintEqualToAnchor:titleEl.bottomAnchor constant:5.0f],
        [subLabel.leadingAnchor constraintEqualToAnchor:titleEl.leadingAnchor],
        [subLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_brandHeaderCard.trailingAnchor constant:-14.0f],

        [badgePill.trailingAnchor constraintEqualToAnchor:_brandHeaderCard.trailingAnchor constant:-14.0f],
        [badgePill.centerYAnchor constraintEqualToAnchor:titleEl.centerYAnchor],
        [badgePill.heightAnchor constraintEqualToConstant:20.0f],

        [_themeBadgeLabel.leadingAnchor constraintEqualToAnchor:badgePill.leadingAnchor constant:8.0f],
        [_themeBadgeLabel.trailingAnchor constraintEqualToAnchor:badgePill.trailingAnchor constant:-8.0f],
        [_themeBadgeLabel.centerYAnchor constraintEqualToAnchor:badgePill.centerYAnchor],
    ]];

    [self syncHeaderVisuals];
    return container;
}

- (void)syncHeaderVisuals {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    CGColorRef lineCG = [MDThemeLine() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    _brandHeaderCard.layer.borderColor = lineCG;
    _brandIconWrap.layer.borderColor = lineCG;
    _brandAuraView.alpha = isDark ? 0.34f : 0.24f;
    _themeBadgeLabel.text = isDark ? MDText(MD_OBF_STR("DARK"), MD_OBF_STR("TỐI")) : MDText(MD_OBF_STR("LIGHT"), MD_OBF_STR("SÁNG"));
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncHeaderVisuals];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = MDText(MD_OBF_STR("Settings"), MD_OBF_STR("Cài đặt"));
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [self syncHeaderVisuals];
    [_tableView reloadData];
}

#pragma mark - Table shape

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return SettingsSectionCount; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case SectionLicense:     return 1;
        case SectionTweaks:      return 3;
        case SectionPreferences: return 2;
        case SectionSession:     return MDBrandShowContact() ? 2 : 1;
        case SectionAbout:       return 4;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case SectionLicense:     return MDText(MD_OBF_STR("LICENSE"), MD_OBF_STR("BẢN QUYỀN"));
        case SectionTweaks:      return MDText(MD_OBF_STR("CONFIGURATION"), MD_OBF_STR("CẤU HÌNH"));
        case SectionPreferences: return MDText(MD_OBF_STR("APPEARANCE & LANGUAGE"), MD_OBF_STR("GIAO DIỆN & NGÔN NGỮ"));
        case SectionSession:     return MDText(MD_OBF_STR("SESSION"), MD_OBF_STR("PHIÊN CHẠY"));
        case SectionAbout:       return MDText(MD_OBF_STR("ABOUT"), MD_OBF_STR("THÔNG TIN"));
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    MDIconRowCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("row")
                                                        forIndexPath:indexPath];
    NSInteger row = indexPath.row;

    switch (indexPath.section) {
        case SectionLicense: {
            MDLicenseManager *lic = [MDLicenseManager shared];
            NSString *rem = [lic remainingDisplayString];
            NSString *sub = (lic.maxDevices > 0)
                ? [NSString stringWithFormat:MD_OBF_STR("%@ · %ld %@"), rem, (long)lic.maxDevices, MDText(MD_OBF_STR("devices"), MD_OBF_STR("thiết bị"))]
                : rem;
            [cell applyIconNamed:MD_OBF_STR("key.fill") color:MDThemeAccent()];
            [cell applyTitle:MDText(MD_OBF_STR("License"), MD_OBF_STR("Bản quyền"))
                     subtitle:sub
                        value:[lic maskedCurrentKey]
                 showsChevron:NO
                     tappable:NO];
            break;
        }

        case SectionTweaks: {
            if (row == 0) {
                [cell applyIconNamed:MD_OBF_STR("flame.fill") color:MDThemeOrange()];
                [cell applyTitle:MDText(MD_OBF_STR("Target Game"), MD_OBF_STR("Trò chơi mục tiêu"))
                         subtitle:nil
                            value:(GameTargetIsMax() ? MD_OBF_STR("Free Fire Max") : MD_OBF_STR("Free Fire Vn"))
                     showsChevron:YES
                         tappable:YES];
            } else if (row == 1) {
                BOOL espOn = ESPPrefsBool(MD_OBF_STR("EnableESP"), NO);
                [cell applyIconNamed:MD_OBF_STR("slider.horizontal.3") color:MDThemeAccent()];
                [cell applyTitle:MDText(MD_OBF_STR("ESP & Aim"), MD_OBF_STR("ESP & Ngắm"))
                         subtitle:nil
                            value:(espOn ? MDText(MD_OBF_STR("ON"), MD_OBF_STR("BẬT")) : MDText(MD_OBF_STR("OFF"), MD_OBF_STR("TẮT")))
                     showsChevron:YES
                         tappable:YES];
            } else {
                [cell applyIconNamed:MD_OBF_STR("bolt.fill") color:MDThemePurple()];
                [cell applyTitle:MDText(MD_OBF_STR("Launch Options"), MD_OBF_STR("Tùy chọn khởi chạy"))
                         subtitle:nil
                            value:nil
                     showsChevron:YES
                         tappable:YES];
            }
            break;
        }

        case SectionPreferences: {
            if (row == 0) {
                MDAppearanceMode mode = MDThemeAppearanceMode();
                BOOL isDark = NO;
                if (mode == MDAppearanceModeDark) {
                    isDark = YES;
                } else if (mode == MDAppearanceModeSystem) {
                    if (@available(iOS 13.0, *)) {
                        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
                    }
                }
                NSString *modeVal = MDText(MD_OBF_STR("System"), MD_OBF_STR("Hệ thống"));
                if (mode == MDAppearanceModeLight) modeVal = MDText(MD_OBF_STR("Light"), MD_OBF_STR("Sáng"));
                else if (mode == MDAppearanceModeDark) modeVal = MDText(MD_OBF_STR("Dark"), MD_OBF_STR("Tối"));
                [cell applyIconNamed:(isDark ? MD_OBF_STR("moon.stars.fill") : MD_OBF_STR("sun.max.fill")) color:MDThemeAccent()];
                [cell applyTitle:MDText(MD_OBF_STR("Theme"), MD_OBF_STR("Giao diện"))
                         subtitle:MDText(MD_OBF_STR("Light, Dark, or System"), MD_OBF_STR("Trắng, Đen hoặc Theo máy"))
                            value:modeVal
                     showsChevron:YES
                         tappable:YES];
            } else {
                NSString *langVal = MDThemeIsVietnamese() ? MD_OBF_STR("Tiếng Việt") : MD_OBF_STR("English");
                [cell applyIconNamed:MD_OBF_STR("globe") color:MDThemeBlue()];
                [cell applyTitle:MDText(MD_OBF_STR("Language"), MD_OBF_STR("Ngôn ngữ"))
                         subtitle:MDText(MD_OBF_STR("App interface language"), MD_OBF_STR("Ngôn ngữ hiển thị ứng dụng"))
                            value:langVal
                     showsChevron:YES
                         tappable:YES];
            }
            break;
        }

        case SectionSession:
            if (row == 0) {
                BOOL hudOn = IsESPSessionRunning();
                [cell applyIconNamed:(hudOn ? MD_OBF_STR("stop.fill") : MD_OBF_STR("power"))
                               color:(hudOn ? MDThemeRed() : MDThemeMuted())];
                [cell applyTitle:MDText(MD_OBF_STR("Stop ESP"), MD_OBF_STR("Dừng ESP"))
                         subtitle:(hudOn ? MDText(MD_OBF_STR("Session is active."), MD_OBF_STR("Phiên đang hoạt động."))
                                         : MDText(MD_OBF_STR("No active session."), MD_OBF_STR("Không có phiên đang chạy.")))
                            value:nil
                     showsChevron:YES
                         tappable:YES];
            } else {
                [cell applyIconNamed:MD_OBF_STR("paperplane.fill") color:MDThemeBlue()];
                [cell applyTitle:MDText(MD_OBF_STR("Contact"), MD_OBF_STR("Liên hệ")) subtitle:nil value:nil showsChevron:YES tappable:YES];
            }
            break;

        case SectionAbout: {
            NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
            if (row == 0) {
                NSString *ver = info[MD_OBF_STR("CFBundleShortVersionString")] ?: @"—";
                NSString *bld = info[MD_OBF_STR("CFBundleVersion")] ?: @"—";
                [cell applyIconNamed:MD_OBF_STR("number") color:MDThemeBlue()];
                [cell applyTitle:MDText(MD_OBF_STR("Version"), MD_OBF_STR("Phiên bản"))
                         subtitle:nil
                            value:[NSString stringWithFormat:MD_OBF_STR("%@ (%@)"), ver, bld]
                     showsChevron:NO
                         tappable:NO];
            } else if (row == 1) {
                [cell applyIconNamed:MD_OBF_STR("shippingbox.fill") color:MDThemeMuted()];
                [cell applyTitle:MDText(MD_OBF_STR("Bundle"), MD_OBF_STR("Mã gói"))
                         subtitle:nil
                            value:(info[MD_OBF_STR("CFBundleIdentifier")] ?: @"—")
                     showsChevron:NO
                         tappable:NO];
            } else if (row == 2) {
                [cell applyIconNamed:MD_OBF_STR("checkmark.seal.fill") color:MDThemeGreen()];
                [cell applyTitle:MDText(MD_OBF_STR("Supported"), MD_OBF_STR("Hỗ trợ"))
                         subtitle:MD_OBF_STR("iPhone: iOS 17.0–18.7.1, 26.0–26.0.1, 27.0.1–27.2.1")
                            value:nil
                     showsChevron:NO
                         tappable:NO];
            } else {
                BOOL ok = MDCurrentDeviceIsSupported();
                [cell applyIconNamed:MD_OBF_STR("iphone") color:(ok ? MDThemeGreen() : MDThemeRed())];
                [cell applyTitle:MDText(MD_OBF_STR("Current Device"), MD_OBF_STR("Thiết bị hiện tại"))
                         subtitle:[NSString stringWithFormat:MD_OBF_STR("%@ · iOS %@"),
                                   (ok ? MDText(MD_OBF_STR("Supported"), MD_OBF_STR("Được hỗ trợ")) : MDText(MD_OBF_STR("Not supported"), MD_OBF_STR("Không hỗ trợ"))),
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

static void MDPresentThemeSheet(SettingsViewController *vc, UITableView *tv, NSIndexPath *indexPath) {
    MDAppearanceMode cur = MDThemeAppearanceMode();
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:MDText(MD_OBF_STR("Appearance"), MD_OBF_STR("Chọn giao diện"))
                         message:MDText(MD_OBF_STR("Choose Light, Dark, or follow iOS."), MD_OBF_STR("Chọn giao diện Trắng, Đen hoặc Theo máy."))
                  preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSArray *> *opts = @[
        @[ @(MDAppearanceModeSystem), MDText(MD_OBF_STR("System (Auto)"), MD_OBF_STR("Theo hệ thống")) ],
        @[ @(MDAppearanceModeLight),  MDText(MD_OBF_STR("Light (White)"), MD_OBF_STR("Trắng (Sáng)")) ],
        @[ @(MDAppearanceModeDark),   MDText(MD_OBF_STR("Dark (Black)"), MD_OBF_STR("Đen (Tối)")) ],
    ];
    for (NSArray *o in opts) {
        MDAppearanceMode m = (MDAppearanceMode)[o[0] integerValue];
        NSString *label = (m == cur) ? [NSString stringWithFormat:MD_OBF_STR("✓ %@"), o[1]] : o[1];
        [sheet addAction:[UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            MDThemeSetAppearanceMode(m);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:MDText(MD_OBF_STR("Cancel"), MD_OBF_STR("Hủy"))
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    if (sheet.popoverPresentationController) {
        UITableViewCell *cell = [tv cellForRowAtIndexPath:indexPath];
        sheet.popoverPresentationController.sourceView = cell ?: tv;
        sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(0, 0, 1, 1);
    }
    [vc presentViewController:sheet animated:YES completion:nil];
}

static void MDPresentLanguageSheet(SettingsViewController *vc, UITableView *tv, NSIndexPath *indexPath) {
    MDLanguageMode cur = MDThemeLanguageMode();
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:MDText(MD_OBF_STR("Language"), MD_OBF_STR("Chọn ngôn ngữ"))
                         message:MDText(MD_OBF_STR("Choose interface language."), MD_OBF_STR("Chọn ngôn ngữ hiển thị."))
                  preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSArray *> *opts = @[
        @[ @(MDLanguageModeEnglish),    MD_OBF_STR("English") ],
        @[ @(MDLanguageModeVietnamese), MD_OBF_STR("Tiếng Việt") ],
    ];
    for (NSArray *o in opts) {
        MDLanguageMode m = (MDLanguageMode)[o[0] integerValue];
        NSString *label = (m == cur) ? [NSString stringWithFormat:MD_OBF_STR("✓ %@"), o[1]] : o[1];
        [sheet addAction:[UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            MDThemeSetLanguageMode(m);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:MDText(MD_OBF_STR("Cancel"), MD_OBF_STR("Hủy"))
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    if (sheet.popoverPresentationController) {
        UITableViewCell *cell = [tv cellForRowAtIndexPath:indexPath];
        sheet.popoverPresentationController.sourceView = cell ?: tv;
        sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(0, 0, 1, 1);
    }
    [vc presentViewController:sheet animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    switch (indexPath.section) {
        case SectionLicense:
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
        case SectionPreferences:
            if (indexPath.row == 0) {
                MDPresentThemeSheet(self, tableView, indexPath);
            } else {
                MDPresentLanguageSheet(self, tableView, indexPath);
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

#pragma mark - Stop ESP

- (void)confirmStopESP {
    if (!IsESPSessionRunning()) {
        [MDLog appendLine:MD_OBF_STR("— Nothing to stop, no session is running.")];
        [_tableView reloadData];
        return;
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:MDText(MD_OBF_STR("Stop ESP?"), MD_OBF_STR("Dừng ESP?"))
                                            message:MDText(MD_OBF_STR("ESP is running. Stop it?"), MD_OBF_STR("ESP đang chạy. Bạn muốn dừng?"))
                                     preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction actionWithTitle:MDText(MD_OBF_STR("Cancel"), MD_OBF_STR("Hủy"))
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    __weak __typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:MDText(MD_OBF_STR("Stop ESP"), MD_OBF_STR("Dừng ESP"))
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        [weakSelf stopESP];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)stopESP {
    [MDLog appendLine:MD_OBF_STR("— Stopping session (from Settings).")];
    StopESPSession();
    ESPPrefsSetBool(MD_OBF_STR("App_LocalHUDState"), NO);
    ESPPrefsSync();
    [MDLog appendLine:MD_OBF_STR("OK Session stopped.")];
    [_tableView reloadData];
}

#pragma mark - Contact

- (void)contact {
    if (!MDBrandShowContact()) return;
    NSString *appStr = MDBrandContactAppURL();
    NSString *webStr = MDBrandContactWebURL();
    NSURL *appURL = appStr.length ? [NSURL URLWithString:appStr] : nil;
    if (appURL && [[UIApplication sharedApplication] canOpenURL:appURL]) {
        [[UIApplication sharedApplication] openURL:appURL options:@{} completionHandler:nil];
        return;
    }

    NSURL *webURL = webStr.length ? [NSURL URLWithString:webStr] : nil;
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
