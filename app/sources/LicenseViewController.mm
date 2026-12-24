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
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIView *statusCard;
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

    // Header badge
    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.backgroundColor = MDThemeAccent();
    iconWrap.layer.cornerRadius = 18.0f;
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:iconWrap];

    UIImageView *iconImg = [[UIImageView alloc] initWithImage:MDUISymbol(@"key.fill", 30.0f, UIFontWeightSemibold)];
    iconImg.tintColor = [UIColor whiteColor];
    iconImg.contentMode = UIViewContentModeScaleAspectFit;
    iconImg.translatesAutoresizingMaskIntoConstraints = NO;
    [iconWrap addSubview:iconImg];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = MDBrandActivationTitle();
    titleLbl.font = MDThemeFont(24.0f, UIFontWeightBold);
    titleLbl.textColor = MDThemeText();
    titleLbl.textAlignment = NSTextAlignmentCenter;
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:titleLbl];

    UILabel *subLbl = [[UILabel alloc] init];
    subLbl.text = @"Nhập Key để kích hoạt và gắn chặt UUID máy.";
    subLbl.font = MDThemeFont(14.0f, UIFontWeightRegular);
    subLbl.textColor = MDThemeMuted();
    subLbl.textAlignment = NSTextAlignmentCenter;
    subLbl.numberOfLines = 0;
    subLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:subLbl];

    // Status Card
    _statusCard = [[UIView alloc] init];
    _statusCard.backgroundColor = MDThemePanel();
    _statusCard.layer.cornerRadius = 12.0f;
    _statusCard.layer.borderWidth = 1.0f;
    _statusCard.layer.borderColor = MDThemeLine().CGColor;
    _statusCard.hidden = YES;
    _statusCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_statusCard];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.font = MDThemeFont(13.0f, UIFontWeightMedium);
    _statusLabel.numberOfLines = 0;
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_statusCard addSubview:_statusLabel];

    // UUID Card
    UIView *uuidCard = [[UIView alloc] init];
    uuidCard.backgroundColor = MDThemePanel();
    uuidCard.layer.cornerRadius = 14.0f;
    uuidCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:uuidCard];

    UILabel *uuidHdr = [[UILabel alloc] init];
    uuidHdr.text = @"UUID THIẾT BỊ (CỐ ĐỊNH THEO MÁY)";
    uuidHdr.font = MDThemeFont(11.0f, UIFontWeightBold);
    uuidHdr.textColor = MDThemeMuted();
    uuidHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [uuidCard addSubview:uuidHdr];

    _uuidLabel = [[UILabel alloc] init];
    _uuidLabel.text = [MDLicenseManager shared].deviceUUID;
    _uuidLabel.font = MDUIMonoFont(13.0f, UIFontWeightSemibold);
    _uuidLabel.textColor = MDThemeText();
    _uuidLabel.numberOfLines = 0;
    _uuidLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [uuidCard addSubview:_uuidLabel];

    _uuidCopyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_uuidCopyBtn setTitle:@"Copy UUID" forState:UIControlStateNormal];
    _uuidCopyBtn.titleLabel.font = MDThemeFont(13.0f, UIFontWeightSemibold);
    [_uuidCopyBtn setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
    _uuidCopyBtn.backgroundColor = MDThemeAccentSoft(0.14f);
    _uuidCopyBtn.layer.cornerRadius = 8.0f;
    _uuidCopyBtn.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
    [_uuidCopyBtn addTarget:self action:@selector(copyUUIDTapped) forControlEvents:UIControlEventTouchUpInside];
    _uuidCopyBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [uuidCard addSubview:_uuidCopyBtn];

    UILabel *uuidNote = [[UILabel alloc] init];
    uuidNote.text = @"UUID lấy 1 lần và giữ nguyên ngay cả khi xoá app tải lại.";
    uuidNote.font = MDThemeFont(12.0f, UIFontWeightRegular);
    uuidNote.textColor = MDThemeMuted();
    uuidNote.numberOfLines = 0;
    uuidNote.translatesAutoresizingMaskIntoConstraints = NO;
    [uuidCard addSubview:uuidNote];

    // Key Input Card
    UIView *keyCard = [[UIView alloc] init];
    keyCard.backgroundColor = MDThemePanel();
    keyCard.layer.cornerRadius = 14.0f;
    keyCard.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:keyCard];

    UILabel *keyHdr = [[UILabel alloc] init];
    keyHdr.text = @"NHẬP LICENSE KEY";
    keyHdr.font = MDThemeFont(11.0f, UIFontWeightBold);
    keyHdr.textColor = MDThemeMuted();
    keyHdr.translatesAutoresizingMaskIntoConstraints = NO;
    [keyCard addSubview:keyHdr];

    UIView *fieldBox = [[UIView alloc] init];
    fieldBox.backgroundColor = MDThemePanel2();
    fieldBox.layer.cornerRadius = 10.0f;
    fieldBox.layer.borderWidth = 1.0f;
    fieldBox.layer.borderColor = MDThemeLine().CGColor;
    fieldBox.translatesAutoresizingMaskIntoConstraints = NO;
    [keyCard addSubview:fieldBox];

    _keyField = [[UITextField alloc] init];
    _keyField.placeholder = MDBrandKeyPlaceholder();
    _keyField.font = MDUIMonoFont(15.0f, UIFontWeightMedium);
    _keyField.textColor = MDThemeText();
    _keyField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    _keyField.autocorrectionType = UITextAutocorrectionTypeNo;
    _keyField.spellCheckingType = UITextSpellCheckingTypeNo;
    _keyField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _keyField.returnKeyType = UIReturnKeyGo;
    _keyField.delegate = self;
    _keyField.text = [MDLicenseManager shared].currentKey ?: @"";
    _keyField.translatesAutoresizingMaskIntoConstraints = NO;
    [fieldBox addSubview:_keyField];

    _pasteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_pasteBtn setTitle:@"Dán" forState:UIControlStateNormal];
    _pasteBtn.titleLabel.font = MDThemeFont(13.0f, UIFontWeightSemibold);
    [_pasteBtn setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
    [_pasteBtn addTarget:self action:@selector(pasteKeyTapped) forControlEvents:UIControlEventTouchUpInside];
    _pasteBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [fieldBox addSubview:_pasteBtn];

    _activateBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_activateBtn setTitle:@"Kích hoạt Key" forState:UIControlStateNormal];
    _activateBtn.titleLabel.font = MDThemeFont(16.0f, UIFontWeightBold);
    [_activateBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _activateBtn.backgroundColor = MDThemeAccent();
    _activateBtn.layer.cornerRadius = 11.0f;
    [_activateBtn addTarget:self action:@selector(activateTapped) forControlEvents:UIControlEventTouchUpInside];
    _activateBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [keyCard addSubview:_activateBtn];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = [UIColor whiteColor];
    _spinner.hidesWhenStopped = YES;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_activateBtn addSubview:_spinner];

    UIButton *contactBtn = nil;
    if (MDBrandShowContact()) {
        contactBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [contactBtn setTitle:MDBrandContactTitle() forState:UIControlStateNormal];
        contactBtn.titleLabel.font = MDThemeFont(14.0f, UIFontWeightMedium);
        [contactBtn setTitleColor:MDThemeBlue() forState:UIControlStateNormal];
        [contactBtn addTarget:self action:@selector(contactTapped) forControlEvents:UIControlEventTouchUpInside];
        contactBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:contactBtn];
    }

    [NSLayoutConstraint activateConstraints:@[
        [iconWrap.topAnchor constraintEqualToAnchor:content.topAnchor constant:36.0f],
        [iconWrap.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:64.0f],
        [iconWrap.heightAnchor constraintEqualToConstant:64.0f],

        [iconImg.centerXAnchor constraintEqualToAnchor:iconWrap.centerXAnchor],
        [iconImg.centerYAnchor constraintEqualToAnchor:iconWrap.centerYAnchor],
        [iconImg.widthAnchor constraintEqualToConstant:32.0f],
        [iconImg.heightAnchor constraintEqualToConstant:32.0f],

        [titleLbl.topAnchor constraintEqualToAnchor:iconWrap.bottomAnchor constant:14.0f],
        [titleLbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.0f],
        [titleLbl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.0f],

        [subLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:6.0f],
        [subLbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.0f],
        [subLbl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.0f],

        [_statusCard.topAnchor constraintEqualToAnchor:subLbl.bottomAnchor constant:16.0f],
        [_statusCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [_statusCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [_statusLabel.topAnchor constraintEqualToAnchor:_statusCard.topAnchor constant:12.0f],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:_statusCard.leadingAnchor constant:14.0f],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:_statusCard.trailingAnchor constant:-14.0f],
        [_statusLabel.bottomAnchor constraintEqualToAnchor:_statusCard.bottomAnchor constant:-12.0f],

        [uuidCard.topAnchor constraintEqualToAnchor:_statusCard.bottomAnchor constant:14.0f],
        [uuidCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [uuidCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [uuidHdr.topAnchor constraintEqualToAnchor:uuidCard.topAnchor constant:14.0f],
        [uuidHdr.leadingAnchor constraintEqualToAnchor:uuidCard.leadingAnchor constant:16.0f],
        [uuidHdr.trailingAnchor constraintEqualToAnchor:uuidCard.trailingAnchor constant:-16.0f],

        [_uuidLabel.topAnchor constraintEqualToAnchor:uuidHdr.bottomAnchor constant:6.0f],
        [_uuidLabel.leadingAnchor constraintEqualToAnchor:uuidCard.leadingAnchor constant:16.0f],
        [_uuidLabel.trailingAnchor constraintEqualToAnchor:uuidCard.trailingAnchor constant:-16.0f],

        [_uuidCopyBtn.topAnchor constraintEqualToAnchor:_uuidLabel.bottomAnchor constant:10.0f],
        [_uuidCopyBtn.leadingAnchor constraintEqualToAnchor:uuidCard.leadingAnchor constant:16.0f],

        [uuidNote.topAnchor constraintEqualToAnchor:_uuidCopyBtn.bottomAnchor constant:10.0f],
        [uuidNote.leadingAnchor constraintEqualToAnchor:uuidCard.leadingAnchor constant:16.0f],
        [uuidNote.trailingAnchor constraintEqualToAnchor:uuidCard.trailingAnchor constant:-16.0f],
        [uuidNote.bottomAnchor constraintEqualToAnchor:uuidCard.bottomAnchor constant:-14.0f],

        [keyCard.topAnchor constraintEqualToAnchor:uuidCard.bottomAnchor constant:14.0f],
        [keyCard.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0f],
        [keyCard.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0f],

        [keyHdr.topAnchor constraintEqualToAnchor:keyCard.topAnchor constant:14.0f],
        [keyHdr.leadingAnchor constraintEqualToAnchor:keyCard.leadingAnchor constant:16.0f],
        [keyHdr.trailingAnchor constraintEqualToAnchor:keyCard.trailingAnchor constant:-16.0f],

        [fieldBox.topAnchor constraintEqualToAnchor:keyHdr.bottomAnchor constant:10.0f],
        [fieldBox.leadingAnchor constraintEqualToAnchor:keyCard.leadingAnchor constant:16.0f],
        [fieldBox.trailingAnchor constraintEqualToAnchor:keyCard.trailingAnchor constant:-16.0f],
        [fieldBox.heightAnchor constraintEqualToConstant:48.0f],

        [_keyField.leadingAnchor constraintEqualToAnchor:fieldBox.leadingAnchor constant:12.0f],
        [_keyField.centerYAnchor constraintEqualToAnchor:fieldBox.centerYAnchor],
        [_keyField.trailingAnchor constraintEqualToAnchor:_pasteBtn.leadingAnchor constant:-8.0f],

        [_pasteBtn.trailingAnchor constraintEqualToAnchor:fieldBox.trailingAnchor constant:-12.0f],
        [_pasteBtn.centerYAnchor constraintEqualToAnchor:fieldBox.centerYAnchor],
        [_pasteBtn.widthAnchor constraintGreaterThanOrEqualToConstant:40.0f],

        [_activateBtn.topAnchor constraintEqualToAnchor:fieldBox.bottomAnchor constant:14.0f],
        [_activateBtn.leadingAnchor constraintEqualToAnchor:keyCard.leadingAnchor constant:16.0f],
        [_activateBtn.trailingAnchor constraintEqualToAnchor:keyCard.trailingAnchor constant:-16.0f],
        [_activateBtn.heightAnchor constraintEqualToConstant:48.0f],
        [_activateBtn.bottomAnchor constraintEqualToAnchor:keyCard.bottomAnchor constant:-16.0f],

        [_spinner.trailingAnchor constraintEqualToAnchor:_activateBtn.trailingAnchor constant:-16.0f],
        [_spinner.centerYAnchor constraintEqualToAnchor:_activateBtn.centerYAnchor],
    ]];

    if (contactBtn) {
        [NSLayoutConstraint activateConstraints:@[
            [contactBtn.topAnchor constraintEqualToAnchor:keyCard.bottomAnchor constant:18.0f],
            [contactBtn.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
            [contactBtn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-32.0f],
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [keyCard.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-32.0f],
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

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self activateTapped];
    return YES;
}

- (void)setLoading:(BOOL)loading title:(NSString *)title {
    _activateBtn.enabled = !loading;
    _keyField.enabled = !loading;
    _pasteBtn.enabled = !loading;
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
        _statusLabel.textColor = MDThemeRed();
        _statusCard.layer.borderColor = MDThemeRed().CGColor;
        _statusCard.backgroundColor = [MDThemeRed() colorWithAlphaComponent:0.08f];
    } else {
        _statusLabel.textColor = MDThemeAccent();
        _statusCard.layer.borderColor = MDThemeAccent().CGColor;
        _statusCard.backgroundColor = MDThemeAccentSoft(0.10f);
    }
}

- (void)beginAutoVerifySavedKey {
    [self setLoading:YES title:@"Đang kiểm tra Key đã lưu..."];
    [self showStatus:@"Đang xác thực thiết bị với máy chủ..." isError:NO];

    __weak __typeof(self) weakSelf = self;
    [[MDLicenseManager shared] verifySavedKeyWithCompletion:^(BOOL ok, NSString *code, NSString *message) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self setLoading:NO title:@"Kích hoạt Key"];
        if (ok) {
            [self showStatus:@"Xác thực thành công!" isError:NO];
            if (self.onAuthorized) self.onAuthorized();
        } else {
            if ([code isEqualToString:@"NO_KEY"]) {
                [self showStatus:@"" isError:NO];
            } else {
                [self showStatus:message isError:YES];
            }
        }
    }];
}

- (void)copyUUIDTapped {
    [UIPasteboard generalPasteboard].string = [MDLicenseManager shared].deviceUUID ?: @"";
    [_uuidCopyBtn setTitle:@"Đã copy UUID ✓" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.uuidCopyBtn setTitle:@"Copy UUID" forState:UIControlStateNormal];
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
