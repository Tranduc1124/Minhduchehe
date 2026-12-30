#import "BootLogViewController.h"
#import "MDLogView.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "MDLog.h"
#import "MDShield.h"

#import <QuartzCore/QuartzCore.h>

@interface BootLogViewController ()
@property (nonatomic, strong) UIView *barTop;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *hideButton;
@property (nonatomic, strong) MDLogView *logView;
@end

@implementation BootLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDThemeBg();

    _barTop = [[UIView alloc] initWithFrame:CGRectZero];
    _barTop.backgroundColor = MDThemePanel();
    [self.view addSubview:_barTop];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = MDText(MD_OBF_STR("Activity"), MD_OBF_STR("Hoạt động"));
    _titleLabel.font = MDThemeFont(17.0f, UIFontWeightSemibold);
    _titleLabel.textColor = MDThemeText();
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    [_barTop addSubview:_titleLabel];

    _hideButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_hideButton setTitle:MDText(MD_OBF_STR("Hide"), MD_OBF_STR("Đóng")) forState:UIControlStateNormal];
    _hideButton.titleLabel.font = MDThemeFont(16.5f, UIFontWeightSemibold);
    [_hideButton setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
    [_hideButton addTarget:self
                    action:@selector(hideTapped)
          forControlEvents:UIControlEventTouchUpInside];
    [_barTop addSubview:_hideButton];

    UIView *topSep = [[UIView alloc] initWithFrame:CGRectZero];
    topSep.backgroundColor = MDThemeLine();
    topSep.tag = 8101;
    [_barTop addSubview:topSep];

    _logView = [[MDLogView alloc] initWithFrame:CGRectZero];
    [self.view addSubview:_logView];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [_logView refresh];
}

- (void)hideTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat w = CGRectGetWidth(self.view.bounds);
    CGFloat h = CGRectGetHeight(self.view.bounds);

    CGFloat topH = 54.0f + insets.top;
    _barTop.frame = CGRectMake(0.0f, 0.0f, w, topH);

    UIView *topSep = [_barTop viewWithTag:8101];
    topSep.frame = CGRectMake(0.0f, CGRectGetHeight(_barTop.frame) - 1.0f, w, 1.0f);

    CGFloat hideW = 64.0f;
    _hideButton.frame = CGRectMake(w - hideW - 14.0f, insets.top + 9.0f, hideW, 36.0f);
    _titleLabel.frame = CGRectMake(0.0f, insets.top + 9.0f, w, 36.0f);

    _logView.frame = CGRectMake(0.0f, CGRectGetMaxY(_barTop.frame), w,
                                h - insets.bottom - CGRectGetMaxY(_barTop.frame));
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [_logView refresh];
}

@end
