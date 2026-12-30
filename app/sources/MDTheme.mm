#import "MDTheme.h"
#import "ESPPrefs.h"

NSString * const MDThemeDidChangeNotification = @"MDThemeDidChangeNotification";

// Preserved defaults for legacy accent prefs synced with in-game menu.
const float kMDThemeDefaultAccentR = 0.208f;
const float kMDThemeDefaultAccentG = 0.827f;
const float kMDThemeDefaultAccentB = 0.604f;

static int g_accentMode = 0;
// Emerald mint (#10B981) tuned for high contrast on white light surfaces.
static float g_ar = 0.063f;
static float g_ag = 0.725f;
static float g_ab = 0.506f;

static UIColor *MDHex(uint32_t rgb, CGFloat alpha) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:alpha];
}

void MDThemeLoadFromPrefs(void) {
    g_accentMode = 0;
    g_ar = 0.063f;
    g_ag = 0.725f;
    g_ab = 0.506f;
}

void MDThemeNotifyChanged(void) {
    MDThemeLoadFromPrefs();
    [[NSNotificationCenter defaultCenter] postNotificationName:MDThemeDidChangeNotification object:nil];
}

BOOL MDThemeIsLight(void) { return YES; }
int MDThemeAccentMode(void) { return g_accentMode; }

UIColor *MDThemeBg(void)     { return MDHex(0xF4F6F9, 1.0f); }
UIColor *MDThemePanel(void)  { return MDHex(0xFFFFFF, 1.0f); }
UIColor *MDThemePanel2(void) { return MDHex(0xEDF1F5, 1.0f); }
UIColor *MDThemeLine(void)   { return MDHex(0xDCE3EC, 0.9f); }
UIColor *MDThemeText(void)   { return MDHex(0x0F172A, 1.0f); }
UIColor *MDThemeMuted(void)  { return MDHex(0x64748B, 1.0f); }

UIColor *MDThemeAccent(void) {
    return [UIColor colorWithRed:g_ar green:g_ag blue:g_ab alpha:1.0f];
}

UIColor *MDThemeAccentSoft(CGFloat alpha) {
    return [UIColor colorWithRed:g_ar green:g_ag blue:g_ab alpha:alpha];
}

UIColor *MDThemeBlue(void)   { return MDHex(0x2563EB, 1.0f); }
UIColor *MDThemeGreen(void)  { return MDHex(0x16A34A, 1.0f); }
UIColor *MDThemeOrange(void) { return MDHex(0xF59E0B, 1.0f); }
UIColor *MDThemeRed(void)    { return MDHex(0xEF4444, 1.0f); }
UIColor *MDThemeTeal(void)   { return MDHex(0x0891B2, 1.0f); }
UIColor *MDThemePurple(void) { return MDHex(0x7C3AED, 1.0f); }

UIFont *MDThemeFont(CGFloat size, UIFontWeight weight) {
    return [UIFont systemFontOfSize:size weight:weight];
}

void MDThemeApplyToTabBar(UITabBar *tabBar) {
    if (!tabBar) return;
    MDThemeLoadFromPrefs();
    tabBar.translucent = NO;
    tabBar.tintColor = MDThemeAccent();
    if ([tabBar respondsToSelector:@selector(setUnselectedItemTintColor:)]) {
        tabBar.unselectedItemTintColor = MDThemeMuted();
    }
    tabBar.barTintColor = MDThemePanel();
    tabBar.backgroundColor = MDThemePanel();

    Class appearanceCls = NSClassFromString(@"UITabBarAppearance");
    if (!appearanceCls) return;
    id app = [[appearanceCls alloc] init];
    if ([app respondsToSelector:@selector(configureWithOpaqueBackground)]) {
        [app configureWithOpaqueBackground];
    }
    if ([app respondsToSelector:@selector(setBackgroundColor:)]) {
        [app setBackgroundColor:MDThemePanel()];
    }
    if ([app respondsToSelector:@selector(setShadowColor:)]) {
        [app setShadowColor:MDThemeLine()];
    }
    UIColor *sel = MDThemeAccent();
    UIColor *uns = MDThemeMuted();
    NSDictionary *unsAttr = @{
        NSForegroundColorAttributeName: uns,
        NSFontAttributeName: MDThemeFont(10.5f, UIFontWeightMedium)
    };
    NSDictionary *selAttr = @{
        NSForegroundColorAttributeName: sel,
        NSFontAttributeName: MDThemeFont(10.5f, UIFontWeightSemibold)
    };
    @try {
        id stacked = [app valueForKey:@"stackedLayoutAppearance"];
        id normal = [stacked valueForKey:@"normal"];
        id selected = [stacked valueForKey:@"selected"];
        [normal setValue:uns forKey:@"iconColor"];
        [normal setValue:unsAttr forKey:@"titleTextAttributes"];
        [selected setValue:sel forKey:@"iconColor"];
        [selected setValue:selAttr forKey:@"titleTextAttributes"];
    } @catch (__unused NSException *e) {}
    if ([tabBar respondsToSelector:@selector(setStandardAppearance:)]) {
        [tabBar setValue:app forKey:@"standardAppearance"];
    }
    if ([tabBar respondsToSelector:NSSelectorFromString(@"setScrollEdgeAppearance:")]) {
        @try { [tabBar setValue:app forKey:@"scrollEdgeAppearance"]; } @catch (__unused NSException *e) {}
    }
}
