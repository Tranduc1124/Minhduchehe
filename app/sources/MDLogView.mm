#import "MDLogView.h"
#import "MDBrand.h"
#import "MDLog.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "MDShield.h"
#import <sys/utsname.h>

@interface MDLogView ()
@property (nonatomic, strong) UIView *headerCard;
@property (nonatomic, strong) MDAdaptiveAuraView *headerAura;
@property (nonatomic, strong) UIImageView *headerIcon;
@property (nonatomic, strong) UIImageView *headerWordmark;
@property (nonatomic, strong) UILabel *headerTitleFallback;
@property (nonatomic, strong) UILabel *headerMeta1;
@property (nonatomic, strong) UILabel *headerMeta2;
@property (nonatomic, strong) UIView *consoleCard;
@property (nonatomic, strong) UITextView *console;
@property (nonatomic, copy) NSString *lastRenderedText;
@end

@implementation MDLogView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = MDThemeBg();

    _headerCard = [[UIView alloc] initWithFrame:CGRectZero];
    _headerCard.backgroundColor = MDThemeConsoleCard();
    _headerCard.layer.cornerRadius = 16.0f;
    _headerCard.layer.borderWidth = 1.0f;
    _headerCard.clipsToBounds = YES;
    [self addSubview:_headerCard];

    _headerAura = [[MDAdaptiveAuraView alloc] initWithFrame:CGRectZero];
    _headerAura.alpha = 0.24f;
    [_headerCard addSubview:_headerAura];

    _headerIcon = [[UIImageView alloc] initWithImage:(MDUIImageNamed(MD_OBF_STR("icon")) ?: MDUISymbol(MD_OBF_STR("terminal.fill"), 20.0f, UIFontWeightSemibold))];
    _headerIcon.contentMode = UIViewContentModeScaleAspectFill;
    _headerIcon.layer.cornerRadius = 11.0f;
    _headerIcon.clipsToBounds = YES;
    _headerIcon.tintColor = MDThemeAccent();
    [_headerCard addSubview:_headerIcon];

    UIImage *wm = MDUIImageNamed(MD_OBF_STR("md_wordmark"));
    if (wm) {
        _headerWordmark = [[UIImageView alloc] initWithImage:wm];
        _headerWordmark.contentMode = UIViewContentModeScaleAspectFit;
        [_headerCard addSubview:_headerWordmark];
    } else {
        _headerTitleFallback = [[UILabel alloc] initWithFrame:CGRectZero];
        _headerTitleFallback.text = MDBrandDisplayName();
        _headerTitleFallback.font = MDUIMonoFont(15.0f, UIFontWeightBold);
        _headerTitleFallback.textColor = MDThemeText();
        [_headerCard addSubview:_headerTitleFallback];
    }

    NSString *version = @"—";
    NSString *build = @"0";
    NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
    if (info[MD_OBF_STR("CFBundleShortVersionString")]) version = info[MD_OBF_STR("CFBundleShortVersionString")];
    if (info[MD_OBF_STR("CFBundleVersion")]) build = info[MD_OBF_STR("CFBundleVersion")];

    NSString *model = MD_OBF_STR("Unknown");
    struct utsname u;
    if (uname(&u) == 0) model = [NSString stringWithCString:u.machine encoding:NSUTF8StringEncoding];

    _headerMeta1 = [[UILabel alloc] initWithFrame:CGRectZero];
    _headerMeta1.text = [NSString stringWithFormat:MD_OBF_STR("External · v%@ (%@)"), version, build];
    _headerMeta1.font = MDUIMonoFont(11.0f, UIFontWeightSemibold);
    _headerMeta1.textColor = MDThemeText();
    _headerMeta1.adjustsFontSizeToFitWidth = YES;
    _headerMeta1.minimumScaleFactor = 0.75f;
    [_headerCard addSubview:_headerMeta1];

    _headerMeta2 = [[UILabel alloc] initWithFrame:CGRectZero];
    _headerMeta2.text = [NSString stringWithFormat:MD_OBF_STR("%@ • iOS %@"), model, [[UIDevice currentDevice] systemVersion]];
    _headerMeta2.font = MDUIMonoFont(11.0f, UIFontWeightRegular);
    _headerMeta2.textColor = MDThemeMuted();
    _headerMeta2.adjustsFontSizeToFitWidth = YES;
    _headerMeta2.minimumScaleFactor = 0.75f;
    [_headerCard addSubview:_headerMeta2];

    _consoleCard = [[UIView alloc] initWithFrame:CGRectZero];
    _consoleCard.backgroundColor = MDThemeConsoleBg();
    _consoleCard.layer.cornerRadius = 16.0f;
    _consoleCard.layer.borderWidth = 1.0f;
    _consoleCard.clipsToBounds = YES;
    [self addSubview:_consoleCard];

    _console = [[UITextView alloc] initWithFrame:CGRectZero];
    _console.editable = NO;
    _console.scrollEnabled = YES;
    _console.backgroundColor = [UIColor clearColor];
    _console.font = MDUIMonoFont(10.5f, UIFontWeightRegular);
    _console.textColor = MDThemeText();
    _console.textContainerInset = UIEdgeInsetsMake(12.0f, 12.0f, 14.0f, 12.0f);
    _console.textContainer.lineFragmentPadding = 0.0f;
    _console.alwaysBounceVertical = YES;
    [_consoleCard addSubview:_console];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(logChanged)
                                                 name:MDLogDidAppendNotification
                                               object:nil];
    [self syncLayerColors];
    [self refresh];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)syncLayerColors {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    CGColorRef lineCG = [MDThemeLine() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    _headerCard.layer.borderColor = lineCG;
    _consoleCard.layer.borderColor = lineCG;
    _headerAura.alpha = isDark ? 0.32f : 0.22f;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncLayerColors];
    // Re-colorize console lines for the newly active Light/Dark palette.
    _lastRenderedText = nil;
    [self refresh];
}

- (void)logChanged {
    [self refresh];
}

- (void)refresh {
    NSString *t = [MDLog text];
    if (_lastRenderedText && [_lastRenderedText isEqualToString:t]) return;
    _lastRenderedText = [t copy];
    _console.attributedText = [self colourisedText:t];
    [self scrollToBottom];
}

- (UIColor *)colourForLine:(NSString *)line isDark:(BOOL)isDark {
    NSString *head = [[line componentsSeparatedByString:@" "] firstObject] ?: @"";
    if (isDark) {
        if ([head isEqualToString:MD_OBF_STR("RUN")])     return [UIColor colorWithRed:1.00f green:0.84f blue:0.24f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("KRW")])     return [UIColor colorWithRed:0.97f green:0.57f blue:0.73f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("DONE")])    return [UIColor colorWithRed:0.36f green:0.84f blue:1.00f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("CLEANUP")]) return [UIColor colorWithRed:0.82f green:0.79f blue:0.86f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("OK")])      return [UIColor colorWithRed:0.26f green:0.87f blue:0.56f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("WARN")])    return [UIColor colorWithRed:1.00f green:0.65f blue:0.23f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("ERR")])     return [UIColor colorWithRed:1.00f green:0.36f blue:0.44f alpha:1.0f];
        if ([line hasPrefix:@"["])             return [UIColor colorWithRed:0.66f green:0.61f blue:0.70f alpha:1.0f];
        return [UIColor colorWithRed:0.91f green:0.88f blue:0.91f alpha:1.0f];
    } else {
        if ([head isEqualToString:MD_OBF_STR("RUN")])     return [UIColor colorWithRed:0.72f green:0.44f blue:0.00f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("KRW")])     return [UIColor colorWithRed:0.80f green:0.22f blue:0.46f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("DONE")])    return [UIColor colorWithRed:0.05f green:0.50f blue:0.64f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("CLEANUP")]) return [UIColor colorWithRed:0.40f green:0.36f blue:0.42f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("OK")])      return [UIColor colorWithRed:0.07f green:0.54f blue:0.34f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("WARN")])    return [UIColor colorWithRed:0.78f green:0.40f blue:0.00f alpha:1.0f];
        if ([head isEqualToString:MD_OBF_STR("ERR")])     return [UIColor colorWithRed:0.82f green:0.16f blue:0.28f alpha:1.0f];
        if ([line hasPrefix:@"["])             return [UIColor colorWithRed:0.46f green:0.41f blue:0.46f alpha:1.0f];
        return [UIColor colorWithRed:0.12f green:0.10f blue:0.14f alpha:1.0f];
    }
}

- (NSAttributedString *)colourisedText:(NSString *)text {
    BOOL isDark = NO;
    if (@available(iOS 13.0, *)) {
        isDark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    UIFont *font = MDUIMonoFont(10.5f, UIFontWeightRegular);
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];
    __block BOOL isFirst = YES;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByLines | NSStringEnumerationSubstringNotRequired
                          usingBlock:^(NSString *substring, NSRange substringRange,
                                       NSRange enclosingRange, BOOL *stop) {
        if (!isFirst) {
            [out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
        }
        isFirst = NO;
        NSRange lineRange = substringRange;
        if (lineRange.length > 0 && [text characterAtIndex:NSMaxRange(lineRange) - 1] == '\n') {
            lineRange.length -= 1;
        }
        NSString *line = [text substringWithRange:lineRange];
        [out appendAttributedString:[[NSAttributedString alloc]
            initWithString:line
                attributes:@{ NSForegroundColorAttributeName: [self colourForLine:line isDark:isDark],
                              NSFontAttributeName: font }]];
    }];
    return out;
}

- (void)scrollToBottom {
    if (_console.text.length == 0) return;
    [_console scrollRangeToVisible:NSMakeRange(_console.text.length, 0)];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    CGFloat inset = 16.0f;
    CGFloat cardW = MAX(0.0f, w - inset * 2.0f);

    CGFloat headerH = 82.0f;
    _headerCard.frame = CGRectMake(inset, 12.0f, cardW, headerH);
    _headerAura.frame = CGRectMake(0.0f, headerH - 52.0f, cardW, 52.0f);

    CGFloat iconSz = 48.0f;
    _headerIcon.frame = CGRectMake(14.0f, (headerH - iconSz) * 0.5f, iconSz, iconSz);

    CGFloat textX = CGRectGetMaxX(_headerIcon.frame) + 12.0f;
    CGFloat textW = MAX(0.0f, cardW - textX - 14.0f);
    if (_headerWordmark) {
        _headerWordmark.frame = CGRectMake(textX, 13.0f, MIN(104.0f, textW), 21.0f);
    } else if (_headerTitleFallback) {
        _headerTitleFallback.frame = CGRectMake(textX, 13.0f, textW, 20.0f);
    }
    _headerMeta1.frame = CGRectMake(textX, 39.0f, textW, 15.0f);
    _headerMeta2.frame = CGRectMake(textX, 55.0f, textW, 15.0f);

    CGFloat consoleTop = CGRectGetMaxY(_headerCard.frame) + 12.0f;
    CGFloat consoleH = MAX(0.0f, h - consoleTop - 12.0f);
    _consoleCard.frame = CGRectMake(inset, consoleTop, cardW, consoleH);
    _console.frame = _consoleCard.bounds;
}

@end
