#import "MainApplicationDelegate.h"
#import "MainApplication.h"
#import "GameViewController.h"
#import "LogViewController.h"
#import "SettingsViewController.h"
#import "LicenseViewController.h"
#import "MDLicenseManager.h"
#import "MDDeviceUUID.h"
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

static void MDResetAccentPrefs(void) {
    if (ESPPrefsFloat(@"AppAccentMode", 0.0f) == 0.0f &&
        ESPPrefsFloat(@"AppAccentColorR", -1.0f) < 0.0f &&
        ESPPrefsFloat(@"AppAccentColorG", -1.0f) < 0.0f &&
        ESPPrefsFloat(@"AppAccentColorB", -1.0f) < 0.0f) {
        return;
    }
    ESPPrefsSetFloat(@"AppAccentMode", 0.0f);
    ESPPrefsSetFloat(@"AppAccentColorR", kMDThemeDefaultAccentR);
    ESPPrefsSetFloat(@"AppAccentColorG", kMDThemeDefaultAccentG);
    ESPPrefsSetFloat(@"AppAccentColorB", kMDThemeDefaultAccentB);
    ESPPrefsSync();
}

@implementation MainApplicationDelegate {
    UITabBarController *_tabController;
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
    if (!ESPRealSessionRunning() && ESPPrefsBool(@"App_LocalHUDState", NO)) {
        ESPPrefsSetBool(@"App_LocalHUDState", NO);
        ESPPrefsSync();
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(themeDidChange)
                                                 name:MDThemeDidChangeNotification
                                               object:nil];

    [self showLicenseScreenWithReason:nil autoVerify:NO];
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
        ESPPrefsSetBool(@"App_LocalHUDState", NO);
        ESPPrefsSync();
        [MDLog appendLine:[NSString stringWithFormat:@"ERR License revoked: %@", reason]];
        [self showLicenseScreenWithReason:reason autoVerify:NO];
    }];

    return YES;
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

    if (!_didRunAutoBoot && ESPPrefsBool(@"AutoBootOnLaunch", NO)) {
        _didRunAutoBoot = YES;
        [MDLog appendLine:@"RUN Preparing the exploit at launch."];
        kernelBootStartKernelOnly();
    }
}

- (void)showLicenseScreenWithReason:(NSString *)reason autoVerify:(BOOL)autoVerify {
    LicenseViewController *licVC = [[LicenseViewController alloc] init];
    licVC.autoCheckingSavedKey = autoVerify;
    licVC.allowManualDismiss = NO;
    if (reason.length > 0) {
        licVC.initialStatusMessage = reason;
        licVC.initialStatusIsError = YES;
    }

    __weak __typeof(self) weakSelf = self;
    licVC.onAuthorized = ^{
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self showMainTabsAnimated:YES];
    };

    if (self.window.rootViewController && self.window.rootViewController != licVC) {
        [UIView transitionWithView:self.window
                          duration:0.25
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{
            self.window.rootViewController = licVC;
        }
                        completion:nil];
    } else {
        self.window.rootViewController = licVC;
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
