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

@implementation MDGateBackdropViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDThemeBg();

    UIView *badge = [[UIView alloc] init];
    badge.backgroundColor = MDThemeAccentSoft(0.14f);
    badge.layer.cornerRadius = 18.0f;
    badge.layer.borderWidth = 1.0f;
    badge.layer.borderColor = MDThemeAccentSoft(0.28f).CGColor;
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:badge];

    UIImageView *icon = [[UIImageView alloc] initWithImage:MDUISymbol(@"shield.lefthalf.filled", 28.0f, UIFontWeightSemibold)];
    icon.tintColor = MDThemeAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [badge addSubview:icon];

    UILabel *title = [[UILabel alloc] init];
    title.text = MDBrandDisplayName();
    title.font = MDThemeFont(20.0f, UIFontWeightBold);
    title.textColor = MDThemeText();
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spin.color = MDThemeMuted();
    [spin startAnimating];
    spin.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:spin];

    [NSLayoutConstraint activateConstraints:@[
        [badge.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [badge.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-28.0f],
        [badge.widthAnchor constraintEqualToConstant:62.0f],
        [badge.heightAnchor constraintEqualToConstant:62.0f],

        [icon.centerXAnchor constraintEqualToAnchor:badge.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:28.0f],
        [icon.heightAnchor constraintEqualToConstant:28.0f],

        [title.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:12.0f],
        [title.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],

        [spin.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.0f],
        [spin.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    ]];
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
    self.window.backgroundColor = MDThemeBg();
    if (_tabController) MDThemeApplyToTabBar(_tabController.tabBar);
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
        gameNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Game"
                                                            image:MDUISymbol(@"gamecontroller.fill", 22.0f, UIFontWeightRegular)
                                                              tag:0];
        logNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Log"
                                                           image:MDUISymbol(@"terminal.fill", 22.0f, UIFontWeightRegular)
                                                             tag:1];
        settingsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Settings"
                                                                image:MDUISymbol(@"gearshape.fill", 22.0f, UIFontWeightRegular)
                                                                  tag:2];
    } else {
        gameNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Game" image:nil tag:0];
        logNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Log" image:nil tag:1];
        settingsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Settings" image:nil tag:2];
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

    MDShieldEnforceIntegrityOrTerminate("did_finish_launching");
    MDShieldStartWatchdog();

    MDResetAccentPrefs();
    MDThemeLoadFromPrefs();

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    self.window.backgroundColor = MDThemeBg();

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
        [MDLog appendLine:[NSString stringWithFormat:@"ERR License revoked: %@", reason]];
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
    MDShieldEnforceIntegrityOrTerminate("show_tabs");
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
        [MDLog appendLine:@"RUN Preparing the exploit at launch."];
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
    MDShieldEnforceIntegrityOrTerminate("become_active");
    [[KeepAlive shared] start];
    dispatch_async(dispatch_get_main_queue(), ^{
        ESPPrefsSync();
        MDThemeLoadFromPrefs();
        if (self->_tabController) MDThemeApplyToTabBar(self->_tabController.tabBar);
        [[MDLicenseManager shared] refreshMetadataFromSDK];
    });
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    (void)application;
    [[KeepAlive shared] start];
}

- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    StopESPHost();
    SBoardTeardownOverlayForExit();
    SetHUDEnabled(NO);
    terminus_kexploit_deinit();
}

@end
