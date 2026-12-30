#import <UIKit/UIKit.h>

// Adaptive Rose-Chrome & Obsidian/Alabaster design tokens.
// Automatically follows iOS system Light / Dark appearance via dynamic UIColors.

#ifdef __cplusplus
extern "C" {
#endif

extern NSString * const MDThemeDidChangeNotification;

typedef NS_ENUM(NSInteger, MDAppearanceMode) {
    MDAppearanceModeSystem = 0,
    MDAppearanceModeLight  = 1,
    MDAppearanceModeDark   = 2,
};

typedef NS_ENUM(NSInteger, MDLanguageMode) {
    MDLanguageModeEnglish    = 0,
    MDLanguageModeVietnamese = 1,
};

void MDThemeLoadFromPrefs(void);
void MDThemeNotifyChanged(void);

MDAppearanceMode MDThemeAppearanceMode(void);
void MDThemeSetAppearanceMode(MDAppearanceMode mode);
UIUserInterfaceStyle MDThemeUserInterfaceStyle(void) API_AVAILABLE(ios(13.0));

MDLanguageMode MDThemeLanguageMode(void);
void MDThemeSetLanguageMode(MDLanguageMode mode);
BOOL MDThemeIsVietnamese(void);
NSString *MDText(NSString *en, NSString *vi);

BOOL MDThemeIsLight(void);
int MDThemeAccentMode(void);

// Core surfaces & typography
UIColor *MDThemeBg(void);
UIColor *MDThemePanel(void);
UIColor *MDThemePanel2(void);
UIColor *MDThemeLine(void);
UIColor *MDThemeText(void);
UIColor *MDThemeMuted(void);

// Rose-Chrome brand accent & metallic gradient stops
UIColor *MDThemeAccent(void);
UIColor *MDThemeAccentSoft(CGFloat alpha);
UIColor *MDThemeAccentGradientStart(void);
UIColor *MDThemeAccentGradientEnd(void);
UIColor *MDThemeBlush(void);

// Console surfaces
UIColor *MDThemeConsoleBg(void);
UIColor *MDThemeConsoleCard(void);

// Harmonized semantic accents
UIColor *MDThemeBlue(void);
UIColor *MDThemeOrange(void);
UIColor *MDThemeRed(void);
UIColor *MDThemeGreen(void);
UIColor *MDThemeTeal(void);
UIColor *MDThemePurple(void);

UIFont *MDThemeFont(CGFloat size, UIFontWeight weight);

// Default rose-chrome accent synced with legacy prefs.
extern const float kMDThemeDefaultAccentR;
extern const float kMDThemeDefaultAccentG;
extern const float kMDThemeDefaultAccentB;

// Tab bar chrome.
void MDThemeApplyToTabBar(UITabBar *tabBar);

#ifdef __cplusplus
}
#endif
