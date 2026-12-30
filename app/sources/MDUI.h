#import <UIKit/UIKit.h>

// Shared UIKit chrome: SF Symbols, bundle image helpers, adaptive Rose-Chrome
// brand title view, adaptive fluid aura view, chrome gradient CTA button, and
// refined inset-grouped icon row cells.

#ifdef __cplusplus
extern "C" {
#endif

NS_ASSUME_NONNULL_BEGIN

UIImage *_Nullable MDUISymbol(NSString *symbolName, CGFloat pointSize, UIFontWeight weight);
UIImage *_Nullable MDUIImageNamed(NSString *baseName);
UIFont *MDUIMonoFont(CGFloat size, UIFontWeight weight);

// Standard adaptive frosted navigation bar matching Rose-Chrome & Alabaster/Obsidian.
void MDUIApplyNavigationBarStyle(UINavigationBar *navBar);

// Navigation bar title view displaying the metallic rose-chrome wordmark.
UIView *MDUIBrandTitleView(void);

// Adaptive fluid rose-obsidian wave artwork (swaps md_aura_light / md_aura_dark live).
@interface MDAdaptiveAuraView : UIImageView
@end

// Metallic Rose-Chrome gradient CTA button with subtle specular top border & spring press.
typedef NS_ENUM(NSInteger, MDChromeButtonTone) {
    MDChromeButtonToneAccent = 0,
    MDChromeButtonToneDanger,
    MDChromeButtonToneNeutral,
};

@interface MDChromeButton : UIButton
@property (nonatomic, assign) MDChromeButtonTone chromeTone;
- (void)applyTone:(MDChromeButtonTone)tone;
@end

@interface MDIconRowCell : UITableViewCell

@property (nonatomic, strong) UIView *iconTile;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UIImageView *chevronView;

- (void)applyIconNamed:(nullable NSString *)symbolName color:(nullable UIColor *)color;

- (void)applyTitle:(NSString *)title
          subtitle:(nullable NSString *)subtitle
             value:(nullable NSString *)value
       showsChevron:(BOOL)chevron
           tappable:(BOOL)tappable;

@end

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif
