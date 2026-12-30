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

@implementation MDQuickRowButton

- (instancetype)initWithIcon:(NSString *)symbol color:(UIColor *)color title:(NSString *)title {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];

    _iconTile = [[UIView alloc] init];
    _iconTile.backgroundColor = color ?: MDThemePanel2();
    _iconTile.layer.cornerRadius = 8.0f;
    _iconTile.userInteractionEnabled = NO;
    _iconTile.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_iconTile];

    _iconView = [[UIImageView alloc] initWithImage:MDUISymbol(symbol, 14.5f, UIFontWeightSemibold)];
    _iconView.tintColor = [UIColor whiteColor];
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
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:54.0f],

        [_iconTile.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0f],
        [_iconTile.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_iconTile.widthAnchor constraintEqualToConstant:30.0f],
        [_iconTile.heightAnchor constraintEqualToConstant:30.0f],

        [_iconView.centerXAnchor constraintEqualToAnchor:_iconTile.centerXAnchor],
        [_iconView.centerYAnchor constraintEqualToAnchor:_iconTile.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:15.5f],
        [_iconView.heightAnchor constraintEqualToConstant:15.5f],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconTile.trailingAnchor constant:12.0f],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [_chevronView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0f],
        [_chevronView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_chevronView.widthAnchor constraintEqualToConstant:8.0f],

        [_valueLabel.trailingAnchor constraintEqualToAnchor:_chevronView.leadingAnchor constant:-8.0f],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_valueLabel.leadingAnchor constant:-8.0f],
    ]];

    return self;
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
@property (nonatomic, strong) UIView *statusPill;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusPillLabel;
@property (nonatomic, strong) UILabel *metaBadgeLabel;
@property (nonatomic, strong) UIView *heroIconWrap;
@property (nonatomic, strong) UIImageView *heroIconView;
@property (nonatomic, strong) UILabel *heroTitleLabel;
@property (nonatomic, strong) UILabel *heroSubtitleLabel;
@property (nonatomic, strong) UILabel *targetValueLabel;
@property (nonatomic, strong) UILabel *licenseValueLabel;
@property (nonatomic, strong) UIButton *primaryBtn;
@property (nonatomic, strong) UIActivityIndicatorView *primarySpinner;

@property (nonatomic, strong) MDQuickRowButton *targetRow;
@property (nonatomic, strong) MDQuickRowButton *espAimRow;
@property (nonatomic, strong) MDQuickRowButton *launchRow;

@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) NSInteger hudRequestSerial;
@property (nonatomic, assign) CFTimeInterval pendingHUDEnableUntil;
@end

@implementation GameViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.title = MDBrandDisplayName();
    self.view.backgroundColor = MDThemeBg();
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);

    _hudRequestSerial = 0;
    _pendingHUDEnableUntil = 0;

    UIBarButtonItem *logBtn = [[UIBarButtonItem alloc] initWithImage:MDUISymbol(@"terminal", 17.0f, UIFontWeightMedium)
                                                               style:UIBarButtonItemStylePlain
                                                              target:self
                                                              action:@selector(openLogSheet)];
    self.navigationItem.rightBarButtonItem = logBtn;

    [self buildLayout];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appBecameActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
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

    // 1. Hero Session Card
    UIView *heroCard = [[UIView alloc] init];
    heroCard.backgroundColor = MDThemePanel();
    heroCard.layer.cornerRadius = 18.0f;
    heroCard.layer.borderWidth = 1.0f;
    heroCard.layer.borderColor = MDThemeLine().CGColor;
    heroCard.layer.shadowColor = [UIColor blackColor].CGColor;
    heroCard.layer.shadowOpacity = 0.04f;
    heroCard.layer.shadowRadius = 10.0f;
    heroCard.layer.shadowOffset = CGSizeMake(0.0f, 4.0f);
    heroCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:heroCard];

    _statusPill = [[UIView alloc] init];
    _statusPill.layer.cornerRadius = 11.0f;
    _statusPill.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:_statusPill];

    _statusDot = [[UIView alloc] init];
    _statusDot.layer.cornerRadius = 3.5f;
    _statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusPill addSubview:_statusDot];

    _statusPillLabel = [[UILabel alloc] init];
    _statusPillLabel.font = MDThemeFont(11.5f, UIFontWeightBold);
    _statusPillLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusPill addSubview:_statusPillLabel];

    _metaBadgeLabel = [[UILabel alloc] init];
    _metaBadgeLabel.font = MDUIMonoFont(11.5f, UIFontWeightMedium);
    _metaBadgeLabel.textColor = MDThemeMuted();
    _metaBadgeLabel.textAlignment = NSTextAlignmentRight;
    _metaBadgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:_metaBadgeLabel];

    _heroIconWrap = [[UIView alloc] init];
    _heroIconWrap.layer.cornerRadius = 13.0f;
    _heroIconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:_heroIconWrap];

    _heroIconView = [[UIImageView alloc] init];
    _heroIconView.contentMode = UIViewContentModeScaleAspectFit;
    _heroIconView.translatesAutoresizingMaskIntoConstraints = NO;
    [_heroIconWrap addSubview:_heroIconView];

    _heroTitleLabel = [[UILabel alloc] init];
    _heroTitleLabel.font = MDThemeFont(20.0f, UIFontWeightBold);
    _heroTitleLabel.textColor = MDThemeText();
    _heroTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:_heroTitleLabel];

    _heroSubtitleLabel = [[UILabel alloc] init];
    _heroSubtitleLabel.font = MDThemeFont(13.0f, UIFontWeightRegular);
    _heroSubtitleLabel.textColor = MDThemeMuted();
    _heroSubtitleLabel.numberOfLines = 2;
    _heroSubtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:_heroSubtitleLabel];

    UIView *heroDivider = [[UIView alloc] init];
    heroDivider.backgroundColor = MDThemeLine();
    heroDivider.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:heroDivider];

    UIView *metaStrip = [[UIView alloc] init];
    metaStrip.backgroundColor = MDThemeBg();
    metaStrip.layer.cornerRadius = 11.0f;
    metaStrip.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:metaStrip];

    UILabel *targetHdr = [[UILabel alloc] init];
    targetHdr.text = @"TARGET";
    targetHdr.font = MDThemeFont(10.0f, UIFontWeightBold);
    targetHdr.textColor = MDThemeMuted();
    targetHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [metaStrip addSubview:targetHdr];

    _targetValueLabel = [[UILabel alloc] init];
    _targetValueLabel.font = MDThemeFont(13.5f, UIFontWeightSemibold);
    _targetValueLabel.textColor = MDThemeText();
    _targetValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [metaStrip addSubview:_targetValueLabel];

    UIView *stripDivider = [[UIView alloc] init];
    stripDivider.backgroundColor = MDThemeLine();
    stripDivider.translatesAutoresizingMaskIntoConstraints = NO;
    [metaStrip addSubview:stripDivider];

    UILabel *licHdr = [[UILabel alloc] init];
    licHdr.text = @"LICENSE";
    licHdr.font = MDThemeFont(10.0f, UIFontWeightBold);
    licHdr.textColor = MDThemeMuted();
    licHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [metaStrip addSubview:licHdr];

    _licenseValueLabel = [[UILabel alloc] init];
    _licenseValueLabel.font = MDThemeFont(13.5f, UIFontWeightSemibold);
    _licenseValueLabel.textColor = MDThemeText();
    _licenseValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [metaStrip addSubview:_licenseValueLabel];

    _primaryBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _primaryBtn.titleLabel.font = MDThemeFont(16.0f, UIFontWeightBold);
    _primaryBtn.layer.cornerRadius = 13.0f;
    [_primaryBtn addTarget:self action:@selector(actionTapped) forControlEvents:UIControlEventTouchUpInside];
    _primaryBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:_primaryBtn];

    _primarySpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _primarySpinner.hidesWhenStopped = YES;
    _primarySpinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_primaryBtn addSubview:_primarySpinner];

    // 2. Quick Config Card
    UILabel *cfgHeader = [[UILabel alloc] init];
    cfgHeader.text = @"QUICK SETUP";
    cfgHeader.font = MDThemeFont(11.5f, UIFontWeightBold);
    cfgHeader.textColor = MDThemeMuted();
    cfgHeader.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:cfgHeader];

    UIView *cfgCard = [[UIView alloc] init];
    cfgCard.backgroundColor = MDThemePanel();
    cfgCard.layer.cornerRadius = 16.0f;
    cfgCard.layer.borderWidth = 1.0f;
    cfgCard.layer.borderColor = MDThemeLine().CGColor;
    cfgCard.clipsToBounds = YES;
    cfgCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:cfgCard];

    _targetRow = [[MDQuickRowButton alloc] initWithIcon:@"flame.fill" color:MDThemeOrange() title:@"Target Game"];
    [_targetRow addTarget:self action:@selector(openTargetPicker) forControlEvents:UIControlEventTouchUpInside];
    _targetRow.translatesAutoresizingMaskIntoConstraints = NO;
    [cfgCard addSubview:_targetRow];

    UIView *sep1 = [[UIView alloc] init];
    sep1.backgroundColor = MDThemeLine();
    sep1.translatesAutoresizingMaskIntoConstraints = NO;
    [cfgCard addSubview:sep1];

    _espAimRow = [[MDQuickRowButton alloc] initWithIcon:@"slider.horizontal.3" color:MDThemeAccent() title:@"ESP & Aim"];
    [_espAimRow addTarget:self action:@selector(openESPAim) forControlEvents:UIControlEventTouchUpInside];
    _espAimRow.translatesAutoresizingMaskIntoConstraints = NO;
    [cfgCard addSubview:_espAimRow];

    UIView *sep2 = [[UIView alloc] init];
    sep2.backgroundColor = MDThemeLine();
    sep2.translatesAutoresizingMaskIntoConstraints = NO;
    [cfgCard addSubview:sep2];

    _launchRow = [[MDQuickRowButton alloc] initWithIcon:@"bolt.fill" color:MDThemeBlue() title:@"Launch Options"];
    [_launchRow addTarget:self action:@selector(openLaunchOptions) forControlEvents:UIControlEventTouchUpInside];
    _launchRow.translatesAutoresizingMaskIntoConstraints = NO;
    [cfgCard addSubview:_launchRow];

    [NSLayoutConstraint activateConstraints:@[
        [heroCard.topAnchor constraintEqualToAnchor:content.topAnchor constant:16.0f],
        [heroCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [heroCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [_statusPill.topAnchor constraintEqualToAnchor:heroCard.topAnchor constant:16.0f],
        [_statusPill.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:16.0f],
        [_statusPill.heightAnchor constraintEqualToConstant:22.0f],

        [_statusDot.leadingAnchor constraintEqualToAnchor:_statusPill.leadingAnchor constant:8.0f],
        [_statusDot.centerYAnchor constraintEqualToAnchor:_statusPill.centerYAnchor],
        [_statusDot.widthAnchor constraintEqualToConstant:7.0f],
        [_statusDot.heightAnchor constraintEqualToConstant:7.0f],

        [_statusPillLabel.leadingAnchor constraintEqualToAnchor:_statusDot.trailingAnchor constant:6.0f],
        [_statusPillLabel.trailingAnchor constraintEqualToAnchor:_statusPill.trailingAnchor constant:-9.0f],
        [_statusPillLabel.centerYAnchor constraintEqualToAnchor:_statusPill.centerYAnchor],

        [_metaBadgeLabel.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-16.0f],
        [_metaBadgeLabel.centerYAnchor constraintEqualToAnchor:_statusPill.centerYAnchor],

        [_heroIconWrap.topAnchor constraintEqualToAnchor:_statusPill.bottomAnchor constant:16.0f],
        [_heroIconWrap.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:16.0f],
        [_heroIconWrap.widthAnchor constraintEqualToConstant:46.0f],
        [_heroIconWrap.heightAnchor constraintEqualToConstant:46.0f],

        [_heroIconView.centerXAnchor constraintEqualToAnchor:_heroIconWrap.centerXAnchor],
        [_heroIconView.centerYAnchor constraintEqualToAnchor:_heroIconWrap.centerYAnchor],
        [_heroIconView.widthAnchor constraintEqualToConstant:22.0f],
        [_heroIconView.heightAnchor constraintEqualToConstant:22.0f],

        [_heroTitleLabel.topAnchor constraintEqualToAnchor:_heroIconWrap.topAnchor constant:1.0f],
        [_heroTitleLabel.leadingAnchor constraintEqualToAnchor:_heroIconWrap.trailingAnchor constant:12.0f],
        [_heroTitleLabel.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-16.0f],

        [_heroSubtitleLabel.topAnchor constraintEqualToAnchor:_heroTitleLabel.bottomAnchor constant:2.0f],
        [_heroSubtitleLabel.leadingAnchor constraintEqualToAnchor:_heroTitleLabel.leadingAnchor],
        [_heroSubtitleLabel.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-16.0f],

        [heroDivider.topAnchor constraintGreaterThanOrEqualToAnchor:_heroIconWrap.bottomAnchor constant:16.0f],
        [heroDivider.topAnchor constraintGreaterThanOrEqualToAnchor:_heroSubtitleLabel.bottomAnchor constant:14.0f],
        [heroDivider.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:16.0f],
        [heroDivider.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-16.0f],
        [heroDivider.heightAnchor constraintEqualToConstant:1.0f],

        [metaStrip.topAnchor constraintEqualToAnchor:heroDivider.bottomAnchor constant:14.0f],
        [metaStrip.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:16.0f],
        [metaStrip.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-16.0f],

        [stripDivider.centerXAnchor constraintEqualToAnchor:metaStrip.centerXAnchor],
        [stripDivider.topAnchor constraintEqualToAnchor:metaStrip.topAnchor constant:10.0f],
        [stripDivider.bottomAnchor constraintEqualToAnchor:metaStrip.bottomAnchor constant:-10.0f],
        [stripDivider.widthAnchor constraintEqualToConstant:1.0f],

        [targetHdr.topAnchor constraintEqualToAnchor:metaStrip.topAnchor constant:10.0f],
        [targetHdr.leadingAnchor constraintEqualToAnchor:metaStrip.leadingAnchor constant:12.0f],

        [_targetValueLabel.topAnchor constraintEqualToAnchor:targetHdr.bottomAnchor constant:2.0f],
        [_targetValueLabel.leadingAnchor constraintEqualToAnchor:targetHdr.leadingAnchor],
        [_targetValueLabel.trailingAnchor constraintLessThanOrEqualToAnchor:stripDivider.leadingAnchor constant:-10.0f],
        [_targetValueLabel.bottomAnchor constraintEqualToAnchor:metaStrip.bottomAnchor constant:-10.0f],

        [licHdr.topAnchor constraintEqualToAnchor:metaStrip.topAnchor constant:10.0f],
        [licHdr.leadingAnchor constraintEqualToAnchor:stripDivider.trailingAnchor constant:12.0f],

        [_licenseValueLabel.topAnchor constraintEqualToAnchor:licHdr.bottomAnchor constant:2.0f],
        [_licenseValueLabel.leadingAnchor constraintEqualToAnchor:licHdr.leadingAnchor],
        [_licenseValueLabel.trailingAnchor constraintLessThanOrEqualToAnchor:metaStrip.trailingAnchor constant:-12.0f],

        [_primaryBtn.topAnchor constraintEqualToAnchor:metaStrip.bottomAnchor constant:14.0f],
        [_primaryBtn.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:16.0f],
        [_primaryBtn.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-16.0f],
        [_primaryBtn.heightAnchor constraintEqualToConstant:50.0f],
        [_primaryBtn.bottomAnchor constraintEqualToAnchor:heroCard.bottomAnchor constant:-16.0f],

        [_primarySpinner.trailingAnchor constraintEqualToAnchor:_primaryBtn.trailingAnchor constant:-16.0f],
        [_primarySpinner.centerYAnchor constraintEqualToAnchor:_primaryBtn.centerYAnchor],

        [cfgHeader.topAnchor constraintEqualToAnchor:heroCard.bottomAnchor constant:22.0f],
        [cfgHeader.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.0f],

        [cfgCard.topAnchor constraintEqualToAnchor:cfgHeader.bottomAnchor constant:8.0f],
        [cfgCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [cfgCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],
        [cfgCard.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-24.0f],

        [_targetRow.topAnchor constraintEqualToAnchor:cfgCard.topAnchor],
        [_targetRow.leadingAnchor constraintEqualToAnchor:cfgCard.leadingAnchor],
        [_targetRow.trailingAnchor constraintEqualToAnchor:cfgCard.trailingAnchor],

        [sep1.topAnchor constraintEqualToAnchor:_targetRow.bottomAnchor],
        [sep1.leadingAnchor constraintEqualToAnchor:cfgCard.leadingAnchor constant:58.0f],
        [sep1.trailingAnchor constraintEqualToAnchor:cfgCard.trailingAnchor constant:-16.0f],
        [sep1.heightAnchor constraintEqualToConstant:1.0f],

        [_espAimRow.topAnchor constraintEqualToAnchor:sep1.bottomAnchor],
        [_espAimRow.leadingAnchor constraintEqualToAnchor:cfgCard.leadingAnchor],
        [_espAimRow.trailingAnchor constraintEqualToAnchor:cfgCard.trailingAnchor],

        [sep2.topAnchor constraintEqualToAnchor:_espAimRow.bottomAnchor],
        [sep2.leadingAnchor constraintEqualToAnchor:cfgCard.leadingAnchor constant:58.0f],
        [sep2.trailingAnchor constraintEqualToAnchor:cfgCard.trailingAnchor constant:-16.0f],
        [sep2.heightAnchor constraintEqualToConstant:1.0f],

        [_launchRow.topAnchor constraintEqualToAnchor:sep2.bottomAnchor],
        [_launchRow.leadingAnchor constraintEqualToAnchor:cfgCard.leadingAnchor],
        [_launchRow.trailingAnchor constraintEqualToAnchor:cfgCard.trailingAnchor],
        [_launchRow.bottomAnchor constraintEqualToAnchor:cfgCard.bottomAnchor],
    ]];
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
        [self applyPill:@"STARTING" color:MDThemeOrange()];
        [self applyHeroIcon:@"hourglass" color:MDThemeOrange()];
        _heroTitleLabel.text = @"Starting…";
        _heroSubtitleLabel.text = MD_OBF_STR("Waiting for first SpringBoard overlay frame.");

        _primaryBtn.enabled = YES;
        _primaryBtn.backgroundColor = MDThemePanel2();
        [_primaryBtn setTitleColor:MDThemeText() forState:UIControlStateNormal];
        [_primaryBtn setTitle:MD_OBF_STR("Cancel Start") forState:UIControlStateNormal];
        _primaryBtn.layer.borderWidth = 1.0f;
        _primaryBtn.layer.borderColor = MDThemeLine().CGColor;
        [_primarySpinner startAnimating];
        _primarySpinner.color = MDThemeMuted();
    } else if (hudOn) {
        [self applyPill:@"LIVE" color:MDThemeGreen()];
        [self applyHeroIcon:@"waveform.path.ecg" color:MDThemeGreen()];
        _heroTitleLabel.text = MD_OBF_STR("Session Active");
        _heroSubtitleLabel.text = MD_OBF_STR("Overlay attached and running in background.");

        _primaryBtn.enabled = YES;
        _primaryBtn.backgroundColor = MDThemeRed();
        [_primaryBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [_primaryBtn setTitle:MD_OBF_STR("Stop ESP") forState:UIControlStateNormal];
        _primaryBtn.layer.borderWidth = 0.0f;
        [_primarySpinner stopAnimating];
    } else if (pending) {
        [self applyPill:MD_OBF_STR("BOOTING") color:MDThemeOrange()];
        [self applyHeroIcon:@"hourglass" color:MDThemeOrange()];
        _heroTitleLabel.text = MD_OBF_STR("Initializing…");
        _heroSubtitleLabel.text = MD_OBF_STR("Preparing kernel session. This takes a moment.");

        _primaryBtn.enabled = NO;
        _primaryBtn.backgroundColor = MDThemePanel2();
        [_primaryBtn setTitleColor:MDThemeMuted() forState:UIControlStateNormal];
        [_primaryBtn setTitle:MD_OBF_STR("Starting…") forState:UIControlStateNormal];
        _primaryBtn.layer.borderWidth = 1.0f;
        _primaryBtn.layer.borderColor = MDThemeLine().CGColor;
        [_primarySpinner startAnimating];
        _primarySpinner.color = MDThemeMuted();
    } else if (kernelOnly) {
        [self applyPill:@"READY" color:MDThemeTeal()];
        [self applyHeroIcon:@"checkmark.circle.fill" color:MDThemeTeal()];
        _heroTitleLabel.text = MD_OBF_STR("Kernel Ready");
        _heroSubtitleLabel.text = MD_OBF_STR("Kernel r/w active. Tap below to start overlay.");

        _primaryBtn.enabled = YES;
        _primaryBtn.backgroundColor = MDThemeAccent();
        [_primaryBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [_primaryBtn setTitle:MD_OBF_STR("Start ESP") forState:UIControlStateNormal];
        _primaryBtn.layer.borderWidth = 0.0f;
        [_primarySpinner stopAnimating];
    } else {
        [self applyPill:@"INACTIVE" color:MDThemeMuted()];
        [self applyHeroIcon:@"power" color:MDThemeMuted()];
        _heroTitleLabel.text = MD_OBF_STR("Session Off");
        _heroSubtitleLabel.text = @"Tap Activate to initialize exploit & overlay.";

        _primaryBtn.enabled = YES;
        _primaryBtn.backgroundColor = MDThemeAccent();
        [_primaryBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [_primaryBtn setTitle:@"Activate" forState:UIControlStateNormal];
        _primaryBtn.layer.borderWidth = 0.0f;
        [_primarySpinner stopAnimating];
    }

    NSString *ver = [[NSBundle mainBundle].infoDictionary objectForKey:@"CFBundleShortVersionString"] ?: @"";
    _metaBadgeLabel.text = ver.length ? [NSString stringWithFormat:@"v%@ · iOS %@", ver, [[UIDevice currentDevice] systemVersion]] : @"";

    NSString *targetTitle = GameTargetIsMax() ? @"Free Fire Max" : @"Free Fire Vn";
    _targetValueLabel.text = targetTitle;
    _licenseValueLabel.text = [[MDLicenseManager shared] remainingDisplayString];

    [_targetRow setValueText:targetTitle color:MDThemeMuted()];

    BOOL espEnabled = ESPPrefsBool(MD_OBF_STR("EnableESP"), NO);
    NSInteger hz = (NSInteger)lroundf(ESPPrefsFloat(MD_OBF_STR("EspTickHz"), 60.0f));
    if (hz < 30) hz = 30;
    if (hz > 60) hz = 60;
    [_espAimRow setValueText:[NSString stringWithFormat:@"%@ · %ld Hz", espEnabled ? @"ON" : @"OFF", (long)hz]
                       color:(espEnabled ? MDThemeAccent() : MDThemeMuted())];

    BOOL autoBoot = ESPPrefsBool(MD_OBF_STR("AutoBootOnLaunch"), NO);
    BOOL keepAlive = ESPPrefsBool(MD_OBF_STR("KeepAliveOn"), YES);
    NSString *launchSummary = @"Standard";
    if (autoBoot && keepAlive) launchSummary = MD_OBF_STR("AutoBoot · KeepAlive");
    else if (keepAlive) launchSummary = MD_OBF_STR("KeepAlive");
    else if (autoBoot) launchSummary = MD_OBF_STR("AutoBoot");
    [_launchRow setValueText:launchSummary color:MDThemeMuted()];
}

- (void)applyPill:(NSString *)text color:(UIColor *)color {
    _statusPillLabel.text = text;
    _statusPillLabel.textColor = color;
    _statusDot.backgroundColor = color;
    _statusPill.backgroundColor = [color colorWithAlphaComponent:0.12f];
}

- (void)applyHeroIcon:(NSString *)symbol color:(UIColor *)color {
    _heroIconWrap.backgroundColor = [color colorWithAlphaComponent:0.12f];
    _heroIconView.image = MDUISymbol(symbol, 21.0f, UIFontWeightSemibold);
    _heroIconView.tintColor = color;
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
        vc.sheetPresentationController.preferredCornerRadius = 12.0f;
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
        vc.sheetPresentationController.preferredCornerRadius = 12.0f;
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
    [MDLog appendLine:@"RUN Starting a new session…"];

    if (!ESPPrefsBool(@"AutoVarCleanBeforeHUD", NO)) {
        [self markSessionRunning:YES];
        kernelBootStart();
        [self refreshStatus];
        return;
    }

    [MDLog appendLine:@"RUN Clearing leftovers before starting…"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [[varCleanController sharedInstance] runVarCleanNowWithCompletion:^(BOOL authorized) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (requestSerial != self.hudRequestSerial || !authorized) {
                    self.pendingHUDEnableUntil = 0;
                    [MDLog appendLine:@"ERR VarClean did not authorize — session not started."];
                    [self refreshStatus];
                    return;
                }
                [MDLog appendLine:@"OK VarClean done."];
                [self markSessionRunning:YES];
                kernelBootStart();
                [self refreshStatus];
            });
        }];
    });
}

@end
