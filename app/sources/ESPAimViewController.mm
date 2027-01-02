#import "ESPAimViewController.h"
#import "MDUI.h"
#import "MDTheme.h"
#import "ESPPrefs.h"
#import "MDShield.h"
#import "../../esp/esp/CosmeticMod.h"
#import "esp.h"

#import <math.h>

#pragma mark - Game Skin Catalog Browser

@interface MDSkinCatalogViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UISegmentedControl *catSegment;
@property (nonatomic, strong) UILabel *bannerLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, copy) NSString *searchText;
@property (nonatomic, assign) NSInteger selectedCategorySlot;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) uint32_t lastRev;
@end

@implementation MDSkinCatalogViewController

static const NSInteger kCatalogCatSlots[] = { 0, 12, 3, 4, 5, 11, 1, 8, 13 };

- (BOOL)isVI {
    return [MDText(@"en", @"vi") isEqualToString:@"vi"];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    BOOL vi = [self isVI];
    self.title = vi ? MD_OBF_STR("Bảng ID Skin Game") : MD_OBF_STR("Game Skin ID Table");
    self.view.backgroundColor = MDThemeBg();

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:(vi ? MD_OBF_STR("Tải bảng ID") : MD_OBF_STR("Fetch IDs"))
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(fetchTapped)];

    NSArray *cats = vi
        ? @[ @"Tất cả", @"Bộ", @"Áo", @"Quần", @"Giày", @"Tóc", @"Mũ", @"Mặt", @"Balo" ]
        : @[ @"All", @"Set", @"Top", @"Legs", @"Shoes", @"Hair", @"Hat", @"Mask", @"Bag" ];
    _catSegment = [[UISegmentedControl alloc] initWithItems:cats];
    _catSegment.selectedSegmentIndex = 0;
    _catSegment.translatesAutoresizingMaskIntoConstraints = NO;
    [_catSegment addTarget:self action:@selector(catChanged:) forControlEvents:UIControlEventValueChanged];
    if (@available(iOS 13.0, *)) {
        _catSegment.selectedSegmentTintColor = MDThemeAccent();
        [_catSegment setTitleTextAttributes:@{ NSForegroundColorAttributeName: UIColor.whiteColor }
                                   forState:UIControlStateSelected];
    }

    _bannerLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _bannerLabel.font = MDThemeFont(12.5f, UIFontWeightSemibold);
    _bannerLabel.textColor = MDThemeAccent();
    _bannerLabel.numberOfLines = 2;
    _bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.backgroundColor = MDThemeBg();
    _tableView.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:_catSegment];
    [self.view addSubview:_bannerLabel];
    [self.view addSubview:_tableView];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_catSegment.topAnchor constraintEqualToAnchor:g.topAnchor constant:8.0f],
        [_catSegment.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12.0f],
        [_catSegment.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12.0f],
        [_catSegment.heightAnchor constraintEqualToConstant:32.0f],

        [_bannerLabel.topAnchor constraintEqualToAnchor:_catSegment.bottomAnchor constant:6.0f],
        [_bannerLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16.0f],
        [_bannerLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16.0f],

        [_tableView.topAnchor constraintEqualToAnchor:_bannerLabel.bottomAnchor constant:6.0f],
        [_tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
    sc.searchResultsUpdater = self;
    sc.obscuresBackgroundDuringPresentation = NO;
    sc.searchBar.placeholder = vi ? MD_OBF_STR("Tìm tên hoặc ID (VD: 203000...)") : MD_OBF_STR("Search name or ID...");
    self.navigationItem.searchController = sc;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    _selectedCategorySlot = 0;
    _lastRev = 0;
    if (CosmeticCatalogTotalCount() < 50 && !CosmeticCatalogIsScanning()) {
        CosmeticRequestScanCatalog();
    }
    [self reloadCatalog];

    __weak __typeof(self) ws = self;
    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull t) {
        (void)t;
        uint32_t rev = CosmeticStatusRevision();
        if (rev != ws.lastRev) {
            [ws reloadCatalog];
        }
    }];
}

- (void)dealloc {
    [_pollTimer invalidate];
}

- (void)fetchTapped {
    CosmeticRequestScanCatalog();
    [self reloadCatalog];
}

- (void)catChanged:(UISegmentedControl *)seg {
    NSInteger idx = seg.selectedSegmentIndex;
    if (idx < 0 || idx >= (NSInteger)(sizeof(kCatalogCatSlots) / sizeof(kCatalogCatSlots[0]))) idx = 0;
    _selectedCategorySlot = kCatalogCatSlots[idx];
    [self reloadCatalog];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    _searchText = searchController.searchBar.text ?: @"";
    [self reloadCatalog];
}

- (void)reloadCatalog {
    BOOL vi = [self isVI];
    _lastRev = CosmeticStatusRevision();
    _items = CosmeticLoadCatalogItems(_selectedCategorySlot, _searchText, vi);
    NSInteger total = CosmeticCatalogTotalCount();
    NSString *st = CosmeticCopyStatusText(vi);
    _bannerLabel.text = [NSString stringWithFormat:@"%@ (%ld / %ld)", st, (long)_items.count, (long)total];
    [_tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *kCellId = @"SkinCatRow";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kCellId];
        cell.backgroundColor = MDThemePanel();
        UIButton *applyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        applyBtn.frame = CGRectMake(0, 0, 74, 30);
        applyBtn.layer.cornerRadius = 8.0f;
        applyBtn.backgroundColor = [MDThemeAccent() colorWithAlphaComponent:0.16f];
        applyBtn.titleLabel.font = MDThemeFont(12.5f, UIFontWeightBold);
        [applyBtn setTitleColor:MDThemeAccent() forState:UIControlStateNormal];
        [applyBtn addTarget:self action:@selector(applyButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
        cell.accessoryView = applyBtn;
    }

    BOOL vi = [self isVI];
    NSDictionary *d = _items[indexPath.row];
    uint32_t itemId = [d[@"itemId"] unsignedIntValue];
    NSInteger slot = [d[@"slot"] integerValue];
    NSString *nm = d[@"name"];
    NSString *slotName = CosmeticSlotDisplayName(slot, vi);
    cell.textLabel.font = MDThemeFont(14.5f, UIFontWeightSemibold);
    cell.textLabel.textColor = MDThemeText();
    cell.textLabel.text = (nm.length > 0) ? nm : [NSString stringWithFormat:@"%@ #%u", slotName, itemId];
    cell.detailTextLabel.font = MDThemeFont(12.0f, UIFontWeightMedium);
    cell.detailTextLabel.textColor = MDThemeMuted();
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • ID: %u", slotName, itemId];

    UIButton *btn = (UIButton *)cell.accessoryView;
    btn.tag = indexPath.row;
    [btn setTitle:(vi ? MD_OBF_STR("Áp dụng") : MD_OBF_STR("Apply")) forState:UIControlStateNormal];
    return cell;
}

- (void)applyButtonTapped:(UIButton *)sender {
    NSInteger row = sender.tag;
    if (row >= 0 && row < (NSInteger)_items.count) {
        [self equipCatalogRow:_items[row]];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row < (NSInteger)_items.count) {
        [self equipCatalogRow:_items[indexPath.row]];
    }
}

- (void)equipCatalogRow:(NSDictionary *)itemDict {
    NSInteger slot = [itemDict[@"slot"] integerValue];
    BOOL clearOthers = (slot == 12);
    CosmeticApplyCatalogItem(itemDict, clearOthers);
    ESPSyncFromPrefs();
    BOOL vi = [self isVI];
    NSString *nm = itemDict[@"name"];
    uint32_t itemId = [itemDict[@"itemId"] unsignedIntValue];
    _bannerLabel.text = [NSString stringWithFormat:@"%@: %@ (#%u)",
                         vi ? MD_OBF_STR("Đã áp dụng") : MD_OBF_STR("Applied"),
                         nm.length > 0 ? nm : CosmeticSlotDisplayName(slot, vi),
                         itemId];
}

@end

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
    ESPSectionScreen = 0,
    ESPSectionDraw,
    ESPSectionAim,
    ESPSectionWeapon,
    ESPSectionSkin,
    ESPSectionCount
};

@implementation ESPAimViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.title = MDText(MD_OBF_STR("ESP & Aim"), MD_OBF_STR("ESP & Ngắm"));
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = MDText(MD_OBF_STR("ESP & Aim"), MD_OBF_STR("ESP & Ngắm"));
    self.view.backgroundColor = MDThemeBg();
    self.tableView.backgroundColor = MDThemeBg();
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    self.tableView.separatorColor = MDThemeLine();
    self.tableView.separatorInset = UIEdgeInsetsMake(0.0f, 16.0f, 0.0f, 16.0f);
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56.0f;
    [self.tableView registerClass:[MDToggleCell class] forCellReuseIdentifier:MD_OBF_STR("toggle")];
    [self.tableView registerClass:[MDSliderCell class] forCellReuseIdentifier:MD_OBF_STR("slider")];
    [self.tableView registerClass:[MDSegmentCell class] forCellReuseIdentifier:MD_OBF_STR("segment")];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:MD_OBF_STR("action")];
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = MDText(MD_OBF_STR("ESP & Aim"), MD_OBF_STR("ESP & Ngắm"));
    MDUIApplyNavigationBarStyle(self.navigationController.navigationBar);
    [self.tableView reloadData];
}

#pragma mark - Rows

- (NSArray<NSArray *> *)rowsInSection:(NSInteger)section {
    switch (section) {
        case ESPSectionScreen:
            return @[
                @[ @"s", MDText(MD_OBF_STR("Floating Menu"), MD_OBF_STR("Menu nổi")), MD_OBF_STR("ShowFloatingMenu"), @YES ],
                @[ @"s", MDText(MD_OBF_STR("Hide Screenshot/Recording"), MD_OBF_STR("Ẩn khi chụp & quay màn hình")), MD_OBF_STR("StreamerMode"), @NO ],
            ];

        case ESPSectionDraw:
            return @[
                @[ @"s", MDText(MD_OBF_STR("Enable ESP"),      MD_OBF_STR("Bật ESP")),          MD_OBF_STR("EnableESP"), @NO ],
                @[ @"s", MDText(MD_OBF_STR("Line"),            MD_OBF_STR("Đường kẻ")),         MD_OBF_STR("Line"),      @NO ],
                @[ MD_OBF_STR("g"), MDText(MD_OBF_STR("Line Position"), MD_OBF_STR("Vị trí đường kẻ")), MD_OBF_STR("LinePos"), @(0.0f),
                   @[ MDText(MD_OBF_STR("Top"), MD_OBF_STR("Trên")), MDText(MD_OBF_STR("Bottom"), MD_OBF_STR("Dưới")), MDText(MD_OBF_STR("Center"), MD_OBF_STR("Giữa")) ] ],
                @[ @"s", MDText(MD_OBF_STR("Box"),             MD_OBF_STR("Khung hộp")),        MD_OBF_STR("Box"),       @YES ],
                @[ @"s", MDText(MD_OBF_STR("Health"),          MD_OBF_STR("Thanh máu")),        MD_OBF_STR("Health"),    @YES ],
                @[ MD_OBF_STR("g"), MDText(MD_OBF_STR("Health Bar Side"), MD_OBF_STR("Vị trí thanh máu")), MD_OBF_STR("HealthPos"), @(0.0f),
                   @[ MDText(MD_OBF_STR("Left"), MD_OBF_STR("Trái")), MDText(MD_OBF_STR("Right"), MD_OBF_STR("Phải")) ] ],
                @[ @"s", MDText(MD_OBF_STR("Name"),            MD_OBF_STR("Tên")),              MD_OBF_STR("Name"),      @YES ],
                @[ @"s", MDText(MD_OBF_STR("Distance"),        MD_OBF_STR("Khoảng cách")),      MD_OBF_STR("Distance"),  @YES ],
                @[ @"s", MDText(MD_OBF_STR("Player Count"),    MD_OBF_STR("Đếm người")),        MD_OBF_STR("Count"),     @YES ],
                @[ @"s", MDText(MD_OBF_STR("Alert 360°"),      MD_OBF_STR("Cảnh báo 360°")),    MD_OBF_STR("Alert360"),  @NO ],
                @[ @"l", MDText(MD_OBF_STR("ESP Distance"),    MD_OBF_STR("Tầm xa ESP")),       MD_OBF_STR("EspDistanceLimit"), @(10.0f), @(500.0f), @(150.0f) ],
            ];

        case ESPSectionAim:
            return @[
                @[ @"s", MDText(MD_OBF_STR("Bio Aim (Drag HS)"), MD_OBF_STR("Bio Aim (Vuốt tâm)")),     MD_OBF_STR("BioAim"),        @NO ],
                @[ MD_OBF_STR("g"), MDText(MD_OBF_STR("Bio Aim Mode"), MD_OBF_STR("Chế độ Bio Aim")),    MD_OBF_STR("BioAimPreset"),  @(1.0f),
                   @[ MDText(MD_OBF_STR("Legit"), MD_OBF_STR("Legit")), MDText(MD_OBF_STR("Drag HS"), MD_OBF_STR("Vuốt tâm")), MDText(MD_OBF_STR("Subtle"), MD_OBF_STR("Nhẹ")) ] ],
                @[ @"s", MDText(MD_OBF_STR("FOV Circle"),        MD_OBF_STR("Vòng FOV")),               MD_OBF_STR("ShowFovCircle"), @YES ],
                @[ @"l", MDText(MD_OBF_STR("FOV Size"),          MD_OBF_STR("Kích thước FOV")),         MD_OBF_STR("FovSize"),       @(10.0f), @(190.0f), @(120.0f) ],
                @[ @"s", MDText(MD_OBF_STR("Aim Silent"),        MD_OBF_STR("Aim Silent")),             MD_OBF_STR("AimSilent"),     @NO ],
                @[ @"s", MDText(MD_OBF_STR("Kill Game AA"),      MD_OBF_STR("Tắt hỗ trợ ngắm game")),   MD_OBF_STR("KillGameAA"),    @YES ],
                @[ @"s", MDText(MD_OBF_STR("Aim Behind Wall"),   MD_OBF_STR("Ngắm xuyên tường")),       MD_OBF_STR("AimBehindWall"), @NO ],
                @[ @"s", MDText(MD_OBF_STR("Ignore Knocked"),    MD_OBF_STR("Bỏ qua đã gục")),          MD_OBF_STR("AimIgnoreKnock"), @NO ],
                @[ @"s", MDText(MD_OBF_STR("Line to Target"),    MD_OBF_STR("Đường tới mục tiêu")),     MD_OBF_STR("AimTargetLine"), @YES ],
                @[ MD_OBF_STR("g"), MDText(MD_OBF_STR("Aim Position"),      MD_OBF_STR("Vị trí ngắm")),            MD_OBF_STR("AimPos"),        @(0.0f),
                   @[ MDText(MD_OBF_STR("Head"), MD_OBF_STR("Đầu")), MDText(MD_OBF_STR("Neck"), MD_OBF_STR("Cổ")), MDText(MD_OBF_STR("Chest"), MD_OBF_STR("Ngực")) ] ],
                @[ MD_OBF_STR("l"), MDText(MD_OBF_STR("Headshot Rate"),     MD_OBF_STR("Tỉ lệ Headshot")),         MD_OBF_STR("HeadshotRate"),  @(0.0f),  @(100.0f), @(100.0f) ],
                @[ MD_OBF_STR("g"), MDText(MD_OBF_STR("Target"),            MD_OBF_STR("Ưu tiên mục tiêu")),       MD_OBF_STR("AimTargetMode"), @(0.0f),
                   @[ MDText(MD_OBF_STR("Crosshair"), MD_OBF_STR("Tâm")), MDText(MD_OBF_STR("Low HP"), MD_OBF_STR("Máu thấp")), MDText(MD_OBF_STR("Closest"), MD_OBF_STR("Gần nhất")) ] ],
                @[ @"l", MDText(MD_OBF_STR("Aim Distance"),      MD_OBF_STR("Tầm xa ngắm")),            MD_OBF_STR("AimDistance"),   @(1.0f),  @(400.0f), @(200.0f) ],
            ];

        case ESPSectionWeapon:
            return @[
                @[ @"s", MDText(MD_OBF_STR("No Recoil"),          MD_OBF_STR("Không giật")),     MD_OBF_STR("WeaponNoRecoil"),   @NO ],
                @[ @"s", MDText(MD_OBF_STR("Dual Weapon"),        MD_OBF_STR("Súng đôi")),       MD_OBF_STR("DualWeapon"),       @NO ],
                @[ @"s", MDText(MD_OBF_STR("Fast Weapon Switch"), MD_OBF_STR("Đổi súng nhanh")), MD_OBF_STR("FastWeaponSwitch"), @NO ],
            ];

        case ESPSectionSkin: {
            NSInteger total = CosmeticCatalogTotalCount();
            NSString *browseTitle = total > 0
                ? [NSString stringWithFormat:MDText(MD_OBF_STR("Browse Game Skin Table (%ld IDs)"), MD_OBF_STR("Chọn Skin từ bảng ID (%ld món)")), (long)total]
                : MDText(MD_OBF_STR("Browse Game Skin Table"), MD_OBF_STR("Mở bảng ID Skin Game"));
            return @[
                @[ @"s", MDText(MD_OBF_STR("Enable Mod Skin"),            MD_OBF_STR("Bật Mod Skin")),          MD_OBF_STR("SkinModEnable"),  @NO ],
                @[ @"a", browseTitle,                                                                            MD_OBF_STR("SkinActCatalog") ],
                @[ @"a", MDText(MD_OBF_STR("Fetch Full Game ID Table"),   MD_OBF_STR("Lấy toàn bộ bảng ID Game")), MD_OBF_STR("SkinActScan") ],
                @[ @"a", MDText(MD_OBF_STR("Capture Worn / Preview IDs"), MD_OBF_STR("Lấy ID đang mặc / thử")), MD_OBF_STR("SkinActCapture") ],
                @[ @"a", MDText(MD_OBF_STR("Paste / Enter IDs"),          MD_OBF_STR("Dán / Nhập ID")),         MD_OBF_STR("SkinActPaste") ],
                @[ @"a", MDText(MD_OBF_STR("Apply Skin"),                 MD_OBF_STR("Áp dụng Skin")),          MD_OBF_STR("SkinActApply") ],
                @[ @"a", MDText(MD_OBF_STR("Restore Default Outfit"),     MD_OBF_STR("Khôi phục đồ gốc")),      MD_OBF_STR("SkinActRestore") ],
            ];
        }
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
        case ESPSectionScreen: return MDText(MD_OBF_STR("PRIVACY"), MD_OBF_STR("RIÊNG TƯ"));
        case ESPSectionDraw:   return MDText(MD_OBF_STR("OVERLAY"), MD_OBF_STR("HIỂN THỊ"));
        case ESPSectionAim:    return MDText(MD_OBF_STR("AIM"), MD_OBF_STR("NGẮM"));
        case ESPSectionWeapon: return MDText(MD_OBF_STR("WEAPON & COMBAT"), MD_OBF_STR("VŨ KHÍ & CHIẾN ĐẤU"));
        case ESPSectionSkin:   return MDText(MD_OBF_STR("APPEARANCE (CLIENT ONLY)"), MD_OBF_STR("TRANG PHỤC (CHỈ MÌNH THẤY)"));
    }
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    NSString *text = nil;
    if (section == ESPSectionScreen) {
        text = MDText(MD_OBF_STR("Show or hide the floating menu icon, and hide overlay layers from screenshots and recordings."),
                      MD_OBF_STR("Bật hoặc tắt biểu tượng menu nổi, và ẩn lớp phủ khỏi ảnh chụp và quay màn hình."));
    } else if (section == ESPSectionSkin) {
        BOOL vi = ([MDText(@"en", @"vi") isEqualToString:@"vi"]);
        text = [NSString stringWithFormat:@"%@\n%@", CosmeticCopyStatusText(vi), CosmeticCopySummaryText(vi)];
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
    if (section != ESPSectionScreen && section != ESPSectionSkin) return 0.0f;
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

    if ([kind isEqualToString:MD_OBF_STR("l")]) {
        MDSliderCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("slider")
                                                            forIndexPath:indexPath];
        float min = [row[3] floatValue];
        float max = [row[4] floatValue];
        cell.nameLabel.text = title;
        cell.slider.minimumValue = min;
        cell.slider.maximumValue = max;
        BOOL isPct = [key isEqualToString:MD_OBF_STR("HeadshotRate")];
        BOOL isMeters = [key isEqualToString:MD_OBF_STR("EspDistanceLimit")] || [key isEqualToString:MD_OBF_STR("AimDistance")];
        NSString *fmt = isPct ? MD_OBF_STR("%.0f%%") : (isMeters ? MD_OBF_STR("%.0fm") : MD_OBF_STR("%.0f"));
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

    if ([kind isEqualToString:MD_OBF_STR("g")]) {
        NSArray<NSString *> *items = row[4];
        int sel = (int)ESPPrefsFloat(key, [row[3] floatValue]);
        if (![items isKindOfClass:[NSArray class]] || items.count == 0) {
            MDSegmentCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("segment")
                                                                 forIndexPath:indexPath];
            [cell applyTitle:title items:@[ @"-" ] selected:0];
            cell.segment.enabled = NO;
            cell.userInteractionEnabled = NO;
            return cell;
        }
        if (sel < 0) sel = 0;
        if (sel >= (int)items.count) sel = (int)items.count - 1;

        MDSegmentCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("segment")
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

    if ([kind isEqualToString:MD_OBF_STR("a")]) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("action")
                                                               forIndexPath:indexPath];
        cell.backgroundColor = MDThemePanel();
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.text = title;
        cell.textLabel.font = MDThemeFont(15.5f, UIFontWeightSemibold);
        cell.textLabel.textColor = MDThemeAccent();
        return cell;
    }

    MDToggleCell *cell = [tableView dequeueReusableCellWithIdentifier:MD_OBF_STR("toggle")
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

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray *row = [self rowAtIndexPath:indexPath];
    if (![row[0] isEqualToString:MD_OBF_STR("a")]) return;
    NSString *key = row[2];
    if ([key isEqualToString:MD_OBF_STR("SkinActCatalog")]) {
        MDSkinCatalogViewController *vc = [[MDSkinCatalogViewController alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    } else if ([key isEqualToString:MD_OBF_STR("SkinActScan")]) {
        CosmeticRequestScanCatalog();
    } else if ([key isEqualToString:MD_OBF_STR("SkinActCapture")]) {
        CosmeticRequestCapture();
    } else if ([key isEqualToString:MD_OBF_STR("SkinActPaste")]) {
        CosmeticImportFromPasteboard();
    } else if ([key isEqualToString:MD_OBF_STR("SkinActApply")]) {
        CosmeticRequestApply();
    } else if ([key isEqualToString:MD_OBF_STR("SkinActRestore")]) {
        CosmeticRequestRestore();
    }
    ESPSyncFromPrefs();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.tableView reloadData];
    });
}

@end
