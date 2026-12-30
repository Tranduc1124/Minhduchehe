#import <UIKit/UIKit.h>

// Adaptive Rose-Chrome & Obsidian/Alabaster design tokens.
// Automatically follows iOS system Light / Dark appearance via dynamic UIColors.

#ifdef __cplusplus
extern "C" {
#endif

extern NSString * const MDThemeDidChangeNotification;

void MDThemeLoadFromPrefs(void);
void MDThemeNotifyChanged(void);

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
