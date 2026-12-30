#import "LogViewController.h"
#import "MDLogView.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "MDShield.h"

@interface LogViewController ()
@property (nonatomic, strong) MDLogView *logView;
@end

@implementation LogViewController {
    id _themeObserver;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = MDText(MD_OBF_STR("Log"), MD_OBF_STR("Nhật ký"));
    self.view.backgroundColor = MDThemeBg();
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);

    __weak __typeof(self) weakSelf = self;
    _themeObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:MDThemeDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        __strong __typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.title = MDText(MD_OBF_STR("Log"), MD_OBF_STR("Nhật ký"));
        MDUIApplyNavigationBarStyle(s.navigationController.navigationBar);
    }];

    _logView = [[MDLogView alloc] initWithFrame:CGRectZero];
    // Pinned to the safe area, not to a frame worked out from safeAreaInsets.
    // That inset is the status bar on its own and stops short of the
    // navigation bar, so the console started under the bar and the top of the
    // header card was hidden behind it.
    _logView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_logView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_logView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_logView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_logView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_logView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
}

- (void)dealloc {
    if (_themeObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_themeObserver];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = MDText(MD_OBF_STR("Log"), MD_OBF_STR("Nhật ký"));
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [_logView refresh];
}

@end