#import "LicenseViewController.h"
#import "MDLicenseManager.h"
#import "MDBrand.h"
#import "MDShield.h"
#import "MDTheme.h"
#import "MDUI.h"

#import <SafariServices/SafariServices.h>

@interface LicenseViewController () <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UILabel *uuidLabel;
@property (nonatomic, strong) UIButton *uuidCopyBtn;
@property (nonatomic, strong) UITextField *keyField;
@property (nonatomic, strong) UIButton *pasteBtn;
@property (nonatomic, strong) UIButton *activateBtn;
@property (nonatomic, strong) UIButton *gateBtn;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIView *statusCard;
@property (nonatomic, strong) UIImageView *statusIcon;
@property (nonatomic, strong) UILabel *statusLabel;
@end

@implementation LicenseViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDThemeBg();

    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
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

    UIButton *closeBtn = nil;
    if (_allowManualDismiss) {
        closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [closeBtn setTitle:@"Đóng" forState:UIControlStateNormal];
        closeBtn.titleLabel.font = MDThemeFont(15.0f, UIFontWeightSemibold);
        [closeBtn setTitleColor:MDThemeMuted() forState:UIControlStateNormal];
        [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
        closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:closeBtn];
    }

    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.backgroundColor = MDThemeAccentSoft(0.14f);
    iconWrap.layer.cornerRadius = 16.0f;
    iconWrap.layer.borderWidth = 1.0f;
    iconWrap.layer.borderColor = MDThemeAccentSoft(0.28f).CGColor;
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:iconWrap];

    UIImageView *iconImg = [[UIImageView alloc] initWithImage:MDUISymbol(@"key.fill", 26.0f, UIFontWeightSemibold)];
    iconImg.tintColor = MDThemeAccent();
    iconImg.contentMode = UIViewContentModeScaleAspectFit;
    iconImg.translatesAutoresizingMaskIntoConstraints = NO;
    [iconWrap addSubview:iconImg];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = MDBrandActivationTitle();
    titleLbl.font = MDThemeFont(22.0f, UIFontWeightBold);
    titleLbl.textColor = MDThemeText();
    titleLbl.textAlignment = NSTextAlignmentCenter;
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:titleLbl];

    UILabel *subLbl = [[UILabel alloc] init];
    subLbl.text = _allowManualDismiss ? @"Đổi hoặc gia hạn License Key mới" : @"Xác thực bản quyền qua máy chủ bảo mật";
    subLbl.font = MDThemeFont(14.0f, UIFontWeightRegular);
    subLbl.textColor = MDThemeMuted();
    subLbl.textAlignment = NSTextAlignmentCenter;
    subLbl.numberOfLines = 0;
    subLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:subLbl];

    _statusCard = [[UIView alloc] init];
    _statusCard.backgroundColor = MDThemePanel();
    _statusCard.layer.cornerRadius = 12.0f;
    _statusCard.layer.borderWidth = 1.0f;
    _statusCard.layer.borderColor = MDThemeLine().CGColor;
    _statusCard.hidden = YES;
    _statusCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_statusCard];

    _statusIcon = [[UIImageView alloc] init];
    _statusIcon.contentMode = UIViewContentModeScaleAspectFit;
    _statusIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusCard addSubview:_statusIcon];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.font = MDThemeFont(13.0f, UIFontWeightMedium);
    _statusLabel.numberOfLines = 0;
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusCard addSubview:_statusLabel];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = MDThemePanel();
    card.layer.cornerRadius = 16.0f;
    card.layer.borderWidth = 1.0f;
    card.layer.borderColor = MDThemeLine().CGColor;
    card.layer.shadowColor = [UIColor blackColor].CGColor;
    card.layer.shadowOpacity = 0.04f;
    card.layer.shadowRadius = 10.0f;
    card.layer.shadowOffset = CGSizeMake(0.0f, 4.0f);
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:card];

    UILabel *uuidHdr = [[UILabel alloc] init];
    uuidHdr.text = @"DEVICE UUID";
    uuidHdr.font = MDThemeFont(11.0f, UIFontWeightBold);
    uuidHdr.textColor = MDThemeMuted();
    uuidHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:uuidHdr];

    _uuidCopyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_uuidCopyBtn setTitle:@"Copy" forState:UIControlStateNormal];
    _uuidCopyBtn.titleLabel.font = MDThemeFont(12.0f, UIFontWeightSemibold);
    [_uuidCopyBtn setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
    _uuidCopyBtn.backgroundColor = MDThemeAccentSoft(0.12f);
    _uuidCopyBtn.layer.cornerRadius = 7.0f;
    _uuidCopyBtn.contentEdgeInsets = UIEdgeInsetsMake(4.0f, 10.0f, 4.0f, 10.0f);
    [_uuidCopyBtn addTarget:self action:@selector(copyUUIDTapped) forControlEvents:UIControlEventTouchUpInside];
    _uuidCopyBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:_uuidCopyBtn];

    _uuidLabel = [[UILabel alloc] init];
    _uuidLabel.text = [MDLicenseManager shared].deviceUUID;
    _uuidLabel.font = MDUIMonoFont(12.5f, UIFontWeightMedium);
    _uuidLabel.textColor = MDThemeText();
    _uuidLabel.numberOfLines = 0;
    _uuidLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:_uuidLabel];

    UIView *divider = [[UIView alloc] init];
    divider.backgroundColor = MDThemeLine();
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:divider];

    UILabel *keyHdr = [[UILabel alloc] init];
    keyHdr.text = @"LICENSE KEY";
    keyHdr.font = MDThemeFont(11.0f, UIFontWeightBold);
    keyHdr.textColor = MDThemeMuted();
    keyHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:keyHdr];

    UIView *fieldBox = [[UIView alloc] init];
    fieldBox.backgroundColor = MDThemePanel2();
    fieldBox.layer.cornerRadius = 12.0f;
    fieldBox.layer.borderWidth = 1.0f;
    fieldBox.layer.borderColor = MDThemeLine().CGColor;
    fieldBox.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:fieldBox];

    _keyField = [[UITextField alloc] init];
    _keyField.placeholder = MDBrandKeyPlaceholder();
    _keyField.font = MDUIMonoFont(15.0f, UIFontWeightSemibold);
    _keyField.textColor = MDThemeText();
    _keyField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    _keyField.autocorrectionType = UITextAutocorrectionTypeNo;
    _keyField.spellCheckingType = UITextSpellCheckingTypeNo;
    _keyField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _keyField.returnKeyType = UIReturnKeyGo;
    _keyField.delegate = self;
    _keyField.translatesAutoresizingMaskIntoConstraints = NO;
    [fieldBox addSubview:_keyField];

    _pasteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pasteBtn setTitle:@"Dán" forState:UIControlStateNormal];
    _pasteBtn.titleLabel.font = MDThemeFont(12.5f, UIFontWeightSemibold);
    [_pasteBtn setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
    _pasteBtn.backgroundColor = MDThemePanel();
    _pasteBtn.layer.cornerRadius = 7.0f;
    _pasteBtn.layer.borderWidth = 1.0f;
    _pasteBtn.layer.borderColor = MDThemeLine().CGColor;
    _pasteBtn.contentEdgeInsets = UIEdgeInsetsMake(5.0f, 10.0f, 5.0f, 10.0f);
    [_pasteBtn addTarget:self action:@selector(pasteKeyTapped) forControlEvents:UIControlEventTouchUpInside];
    _pasteBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [fieldBox addSubview:_pasteBtn];

    _activateBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_activateBtn setTitle:@"Kích hoạt Key" forState:UIControlStateNormal];
    _activateBtn.titleLabel.font = MDThemeFont(15.5f, UIFontWeightBold);
    [_activateBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _activateBtn.backgroundColor = MDThemeAccent();
    _activateBtn.layer.cornerRadius = 12.0f;
    [_activateBtn addTarget:self action:@selector(activateTapped) forControlEvents:UIControlEventTouchUpInside];
    _activateBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:_activateBtn];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = [UIColor whiteColor];
    _spinner.hidesWhenStopped = YES;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_activateBtn addSubview:_spinner];

    _gateBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_gateBtn setTitle:@"Mở cổng xác thực bản quyền" forState:UIControlStateNormal];
    _gateBtn.titleLabel.font = MDThemeFont(13.5f, UIFontWeightSemibold);
    [_gateBtn setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
    [_gateBtn addTarget:self action:@selector(reopenGateTapped) forControlEvents:UIControlEventTouchUpInside];
    _gateBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_gateBtn];

    UIButton *contactBtn = nil;
    if (MDBrandShowContact()) {
        contactBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [contactBtn setTitle:MDBrandContactTitle() forState:UIControlStateNormal];
        contactBtn.titleLabel.font = MDThemeFont(13.5f, UIFontWeightSemibold);
        [contactBtn setTitleColor:MDThemeBlue() forState:UIControlStateNormal];
        [contactBtn addTarget:self action:@selector(contactTapped) forControlEvents:UIControlEventTouchUpInside];
        contactBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:contactBtn];
    }

    if (closeBtn) {
        [NSLayoutConstraint activateConstraints:@[
            [closeBtn.topAnchor constraintEqualToAnchor:content.topAnchor constant:14.0f],
            [closeBtn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18.0f],
        ]];
    }

    [NSLayoutConstraint activateConstraints:@[
        [iconWrap.topAnchor constraintEqualToAnchor:content.topAnchor constant:42.0f],
        [iconWrap.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:56.0f],
        [iconWrap.heightAnchor constraintEqualToConstant:56.0f],

        [iconImg.centerXAnchor constraintEqualToAnchor:iconWrap.centerXAnchor],
        [iconImg.centerYAnchor constraintEqualToAnchor:iconWrap.centerYAnchor],
        [iconImg.widthAnchor constraintEqualToConstant:26.0f],
        [iconImg.heightAnchor constraintEqualToConstant:26.0f],

        [titleLbl.topAnchor constraintEqualToAnchor:iconWrap.bottomAnchor constant:12.0f],
        [titleLbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.0f],
        [titleLbl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.0f],

        [subLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:4.0f],
        [subLbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.0f],
        [subLbl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.0f],

        [_statusCard.topAnchor constraintEqualToAnchor:subLbl.bottomAnchor constant:16.0f],
        [_statusCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [_statusCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [_statusIcon.leadingAnchor constraintEqualToAnchor:_statusCard.leadingAnchor constant:12.0f],
        [_statusIcon.centerYAnchor constraintEqualToAnchor:_statusCard.centerYAnchor],
        [_statusIcon.widthAnchor constraintEqualToConstant:18.0f],
        [_statusIcon.heightAnchor constraintEqualToConstant:18.0f],

        [_statusLabel.topAnchor constraintEqualToAnchor:_statusCard.topAnchor constant:11.0f],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:_statusIcon.trailingAnchor constant:10.0f],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:_statusCard.trailingAnchor constant:-12.0f],
        [_statusLabel.bottomAnchor constraintEqualToAnchor:_statusCard.bottomAnchor constant:-11.0f],

        [card.topAnchor constraintEqualToAnchor:_statusCard.bottomAnchor constant:14.0f],
        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [uuidHdr.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0f],
        [uuidHdr.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0f],

        [_uuidCopyBtn.centerYAnchor constraintEqualToAnchor:uuidHdr.centerYAnchor],
        [_uuidCopyBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0f],

        [_uuidLabel.topAnchor constraintEqualToAnchor:uuidHdr.bottomAnchor constant:8.0f],
        [_uuidLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0f],
        [_uuidLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0f],

        [divider.topAnchor constraintEqualToAnchor:_uuidLabel.bottomAnchor constant:14.0f],
        [divider.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0f],
        [divider.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0f],
        [divider.heightAnchor constraintEqualToConstant:1.0f],

        [keyHdr.topAnchor constraintEqualToAnchor:divider.bottomAnchor constant:14.0f],
        [keyHdr.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0f],
        [keyHdr.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0f],

        [fieldBox.topAnchor constraintEqualToAnchor:keyHdr.bottomAnchor constant:8.0f],
        [fieldBox.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0f],
        [fieldBox.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0f],
        [fieldBox.heightAnchor constraintEqualToConstant:48.0f],

        [_keyField.leadingAnchor constraintEqualToAnchor:fieldBox.leadingAnchor constant:12.0f],
        [_keyField.centerYAnchor constraintEqualToAnchor:fieldBox.centerYAnchor],
        [_keyField.trailingAnchor constraintEqualToAnchor:_pasteBtn.leadingAnchor constant:-8.0f],

        [_pasteBtn.trailingAnchor constraintEqualToAnchor:fieldBox.trailingAnchor constant:-8.0f],
        [_pasteBtn.centerYAnchor constraintEqualToAnchor:fieldBox.centerYAnchor],

        [_activateBtn.topAnchor constraintEqualToAnchor:fieldBox.bottomAnchor constant:14.0f],
        [_activateBtn.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0f],
        [_activateBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0f],
        [_activateBtn.heightAnchor constraintEqualToConstant:50.0f],
        [_activateBtn.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16.0f],

        [_spinner.trailingAnchor constraintEqualToAnchor:_activateBtn.trailingAnchor constant:-16.0f],
        [_spinner.centerYAnchor constraintEqualToAnchor:_activateBtn.centerYAnchor],

        [_gateBtn.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:16.0f],
        [_gateBtn.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
    ]];

    if (contactBtn) {
        [NSLayoutConstraint activateConstraints:@[
            [contactBtn.topAnchor constraintEqualToAnchor:_gateBtn.bottomAnchor constant:10.0f],
            [contactBtn.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
            [contactBtn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28.0f],
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [_gateBtn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28.0f],
        ]];
    }

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboard)];
    tap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:tap];

    if (_initialStatusMessage.length > 0) {
        [self showStatus:_initialStatusMessage isError:_initialStatusIsError];
    }
    if (_autoCheckingSavedKey) {
        [self beginAutoVerifySavedKey];
    }
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self activateTapped];
    return YES;
}

- (void)setLoading:(BOOL)loading title:(NSString *)title {
    _activateBtn.enabled = !loading;
    _activateBtn.alpha = loading ? 0.85f : 1.0f;
    _keyField.enabled = !loading;
    _pasteBtn.enabled = !loading;
    _gateBtn.enabled = !loading;
    if (loading) {
        [_activateBtn setTitle:title forState:UIControlStateNormal];
        [_spinner startAnimating];
    } else {
        [_activateBtn setTitle:@"Kích hoạt Key" forState:UIControlStateNormal];
        [_spinner stopAnimating];
    }
}

- (void)showStatus:(NSString *)message isError:(BOOL)isError {
    if (message.length == 0) {
        _statusCard.hidden = YES;
        return;
    }
    _statusCard.hidden = NO;
    _statusLabel.text = message;
    if (isError) {
        _statusIcon.image = MDUISymbol(@"exclamationmark.triangle.fill", 16.0f, UIFontWeightSemibold);
        _statusIcon.tintColor = MDThemeRed();
        _statusLabel.textColor = MDThemeRed();
        _statusCard.layer.borderColor = [MDThemeRed() colorWithAlphaComponent:0.35f].CGColor;
        _statusCard.backgroundColor = [MDThemeRed() colorWithAlphaComponent:0.08f];
    } else {
        _statusIcon.image = MDUISymbol(@"checkmark.circle.fill", 16.0f, UIFontWeightSemibold);
        _statusIcon.tintColor = MDThemeAccent();
        _statusLabel.textColor = MDThemeAccent();
        _statusCard.layer.borderColor = MDThemeAccentSoft(0.35f).CGColor;
        _statusCard.backgroundColor = MDThemeAccentSoft(0.10f);
    }
}

- (void)beginAutoVerifySavedKey {
    [self showStatus:@"Đang đồng bộ xác thực với cổng bản quyền..." isError:NO];
    __weak __typeof(self) weakSelf = self;
    [[MDLicenseManager shared] verifySavedKeyWithCompletion:^(BOOL ok, __unused NSString *code, NSString *message) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (ok) {
            [self showStatus:@"Xác thực thành công!" isError:NO];
            if (self.onAuthorized) self.onAuthorized();
        } else {
            [self showStatus:message isError:NO];
        }
    }];
}

- (void)reopenGateTapped {
    __weak __typeof(self) weakSelf = self;
    [[MDLicenseManager shared] startWithAuthorizedHandler:^{
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (self.onAuthorized) self.onAuthorized();
    } revokedHandler:^(NSString *reason) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self showStatus:reason isError:YES];
    }];
}

- (void)copyUUIDTapped {
    [UIPasteboard generalPasteboard].string = [MDLicenseManager shared].deviceUUID ?: @"";
    [_uuidCopyBtn setTitle:@"Copied ✓" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.uuidCopyBtn setTitle:@"Copy" forState:UIControlStateNormal];
    });
}

- (void)pasteKeyTapped {
    NSString *clip = [UIPasteboard generalPasteboard].string;
    if (clip.length > 0) {
        _keyField.text = [[clip stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    }
}

- (void)activateTapped {
    [self.view endEditing:YES];
    NSString *key = _keyField.text ?: @"";
    [self setLoading:YES title:@"Đang kích hoạt..."];
    [self showStatus:@"Đang xác thực Key với máy chủ..." isError:NO];

    __weak __typeof(self) weakSelf = self;
    [[MDLicenseManager shared] activateKey:key completion:^(BOOL ok, __unused NSString *code, NSString *message) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self setLoading:NO title:@"Kích hoạt Key"];
        if (ok) {
            [self showStatus:message isError:NO];
            if (self.onAuthorized) self.onAuthorized();
        } else {
            [self showStatus:message isError:YES];
        }
    }];
}

- (void)contactTapped {
    if (!MDBrandShowContact()) return;
    NSString *handle = MDBrandContactHandle();
    if (handle.length == 0) return;
    NSURL *appURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@", MD_OBF_STR("tg://resolve?domain="), handle]];
    if (appURL && [[UIApplication sharedApplication] canOpenURL:appURL]) {
        [[UIApplication sharedApplication] openURL:appURL options:@{} completionHandler:nil];
        return;
    }
    NSURL *webURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@", MD_OBF_STR("https://t.me/"), handle]];
    if (!webURL) return;
    if (@available(iOS 15.0, *)) {
        [self presentViewController:[[SFSafariViewController alloc] initWithURL:webURL] animated:YES completion:nil];
    } else {
        [[UIApplication sharedApplication] openURL:webURL options:@{} completionHandler:nil];
    }
}

@end
