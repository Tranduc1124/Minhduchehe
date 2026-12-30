#import "GameViewController.h"
#import "BootLogViewController.h"
#import "GamePickerViewController.h"
#import "ESPAimViewController.h"
#import "LaunchOptionsViewController.h"
#import "MainApplicationDelegate.h"
#import "MDLicenseManager.h"
#import "MDBrand.h"
#import "MDShield.h"
#import "APIClient.h"
#import "MDLog.h"
#import "KernelBoot.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "HUDHelper.h"
#import "ESPPrefs.h"
#import "GameOffsets.h"
#import "roothide/varCleanController.h"
#import "../KernelBoot.h"
#import "../../remote/SpringBoardOverlay.h"

#import <QuartzCore/QuartzCore.h>
#import <math.h>

@interface MDQuickRowButton : UIControl
@property (nonatomic, strong) UIView *iconTile;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UIImageView *chevronView;
- (instancetype)initWithIcon:(NSString *)symbol color:(UIColor *)color title:(NSString *)title;
- (void)setValueText:(NSString *)value color:(nullable UIColor *)color;
@end

@implementation MDQuickRowButton {
    UIColor *_accentColor;
}

- (instancetype)initWithIcon:(NSString *)symbol color:(UIColor *)color title:(NSString *)title {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    _accentColor = color ?: MDThemeAccent();

    _iconTile = [[UIView alloc] init];
    _iconTile.layer.cornerRadius = 10.0f;
    _iconTile.layer.borderWidth = 1.0f;
    _iconTile.userInteractionEnabled = NO;
    _iconTile.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_iconTile];

    _iconView = [[UIImageView alloc] initWithImage:MDUISymbol(symbol, 15.0f, UIFontWeightSemibold)];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.userInteractionEnabled = NO;
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [_iconTile addSubview:_iconView];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = title;
    _titleLabel.font = MDThemeFont(15.5f, UIFontWeightSemibold);
    _titleLabel.textColor = MDThemeText();
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_titleLabel];

    _valueLabel = [[UILabel alloc] init];
    _valueLabel.font = MDThemeFont(13.5f, UIFontWeightMedium);
    _valueLabel.textColor = MDThemeMuted();
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.userInteractionEnabled = NO;
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_valueLabel];

    _chevronView = [[UIImageView alloc] initWithImage:MDUISymbol(@"chevron.right", 12.0f, UIFontWeightSemibold)];
    _chevronView.tintColor = [MDThemeMuted() colorWithAlphaComponent:0.55f];
    _chevronView.contentMode = UIViewContentModeScaleAspectFit;
    _chevronView.userInteractionEnabled = NO;
    _chevronView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_chevronView];

    [NSLayoutConstraint activateConstraints:@[
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:58.0f],

        [_iconTile.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0f],
        [_iconTile.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_iconTile.widthAnchor constraintEqualToConstant:34.0f],
        [_iconTile.heightAnchor constraintEqualToConstant:34.0f],

        [_iconView.centerXAnchor constraintEqualToAnchor:_iconTile.centerXAnchor],
        [_iconView.centerYAnchor constraintEqualToAnchor:_iconTile.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:16.5f],
        [_iconView.heightAnchor constraintEqualToConstant:16.5f],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconTile.trailingAnchor constant:12.0f],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [_chevronView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0f],
        [_chevronView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_chevronView.widthAnchor constraintEqualToConstant:8.0f],

        [_valueLabel.trailingAnchor constraintEqualToAnchor:_chevronView.leadingAnchor constant:-8.0f],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_valueLabel.leadingAnchor constant:-8.0f],
    ]];

    [self syncTileVisuals];
    return self;
}

- (void)syncTileVisuals {
    UIColor *resolved = [_accentColor resolvedColorWithTraitCollection:self.traitCollection];
    _iconTile.backgroundColor = [resolved colorWithAlphaComponent:0.14f];
    _iconTile.layer.borderColor = [resolved colorWithAlphaComponent:0.24f].CGColor;
    _iconView.tintColor = resolved;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncTileVisuals];
}

- (void)setValueText:(NSString *)value color:(UIColor *)color {
    _valueLabel.text = value;
    _valueLabel.textColor = color ?: MDThemeMuted();
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? MDThemePanel2() : [UIColor clearColor];
}

@end

@interface GameViewController ()
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *heroCard;
@property (nonatomic, strong) UIView *heroClipContainer;
@property (nonatomic, strong) MDAdaptiveAuraView *heroAuraView;
@property (nonatomic, strong) UIView *statusPill;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusPillLabel;
@property (nonatomic, strong) UILabel *metaBadgeLabel;
@property (nonatomic, strong) UIView *brandIconWrap;
@property (nonatomic, strong) UIImageView *brandIconImg;
@property (nonatomic, strong) UIView *stateBadge;
@property (nonatomic, strong) UIImageView *stateBadgeIcon;
@property (nonatomic, strong) UILabel *heroTitleLabel;
@property (nonatomic, strong) UILabel *heroSubtitleLabel;
@property (nonatomic, strong) UIView *targetTile;
@property (nonatomic, strong) UIView *licenseTile;
@property (nonatomic, strong) UILabel *targetValueLabel;
@property (nonatomic, strong) UILabel *licenseValueLabel;
@property (nonatomic, strong) MDChromeButton *primaryBtn;
@property (nonatomic, strong) UIActivityIndicatorView *primarySpinner;

@property (nonatomic, strong) UIView *cfgCard;
@property (nonatomic, strong) MDQuickRowButton *targetRow;
@property (nonatomic, strong) MDQuickRowButton *espAimRow;
@property (nonatomic, strong) MDQuickRowButton *launchRow;

@property (nonatomic, strong) UIColor *currentStateColor;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) NSInteger hudRequestSerial;
@property (nonatomic, assign) CFTimeInterval pendingHUDEnableUntil;
@end

@implementation GameViewController {
    UILabel *_targetHdrLabel;
    UILabel *_licHdrLabel;
    UILabel *_cfgHdrLabel;
    id _themeObserver;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.title = MDBrandDisplayName();
    self.navigationItem.titleView = MDUIBrandTitleView();
    self.view.backgroundColor = MDThemeBg();
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);

    _hudRequestSerial = 0;
    _pendingHUDEnableUntil = 0;
    _currentStateColor = MDThemeMuted();

    UIBarButtonItem *logBtn = [[UIBarButtonItem alloc] initWithImage:MDUISymbol(@"terminal", 17.0f, UIFontWeightSemibold)
                                                               style:UIBarButtonItemStylePlain
                                                              target:self
                                                              action:@selector(openLogSheet)];
    self.navigationItem.rightBarButtonItem = logBtn;

    [self buildLayout];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appBecameActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    __weak __typeof(self) weakSelf = self;
    _themeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:MDThemeDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        __strong __typeof(weakSelf) s = weakSelf;
        if (!s) return;
        MDUIApplyNavigationBarStyle(s.navigationController.navigationBar);
        [s refreshStatus];
    }];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_themeObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_themeObserver];
    }
    [_pollTimer invalidate];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    GameOffsetsReload();
    [self startPollingGameState];
    [self refreshStatus];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_pollTimer invalidate];
    _pollTimer = nil;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncDynamicLayers];
}

- (void)appBecameActive {
    GameOffsetsReload();
    [self refreshStatus];
}

#pragma mark - UI

- (void)buildLayout {
    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_scrollView];

    UIView *content = [[UIView alloc] initWithFrame:CGRectZero];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [_scrollView addSubview:content];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],

        [content.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor],
    ]];

    // 1. Hero Session Card (outer shadow shell + clipped glass inner card with fluid rose-obsidian aura)
    _heroCard = [[UIView alloc] init];
    _heroCard.backgroundColor = MDThemePanel();
    _heroCard.layer.cornerRadius = 22.0f;
    _heroCard.layer.borderWidth = 1.0f;
    _heroCard.layer.shadowRadius = 18.0f;
    _heroCard.layer.shadowOffset = CGSizeMake(0.0f, 8.0f);
    _heroCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_heroCard];

    _heroClipContainer = [[UIView alloc] init];
    _heroClipContainer.backgroundColor = [UIColor clearColor];
    _heroClipContainer.layer.cornerRadius = 22.0f;
    _heroClipContainer.clipsToBounds = YES;
    _heroClipContainer.userInteractionEnabled = NO;
    _heroClipContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_heroClipContainer];

    _heroAuraView = [[MDAdaptiveAuraView alloc] initWithFrame:CGRectZero];
    _heroAuraView.alpha = 0.24f;
    _heroAuraView.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroClipContainer addSubview:_heroAuraView];

    _statusPill = [[UIView alloc] init];
    _statusPill.layer.cornerRadius = 12.0f;
    _statusPill.layer.borderWidth = 1.0f;
    _statusPill.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_statusPill];

    _statusDot = [[UIView alloc] init];
    _statusDot.layer.cornerRadius = 3.5f;
    _statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusPill addSubview:_statusDot];

    _statusPillLabel = [[UILabel alloc] init];
    _statusPillLabel.font = MDThemeFont(11.0f, UIFontWeightBold);
    _statusPillLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusPill addSubview:_statusPillLabel];

    _metaBadgeLabel = [[UILabel alloc] init];
    _metaBadgeLabel.font = MDUIMonoFont(11.0f, UIFontWeightMedium);
    _metaBadgeLabel.textColor = MDThemeMuted();
    _metaBadgeLabel.textAlignment = NSTextAlignmentRight;
    _metaBadgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_metaBadgeLabel];

    // App Logo Squircle + Corner State Badge
    _brandIconWrap = [[UIView alloc] init];
    _brandIconWrap.backgroundColor = MDThemePanel2();
    _brandIconWrap.layer.cornerRadius = 15.0f;
    _brandIconWrap.layer.borderWidth = 1.0f;
    _brandIconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_brandIconWrap];

    _brandIconImg = [[UIImageView alloc] initWithImage:(MDUIImageNamed(@"icon") ?: MDUISymbol(@"sparkles", 24.0f, UIFontWeightSemibold))];
    _brandIconImg.contentMode = UIViewContentModeScaleAspectFill;
    _brandIconImg.layer.cornerRadius = 14.0f;
    _brandIconImg.clipsToBounds = YES;
    _brandIconImg.tintColor = MDThemeAccent();
    _brandIconImg.translatesAutoresizingMaskIntoConstraints = NO;
    [_brandIconWrap addSubview:_brandIconImg];

    _stateBadge = [[UIView alloc] init];
    _stateBadge.layer.cornerRadius = 10.0f;
    _stateBadge.layer.borderWidth = 2.0f;
    _stateBadge.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_stateBadge];

    _stateBadgeIcon = [[UIImageView alloc] init];
    _stateBadgeIcon.contentMode = UIViewContentModeScaleAspectFit;
    _stateBadgeIcon.tintColor = [UIColor whiteColor];
    _stateBadgeIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [_stateBadge addSubview:_stateBadgeIcon];

    _heroTitleLabel = [[UILabel alloc] init];
    _heroTitleLabel.font = MDThemeFont(21.0f, UIFontWeightBold);
    _heroTitleLabel.textColor = MDThemeText();
    _heroTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_heroTitleLabel];

    _heroSubtitleLabel = [[UILabel alloc] init];
    _heroSubtitleLabel.font = MDThemeFont(13.0f, UIFontWeightRegular);
    _heroSubtitleLabel.textColor = MDThemeMuted();
    _heroSubtitleLabel.numberOfLines = 2;
    _heroSubtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_heroSubtitleLabel];

    // Bento Metric Tiles: TARGET | LICENSE
    _targetTile = [[UIView alloc] init];
    _targetTile.backgroundColor = [MDThemePanel2() colorWithAlphaComponent:0.82f];
    _targetTile.layer.cornerRadius = 13.0f;
    _targetTile.layer.borderWidth = 1.0f;
    _targetTile.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_targetTile];

    UILabel *targetHdr = [[UILabel alloc] init];
    targetHdr.text = MDText(MD_OBF_STR("TARGET"), MD_OBF_STR("MỤC TIÊU"));
    targetHdr.font = MDThemeFont(10.0f, UIFontWeightBold);
    targetHdr.textColor = MDThemeMuted();
    targetHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [_targetTile addSubview:targetHdr];
    _targetHdrLabel = targetHdr;

    _targetValueLabel = [[UILabel alloc] init];
    _targetValueLabel.font = MDThemeFont(13.5f, UIFontWeightSemibold);
    _targetValueLabel.textColor = MDThemeText();
    _targetValueLabel.adjustsFontSizeToFitWidth = YES;
    _targetValueLabel.minimumScaleFactor = 0.8f;
    _targetValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_targetTile addSubview:_targetValueLabel];

    _licenseTile = [[UIView alloc] init];
    _licenseTile.backgroundColor = [MDThemePanel2() colorWithAlphaComponent:0.82f];
    _licenseTile.layer.cornerRadius = 13.0f;
    _licenseTile.layer.borderWidth = 1.0f;
    _licenseTile.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_licenseTile];

    UILabel *licHdr = [[UILabel alloc] init];
    licHdr.text = MDText(MD_OBF_STR("LICENSE"), MD_OBF_STR("BẢN QUYỀN"));
    licHdr.font = MDThemeFont(10.0f, UIFontWeightBold);
    licHdr.textColor = MDThemeMuted();
    licHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [_licenseTile addSubview:licHdr];
    _licHdrLabel = licHdr;

    _licenseValueLabel = [[UILabel alloc] init];
    _licenseValueLabel.font = MDThemeFont(13.5f, UIFontWeightSemibold);
    _licenseValueLabel.textColor = MDThemeAccent();
    _licenseValueLabel.adjustsFontSizeToFitWidth = YES;
    _licenseValueLabel.minimumScaleFactor = 0.8f;
    _licenseValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_licenseTile addSubview:_licenseValueLabel];

    // Primary Rose-Chrome Gradient Action Button
    _primaryBtn = [[MDChromeButton alloc] initWithFrame:CGRectZero];
    [_primaryBtn addTarget:self action:@selector(actionTapped) forControlEvents:UIControlEventTouchUpInside];
    _primaryBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroCard addSubview:_primaryBtn];

    _primarySpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _primarySpinner.hidesWhenStopped = YES;
    _primarySpinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_primaryBtn addSubview:_primarySpinner];

    // 2. Quick Setup Card
    UILabel *cfgHeader = [[UILabel alloc] init];
    cfgHeader.text = MDText(MD_OBF_STR("QUICK SETUP"), MD_OBF_STR("CẤU HÌNH NHANH"));
    cfgHeader.font = MDThemeFont(11.5f, UIFontWeightBold);
    cfgHeader.textColor = MDThemeMuted();
    cfgHeader.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:cfgHeader];
    _cfgHdrLabel = cfgHeader;

    _cfgCard = [[UIView alloc] init];
    _cfgCard.backgroundColor = MDThemePanel();
    _cfgCard.layer.cornerRadius = 18.0f;
    _cfgCard.layer.borderWidth = 1.0f;
    _cfgCard.clipsToBounds = YES;
    _cfgCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_cfgCard];

    _targetRow = [[MDQuickRowButton alloc] initWithIcon:MD_OBF_STR("flame.fill") color:MDThemeOrange() title:MDText(MD_OBF_STR("Target Game"), MD_OBF_STR("Trò chơi mục tiêu"))];
    [_targetRow addTarget:self action:@selector(openTargetPicker) forControlEvents:UIControlEventTouchUpInside];
    _targetRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_cfgCard addSubview:_targetRow];

    UIView *sep1 = [[UIView alloc] init];
    sep1.backgroundColor = MDThemeLine();
    sep1.translatesAutoresizingMaskIntoConstraints = NO;
    [_cfgCard addSubview:sep1];

    _espAimRow = [[MDQuickRowButton alloc] initWithIcon:MD_OBF_STR("slider.horizontal.3") color:MDThemeAccent() title:MDText(MD_OBF_STR("ESP & Aim"), MD_OBF_STR("ESP & Ngắm"))];
    [_espAimRow addTarget:self action:@selector(openESPAim) forControlEvents:UIControlEventTouchUpInside];
    _espAimRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_cfgCard addSubview:_espAimRow];

    UIView *sep2 = [[UIView alloc] init];
    sep2.backgroundColor = MDThemeLine();
    sep2.translatesAutoresizingMaskIntoConstraints = NO;
    [_cfgCard addSubview:sep2];

    _launchRow = [[MDQuickRowButton alloc] initWithIcon:MD_OBF_STR("bolt.fill") color:MDThemePurple() title:MDText(MD_OBF_STR("Launch Options"), MD_OBF_STR("Tùy chọn khởi chạy"))];
    [_launchRow addTarget:self action:@selector(openLaunchOptions) forControlEvents:UIControlEventTouchUpInside];
    _launchRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_cfgCard addSubview:_launchRow];

    [NSLayoutConstraint activateConstraints:@[
        [_heroCard.topAnchor constraintEqualToAnchor:content.topAnchor constant:16.0f],
        [_heroCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [_heroCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [_heroClipContainer.topAnchor constraintEqualToAnchor:_heroCard.topAnchor],
        [_heroClipContainer.leadingAnchor constraintEqualToAnchor:_heroCard.leadingAnchor],
        [_heroClipContainer.trailingAnchor constraintEqualToAnchor:_heroCard.trailingAnchor],
        [_heroClipContainer.bottomAnchor constraintEqualToAnchor:_heroCard.bottomAnchor],

        [_heroAuraView.leadingAnchor constraintEqualToAnchor:_heroClipContainer.leadingAnchor],
        [_heroAuraView.trailingAnchor constraintEqualToAnchor:_heroClipContainer.trailingAnchor],
        [_heroAuraView.bottomAnchor constraintEqualToAnchor:_heroClipContainer.bottomAnchor],
        [_heroAuraView.heightAnchor constraintEqualToConstant:155.0f],

        [_statusPill.topAnchor constraintEqualToAnchor:_heroCard.topAnchor constant:16.0f],
        [_statusPill.leadingAnchor constraintEqualToAnchor:_heroCard.leadingAnchor constant:16.0f],
        [_statusPill.heightAnchor constraintEqualToConstant:24.0f],

        [_statusDot.leadingAnchor constraintEqualToAnchor:_statusPill.leadingAnchor constant:9.0f],
        [_statusDot.centerYAnchor constraintEqualToAnchor:_statusPill.centerYAnchor],
        [_statusDot.widthAnchor constraintEqualToConstant:7.0f],
        [_statusDot.heightAnchor constraintEqualToConstant:7.0f],

        [_statusPillLabel.leadingAnchor constraintEqualToAnchor:_statusDot.trailingAnchor constant:6.0f],
        [_statusPillLabel.trailingAnchor constraintEqualToAnchor:_statusPill.trailingAnchor constant:-10.0f],
        [_statusPillLabel.centerYAnchor constraintEqualToAnchor:_statusPill.centerYAnchor],

        [_metaBadgeLabel.trailingAnchor constraintEqualToAnchor:_heroCard.trailingAnchor constant:-16.0f],
        [_metaBadgeLabel.centerYAnchor constraintEqualToAnchor:_statusPill.centerYAnchor],

        [_brandIconWrap.topAnchor constraintEqualToAnchor:_statusPill.bottomAnchor constant:16.0f],
        [_brandIconWrap.leadingAnchor constraintEqualToAnchor:_heroCard.leadingAnchor constant:16.0f],
        [_brandIconWrap.widthAnchor constraintEqualToConstant:54.0f],
        [_brandIconWrap.heightAnchor constraintEqualToConstant:54.0f],

        [_brandIconImg.topAnchor constraintEqualToAnchor:_brandIconWrap.topAnchor constant:1.0f],
        [_brandIconImg.leadingAnchor constraintEqualToAnchor:_brandIconWrap.leadingAnchor constant:1.0f],
        [_brandIconImg.trailingAnchor constraintEqualToAnchor:_brandIconWrap.trailingAnchor constant:-1.0f],
        [_brandIconImg.bottomAnchor constraintEqualToAnchor:_brandIconWrap.bottomAnchor constant:-1.0f],

        [_stateBadge.trailingAnchor constraintEqualToAnchor:_brandIconWrap.trailingAnchor constant:4.0f],
        [_stateBadge.bottomAnchor constraintEqualToAnchor:_brandIconWrap.bottomAnchor constant:4.0f],
        [_stateBadge.widthAnchor constraintEqualToConstant:20.0f],
        [_stateBadge.heightAnchor constraintEqualToConstant:20.0f],

        [_stateBadgeIcon.centerXAnchor constraintEqualToAnchor:_stateBadge.centerXAnchor],
        [_stateBadgeIcon.centerYAnchor constraintEqualToAnchor:_stateBadge.centerYAnchor],
        [_stateBadgeIcon.widthAnchor constraintEqualToConstant:10.5f],
        [_stateBadgeIcon.heightAnchor constraintEqualToConstant:10.5f],

        [_heroTitleLabel.topAnchor constraintEqualToAnchor:_brandIconWrap.topAnchor constant:2.0f],
        [_heroTitleLabel.leadingAnchor constraintEqualToAnchor:_brandIconWrap.trailingAnchor constant:14.0f],
        [_heroTitleLabel.trailingAnchor constraintEqualToAnchor:_heroCard.trailingAnchor constant:-16.0f],

        [_heroSubtitleLabel.topAnchor constraintEqualToAnchor:_heroTitleLabel.bottomAnchor constant:3.0f],
        [_heroSubtitleLabel.leadingAnchor constraintEqualToAnchor:_heroTitleLabel.leadingAnchor],
        [_heroSubtitleLabel.trailingAnchor constraintEqualToAnchor:_heroCard.trailingAnchor constant:-16.0f],

        [_targetTile.topAnchor constraintGreaterThanOrEqualToAnchor:_brandIconWrap.bottomAnchor constant:18.0f],
        [_targetTile.topAnchor constraintGreaterThanOrEqualToAnchor:_heroSubtitleLabel.bottomAnchor constant:16.0f],
        [_targetTile.leadingAnchor constraintEqualToAnchor:_heroCard.leadingAnchor constant:16.0f],

        [_licenseTile.topAnchor constraintEqualToAnchor:_targetTile.topAnchor],
        [_licenseTile.leadingAnchor constraintEqualToAnchor:_targetTile.trailingAnchor constant:10.0f],
        [_licenseTile.trailingAnchor constraintEqualToAnchor:_heroCard.trailingAnchor constant:-16.0f],
        [_licenseTile.widthAnchor constraintEqualToAnchor:_targetTile.widthAnchor],
        [_licenseTile.bottomAnchor constraintEqualToAnchor:_targetTile.bottomAnchor],

        [targetHdr.topAnchor constraintEqualToAnchor:_targetTile.topAnchor constant:10.0f],
        [targetHdr.leadingAnchor constraintEqualToAnchor:_targetTile.leadingAnchor constant:12.0f],
        [targetHdr.trailingAnchor constraintEqualToAnchor:_targetTile.trailingAnchor constant:-10.0f],

        [_targetValueLabel.topAnchor constraintEqualToAnchor:targetHdr.bottomAnchor constant:3.0f],
        [_targetValueLabel.leadingAnchor constraintEqualToAnchor:targetHdr.leadingAnchor],
        [_targetValueLabel.trailingAnchor constraintEqualToAnchor:_targetTile.trailingAnchor constant:-10.0f],
        [_targetValueLabel.bottomAnchor constraintEqualToAnchor:_targetTile.bottomAnchor constant:-10.0f],

        [licHdr.topAnchor constraintEqualToAnchor:_licenseTile.topAnchor constant:10.0f],
        [licHdr.leadingAnchor constraintEqualToAnchor:_licenseTile.leadingAnchor constant:12.0f],
        [licHdr.trailingAnchor constraintEqualToAnchor:_licenseTile.trailingAnchor constant:-10.0f],

        [_licenseValueLabel.topAnchor constraintEqualToAnchor:licHdr.bottomAnchor constant:3.0f],
        [_licenseValueLabel.leadingAnchor constraintEqualToAnchor:licHdr.leadingAnchor],
        [_licenseValueLabel.trailingAnchor constraintEqualToAnchor:_licenseTile.trailingAnchor constant:-10.0f],
        [_licenseValueLabel.bottomAnchor constraintEqualToAnchor:_licenseTile.bottomAnchor constant:-10.0f],

        [_primaryBtn.topAnchor constraintEqualToAnchor:_targetTile.bottomAnchor constant:14.0f],
        [_primaryBtn.leadingAnchor constraintEqualToAnchor:_heroCard.leadingAnchor constant:16.0f],
        [_primaryBtn.trailingAnchor constraintEqualToAnchor:_heroCard.trailingAnchor constant:-16.0f],
        [_primaryBtn.heightAnchor constraintEqualToConstant:52.0f],
        [_primaryBtn.bottomAnchor constraintEqualToAnchor:_heroCard.bottomAnchor constant:-16.0f],

        [_primarySpinner.trailingAnchor constraintEqualToAnchor:_primaryBtn.trailingAnchor constant:-16.0f],
        [_primarySpinner.centerYAnchor constraintEqualToAnchor:_primaryBtn.centerYAnchor],

        [cfgHeader.topAnchor constraintEqualToAnchor:_heroCard.bottomAnchor constant:24.0f],
        [cfgHeader.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.0f],

        [_cfgCard.topAnchor constraintEqualToAnchor:cfgHeader.bottomAnchor constant:8.0f],
        [_cfgCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [_cfgCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],
        [_cfgCard.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28.0f],

        [_targetRow.topAnchor constraintEqualToAnchor:_cfgCard.topAnchor],
        [_targetRow.leadingAnchor constraintEqualToAnchor:_cfgCard.leadingAnchor],
        [_targetRow.trailingAnchor constraintEqualToAnchor:_cfgCard.trailingAnchor],

        [sep1.topAnchor constraintEqualToAnchor:_targetRow.bottomAnchor],
        [sep1.leadingAnchor constraintEqualToAnchor:_cfgCard.leadingAnchor constant:62.0f],
        [sep1.trailingAnchor constraintEqualToAnchor:_cfgCard.trailingAnchor constant:-16.0f],
        [sep1.heightAnchor constraintEqualToConstant:1.0f],

        [_espAimRow.topAnchor constraintEqualToAnchor:sep1.bottomAnchor],
        [_espAimRow.leadingAnchor constraintEqualToAnchor:_cfgCard.leadingAnchor],
        [_espAimRow.trailingAnchor constraintEqualToAnchor:_cfgCard.trailingAnchor],

        [sep2.topAnchor constraintEqualToAnchor:_espAimRow.bottomAnchor],
        [sep2.leadingAnchor constraintEqualToAnchor:_cfgCard.leadingAnchor constant:62.0f],
        [sep2.trailingAnchor constraintEqualToAnchor:_cfgCard.trailingAnchor constant:-16.0f],
        [sep2.heightAnchor constraintEqualToConstant:1.0f],

        [_launchRow.topAnchor constraintEqualToAnchor:sep2.bottomAnchor],
        [_launchRow.leadingAnchor constraintEqualToAnchor:_cfgCard.leadingAnchor],
        [_launchRow.trailingAnchor constraintEqualToAnchor:_cfgCard.trailingAnchor],
        [_launchRow.bottomAnchor constraintEqualToAnchor:_cfgCard.bottomAnchor],
    ]];

    [self syncDynamicLayers];
}

- (void)syncDynamicLayers {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    CGColorRef lineCG = [MDThemeLine() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    CGColorRef panelCG = [MDThemePanel() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    UIColor *stResolved = [(_currentStateColor ?: MDThemeMuted()) resolvedColorWithTraitCollection:self.traitCollection];

    _heroCard.layer.borderColor = lineCG;
    _heroCard.layer.shadowColor = isDark ? [MDThemeAccent() resolvedColorWithTraitCollection:self.traitCollection].CGColor
                                         : [UIColor blackColor].CGColor;
    _heroCard.layer.shadowOpacity = isDark ? 0.14f : 0.06f;
    _heroAuraView.alpha = isDark ? 0.34f : 0.22f;

    _brandIconWrap.layer.borderColor = lineCG;
    _stateBadge.layer.borderColor = panelCG;
    _statusPill.layer.borderColor = [stResolved colorWithAlphaComponent:0.25f].CGColor;

    _targetTile.layer.borderColor = lineCG;
    _licenseTile.layer.borderColor = lineCG;
    _cfgCard.layer.borderColor = lineCG;
}

#pragma mark - Polling & State

- (void)startPollingGameState {
    [_pollTimer invalidate];
    __weak __typeof(self) weakSelf = self;
    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                   repeats:YES
                                                     block:^(__unused NSTimer *timer) {
        [weakSelf refreshStatus];
    }];
}

- (BOOL)isESPDrawing {
    return IsESPSessionRunning() && SBoardOverlayHasPublishedFrame() != 0;
}

- (BOOL)isESPStarting {
    return IsESPSessionRunning() && SBoardOverlayHasPublishedFrame() == 0;
}

- (void)refreshStatus {
    if (!self.isViewLoaded) return;

    BOOL hudOn = [self isESPDrawing];
    BOOL starting = [self isESPStarting];
    BOOL kernelOnly = (!hudOn && !starting && kernelBootReady());
    BOOL pending = (!hudOn && _pendingHUDEnableUntil > 0 &&
                    CACurrentMediaTime() < _pendingHUDEnableUntil);

    if (starting) {
        [self applyPill:MDText(MD_OBF_STR("STARTING"), MD_OBF_STR("ĐANG BẬT")) color:MDThemeOrange()];
        [self applyStateBadge:MD_OBF_STR("hourglass") color:MDThemeOrange()];
        _heroTitleLabel.text = MDText(MD_OBF_STR("Starting…"), MD_OBF_STR("Đang khởi động…"));
        _heroSubtitleLabel.text = MDText(MD_OBF_STR("Waiting for first SpringBoard overlay frame."), MD_OBF_STR("Đang chờ khung hình overlay đầu tiên."));

        _primaryBtn.enabled = YES;
        [_primaryBtn applyTone:MDChromeButtonToneNeutral];
        [_primaryBtn setTitle:MDText(MD_OBF_STR("Cancel Start"), MD_OBF_STR("Hủy khởi động")) forState:UIControlStateNormal];
        [_primarySpinner startAnimating];
        _primarySpinner.color = MDThemeMuted();
    } else if (hudOn) {
        [self applyPill:MDText(MD_OBF_STR("LIVE"), MD_OBF_STR("HOẠT ĐỘNG")) color:MDThemeGreen()];
        [self applyStateBadge:MD_OBF_STR("waveform.path.ecg") color:MDThemeGreen()];
        _heroTitleLabel.text = MDText(MD_OBF_STR("Session Active"), MD_OBF_STR("Phiên đang chạy"));
        _heroSubtitleLabel.text = MDText(MD_OBF_STR("Overlay attached and running in background."), MD_OBF_STR("Overlay đã gắn và đang chạy nền."));

        _primaryBtn.enabled = YES;
        [_primaryBtn applyTone:MDChromeButtonToneDanger];
        [_primaryBtn setTitle:MDText(MD_OBF_STR("Stop ESP"), MD_OBF_STR("Dừng ESP")) forState:UIControlStateNormal];
        [_primarySpinner stopAnimating];
    } else if (pending) {
        [self applyPill:MDText(MD_OBF_STR("BOOTING"), MD_OBF_STR("ĐANG NẠP")) color:MDThemeOrange()];
        [self applyStateBadge:MD_OBF_STR("hourglass") color:MDThemeOrange()];
        _heroTitleLabel.text = MDText(MD_OBF_STR("Initializing…"), MD_OBF_STR("Đang khởi tạo…"));
        _heroSubtitleLabel.text = MDText(MD_OBF_STR("Preparing kernel session. This takes a moment."), MD_OBF_STR("Đang chuẩn bị phiên kernel. Vui lòng chờ giây lát."));

        _primaryBtn.enabled = NO;
        [_primaryBtn applyTone:MDChromeButtonToneNeutral];
        [_primaryBtn setTitle:MDText(MD_OBF_STR("Starting…"), MD_OBF_STR("Đang chạy…")) forState:UIControlStateNormal];
        [_primarySpinner startAnimating];
        _primarySpinner.color = MDThemeMuted();
    } else if (kernelOnly) {
        [self applyPill:MDText(MD_OBF_STR("READY"), MD_OBF_STR("SẴN SÀNG")) color:MDThemeTeal()];
        [self applyStateBadge:MD_OBF_STR("checkmark") color:MDThemeTeal()];
        _heroTitleLabel.text = MDText(MD_OBF_STR("Kernel Ready"), MD_OBF_STR("Kernel sẵn sàng"));
        _heroSubtitleLabel.text = MDText(MD_OBF_STR("Kernel r/w active. Tap below to start overlay."), MD_OBF_STR("Đã có quyền đọc/ghi kernel. Chạm để bật overlay."));

        _primaryBtn.enabled = YES;
        [_primaryBtn applyTone:MDChromeButtonToneAccent];
        [_primaryBtn setTitle:MDText(MD_OBF_STR("Start ESP"), MD_OBF_STR("Bắt đầu ESP")) forState:UIControlStateNormal];
        [_primarySpinner stopAnimating];
    } else {
        [self applyPill:MDText(MD_OBF_STR("STANDBY"), MD_OBF_STR("CHỜ")) color:MDThemeAccent()];
        [self applyStateBadge:MD_OBF_STR("power") color:MDThemeAccent()];
        _heroTitleLabel.text = MDText(MD_OBF_STR("Ready to Launch"), MD_OBF_STR("Sẵn sàng khởi chạy"));
        _heroSubtitleLabel.text = MDText(MD_OBF_STR("Tap Activate to initialize session & overlay."), MD_OBF_STR("Chạm Kích hoạt để khởi tạo phiên & overlay."));

        _primaryBtn.enabled = YES;
        [_primaryBtn applyTone:MDChromeButtonToneAccent];
        [_primaryBtn setTitle:MDText(MD_OBF_STR("Activate"), MD_OBF_STR("Kích hoạt")) forState:UIControlStateNormal];
        [_primarySpinner stopAnimating];
    }

    _targetHdrLabel.text = MDText(MD_OBF_STR("TARGET"), MD_OBF_STR("MỤC TIÊU"));
    _licHdrLabel.text = MDText(MD_OBF_STR("LICENSE"), MD_OBF_STR("BẢN QUYỀN"));
    _cfgHdrLabel.text = MDText(MD_OBF_STR("QUICK SETUP"), MD_OBF_STR("CẤU HÌNH NHANH"));
    _targetRow.titleLabel.text = MDText(MD_OBF_STR("Target Game"), MD_OBF_STR("Trò chơi mục tiêu"));
    _espAimRow.titleLabel.text = MDText(MD_OBF_STR("ESP & Aim"), MD_OBF_STR("ESP & Ngắm"));
    _launchRow.titleLabel.text = MDText(MD_OBF_STR("Launch Options"), MD_OBF_STR("Tùy chọn khởi chạy"));

    NSString *ver = [[NSBundle mainBundle].infoDictionary objectForKey:MD_OBF_STR("CFBundleShortVersionString")] ?: @"";
    _metaBadgeLabel.text = ver.length ? [NSString stringWithFormat:MD_OBF_STR("v%@ · iOS %@"), ver, [[UIDevice currentDevice] systemVersion]] : @"";

    NSString *targetTitle = GameTargetIsMax() ? MD_OBF_STR("Free Fire Max") : MD_OBF_STR("Free Fire Vn");
    _targetValueLabel.text = targetTitle;
    _licenseValueLabel.text = [[MDLicenseManager shared] remainingDisplayString];

    [_targetRow setValueText:targetTitle color:MDThemeMuted()];

    BOOL espEnabled = ESPPrefsBool(MD_OBF_STR("EnableESP"), NO);
    NSInteger hz = (NSInteger)lroundf(ESPPrefsFloat(MD_OBF_STR("EspTickHz"), 60.0f));
    if (hz < 30) hz = 30;
    if (hz > 60) hz = 60;
    [_espAimRow setValueText:[NSString stringWithFormat:MD_OBF_STR("%@ · %ld Hz"), espEnabled ? MDText(MD_OBF_STR("ON"), MD_OBF_STR("BẬT")) : MDText(MD_OBF_STR("OFF"), MD_OBF_STR("TẮT")), (long)hz]
                       color:(espEnabled ? MDThemeAccent() : MDThemeMuted())];

    BOOL autoBoot = ESPPrefsBool(MD_OBF_STR("AutoBootOnLaunch"), NO);
    BOOL keepAlive = ESPPrefsBool(MD_OBF_STR("KeepAliveOn"), YES);
    NSString *launchSummary = MDText(MD_OBF_STR("Standard"), MD_OBF_STR("Mặc định"));
    if (autoBoot && keepAlive) launchSummary = MDText(MD_OBF_STR("AutoBoot · KeepAlive"), MD_OBF_STR("Tự chạy · Chạy nền"));
    else if (keepAlive) launchSummary = MDText(MD_OBF_STR("KeepAlive"), MD_OBF_STR("Chạy nền"));
    else if (autoBoot) launchSummary = MDText(MD_OBF_STR("AutoBoot"), MD_OBF_STR("Tự chạy"));
    [_launchRow setValueText:launchSummary color:MDThemeMuted()];

    [self syncDynamicLayers];
}

- (void)applyPill:(NSString *)text color:(UIColor *)color {
    _currentStateColor = color;
    _statusPillLabel.text = text;
    _statusPillLabel.textColor = color;
    _statusDot.backgroundColor = color;
    _statusPill.backgroundColor = [color colorWithAlphaComponent:0.13f];
}

- (void)applyStateBadge:(NSString *)symbol color:(UIColor *)color {
    _stateBadge.backgroundColor = color;
    _stateBadgeIcon.image = MDUISymbol(symbol, 10.0f, UIFontWeightBold);
}

#pragma mark - Navigation

- (void)openTargetPicker {
    [self.navigationController pushViewController:[[GamePickerViewController alloc] init] animated:YES];
}

- (void)openESPAim {
    [self.navigationController pushViewController:[[ESPAimViewController alloc] init] animated:YES];
}

- (void)openLaunchOptions {
    [self.navigationController pushViewController:[[LaunchOptionsViewController alloc] init] animated:YES];
}

- (void)openLogSheet {
    BootLogViewController *vc = [[BootLogViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        vc.sheetPresentationController.detents = @[ UISheetPresentationControllerDetent.largeDetent ];
        vc.sheetPresentationController.prefersGrabberVisible = NO;
        vc.sheetPresentationController.preferredCornerRadius = 16.0f;
    }
    [self presentViewController:vc animated:YES completion:nil];
}

#pragma mark - Action

- (void)actionTapped {
    if (IsESPSessionRunning()) {
        [self stopSession];
        return;
    }
    MDShieldEnforceIntegrityOrTerminate(0x3001u);
    if (!MDShieldInlineGateCheck() || !MDShieldVerifyLive(0x3002u) || ![[MDLicenseManager shared] isAuthorized]) {
        [MDLog appendLine:MD_OBF_STR("ERR Session gate denied (0xE2).")];
        [[MDLicenseManager shared] startWithAuthorizedHandler:nil revokedHandler:nil];
        return;
    }
    APIClientPerformAuthorized(MD_OBF_STR("paid"), ^{
        [self presentBootLogAndStart];
    }, ^{
        [MDLog appendLine:MD_OBF_STR("ERR Lease denied by security gate (0xE4).")];
    });
}

- (void)stopSession {
    ++_hudRequestSerial;
    _pendingHUDEnableUntil = 0;
    [MDLog appendLine:MD_OBF_STR("— Stopping session.")];
    StopESPSession();
    [self markSessionRunning:NO];
    [MDLog appendLine:MD_OBF_STR("OK Session stopped.")];
    [self refreshStatus];
}

- (void)markSessionRunning:(BOOL)running {
    ESPPrefsSetBool(MD_OBF_STR("App_LocalHUDState"), running);
    ESPPrefsSync();
}

- (void)presentBootLogAndStart {
    [MDLog clear];

    BootLogViewController *vc = [[BootLogViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        vc.sheetPresentationController.detents = @[ UISheetPresentationControllerDetent.largeDetent ];
        vc.sheetPresentationController.prefersGrabberVisible = NO;
        vc.sheetPresentationController.preferredCornerRadius = 16.0f;
    }

    [self presentViewController:vc animated:YES completion:^{
        [self startHUDForRequest:++self.hudRequestSerial];
    }];
}

- (void)startHUDForRequest:(NSInteger)requestSerial {
    MDShieldEnforceIntegrityOrTerminate(0x3003u);
    if (!MDShieldInlineGateCheck() || !MDShieldVerifyLive(0x3004u) || ![[MDLicenseManager shared] isAuthorized]) {
        _pendingHUDEnableUntil = 0;
        [MDLog appendLine:MD_OBF_STR("ERR Session gate denied (0xE3).")];
        [self stopSession];
        return;
    }
    _pendingHUDEnableUntil = CACurrentMediaTime() + (kernelBootReady() ? 6.0 : 2.5);
    GameOffsetsReload();
    [MDLog appendLine:MD_OBF_STR("RUN Starting a new session…")];

    if (!ESPPrefsBool(MD_OBF_STR("AutoVarCleanBeforeHUD"), NO)) {
        [self markSessionRunning:YES];
        kernelBootStart();
        [self refreshStatus];
        return;
    }

    [MDLog appendLine:MD_OBF_STR("RUN Clearing leftovers before starting…")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [[varCleanController sharedInstance] runVarCleanNowWithCompletion:^(BOOL authorized) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (requestSerial != self.hudRequestSerial || !authorized) {
                    self.pendingHUDEnableUntil = 0;
                    [MDLog appendLine:MD_OBF_STR("ERR VarClean did not authorize — session not started.")];
                    [self refreshStatus];
                    return;
                }
                [MDLog appendLine:MD_OBF_STR("OK VarClean done.")];
                [self markSessionRunning:YES];
                kernelBootStart();
                [self refreshStatus];
            });
        }];
    });
}

@end
