#import "ESPAimViewController.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "ESPPrefs.h"
#import "MDShield.h"
#import "esp.h"

#import <math.h>

#pragma mark - Switch row

@interface MDToggleCell : UITableViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, copy, nullable) void (^onToggle)(BOOL isOn);
- (void)applyTitle:(NSString *)title key:(NSString *)key on:(BOOL)on;
@end

@implementation MDToggleCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)ident {
    self = [super initWithStyle:style reuseIdentifier:ident];
    if (!self) return nil;
    self.backgroundColor = MDThemePanel();
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.textLabel.text = nil;
    self.detailTextLabel.text = nil;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = MDThemeFont(15.5f, UIFontWeightMedium);
    _titleLabel.textColor = MDThemeText();
    _titleLabel.numberOfLines = 1;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_titleLabel];

    _toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
    _toggle.onTintColor = MDThemeAccent();
    _toggle.translatesAutoresizingMaskIntoConstraints = NO;
    [_toggle addTarget:self
                  action:@selector(switchFlipped:)
        forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:_toggle];

    [NSLayoutConstraint activateConstraints:@[
        [self.contentView.heightAnchor constraintGreaterThanOrEqualToConstant:52.0f],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0f],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_toggle.leadingAnchor constant:-12.0f],

        [_toggle.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0f],
        [_toggle.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
    ]];
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    _onToggle = nil;
}

- (void)switchFlipped:(UISwitch *)sender {
    if (_onToggle) _onToggle(sender.isOn);
}

- (void)applyTitle:(NSString *)title key:(NSString *)key on:(BOOL)on {
    _titleLabel.text = title;
    _toggle.accessibilityIdentifier = key;
    _toggle.on = on;
}

@end

#pragma mark - Slider row

@interface MDSliderCell : UITableViewCell
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UIView *valuePill;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, copy) void (^onLive)(UISlider *slider);
@property (nonatomic, copy) void (^onCommit)(UISlider *slider);
@end

@implementation MDSliderCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)ident {
    self = [super initWithStyle:style reuseIdentifier:ident];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.backgroundColor = MDThemePanel();

    _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _nameLabel.font = MDThemeFont(15.5f, UIFontWeightMedium);
    _nameLabel.textColor = MDThemeText();
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_nameLabel];

    _valuePill = [[UIView alloc] initWithFrame:CGRectZero];
    _valuePill.backgroundColor = MDThemeAccentSoft(0.12f);
    _valuePill.layer.cornerRadius = 7.0f;
    _valuePill.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_valuePill];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = MDUIMonoFont(12.5f, UIFontWeightBold);
    _valueLabel.textColor = MDThemeAccent();
    _valueLabel.textAlignment = NSTextAlignmentCenter;
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_valuePill addSubview:_valueLabel];

    _slider = [[UISlider alloc] initWithFrame:CGRectZero];
    _slider.minimumTrackTintColor = MDThemeAccent();
    _slider.maximumTrackTintColor = MDThemePanel2();
    _slider.translatesAutoresizingMaskIntoConstraints = NO;
    [_slider addTarget:self action:@selector(sliderMoved:) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(sliderReleased:)
        forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside)];
    [self.contentView addSubview:_slider];

    [NSLayoutConstraint activateConstraints:@[
        [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12.0f],
        [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0f],

        [_valuePill.centerYAnchor constraintEqualToAnchor:_nameLabel.centerYAnchor],
        [_valuePill.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0f],
        [_valuePill.leadingAnchor constraintGreaterThanOrEqualToAnchor:_nameLabel.trailingAnchor constant:10.0f],
        [_valuePill.heightAnchor constraintEqualToConstant:24.0f],

        [_valueLabel.leadingAnchor constraintEqualToAnchor:_valuePill.leadingAnchor constant:8.0f],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:_valuePill.trailingAnchor constant:-8.0f],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:_valuePill.centerYAnchor],

        [_slider.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:8.0f],
        [_slider.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0f],
        [_slider.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0f],
        [_slider.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-12.0f],
    ]];
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    _onLive = nil;
    _onCommit = nil;
}

- (void)sliderMoved:(UISlider *)sender {
    if (_onLive) _onLive(sender);
}

- (void)sliderReleased:(UISlider *)sender {
    if (_onCommit) _onCommit(sender);
}

@end

#pragma mark - Stepper row

@interface MDStepperCell : UITableViewCell
@property (nonatomic, strong) UIStepper *stepper;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIView *valuePill;
@property (nonatomic, strong) UILabel *valueLabel;
- (void)applyTitle:(NSString *)title value:(NSInteger)value min:(NSInteger)min max:(NSInteger)max;
@end

@implementation MDStepperCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)ident {
    self = [super initWithStyle:style reuseIdentifier:ident];
    if (!self) return nil;
    self.backgroundColor = MDThemePanel();
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.textLabel.text = nil;
    self.detailTextLabel.text = nil;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = MDThemeFont(15.5f, UIFontWeightMedium);
    _titleLabel.textColor = MDThemeText();
    _titleLabel.numberOfLines = 1;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_titleLabel];

    _valuePill = [[UIView alloc] initWithFrame:CGRectZero];
    _valuePill.backgroundColor = MDThemeAccentSoft(0.12f);
    _valuePill.layer.cornerRadius = 7.0f;
    _valuePill.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_valuePill];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = MDUIMonoFont(12.5f, UIFontWeightBold);
    _valueLabel.textColor = MDThemeAccent();
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_valuePill addSubview:_valueLabel];

    _stepper = [[UIStepper alloc] initWithFrame:CGRectZero];
    _stepper.stepValue = 15.0;
    _stepper.translatesAutoresizingMaskIntoConstraints = NO;
    [_stepper addTarget:self
                  action:@selector(stepperChanged:)
        forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:_stepper];

    [NSLayoutConstraint activateConstraints:@[
        [self.contentView.heightAnchor constraintGreaterThanOrEqualToConstant:56.0f],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0f],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

        [_stepper.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0f],
        [_stepper.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

        [_valuePill.trailingAnchor constraintEqualToAnchor:_stepper.leadingAnchor constant:-10.0f],
        [_valuePill.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_valuePill.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor constant:8.0f],
        [_valuePill.heightAnchor constraintEqualToConstant:24.0f],

        [_valueLabel.leadingAnchor constraintEqualToAnchor:_valuePill.leadingAnchor constant:8.0f],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:_valuePill.trailingAnchor constant:-8.0f],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:_valuePill.centerYAnchor],
    ]];
    return self;
}

- (void)applyTitle:(NSString *)title value:(NSInteger)value min:(NSInteger)min max:(NSInteger)max {
    _titleLabel.text = title;
    _valueLabel.text = [NSString stringWithFormat:@"%ld Hz", (long)value];
    _stepper.minimumValue = min;
    _stepper.maximumValue = max;
    _stepper.value = value;
}

- (void)stepperChanged:(UIStepper *)sender {
    _valueLabel.text = [NSString stringWithFormat:@"%ld Hz", (long)sender.value];
    NSString *key = sender.accessibilityIdentifier;
    if (key.length == 0) return;
    ESPPrefsSetFloat(key, (float)sender.value);
    ESPPrefsSync();
    ESPSyncFromPrefs();
}

@end

#pragma mark - Segment row

@interface MDSegmentCell : UITableViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UISegmentedControl *segment;
- (void)applyTitle:(NSString *)title items:(NSArray<NSString *> *)items selected:(NSInteger)selected;
@end

@implementation MDSegmentCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)ident {
    self = [super initWithStyle:style reuseIdentifier:ident];
    if (!self) return nil;
    self.backgroundColor = MDThemePanel();
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.textLabel.text = nil;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = MDThemeFont(15.5f, UIFontWeightMedium);
    _titleLabel.textColor = MDThemeText();
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_titleLabel];

    _segment = [[UISegmentedControl alloc] initWithItems:@[ @"A", @"B" ]];
    _segment.backgroundColor = MDThemePanel2();
    if (@available(iOS 13.0, *)) {
        _segment.selectedSegmentTintColor = MDThemePanel();
    }
    _segment.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_segment];

    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12.0f],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0f],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0f],

        [_segment.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:10.0f],
        [_segment.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0f],
        [_segment.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0f],
        [_segment.heightAnchor constraintEqualToConstant:34.0f],
        [_segment.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-12.0f],
    ]];
    return self;
}

- (void)applyTitle:(NSString *)title items:(NSArray<NSString *> *)items selected:(NSInteger)selected {
    _titleLabel.text = title;

    if (_segment.numberOfSegments != (NSInteger)items.count) {
        [_segment removeAllSegments];
        for (NSString *item in items) {
            [_segment insertSegmentWithTitle:item
                                     atIndex:_segment.numberOfSegments
                                   animated:NO];
        }
    }
    for (NSUInteger i = 0; i < items.count && i < (NSUInteger)_segment.numberOfSegments; i++) {
        [_segment setTitle:items[i] forSegmentAtIndex:i];
    }

    NSInteger sel = selected;
    if (sel < 0) sel = 0;
    if (sel >= _segment.numberOfSegments) sel = _segment.numberOfSegments - 1;
    _segment.selectedSegmentIndex = sel;

    [_segment setTitleTextAttributes:@{
        NSFontAttributeName: MDThemeFont(13.0f, UIFontWeightMedium),
        NSForegroundColorAttributeName: MDThemeMuted()
    } forState:UIControlStateNormal];
    [_segment setTitleTextAttributes:@{
        NSFontAttributeName: MDThemeFont(13.0f, UIFontWeightSemibold),
        NSForegroundColorAttributeName: MDThemeAccent()
    } forState:UIControlStateSelected];
}

@end

#pragma mark - Controller

typedef NS_ENUM(NSInteger, ESPSection) {
    ESPSectionRate = 0,
    ESPSectionScreen,
    ESPSectionDraw,
    ESPSectionAim,
    ESPSectionCount
};

@implementation ESPAimViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.title = @"ESP & Aim";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDThemeBg();
    self.tableView.backgroundColor = MDThemeBg();
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    self.tableView.separatorColor = MDThemeLine();
    self.tableView.separatorInset = UIEdgeInsetsMake(0.0f, 16.0f, 0.0f, 16.0f);
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56.0f;
    [self.tableView registerClass:[MDToggleCell class] forCellReuseIdentifier:@"toggle"];
    [self.tableView registerClass:[MDSliderCell class] forCellReuseIdentifier:@"slider"];
    [self.tableView registerClass:[MDStepperCell class] forCellReuseIdentifier:@"stepper"];
    [self.tableView registerClass:[MDSegmentCell class] forCellReuseIdentifier:@"segment"];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [self.tableView reloadData];
}

#pragma mark - Rows

- (NSArray<NSArray *> *)rowsInSection:(NSInteger)section {
    float defaultHz = 60.0f;
    if (@available(iOS 10.3, *)) {
        if ([UIScreen mainScreen].maximumFramesPerSecond >= 90) {
            defaultHz = 120.0f;
        }
    }
    switch (section) {
        case ESPSectionRate:
            return @[ @[ @"n", MD_OBF_STR("Refresh Rate"), MD_OBF_STR("EspTickHz"), @(30.0f), @(120.0f), @(defaultHz) ] ];

        case ESPSectionScreen:
            return @[ @[ @"s", MD_OBF_STR("Hide Screenshot/Recording"), MD_OBF_STR("StreamerMode"), @NO ] ];

        case ESPSectionDraw:
            return @[
                @[ @"s", MD_OBF_STR("Enable ESP"),   MD_OBF_STR("EnableESP"), @NO ],
                @[ @"s", MD_OBF_STR("Line"),         MD_OBF_STR("Line"),      @NO ],
                @[ @"s", MD_OBF_STR("Box"),          MD_OBF_STR("Box"),       @YES ],
                @[ @"s", MD_OBF_STR("Health"),       MD_OBF_STR("Health"),    @YES ],
                @[ @"s", MD_OBF_STR("Name"),         MD_OBF_STR("Name"),      @YES ],
                @[ @"s", MD_OBF_STR("Distance"),     MD_OBF_STR("Distance"),  @YES ],
                @[ @"s", MD_OBF_STR("Player Count"), MD_OBF_STR("Count"),            @YES ],
                @[ @"l", MD_OBF_STR("ESP Distance"), MD_OBF_STR("EspDistanceLimit"), @(10.0f), @(500.0f), @(150.0f) ],
            ];

        case ESPSectionAim:
            return @[
                @[ @"s", MD_OBF_STR("FOV Circle"),        MD_OBF_STR("ShowFovCircle"), @YES ],
                @[ @"l", MD_OBF_STR("FOV Size"),          MD_OBF_STR("FovSize"),       @(10.0f), @(190.0f), @(120.0f) ],
                @[ @"s", MD_OBF_STR("Aim Silent"),        MD_OBF_STR("AimSilent"),     @NO ],
                @[ @"s", MD_OBF_STR("Kill Game AA"),      MD_OBF_STR("KillGameAA"),    @YES ],
                @[ @"s", MD_OBF_STR("Aim Behind Wall"),   MD_OBF_STR("AimBehindWall"), @NO ],
                @[ @"s", MD_OBF_STR("Ignore Knocked"),    MD_OBF_STR("AimIgnoreKnock"), @NO ],
                @[ @"s", MD_OBF_STR("Line to Target"),    MD_OBF_STR("AimTargetLine"), @YES ],
                @[ @"g", MD_OBF_STR("Aim Position"),      MD_OBF_STR("AimPos"),        @(0.0f),
                   @[ @"Head", @"Neck", @"Chest" ] ],
                @[ @"l", MD_OBF_STR("Tỉ lệ Headshot"),    MD_OBF_STR("HeadshotRate"),  @(0.0f),  @(100.0f), @(100.0f) ],
                @[ @"g", MD_OBF_STR("Target"),            MD_OBF_STR("AimTargetMode"), @(0.0f),
                   @[ @"Crosshair", @"Low HP", @"Closest" ] ],
                @[ @"l", MD_OBF_STR("Aim Distance"),      MD_OBF_STR("AimDistance"),   @(1.0f),  @(400.0f), @(200.0f) ],
            ];
    }
    return @[];
}

- (NSArray *)rowAtIndexPath:(NSIndexPath *)indexPath {
    return [self rowsInSection:indexPath.section][indexPath.row];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return ESPSectionCount; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self rowsInSection:section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case ESPSectionRate:   return @"ENGINE";
        case ESPSectionScreen: return @"PRIVACY";
        case ESPSectionDraw:   return @"OVERLAY";
        case ESPSectionAim:    return @"AIM";
    }
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    NSString *text = nil;
    if (section == ESPSectionRate) {
        text = @"Overlay redraw cadence (30–120 Hz). Defaults to ProMotion 120 Hz when supported; lower to conserve battery.";
    } else if (section == ESPSectionScreen) {
        text = @"Hides overlay layers from screenshots and screen recordings.";
    }
    if (!text) return nil;

    UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
    l.text = text;
    l.font = MDThemeFont(12.5f, UIFontWeightRegular);
    l.textColor = MDThemeMuted();
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *footer = [[UIView alloc] initWithFrame:CGRectZero];
    [footer addSubview:l];
    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:20.0f],
        [l.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor constant:-20.0f],
        [l.topAnchor constraintEqualToAnchor:footer.topAnchor constant:6.0f],
        [l.bottomAnchor constraintEqualToAnchor:footer.bottomAnchor constant:-8.0f],
    ]];
    return footer;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    if (section != ESPSectionScreen && section != ESPSectionRate) return 0.0f;
    return UITableViewAutomaticDimension;
}

static float ESPRowClamp(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *row = [self rowAtIndexPath:indexPath];
    NSString *kind = row[0];
    NSString *title = row[1];
    NSString *key = row[2];
    __weak __typeof(self) weakSelf = self;

    if ([kind isEqualToString:@"n"]) {
        float lo = [row[3] floatValue];
        float hi = [row[4] floatValue];
        float cur = ESPRowClamp(ESPPrefsFloat(key, [row[5] floatValue]), lo, hi);

        MDStepperCell *cell = [tableView dequeueReusableCellWithIdentifier:@"stepper"
                                                             forIndexPath:indexPath];
        [cell applyTitle:title
                   value:(NSInteger)lroundf(cur)
                    min:(NSInteger)lroundf(lo)
                    max:(NSInteger)lroundf(hi)];
        cell.stepper.accessibilityIdentifier = key;
        return cell;
    }

    if ([kind isEqualToString:@"l"]) {
        MDSliderCell *cell = [tableView dequeueReusableCellWithIdentifier:@"slider"
                                                            forIndexPath:indexPath];
        float min = [row[3] floatValue];
        float max = [row[4] floatValue];
        cell.nameLabel.text = title;
        cell.slider.minimumValue = min;
        cell.slider.maximumValue = max;
        BOOL isPct = [key isEqualToString:MD_OBF_STR("HeadshotRate")];
        BOOL isMeters = [key isEqualToString:MD_OBF_STR("EspDistanceLimit")] || [key isEqualToString:MD_OBF_STR("AimDistance")];
        NSString *fmt = isPct ? @"%.0f%%" : (isMeters ? @"%.0fm" : @"%.0f");
        cell.slider.value = ESPRowClamp(ESPPrefsFloat(key, [row[5] floatValue]), min, max);
        cell.valueLabel.text = [NSString stringWithFormat:fmt, cell.slider.value];

        __weak MDSliderCell *weakCell = cell;
        cell.onLive = ^(UISlider *s) {
            ESPPrefsSetFloatLive(key, (float)s.value);
            weakCell.valueLabel.text = [NSString stringWithFormat:fmt, s.value];
        };
        cell.onCommit = ^(UISlider *s) {
            ESPPrefsSetFloat(key, (float)s.value);
            ESPPrefsSync();
            ESPSyncFromPrefs();
        };
        return cell;
    }

    if ([kind isEqualToString:@"g"]) {
        NSArray<NSString *> *items = row[4];
        int sel = (int)ESPPrefsFloat(key, [row[3] floatValue]);
        if (![items isKindOfClass:[NSArray class]] || items.count == 0) {
            MDSegmentCell *cell = [tableView dequeueReusableCellWithIdentifier:@"segment"
                                                                 forIndexPath:indexPath];
            [cell applyTitle:title items:@[ @"-" ] selected:0];
            cell.segment.enabled = NO;
            cell.userInteractionEnabled = NO;
            return cell;
        }
        if (sel < 0) sel = 0;
        if (sel >= (int)items.count) sel = (int)items.count - 1;

        MDSegmentCell *cell = [tableView dequeueReusableCellWithIdentifier:@"segment"
                                                             forIndexPath:indexPath];
        cell.userInteractionEnabled = YES;
        cell.segment.enabled = YES;
        [cell applyTitle:title items:items selected:sel];
        cell.segment.accessibilityIdentifier = key;
        [cell.segment removeTarget:self action:NULL forControlEvents:UIControlEventValueChanged];
        [cell.segment addTarget:self
                         action:@selector(segmentChanged:)
               forControlEvents:UIControlEventValueChanged];
        return cell;
    }

    MDToggleCell *cell = [tableView dequeueReusableCellWithIdentifier:@"toggle"
                                                        forIndexPath:indexPath];
    [cell applyTitle:title key:key on:ESPPrefsBool(key, [row[3] boolValue])];
    cell.onToggle = ^(BOOL isOn) {
        [weakSelf toggleChangedForKey:key isOn:isOn];
    };
    return cell;
}

#pragma mark - Actions

- (void)toggleChangedForKey:(NSString *)key isOn:(BOOL)isOn {
    if (!MDShieldInlineCapCheck()) return;
    if (key.length == 0) return;

    ESPPrefsSetBoolLive(key, isOn);

    if ([key isEqualToString:MD_OBF_STR("AimBehindWall")]) {
        ESPSetAimBehindWallLive(isOn);
    }

    ESPPrefsSetBool(key, isOn);
    ESPPrefsSync();
    ESPSyncFromPrefs();
}

- (void)segmentChanged:(UISegmentedControl *)sender {
    if (!MDShieldInlineCapCheck()) return;
    NSString *key = sender.accessibilityIdentifier;
    if (key.length == 0) return;

    int idx = (int)sender.selectedSegmentIndex;
    ESPPrefsSetFloat(key, (float)idx);

    if ([key isEqualToString:MD_OBF_STR("AimPos")]) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:MD_OBF_STR("AimPosChangedNotification") object:nil];
    }

    ESPPrefsSync();
    ESPSyncFromPrefs();
}

@end
