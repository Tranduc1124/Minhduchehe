#import "MainApplicationDelegate.h"
#import "MainApplication.h"
#import "GameViewController.h"
#import "LogViewController.h"
#import "SettingsViewController.h"
#import "MDLicenseManager.h"
#import "MDBrand.h"
#import "MDShield.h"
#import "MDTheme.h"
#import "MDUI.h"
#import "MDLog.h"
#import "ESPPrefs.h"
#import "APIClient.h"
#import "../../kexploit/terminus_bridge.h"
#import "KeepAlive.h"
#import "HUDHelper.h"
#import "DirectOverlay.h"
#import "SpringBoardOverlay.h"
#import "../KernelBoot.h"

@interface MDGateBackdropViewController : UIViewController
@end

@implementation MDGateBackdropViewController {
    UIView *_iconWrap;
    MDAdaptiveAuraView *_auraView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDThemeBg();

    _auraView = [[MDAdaptiveAuraView alloc] initWithFrame:CGRectZero];
    _auraView.alpha = 0.92f;
    _auraView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_auraView];

    _iconWrap = [[UIView alloc] init];
    _iconWrap.backgroundColor = MDThemePanel();
    _iconWrap.layer.cornerRadius = 22.0f;
    _iconWrap.layer.borderWidth = 1.0f;
    _iconWrap.layer.shadowRadius = 22.0f;
    _iconWrap.layer.shadowOffset = CGSizeMake(0.0f, 10.0f);
    _iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_iconWrap];

    UIImageView *iconImg = [[UIImageView alloc] initWithImage:(MDUIImageNamed(@"icon") ?: MDUISymbol(@"shield.lefthalf.filled", 30.0f, UIFontWeightSemibold))];
    iconImg.contentMode = UIViewContentModeScaleAspectFill;
    iconImg.layer.cornerRadius = 21.0f;
    iconImg.clipsToBounds = YES;
    iconImg.tintColor = MDThemeAccent();
    iconImg.translatesAutoresizingMaskIntoConstraints = NO;
    [_iconWrap addSubview:iconImg];

    UIImage *wm = MDUIImageNamed(@"md_wordmark");
    UIView *brandTitle = nil;
    if (wm) {
        UIImageView *wmView = [[UIImageView alloc] initWithImage:wm];
        wmView.contentMode = UIViewContentModeScaleAspectFit;
        wmView.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:wmView];
        brandTitle = wmView;
        [NSLayoutConstraint activateConstraints:@[
            [wmView.widthAnchor constraintEqualToConstant:168.0f],
            [wmView.heightAnchor constraintEqualToConstant:34.0f],
        ]];
    } else {
        UILabel *title = [[UILabel alloc] init];
        title.text = MDBrandDisplayName();
        title.font = MDThemeFont(22.0f, UIFontWeightBold);
        title.textColor = MDThemeText();
        title.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:title];
        brandTitle = title;
    }

    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spin.color = MDThemeAccent();
    [spin startAnimating];
    spin.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:spin];

    [NSLayoutConstraint activateConstraints:@[
        [_auraView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_auraView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_auraView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_auraView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor multiplier:0.44f],

        [_iconWrap.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_iconWrap.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-54.0f],
        [_iconWrap.widthAnchor constraintEqualToConstant:84.0f],
        [_iconWrap.heightAnchor constraintEqualToConstant:84.0f],

        [iconImg.topAnchor constraintEqualToAnchor:_iconWrap.topAnchor constant:1.0f],
        [iconImg.leadingAnchor constraintEqualToAnchor:_iconWrap.leadingAnchor constant:1.0f],
        [iconImg.trailingAnchor constraintEqualToAnchor:_iconWrap.trailingAnchor constant:-1.0f],
        [iconImg.bottomAnchor constraintEqualToAnchor:_iconWrap.bottomAnchor constant:-1.0f],

        [brandTitle.topAnchor constraintEqualToAnchor:_iconWrap.bottomAnchor constant:18.0f],
        [brandTitle.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],

        [spin.topAnchor constraintEqualToAnchor:brandTitle.bottomAnchor constant:18.0f],
        [spin.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    ]];

    [self syncLayerColors];
}

- (void)syncLayerColors {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    _iconWrap.layer.borderColor = [MDThemeLine() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    _iconWrap.layer.shadowColor = [MDThemeAccent() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    _iconWrap.layer.shadowOpacity = isDark ? 0.30f : 0.18f;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncLayerColors];
}

@end

static void MDResetAccentPrefs(void) {
    if (ESPPrefsFloat(MD_OBF_STR("AppAccentMode"), 0.0f) == 0.0f &&
        ESPPrefsFloat(MD_OBF_STR("AppAccentColorR"), -1.0f) < 0.0f &&
        ESPPrefsFloat(MD_OBF_STR("AppAccentColorG"), -1.0f) < 0.0f &&
        ESPPrefsFloat(MD_OBF_STR("AppAccentColorB"), -1.0f) < 0.0f) {
        return;
    }
    ESPPrefsSetFloat(MD_OBF_STR("AppAccentMode"), 0.0f);
    ESPPrefsSetFloat(MD_OBF_STR("AppAccentColorR"), kMDThemeDefaultAccentR);
    ESPPrefsSetFloat(MD_OBF_STR("AppAccentColorG"), kMDThemeDefaultAccentG);
    ESPPrefsSetFloat(MD_OBF_STR("AppAccentColorB"), kMDThemeDefaultAccentB);
    ESPPrefsSync();
}

@implementation MainApplicationDelegate {
    UITabBarController *_tabController;
    MDGateBackdropViewController *_backdropVC;
    BOOL _didRunAutoBoot;
}

- (void)themeDidChange {
    MDThemeLoadFromPrefs();
    if (@available(iOS 13.0, *)) {
        self.window.overrideUserInterfaceStyle = MDThemeUserInterfaceStyle();
    }
    self.window.backgroundColor = MDThemeBg();
    self.window.tintColor = MDThemeAccent();
    if (_tabController) {
        NSArray<UIViewController *> *vcs = _tabController.viewControllers;
        if (vcs.count >= 3) {
            vcs[0].tabBarItem.title = MDText(MD_OBF_STR("Home"), MD_OBF_STR("Trang chủ"));
            vcs[1].tabBarItem.title = MDText(MD_OBF_STR("Log"), MD_OBF_STR("Nhật ký"));
            vcs[2].tabBarItem.title = MDText(MD_OBF_STR("Settings"), MD_OBF_STR("Cài đặt"));
        }
        MDThemeApplyToTabBar(_tabController.tabBar);
    }
    for (UINavigationController *nav in _tabController.viewControllers) {
        MDUIApplyNavigationBarStyle(nav.navigationBar);
    }
}

- (UITabBarController *)buildMainTabController {
    GameViewController *gameVC = [[GameViewController alloc] init];
    LogViewController *logVC = [[LogViewController alloc] init];
    SettingsViewController *settingsVC = [[SettingsViewController alloc] init];

    UINavigationController *gameNav = [[UINavigationController alloc] initWithRootViewController:gameVC];
    UINavigationController *logNav = [[UINavigationController alloc] initWithRootViewController:logVC];
    UINavigationController *settingsNav = [[UINavigationController alloc] initWithRootViewController:settingsVC];

    for (UINavigationController *nav in @[ gameNav, logNav, settingsNav ]) {
        nav.navigationBarHidden = NO;
        nav.view.userInteractionEnabled = YES;
        MDUIApplyNavigationBarStyle(nav.navigationBar);
    }

    if (@available(iOS 13.0, *)) {
        gameNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:MDText(MD_OBF_STR("Home"), MD_OBF_STR("Trang chủ"))
                                                            image:MDUISymbol(MD_OBF_STR("sparkles"), 21.0f, UIFontWeightMedium)
                                                    selectedImage:MDUISymbol(MD_OBF_STR("sparkles"), 21.0f, UIFontWeightBold)];
        logNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:MDText(MD_OBF_STR("Log"), MD_OBF_STR("Nhật ký"))
                                                           image:MDUISymbol(MD_OBF_STR("terminal"), 20.0f, UIFontWeightMedium)
                                                   selectedImage:MDUISymbol(MD_OBF_STR("terminal.fill"), 20.0f, UIFontWeightSemibold)];
        settingsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:MDText(MD_OBF_STR("Settings"), MD_OBF_STR("Cài đặt"))
                                                                image:MDUISymbol(MD_OBF_STR("gearshape"), 21.0f, UIFontWeightMedium)
                                                        selectedImage:MDUISymbol(MD_OBF_STR("gearshape.fill"), 21.0f, UIFontWeightSemibold)];
    } else {
        gameNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:MDText(MD_OBF_STR("Home"), MD_OBF_STR("Trang chủ")) image:nil tag:0];
        logNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:MDText(MD_OBF_STR("Log"), MD_OBF_STR("Nhật ký")) image:nil tag:1];
        settingsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:MDText(MD_OBF_STR("Settings"), MD_OBF_STR("Cài đặt")) image:nil tag:2];
    }

    UITabBarController *tab = [[UITabBarController alloc] init];
    tab.viewControllers = @[ gameNav, logNav, settingsNav ];
    tab.selectedIndex = 0;
    tab.view.userInteractionEnabled = YES;
    tab.tabBar.userInteractionEnabled = YES;
    MDThemeApplyToTabBar(tab.tabBar);
    return tab;
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary<UIApplicationLaunchOptionsKey,id> *)launchOptions {
    (void)application;
    (void)launchOptions;

    MDShieldEnforceIntegrityOrTerminate(0x2001u);
    MDShieldStartWatchdog();

    MDResetAccentPrefs();
    MDThemeLoadFromPrefs();

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (@available(iOS 13.0, *)) {
        self.window.overrideUserInterfaceStyle = MDThemeUserInterfaceStyle();
    }
    self.window.backgroundColor = MDThemeBg();
    self.window.tintColor = MDThemeAccent();

    [MDLog attachKernelBoot];

    SetHUDEnabled(NO);
    if (!ESPRealSessionRunning() && ESPPrefsBool(MD_OBF_STR("App_LocalHUDState"), NO)) {
        ESPPrefsSetBool(MD_OBF_STR("App_LocalHUDState"), NO);
        ESPPrefsSync();
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(themeDidChange)
                                                 name:MDThemeDidChangeNotification
                                               object:nil];

    [self showGateBackdrop];
    [self.window makeKeyAndVisible];

    __weak __typeof(self) weakSelf = self;
    [[MDLicenseManager shared] startWithAuthorizedHandler:^{
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self showMainTabsAnimated:YES];
    } revokedHandler:^(NSString *reason) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        StopESPSession();
        ESPPrefsSetBool(MD_OBF_STR("App_LocalHUDState"), NO);
        ESPPrefsSync();
        [MDLog appendLine:[NSString stringWithFormat:MD_OBF_STR("ERR License revoked: %@"), reason]];
        [self showGateBackdrop];
    }];

    return YES;
}

- (void)showGateBackdrop {
    if (!_backdropVC) {
        _backdropVC = [[MDGateBackdropViewController alloc] init];
    }
    if (self.window.rootViewController != _backdropVC) {
        self.window.rootViewController = _backdropVC;
    }
}

- (void)showMainTabsAnimated:(BOOL)animated {
    MDShieldEnforceIntegrityOrTerminate(0x2002u);
    if (![[MDLicenseManager shared] isAuthorized]) return;

    if (!_tabController) {
        _tabController = [self buildMainTabController];
    }
    MDThemeApplyToTabBar(_tabController.tabBar);

    void (^swap)(void) = ^{
        self.window.rootViewController = self->_tabController;
    };
    if (animated && self.window.rootViewController != self->_tabController) {
        [UIView transitionWithView:self.window
                          duration:0.25
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:swap
                        completion:nil];
    } else {
        swap();
    }

    if (!_didRunAutoBoot && ESPPrefsBool(MD_OBF_STR("AutoBootOnLaunch"), NO)) {
        _didRunAutoBoot = YES;
        [MDLog appendLine:MD_OBF_STR("RUN Preparing the exploit at launch.")];
        kernelBootStartKernelOnly();
    }
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    (void)app;
    (void)options;
    return APIClientHandleOpenURL(url);
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    (void)application;
    MDShieldEnforceIntegrityOrTerminate(0x2003u);
    [[KeepAlive shared] start];
    dispatch_async(dispatch_get_main_queue(), ^{
        ESPPrefsSync();
        MDThemeLoadFromPrefs();
        if (@available(iOS 13.0, *)) {
            self.window.overrideUserInterfaceStyle = MDThemeUserInterfaceStyle();
        }
        if (self->_tabController) MDThemeApplyToTabBar(self->_tabController.tabBar);
        [[MDLicenseManager shared] refreshMetadataFromSDK];
    });
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    (void)application;
    [[KeepAlive shared] start];
}

- (void)application:(UIApplication *)application didDiscardSceneSessions:(NSSet<UISceneSession *> *)sceneSessions API_AVAILABLE(ios(13.0)) {
    (void)sceneSessions;
    if (application.openSessions.count == 0) {
        StopESPHost();
        SBoardTeardownOverlayForExit();
        SetHUDEnabled(NO);
        [[KeepAlive shared] stop];
    }
}

- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    StopESPHost();
    SBoardTeardownOverlayForExit();
    SetHUDEnabled(NO);
    [[KeepAlive shared] stop];
    terminus_kexploit_deinit();
}

@end
