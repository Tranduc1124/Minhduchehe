//
//  SpringBoardMenu.m — Native UIKit floating squircle & liquid-glass menu inside SpringBoard.
//
//  Renders real UIKit controls (SBFTouchPassThroughWindow + SBFTouchPassThroughView,
//  UIVisualEffectView, UIButton, UISwitch, UISlider, UISegmentedControl, UIScrollView,
//  UIPanGestureRecognizer) directly inside SpringBoard's active UIWindowScene so both
//  display and touch handling work over Home Screen and any foreground target app on
//  both iOS 17 and iOS 27+ without spawning a -hud child process.
//

#import "SpringBoardMenu.h"
#import "RemoteCall.h"
#import "remote_objc.h"
#import "../esp/esp/ESPPrefs.h"
#import "../app/sources/MDShield.h"
#import "../app/sources/MDTheme.h"

extern void ESPSyncFromPrefs(void);

#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

// Provided by SpringBoardOverlay.m so all SpringBoard RemoteCall traffic
// remains serialized under the exact same transport lock and capture-hide logic.
extern void SBoardIoLock(void);
extern BOOL SBoardTryIoLock(void);
extern void SBoardUnlockIoLock(void);
extern void SBoardSetLayerCaptureHiddenLocked(uint64_t layer, BOOL hide);

static const CGFloat kSBMenuIconSize = 56.0f;
static const CGFloat kSBMenuIconCorner = 14.0f;
static const CGFloat kSBAuxBtnW = 54.0f;
static const CGFloat kSBAuxBtnH = 27.0f;
static const CGFloat kSBAuxGap = 6.0f;
static const CGFloat kSBPanelMaxW = 544.0f;
static const CGFloat kSBPanelMaxH = 322.0f;
static const CGFloat kSBHeaderH = 50.0f;
static const CGFloat kSBSidebarW = 112.0f;

static const float kSBPresetColors[7][3] = {
    { 0.00f, 1.00f, 1.00f }, // Cyan
    { 0.21f, 0.83f, 0.60f }, // Mint
    { 1.00f, 1.00f, 1.00f }, // White
    { 1.00f, 0.26f, 0.34f }, // Red
    { 1.00f, 0.84f, 0.04f }, // Yellow
    { 0.96f, 0.57f, 0.72f }, // Rose
    { 1.00f, 0.58f, 0.00f }  // Orange
};

typedef NS_ENUM(NSInteger, SBMenuTab) {
    SBMenuTabESP = 0,
    SBMenuTabAim = 1,
    SBMenuTabColor = 2,
    SBMenuTabSetting = 3,
    SBMenuTabCount = 4
};

enum {
    kSBTagIconBtn      = 1001,
    kSBTagSilentBtn    = 1002,
    kSBTagHeadBtn      = 1003,
    kSBTagPanelHeader  = 1010,
    kSBTagCloseBtn     = 1011,
    kSBTagCollapseBtn  = 1012,
    kSBTagResetBtn     = 1013,
    kSBTagTabBase      = 1100, // +0..3
    kSBTagSwitchBase   = 2000, // +idx
    kSBTagSliderBase   = 3000, // +idx
    kSBTagSegBase      = 4000, // +idx
    kSBTagSwatchBase   = 5000, // + prefixIdx * 16 + presetIdx
};

typedef enum {
    SBRowSwitch = 0,
    SBRowSlider = 1,
    SBRowSegment = 2,
    SBRowColor = 3,
    SBRowButton = 4
} SBRowKind;

typedef struct {
    SBRowKind kind;
    NSInteger tag;
    char key[48];
    char titleEN[64];
    char titleVI[64];
    float minVal;
    float maxVal;
    float defVal;
    int defBool;
    int isPercent;
    int isMeters;
    int isPixels;
    uint64_t control;   // UISwitch / UISlider / UISegmentedControl
    uint64_t valueLbl;  // UILabel for live slider feedback
    uint64_t preview;   // UIView preview dot for Color rows
} SBControlBinding;

#define SB_MAX_BINDINGS 48

// Remote object handles inside SpringBoard (owned while menu session is alive).
static uint64_t g_sbMenuWin = 0;
static uint64_t g_sbMenuRoot = 0;
static uint64_t g_sbEventQueue = 0;
static uint64_t g_sbIconBtn = 0;
static uint64_t g_sbIconBlur = 0;
static uint64_t g_sbSilentBtn = 0;
static uint64_t g_sbHeadBtn = 0;
static uint64_t g_sbLogoImage = 0;

static uint64_t g_sbPanelShadowWrap = 0;
static uint64_t g_sbPanelView = 0;
static uint64_t g_sbPanelBlur = 0;
static uint64_t g_sbPanelHeader = 0;
static uint64_t g_sbHeaderTitle = 0;
static uint64_t g_sbHeaderBadge = 0;
static uint64_t g_sbCloseBtn = 0;
static uint64_t g_sbSidebar = 0;
static uint64_t g_sbTabBtns[SBMenuTabCount] = { 0, 0, 0, 0 };
static uint64_t g_sbScrollView = 0;
static uint64_t g_sbScrollContent = 0;

// Cached NSInvocation for fast 20Hz idle [g_sbEventQueue count] checks.
static uint64_t g_sbCountInv = 0;
static uint64_t g_sbCountRetBuf = 0;
static uint64_t g_sbPerformMainSel = 0;
static uint64_t g_sbInvokeSel = 0;

static SBControlBinding g_bindings[SB_MAX_BINDINGS];
static int g_bindingCount = 0;

static pthread_mutex_t g_sbMenuStateLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL g_sbMenuUp = NO;
static BOOL g_sbPanelBuilt = NO;
static BOOL g_sbPanelExpanded = NO;
static SBMenuTab g_activeTab = SBMenuTabESP;
static int g_appliedCaptureHidden = -1;
static double g_portW = 390.0;
static double g_portH = 844.0;
static double g_rootW = 390.0;
static double g_rootH = 844.0;
static int g_curOrientCode = 1; // 1=Portrait, 3=LandRight (+90), 4=LandLeft (-90)
static BOOL g_canFullPassThrough = NO;
static BOOL g_lastSilentState = NO;
static int g_lastHeadPart = -1;
static BOOL g_lastFloatAux = YES;

static dispatch_queue_t g_sbMenuQueue = nil;
static dispatch_source_t g_sbMenuTimer = nil;
static BOOL g_sbMenuLoopRunning = NO;
static BOOL g_sbFastCadence = NO;
static uint64_t g_sbFastUntilUS = 0;

static uint64_t sbm_now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
}

static BOOL sbm_session_ok(void) {
    return remote_call_has_local_state() && remote_call_current_success();
}

static uint64_t sbm_retain(uint64_t obj) {
    if (!r_is_objc_ptr(obj)) return 0;
    uint64_t r = r_msg(obj, r_sel("retain"), 0, 0, 0, 0);
    return r_is_objc_ptr(r) ? r : obj;
}

static void sbm_release_main(uint64_t obj) {
    if (r_is_objc_ptr(obj) && sbm_session_ok()) {
        r_msg2_main(obj, "release", 0, 0, 0, 0);
    }
}

static uint64_t sbm_alloc_init(const char *clsName) {
    uint64_t cls = r_class(clsName);
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t obj = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    return r_msg2_main(obj, "init", 0, 0, 0, 0);
}

static uint64_t sbm_alloc_init_frame(const char *clsName, CGRect frame) {
    uint64_t cls = r_class(clsName);
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t obj = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    double r[4] = { frame.origin.x, frame.origin.y, frame.size.width, frame.size.height };
    return r_msg2_main_raw(obj, "initWithFrame:", r, sizeof(r), NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t sbm_color_alloc(double r, double g, double b, double a) {
    uint64_t cls = r_class("UIColor");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t obj = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    return r_msg2_main_raw(obj, "initWithRed:green:blue:alpha:",
                           &r, sizeof(r), &g, sizeof(g), &b, sizeof(b), &a, sizeof(a));
}

static void sbm_set_bg_color(uint64_t view, double r, double g, double b, double a) {
    if (!r_is_objc_ptr(view)) return;
    uint64_t c = sbm_color_alloc(r, g, b, a);
    if (r_is_objc_ptr(c)) {
        r_msg2_main(view, "setBackgroundColor:", c, 0, 0, 0);
        sbm_release_main(c);
    }
}

static void sbm_set_border(uint64_t layer, double width, double r, double g, double b, double a) {
    if (!r_is_objc_ptr(layer)) return;
    r_msg2_main_raw(layer, "setBorderWidth:", &width, sizeof(width), NULL, 0, NULL, 0, NULL, 0);
    uint64_t c = sbm_color_alloc(r, g, b, a);
    if (r_is_objc_ptr(c)) {
        uint64_t cg = r_msg2_main(c, "CGColor", 0, 0, 0, 0);
        if (cg) r_msg2_main(layer, "setBorderColor:", cg, 0, 0, 0);
        sbm_release_main(c);
    }
}

static void sbm_set_shadow(uint64_t layer, double opacity, double radius, double ox, double oy) {
    if (!r_is_objc_ptr(layer)) return;
    float op = (float)opacity;
    r_msg2_main_raw(layer, "setShadowOpacity:", &op, sizeof(op), NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main_raw(layer, "setShadowRadius:", &radius, sizeof(radius), NULL, 0, NULL, 0, NULL, 0);
    double off[2] = { ox, oy };
    r_msg2_main_raw(layer, "setShadowOffset:", off, sizeof(off), NULL, 0, NULL, 0, NULL, 0);
    uint64_t c = sbm_color_alloc(0.0, 0.0, 0.0, 1.0);
    if (r_is_objc_ptr(c)) {
        uint64_t cg = r_msg2_main(c, "CGColor", 0, 0, 0, 0);
        if (cg) r_msg2_main(layer, "setShadowColor:", cg, 0, 0, 0);
        sbm_release_main(c);
    }
}

static void sbm_set_corner(uint64_t layer, double radius, BOOL continuous) {
    if (!r_is_objc_ptr(layer)) return;
    r_msg2_main_raw(layer, "setCornerRadius:", &radius, sizeof(radius), NULL, 0, NULL, 0, NULL, 0);
    if (continuous && r_responds_main(layer, "setCornerCurve:")) {
        uint64_t s = r_nsstr_retained("continuous");
        if (r_is_objc_ptr(s)) {
            r_msg2_main(layer, "setCornerCurve:", s, 0, 0, 0);
            r_msg2(s, "release", 0, 0, 0, 0);
        }
    }
}

static void sbm_set_frame(uint64_t view, CGRect f) {
    if (!r_is_objc_ptr(view)) return;
    double r[4] = { f.origin.x, f.origin.y, f.size.width, f.size.height };
    r_msg2_main_raw(view, "setFrame:", r, sizeof(r), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_set_bounds(uint64_t view, CGRect b) {
    if (!r_is_objc_ptr(view)) return;
    double r[4] = { b.origin.x, b.origin.y, b.size.width, b.size.height };
    r_msg2_main_raw(view, "setBounds:", r, sizeof(r), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_set_center(uint64_t view, CGPoint p) {
    if (!r_is_objc_ptr(view)) return;
    double pt[2] = { p.x, p.y };
    r_msg2_main_raw(view, "setCenter:", pt, sizeof(pt), NULL, 0, NULL, 0, NULL, 0);
}

static CGPoint sbm_get_center(uint64_t view) {
    double pt[2] = { 0.0, 0.0 };
    if (r_is_objc_ptr(view)) {
        r_msg2_main_struct_ret(view, "center", pt, sizeof(pt), NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    }
    return CGPointMake(pt[0], pt[1]);
}

static CGRect sbm_get_frame(uint64_t view) {
    double f[4] = { 0.0, 0.0, 0.0, 0.0 };
    if (r_is_objc_ptr(view)) {
        r_msg2_main_struct_ret(view, "frame", f, sizeof(f), NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    }
    return CGRectMake(f[0], f[1], f[2], f[3]);
}

static void sbm_set_alpha(uint64_t view, double alpha) {
    if (!r_is_objc_ptr(view)) return;
    r_msg2_main_raw(view, "setAlpha:", &alpha, sizeof(alpha), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_set_scale(uint64_t view, double sx, double sy, double angle) {
    if (!r_is_objc_ptr(view)) return;
    CGAffineTransform t = CGAffineTransformIdentity;
    if (fabs(angle) > 0.0001) {
        t = CGAffineTransformMakeRotation((CGFloat)angle);
    }
    if (fabs(sx - 1.0) > 0.0001 || fabs(sy - 1.0) > 0.0001) {
        t = CGAffineTransformScale(t, (CGFloat)sx, (CGFloat)sy);
    }
    double m[6] = { t.a, t.b, t.c, t.d, t.tx, t.ty };
    r_msg2_main_raw(view, "setTransform:", m, sizeof(m), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_set_label_font(uint64_t lbl, double size, double weight) {
    if (!r_is_objc_ptr(lbl)) return;
    uint64_t clsFont = r_class("UIFont");
    if (!r_is_objc_ptr(clsFont)) return;
    uint64_t font = r_msg2_main_raw(clsFont, "systemFontOfSize:weight:",
                                    &size, sizeof(size), &weight, sizeof(weight),
                                    NULL, 0, NULL, 0);
    if (r_is_objc_ptr(font)) {
        r_msg2_main(lbl, "setFont:", font, 0, 0, 0);
    }
}

static void sbm_set_label_text(uint64_t lbl, const char *utf8) {
    if (!r_is_objc_ptr(lbl)) return;
    uint64_t s = r_nsstr_retained(utf8 ? utf8 : "");
    if (r_is_objc_ptr(s)) {
        r_msg2_main(lbl, "setText:", s, 0, 0, 0);
        r_msg2(s, "release", 0, 0, 0, 0);
    }
}

static void sbm_set_label_color(uint64_t lbl, double r, double g, double b, double a) {
    if (!r_is_objc_ptr(lbl)) return;
    uint64_t c = sbm_color_alloc(r, g, b, a);
    if (r_is_objc_ptr(c)) {
        r_msg2_main(lbl, "setTextColor:", c, 0, 0, 0);
        sbm_release_main(c);
    }
}

static void sbm_set_btn_title(uint64_t btn, const char *utf8) {
    if (!r_is_objc_ptr(btn)) return;
    uint64_t s = r_nsstr_retained(utf8 ? utf8 : "");
    if (r_is_objc_ptr(s)) {
        r_msg2_main(btn, "setTitle:forState:", s, 0, 0, 0);
        r_msg2(s, "release", 0, 0, 0, 0);
    }
}

static void sbm_set_btn_title_color(uint64_t btn, double r, double g, double b, double a) {
    if (!r_is_objc_ptr(btn)) return;
    uint64_t c = sbm_color_alloc(r, g, b, a);
    if (r_is_objc_ptr(c)) {
        r_msg2_main(btn, "setTitleColor:forState:", c, 0, 0, 0);
        sbm_release_main(c);
    }
}

static void sbm_hook_target(uint64_t ctrl, UIControlEvents events) {
    if (!r_is_objc_ptr(ctrl) || !r_is_objc_ptr(g_sbEventQueue)) return;
    uint64_t sel = r_sel("addObject:");
    if (!sel) return;
    r_msg2_main(ctrl, "addTarget:action:forControlEvents:", g_sbEventQueue, sel, (uint64_t)events, 0);
}

static uint64_t sbm_attach_pan(uint64_t view) {
    if (!r_is_objc_ptr(view) || !r_is_objc_ptr(g_sbEventQueue)) return 0;
    uint64_t clsPan = r_class("UIPanGestureRecognizer");
    uint64_t selAdd = r_sel("addObject:");
    if (!r_is_objc_ptr(clsPan) || !selAdd) return 0;
    uint64_t obj = r_msg2_main(clsPan, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    uint64_t pan = r_msg2_main(obj, "initWithTarget:action:", g_sbEventQueue, selAdd, 0, 0);
    if (r_is_objc_ptr(pan)) {
        r_msg2_main(pan, "setCancelsTouchesInView:", 1, 0, 0, 0);
        r_msg2_main(view, "addGestureRecognizer:", pan, 0, 0, 0);
        sbm_release_main(pan);
    }
    return pan;
}

static BOOL sbm_is_light(void) {
    MDThemeLoadFromPrefs();
    return MDThemeIsLight();
}

static BOOL sbm_is_vi(void) {
    return ESPPrefsBool(@"AppLanguage", NO);
}

static const char *sbm_loc(const char *en, const char *vi) {
    return sbm_is_vi() ? (vi ? vi : en) : (en ? en : vi);
}

static void sbm_current_accent(double *outR, double *outG, double *outB) {
    int mode = (int)ESPPrefsFloat(@"AppAccentMode", 0.0f);
    if (mode == 1) {
        *outR = ESPPrefsFloat(@"AppAccentColorR", kMDThemeDefaultAccentR);
        *outG = ESPPrefsFloat(@"AppAccentColorG", kMDThemeDefaultAccentG);
        *outB = ESPPrefsFloat(@"AppAccentColorB", kMDThemeDefaultAccentB);
    } else if (sbm_is_light()) {
        *outR = 0.847; *outG = 0.337; *outB = 0.541;
    } else {
        *outR = 0.961; *outG = 0.573; *outB = 0.722;
    }
}

static void sbm_ensure_logo_image_locked(void) {
    if (r_is_objc_ptr(g_sbLogoImage) || !sbm_session_ok()) return;
    NSString *path = [[NSBundle mainBundle] pathForResource:@"logo" ofType:@"png"];
    NSData *png = path.length ? [NSData dataWithContentsOfFile:path] : nil;
    if (!png.length) {
        UIImage *img = [UIImage imageNamed:@"logo.png"];
        if (img) png = UIImagePNGRepresentation(img);
    }
    if (!png.length || png.length > 2 * 1024 * 1024) return;

    uint64_t buf = r_dlsym_call(R_TIMEOUT, "malloc", (uint64_t)png.length, 0,0,0,0,0,0,0);
    if (!buf) return;
    remote_clear_shmem_cache();
    bool wrote = remote_write(buf, png.bytes, png.length);
    if (wrote && sbm_session_ok()) {
        uint64_t dataCls = r_class("NSData");
        uint64_t dataAlloc = r_msg2_main(dataCls, "alloc", 0, 0, 0, 0);
        uint64_t len = (uint64_t)png.length;
        uint64_t dataObj = r_msg2_main_raw(dataAlloc, "initWithBytes:length:",
                                           &buf, sizeof(buf), &len, sizeof(len),
                                           NULL, 0, NULL, 0);
        if (r_is_objc_ptr(dataObj)) {
            uint64_t imgCls = r_class("UIImage");
            uint64_t imgAlloc = r_msg2_main(imgCls, "alloc", 0, 0, 0, 0);
            double scale = 2.0;
            uint64_t imgObj = r_msg2_main_raw(imgAlloc, "initWithData:scale:",
                                              &dataObj, sizeof(dataObj), &scale, sizeof(scale),
                                              NULL, 0, NULL, 0);
            if (r_is_objc_ptr(imgObj)) {
                g_sbLogoImage = imgObj; // +1 retained
            }
            sbm_release_main(dataObj);
        }
    }
    r_dlsym_call(R_TIMEOUT, "free", buf, 0,0,0,0,0,0,0);
}

static void sbm_ensure_count_invocation_locked(void) {
    if (r_is_objc_ptr(g_sbCountInv) && g_sbCountRetBuf) return;
    if (!r_is_objc_ptr(g_sbEventQueue) || !sbm_session_ok()) return;
    uint64_t countSel = r_sel("count");
    if (!countSel) return;
    uint64_t sig = r_msg(g_sbEventQueue, r_sel("methodSignatureForSelector:"), countSel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return;
    uint64_t NSInv = r_class("NSInvocation");
    if (!r_is_objc_ptr(NSInv)) return;
    uint64_t inv = r_msg(NSInv, r_sel("invocationWithMethodSignature:"), sig, 0, 0, 0);
    if (!r_is_objc_ptr(inv)) return;
    inv = sbm_retain(inv);
    r_msg2(inv, "setTarget:", g_sbEventQueue, 0, 0, 0);
    r_msg2(inv, "setSelector:", countSel, 0, 0, 0);
    uint64_t retBuf = r_dlsym_call(R_TIMEOUT, "malloc", 8, 0,0,0,0,0,0,0);
    if (!retBuf) {
        r_msg2(inv, "release", 0, 0, 0, 0);
        return;
    }
    remote_write64(retBuf, 0);
    g_sbCountInv = inv;
    g_sbCountRetBuf = retBuf;
    g_sbPerformMainSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    g_sbInvokeSel = r_sel("invoke");
}

static uint64_t sbm_fast_queue_count_locked(void) {
    if (!r_is_objc_ptr(g_sbEventQueue) || !sbm_session_ok()) return 0;
    sbm_ensure_count_invocation_locked();
    if (r_is_objc_ptr(g_sbCountInv) && g_sbCountRetBuf && g_sbPerformMainSel && g_sbInvokeSel) {
        r_msg(g_sbCountInv, g_sbPerformMainSel, g_sbInvokeSel, 0, 1, 0);
        uint64_t getRetSel = r_sel("getReturnValue:");
        if (getRetSel) {
            remote_write64(g_sbCountRetBuf, 0);
            r_msg(g_sbCountInv, getRetSel, g_sbCountRetBuf, 0, 0, 0);
            return remote_read64(g_sbCountRetBuf);
        }
    }
    return r_msg2_main(g_sbEventQueue, "count", 0, 0, 0, 0);
}

static int sbm_desired_orient_code(void) {
    __block UIDeviceOrientation dev = UIDeviceOrientationUnknown;
    if ([NSThread isMainThread]) {
        dev = [UIDevice currentDevice].orientation;
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            dev = [UIDevice currentDevice].orientation;
        });
    }
    if (dev == UIDeviceOrientationLandscapeLeft) return 3;   // +M_PI_2
    if (dev == UIDeviceOrientationLandscapeRight) return 4;  // -M_PI_2
    if (dev == UIDeviceOrientationPortrait) return 1;        // 0
    return g_curOrientCode;
}

static void sbm_clamp_icon_and_aux_locked(void) {
    if (!r_is_objc_ptr(g_sbIconBtn)) return;
    CGPoint ic = sbm_get_center(g_sbIconBtn);
    double half = kSBMenuIconSize * 0.5;
    if (!isfinite(ic.x) || ic.x <= 0.1) ic.x = 18.0 + half;
    if (!isfinite(ic.y) || ic.y <= 0.1) ic.y = 120.0 + half;
    if (ic.x < half + 4.0) ic.x = half + 4.0;
    if (ic.x > g_rootW - half - 4.0) ic.x = g_rootW - half - 4.0;
    if (ic.y < half + 4.0) ic.y = half + 4.0;
    if (ic.y > g_rootH - half - 4.0) ic.y = g_rootH - half - 4.0;
    sbm_set_center(g_sbIconBtn, ic);

    if (r_is_objc_ptr(g_sbSilentBtn)) {
        CGPoint sc = CGPointMake(ic.x, ic.y + half + kSBAuxGap + kSBAuxBtnH * 0.5);
        if (sc.y + kSBAuxBtnH * 0.5 > g_rootH - 8.0) {
            sc.y = ic.y - half - kSBAuxGap - kSBAuxBtnH * 0.5;
        }
        sbm_set_center(g_sbSilentBtn, sc);
        if (r_is_objc_ptr(g_sbHeadBtn)) {
            double dir = (sc.y > ic.y) ? 1.0 : -1.0;
            CGPoint hc = CGPointMake(ic.x, sc.y + dir * (kSBAuxBtnH + kSBAuxGap));
            sbm_set_center(g_sbHeadBtn, hc);
        }
    }
}

static void sbm_apply_orientation_locked(int code, BOOL force) {
    if (!r_is_objc_ptr(g_sbMenuRoot) || !r_is_objc_ptr(g_sbMenuWin)) return;
    if (!force && code == g_curOrientCode) return;
    g_curOrientCode = code;

    double angle = 0.0;
    if (code == 3) {
        angle = M_PI_2;
        g_rootW = g_portH;
        g_rootH = g_portW;
    } else if (code == 4) {
        angle = -M_PI_2;
        g_rootW = g_portH;
        g_rootH = g_portW;
    } else {
        angle = 0.0;
        g_rootW = g_portW;
        g_rootH = g_portH;
    }

    sbm_set_bounds(g_sbMenuRoot, CGRectMake(0, 0, g_rootW, g_rootH));
    sbm_set_center(g_sbMenuRoot, CGPointMake(g_portW * 0.5, g_portH * 0.5));
    sbm_set_scale(g_sbMenuRoot, 1.0, 1.0, angle);
    sbm_clamp_icon_and_aux_locked();

    if (r_is_objc_ptr(g_sbPanelShadowWrap) && g_sbPanelBuilt) {
        double pw = MIN(kSBPanelMaxW, MAX(290.0, g_rootW - 20.0));
        double ph = MIN(kSBPanelMaxH, MAX(240.0, g_rootH - 36.0));
        CGPoint pc = sbm_get_center(g_sbPanelShadowWrap);
        if (!isfinite(pc.x) || pc.x <= 1.0) pc.x = g_rootW * 0.5;
        if (!isfinite(pc.y) || pc.y <= 1.0) pc.y = g_rootH * 0.5;
        if (pc.x < pw * 0.5 + 4.0) pc.x = pw * 0.5 + 4.0;
        if (pc.x > g_rootW - pw * 0.5 - 4.0) pc.x = g_rootW - pw * 0.5 - 4.0;
        if (pc.y < ph * 0.5 + 4.0) pc.y = ph * 0.5 + 4.0;
        if (pc.y > g_rootH - ph * 0.5 - 4.0) pc.y = g_rootH - ph * 0.5 - 4.0;
        sbm_set_center(g_sbPanelShadowWrap, pc);
    }

    if (!g_canFullPassThrough) {
        // Fallback safety window: never span full screen if SBFTouchPassThroughWindow was absent.
        sbm_set_frame(g_sbMenuWin, g_sbPanelExpanded
                      ? CGRectMake(0, 0, g_portW, g_portH)
                      : CGRectMake(0, 0, g_portW, g_portH));
    }
}

static void sbm_sync_aux_buttons_locked(BOOL force) {
    BOOL showAux = (!g_sbPanelExpanded) && ESPPrefsBool(@"FloatAimBtn", YES);
    BOOL silentOn = ESPPrefsBool(@"AimSilent", NO);
    int headPart = (int)ESPPrefsFloat(@"AimPos", 0.0f);
    if (headPart < 0 || headPart > 2) headPart = 0;

    if (!force && showAux == g_lastFloatAux && silentOn == g_lastSilentState && headPart == g_lastHeadPart) {
        return;
    }
    g_lastFloatAux = showAux;
    g_lastSilentState = silentOn;
    g_lastHeadPart = headPart;

    double ar, ag, ab;
    sbm_current_accent(&ar, &ag, &ab);
    BOOL light = sbm_is_light();

    if (r_is_objc_ptr(g_sbSilentBtn)) {
        r_msg2_main(g_sbSilentBtn, "setHidden:", showAux ? 0 : 1, 0, 0, 0);
        if (showAux) {
            if (silentOn) {
                sbm_set_bg_color(g_sbSilentBtn, ar, ag, ab, 0.90);
                sbm_set_border(r_msg2_main(g_sbSilentBtn, "layer", 0,0,0,0), 1.0, 1.0, 1.0, 1.0, 0.40);
                sbm_set_btn_title_color(g_sbSilentBtn, 0.05, 0.04, 0.06, 1.0);
            } else {
                sbm_set_bg_color(g_sbSilentBtn, light ? 0.96 : 0.11, light ? 0.95 : 0.10, light ? 0.97 : 0.14, 0.82);
                sbm_set_border(r_msg2_main(g_sbSilentBtn, "layer", 0,0,0,0), 1.0, ar, ag, ab, 0.42);
                sbm_set_btn_title_color(g_sbSilentBtn, light ? 0.12 : 0.95, light ? 0.10 : 0.93, light ? 0.14 : 0.96, 1.0);
            }
        }
    }

    if (r_is_objc_ptr(g_sbHeadBtn)) {
        r_msg2_main(g_sbHeadBtn, "setHidden:", showAux ? 0 : 1, 0, 0, 0);
        if (showAux) {
            static const char *const kParts[3] = { "HEAD", "NECK", "BODY" };
            sbm_set_btn_title(g_sbHeadBtn, kParts[headPart]);
            sbm_set_bg_color(g_sbHeadBtn, light ? 0.96 : 0.11, light ? 0.95 : 0.10, light ? 0.97 : 0.14, 0.82);
            sbm_set_border(r_msg2_main(g_sbHeadBtn, "layer", 0,0,0,0), 1.0, ar, ag, ab, 0.42);
            sbm_set_btn_title_color(g_sbHeadBtn, light ? 0.12 : 0.95, light ? 0.10 : 0.93, light ? 0.14 : 0.96, 1.0);
        }
    }
}

static void sbm_clear_scroll_content_locked(void) {
    if (!r_is_objc_ptr(g_sbScrollContent)) return;
    uint64_t subs = r_msg2_main(g_sbScrollContent, "subviews", 0, 0, 0, 0);
    if (r_is_objc_ptr(subs)) {
        uint64_t cnt = r_msg2_main(subs, "count", 0, 0, 0, 0);
        for (uint64_t i = cnt; i > 0; i--) {
            uint64_t v = r_msg2_main(subs, "objectAtIndex:", i - 1, 0, 0, 0);
            if (r_is_objc_ptr(v)) r_msg2_main(v, "removeFromSuperview", 0, 0, 0, 0);
        }
    }
    for (int i = 0; i < g_bindingCount; i++) {
        if (r_is_objc_ptr(g_bindings[i].control)) sbm_release_main(g_bindings[i].control);
        if (r_is_objc_ptr(g_bindings[i].valueLbl)) sbm_release_main(g_bindings[i].valueLbl);
        if (r_is_objc_ptr(g_bindings[i].preview)) sbm_release_main(g_bindings[i].preview);
    }
    memset(g_bindings, 0, sizeof(g_bindings));
    g_bindingCount = 0;
}

static void sbm_add_section_header_locked(const char *title, double *ioY, double contentW, double ar, double ag, double ab) {
    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, *ioY + 2, contentW - 24, 18));
    if (!r_is_objc_ptr(lbl)) return;
    sbm_set_label_text(lbl, title);
    sbm_set_label_font(lbl, 11.0, UIFontWeightBold);
    sbm_set_label_color(lbl, ar, ag, ab, 0.95);
    r_msg2_main(g_sbScrollContent, "addSubview:", lbl, 0, 0, 0);
    sbm_release_main(lbl);
    *ioY += 24.0;
}

static void sbm_add_switch_locked(const char *en, const char *vi, const char *key, BOOL defVal,
                                  double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    if (g_bindingCount >= SB_MAX_BINDINGS) return;
    double rowH = 44.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color(card, light ? 1.0 : 0.14, light ? 0.98 : 0.12, light ? 0.99 : 0.17, light ? 0.72 : 0.65);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border(cardLayer, 0.8, light ? 0.84 : 1.0, light ? 0.78 : 1.0, light ? 0.82 : 1.0, light ? 0.55 : 0.12);

    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 0, contentW - 92, rowH));
    if (r_is_objc_ptr(lbl)) {
        sbm_set_label_text(lbl, sbm_loc(en, vi));
        sbm_set_label_font(lbl, 13.0, UIFontWeightMedium);
        sbm_set_label_color(lbl, light ? 0.09 : 0.96, light ? 0.08 : 0.94, light ? 0.10 : 0.96, 1.0);
        r_msg2_main(lbl, "setAdjustsFontSizeToFitWidth:", 1, 0, 0, 0);
        double minScale = 0.72;
        r_msg2_main_raw(lbl, "setMinimumScaleFactor:", &minScale, sizeof(minScale), NULL,0,NULL,0,NULL,0);
        r_msg2_main(card, "addSubview:", lbl, 0, 0, 0);
        sbm_release_main(lbl);
    }

    uint64_t sw = sbm_alloc_init_frame("UISwitch", CGRectMake(contentW - 82, (rowH - 31.0) * 0.5, 51, 31));
    if (r_is_objc_ptr(sw)) {
        BOOL val = ESPPrefsBool([NSString stringWithUTF8String:key], defVal);
        r_msg2_main(sw, "setOn:", val ? 1 : 0, 0, 0, 0);
        uint64_t tint = sbm_color_alloc(ar, ag, ab, 1.0);
        if (r_is_objc_ptr(tint)) {
            r_msg2_main(sw, "setOnTintColor:", tint, 0, 0, 0);
            sbm_release_main(tint);
        }
        int idx = g_bindingCount;
        NSInteger tag = kSBTagSwitchBase + idx;
        r_msg2_main(sw, "setTag:", (uint64_t)tag, 0, 0, 0);
        sbm_hook_target(sw, UIControlEventValueChanged);
        r_msg2_main(card, "addSubview:", sw, 0, 0, 0);

        SBControlBinding *b = &g_bindings[g_bindingCount++];
        memset(b, 0, sizeof(*b));
        b->kind = SBRowSwitch;
        b->tag = tag;
        strlcpy(b->key, key, sizeof(b->key));
        strlcpy(b->titleEN, en, sizeof(b->titleEN));
        strlcpy(b->titleVI, vi, sizeof(b->titleVI));
        b->defBool = defVal ? 1 : 0;
        b->control = sw; // retained +1
    }

    r_msg2_main(g_sbScrollContent, "addSubview:", card, 0, 0, 0);
    sbm_release_main(card);
    *ioY += rowH + 7.0;
}

static void sbm_format_slider_text(char *out, size_t outLen, const SBControlBinding *b, float val) {
    const char *title = sbm_loc(b->titleEN, b->titleVI);
    if (b->isPercent) {
        snprintf(out, outLen, "%s: %.0f%%", title, val);
    } else if (b->isMeters) {
        snprintf(out, outLen, "%s: %.0fm", title, val);
    } else if (b->isPixels) {
        snprintf(out, outLen, "%s: %.0fpx", title, val);
    } else {
        snprintf(out, outLen, "%s: %.2f", title, val);
    }
}

static void sbm_add_slider_locked(const char *en, const char *vi, const char *key,
                                  float minV, float maxV, float defV,
                                  BOOL isPercent, BOOL isMeters, BOOL isPixels,
                                  double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    if (g_bindingCount >= SB_MAX_BINDINGS) return;
    double rowH = 62.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color(card, light ? 1.0 : 0.14, light ? 0.98 : 0.12, light ? 0.99 : 0.17, light ? 0.72 : 0.65);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border(cardLayer, 0.8, light ? 0.84 : 1.0, light ? 0.78 : 1.0, light ? 0.82 : 1.0, light ? 0.55 : 0.12);

    float cur = ESPPrefsFloat([NSString stringWithUTF8String:key], defV);
    if (cur < minV) cur = minV;
    if (cur > maxV) cur = maxV;

    SBControlBinding bTmp;
    memset(&bTmp, 0, sizeof(bTmp));
    strlcpy(bTmp.titleEN, en, sizeof(bTmp.titleEN));
    strlcpy(bTmp.titleVI, vi, sizeof(bTmp.titleVI));
    bTmp.isPercent = isPercent ? 1 : 0;
    bTmp.isMeters = isMeters ? 1 : 0;
    bTmp.isPixels = isPixels ? 1 : 0;

    char buf[128];
    sbm_format_slider_text(buf, sizeof(buf), &bTmp, cur);

    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 7, contentW - 44, 18));
    if (r_is_objc_ptr(lbl)) {
        sbm_set_label_text(lbl, buf);
        sbm_set_label_font(lbl, 12.5, UIFontWeightSemibold);
        sbm_set_label_color(lbl, light ? 0.09 : 0.95, light ? 0.08 : 0.93, light ? 0.10 : 0.96, 1.0);
        r_msg2_main(card, "addSubview:", lbl, 0, 0, 0);
    }

    uint64_t sl = sbm_alloc_init_frame("UISlider", CGRectMake(12, 27, contentW - 44, 30));
    if (r_is_objc_ptr(sl)) {
        r_msg2_main_raw(sl, "setMinimumValue:", &minV, sizeof(minV), NULL,0,NULL,0,NULL,0);
        r_msg2_main_raw(sl, "setMaximumValue:", &maxV, sizeof(maxV), NULL,0,NULL,0,NULL,0);
        r_msg2_main_raw(sl, "setValue:", &cur, sizeof(cur), NULL,0,NULL,0,NULL,0);
        uint64_t tint = sbm_color_alloc(ar, ag, ab, 1.0);
        if (r_is_objc_ptr(tint)) {
            r_msg2_main(sl, "setMinimumTrackTintColor:", tint, 0, 0, 0);
            sbm_release_main(tint);
        }
        int idx = g_bindingCount;
        NSInteger tag = kSBTagSliderBase + idx;
        r_msg2_main(sl, "setTag:", (uint64_t)tag, 0, 0, 0);
        sbm_hook_target(sl, UIControlEventValueChanged | UIControlEventTouchUpInside | UIControlEventTouchUpOutside);
        r_msg2_main(card, "addSubview:", sl, 0, 0, 0);

        SBControlBinding *b = &g_bindings[g_bindingCount++];
        *b = bTmp;
        b->kind = SBRowSlider;
        b->tag = tag;
        strlcpy(b->key, key, sizeof(b->key));
        b->minVal = minV;
        b->maxVal = maxV;
        b->defVal = defV;
        b->control = sl;
        b->valueLbl = lbl; // both +1 retained
    } else {
        sbm_release_main(lbl);
    }

    r_msg2_main(g_sbScrollContent, "addSubview:", card, 0, 0, 0);
    sbm_release_main(card);
    *ioY += rowH + 7.0;
}

static void sbm_add_segment_locked(const char *en, const char *vi, const char *key,
                                   NSArray<NSString *> *items, int curIdx,
                                   double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    if (g_bindingCount >= SB_MAX_BINDINGS || items.count == 0) return;
    double rowH = 68.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color(card, light ? 1.0 : 0.14, light ? 0.98 : 0.12, light ? 0.99 : 0.17, light ? 0.72 : 0.65);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border(cardLayer, 0.8, light ? 0.84 : 1.0, light ? 0.78 : 1.0, light ? 0.82 : 1.0, light ? 0.55 : 0.12);

    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 7, contentW - 44, 18));
    if (r_is_objc_ptr(lbl)) {
        sbm_set_label_text(lbl, sbm_loc(en, vi));
        sbm_set_label_font(lbl, 12.5, UIFontWeightSemibold);
        sbm_set_label_color(lbl, light ? 0.09 : 0.95, light ? 0.08 : 0.93, light ? 0.10 : 0.96, 1.0);
        r_msg2_main(card, "addSubview:", lbl, 0, 0, 0);
        sbm_release_main(lbl);
    }

    uint64_t arr = sbm_alloc_init("NSMutableArray");
    if (r_is_objc_ptr(arr)) {
        for (NSString *it in items) {
            uint64_t s = r_nsstr_retained(it.UTF8String);
            if (r_is_objc_ptr(s)) {
                r_msg2_main(arr, "addObject:", s, 0, 0, 0);
                r_msg2(s, "release", 0, 0, 0, 0);
            }
        }
        uint64_t segCls = r_class("UISegmentedControl");
        uint64_t segAlloc = r_msg2_main(segCls, "alloc", 0, 0, 0, 0);
        uint64_t seg = r_msg2_main(segAlloc, "initWithItems:", arr, 0, 0, 0);
        sbm_release_main(arr);
        if (r_is_objc_ptr(seg)) {
            sbm_set_frame(seg, CGRectMake(12, 30, contentW - 44, 30));
            if (curIdx < 0) curIdx = 0;
            if (curIdx >= (int)items.count) curIdx = (int)items.count - 1;
            r_msg2_main(seg, "setSelectedSegmentIndex:", (uint64_t)curIdx, 0, 0, 0);
            if (r_responds_main(seg, "setSelectedSegmentTintColor:")) {
                uint64_t tint = sbm_color_alloc(ar, ag, ab, 0.88);
                if (r_is_objc_ptr(tint)) {
                    r_msg2_main(seg, "setSelectedSegmentTintColor:", tint, 0, 0, 0);
                    sbm_release_main(tint);
                }
            }
            int idx = g_bindingCount;
            NSInteger tag = kSBTagSegBase + idx;
            r_msg2_main(seg, "setTag:", (uint64_t)tag, 0, 0, 0);
            sbm_hook_target(seg, UIControlEventValueChanged);
            r_msg2_main(card, "addSubview:", seg, 0, 0, 0);

            SBControlBinding *b = &g_bindings[g_bindingCount++];
            memset(b, 0, sizeof(*b));
            b->kind = SBRowSegment;
            b->tag = tag;
            strlcpy(b->key, key, sizeof(b->key));
            b->control = seg;
        }
    }

    r_msg2_main(g_sbScrollContent, "addSubview:", card, 0, 0, 0);
    sbm_release_main(card);
    *ioY += rowH + 7.0;
}

static void sbm_add_color_group_locked(int prefixIdx, const char *prefix, const char *en, const char *vi,
                                       float defR, float defG, float defB,
                                       double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    NSString *modeKey = [NSString stringWithFormat:@"%sColorMode", prefix];
    NSString *rKey = [NSString stringWithFormat:@"%sColorR", prefix];
    NSString *gKey = [NSString stringWithFormat:@"%sColorG", prefix];
    NSString *bKey = [NSString stringWithFormat:@"%sColorB", prefix];
    int mode = (int)ESPPrefsFloat(modeKey, 0.0f);
    if (mode < 0 || mode > 1) mode = 0;

    sbm_add_segment_locked(en, vi, modeKey.UTF8String,
                           sbm_is_vi() ? @[@"Chọn màu", @"Rainbow"] : @[@"Color Picker", @"Rainbow"],
                           mode, ioY, contentW, light, ar, ag, ab);

    float cr = ESPPrefsFloat(rKey, defR);
    float cg = ESPPrefsFloat(gKey, defG);
    float cb = ESPPrefsFloat(bKey, defB);

    double rowH = 44.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color(card, light ? 1.0 : 0.14, light ? 0.98 : 0.12, light ? 0.99 : 0.17, light ? 0.72 : 0.65);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border(cardLayer, 0.8, light ? 0.84 : 1.0, light ? 0.78 : 1.0, light ? 0.82 : 1.0, light ? 0.55 : 0.12);

    uint64_t prevDot = sbm_alloc_init_frame("UIView", CGRectMake(12, 9, 26, 26));
    if (r_is_objc_ptr(prevDot)) {
        sbm_set_bg_color(prevDot, cr, cg, cb, 1.0);
        uint64_t pl = r_msg2_main(prevDot, "layer", 0, 0, 0, 0);
        sbm_set_corner(pl, 8.0, YES);
        sbm_set_border(pl, 1.2, light ? 0.3 : 1.0, light ? 0.3 : 1.0, light ? 0.3 : 1.0, 0.45);
        r_msg2_main(card, "addSubview:", prevDot, 0, 0, 0);
    }

    double x = 50.0;
    double chip = 26.0;
    double gap = (contentW - 44.0 - 50.0 - 7.0 * chip) / 6.0;
    if (gap < 4.0) gap = 4.0;
    if (gap > 14.0) gap = 14.0;

    for (int i = 0; i < 7; i++) {
        uint64_t chipBtn = sbm_alloc_init_frame("UIButton", CGRectMake(x + i * (chip + gap), 9, chip, chip));
        if (r_is_objc_ptr(chipBtn)) {
            sbm_set_bg_color(chipBtn, kSBPresetColors[i][0], kSBPresetColors[i][1], kSBPresetColors[i][2], 1.0);
            uint64_t cl = r_msg2_main(chipBtn, "layer", 0, 0, 0, 0);
            sbm_set_corner(cl, chip * 0.5, NO);
            sbm_set_border(cl, 1.2, 1.0, 1.0, 1.0, 0.35);
            NSInteger tag = kSBTagSwatchBase + prefixIdx * 16 + i;
            r_msg2_main(chipBtn, "setTag:", (uint64_t)tag, 0, 0, 0);
            sbm_hook_target(chipBtn, UIControlEventTouchUpInside);
            r_msg2_main(card, "addSubview:", chipBtn, 0, 0, 0);
            sbm_release_main(chipBtn);
        }
    }

    if (g_bindingCount < SB_MAX_BINDINGS && r_is_objc_ptr(prevDot)) {
        SBControlBinding *b = &g_bindings[g_bindingCount++];
        memset(b, 0, sizeof(*b));
        b->kind = SBRowColor;
        b->tag = kSBTagSwatchBase + prefixIdx * 16;
        strlcpy(b->key, prefix, sizeof(b->key));
        b->preview = prevDot; // +1 retained
    } else {
        sbm_release_main(prevDot);
    }

    r_msg2_main(g_sbScrollContent, "addSubview:", card, 0, 0, 0);
    sbm_release_main(card);
    *ioY += rowH + 8.0;
}

static void sbm_add_action_btn_locked(const char *en, const char *vi, NSInteger tag,
                                      double *ioY, double contentW, double ar, double ag, double ab) {
    double rowH = 42.0;
    uint64_t btn = sbm_alloc_init_frame("UIButton", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(btn)) return;
    sbm_set_bg_color(btn, ar, ag, ab, 0.22);
    uint64_t bl = r_msg2_main(btn, "layer", 0, 0, 0, 0);
    sbm_set_corner(bl, 11.0, YES);
    sbm_set_border(bl, 1.0, ar, ag, ab, 0.55);
    sbm_set_btn_title(btn, sbm_loc(en, vi));
    uint64_t titleLbl = r_msg2_main(btn, "titleLabel", 0, 0, 0, 0);
    sbm_set_label_font(titleLbl, 13.0, UIFontWeightBold);
    sbm_set_btn_title_color(btn, sbm_is_light() ? 0.12 : 0.96, sbm_is_light() ? 0.10 : 0.95, sbm_is_light() ? 0.14 : 0.98, 1.0);
    r_msg2_main(btn, "setTag:", (uint64_t)tag, 0, 0, 0);
    sbm_hook_target(btn, UIControlEventTouchUpInside);
    r_msg2_main(g_sbScrollContent, "addSubview:", btn, 0, 0, 0);
    sbm_release_main(btn);
    *ioY += rowH + 8.0;
}

static void sbm_sync_window_interface_style_locked(BOOL light) {
    if (!r_is_objc_ptr(g_sbMenuWin)) return;
    if (r_responds_main(g_sbMenuWin, "setOverrideUserInterfaceStyle:")) {
        r_msg2_main(g_sbMenuWin, "setOverrideUserInterfaceStyle:", light ? 1 : 2, 0, 0, 0);
    }
}

static void sbm_refresh_theme_and_sidebar_locked(void) {
    if (!g_sbPanelBuilt) return;
    BOOL light = sbm_is_light();
    sbm_sync_window_interface_style_locked(light);
    double ar, ag, ab;
    sbm_current_accent(&ar, &ag, &ab);

    if (r_is_objc_ptr(g_sbPanelBlur)) {
        UIBlurEffectStyle st = light ? UIBlurEffectStyleSystemMaterialLight : UIBlurEffectStyleSystemMaterialDark;
        uint64_t eff = r_msg2_main(r_class("UIBlurEffect"), "effectWithStyle:", (uint64_t)st, 0, 0, 0);
        if (r_is_objc_ptr(eff)) {
            r_msg2_main(g_sbPanelBlur, "setEffect:", eff, 0, 0, 0);
        }
    }
    if (r_is_objc_ptr(g_sbIconBlur)) {
        UIBlurEffectStyle st = light ? UIBlurEffectStyleSystemUltraThinMaterialLight : UIBlurEffectStyleSystemUltraThinMaterialDark;
        uint64_t eff = r_msg2_main(r_class("UIBlurEffect"), "effectWithStyle:", (uint64_t)st, 0, 0, 0);
        if (r_is_objc_ptr(eff)) {
            r_msg2_main(g_sbIconBlur, "setEffect:", eff, 0, 0, 0);
        }
    }
    if (r_is_objc_ptr(g_sbIconBtn)) {
        sbm_set_border(r_msg2_main(g_sbIconBtn, "layer", 0,0,0,0), 1.25, ar, ag, ab, 0.72);
    }
    if (r_is_objc_ptr(g_sbPanelView)) {
        sbm_set_bg_color(g_sbPanelView, light ? 0.96 : 0.08, light ? 0.95 : 0.07, light ? 0.97 : 0.10, light ? 0.58 : 0.62);
        sbm_set_border(r_msg2_main(g_sbPanelView, "layer", 0,0,0,0), 1.0, ar, ag, ab, 0.45);
    }
    if (r_is_objc_ptr(g_sbPanelHeader)) {
        sbm_set_bg_color(g_sbPanelHeader, light ? 1.0 : 0.12, light ? 0.98 : 0.10, light ? 1.0 : 0.15, light ? 0.45 : 0.35);
    }
    if (r_is_objc_ptr(g_sbHeaderTitle)) {
        sbm_set_label_color(g_sbHeaderTitle, light ? 0.08 : 0.97, light ? 0.07 : 0.95, light ? 0.10 : 0.97, 1.0);
    }
    if (r_is_objc_ptr(g_sbHeaderBadge)) {
        sbm_set_bg_color(g_sbHeaderBadge, ar, ag, ab, 0.22);
        sbm_set_label_color(g_sbHeaderBadge, ar, ag, ab, 1.0);
        sbm_set_border(r_msg2_main(g_sbHeaderBadge, "layer", 0,0,0,0), 0.8, ar, ag, ab, 0.48);
    }
    if (r_is_objc_ptr(g_sbSidebar)) {
        sbm_set_bg_color(g_sbSidebar, light ? 0.92 : 0.05, light ? 0.90 : 0.04, light ? 0.93 : 0.07, light ? 0.45 : 0.42);
    }

    static const char *const kTabsEN[SBMenuTabCount] = { "ESP", "Aim", "Colors", "Settings" };
    static const char *const kTabsVI[SBMenuTabCount] = { "ESP", "Aim", "Màu ESP", "Cài đặt" };
    for (int i = 0; i < SBMenuTabCount; i++) {
        uint64_t tb = g_sbTabBtns[i];
        if (!r_is_objc_ptr(tb)) continue;
        sbm_set_btn_title(tb, sbm_loc(kTabsEN[i], kTabsVI[i]));
        BOOL sel = ((int)g_activeTab == i);
        if (sel) {
            sbm_set_bg_color(tb, ar, ag, ab, 0.24);
            sbm_set_border(r_msg2_main(tb, "layer", 0,0,0,0), 1.0, ar, ag, ab, 0.65);
            sbm_set_btn_title_color(tb, light ? 0.08 : 0.98, light ? 0.07 : 0.97, light ? 0.10 : 0.99, 1.0);
        } else {
            sbm_set_bg_color(tb, 0.0, 0.0, 0.0, 0.0);
            sbm_set_border(r_msg2_main(tb, "layer", 0,0,0,0), 0.0, 0,0,0,0);
            sbm_set_btn_title_color(tb, light ? 0.35 : 0.72, light ? 0.32 : 0.68, light ? 0.38 : 0.74, 1.0);
        }
    }
}

static void sbm_populate_tab_locked(SBMenuTab tab) {
    if (!g_sbPanelBuilt || !r_is_objc_ptr(g_sbScrollView) || !r_is_objc_ptr(g_sbScrollContent)) return;
    g_activeTab = tab;
    ESPPrefsSetFloat(@"MenuLastTab", (float)tab);

    sbm_refresh_theme_and_sidebar_locked();
    sbm_clear_scroll_content_locked();

    CGRect svFrame = sbm_get_frame(g_sbScrollView);
    double contentW = MAX(180.0, svFrame.size.width);
    BOOL light = sbm_is_light();
    double ar, ag, ab;
    sbm_current_accent(&ar, &ag, &ab);
    int menuStyle = (int)ESPPrefsFloat(@"MenuLayoutStyle", 0.0f);
    double y = 10.0;

    if (tab == SBMenuTabESP) {
        sbm_add_section_header_locked("ESP", &y, contentW, ar, ag, ab);
        if (menuStyle == 0) {
            sbm_add_switch_locked("Enable ESP", "Bật ESP", "EnableESP", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Box ESP", "Khung ESP", "Box", YES, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Line ESP", "Đường kẻ", "Line", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Bone ESP", "Xương ESP", "Bone", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Name ESP", "Tên", "Name", YES, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Health ESP", "Thanh Máu", "Health", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Distance ESP", "Cự ly", "Distance", YES, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Weapon ESP", "Vũ khí", "Weapon", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("ESP Bot", "Bật vẽ BOT", "EspBot", YES, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Check Visible", "Kiểm tra tầm nhìn", "EspCheckVisible", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Show Count", "Đếm Người", "Count", YES, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Alert 360°", "Cảnh báo 360°", "Alert360", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Alert Num", "Số hiệu cảnh báo", "AlertNum", NO, &y, contentW, light, ar, ag, ab);

            sbm_add_slider_locked("ESP Distance", "Tầm xa ESP", "EspDistanceLimit",
                                  10.0f, 500.0f, 150.0f, NO, YES, NO, &y, contentW, light, ar, ag, ab);
            sbm_add_segment_locked("Box Style", "Kiểu Box", "BoxMode",
                                   @[@"2D Box", @"Corner", @"3D Box"],
                                   (int)ESPPrefsFloat(@"BoxMode", 0.0f),
                                   &y, contentW, light, ar, ag, ab);
        } else {
            sbm_add_switch_locked("Enable ESP (Lite)", "Bật ESP 2 (Lite)", "EnableESP2", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Box ESP", "Khung ESP", "Box", YES, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Line ESP", "Đường kẻ", "Line", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Health ESP", "Thanh Máu", "Health", NO, &y, contentW, light, ar, ag, ab);
            sbm_add_switch_locked("Show Count", "Đếm Người", "Count", YES, &y, contentW, light, ar, ag, ab);
        }
    } else if (tab == SBMenuTabAim) {
        sbm_add_section_header_locked(sbm_loc("AIM SILENT", "AIM SILENT"), &y, contentW, ar, ag, ab);
        sbm_add_switch_locked("Aim Silent", "Aim Silent (Đạn ma)", "AimSilent", NO, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Quick SILENT / HEAD", "Nút tắt/bật nhanh", "FloatAimBtn", YES, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Aim Bot", "Aim vào Bot", "AimOnBot", YES, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Ignore Knocked", "Bỏ qua Knock", "AimIgnoreKnock", NO, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Aim Behind Wall", "Aim sau tường", "AimBehindWall", NO, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Disable Game AA", "Tắt Aim Assist gốc", "KillGameAA", YES, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Show FOV Circle", "Hiện vòng FOV", "ShowFovCircle", YES, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Target Line", "Đường nối mục tiêu", "AimTargetLine", YES, &y, contentW, light, ar, ag, ab);

        sbm_add_segment_locked("Target Bone", "Vùng ngắm", "AimPos",
                               @[@"Head", @"Neck", @"Body"],
                               (int)ESPPrefsFloat(@"AimPos", 0.0f),
                               &y, contentW, light, ar, ag, ab);
        sbm_add_slider_locked("Headshot Rate", "Tỉ lệ Headshot", "HeadshotRate",
                              0.0f, 100.0f, 100.0f, YES, NO, NO, &y, contentW, light, ar, ag, ab);
        sbm_add_slider_locked("Aim FOV", "Phạm vi FOV", "FovSize",
                              10.0f, 190.0f, 120.0f, NO, NO, YES, &y, contentW, light, ar, ag, ab);
        sbm_add_slider_locked("Aim Distance", "Tầm xa Aim", "AimDistance",
                              20.0f, 500.0f, 200.0f, NO, YES, NO, &y, contentW, light, ar, ag, ab);
    } else if (tab == SBMenuTabColor) {
        sbm_add_section_header_locked(sbm_loc("ESP COLORS", "MÀU ESP"), &y, contentW, ar, ag, ab);
        sbm_add_color_group_locked(0, "Box",  "Box Color",  "Màu Box",  0.0f, 1.0f, 1.0f, &y, contentW, light, ar, ag, ab);
        sbm_add_color_group_locked(1, "Line", "Line Color", "Màu Line", 0.0f, 1.0f, 1.0f, &y, contentW, light, ar, ag, ab);
        sbm_add_color_group_locked(2, "Bone", "Bone Color", "Màu Bone", 0.0f, 1.0f, 1.0f, &y, contentW, light, ar, ag, ab);
        sbm_add_color_group_locked(3, "Fov",  "FOV Color",  "Màu FOV",  1.0f, 1.0f, 0.0f, &y, contentW, light, ar, ag, ab);
    } else {
        sbm_add_section_header_locked(sbm_loc("SETTINGS", "CÀI ĐẶT"), &y, contentW, ar, ag, ab);
        sbm_add_switch_locked("Hide on Capture / Stream", "Ẩn khi quay chụp", "StreamerMode", NO, &y, contentW, light, ar, ag, ab);
        sbm_add_switch_locked("Lock Icon Position", "Khóa vị trí icon", "LockMenuIcon", NO, &y, contentW, light, ar, ag, ab);

        sbm_add_segment_locked("Menu Mode", "Chế độ Menu", "MenuLayoutStyle",
                               @[@"Pro", @"Lite"],
                               menuStyle, &y, contentW, light, ar, ag, ab);
        sbm_add_segment_locked("Language", "Ngôn ngữ", "AppLanguage",
                               @[@"English", @"Tiếng Việt"],
                               sbm_is_vi() ? 1 : 0, &y, contentW, light, ar, ag, ab);
        sbm_add_segment_locked("Appearance", "Giao diện", "AppThemeMode",
                               sbm_is_vi() ? @[@"Tự động", @"Tối", @"Sáng"] : @[@"Auto", @"Dark", @"Light"],
                               (int)ESPPrefsFloat(@"AppThemeMode", 0.0f),
                               &y, contentW, light, ar, ag, ab);

        sbm_add_action_btn_locked("Minimize to Icon", "Thu gọn thành Icon", kSBTagCollapseBtn, &y, contentW, ar, ag, ab);
    }

    sbm_set_frame(g_sbScrollContent, CGRectMake(0, 0, contentW, y + 12.0));
    double csz[2] = { contentW, y + 12.0 };
    r_msg2_main_raw(g_sbScrollView, "setContentSize:", csz, sizeof(csz), NULL, 0, NULL, 0, NULL, 0);
    double off0[2] = { 0.0, 0.0 };
    r_msg2_main_raw(g_sbScrollView, "setContentOffset:animated:", off0, sizeof(off0), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_ensure_panel_built_locked(void) {
    if (g_sbPanelBuilt || !r_is_objc_ptr(g_sbMenuRoot) || !sbm_session_ok()) return;

    double pw = MIN(kSBPanelMaxW, MAX(290.0, g_rootW - 20.0));
    double ph = MIN(kSBPanelMaxH, MAX(240.0, g_rootH - 36.0));
    double px = ESPPrefsFloat(@"FloatingPanelX", (float)((g_rootW - pw) * 0.5));
    double py = ESPPrefsFloat(@"FloatingPanelY", (float)((g_rootH - ph) * 0.5));
    if (px < 8.0) px = 8.0;
    if (px + pw > g_rootW - 8.0) px = g_rootW - pw - 8.0;
    if (py < 8.0) py = 8.0;
    if (py + ph > g_rootH - 8.0) py = g_rootH - ph - 8.0;

    g_sbPanelShadowWrap = sbm_alloc_init_frame("UIView", CGRectMake(px, py, pw, ph));
    if (!r_is_objc_ptr(g_sbPanelShadowWrap)) return;
    sbm_set_bg_color(g_sbPanelShadowWrap, 0, 0, 0, 0);
    sbm_set_shadow(r_msg2_main(g_sbPanelShadowWrap, "layer", 0,0,0,0), 0.42, 22.0, 0.0, 10.0);
    r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 1, 0, 0, 0);

    g_sbPanelView = sbm_alloc_init_frame("UIView", CGRectMake(0, 0, pw, ph));
    if (!r_is_objc_ptr(g_sbPanelView)) return;
    r_msg2_main(g_sbPanelView, "setClipsToBounds:", 1, 0, 0, 0);
    sbm_set_corner(r_msg2_main(g_sbPanelView, "layer", 0,0,0,0), 20.0, YES);

    UIBlurEffectStyle st = sbm_is_light() ? UIBlurEffectStyleSystemMaterialLight : UIBlurEffectStyleSystemMaterialDark;
    uint64_t eff = r_msg2_main(r_class("UIBlurEffect"), "effectWithStyle:", (uint64_t)st, 0, 0, 0);
    if (r_is_objc_ptr(eff)) {
        uint64_t bAlloc = r_msg2_main(r_class("UIVisualEffectView"), "alloc", 0, 0, 0, 0);
        g_sbPanelBlur = r_msg2_main(bAlloc, "initWithEffect:", eff, 0, 0, 0);
        if (r_is_objc_ptr(g_sbPanelBlur)) {
            sbm_set_frame(g_sbPanelBlur, CGRectMake(0, 0, pw, ph));
            r_msg2_main(g_sbPanelBlur, "setUserInteractionEnabled:", 0, 0, 0, 0);
            r_msg2_main(g_sbPanelView, "addSubview:", g_sbPanelBlur, 0, 0, 0);
        }
    }

    // Header (draggable)
    g_sbPanelHeader = sbm_alloc_init_frame("UIView", CGRectMake(0, 0, pw, kSBHeaderH));
    if (r_is_objc_ptr(g_sbPanelHeader)) {
        r_msg2_main(g_sbPanelHeader, "setTag:", (uint64_t)kSBTagPanelHeader, 0, 0, 0);
        sbm_attach_pan(g_sbPanelHeader);
        r_msg2_main(g_sbPanelView, "addSubview:", g_sbPanelHeader, 0, 0, 0);

        sbm_ensure_logo_image_locked();
        if (r_is_objc_ptr(g_sbLogoImage)) {
            uint64_t hLogo = sbm_alloc_init_frame("UIImageView", CGRectMake(14, 11, 28, 28));
            if (r_is_objc_ptr(hLogo)) {
                r_msg2_main(hLogo, "setImage:", g_sbLogoImage, 0, 0, 0);
                r_msg2_main(hLogo, "setClipsToBounds:", 1, 0, 0, 0);
                sbm_set_corner(r_msg2_main(hLogo, "layer", 0,0,0,0), 8.0, YES);
                r_msg2_main(g_sbPanelHeader, "addSubview:", hLogo, 0, 0, 0);
                sbm_release_main(hLogo);
            }
        }

        g_sbHeaderTitle = sbm_alloc_init_frame("UILabel", CGRectMake(50, 14, 110, 22));
        if (r_is_objc_ptr(g_sbHeaderTitle)) {
            sbm_set_label_text(g_sbHeaderTitle, "MINDZE");
            sbm_set_label_font(g_sbHeaderTitle, 15.0, UIFontWeightHeavy);
            r_msg2_main(g_sbPanelHeader, "addSubview:", g_sbHeaderTitle, 0, 0, 0);
        }

        g_sbHeaderBadge = sbm_alloc_init_frame("UILabel", CGRectMake(136, 16, 74, 18));
        if (r_is_objc_ptr(g_sbHeaderBadge)) {
            sbm_set_label_text(g_sbHeaderBadge, "LIVE • SB");
            sbm_set_label_font(g_sbHeaderBadge, 10.0, UIFontWeightBold);
            r_msg2_main(g_sbHeaderBadge, "setTextAlignment:", (uint64_t)NSTextAlignmentCenter, 0, 0, 0);
            r_msg2_main(g_sbHeaderBadge, "setClipsToBounds:", 1, 0, 0, 0);
            sbm_set_corner(r_msg2_main(g_sbHeaderBadge, "layer", 0,0,0,0), 9.0, YES);
            r_msg2_main(g_sbPanelHeader, "addSubview:", g_sbHeaderBadge, 0, 0, 0);
        }

        g_sbCloseBtn = sbm_alloc_init_frame("UIButton", CGRectMake(pw - 44, 10, 30, 30));
        if (r_is_objc_ptr(g_sbCloseBtn)) {
            sbm_set_bg_color(g_sbCloseBtn, 1.0, 1.0, 1.0, 0.14);
            sbm_set_corner(r_msg2_main(g_sbCloseBtn, "layer", 0,0,0,0), 15.0, NO);
            sbm_set_btn_title(g_sbCloseBtn, "✕");
            sbm_set_label_font(r_msg2_main(g_sbCloseBtn, "titleLabel", 0,0,0,0), 13.0, UIFontWeightBold);
            sbm_set_btn_title_color(g_sbCloseBtn, 0.96, 0.94, 0.96, 1.0);
            r_msg2_main(g_sbCloseBtn, "setTag:", (uint64_t)kSBTagCloseBtn, 0, 0, 0);
            sbm_hook_target(g_sbCloseBtn, UIControlEventTouchUpInside);
            r_msg2_main(g_sbPanelHeader, "addSubview:", g_sbCloseBtn, 0, 0, 0);
        }
    }

    // Sidebar
    double sideW = (pw < 380.0) ? 92.0 : kSBSidebarW;
    double bodyH = ph - kSBHeaderH;
    g_sbSidebar = sbm_alloc_init_frame("UIView", CGRectMake(0, kSBHeaderH, sideW, bodyH));
    if (r_is_objc_ptr(g_sbSidebar)) {
        r_msg2_main(g_sbPanelView, "addSubview:", g_sbSidebar, 0, 0, 0);
        double ty = 12.0;
        for (int i = 0; i < SBMenuTabCount; i++) {
            uint64_t tb = sbm_alloc_init_frame("UIButton", CGRectMake(8, ty, sideW - 16, 40));
            if (r_is_objc_ptr(tb)) {
                sbm_set_corner(r_msg2_main(tb, "layer", 0,0,0,0), 10.0, YES);
                sbm_set_label_font(r_msg2_main(tb, "titleLabel", 0,0,0,0), 12.5, UIFontWeightBold);
                r_msg2_main(tb, "setTag:", (uint64_t)(kSBTagTabBase + i), 0, 0, 0);
                sbm_hook_target(tb, UIControlEventTouchUpInside);
                r_msg2_main(g_sbSidebar, "addSubview:", tb, 0, 0, 0);
                g_sbTabBtns[i] = tb;
            }
            ty += 48.0;
        }
    }

    // Content ScrollView
    double svW = pw - sideW;
    g_sbScrollView = sbm_alloc_init_frame("UIScrollView", CGRectMake(sideW, kSBHeaderH, svW, bodyH));
    if (r_is_objc_ptr(g_sbScrollView)) {
        r_msg2_main(g_sbScrollView, "setAlwaysBounceVertical:", 1, 0, 0, 0);
        r_msg2_main(g_sbScrollView, "setShowsVerticalScrollIndicator:", 1, 0, 0, 0);
        r_msg2_main(g_sbScrollView, "setDelaysContentTouches:", 1, 0, 0, 0);
        g_sbScrollContent = sbm_alloc_init_frame("UIView", CGRectMake(0, 0, svW, bodyH));
        if (r_is_objc_ptr(g_sbScrollContent)) {
            r_msg2_main(g_sbScrollView, "addSubview:", g_sbScrollContent, 0, 0, 0);
        }
        r_msg2_main(g_sbPanelView, "addSubview:", g_sbScrollView, 0, 0, 0);
    }

    r_msg2_main(g_sbPanelShadowWrap, "addSubview:", g_sbPanelView, 0, 0, 0);
    r_msg2_main(g_sbMenuRoot, "addSubview:", g_sbPanelShadowWrap, 0, 0, 0);

    g_sbPanelBuilt = YES;
    int savedTab = (int)ESPPrefsFloat(@"MenuLastTab", (float)SBMenuTabESP);
    if (savedTab < 0 || savedTab >= SBMenuTabCount) savedTab = SBMenuTabESP;
    sbm_populate_tab_locked((SBMenuTab)savedTab);
}

static void sbm_set_expanded_locked(BOOL expanded) {
    if (expanded) {
        sbm_ensure_panel_built_locked();
        if (!g_sbPanelBuilt) return;
        g_sbPanelExpanded = YES;
        if (r_is_objc_ptr(g_sbIconBtn)) r_msg2_main(g_sbIconBtn, "setHidden:", 1, 0, 0, 0);
        if (r_is_objc_ptr(g_sbPanelShadowWrap)) {
            r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 0, 0, 0, 0);
            sbm_set_alpha(g_sbPanelShadowWrap, 1.0);
        }
        sbm_sync_aux_buttons_locked(YES);
        sbm_apply_orientation_locked(g_curOrientCode, YES);
    } else {
        g_sbPanelExpanded = NO;
        if (r_is_objc_ptr(g_sbPanelShadowWrap)) {
            r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 1, 0, 0, 0);
        }
        if (r_is_objc_ptr(g_sbIconBtn)) {
            r_msg2_main(g_sbIconBtn, "setHidden:", 0, 0, 0, 0);
            sbm_set_alpha(g_sbIconBtn, 1.0);
        }
        sbm_sync_aux_buttons_locked(YES);
        sbm_apply_orientation_locked(g_curOrientCode, YES);
    }
    g_sbFastUntilUS = sbm_now_us() + 1000000ULL;
}

static void sbm_handle_pan_locked(uint64_t pan, NSInteger targetTag) {
    if (!r_is_objc_ptr(pan) || !r_is_objc_ptr(g_sbMenuRoot)) return;
    NSInteger state = (NSInteger)r_msg2_main(pan, "state", 0, 0, 0, 0);
    if (state != UIGestureRecognizerStateBegan &&
        state != UIGestureRecognizerStateChanged &&
        state != UIGestureRecognizerStateEnded) {
        return;
    }

    double delta[2] = { 0.0, 0.0 };
    if (r_msg2_main_struct_ret(pan, "translationInView:", delta, sizeof(delta),
                               &g_sbMenuRoot, sizeof(g_sbMenuRoot), NULL,0,NULL,0,NULL,0)) {
        double z[2] = { 0.0, 0.0 };
        r_msg2_main_raw(pan, "setTranslation:inView:",
                        z, sizeof(z), &g_sbMenuRoot, sizeof(g_sbMenuRoot), NULL,0,NULL,0);
    }

    if (targetTag == kSBTagIconBtn && r_is_objc_ptr(g_sbIconBtn)) {
        if (ESPPrefsBool(@"LockMenuIcon", NO)) return;
        CGPoint c = sbm_get_center(g_sbIconBtn);
        c.x += delta[0];
        c.y += delta[1];
        sbm_set_center(g_sbIconBtn, c);
        sbm_clamp_icon_and_aux_locked();
        if (state == UIGestureRecognizerStateEnded) {
            CGRect rf = sbm_get_frame(g_sbIconBtn);
            ESPPrefsSetFloat(@"FloatingMenuBtnX", (float)rf.origin.x);
            ESPPrefsSetFloat(@"FloatingMenuBtnY", (float)rf.origin.y);
            ESPPrefsSync();
        }
    } else if (targetTag == kSBTagPanelHeader && r_is_objc_ptr(g_sbPanelShadowWrap)) {
        CGPoint c = sbm_get_center(g_sbPanelShadowWrap);
        c.x += delta[0];
        c.y += delta[1];
        sbm_set_center(g_sbPanelShadowWrap, c);
        sbm_apply_orientation_locked(g_curOrientCode, YES);
        if (state == UIGestureRecognizerStateEnded) {
            CGRect pf = sbm_get_frame(g_sbPanelShadowWrap);
            ESPPrefsSetFloat(@"FloatingPanelX", (float)pf.origin.x);
            ESPPrefsSetFloat(@"FloatingPanelY", (float)pf.origin.y);
            ESPPrefsSync();
        }
    }
    g_sbFastUntilUS = sbm_now_us() + 750000ULL;
}

static void sbm_handle_button_tap_locked(NSInteger tag) {
    if (tag == kSBTagIconBtn) {
        sbm_set_expanded_locked(YES);
        return;
    }
    if (tag == kSBTagCloseBtn || tag == kSBTagCollapseBtn) {
        sbm_set_expanded_locked(NO);
        return;
    }
    if (tag == kSBTagSilentBtn) {
        BOOL next = !ESPPrefsBool(@"AimSilent", NO);
        ESPPrefsSetBool(@"AimSilent", next);
        ESPPrefsSync();
        ESPSyncFromPrefs();
        sbm_sync_aux_buttons_locked(YES);
        if (g_sbPanelBuilt && g_activeTab == SBMenuTabAim) {
            sbm_populate_tab_locked(SBMenuTabAim);
        }
        return;
    }
    if (tag == kSBTagHeadBtn) {
        int part = (int)ESPPrefsFloat(@"AimPos", 0.0f);
        part = (part + 1) % 3;
        ESPPrefsSetFloat(@"AimPos", (float)part);
        ESPPrefsSync();
        ESPSyncFromPrefs();
        sbm_sync_aux_buttons_locked(YES);
        if (g_sbPanelBuilt && g_activeTab == SBMenuTabAim) {
            sbm_populate_tab_locked(SBMenuTabAim);
        }
        return;
    }
    if (tag >= kSBTagTabBase && tag < kSBTagTabBase + SBMenuTabCount) {
        sbm_populate_tab_locked((SBMenuTab)(tag - kSBTagTabBase));
        return;
    }
    if (tag >= kSBTagSwatchBase && tag < kSBTagSwatchBase + 64) {
        int rel = (int)(tag - kSBTagSwatchBase);
        int prefixIdx = rel / 16;
        int presetIdx = rel % 16;
        static const char *const kColorPrefixes[4] = { "Box", "Line", "Bone", "Fov" };
        if (prefixIdx >= 0 && prefixIdx < 4 && presetIdx >= 0 && presetIdx < 7) {
            const char *pfx = kColorPrefixes[prefixIdx];
            float r = kSBPresetColors[presetIdx][0];
            float g = kSBPresetColors[presetIdx][1];
            float b = kSBPresetColors[presetIdx][2];
            ESPPrefsSetFloat([NSString stringWithFormat:@"%sColorR", pfx], r);
            ESPPrefsSetFloat([NSString stringWithFormat:@"%sColorG", pfx], g);
            ESPPrefsSetFloat([NSString stringWithFormat:@"%sColorB", pfx], b);
            ESPPrefsSetFloat([NSString stringWithFormat:@"%sColorMode", pfx], 0.0f);
            ESPPrefsSync();
            ESPSyncFromPrefs();
            for (int k = 0; k < g_bindingCount; k++) {
                if (g_bindings[k].kind == SBRowColor && strcmp(g_bindings[k].key, pfx) == 0 && r_is_objc_ptr(g_bindings[k].preview)) {
                    sbm_set_bg_color(g_bindings[k].preview, r, g, b, 1.0);
                }
            }
        }
        return;
    }
}

static void sbm_handle_control_event_locked(uint64_t sender, NSInteger tag) {
    for (int i = 0; i < g_bindingCount; i++) {
        SBControlBinding *b = &g_bindings[i];
        if (b->tag != tag) continue;

        if (b->kind == SBRowSwitch) {
            BOOL on = (r_msg2_main(sender, "isOn", 0, 0, 0, 0) & 0xFF) != 0;
            NSString *k = [NSString stringWithUTF8String:b->key];
            ESPPrefsSetBool(k, on);
            if ([k isEqualToString:@"StreamerMode"]) {
                SBoardMenuSyncCaptureHiddenLocked(on);
                g_appliedCaptureHidden = on ? 1 : 0;
            }
            ESPPrefsSync();
            ESPSyncFromPrefs();
            if ([k isEqualToString:@"AimSilent"] || [k isEqualToString:@"FloatAimBtn"]) {
                sbm_sync_aux_buttons_locked(YES);
            }
        } else if (b->kind == SBRowSlider) {
            float val = b->defVal;
            r_msg2_main_struct_ret(sender, "value", &val, sizeof(val), NULL,0,NULL,0,NULL,0,NULL,0);
            NSString *k = [NSString stringWithUTF8String:b->key];
            ESPPrefsSetFloat(k, val);
            if ([k isEqualToString:@"FovSize"]) {
                ESPPrefsSetFloat(@"Fov", val);
            }
            ESPPrefsSync();
            ESPSyncFromPrefs();
            if (r_is_objc_ptr(b->valueLbl)) {
                char buf[128];
                sbm_format_slider_text(buf, sizeof(buf), b, val);
                sbm_set_label_text(b->valueLbl, buf);
            }
        } else if (b->kind == SBRowSegment) {
            NSInteger segIdx = (NSInteger)r_msg2_main(sender, "selectedSegmentIndex", 0, 0, 0, 0);
            NSString *k = [NSString stringWithUTF8String:b->key];
            if ([k isEqualToString:@"AppLanguage"]) {
                ESPPrefsSetBool(k, segIdx == 1);
                ESPPrefsSync();
                sbm_populate_tab_locked(g_activeTab);
            } else if ([k isEqualToString:@"AppThemeMode"]) {
                ESPPrefsSetFloat(k, (float)segIdx);
                ESPPrefsSync();
                MDThemeNotifyChanged();
                sbm_sync_aux_buttons_locked(YES);
                sbm_populate_tab_locked(g_activeTab);
            } else if ([k isEqualToString:@"MenuLayoutStyle"]) {
                ESPPrefsSetFloat(k, (float)segIdx);
                ESPPrefsSync();
                ESPSyncFromPrefs();
                sbm_populate_tab_locked(g_activeTab);
            } else {
                ESPPrefsSetFloat(k, (float)segIdx);
                ESPPrefsSync();
                ESPSyncFromPrefs();
                if ([k isEqualToString:@"AimPos"]) {
                    sbm_sync_aux_buttons_locked(YES);
                }
            }
        }
        return;
    }
}

static void sbm_drain_events_locked(void) {
    if (!r_is_objc_ptr(g_sbEventQueue) || !sbm_session_ok()) return;
    uint64_t cnt = sbm_fast_queue_count_locked();
    if (cnt == 0) return;

    uint64_t copy = r_msg2_main(g_sbEventQueue, "copy", 0, 0, 0, 0);
    r_msg2_main(g_sbEventQueue, "removeAllObjects", 0, 0, 0, 0);
    if (!r_is_objc_ptr(copy)) return;
    copy = sbm_retain(copy);

    uint64_t n = r_msg2_main(copy, "count", 0, 0, 0, 0);
    uint64_t panCls = r_class("UIPanGestureRecognizer");
    uint64_t selIsKind = r_sel("isKindOfClass:");

    uint64_t lastPanIcon = 0;
    uint64_t lastPanHeader = 0;
    uint64_t seenControls[24];
    int seenCount = 0;

    for (uint64_t i = 0; i < n && i < 64; i++) {
        uint64_t obj = r_msg2_main(copy, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(obj)) continue;

        BOOL isPan = (r_is_objc_ptr(panCls) && selIsKind &&
                      (r_msg2_main(obj, "isKindOfClass:", panCls, 0, 0, 0) & 0xFF) != 0);
        if (isPan) {
            uint64_t v = r_msg2_main(obj, "view", 0, 0, 0, 0);
            NSInteger vt = r_is_objc_ptr(v) ? (NSInteger)r_msg2_main(v, "tag", 0, 0, 0, 0) : 0;
            if (vt == kSBTagIconBtn) lastPanIcon = obj;
            else if (vt == kSBTagPanelHeader) lastPanHeader = obj;
            continue;
        }

        // Deduplicate rapid slider/control repeats in the same batch.
        BOOL dup = NO;
        for (int k = 0; k < seenCount; k++) {
            if (seenControls[k] == obj) { dup = YES; break; }
        }
        if (!dup && seenCount < 24) {
            seenControls[seenCount++] = obj;
        }
    }

    if (lastPanIcon) sbm_handle_pan_locked(lastPanIcon, kSBTagIconBtn);
    if (lastPanHeader) sbm_handle_pan_locked(lastPanHeader, kSBTagPanelHeader);

    for (int i = 0; i < seenCount; i++) {
        uint64_t ctrl = seenControls[i];
        NSInteger tag = (NSInteger)r_msg2_main(ctrl, "tag", 0, 0, 0, 0);
        if (tag >= kSBTagSwitchBase && tag < kSBTagSwatchBase) {
            sbm_handle_control_event_locked(ctrl, tag);
        } else if (tag > 0) {
            sbm_handle_button_tap_locked(tag);
        }
    }

    sbm_release_main(copy);
}

static void sbm_poll_step(void) {
    if (!g_sbMenuLoopRunning || !g_sbMenuUp) return;

    const BOOL wantFast = (g_sbPanelExpanded || sbm_now_us() < g_sbFastUntilUS);
    if (!wantFast) {
        if (!SBoardTryIoLock()) return;
    } else {
        BOOL got = NO;
        for (int i = 0; i < 4; i++) {
            if (SBoardTryIoLock()) { got = YES; break; }
            usleep(1000);
        }
        if (!got) return;
    }

    @try {
        if (!sbm_session_ok() || !g_sbMenuUp || !r_is_objc_ptr(g_sbMenuWin)) {
            return;
        }
        sbm_drain_events_locked();

        int wantOrient = sbm_desired_orient_code();
        if (wantOrient != g_curOrientCode) {
            sbm_apply_orientation_locked(wantOrient, NO);
        }

        BOOL wantStreamer = ESPPrefsStreamerEnabled();
        if ((int)wantStreamer != g_appliedCaptureHidden) {
            SBoardMenuSyncCaptureHiddenLocked(wantStreamer);
            g_appliedCaptureHidden = wantStreamer ? 1 : 0;
        }

        sbm_sync_aux_buttons_locked(NO);
    } @finally {
        SBoardUnlockIoLock();
    }

    // Dynamically switch timer cadence (16ms active / 50ms idle) when mode flips.
    BOOL nowFast = (g_sbPanelExpanded || sbm_now_us() < g_sbFastUntilUS);
    if (nowFast != g_sbFastCadence && g_sbMenuTimer) {
        g_sbFastCadence = nowFast;
        uint64_t interval = nowFast ? (16ULL * NSEC_PER_MSEC) : (50ULL * NSEC_PER_MSEC);
        dispatch_source_set_timer(g_sbMenuTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval,
                                  4ULL * NSEC_PER_MSEC);
    }
}

void SBoardMenuBuildLocked(uint64_t windowScene, const double bounds[4]) {
    if (!sbm_session_ok()) return;

    if (r_is_objc_ptr(g_sbMenuWin)) {
        r_msg2_main(g_sbMenuWin, "setHidden:", 0, 0, 0, 0);
        g_sbMenuUp = YES;
        sbm_sync_aux_buttons_locked(YES);
        return;
    }

    if (bounds && bounds[2] > 1.0 && bounds[3] > 1.0) {
        g_portW = MIN(bounds[2], bounds[3]);
        g_portH = MAX(bounds[2], bounds[3]);
    }

    uint64_t clsPassWin = r_class("SBFTouchPassThroughWindow");
    uint64_t clsPassView = r_class("SBFTouchPassThroughView");
    g_canFullPassThrough = (r_is_objc_ptr(clsPassWin) && r_is_objc_ptr(clsPassView));

    const char *winClass = r_is_objc_ptr(clsPassWin) ? "SBFTouchPassThroughWindow" : "UIWindow";
    const char *viewClass = r_is_objc_ptr(clsPassView) ? "SBFTouchPassThroughView" : "UIView";

    uint64_t win = sbm_alloc_init_frame(winClass, CGRectMake(0, 0, g_portW, g_portH));
    if (!r_is_objc_ptr(win)) return;

    if (r_is_objc_ptr(windowScene) && r_responds_main(win, "setWindowScene:")) {
        r_msg2_main(win, "setWindowScene:", windowScene, 0, 0, 0);
    }
    double lvl = 10000010.0;
    r_msg2_main_raw(win, "setWindowLevel:", &lvl, sizeof(lvl), NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main(win, "setUserInteractionEnabled:", 1, 0, 0, 0);
    if (r_responds_main(win, "_setIgnoresHitTest:")) {
        r_msg2_main(win, "_setIgnoresHitTest:", 0, 0, 0, 0);
    }
    r_msg2_main(win, "setOpaque:", 0, 0, 0, 0);
    sbm_set_bg_color(win, 0, 0, 0, 0);
    r_msg2_main(win, "setHidden:", 0, 0, 0, 0);

    uint64_t winLayer = r_msg2_main(win, "layer", 0, 0, 0, 0);
    if (r_is_objc_ptr(winLayer) && r_responds_main(winLayer, "setAllowsHitTesting:")) {
        r_msg2_main(winLayer, "setAllowsHitTesting:", 1, 0, 0, 0);
    }

    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
    uint64_t assocKey = r_sel("mdSbMenuWindow");
    if (r_is_objc_ptr(app) && assocKey) {
        r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", app, assocKey, win, 1, 0,0,0,0);
    }

    uint64_t root = sbm_alloc_init_frame(viewClass, CGRectMake(0, 0, g_portW, g_portH));
    if (!r_is_objc_ptr(root)) {
        r_msg2_main(win, "setHidden:", 1, 0, 0, 0);
        sbm_release_main(win);
        return;
    }
    r_msg2_main(root, "setOpaque:", 0, 0, 0, 0);
    sbm_set_bg_color(root, 0, 0, 0, 0);
    r_msg2_main(root, "setUserInteractionEnabled:", 1, 0, 0, 0);
    r_msg2_main(win, "addSubview:", root, 0, 0, 0);

    g_sbEventQueue = sbm_alloc_init("NSMutableArray");
    g_sbMenuWin = win;
    g_sbMenuRoot = root;

    // Determine initial orientation safely on main thread
    dispatch_async(dispatch_get_main_queue(), ^{
        [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
    });
    g_curOrientCode = 1;
    g_rootW = g_portW;
    g_rootH = g_portH;

    double ix = ESPPrefsFloat(@"FloatingMenuBtnX", 18.0f);
    double iy = ESPPrefsFloat(@"FloatingMenuBtnY", 120.0f);
    uint64_t iconBtn = sbm_alloc_init_frame("UIButton", CGRectMake(ix, iy, kSBMenuIconSize, kSBMenuIconSize));
    if (r_is_objc_ptr(iconBtn)) {
        BOOL light = sbm_is_light();
        double ar, ag, ab;
        sbm_current_accent(&ar, &ag, &ab);

        uint64_t il = r_msg2_main(iconBtn, "layer", 0, 0, 0, 0);
        sbm_set_corner(il, kSBMenuIconCorner, YES);
        sbm_set_border(il, 1.25, ar, ag, ab, 0.72);
        sbm_set_shadow(il, 0.36, 10.0, 0.0, 4.0);
        sbm_set_bg_color(iconBtn, light ? 0.96 : 0.10, light ? 0.95 : 0.09, light ? 0.97 : 0.13, 0.72);

        UIBlurEffectStyle bs = light ? UIBlurEffectStyleSystemUltraThinMaterialLight : UIBlurEffectStyleSystemUltraThinMaterialDark;
        uint64_t eff = r_msg2_main(r_class("UIBlurEffect"), "effectWithStyle:", (uint64_t)bs, 0, 0, 0);
        if (r_is_objc_ptr(eff)) {
            uint64_t bAlloc = r_msg2_main(r_class("UIVisualEffectView"), "alloc", 0, 0, 0, 0);
            g_sbIconBlur = r_msg2_main(bAlloc, "initWithEffect:", eff, 0, 0, 0);
            if (r_is_objc_ptr(g_sbIconBlur)) {
                sbm_set_frame(g_sbIconBlur, CGRectMake(0, 0, kSBMenuIconSize, kSBMenuIconSize));
                r_msg2_main(g_sbIconBlur, "setUserInteractionEnabled:", 0, 0, 0, 0);
                r_msg2_main(g_sbIconBlur, "setClipsToBounds:", 1, 0, 0, 0);
                sbm_set_corner(r_msg2_main(g_sbIconBlur, "layer", 0,0,0,0), kSBMenuIconCorner, YES);
                r_msg2_main(iconBtn, "addSubview:", g_sbIconBlur, 0, 0, 0);
            }
        }

        sbm_ensure_logo_image_locked();
        if (r_is_objc_ptr(g_sbLogoImage)) {
            uint64_t iv = sbm_alloc_init_frame("UIImageView", CGRectMake(4, 4, kSBMenuIconSize - 8, kSBMenuIconSize - 8));
            if (r_is_objc_ptr(iv)) {
                r_msg2_main(iv, "setImage:", g_sbLogoImage, 0, 0, 0);
                r_msg2_main(iv, "setUserInteractionEnabled:", 0, 0, 0, 0);
                r_msg2_main(iv, "setClipsToBounds:", 1, 0, 0, 0);
                sbm_set_corner(r_msg2_main(iv, "layer", 0,0,0,0), kSBMenuIconCorner - 3.0, YES);
                r_msg2_main(iconBtn, "addSubview:", iv, 0, 0, 0);
                sbm_release_main(iv);
            }
        }

        r_msg2_main(iconBtn, "setTag:", (uint64_t)kSBTagIconBtn, 0, 0, 0);
        sbm_hook_target(iconBtn, UIControlEventTouchUpInside);
        sbm_attach_pan(iconBtn);
        r_msg2_main(root, "addSubview:", iconBtn, 0, 0, 0);
        g_sbIconBtn = iconBtn;
    }

    // Quick SILENT and HEAD/NECK/BODY aux glass pills
    g_sbSilentBtn = sbm_alloc_init_frame("UIButton", CGRectMake(ix, iy + kSBMenuIconSize + kSBAuxGap, kSBAuxBtnW, kSBAuxBtnH));
    if (r_is_objc_ptr(g_sbSilentBtn)) {
        sbm_set_btn_title(g_sbSilentBtn, "SILENT");
        sbm_set_label_font(r_msg2_main(g_sbSilentBtn, "titleLabel", 0,0,0,0), 10.5, UIFontWeightHeavy);
        sbm_set_corner(r_msg2_main(g_sbSilentBtn, "layer", 0,0,0,0), kSBAuxBtnH * 0.5, YES);
        r_msg2_main(g_sbSilentBtn, "setTag:", (uint64_t)kSBTagSilentBtn, 0, 0, 0);
        sbm_hook_target(g_sbSilentBtn, UIControlEventTouchUpInside);
        r_msg2_main(root, "addSubview:", g_sbSilentBtn, 0, 0, 0);
    }

    g_sbHeadBtn = sbm_alloc_init_frame("UIButton", CGRectMake(ix, iy + kSBMenuIconSize + kSBAuxGap * 2 + kSBAuxBtnH, kSBAuxBtnW, kSBAuxBtnH));
    if (r_is_objc_ptr(g_sbHeadBtn)) {
        sbm_set_btn_title(g_sbHeadBtn, "HEAD");
        sbm_set_label_font(r_msg2_main(g_sbHeadBtn, "titleLabel", 0,0,0,0), 10.5, UIFontWeightHeavy);
        sbm_set_corner(r_msg2_main(g_sbHeadBtn, "layer", 0,0,0,0), kSBAuxBtnH * 0.5, YES);
        r_msg2_main(g_sbHeadBtn, "setTag:", (uint64_t)kSBTagHeadBtn, 0, 0, 0);
        sbm_hook_target(g_sbHeadBtn, UIControlEventTouchUpInside);
        r_msg2_main(root, "addSubview:", g_sbHeadBtn, 0, 0, 0);
    }

    g_sbMenuUp = YES;
    g_sbPanelExpanded = NO;
    sbm_sync_window_interface_style_locked(sbm_is_light());
    sbm_apply_orientation_locked(sbm_desired_orient_code(), YES);
    sbm_sync_aux_buttons_locked(YES);

    BOOL hideCap = ESPPrefsStreamerEnabled();
    SBoardMenuSyncCaptureHiddenLocked(hideCap);
    g_appliedCaptureHidden = hideCap ? 1 : 0;

    NSLog(@"[SBMenu] Native UIKit menu live in SpringBoard (win=0x%llx pt=%d)",
          (unsigned long long)g_sbMenuWin, (int)g_canFullPassThrough);
}

void SBoardMenuSyncCaptureHiddenLocked(BOOL hide) {
    if (!r_is_objc_ptr(g_sbMenuWin) || !sbm_session_ok()) return;
    uint64_t layer = r_msg2_main(g_sbMenuWin, "layer", 0, 0, 0, 0);
    if (r_is_objc_ptr(layer)) {
        SBoardSetLayerCaptureHiddenLocked(layer, hide);
    }
    g_appliedCaptureHidden = hide ? 1 : 0;
}

void SBoardMenuForgetLocalState(void) {
    const BOOL canRemote = sbm_session_ok();
    if (canRemote) {
        if (r_is_objc_ptr(g_sbCountInv)) r_msg2(g_sbCountInv, "release", 0,0,0,0);
        if (g_sbCountRetBuf) r_dlsym_call(R_TIMEOUT, "free", g_sbCountRetBuf, 0,0,0,0,0,0,0);
        sbm_release_main(g_sbIconBtn);
        sbm_release_main(g_sbIconBlur);
        sbm_release_main(g_sbSilentBtn);
        sbm_release_main(g_sbHeadBtn);
        sbm_release_main(g_sbLogoImage);
        sbm_release_main(g_sbPanelShadowWrap);
        sbm_release_main(g_sbPanelView);
        sbm_release_main(g_sbPanelBlur);
        sbm_release_main(g_sbPanelHeader);
        sbm_release_main(g_sbHeaderTitle);
        sbm_release_main(g_sbHeaderBadge);
        sbm_release_main(g_sbCloseBtn);
        sbm_release_main(g_sbSidebar);
        for (int i = 0; i < SBMenuTabCount; i++) {
            sbm_release_main(g_sbTabBtns[i]);
            g_sbTabBtns[i] = 0;
        }
        sbm_release_main(g_sbScrollContent);
        sbm_release_main(g_sbScrollView);
        sbm_release_main(g_sbMenuRoot);
        sbm_release_main(g_sbEventQueue);
        sbm_release_main(g_sbMenuWin);
        for (int i = 0; i < g_bindingCount; i++) {
            sbm_release_main(g_bindings[i].control);
            sbm_release_main(g_bindings[i].valueLbl);
            sbm_release_main(g_bindings[i].preview);
        }
    }
    memset(g_bindings, 0, sizeof(g_bindings));
    g_bindingCount = 0;
    g_sbCountInv = 0;
    g_sbCountRetBuf = 0;
    g_sbPerformMainSel = 0;
    g_sbInvokeSel = 0;
    g_sbMenuWin = 0;
    g_sbMenuRoot = 0;
    g_sbEventQueue = 0;
    g_sbIconBtn = 0;
    g_sbIconBlur = 0;
    g_sbSilentBtn = 0;
    g_sbHeadBtn = 0;
    g_sbLogoImage = 0;
    g_sbPanelShadowWrap = 0;
    g_sbPanelView = 0;
    g_sbPanelBlur = 0;
    g_sbPanelHeader = 0;
    g_sbHeaderTitle = 0;
    g_sbHeaderBadge = 0;
    g_sbCloseBtn = 0;
    g_sbSidebar = 0;
    for (int i = 0; i < SBMenuTabCount; i++) g_sbTabBtns[i] = 0;
    g_sbScrollView = 0;
    g_sbScrollContent = 0;
    g_sbPanelBuilt = NO;
    g_sbPanelExpanded = NO;
    g_sbMenuUp = NO;
    g_appliedCaptureHidden = -1;
}

void SBoardMenuTeardownLocked(void) {
    if (sbm_session_ok() && r_is_objc_ptr(g_sbMenuWin)) {
        r_msg2_main(g_sbMenuWin, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(g_sbMenuWin, "setUserInteractionEnabled:", 0, 0, 0, 0);
        if (r_responds_main(g_sbMenuWin, "setWindowScene:")) {
            r_msg2_main(g_sbMenuWin, "setWindowScene:", 0, 0, 0, 0);
        }
        uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
        uint64_t assocKey = r_sel("mdSbMenuWindow");
        if (r_is_objc_ptr(app) && assocKey) {
            r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", app, assocKey, 0, 1, 0,0,0,0);
        }
    }
    SBoardMenuForgetLocalState();
}

void SBoardMenuStartLoop(void) {
    pthread_mutex_lock(&g_sbMenuStateLock);
    if (!g_sbMenuQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        g_sbMenuQueue = dispatch_queue_create("com.md.sb.menu", attr);
    }
    if (g_sbMenuLoopRunning && g_sbMenuTimer) {
        pthread_mutex_unlock(&g_sbMenuStateLock);
        return;
    }
    g_sbMenuLoopRunning = YES;
    g_sbFastCadence = NO;
    if (g_sbMenuTimer) {
        dispatch_source_cancel(g_sbMenuTimer);
        g_sbMenuTimer = nil;
    }
    g_sbMenuTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_sbMenuQueue);
    if (g_sbMenuTimer) {
        uint64_t interval = 50ULL * NSEC_PER_MSEC;
        dispatch_source_set_timer(g_sbMenuTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval,
                                  4ULL * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(g_sbMenuTimer, ^{
            sbm_poll_step();
        });
        dispatch_resume(g_sbMenuTimer);
    }
    pthread_mutex_unlock(&g_sbMenuStateLock);
}

void SBoardMenuStopLoop(void) {
    pthread_mutex_lock(&g_sbMenuStateLock);
    g_sbMenuLoopRunning = NO;
    if (g_sbMenuTimer) {
        dispatch_source_cancel(g_sbMenuTimer);
        g_sbMenuTimer = nil;
    }
    pthread_mutex_unlock(&g_sbMenuStateLock);
}

BOOL SBoardMenuIsUp(void) {
    return g_sbMenuUp;
}
