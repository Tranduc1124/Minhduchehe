#import "MDTheme.h"
#import "ESPPrefs.h"
#import "MDShield.h"

NSString * const MDThemeDidChangeNotification = @"MDThemeDidChangeNotification";

// Signature Sakura Rose-Chrome accent (#E87CA6) synced with legacy prefs.
const float kMDThemeDefaultAccentR = 0.910f;
const float kMDThemeDefaultAccentG = 0.486f;
const float kMDThemeDefaultAccentB = 0.651f;

static int g_accentMode = 0;
static MDAppearanceMode g_appearanceMode = MDAppearanceModeSystem;
static MDLanguageMode g_languageMode = MDLanguageModeEnglish;

static UIColor *MDHex(uint32_t rgb, CGFloat alpha) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:alpha];
}

static UIColor *MDDynamic(uint32_t lightHex, CGFloat lightAlpha,
                          uint32_t darkHex, CGFloat darkAlpha) {
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return MDHex(darkHex, darkAlpha);
            }
            return MDHex(lightHex, lightAlpha);
        }];
    }
    return MDHex(lightHex, lightAlpha);
}

void MDThemeLoadFromPrefs(void) {
    g_accentMode = 0;
    NSInteger appRaw = (NSInteger)llroundf(ESPPrefsFloat(MD_OBF_STR("AppAppearanceMode"), 0.0f));
    if (appRaw < MDAppearanceModeSystem || appRaw > MDAppearanceModeDark) {
        appRaw = MDAppearanceModeSystem;
    }
    g_appearanceMode = (MDAppearanceMode)appRaw;

    NSInteger langRaw = (NSInteger)llroundf(ESPPrefsFloat(MD_OBF_STR("AppLanguageMode"), 0.0f));
    if (langRaw < MDLanguageModeEnglish || langRaw > MDLanguageModeVietnamese) {
        langRaw = MDLanguageModeEnglish;
    }
    g_languageMode = (MDLanguageMode)langRaw;
}

void MDThemeNotifyChanged(void) {
    MDThemeLoadFromPrefs();
    [[NSNotificationCenter defaultCenter] postNotificationName:MDThemeDidChangeNotification object:nil];
}

MDAppearanceMode MDThemeAppearanceMode(void) {
    MDThemeLoadFromPrefs();
    return g_appearanceMode;
}

void MDThemeSetAppearanceMode(MDAppearanceMode mode) {
    if (mode < MDAppearanceModeSystem || mode > MDAppearanceModeDark) {
        mode = MDAppearanceModeSystem;
    }
    g_appearanceMode = mode;
    ESPPrefsSetFloat(MD_OBF_STR("AppAppearanceMode"), (float)mode);
    ESPPrefsSync();
    MDThemeNotifyChanged();
}

UIUserInterfaceStyle MDThemeUserInterfaceStyle(void) {
    MDAppearanceMode mode = MDThemeAppearanceMode();
    if (mode == MDAppearanceModeLight) return UIUserInterfaceStyleLight;
    if (mode == MDAppearanceModeDark)  return UIUserInterfaceStyleDark;
    return UIUserInterfaceStyleUnspecified;
}

MDLanguageMode MDThemeLanguageMode(void) {
    MDThemeLoadFromPrefs();
    return g_languageMode;
}

void MDThemeSetLanguageMode(MDLanguageMode mode) {
    if (mode < MDLanguageModeEnglish || mode > MDLanguageModeVietnamese) {
        mode = MDLanguageModeEnglish;
    }
    g_languageMode = mode;
    ESPPrefsSetFloat(MD_OBF_STR("AppLanguageMode"), (float)mode);
    ESPPrefsSync();
    MDThemeNotifyChanged();
}

BOOL MDThemeIsVietnamese(void) {
    return MDThemeLanguageMode() == MDLanguageModeVietnamese;
}

NSString *MDText(NSString *en, NSString *vi) {
    return MDThemeIsVietnamese() ? (vi ?: en) : (en ?: vi);
}

BOOL MDThemeIsLight(void) {
    MDAppearanceMode mode = MDThemeAppearanceMode();
    if (mode == MDAppearanceModeLight) return YES;
    if (mode == MDAppearanceModeDark)  return NO;
    if (@available(iOS 13.0, *)) {
        return [UITraitCollection currentTraitCollection].userInterfaceStyle != UIUserInterfaceStyleDark;
    }
    return YES;
}

int MDThemeAccentMode(void) { return g_accentMode; }

// Alabaster Pearl (#F2F0EE) <-> Deep Obsidian (#0D0B0F)
UIColor *MDThemeBg(void)          { return MDDynamic(0xF2F0EE, 1.0f, 0x0D0B0F, 1.0f); }
UIColor *MDThemePanel(void)       { return MDDynamic(0xFFFFFF, 1.0f, 0x17141B, 1.0f); }
UIColor *MDThemePanel2(void)      { return MDDynamic(0xECE7EA, 1.0f, 0x221C27, 1.0f); }
UIColor *MDThemeLine(void)        { return MDDynamic(0xE2D7DD, 0.90f, 0x352A3B, 0.92f); }
UIColor *MDThemeText(void)        { return MDDynamic(0x161217, 1.0f, 0xF6F2F4, 1.0f); }
UIColor *MDThemeMuted(void)       { return MDDynamic(0x72666F, 1.0f, 0xA0939E, 1.0f); }

// Liquid Rose-Chrome (#D8568A light / #F592B8 dark)
UIColor *MDThemeAccent(void)      { return MDDynamic(0xD8568A, 1.0f, 0xF592B8, 1.0f); }
UIColor *MDThemeAccentSoft(CGFloat alpha) {
    return MDDynamic(0xE4719F, alpha, 0xF79AC0, alpha);
}
UIColor *MDThemeAccentGradientStart(void) { return MDDynamic(0xF28BB3, 1.0f, 0xFCA7C7, 1.0f); }
UIColor *MDThemeAccentGradientEnd(void)   { return MDDynamic(0xC9477D, 1.0f, 0xD9598E, 1.0f); }
UIColor *MDThemeBlush(void)       { return MDDynamic(0xF6AFC9, 1.0f, 0xF8B8D0, 1.0f); }

// Adaptive console surfaces
UIColor *MDThemeConsoleBg(void)   { return MDDynamic(0xF9F7F8, 1.0f, 0x0F0C12, 1.0f); }
UIColor *MDThemeConsoleCard(void) { return MDDynamic(0xFFFFFF, 1.0f, 0x1A1520, 1.0f); }

// Harmonized semantic accents
UIColor *MDThemeBlue(void)   { return MDDynamic(0x4A73E8, 1.0f, 0x7BA4FF, 1.0f); }
UIColor *MDThemeGreen(void)  { return MDDynamic(0x169E68, 1.0f, 0x3FD88F, 1.0f); }
UIColor *MDThemeOrange(void) { return MDDynamic(0xDC7E22, 1.0f, 0xF7AA4D, 1.0f); }
UIColor *MDThemeRed(void)    { return MDDynamic(0xD93855, 1.0f, 0xFF627B, 1.0f); }
UIColor *MDThemeTeal(void)   { return MDDynamic(0x1794A6, 1.0f, 0x4DD0DF, 1.0f); }
UIColor *MDThemePurple(void) { return MDDynamic(0x824FE6, 1.0f, 0xB28BFF, 1.0f); }

UIFont *MDThemeFont(CGFloat size, UIFontWeight weight) {
    return [UIFont systemFontOfSize:size weight:weight];
}

void MDThemeApplyToTabBar(UITabBar *tabBar) {
    if (!tabBar) return;
    MDThemeLoadFromPrefs();
    tabBar.translucent = YES;
    tabBar.tintColor = MDThemeAccent();
    if ([tabBar respondsToSelector:@selector(setUnselectedItemTintColor:)]) {
        tabBar.unselectedItemTintColor = MDThemeMuted();
    }
    tabBar.barTintColor = MDThemePanel();
    tabBar.backgroundColor = [UIColor clearColor];

    Class appearanceCls = NSClassFromString(@"UITabBarAppearance");
    if (!appearanceCls) return;
    id app = [[appearanceCls alloc] init];
    if ([app respondsToSelector:@selector(configureWithDefaultBackground)]) {
        [app configureWithDefaultBackground];
    }
    if ([app respondsToSelector:@selector(setBackgroundColor:)]) {
        [app setBackgroundColor:[MDThemePanel() colorWithAlphaComponent:0.88f]];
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
