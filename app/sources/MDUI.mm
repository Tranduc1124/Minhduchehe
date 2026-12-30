#import "MDUI.h"
#import "MDTheme.h"
#import "MDBrand.h"

#import <QuartzCore/QuartzCore.h>

UIImage *MDUISymbol(NSString *symbolName, CGFloat pointSize, UIFontWeight weight) {
    if (symbolName.length == 0 || pointSize <= 0) return nil;
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:pointSize
                                                           weight:(UIImageSymbolWeight)weight];
        UIImage *img = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
        return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    return nil;
}

UIImage *MDUIImageNamed(NSString *baseName) {
    if (baseName.length == 0) return nil;
    UIImage *img = [UIImage imageNamed:baseName];
    if (img) return img;
    for (NSString *ext in @[ @"png", @"webp", @"jpg" ]) {
        NSString *path = [[NSBundle mainBundle] pathForResource:baseName ofType:ext];
        if (path.length) {
            img = [UIImage imageWithContentsOfFile:path];
            if (img) return img;
        }
    }
    return nil;
}

UIFont *MDUIMonoFont(CGFloat size, UIFontWeight weight) {
    return [UIFont monospacedSystemFontOfSize:size weight:weight];
}

void MDUIApplyNavigationBarStyle(UINavigationBar *navBar) {
    if (!navBar) return;
    navBar.translucent = YES;
    navBar.barTintColor = MDThemePanel();
    navBar.tintColor = MDThemeAccent();
    navBar.prefersLargeTitles = NO;

    Class appearanceCls = NSClassFromString(@"UINavigationBarAppearance");
    if (appearanceCls) {
        id app = [[appearanceCls alloc] init];
        if ([app respondsToSelector:@selector(configureWithDefaultBackground)]) {
            [app configureWithDefaultBackground];
        }
        if ([app respondsToSelector:@selector(setBackgroundColor:)]) {
            [app setBackgroundColor:[MDThemePanel() colorWithAlphaComponent:0.86f]];
        }
        if ([app respondsToSelector:@selector(setShadowColor:)]) {
            [app setShadowColor:MDThemeLine()];
        }
        @try {
            NSDictionary *titleAttrs = @{
                NSForegroundColorAttributeName: MDThemeText(),
                NSFontAttributeName: MDThemeFont(17.0f, UIFontWeightSemibold)
            };
            [app setValue:titleAttrs forKey:@"titleTextAttributes"];
        } @catch (__unused NSException *e) {}
        if ([navBar respondsToSelector:@selector(setStandardAppearance:)]) {
            [navBar setValue:app forKey:@"standardAppearance"];
        }
        if ([navBar respondsToSelector:NSSelectorFromString(@"setScrollEdgeAppearance:")]) {
            @try { [navBar setValue:app forKey:@"scrollEdgeAppearance"]; } @catch (__unused NSException *e) {}
        }
        if ([navBar respondsToSelector:NSSelectorFromString(@"setCompactAppearance:")]) {
            @try { [navBar setValue:app forKey:@"compactAppearance"]; } @catch (__unused NSException *e) {}
        }
    }
}

UIView *MDUIBrandTitleView(void) {
    UIImage *wm = MDUIImageNamed(@"md_wordmark");
    if (!wm) {
        UILabel *fallback = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 120, 28)];
        fallback.text = MDBrandDisplayName();
        fallback.font = MDThemeFont(18.0f, UIFontWeightBold);
        fallback.textColor = MDThemeText();
        fallback.textAlignment = NSTextAlignmentCenter;
        return fallback;
    }

    UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0.0f, 0.0f, 124.0f, 28.0f)];
    wrap.backgroundColor = [UIColor clearColor];

    UIImageView *iv = [[UIImageView alloc] initWithImage:wm];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.frame = CGRectMake(6.0f, 2.0f, 112.0f, 24.0f);
    iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    iv.layer.shadowColor = MDThemeBlush().CGColor;
    iv.layer.shadowOpacity = 0.25f;
    iv.layer.shadowRadius = 6.0f;
    iv.layer.shadowOffset = CGSizeZero;
    [wrap addSubview:iv];
    return wrap;
}

#pragma mark - MDAdaptiveAuraView

@implementation MDAdaptiveAuraView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.contentMode = UIViewContentModeScaleAspectFill;
    self.clipsToBounds = YES;
    self.userInteractionEnabled = NO;
    [self syncArtwork];
    return self;
}

- (void)syncArtwork {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    UIImage *img = MDUIImageNamed(isDark ? @"md_aura_dark" : @"md_aura_light");
    if (!img) img = MDUIImageNamed(@"md_aura_light");
    self.image = img;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self syncArtwork];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncArtwork];
}

@end

#pragma mark - MDChromeButton

@implementation MDChromeButton {
    CAGradientLayer *_gradLayer;
    CALayer *_rimLayer;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.layer.cornerRadius = 15.0f;
    self.titleLabel.font = MDThemeFont(16.0f, UIFontWeightBold);
    self.adjustsImageWhenHighlighted = NO;

    _gradLayer = [CAGradientLayer layer];
    _gradLayer.startPoint = CGPointMake(0.0f, 0.0f);
    _gradLayer.endPoint = CGPointMake(1.0f, 1.0f);
    _gradLayer.cornerRadius = 15.0f;
    [self.layer insertSublayer:_gradLayer atIndex:0];

    _rimLayer = [CALayer layer];
    _rimLayer.cornerRadius = 15.0f;
    _rimLayer.borderWidth = 1.0f;
    [self.layer addSublayer:_rimLayer];

    _chromeTone = MDChromeButtonToneAccent;
    [self syncVisuals];
    return self;
}

- (void)applyTone:(MDChromeButtonTone)tone {
    _chromeTone = tone;
    [self syncVisuals];
}

- (void)syncVisuals {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if (_chromeTone == MDChromeButtonToneAccent) {
        UIColor *c0 = [MDThemeAccentGradientStart() resolvedColorWithTraitCollection:self.traitCollection];
        UIColor *c1 = [MDThemeAccentGradientEnd() resolvedColorWithTraitCollection:self.traitCollection];
        _gradLayer.colors = @[ (id)c0.CGColor, (id)c1.CGColor ];
        _gradLayer.hidden = NO;
        self.backgroundColor = [UIColor clearColor];
        [self setTitleColor:(isDark ? [UIColor colorWithRed:0.08f green:0.05f blue:0.08f alpha:1.0f]
                                    : [UIColor whiteColor])
                   forState:UIControlStateNormal];
        _rimLayer.borderColor = [UIColor colorWithWhite:1.0f alpha:(isDark ? 0.32f : 0.28f)].CGColor;
        self.layer.shadowColor = c1.CGColor;
        self.layer.shadowOpacity = isDark ? 0.42f : 0.32f;
        self.layer.shadowRadius = 14.0f;
        self.layer.shadowOffset = CGSizeMake(0.0f, 6.0f);
    } else if (_chromeTone == MDChromeButtonToneDanger) {
        UIColor *c0 = isDark ? [UIColor colorWithRed:1.00f green:0.42f blue:0.51f alpha:1.0f]
                             : [UIColor colorWithRed:0.91f green:0.27f blue:0.39f alpha:1.0f];
        UIColor *c1 = isDark ? [UIColor colorWithRed:0.84f green:0.22f blue:0.34f alpha:1.0f]
                             : [UIColor colorWithRed:0.76f green:0.17f blue:0.29f alpha:1.0f];
        _gradLayer.colors = @[ (id)c0.CGColor, (id)c1.CGColor ];
        _gradLayer.hidden = NO;
        self.backgroundColor = [UIColor clearColor];
        [self setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _rimLayer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.24f].CGColor;
        self.layer.shadowColor = c1.CGColor;
        self.layer.shadowOpacity = 0.30f;
        self.layer.shadowRadius = 12.0f;
        self.layer.shadowOffset = CGSizeMake(0.0f, 5.0f);
    } else {
        _gradLayer.hidden = YES;
        self.backgroundColor = MDThemePanel2();
        [self setTitleColor:MDThemeText() forState:UIControlStateNormal];
        [self setTitleColor:MDThemeMuted() forState:UIControlStateDisabled];
        UIColor *line = [MDThemeLine() resolvedColorWithTraitCollection:self.traitCollection];
        _rimLayer.borderColor = line.CGColor;
        self.layer.shadowOpacity = 0.0f;
    }

    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _gradLayer.frame = self.bounds;
    _rimLayer.frame = self.bounds;
    [CATransaction commit];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncVisuals];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.14
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.975f, 0.975f) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.90f : 1.0f;
    } completion:nil];
}

@end

#pragma mark - MDIconRowCell

static const CGFloat kTileSize = 34.0f;
static const CGFloat kTilePad = 16.0f;
static const CGFloat kTileGap = 12.0f;
static const CGFloat kChevronW = 8.0f;
static const CGFloat kChevronGap = 8.0f;
static const CGFloat kMinRowHeight = 56.0f;

@implementation MDIconRowCell {
    UIStackView *_textStack;
    UIView *_spacer;
    UIColor *_tileAccent;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)ident {
    self = [super initWithStyle:style reuseIdentifier:ident];
    if (!self) return nil;

    self.backgroundColor = MDThemePanel();
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    _iconTile = [[UIView alloc] initWithFrame:CGRectZero];
    _iconTile.userInteractionEnabled = NO;
    _iconTile.layer.cornerRadius = 10.0f;
    _iconTile.layer.borderWidth = 1.0f;
    _iconTile.clipsToBounds = YES;
    _iconTile.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_iconTile];

    _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.userInteractionEnabled = NO;
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [_iconTile addSubview:_iconView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = MDThemeFont(15.5f, UIFontWeightSemibold);
    _titleLabel.textColor = MDThemeText();
    _titleLabel.numberOfLines = 1;

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = MDThemeFont(12.5f, UIFontWeightRegular);
    _subtitleLabel.textColor = MDThemeMuted();
    _subtitleLabel.numberOfLines = 3;

    _textStack = [[UIStackView alloc] initWithArrangedSubviews:@[ _titleLabel, _subtitleLabel ]];
    _textStack.axis = UILayoutConstraintAxisVertical;
    _textStack.spacing = 2.0f;
    _textStack.alignment = UIStackViewAlignmentFill;
    _textStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_textStack];

    _spacer = [[UIView alloc] initWithFrame:CGRectZero];
    _spacer.translatesAutoresizingMaskIntoConstraints = NO;
    [_textStack addArrangedSubview:_spacer];
    [_spacer setContentHuggingPriority:UILayoutPriorityDefaultLow - 1
                      forAxis:UILayoutConstraintAxisHorizontal];
    [_spacer setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                           forAxis:UILayoutConstraintAxisHorizontal];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = MDThemeFont(13.5f, UIFontWeightMedium);
    _valueLabel.textColor = MDThemeMuted();
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.numberOfLines = 1;
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_valueLabel];

    _chevronView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _chevronView.image = MDUISymbol(@"chevron.right", 12.0f, UIFontWeightSemibold);
    _chevronView.tintColor = [MDThemeMuted() colorWithAlphaComponent:0.55f];
    _chevronView.contentMode = UIViewContentModeScaleAspectFit;
    _chevronView.userInteractionEnabled = NO;
    _chevronView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_chevronView];

    [self buildConstraints];
    return self;
}

- (void)buildConstraints {
    UILayoutGuide *guide = self.contentView.layoutMarginsGuide;
    self.contentView.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(11.0f, kTilePad, 11.0f, kTilePad);

    [NSLayoutConstraint activateConstraints:@[
        [_iconTile.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
        [_iconTile.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_iconTile.widthAnchor constraintEqualToConstant:kTileSize],
        [_iconTile.heightAnchor constraintEqualToConstant:kTileSize],

        [_iconView.centerXAnchor constraintEqualToAnchor:_iconTile.centerXAnchor],
        [_iconView.centerYAnchor constraintEqualToAnchor:_iconTile.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:16.5f],
        [_iconView.heightAnchor constraintEqualToConstant:16.5f],

        [_textStack.leadingAnchor constraintEqualToAnchor:_iconTile.trailingAnchor constant:kTileGap],
        [_textStack.topAnchor constraintEqualToAnchor:guide.topAnchor],
        [_textStack.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor],

        [_chevronView.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
        [_chevronView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_chevronView.widthAnchor constraintEqualToConstant:kChevronW],
        [_chevronView.heightAnchor constraintGreaterThanOrEqualToConstant:12.0f],

        [_valueLabel.trailingAnchor constraintEqualToAnchor:_chevronView.leadingAnchor
                                                  constant:-kChevronGap],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_textStack.trailingAnchor constraintLessThanOrEqualToAnchor:_valueLabel.leadingAnchor
                                                            constant:-8.0f],

        [self.contentView.heightAnchor constraintGreaterThanOrEqualToConstant:kMinRowHeight],
    ]];
}

- (void)syncTileBorder {
    UIColor *c = _tileAccent ?: MDThemeAccent();
    UIColor *resolved = [c resolvedColorWithTraitCollection:self.traitCollection];
    _iconTile.backgroundColor = [resolved colorWithAlphaComponent:0.14f];
    _iconTile.layer.borderColor = [resolved colorWithAlphaComponent:0.24f].CGColor;
    _iconView.tintColor = resolved;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncTileBorder];
}

- (void)applyIconNamed:(NSString *)symbolName color:(UIColor *)color {
    _tileAccent = color ?: MDThemeAccent();
    _iconView.image = symbolName.length ? MDUISymbol(symbolName, 15.5f, UIFontWeightSemibold) : nil;
    [self syncTileBorder];
}

- (void)applyTitle:(NSString *)title
          subtitle:(NSString *)subtitle
             value:(NSString *)value
       showsChevron:(BOOL)chevron
           tappable:(BOOL)tappable {
    _titleLabel.text = title;
    _titleLabel.textColor = MDThemeText();
    _subtitleLabel.text = subtitle;
    _subtitleLabel.hidden = (subtitle.length == 0);
    _valueLabel.text = value;
    _valueLabel.hidden = (value.length == 0);
    _chevronView.hidden = !chevron;
    _spacer.hidden = !chevron;
    self.selectionStyle = tappable ? UITableViewCellSelectionStyleDefault
                                   : UITableViewCellSelectionStyleNone;
    self.userInteractionEnabled = tappable;
    [self setNeedsLayout];
}

- (void)setHighlighted:(BOOL)highlighted animated:(BOOL)animated {
    [super setHighlighted:highlighted animated:animated];
    self.contentView.alpha = highlighted ? 0.68f : 1.0f;
}

@end
