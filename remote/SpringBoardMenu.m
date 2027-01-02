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
#import "../esp/esp/CosmeticMod.h"
#import "../app/sources/MDTheme.h"

extern void ESPSyncFromPrefs(void);

#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

// Provided by SpringBoardOverlay.m so all SpringBoard RemoteCall traffic
// remains serialized under the exact same transport lock and capture-hide logic.
extern BOOL SBoardTryIoLock(void);
extern void SBoardUnlockIoLock(void);
extern void SBoardSetLayerCaptureHiddenLocked(uint64_t layer, BOOL hide);
extern void SBoardKickWinDeadmanLocked(BOOL enable);

static const CGFloat kSBMenuIconSize = 56.0f;
static const CGFloat kSBMenuIconCorner = 14.0f;
static const CGFloat kSBPanelMaxW = 544.0f;
static const CGFloat kSBPanelMaxH = 322.0f;
static const CGFloat kSBHeaderH = 50.0f;
static const CGFloat kSBSidebarW = 112.0f;

typedef NS_ENUM(NSInteger, SBMenuTab) {
    SBMenuTabESP = 0,
    SBMenuTabAim = 1,
    SBMenuTabSkin = 2,
    SBMenuTabSetting = 3,
    SBMenuTabCount = 4
};

enum {
    kSBTagIconBtn      = 1001,
    kSBTagPanelHeader  = 1010,
    kSBTagCloseBtn     = 1011,
    kSBTagCollapseBtn  = 1012,
    kSBTagSkinCaptureBtn = 1020,
    kSBTagSkinPasteBtn   = 1021,
    kSBTagSkinApplyBtn   = 1022,
    kSBTagSkinRestoreBtn = 1023,
    kSBTagSkinScanBtn    = 1024,
    kSBTagSkinPrevBtn    = 1025,
    kSBTagSkinNextBtn    = 1026,
    kSBTagTabBase      = 1100, // +0..3
    kSBTagSwitchBase   = 2000, // +idx
    kSBTagSliderBase   = 3000, // +idx
    kSBTagSegBase      = 4000, // +idx
    kSBTagSkinItemBase = 5000, // +0..11
};

typedef enum {
    SBRowSwitch = 0,
    SBRowSlider = 1,
    SBRowSegment = 2,
    SBRowButton = 3
} SBRowKind;

typedef struct {
    SBRowKind kind;
    uint8_t tab;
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
} SBControlBinding;

typedef struct {
    BOOL dragging;
} SBMFastPan;

#define SB_MAX_BINDINGS 64

// Remote object handles inside SpringBoard (owned while menu session is alive).
static uint64_t g_sbMenuWin = 0;
static uint64_t g_sbMenuRoot = 0;
static uint64_t g_sbEventQueue = 0;
static uint64_t g_sbApp = 0;
static uint64_t g_sbWindowScene = 0;

static uint64_t g_sbIconBtn = 0;
static uint64_t g_sbIconBlur = 0;
static uint64_t g_sbLogoImage = 0;

static uint64_t g_sbPanelShadowWrap = 0;
static uint64_t g_sbPanelView = 0;
static uint64_t g_sbPanelBlur = 0;
static uint64_t g_sbPanelHeader = 0;
static uint64_t g_sbHeaderGrip = 0;
static uint64_t g_sbHeaderTitle = 0;
static uint64_t g_sbCloseBtn = 0;
static uint64_t g_sbSidebar = 0;
static uint64_t g_sbTabBtns[SBMenuTabCount] = { 0, 0, 0, 0 };
static uint64_t g_sbIconPanObj = 0;
static uint64_t g_sbHeaderPanObj = 0;
static uint64_t g_sbSidebarPanObj = 0;

// Per-tab cached scroll containers (pre-built incrementally while idle, switched via setHidden:).
static uint64_t g_sbTabScrolls[SBMenuTabCount] = { 0, 0, 0, 0 };
static uint64_t g_sbTabContents[SBMenuTabCount] = { 0, 0, 0, 0 };
static BOOL     g_sbTabBuilt[SBMenuTabCount] = { NO, NO, NO, NO };
static uint64_t g_sbActiveBuildContent = 0;
static uint64_t g_sbSkinStatusLbl = 0;
static uint64_t g_sbSkinSummaryLbl = 0;
static uint32_t g_sbSkinSyncedRev = 0;

// Session style caches (eliminate repeated UIColor/UIFont/"continuous" RPCs).
#define SBM_FONT_CACHE_MAX 12
typedef struct {
    double size;
    double weight;
    uint64_t font;
} SBMFontCacheEntry;

typedef struct {
    BOOL valid;
    BOOL light;
    double ar, ag, ab;
    uint64_t accentColor;
    uint64_t cardBgColor;
    uint64_t cardBorderCG;
    uint64_t textColor;
    uint64_t actionBgColor;
    uint64_t actionBorderCG;
    uint64_t actionTextColor;
    uint64_t segTintColor;
    uint64_t tabSelBgColor;
    uint64_t tabSelBorderCG;
    uint64_t tabSelTextColor;
    uint64_t tabUnselTextColor;
    uint64_t clearColor;
    // Retained owners for CGColor pointers above
    uint64_t cardBorderOwner;
    uint64_t actionBorderOwner;
    uint64_t tabSelBorderOwner;
} SBMThemeCache;

static uint64_t g_sbContinuousStr = 0;
static int      g_sbHasCornerCurve = -1; // -1=unknown, 0=no, 1=yes
static SBMFontCacheEntry g_fontCache[SBM_FONT_CACHE_MAX];
static int      g_fontCacheCount = 0;
static SBMThemeCache g_themeCache = { 0 };
static int      g_styledActiveTab = -2; // -2=uninitialized, -1=none, 0..2=tab index

// Cached selector & state for zero-contention idle queue polling.
static uint64_t g_sbCountSel = 0;
static int      g_sbHasFrontOrient = -1;
static int      g_sbHasActiveOrient = -1;
static int      g_sbHasSceneOrient = -1;
static uint64_t g_sbNextPrebuildUS = 0;
static SBMFastPan g_iconPan = { 0 };
static SBMFastPan g_headerPan = { 0 };
static BOOL g_loggedPanOnce = NO;
static BOOL g_loggedPanelPanOnce = NO;

static NSInteger g_sbSkinPage = 0;
static NSInteger g_sbSkinLastCatalogCount = -1;
static NSArray<NSDictionary *> *g_sbSkinPageItems = nil;
static const NSInteger kSBSkinPageSize = 12;
static const NSInteger kSBSkinCatSlots[] = { 0, 12, 3, 4, 5, 11, 1, 8, 13 };

static SBControlBinding g_bindings[SB_MAX_BINDINGS];
static int g_bindingCount = 0;

static pthread_mutex_t g_sbMenuStateLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL g_sbMenuUp = NO;
static BOOL g_sbPanelBuilt = NO;
static BOOL g_sbPanelExpanded = NO;
static SBMenuTab g_activeTab = SBMenuTabESP;
static int g_appliedCaptureHidden = -1;
static int g_appliedMenuVisible = -1;
static double g_portW = 390.0;
static double g_portH = 844.0;
static double g_rootW = 390.0;
static double g_rootH = 844.0;
static int g_curOrientCode = 1; // 1=Portrait, 2=UpsideDown, 3=LandRight (+90), 4=LandLeft (-90)
static BOOL g_canFullPassThrough = NO;
static CGPoint g_iconCenter = { 46.0, 148.0 };
static CGPoint g_panelCenter = { 422.0, 195.0 };
static CGSize  g_panelSize = { 544.0, 322.0 };
static double  g_panelScale = 1.0;

// Local FrontBoard orientation observer (works even when Mindze is Portrait-locked/backgrounded).
static _Atomic int g_fbsOrient = 0;
static _Atomic int g_fbsHasCallback = 0;
static id g_fbsObserver = nil;
static uint64_t g_nextSbOrientPollUS = 0;

static dispatch_queue_t g_sbMenuQueue = nil;
static dispatch_source_t g_sbMenuTimer = nil;
static BOOL g_sbMenuLoopRunning = NO;
static int  g_sbCadenceTier = 0; // 0=idle(100ms), 1=open(35ms), 2=drag(14ms)
static uint64_t g_sbFastUntilUS = 0;
static uint64_t g_sbMenuDeadmanInv = 0;
static uint64_t g_sbMenuDeadmanArgBuf = 0;
static uint64_t g_sbMenuDeadmanModes = 0;
static uint64_t g_sbMenuDeadmanCancelInv = 0;
static uint64_t g_sbMenuDeadmanArmInv = 0;
static uint64_t g_nextMenuDeadmanUS = 0;
static uint64_t g_lastMenuDeadmanUS = 0;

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

static uint64_t sbm_build_retained_inv(uint64_t target, const char *selName,
                                       const void *a0, size_t s0,
                                       const void *a1, size_t s1,
                                       const void *a2, size_t s2,
                                       const void *a3, size_t s3) {
    if (!r_is_objc_ptr(target) || !selName) return 0;
    uint64_t sel = r_sel(selName);
    if (!sel) return 0;
    uint64_t sig = r_msg2(target, "methodSignatureForSelector:", sel, 0, 0, 0);
    uint64_t invCls = r_class("NSInvocation");
    if (!r_is_objc_ptr(sig) || !r_is_objc_ptr(invCls)) return 0;
    uint64_t inv = r_msg2(invCls, "invocationWithMethodSignature:", sig, 0, 0, 0);
    if (!r_is_objc_ptr(inv)) return 0;
    inv = sbm_retain(inv);
    r_msg2(inv, "setTarget:", target, 0, 0, 0);
    r_msg2(inv, "setSelector:", sel, 0, 0, 0);
    const void *ptrs[4] = { a0, a1, a2, a3 };
    const size_t sizes[4] = { s0, s1, s2, s3 };
    uint64_t tmpBuf = r_dlsym_call(R_TIMEOUT, "malloc", 16, 0, 0, 0, 0, 0, 0, 0);
    if (!tmpBuf) {
        sbm_release_main(inv);
        return 0;
    }
    BOOL ok = YES;
    for (int i = 0; i < 4; i++) {
        if (!ptrs[i] || sizes[i] == 0) continue;
        if (!remote_write(tmpBuf, ptrs[i], sizes[i])) { ok = NO; break; }
        r_msg2(inv, "setArgument:atIndex:", tmpBuf, (uint64_t)(i + 2), 0, 0);
    }
    r_dlsym_call(R_TIMEOUT, "free", tmpBuf, 0, 0, 0, 0, 0, 0, 0);
    if (!ok) {
        sbm_release_main(inv);
        return 0;
    }
    r_msg2(inv, "retainArguments", 0, 0, 0, 0);
    return inv;
}

// Schedules/resets a 15.0s runloop deadman timer inside SpringBoard that invokes
// [g_sbMenuWin setHidden:YES] if the host app dies without teardown.
// Steady-state kicks dispatch two pre-built retained NSInvocations asynchronously
// (waitUntilDone:NO) so g_sbIoLock never stalls on SpringBoard's main RunLoop.
static void sbm_arm_deadman_locked(BOOL enable) {
    if (!sbm_session_ok()) return;
    uint64_t nsobjCls = r_class("NSObject");
    uint64_t invokeSel = r_sel("invoke");
    uint64_t performMainSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    if (!r_is_objc_ptr(nsobjCls) || !invokeSel || !performMainSel) return;

    if (!enable || !r_is_objc_ptr(g_sbMenuWin)) {
        if (r_is_objc_ptr(g_sbMenuDeadmanCancelInv)) {
            r_msg(g_sbMenuDeadmanCancelInv, performMainSel, invokeSel, 0, 0, 0);
        } else if (r_is_objc_ptr(g_sbMenuDeadmanInv)) {
            r_msg2_main_async(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                              g_sbMenuDeadmanInv, invokeSel, 0, 0);
        }
        g_nextMenuDeadmanUS = 0;
        g_lastMenuDeadmanUS = 0;
        return;
    }

    if (!r_is_objc_ptr(g_sbMenuDeadmanInv)) {
        uint64_t hideSel = r_sel("setHidden:");
        uint64_t sig = hideSel ? r_msg2(g_sbMenuWin, "methodSignatureForSelector:", hideSel, 0, 0, 0) : 0;
        uint64_t invCls = r_class("NSInvocation");
        uint64_t inv = (r_is_objc_ptr(sig) && r_is_objc_ptr(invCls))
                       ? r_msg2(invCls, "invocationWithMethodSignature:", sig, 0, 0, 0) : 0;
        if (r_is_objc_ptr(inv)) {
            uint64_t argBuf = r_dlsym_call(R_TIMEOUT, "malloc", 8, 0, 0, 0, 0, 0, 0, 0);
            if (argBuf) {
                r_dlsym_call(R_TIMEOUT, "memset", argBuf, 1, 1, 0, 0, 0, 0, 0);
                inv = sbm_retain(inv);
                r_msg2(inv, "setTarget:", g_sbMenuWin, 0, 0, 0);
                r_msg2(inv, "setSelector:", hideSel, 0, 0, 0);
                r_msg2(inv, "setArgument:atIndex:", argBuf, 2, 0, 0);
                r_msg2(inv, "retainArguments", 0, 0, 0, 0);
                g_sbMenuDeadmanArgBuf = argBuf;
                g_sbMenuDeadmanInv = inv;
                uint64_t dmKey = r_sel("mdSbMenuDeadman");
                if (dmKey) {
                    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                                 g_sbMenuWin, dmKey, inv, 1, 0, 0, 0, 0);
                }
            }
        }
    }

    if (!r_is_objc_ptr(g_sbMenuDeadmanModes)) {
        uint64_t modeStr = r_nsstr_retained("kCFRunLoopCommonModes");
        uint64_t clsArr = r_class("NSArray");
        if (r_is_objc_ptr(modeStr) && r_is_objc_ptr(clsArr)) {
            uint64_t arr = r_msg2_main(clsArr, "arrayWithObject:", modeStr, 0, 0, 0);
            if (r_is_objc_ptr(arr)) {
                g_sbMenuDeadmanModes = sbm_retain(arr);
            }
        }
        if (r_is_objc_ptr(modeStr)) sbm_release_main(modeStr);
    }

    if (r_is_objc_ptr(g_sbMenuDeadmanInv) && r_is_objc_ptr(g_sbMenuDeadmanModes)) {
        if (!r_is_objc_ptr(g_sbMenuDeadmanCancelInv)) {
            uint64_t nilObj = 0;
            g_sbMenuDeadmanCancelInv = sbm_build_retained_inv(
                nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                &g_sbMenuDeadmanInv, sizeof(g_sbMenuDeadmanInv),
                &invokeSel, sizeof(invokeSel),
                &nilObj, sizeof(nilObj),
                NULL, 0);
        }
        if (!r_is_objc_ptr(g_sbMenuDeadmanArmInv)) {
            double delay = 15.0;
            uint64_t nilObj = 0;
            g_sbMenuDeadmanArmInv = sbm_build_retained_inv(
                g_sbMenuDeadmanInv, "performSelector:withObject:afterDelay:inModes:",
                &invokeSel, sizeof(invokeSel),
                &nilObj, sizeof(nilObj),
                &delay, sizeof(delay),
                &g_sbMenuDeadmanModes, sizeof(g_sbMenuDeadmanModes));
        }
        if (r_is_objc_ptr(g_sbMenuDeadmanCancelInv) && r_is_objc_ptr(g_sbMenuDeadmanArmInv)) {
            r_msg(g_sbMenuDeadmanCancelInv, performMainSel, invokeSel, 0, 0, 0);
            r_msg(g_sbMenuDeadmanArmInv, performMainSel, invokeSel, 0, 0, 0);
        } else {
            double delay = 15.0;
            uint64_t nilObj = 0;
            r_msg2_main_async(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                              g_sbMenuDeadmanInv, invokeSel, 0, 0);
            r_msg2_main_raw(g_sbMenuDeadmanInv,
                            "performSelector:withObject:afterDelay:inModes:",
                            &invokeSel, sizeof(invokeSel),
                            &nilObj, sizeof(nilObj),
                            &delay, sizeof(delay),
                            &g_sbMenuDeadmanModes, sizeof(g_sbMenuDeadmanModes));
        }
        const uint64_t nowUS = sbm_now_us();
        if (g_lastMenuDeadmanUS != 0 && (nowUS - g_lastMenuDeadmanUS) > 14000000ULL) {
            g_appliedMenuVisible = -1;
        }
        g_lastMenuDeadmanUS = nowUS;
        g_nextMenuDeadmanUS = nowUS + 6000000ULL;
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

static void sbm_set_bg_color_obj(uint64_t view, uint64_t colorObj) {
    if (!r_is_objc_ptr(view) || !r_is_objc_ptr(colorObj)) return;
    r_msg2_main(view, "setBackgroundColor:", colorObj, 0, 0, 0);
}

static void sbm_set_bg_color(uint64_t view, double r, double g, double b, double a) {
    if (!r_is_objc_ptr(view)) return;
    uint64_t c = sbm_color_alloc(r, g, b, a);
    if (r_is_objc_ptr(c)) {
        r_msg2_main(view, "setBackgroundColor:", c, 0, 0, 0);
        sbm_release_main(c);
    }
}

static void sbm_set_border_cg(uint64_t layer, double width, uint64_t cgColor) {
    if (!r_is_objc_ptr(layer)) return;
    r_msg2_main_raw(layer, "setBorderWidth:", &width, sizeof(width), NULL, 0, NULL, 0, NULL, 0);
    if (cgColor) {
        r_msg2_main(layer, "setBorderColor:", cgColor, 0, 0, 0);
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
    if (continuous) {
        if (g_sbHasCornerCurve < 0) {
            g_sbHasCornerCurve = r_responds_main(layer, "setCornerCurve:") ? 1 : 0;
        }
        if (g_sbHasCornerCurve == 1) {
            if (!r_is_objc_ptr(g_sbContinuousStr)) {
                g_sbContinuousStr = r_nsstr_retained("continuous");
            }
            if (r_is_objc_ptr(g_sbContinuousStr)) {
                r_msg2_main(layer, "setCornerCurve:", g_sbContinuousStr, 0, 0, 0);
            }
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

static void sbm_set_center_direct(uint64_t view, CGPoint p) {
    if (!r_is_objc_ptr(view)) return;
    double pt[2] = { p.x, p.y };
    r_msg2_main_raw(view, "setCenter:", pt, sizeof(pt), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_set_icon_center_fast(CGPoint p) {
    g_iconCenter = p;
    sbm_set_center_direct(g_sbIconBtn, p);
}

static void sbm_set_panel_center_fast(CGPoint p) {
    g_panelCenter = p;
    sbm_set_center_direct(g_sbPanelShadowWrap, p);
}

static void sbm_set_transform(uint64_t view, double sx, double sy, double angle) {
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

static uint64_t sbm_cached_font(double size, double weight) {
    for (int i = 0; i < g_fontCacheCount; i++) {
        if (fabs(g_fontCache[i].size - size) < 0.01 &&
            fabs(g_fontCache[i].weight - weight) < 0.001 &&
            r_is_objc_ptr(g_fontCache[i].font)) {
            return g_fontCache[i].font;
        }
    }
    uint64_t clsFont = r_class("UIFont");
    if (!r_is_objc_ptr(clsFont)) return 0;
    uint64_t font = r_msg2_main_raw(clsFont, "systemFontOfSize:weight:",
                                    &size, sizeof(size), &weight, sizeof(weight),
                                    NULL, 0, NULL, 0);
    if (r_is_objc_ptr(font) && g_fontCacheCount < SBM_FONT_CACHE_MAX) {
        uint64_t retained = sbm_retain(font);
        g_fontCache[g_fontCacheCount].size = size;
        g_fontCache[g_fontCacheCount].weight = weight;
        g_fontCache[g_fontCacheCount].font = retained;
        g_fontCacheCount++;
        return retained;
    }
    return font;
}

static void sbm_set_label_font(uint64_t lbl, double size, double weight) {
    if (!r_is_objc_ptr(lbl)) return;
    uint64_t font = sbm_cached_font(size, weight);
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

static void sbm_set_label_color_obj(uint64_t lbl, uint64_t colorObj) {
    if (!r_is_objc_ptr(lbl) || !r_is_objc_ptr(colorObj)) return;
    r_msg2_main(lbl, "setTextColor:", colorObj, 0, 0, 0);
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

static void sbm_set_btn_title_color_obj(uint64_t btn, uint64_t colorObj) {
    if (!r_is_objc_ptr(btn) || !r_is_objc_ptr(colorObj)) return;
    r_msg2_main(btn, "setTitleColor:forState:", colorObj, 0, 0, 0);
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
    if (AppSettingsObjectForKey(@"AppLanguage") != nil) {
        return ESPPrefsBool(@"AppLanguage", NO);
    }
    return ((int)llroundf(ESPPrefsFloat(@"AppLanguageMode", 0.0f)) == 1);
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

static void sbm_release_theme_cache_locked(BOOL allowRemote) {
    if (allowRemote && sbm_session_ok()) {
        sbm_release_main(g_themeCache.accentColor);
        sbm_release_main(g_themeCache.cardBgColor);
        sbm_release_main(g_themeCache.textColor);
        sbm_release_main(g_themeCache.actionBgColor);
        sbm_release_main(g_themeCache.actionTextColor);
        sbm_release_main(g_themeCache.segTintColor);
        sbm_release_main(g_themeCache.tabSelBgColor);
        sbm_release_main(g_themeCache.tabSelTextColor);
        sbm_release_main(g_themeCache.tabUnselTextColor);
        sbm_release_main(g_themeCache.clearColor);
        sbm_release_main(g_themeCache.cardBorderOwner);
        sbm_release_main(g_themeCache.actionBorderOwner);
        sbm_release_main(g_themeCache.tabSelBorderOwner);
    }
    memset(&g_themeCache, 0, sizeof(g_themeCache));
}

static void sbm_clear_style_caches_locked(BOOL allowRemote) {
    const BOOL canRemote = allowRemote && sbm_session_ok();
    sbm_release_theme_cache_locked(canRemote);
    if (canRemote) {
        if (r_is_objc_ptr(g_sbContinuousStr)) {
            r_msg2(g_sbContinuousStr, "release", 0, 0, 0, 0);
        }
        for (int i = 0; i < g_fontCacheCount; i++) {
            sbm_release_main(g_fontCache[i].font);
        }
    }
    g_sbContinuousStr = 0;
    g_sbHasCornerCurve = -1;
    memset(g_fontCache, 0, sizeof(g_fontCache));
    g_fontCacheCount = 0;
    g_styledActiveTab = -2;
}

static const SBMThemeCache *sbm_theme_cache_sync_locked(void) {
    BOOL light = sbm_is_light();
    double ar, ag, ab;
    sbm_current_accent(&ar, &ag, &ab);
    if (g_themeCache.valid &&
        g_themeCache.light == light &&
        fabs(g_themeCache.ar - ar) < 0.002 &&
        fabs(g_themeCache.ag - ag) < 0.002 &&
        fabs(g_themeCache.ab - ab) < 0.002) {
        return &g_themeCache;
    }

    sbm_release_theme_cache_locked(YES);
    g_themeCache.light = light;
    g_themeCache.ar = ar;
    g_themeCache.ag = ag;
    g_themeCache.ab = ab;

    g_themeCache.accentColor = sbm_color_alloc(ar, ag, ab, 1.0);
    g_themeCache.cardBgColor = sbm_color_alloc(
        light ? 1.0 : 0.14, light ? 0.98 : 0.12, light ? 0.99 : 0.17, light ? 0.72 : 0.65);
    g_themeCache.cardBorderOwner = sbm_color_alloc(
        light ? 0.84 : 1.0, light ? 0.78 : 1.0, light ? 0.82 : 1.0, light ? 0.55 : 0.12);
    g_themeCache.cardBorderCG = r_is_objc_ptr(g_themeCache.cardBorderOwner)
        ? r_msg2_main(g_themeCache.cardBorderOwner, "CGColor", 0, 0, 0, 0) : 0;

    g_themeCache.textColor = sbm_color_alloc(
        light ? 0.09 : 0.96, light ? 0.08 : 0.94, light ? 0.10 : 0.96, 1.0);
    g_themeCache.actionBgColor = sbm_color_alloc(ar, ag, ab, 0.22);
    g_themeCache.actionBorderOwner = sbm_color_alloc(ar, ag, ab, 0.55);
    g_themeCache.actionBorderCG = r_is_objc_ptr(g_themeCache.actionBorderOwner)
        ? r_msg2_main(g_themeCache.actionBorderOwner, "CGColor", 0, 0, 0, 0) : 0;
    g_themeCache.actionTextColor = sbm_color_alloc(
        light ? 0.12 : 0.96, light ? 0.10 : 0.95, light ? 0.14 : 0.98, 1.0);

    g_themeCache.segTintColor = sbm_color_alloc(ar, ag, ab, 0.88);
    g_themeCache.tabSelBgColor = sbm_color_alloc(ar, ag, ab, 0.24);
    g_themeCache.tabSelBorderOwner = sbm_color_alloc(ar, ag, ab, 0.65);
    g_themeCache.tabSelBorderCG = r_is_objc_ptr(g_themeCache.tabSelBorderOwner)
        ? r_msg2_main(g_themeCache.tabSelBorderOwner, "CGColor", 0, 0, 0, 0) : 0;
    g_themeCache.tabSelTextColor = sbm_color_alloc(
        light ? 0.08 : 0.98, light ? 0.07 : 0.97, light ? 0.10 : 0.99, 1.0);
    g_themeCache.tabUnselTextColor = sbm_color_alloc(
        light ? 0.35 : 0.72, light ? 0.32 : 0.68, light ? 0.38 : 0.74, 1.0);
    g_themeCache.clearColor = sbm_color_alloc(0.0, 0.0, 0.0, 0.0);
    g_themeCache.valid = YES;
    return &g_themeCache;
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
    bool wrote = remote_write(buf, png.bytes, png.length);
    if (!wrote) {
        remote_invalidate_shmem_range(buf, png.length);
        wrote = remote_write(buf, png.bytes, png.length);
    }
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

static uint64_t sbm_fast_queue_count_locked(void) {
    if (!r_is_objc_ptr(g_sbEventQueue) || !sbm_session_ok()) return 0;
    if (!g_sbCountSel) {
        g_sbCountSel = r_sel("count");
    }
    if (g_sbCountSel) {
        return r_msg(g_sbEventQueue, g_sbCountSel, 0, 0, 0, 0);
    }
    return 0;
}

static void sbm_start_orient_observer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_block_t setupBlock = ^{
            dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_LAZY);
            Class cls = NSClassFromString(@"FBSOrientationObserver");
            if (!cls) return;
            id obs = [[cls alloc] init];
            if (!obs) return;
            g_fbsObserver = obs;

            SEL actSel = NSSelectorFromString(@"activeInterfaceOrientation");
            if ([obs respondsToSelector:actSel]) {
                NSInteger o = ((NSInteger (*)(id, SEL))objc_msgSend)(obs, actSel);
                if (o >= 1 && o <= 4) {
                    atomic_store(&g_fbsOrient, (int)o);
                }
            }
            SEL actCompSel = NSSelectorFromString(@"activeInterfaceOrientationWithCompletion:");
            if ([obs respondsToSelector:actCompSel]) {
                void (^comp)(NSInteger) = ^(NSInteger o) {
                    if (o >= 1 && o <= 4) {
                        atomic_store(&g_fbsOrient, (int)o);
                        atomic_store(&g_fbsHasCallback, 1);
                    }
                };
                ((void (*)(id, SEL, id))objc_msgSend)(obs, actCompSel, [comp copy]);
            }
            SEL setHSel = NSSelectorFromString(@"setHandler:");
            if ([obs respondsToSelector:setHSel]) {
                void (^handler)(id) = ^(id update) {
                    if (!update) return;
                    SEL oSel = NSSelectorFromString(@"orientation");
                    if ([update respondsToSelector:oSel]) {
                        NSInteger o = ((NSInteger (*)(id, SEL))objc_msgSend)(update, oSel);
                        if (o >= 1 && o <= 4) {
                            atomic_store(&g_fbsOrient, (int)o);
                            atomic_store(&g_fbsHasCallback, 1);
                        }
                    }
                };
                ((void (*)(id, SEL, id))objc_msgSend)(obs, setHSel, [handler copy]);
            }
        };
        if ([NSThread isMainThread]) {
            setupBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), setupBlock);
        }
    });
}

static int sbm_query_sb_orient_locked(BOOL forceQuery) {
    if (!sbm_session_ok() || !r_is_objc_ptr(g_sbApp)) return 0;
    uint64_t now = sbm_now_us();
    if (!forceQuery && now < g_nextSbOrientPollUS) return 0;
    g_nextSbOrientPollUS = now + (g_sbPanelExpanded ? 2500000ULL : 15000000ULL);

    if (g_sbHasFrontOrient < 0) {
        g_sbHasFrontOrient = r_responds_main(g_sbApp, "_frontMostAppOrientation") ? 1 : 0;
        if (g_sbHasFrontOrient == 0 && g_sbHasActiveOrient < 0) {
            g_sbHasActiveOrient = r_responds_main(g_sbApp, "activeInterfaceOrientation") ? 1 : 0;
        }
    }

    int sbO = 0;
    if (g_sbHasFrontOrient == 1) {
        int64_t val = (int64_t)r_msg2_main(g_sbApp, "_frontMostAppOrientation", 0, 0, 0, 0);
        if (val >= 1 && val <= 4) sbO = (int)val;
    } else if (g_sbHasActiveOrient == 1) {
        int64_t val = (int64_t)r_msg2_main(g_sbApp, "activeInterfaceOrientation", 0, 0, 0, 0);
        if (val >= 1 && val <= 4) sbO = (int)val;
    }

    if ((sbO == 0 || sbO == 1) && r_is_objc_ptr(g_sbWindowScene)) {
        if (g_sbHasSceneOrient < 0) {
            g_sbHasSceneOrient = r_responds_main(g_sbWindowScene, "interfaceOrientation") ? 1 : 0;
        }
        if (g_sbHasSceneOrient == 1) {
            int64_t sval = (int64_t)r_msg2_main(g_sbWindowScene, "interfaceOrientation", 0, 0, 0, 0);
            if (sval == 3 || sval == 4) sbO = (int)sval;
            else if (sbO == 0 && (sval >= 1 && sval <= 4)) sbO = (int)sval;
        }
    }
    return sbO;
}

static int sbm_desired_orient_code_locked(BOOL forceQuery) {
    // Always stay landscape: LandscapeLeft (4, -90deg) if actively detected, else LandscapeRight (3, +90deg).
    int fbs = atomic_load(&g_fbsOrient);
    if (atomic_load(&g_fbsHasCallback) && (fbs == 3 || fbs == 4)) {
        return fbs;
    }

    if (!forceQuery) {
        UIDeviceOrientation dev = [UIDevice currentDevice].orientation;
        if (dev == UIDeviceOrientationLandscapeRight) return 4; // Interface LandscapeLeft  (-M_PI_2)
        if (dev == UIDeviceOrientationLandscapeLeft)  return 3; // Interface LandscapeRight (+M_PI_2)
    }

    int sbO = sbm_query_sb_orient_locked(forceQuery);
    if (sbO == 3 || sbO == 4) return sbO;
    if (fbs == 3 || fbs == 4) return fbs;

    UIDeviceOrientation dev = [UIDevice currentDevice].orientation;
    if (dev == UIDeviceOrientationLandscapeRight) return 4; // Interface LandscapeLeft  (-M_PI_2)
    if (dev == UIDeviceOrientationLandscapeLeft)  return 3; // Interface LandscapeRight (+M_PI_2)
    return (g_curOrientCode == 4) ? 4 : 3;
}

static CGPoint sbm_clamp_icon_point(CGPoint ic) {
    double half = kSBMenuIconSize * 0.5;
    if (!isfinite(ic.x) || ic.x <= 0.1) ic.x = 18.0 + half;
    if (!isfinite(ic.y) || ic.y <= 0.1) ic.y = 120.0 + half;
    if (ic.x < half + 4.0) ic.x = half + 4.0;
    if (ic.x > g_rootW - half - 4.0) ic.x = g_rootW - half - 4.0;
    if (ic.y < half + 4.0) ic.y = half + 4.0;
    if (ic.y > g_rootH - half - 4.0) ic.y = g_rootH - half - 4.0;
    return ic;
}

static CGPoint sbm_clamp_panel_point(CGPoint pc) {
    double halfW = (g_panelSize.width * g_panelScale) * 0.5;
    double halfH = (g_panelSize.height * g_panelScale) * 0.5;
    double minX = halfW + 4.0;
    double maxX = g_rootW - halfW - 4.0;
    double minY = halfH + 4.0;
    double maxY = g_rootH - halfH - 4.0;
    if (!isfinite(pc.x) || pc.x <= 0.1 || maxX < minX) {
        pc.x = g_rootW * 0.5;
    } else if (pc.x < minX) {
        pc.x = minX;
    } else if (pc.x > maxX) {
        pc.x = maxX;
    }
    if (!isfinite(pc.y) || pc.y <= 0.1 || maxY < minY) {
        pc.y = g_rootH * 0.5;
    } else if (pc.y < minY) {
        pc.y = minY;
    } else if (pc.y > maxY) {
        pc.y = maxY;
    }
    return pc;
}

static void sbm_apply_orientation_locked(int code, BOOL force) {
    if (!r_is_objc_ptr(g_sbMenuRoot) || !r_is_objc_ptr(g_sbMenuWin)) return;
    if (code != 3 && code != 4) code = 3;
    if (!force && code == g_curOrientCode) return;
    g_curOrientCode = code;

    double angle = (code == 4) ? -M_PI_2 : M_PI_2;
    g_rootW = g_portH;
    g_rootH = g_portW;

    sbm_set_bounds(g_sbMenuRoot, CGRectMake(0, 0, g_rootW, g_rootH));
    sbm_set_center_direct(g_sbMenuRoot, CGPointMake(g_portW * 0.5, g_portH * 0.5));
    sbm_set_transform(g_sbMenuRoot, 1.0, 1.0, angle);

    sbm_set_icon_center_fast(sbm_clamp_icon_point(g_iconCenter));

    if (r_is_objc_ptr(g_sbPanelShadowWrap) && g_sbPanelBuilt) {
        double maxFitW = g_rootW - 14.0;
        double maxFitH = g_rootH - 20.0;
        double sx = (g_panelSize.width  > maxFitW) ? (maxFitW / g_panelSize.width)  : 1.0;
        double sy = (g_panelSize.height > maxFitH) ? (maxFitH / g_panelSize.height) : 1.0;
        double fit = MIN(1.0, MIN(sx, sy));
        if (fabs(fit - g_panelScale) > 0.002) {
            g_panelScale = fit;
            sbm_set_transform(g_sbPanelShadowWrap, fit, fit, 0.0);
        }
        sbm_set_panel_center_fast(sbm_clamp_panel_point(g_panelCenter));
    }

    if (!g_canFullPassThrough) {
        sbm_set_frame(g_sbMenuWin, CGRectMake(0, 0, g_portW, g_portH));
    }
}

static void sbm_add_section_header_locked(const char *title, double *ioY, double contentW, const SBMThemeCache *tc) {
    if (!r_is_objc_ptr(g_sbActiveBuildContent)) return;
    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, *ioY + 2, contentW - 24, 18));
    if (!r_is_objc_ptr(lbl)) return;
    sbm_set_label_text(lbl, title);
    sbm_set_label_font(lbl, 11.0, UIFontWeightBold);
    sbm_set_label_color_obj(lbl, tc->accentColor);
    r_msg2_main(g_sbActiveBuildContent, "addSubview:", lbl, 0, 0, 0);
    sbm_release_main(lbl);
    *ioY += 24.0;
}

static void sbm_add_switch_locked(SBMenuTab tab, const char *en, const char *vi, const char *key, BOOL defVal,
                                  double *ioY, double contentW, const SBMThemeCache *tc) {
    if (g_bindingCount >= SB_MAX_BINDINGS || !r_is_objc_ptr(g_sbActiveBuildContent)) return;
    double rowH = 44.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color_obj(card, tc->cardBgColor);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border_cg(cardLayer, 0.8, tc->cardBorderCG);

    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 0, contentW - 92, rowH));
    if (r_is_objc_ptr(lbl)) {
        sbm_set_label_text(lbl, sbm_loc(en, vi));
        sbm_set_label_font(lbl, 13.0, UIFontWeightMedium);
        sbm_set_label_color_obj(lbl, tc->textColor);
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
        if (r_is_objc_ptr(tc->accentColor)) {
            r_msg2_main(sw, "setOnTintColor:", tc->accentColor, 0, 0, 0);
        }
        int idx = g_bindingCount;
        NSInteger tag = kSBTagSwitchBase + idx;
        r_msg2_main(sw, "setTag:", (uint64_t)tag, 0, 0, 0);
        sbm_hook_target(sw, UIControlEventValueChanged);
        r_msg2_main(card, "addSubview:", sw, 0, 0, 0);

        SBControlBinding *b = &g_bindings[g_bindingCount++];
        memset(b, 0, sizeof(*b));
        b->kind = SBRowSwitch;
        b->tab = (uint8_t)tab;
        b->tag = tag;
        strlcpy(b->key, key, sizeof(b->key));
        strlcpy(b->titleEN, en, sizeof(b->titleEN));
        strlcpy(b->titleVI, vi, sizeof(b->titleVI));
        b->defBool = defVal ? 1 : 0;
        b->control = sw;
    }

    r_msg2_main(g_sbActiveBuildContent, "addSubview:", card, 0, 0, 0);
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

static void sbm_add_slider_locked(SBMenuTab tab, const char *en, const char *vi, const char *key,
                                  float minV, float maxV, float defV,
                                  BOOL isPercent, BOOL isMeters, BOOL isPixels,
                                  double *ioY, double contentW, const SBMThemeCache *tc) {
    if (g_bindingCount >= SB_MAX_BINDINGS || !r_is_objc_ptr(g_sbActiveBuildContent)) return;
    double rowH = 62.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color_obj(card, tc->cardBgColor);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border_cg(cardLayer, 0.8, tc->cardBorderCG);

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
        sbm_set_label_color_obj(lbl, tc->textColor);
        r_msg2_main(card, "addSubview:", lbl, 0, 0, 0);
    }

    uint64_t sl = sbm_alloc_init_frame("UISlider", CGRectMake(12, 27, contentW - 44, 30));
    if (r_is_objc_ptr(sl)) {
        r_msg2_main_raw(sl, "setMinimumValue:", &minV, sizeof(minV), NULL,0,NULL,0,NULL,0);
        r_msg2_main_raw(sl, "setMaximumValue:", &maxV, sizeof(maxV), NULL,0,NULL,0,NULL,0);
        r_msg2_main_raw(sl, "setValue:", &cur, sizeof(cur), NULL,0,NULL,0,NULL,0);
        if (r_is_objc_ptr(tc->accentColor)) {
            r_msg2_main(sl, "setMinimumTrackTintColor:", tc->accentColor, 0, 0, 0);
        }
        int idx = g_bindingCount;
        NSInteger tag = kSBTagSliderBase + idx;
        r_msg2_main(sl, "setTag:", (uint64_t)tag, 0, 0, 0);
        sbm_hook_target(sl, UIControlEventValueChanged | UIControlEventTouchUpInside | UIControlEventTouchUpOutside);
        r_msg2_main(card, "addSubview:", sl, 0, 0, 0);

        SBControlBinding *b = &g_bindings[g_bindingCount++];
        *b = bTmp;
        b->kind = SBRowSlider;
        b->tab = (uint8_t)tab;
        b->tag = tag;
        strlcpy(b->key, key, sizeof(b->key));
        b->minVal = minV;
        b->maxVal = maxV;
        b->defVal = defV;
        b->control = sl;
        b->valueLbl = lbl;
    } else {
        sbm_release_main(lbl);
    }

    r_msg2_main(g_sbActiveBuildContent, "addSubview:", card, 0, 0, 0);
    sbm_release_main(card);
    *ioY += rowH + 7.0;
}

static void sbm_add_segment_locked(SBMenuTab tab, const char *en, const char *vi, const char *key,
                                   NSArray<NSString *> *items, int curIdx,
                                   double *ioY, double contentW, const SBMThemeCache *tc) {
    if (g_bindingCount >= SB_MAX_BINDINGS || items.count == 0 || !r_is_objc_ptr(g_sbActiveBuildContent)) return;
    double rowH = 68.0;
    uint64_t card = sbm_alloc_init_frame("UIView", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(card)) return;
    sbm_set_bg_color_obj(card, tc->cardBgColor);
    uint64_t cardLayer = r_msg2_main(card, "layer", 0, 0, 0, 0);
    sbm_set_corner(cardLayer, 11.0, YES);
    sbm_set_border_cg(cardLayer, 0.8, tc->cardBorderCG);

    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 7, contentW - 44, 18));
    if (r_is_objc_ptr(lbl)) {
        sbm_set_label_text(lbl, sbm_loc(en, vi));
        sbm_set_label_font(lbl, 12.5, UIFontWeightSemibold);
        sbm_set_label_color_obj(lbl, tc->textColor);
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
            if (r_is_objc_ptr(tc->segTintColor) && r_responds_main(seg, "setSelectedSegmentTintColor:")) {
                r_msg2_main(seg, "setSelectedSegmentTintColor:", tc->segTintColor, 0, 0, 0);
            }
            int idx = g_bindingCount;
            NSInteger tag = kSBTagSegBase + idx;
            r_msg2_main(seg, "setTag:", (uint64_t)tag, 0, 0, 0);
            sbm_hook_target(seg, UIControlEventValueChanged);
            r_msg2_main(card, "addSubview:", seg, 0, 0, 0);

            SBControlBinding *b = &g_bindings[g_bindingCount++];
            memset(b, 0, sizeof(*b));
            b->kind = SBRowSegment;
            b->tab = (uint8_t)tab;
            b->tag = tag;
            strlcpy(b->key, key, sizeof(b->key));
            b->control = seg;
        }
    }

    r_msg2_main(g_sbActiveBuildContent, "addSubview:", card, 0, 0, 0);
    sbm_release_main(card);
    *ioY += rowH + 7.0;
}

static void sbm_add_action_btn_locked(const char *en, const char *vi, NSInteger tag,
                                      double *ioY, double contentW, const SBMThemeCache *tc) {
    if (!r_is_objc_ptr(g_sbActiveBuildContent)) return;
    double rowH = 42.0;
    uint64_t btn = sbm_alloc_init_frame("UIButton", CGRectMake(10, *ioY, contentW - 20, rowH));
    if (!r_is_objc_ptr(btn)) return;
    sbm_set_bg_color_obj(btn, tc->actionBgColor);
    uint64_t bl = r_msg2_main(btn, "layer", 0, 0, 0, 0);
    sbm_set_corner(bl, 11.0, YES);
    sbm_set_border_cg(bl, 1.0, tc->actionBorderCG);
    sbm_set_btn_title(btn, sbm_loc(en, vi));
    uint64_t titleLbl = r_msg2_main(btn, "titleLabel", 0, 0, 0, 0);
    sbm_set_label_font(titleLbl, 13.0, UIFontWeightBold);
    sbm_set_btn_title_color_obj(btn, tc->actionTextColor);
    r_msg2_main(btn, "setTag:", (uint64_t)tag, 0, 0, 0);
    sbm_hook_target(btn, UIControlEventTouchUpInside);
    r_msg2_main(g_sbActiveBuildContent, "addSubview:", btn, 0, 0, 0);
    sbm_release_main(btn);
    *ioY += rowH + 8.0;
}

static void sbm_sync_window_interface_style_locked(BOOL light) {
    if (!r_is_objc_ptr(g_sbMenuWin)) return;
    if (r_responds_main(g_sbMenuWin, "setOverrideUserInterfaceStyle:")) {
        r_msg2_main(g_sbMenuWin, "setOverrideUserInterfaceStyle:", light ? 1 : 2, 0, 0, 0);
    }
}

static void sbm_style_tab_button_locked(int idx, BOOL selected, const SBMThemeCache *tc) {
    if (idx < 0 || idx >= SBMenuTabCount) return;
    uint64_t tb = g_sbTabBtns[idx];
    if (!r_is_objc_ptr(tb)) return;
    uint64_t layer = r_msg2_main(tb, "layer", 0, 0, 0, 0);
    if (selected) {
        sbm_set_bg_color_obj(tb, tc->tabSelBgColor);
        sbm_set_border_cg(layer, 1.0, tc->tabSelBorderCG);
        sbm_set_btn_title_color_obj(tb, tc->tabSelTextColor);
    } else {
        sbm_set_bg_color_obj(tb, tc->clearColor);
        double zw = 0.0;
        r_msg2_main_raw(layer, "setBorderWidth:", &zw, sizeof(zw), NULL,0,NULL,0,NULL,0);
        sbm_set_btn_title_color_obj(tb, tc->tabUnselTextColor);
    }
}

static void sbm_refresh_sidebar_selection_locked(void) {
    if (!g_sbPanelBuilt) return;
    const SBMThemeCache *tc = sbm_theme_cache_sync_locked();
    int cur = (int)g_activeTab;
    if (g_styledActiveTab >= 0 && g_styledActiveTab < SBMenuTabCount) {
        if (g_styledActiveTab != cur) {
            sbm_style_tab_button_locked(g_styledActiveTab, NO, tc);
            sbm_style_tab_button_locked(cur, YES, tc);
            g_styledActiveTab = cur;
        }
        return;
    }
    for (int i = 0; i < SBMenuTabCount; i++) {
        sbm_style_tab_button_locked(i, (cur == i), tc);
    }
    g_styledActiveTab = cur;
}

static void sbm_refresh_theme_and_sidebar_locked(void) {
    if (!g_sbPanelBuilt) return;
    const SBMThemeCache *tc = sbm_theme_cache_sync_locked();
    BOOL light = tc->light;
    double ar = tc->ar, ag = tc->ag, ab = tc->ab;
    sbm_sync_window_interface_style_locked(light);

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
        sbm_set_bg_color(g_sbIconBtn, light ? 0.96 : 0.10, light ? 0.95 : 0.09, light ? 0.97 : 0.13, 0.72);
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
        sbm_set_label_color_obj(g_sbHeaderTitle, tc->textColor);
    }
    if (r_is_objc_ptr(g_sbHeaderGrip)) {
        sbm_set_bg_color(g_sbHeaderGrip, light ? 0.25 : 0.92, light ? 0.22 : 0.90, light ? 0.28 : 0.94, light ? 0.28 : 0.28);
    }
    if (r_is_objc_ptr(g_sbSidebar)) {
        sbm_set_bg_color(g_sbSidebar, light ? 0.92 : 0.05, light ? 0.90 : 0.04, light ? 0.93 : 0.07, light ? 0.45 : 0.42);
    }

    static const char *const kTabsEN[SBMenuTabCount] = { "ESP", "Aim", "Skin", "Settings" };
    static const char *const kTabsVI[SBMenuTabCount] = { "ESP", "Ngắm", "Trang phục", "Cài đặt" };
    for (int i = 0; i < SBMenuTabCount; i++) {
        uint64_t tb = g_sbTabBtns[i];
        if (!r_is_objc_ptr(tb)) continue;
        sbm_set_btn_title(tb, sbm_loc(kTabsEN[i], kTabsVI[i]));
    }
    g_styledActiveTab = -2;
    sbm_refresh_sidebar_selection_locked();
}

static void sbm_invalidate_all_tabs_locked(BOOL allowRemote) {
    if (allowRemote && sbm_session_ok()) {
        for (int t = 0; t < SBMenuTabCount; t++) {
            if (r_is_objc_ptr(g_sbTabScrolls[t])) {
                r_msg2_main(g_sbTabScrolls[t], "removeFromSuperview", 0, 0, 0, 0);
                sbm_release_main(g_sbTabContents[t]);
                sbm_release_main(g_sbTabScrolls[t]);
            }
            g_sbTabScrolls[t] = 0;
            g_sbTabContents[t] = 0;
            g_sbTabBuilt[t] = NO;
        }
        for (int i = 0; i < g_bindingCount; i++) {
            sbm_release_main(g_bindings[i].control);
            sbm_release_main(g_bindings[i].valueLbl);
        }
        sbm_release_main(g_sbSkinStatusLbl);
        sbm_release_main(g_sbSkinSummaryLbl);
    } else {
        for (int t = 0; t < SBMenuTabCount; t++) {
            g_sbTabScrolls[t] = 0;
            g_sbTabContents[t] = 0;
            g_sbTabBuilt[t] = NO;
        }
    }
    g_sbSkinStatusLbl = 0;
    g_sbSkinSummaryLbl = 0;
    g_sbSkinSyncedRev = 0;
    g_sbActiveBuildContent = 0;
    memset(g_bindings, 0, sizeof(g_bindings));
    g_bindingCount = 0;
}

static void sbm_build_tab_locked(SBMenuTab tab) {
    if (!g_sbPanelBuilt || !r_is_objc_ptr(g_sbPanelView)) return;
    if (tab < 0 || tab >= SBMenuTabCount) tab = SBMenuTabESP;
    if (g_sbTabBuilt[tab] && r_is_objc_ptr(g_sbTabScrolls[tab])) return;

    double sideW = (g_panelSize.width < 380.0) ? 92.0 : kSBSidebarW;
    double bodyH = g_panelSize.height - kSBHeaderH;
    double svW = MAX(180.0, g_panelSize.width - sideW);

    uint64_t sv = sbm_alloc_init_frame("UIScrollView", CGRectMake(sideW, kSBHeaderH, svW, bodyH));
    if (!r_is_objc_ptr(sv)) return;
    r_msg2_main(sv, "setAlwaysBounceVertical:", 1, 0, 0, 0);
    r_msg2_main(sv, "setShowsVerticalScrollIndicator:", 1, 0, 0, 0);
    r_msg2_main(sv, "setDelaysContentTouches:", 1, 0, 0, 0);
    r_msg2_main(sv, "setHidden:", 1, 0, 0, 0);

    uint64_t ct = sbm_alloc_init_frame("UIView", CGRectMake(0, 0, svW, bodyH));
    if (!r_is_objc_ptr(ct)) {
        sbm_release_main(sv);
        return;
    }
    r_msg2_main(sv, "addSubview:", ct, 0, 0, 0);
    r_msg2_main(g_sbPanelView, "addSubview:", sv, 0, 0, 0);

    g_sbTabScrolls[tab] = sv;
    g_sbTabContents[tab] = ct;
    g_sbActiveBuildContent = ct;

    const SBMThemeCache *tc = sbm_theme_cache_sync_locked();
    double y = 10.0;

    if (tab == SBMenuTabESP) {
        sbm_add_section_header_locked(sbm_loc("OVERLAY", "HIỂN THỊ"), &y, svW, tc);
        sbm_add_switch_locked(tab, "Enable ESP", "Bật ESP", "EnableESP", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Line", "Đường kẻ", "Line", NO, &y, svW, tc);
        sbm_add_segment_locked(tab, "Line Position", "Vị trí đường kẻ", "LinePos",
                               sbm_is_vi() ? @[@"Trên", @"Dưới", @"Giữa"] : @[@"Top", @"Bottom", @"Center"],
                               (int)ESPPrefsFloat(@"LinePos", 0.0f),
                               &y, svW, tc);
        sbm_add_switch_locked(tab, "Box", "Khung hộp", "Box", YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "Health", "Thanh máu", "Health", YES, &y, svW, tc);
        sbm_add_segment_locked(tab, "Health Bar Side", "Vị trí thanh máu", "HealthPos",
                               sbm_is_vi() ? @[@"Trái", @"Phải"] : @[@"Left", @"Right"],
                               (int)ESPPrefsFloat(@"HealthPos", 0.0f),
                               &y, svW, tc);
        sbm_add_switch_locked(tab, "Name", "Tên", "Name", YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "Distance", "Khoảng cách", "Distance", YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "Player Count", "Đếm người", "Count", YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "ESP Bot", "Bật vẽ BOT", "EspBot", YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "Check Visible", "Kiểm tra tầm nhìn", "EspCheckVisible", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Alert 360°", "Cảnh báo 360°", "Alert360", NO, &y, svW, tc);
        sbm_add_slider_locked(tab, "ESP Distance", "Tầm xa ESP", "EspDistanceLimit",
                              10.0f, 500.0f, 150.0f, NO, YES, NO, &y, svW, tc);
    } else if (tab == SBMenuTabAim) {
        sbm_add_section_header_locked(sbm_loc("AIM", "NGẮM"), &y, svW, tc);
        sbm_add_switch_locked(tab, "Bio Aim (Drag HS)", "Bio Aim (Vuốt tâm)", "BioAim", NO, &y, svW, tc);
        sbm_add_segment_locked(tab, "Bio Aim Mode", "Chế độ Bio Aim", "BioAimPreset",
                               sbm_is_vi() ? @[@"Legit", @"Vuốt tâm", @"Nhẹ"] : @[@"Legit", @"Drag HS", @"Subtle"],
                               (int)ESPPrefsFloat(@"BioAimPreset", 1.0f),
                               &y, svW, tc);
        sbm_add_switch_locked(tab, "FOV Circle", "Vòng FOV", "ShowFovCircle", YES, &y, svW, tc);
        sbm_add_slider_locked(tab, "FOV Size", "Kích thước FOV", "FovSize",
                              10.0f, 190.0f, 120.0f, NO, NO, YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "Aim Silent", "Aim Silent", "AimSilent", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Kill Game AA", "Tắt hỗ trợ ngắm game", "KillGameAA", YES, &y, svW, tc);
        sbm_add_switch_locked(tab, "Aim Behind Wall", "Ngắm xuyên tường", "AimBehindWall", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Ignore Knocked", "Bỏ qua đã gục", "AimIgnoreKnock", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Line to Target", "Đường tới mục tiêu", "AimTargetLine", YES, &y, svW, tc);
        sbm_add_segment_locked(tab, "Aim Position", "Vị trí ngắm", "AimPos",
                               sbm_is_vi() ? @[@"Đầu", @"Cổ", @"Ngực"] : @[@"Head", @"Neck", @"Chest"],
                               (int)ESPPrefsFloat(@"AimPos", 0.0f),
                               &y, svW, tc);
        sbm_add_slider_locked(tab, "Headshot Rate", "Tỉ lệ Headshot", "HeadshotRate",
                              0.0f, 100.0f, 100.0f, YES, NO, NO, &y, svW, tc);
        sbm_add_segment_locked(tab, "Target", "Ưu tiên mục tiêu", "AimTargetMode",
                               sbm_is_vi() ? @[@"Tâm", @"Máu thấp", @"Gần nhất"] : @[@"Crosshair", @"Low HP", @"Closest"],
                               (int)ESPPrefsFloat(@"AimTargetMode", 0.0f),
                               &y, svW, tc);
        sbm_add_slider_locked(tab, "Aim Distance", "Tầm xa ngắm", "AimDistance",
                              1.0f, 400.0f, 200.0f, NO, YES, NO, &y, svW, tc);

        sbm_add_section_header_locked(sbm_loc("WEAPON & COMBAT", "VŨ KHÍ & CHIẾN ĐẤU"), &y, svW, tc);
        sbm_add_switch_locked(tab, "No Recoil", "Không giật", "WeaponNoRecoil", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Dual Weapon", "Súng đôi", "DualWeapon", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Fast Weapon Switch", "Đổi súng nhanh", "FastWeaponSwitch", NO, &y, svW, tc);
    } else if (tab == SBMenuTabSkin) {
        sbm_add_section_header_locked(sbm_loc("APPEARANCE (CLIENT ONLY)", "TRANG PHỤC (CHỈ MÌNH THẤY)"), &y, svW, tc);
        sbm_add_switch_locked(tab, "Enable Mod Skin", "Bật Mod Skin", "SkinModEnable", NO, &y, svW, tc);

        double cardH = 84.0;
        uint64_t infoCard = sbm_alloc_init_frame("UIView", CGRectMake(10, y, svW - 20, cardH));
        if (r_is_objc_ptr(infoCard)) {
            sbm_set_bg_color_obj(infoCard, tc->cardBgColor);
            uint64_t cl = r_msg2_main(infoCard, "layer", 0, 0, 0, 0);
            sbm_set_corner(cl, 11.0, YES);
            sbm_set_border_cg(cl, 0.8, tc->cardBorderCG);

            BOOL vi = sbm_is_vi();
            uint64_t stLbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 8, svW - 44, 30));
            if (r_is_objc_ptr(stLbl)) {
                sbm_set_label_font(stLbl, 11.5, UIFontWeightBold);
                sbm_set_label_color_obj(stLbl, tc->accentColor);
                r_msg2_main(stLbl, "setNumberOfLines:", 2, 0, 0, 0);
                NSString *stTxt = CosmeticCopyStatusText(vi);
                sbm_set_label_text(stLbl, stTxt.UTF8String ?: "");
                r_msg2_main(infoCard, "addSubview:", stLbl, 0, 0, 0);
                g_sbSkinStatusLbl = stLbl;
            }

            uint64_t sumLbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, 40, svW - 44, 38));
            if (r_is_objc_ptr(sumLbl)) {
                sbm_set_label_font(sumLbl, 11.0, UIFontWeightMedium);
                sbm_set_label_color_obj(sumLbl, tc->textColor);
                r_msg2_main(sumLbl, "setNumberOfLines:", 2, 0, 0, 0);
                NSString *sumTxt = CosmeticCopySummaryText(vi);
                sbm_set_label_text(sumLbl, sumTxt.UTF8String ?: "");
                r_msg2_main(infoCard, "addSubview:", sumLbl, 0, 0, 0);
                g_sbSkinSummaryLbl = sumLbl;
            }
            g_sbSkinSyncedRev = CosmeticStatusRevision();

            r_msg2_main(g_sbActiveBuildContent, "addSubview:", infoCard, 0, 0, 0);
            sbm_release_main(infoCard);
            y += cardH + 8.0;
        }

        sbm_add_action_btn_locked("Fetch Full Game ID Table", "Lấy toàn bộ bảng ID Game", kSBTagSkinScanBtn, &y, svW, tc);
        sbm_add_action_btn_locked("Capture Worn / Preview IDs", "Lấy ID đang mặc / thử", kSBTagSkinCaptureBtn, &y, svW, tc);
        sbm_add_action_btn_locked("Paste IDs from Clipboard", "Dán ID từ Clipboard", kSBTagSkinPasteBtn, &y, svW, tc);
        sbm_add_action_btn_locked("Apply Skin", "Áp dụng Skin", kSBTagSkinApplyBtn, &y, svW, tc);
        sbm_add_action_btn_locked("Restore Default Outfit", "Khôi phục đồ gốc", kSBTagSkinRestoreBtn, &y, svW, tc);

        sbm_add_section_header_locked(sbm_loc("GAME SKIN TABLE", "BẢNG ID SKIN GAME"), &y, svW, tc);
        NSInteger catIdx = (NSInteger)ESPPrefsFloat(@"SkinCatalogCat", 0.0f);
        if (catIdx < 0 || catIdx >= (NSInteger)(sizeof(kSBSkinCatSlots) / sizeof(kSBSkinCatSlots[0]))) catIdx = 0;
        sbm_add_segment_locked(tab, "Category", "Phân loại", "SkinCatalogCat",
                               sbm_is_vi()
                                   ? @[@"Tất cả", @"Bộ", @"Áo", @"Quần", @"Giày", @"Tóc", @"Mũ", @"Mặt", @"Balo"]
                                   : @[@"All", @"Set", @"Top", @"Legs", @"Shoes", @"Hair", @"Hat", @"Mask", @"Bag"],
                               (int)catIdx, &y, svW, tc);

        NSArray<NSDictionary *> *allCat = CosmeticLoadCatalogItems(kSBSkinCatSlots[catIdx], nil, sbm_is_vi());
        g_sbSkinLastCatalogCount = CosmeticCatalogTotalCount();
        NSInteger totalPages = MAX(1, ((NSInteger)allCat.count + kSBSkinPageSize - 1) / kSBSkinPageSize);
        if (g_sbSkinPage < 0) g_sbSkinPage = 0;
        if (g_sbSkinPage >= totalPages) g_sbSkinPage = totalPages - 1;

        double navH = 34.0;
        uint64_t prevBtn = sbm_alloc_init_frame("UIButton", CGRectMake(10, y, 64, navH));
        if (r_is_objc_ptr(prevBtn)) {
            sbm_set_bg_color_obj(prevBtn, tc->cardBgColor);
            sbm_set_corner(r_msg2_main(prevBtn, "layer", 0,0,0,0), 9.0, YES);
            sbm_set_border_cg(r_msg2_main(prevBtn, "layer", 0,0,0,0), 0.8, tc->cardBorderCG);
            sbm_set_btn_title(prevBtn, "<");
            sbm_set_btn_title_color_obj(prevBtn, tc->textColor);
            r_msg2_main(prevBtn, "setTag:", (uint64_t)kSBTagSkinPrevBtn, 0, 0, 0);
            sbm_hook_target(prevBtn, UIControlEventTouchUpInside);
            r_msg2_main(g_sbActiveBuildContent, "addSubview:", prevBtn, 0, 0, 0);
            sbm_release_main(prevBtn);
        }
        uint64_t nextBtn = sbm_alloc_init_frame("UIButton", CGRectMake(svW - 74.0, y, 64, navH));
        if (r_is_objc_ptr(nextBtn)) {
            sbm_set_bg_color_obj(nextBtn, tc->cardBgColor);
            sbm_set_corner(r_msg2_main(nextBtn, "layer", 0,0,0,0), 9.0, YES);
            sbm_set_border_cg(r_msg2_main(nextBtn, "layer", 0,0,0,0), 0.8, tc->cardBorderCG);
            sbm_set_btn_title(nextBtn, ">");
            sbm_set_btn_title_color_obj(nextBtn, tc->textColor);
            r_msg2_main(nextBtn, "setTag:", (uint64_t)kSBTagSkinNextBtn, 0, 0, 0);
            sbm_hook_target(nextBtn, UIControlEventTouchUpInside);
            r_msg2_main(g_sbActiveBuildContent, "addSubview:", nextBtn, 0, 0, 0);
            sbm_release_main(nextBtn);
        }
        uint64_t pgLbl = sbm_alloc_init_frame("UILabel", CGRectMake(78, y, svW - 156, navH));
        if (r_is_objc_ptr(pgLbl)) {
            char pbuf[64];
            snprintf(pbuf, sizeof(pbuf), "%ld / %ld  (%ld)",
                     (long)(g_sbSkinPage + 1), (long)totalPages, (long)allCat.count);
            sbm_set_label_font(pgLbl, 11.5, UIFontWeightSemibold);
            sbm_set_label_color_obj(pgLbl, tc->tabUnselTextColor);
            r_msg2_main(pgLbl, "setTextAlignment:", 1, 0, 0, 0);
            sbm_set_label_text(pgLbl, pbuf);
            r_msg2_main(g_sbActiveBuildContent, "addSubview:", pgLbl, 0, 0, 0);
            sbm_release_main(pgLbl);
        }
        y += navH + 7.0;

        NSInteger startIdx = g_sbSkinPage * kSBSkinPageSize;
        NSInteger endIdx = MIN((NSInteger)allCat.count, startIdx + kSBSkinPageSize);
        NSMutableArray<NSDictionary *> *pageArr = [NSMutableArray array];
        BOOL vi = sbm_is_vi();
        for (NSInteger ci = startIdx; ci < endIdx; ci++) {
            NSDictionary *d = allCat[ci];
            [pageArr addObject:d];
            uint32_t iid = [d[@"itemId"] unsignedIntValue];
            NSInteger sl = [d[@"slot"] integerValue];
            NSString *nm = d[@"name"];
            NSString *slName = CosmeticSlotDisplayName(sl, vi);
            NSString *rowTitle = (nm.length > 0) ? nm : [NSString stringWithFormat:@"%@ #%u", slName, iid];
            NSString *rowSub = [NSString stringWithFormat:@"[%@] ID: %u", slName, iid];

            double rowH = 44.0;
            uint64_t rowCard = sbm_alloc_init_frame("UIView", CGRectMake(10, y, svW - 20, rowH));
            if (r_is_objc_ptr(rowCard)) {
                sbm_set_bg_color_obj(rowCard, tc->cardBgColor);
                uint64_t rl = r_msg2_main(rowCard, "layer", 0,0,0,0);
                sbm_set_corner(rl, 10.0, YES);
                sbm_set_border_cg(rl, 0.8, tc->cardBorderCG);

                uint64_t tl = sbm_alloc_init_frame("UILabel", CGRectMake(10, 5, svW - 114, 17));
                if (r_is_objc_ptr(tl)) {
                    sbm_set_label_font(tl, 11.5, UIFontWeightSemibold);
                    sbm_set_label_color_obj(tl, tc->textColor);
                    sbm_set_label_text(tl, rowTitle.UTF8String ?: "");
                    r_msg2_main(rowCard, "addSubview:", tl, 0, 0, 0);
                    sbm_release_main(tl);
                }
                uint64_t slLbl = sbm_alloc_init_frame("UILabel", CGRectMake(10, 23, svW - 114, 15));
                if (r_is_objc_ptr(slLbl)) {
                    sbm_set_label_font(slLbl, 10.5, UIFontWeightMedium);
                    sbm_set_label_color_obj(slLbl, tc->tabUnselTextColor);
                    sbm_set_label_text(slLbl, rowSub.UTF8String ?: "");
                    r_msg2_main(rowCard, "addSubview:", slLbl, 0, 0, 0);
                    sbm_release_main(slLbl);
                }
                uint64_t apBtn = sbm_alloc_init_frame("UIButton", CGRectMake(svW - 96.0, 8.0, 68.0, 28.0));
                if (r_is_objc_ptr(apBtn)) {
                    sbm_set_bg_color_obj(apBtn, tc->actionBgColor);
                    sbm_set_corner(r_msg2_main(apBtn, "layer", 0,0,0,0), 8.0, YES);
                    sbm_set_border_cg(r_msg2_main(apBtn, "layer", 0,0,0,0), 0.8, tc->actionBorderCG);
                    sbm_set_btn_title(apBtn, vi ? "Áp dụng" : "Apply");
                    sbm_set_label_font(r_msg2_main(apBtn, "titleLabel", 0,0,0,0), 11.0, UIFontWeightBold);
                    sbm_set_btn_title_color_obj(apBtn, tc->actionTextColor);
                    r_msg2_main(apBtn, "setTag:", (uint64_t)(kSBTagSkinItemBase + (ci - startIdx)), 0, 0, 0);
                    sbm_hook_target(apBtn, UIControlEventTouchUpInside);
                    r_msg2_main(rowCard, "addSubview:", apBtn, 0, 0, 0);
                    sbm_release_main(apBtn);
                }
                r_msg2_main(g_sbActiveBuildContent, "addSubview:", rowCard, 0, 0, 0);
                sbm_release_main(rowCard);
            }
            y += rowH + 5.0;
        }
        g_sbSkinPageItems = pageArr;
    } else {
        sbm_add_section_header_locked(sbm_loc("SETTINGS", "CÀI ĐẶT"), &y, svW, tc);
        sbm_add_switch_locked(tab, "Hide Screenshot/Recording", "Ẩn khi chụp & quay màn hình", "StreamerMode", NO, &y, svW, tc);
        sbm_add_switch_locked(tab, "Lock Icon Position", "Khóa vị trí icon", "LockMenuIcon", NO, &y, svW, tc);

        sbm_add_segment_locked(tab, "Language", "Ngôn ngữ", "AppLanguage",
                               @[@"English", @"Tiếng Việt"],
                               sbm_is_vi() ? 1 : 0, &y, svW, tc);
        sbm_add_segment_locked(tab, "Appearance", "Giao diện", "AppThemeMode",
                               sbm_is_vi() ? @[@"Tự động", @"Tối", @"Sáng"] : @[@"Auto", @"Dark", @"Light"],
                               (int)ESPPrefsFloat(@"AppThemeMode", 0.0f),
                               &y, svW, tc);

        sbm_add_action_btn_locked("Minimize to Icon", "Thu gọn thành Icon", kSBTagCollapseBtn, &y, svW, tc);
    }

    sbm_set_frame(ct, CGRectMake(0, 0, svW, y + 12.0));
    double csz[2] = { svW, y + 12.0 };
    r_msg2_main_raw(sv, "setContentSize:", csz, sizeof(csz), NULL, 0, NULL, 0, NULL, 0);
    g_sbTabBuilt[tab] = YES;
    g_sbActiveBuildContent = 0;
}

static void sbm_sync_skin_labels_locked(void) {
    if (!g_sbPanelBuilt || !sbm_session_ok()) return;
    BOOL vi = sbm_is_vi();
    if (r_is_objc_ptr(g_sbSkinStatusLbl)) {
        NSString *st = CosmeticCopyStatusText(vi);
        sbm_set_label_text(g_sbSkinStatusLbl, st.UTF8String ?: "");
    }
    if (r_is_objc_ptr(g_sbSkinSummaryLbl)) {
        NSString *sum = CosmeticCopySummaryText(vi);
        sbm_set_label_text(g_sbSkinSummaryLbl, sum.UTF8String ?: "");
    }
    g_sbSkinSyncedRev = CosmeticStatusRevision();
}

static void sbm_sync_tab_controls_locked(SBMenuTab tab) {
    if (!g_sbPanelBuilt || !sbm_session_ok()) return;
    if (tab == SBMenuTabSkin) {
        sbm_sync_skin_labels_locked();
    }
    for (int i = 0; i < g_bindingCount; i++) {
        SBControlBinding *b = &g_bindings[i];
        if ((SBMenuTab)b->tab != tab || !r_is_objc_ptr(b->control)) continue;
        NSString *k = [NSString stringWithUTF8String:b->key];
        if (b->kind == SBRowSwitch) {
            BOOL wantOn = ESPPrefsBool(k, b->defBool != 0);
            BOOL curOn = (r_msg2_main(b->control, "isOn", 0, 0, 0, 0) & 0xFF) != 0;
            if (curOn != wantOn) {
                r_msg2_main(b->control, "setOn:animated:", wantOn ? 1 : 0, 0, 0, 0);
            }
        } else if (b->kind == SBRowSlider) {
            float wantVal = ESPPrefsFloat(k, b->defVal);
            if (wantVal < b->minVal) wantVal = b->minVal;
            if (wantVal > b->maxVal) wantVal = b->maxVal;
            float curVal = b->defVal;
            r_msg2_main_struct_ret(b->control, "value", &curVal, sizeof(curVal), NULL,0,NULL,0,NULL,0,NULL,0);
            if (fabsf(curVal - wantVal) > 0.01f) {
                r_msg2_main_raw(b->control, "setValue:", &wantVal, sizeof(wantVal), NULL,0,NULL,0,NULL,0);
                if (r_is_objc_ptr(b->valueLbl)) {
                    char buf[128];
                    sbm_format_slider_text(buf, sizeof(buf), b, wantVal);
                    sbm_set_label_text(b->valueLbl, buf);
                }
            }
        } else if (b->kind == SBRowSegment) {
            NSInteger cnt = (NSInteger)r_msg2_main(b->control, "numberOfSegments", 0, 0, 0, 0);
            if (cnt <= 0) continue;
            NSInteger wantIdx = [k isEqualToString:@"AppLanguage"]
                ? (sbm_is_vi() ? 1 : 0)
                : (NSInteger)ESPPrefsFloat(k, 0.0f);
            if (wantIdx < 0) wantIdx = 0;
            if (wantIdx >= cnt) wantIdx = cnt - 1;
            NSInteger curIdx = (NSInteger)r_msg2_main(b->control, "selectedSegmentIndex", 0, 0, 0, 0);
            if (curIdx != wantIdx) {
                r_msg2_main(b->control, "setSelectedSegmentIndex:", (uint64_t)wantIdx, 0, 0, 0);
            }
        }
    }
}

static void sbm_select_tab_locked(SBMenuTab tab) {
    if (!g_sbPanelBuilt) return;
    if (tab < 0 || tab >= SBMenuTabCount) tab = SBMenuTabESP;
    SBMenuTab prevTab = g_activeTab;
    g_activeTab = tab;
    ESPPrefsSetFloat(@"MenuLastTab", (float)tab);

    if (!g_sbTabBuilt[tab]) {
        sbm_build_tab_locked(tab);
    } else {
        sbm_sync_tab_controls_locked(tab);
    }
    if (prevTab >= 0 && prevTab < SBMenuTabCount && prevTab != tab && r_is_objc_ptr(g_sbTabScrolls[prevTab])) {
        r_msg2_main(g_sbTabScrolls[prevTab], "setHidden:", 1, 0, 0, 0);
    }
    if (r_is_objc_ptr(g_sbTabScrolls[tab])) {
        r_msg2_main(g_sbTabScrolls[tab], "setHidden:", 0, 0, 0, 0);
    }
    sbm_refresh_sidebar_selection_locked();
}

static void sbm_ensure_panel_chrome_locked(void) {
    if (g_sbPanelBuilt || !r_is_objc_ptr(g_sbMenuRoot) || !sbm_session_ok()) return;

    double pw = MIN(kSBPanelMaxW, MAX(290.0, g_rootW - 20.0));
    double ph = MIN(kSBPanelMaxH, MAX(240.0, g_rootH - 36.0));
    g_panelSize = CGSizeMake(pw, ph);

    double maxFitW = g_rootW - 14.0;
    double maxFitH = g_rootH - 20.0;
    double sx = (pw > maxFitW) ? (maxFitW / pw) : 1.0;
    double sy = (ph > maxFitH) ? (maxFitH / ph) : 1.0;
    g_panelScale = MIN(1.0, MIN(sx, sy));

    double savedPX = ESPPrefsFloat(@"FloatingPanelCenterX", 0.0f);
    double savedPY = ESPPrefsFloat(@"FloatingPanelCenterY", 0.0f);
    CGPoint wantPC = (savedPX > 1.0 && savedPY > 1.0)
                   ? CGPointMake(savedPX, savedPY)
                   : CGPointMake(g_rootW * 0.5, g_rootH * 0.5);
    g_panelCenter = sbm_clamp_panel_point(wantPC);

    g_sbPanelShadowWrap = sbm_alloc_init_frame("UIView",
        CGRectMake(g_panelCenter.x - pw * 0.5, g_panelCenter.y - ph * 0.5, pw, ph));
    if (!r_is_objc_ptr(g_sbPanelShadowWrap)) return;
    r_msg2_main(g_sbPanelShadowWrap, "setUserInteractionEnabled:", 1, 0, 0, 0);
    sbm_set_bg_color(g_sbPanelShadowWrap, 0, 0, 0, 0);
    sbm_set_shadow(r_msg2_main(g_sbPanelShadowWrap, "layer", 0,0,0,0), 0.42, 22.0, 0.0, 10.0);
    if (g_panelScale < 0.998) {
        sbm_set_transform(g_sbPanelShadowWrap, g_panelScale, g_panelScale, 0.0);
    }
    r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 1, 0, 0, 0);

    g_sbPanelView = sbm_alloc_init_frame("UIView", CGRectMake(0, 0, pw, ph));
    if (!r_is_objc_ptr(g_sbPanelView)) return;
    r_msg2_main(g_sbPanelView, "setUserInteractionEnabled:", 1, 0, 0, 0);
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

    // Header (draggable handle for moving the floating panel)
    g_sbPanelHeader = sbm_alloc_init_frame("UIView", CGRectMake(0, 0, pw, kSBHeaderH));
    if (r_is_objc_ptr(g_sbPanelHeader)) {
        r_msg2_main(g_sbPanelHeader, "setUserInteractionEnabled:", 1, 0, 0, 0);
        r_msg2_main(g_sbPanelHeader, "setTag:", (uint64_t)kSBTagPanelHeader, 0, 0, 0);
        g_sbHeaderPanObj = sbm_attach_pan(g_sbPanelHeader);
        r_msg2_main(g_sbPanelView, "addSubview:", g_sbPanelHeader, 0, 0, 0);

        g_sbHeaderGrip = sbm_alloc_init_frame("UIView", CGRectMake((pw - 38.0) * 0.5, 5.0, 38.0, 4.0));
        if (r_is_objc_ptr(g_sbHeaderGrip)) {
            r_msg2_main(g_sbHeaderGrip, "setUserInteractionEnabled:", 0, 0, 0, 0);
            sbm_set_corner(r_msg2_main(g_sbHeaderGrip, "layer", 0,0,0,0), 2.0, NO);
            r_msg2_main(g_sbPanelHeader, "addSubview:", g_sbHeaderGrip, 0, 0, 0);
        }

        sbm_ensure_logo_image_locked();
        if (r_is_objc_ptr(g_sbLogoImage)) {
            uint64_t hLogo = sbm_alloc_init_frame("UIImageView", CGRectMake(14, 11, 28, 28));
            if (r_is_objc_ptr(hLogo)) {
                r_msg2_main(hLogo, "setImage:", g_sbLogoImage, 0, 0, 0);
                r_msg2_main(hLogo, "setUserInteractionEnabled:", 0, 0, 0, 0);
                r_msg2_main(hLogo, "setClipsToBounds:", 1, 0, 0, 0);
                sbm_set_corner(r_msg2_main(hLogo, "layer", 0,0,0,0), 8.0, YES);
                r_msg2_main(g_sbPanelHeader, "addSubview:", hLogo, 0, 0, 0);
                sbm_release_main(hLogo);
            }
        }

        g_sbHeaderTitle = sbm_alloc_init_frame("UILabel", CGRectMake(50, 14, 140, 22));
        if (r_is_objc_ptr(g_sbHeaderTitle)) {
            r_msg2_main(g_sbHeaderTitle, "setUserInteractionEnabled:", 0, 0, 0, 0);
            sbm_set_label_text(g_sbHeaderTitle, "MINDZE");
            sbm_set_label_font(g_sbHeaderTitle, 15.0, UIFontWeightHeavy);
            r_msg2_main(g_sbPanelHeader, "addSubview:", g_sbHeaderTitle, 0, 0, 0);
        }

        g_sbCloseBtn = sbm_alloc_init_frame("UIButton", CGRectMake(pw - 44, 10, 30, 30));
        if (r_is_objc_ptr(g_sbCloseBtn)) {
            sbm_set_bg_color(g_sbCloseBtn, 1.0, 1.0, 1.0, 0.14);
            sbm_set_corner(r_msg2_main(g_sbCloseBtn, "layer", 0,0,0,0), 15.0, NO);
            sbm_set_btn_title(g_sbCloseBtn, "✕");
            sbm_set_label_font(r_msg2_main(g_sbCloseBtn, "titleLabel", 0,0,0,0), 13.0, UIFontWeightBold);
            sbm_set_btn_title_color_obj(g_sbCloseBtn, sbm_theme_cache_sync_locked()->actionTextColor);
            r_msg2_main(g_sbCloseBtn, "setTag:", (uint64_t)kSBTagCloseBtn, 0, 0, 0);
            sbm_hook_target(g_sbCloseBtn, UIControlEventTouchUpInside);
            r_msg2_main(g_sbPanelHeader, "addSubview:", g_sbCloseBtn, 0, 0, 0);
        }
    }

    // Sidebar (also draggable on empty space while preserving tab button taps)
    double sideW = (pw < 380.0) ? 92.0 : kSBSidebarW;
    double bodyH = ph - kSBHeaderH;
    g_sbSidebar = sbm_alloc_init_frame("UIView", CGRectMake(0, kSBHeaderH, sideW, bodyH));
    if (r_is_objc_ptr(g_sbSidebar)) {
        r_msg2_main(g_sbSidebar, "setUserInteractionEnabled:", 1, 0, 0, 0);
        r_msg2_main(g_sbSidebar, "setTag:", (uint64_t)kSBTagPanelHeader, 0, 0, 0);
        g_sbSidebarPanObj = sbm_attach_pan(g_sbSidebar);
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

    r_msg2_main(g_sbPanelShadowWrap, "addSubview:", g_sbPanelView, 0, 0, 0);
    r_msg2_main(g_sbMenuRoot, "addSubview:", g_sbPanelShadowWrap, 0, 0, 0);

    int savedTab = (int)ESPPrefsFloat(@"MenuLastTab", (float)SBMenuTabESP);
    if (savedTab < 0 || savedTab >= SBMenuTabCount) savedTab = SBMenuTabESP;
    g_activeTab = (SBMenuTab)savedTab;
    g_sbPanelBuilt = YES;
    sbm_refresh_theme_and_sidebar_locked();
}

static void sbm_ensure_panel_built_locked(void) {
    sbm_ensure_panel_chrome_locked();
    if (!g_sbPanelBuilt) return;
    int savedTab = (int)ESPPrefsFloat(@"MenuLastTab", (float)g_activeTab);
    if (savedTab < 0 || savedTab >= SBMenuTabCount) savedTab = SBMenuTabESP;
    if (!g_sbTabBuilt[savedTab]) {
        sbm_select_tab_locked((SBMenuTab)savedTab);
    }
}

static BOOL sbm_prebuild_all_done_locked(void) {
    if (!g_sbPanelBuilt) return NO;
    for (int t = 0; t < SBMenuTabCount; t++) {
        if (!g_sbTabBuilt[t]) return NO;
    }
    return YES;
}

static void sbm_prebuild_step_locked(void) {
    if (!g_sbMenuUp || !r_is_objc_ptr(g_sbMenuRoot) || !sbm_session_ok()) return;
    if (!g_sbPanelBuilt) {
        sbm_ensure_panel_chrome_locked();
        return;
    }
    int active = (int)g_activeTab;
    if (active >= 0 && active < SBMenuTabCount && !g_sbTabBuilt[active]) {
        sbm_select_tab_locked((SBMenuTab)active);
        return;
    }
    for (int t = 0; t < SBMenuTabCount; t++) {
        if (!g_sbTabBuilt[t]) {
            sbm_build_tab_locked((SBMenuTab)t);
            return;
        }
    }
}

static void sbm_set_expanded_locked(BOOL expanded) {
    if (expanded) {
        sbm_ensure_panel_built_locked();
        if (!g_sbPanelBuilt) return;
        sbm_sync_tab_controls_locked(g_activeTab);
        g_sbPanelExpanded = YES;
        if (r_is_objc_ptr(g_sbIconBtn)) r_msg2_main(g_sbIconBtn, "setHidden:", 1, 0, 0, 0);
        if (r_is_objc_ptr(g_sbPanelShadowWrap)) {
            r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 0, 0, 0, 0);
        }
        sbm_apply_orientation_locked(sbm_desired_orient_code_locked(NO), NO);
    } else {
        g_sbPanelExpanded = NO;
        if (r_is_objc_ptr(g_sbPanelShadowWrap)) {
            r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 1, 0, 0, 0);
        }
        if (r_is_objc_ptr(g_sbIconBtn)) {
            r_msg2_main(g_sbIconBtn, "setHidden:", 0, 0, 0, 0);
        }
        sbm_apply_orientation_locked(sbm_desired_orient_code_locked(NO), NO);
    }
    g_sbFastUntilUS = sbm_now_us() + 1000000ULL;
}

static void sbm_handle_pan_locked(uint64_t pan, NSInteger targetTag) {
    const BOOL isIcon = (targetTag == kSBTagIconBtn);
    const BOOL isHeader = (targetTag == kSBTagPanelHeader);
    if ((!isIcon && !isHeader) || !r_is_objc_ptr(pan) || !r_is_objc_ptr(g_sbMenuRoot)) return;
    if (isIcon && (!r_is_objc_ptr(g_sbIconBtn) || ESPPrefsBool(@"LockMenuIcon", NO))) return;
    if (isHeader && !r_is_objc_ptr(g_sbPanelShadowWrap)) return;

    NSInteger state = (NSInteger)r_msg2_main(pan, "state", 0, 0, 0, 0);
    if (state != UIGestureRecognizerStateBegan &&
        state != UIGestureRecognizerStateChanged &&
        state != UIGestureRecognizerStateEnded &&
        state != UIGestureRecognizerStateCancelled &&
        state != UIGestureRecognizerStateFailed) {
        return;
    }
    const BOOL active = (state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged);
    if (isIcon) g_iconPan.dragging = active;
    else        g_headerPan.dragging = active;

    double delta[2] = { 0.0, 0.0 };
    if (r_msg2_main_struct_ret(pan, "translationInView:", delta, sizeof(delta),
                               &g_sbMenuRoot, sizeof(g_sbMenuRoot), NULL,0,NULL,0,NULL,0)) {
        double z[2] = { 0.0, 0.0 };
        r_msg2_main_raw(pan, "setTranslation:inView:",
                        z, sizeof(z), &g_sbMenuRoot, sizeof(g_sbMenuRoot), NULL,0,NULL,0);
    }
    if (!isfinite(delta[0]) || !isfinite(delta[1])) {
        delta[0] = 0.0;
        delta[1] = 0.0;
    }

    if (isIcon) {
        if (!g_loggedPanOnce) {
            g_loggedPanOnce = YES;
            NSLog(@"[SBMenu] icon pan st=%ld d=(%.1f,%.1f) cur=(%.1f,%.1f)",
                  (long)state, delta[0], delta[1], g_iconCenter.x, g_iconCenter.y);
        }
        CGPoint next = sbm_clamp_icon_point(CGPointMake(g_iconCenter.x + delta[0], g_iconCenter.y + delta[1]));
        sbm_set_icon_center_fast(next);

        if (!active) {
            g_iconPan.dragging = NO;
            ESPPrefsSetFloat(@"FloatingMenuBtnX", (float)(next.x - kSBMenuIconSize * 0.5));
            ESPPrefsSetFloat(@"FloatingMenuBtnY", (float)(next.y - kSBMenuIconSize * 0.5));
            ESPPrefsSync();
        }
    } else {
        if (!g_loggedPanelPanOnce) {
            g_loggedPanelPanOnce = YES;
            NSLog(@"[SBMenu] panel pan st=%ld d=(%.1f,%.1f) cur=(%.1f,%.1f)",
                  (long)state, delta[0], delta[1], g_panelCenter.x, g_panelCenter.y);
        }
        CGPoint next = sbm_clamp_panel_point(CGPointMake(g_panelCenter.x + delta[0], g_panelCenter.y + delta[1]));
        sbm_set_panel_center_fast(next);

        if (!active) {
            g_headerPan.dragging = NO;
            ESPPrefsSetFloat(@"FloatingPanelCenterX", (float)next.x);
            ESPPrefsSetFloat(@"FloatingPanelCenterY", (float)next.y);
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
    if (tag >= kSBTagTabBase && tag < kSBTagTabBase + SBMenuTabCount) {
        sbm_select_tab_locked((SBMenuTab)(tag - kSBTagTabBase));
        return;
    }
    if (tag == kSBTagSkinCaptureBtn) {
        CosmeticRequestCapture();
        g_sbFastUntilUS = sbm_now_us() + 1200000ULL;
        return;
    }
    if (tag == kSBTagSkinPasteBtn) {
        CosmeticImportFromPasteboard();
        sbm_sync_skin_labels_locked();
        return;
    }
    if (tag == kSBTagSkinApplyBtn) {
        CosmeticRequestApply();
        sbm_sync_tab_controls_locked(SBMenuTabSkin);
        ESPSyncFromPrefs();
        g_sbFastUntilUS = sbm_now_us() + 1200000ULL;
        return;
    }
    if (tag == kSBTagSkinRestoreBtn) {
        CosmeticRequestRestore();
        sbm_sync_tab_controls_locked(SBMenuTabSkin);
        ESPSyncFromPrefs();
        g_sbFastUntilUS = sbm_now_us() + 1200000ULL;
        return;
    }
    if (tag == kSBTagSkinScanBtn) {
        CosmeticRequestScanCatalog();
        g_sbFastUntilUS = sbm_now_us() + 2000000ULL;
        return;
    }
    if (tag == kSBTagSkinPrevBtn) {
        if (g_sbSkinPage > 0) g_sbSkinPage--;
        sbm_invalidate_all_tabs_locked(YES);
        sbm_select_tab_locked(SBMenuTabSkin);
        g_sbFastUntilUS = sbm_now_us() + 750000ULL;
        return;
    }
    if (tag == kSBTagSkinNextBtn) {
        g_sbSkinPage++;
        sbm_invalidate_all_tabs_locked(YES);
        sbm_select_tab_locked(SBMenuTabSkin);
        g_sbFastUntilUS = sbm_now_us() + 750000ULL;
        return;
    }
    if (tag >= kSBTagSkinItemBase && tag < kSBTagSkinItemBase + kSBSkinPageSize) {
        NSInteger idx = tag - kSBTagSkinItemBase;
        if (idx >= 0 && idx < (NSInteger)g_sbSkinPageItems.count) {
            NSDictionary *item = g_sbSkinPageItems[idx];
            NSInteger sl = [item[@"slot"] integerValue];
            CosmeticApplyCatalogItem(item, sl == 12);
            ESPSyncFromPrefs();
            sbm_sync_tab_controls_locked(SBMenuTabSkin);
            g_sbFastUntilUS = sbm_now_us() + 1200000ULL;
        }
        return;
    }
}

static void sbm_handle_control_event_locked(SBControlBinding *b) {
    if (!b || !r_is_objc_ptr(b->control)) return;
    uint64_t sender = b->control;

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
        g_sbFastUntilUS = sbm_now_us() + 750000ULL;
    } else if (b->kind == SBRowSegment) {
        NSInteger segIdx = (NSInteger)r_msg2_main(sender, "selectedSegmentIndex", 0, 0, 0, 0);
        NSString *k = [NSString stringWithUTF8String:b->key];
        if ([k isEqualToString:@"AppLanguage"]) {
            ESPPrefsSetBool(k, segIdx == 1);
            ESPPrefsSync();
            sbm_refresh_theme_and_sidebar_locked();
            sbm_invalidate_all_tabs_locked(YES);
            sbm_select_tab_locked(g_activeTab);
            g_sbNextPrebuildUS = sbm_now_us() + 250000ULL;
        } else if ([k isEqualToString:@"AppThemeMode"]) {
            ESPPrefsSetFloat(k, (float)segIdx);
            ESPPrefsSync();
            MDThemeNotifyChanged();
            sbm_refresh_theme_and_sidebar_locked();
            sbm_invalidate_all_tabs_locked(YES);
            sbm_select_tab_locked(g_activeTab);
            g_sbNextPrebuildUS = sbm_now_us() + 250000ULL;
        } else if ([k isEqualToString:@"SkinCatalogCat"]) {
            ESPPrefsSetFloat(k, (float)segIdx);
            ESPPrefsSync();
            g_sbSkinPage = 0;
            sbm_invalidate_all_tabs_locked(YES);
            sbm_select_tab_locked(SBMenuTabSkin);
            g_sbNextPrebuildUS = sbm_now_us() + 250000ULL;
        } else {
            ESPPrefsSetFloat(k, (float)segIdx);
            ESPPrefsSync();
            ESPSyncFromPrefs();
        }
    }
}

static void sbm_drain_events_locked(void) {
    if (!r_is_objc_ptr(g_sbEventQueue) || !sbm_session_ok()) return;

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

        if (obj == g_sbIconPanObj) {
            lastPanIcon = obj;
            continue;
        }
        if (obj == g_sbHeaderPanObj || obj == g_sbSidebarPanObj) {
            lastPanHeader = obj;
            continue;
        }

        BOOL isPan = (r_is_objc_ptr(panCls) && selIsKind &&
                      (r_msg2_main(obj, "isKindOfClass:", panCls, 0, 0, 0) & 0xFF) != 0);
        if (isPan) {
            uint64_t v = r_msg2_main(obj, "view", 0, 0, 0, 0);
            NSInteger vt = r_is_objc_ptr(v) ? (NSInteger)r_msg2_main(v, "tag", 0, 0, 0, 0) : 0;
            if (vt == kSBTagIconBtn) lastPanIcon = obj;
            else if (vt == kSBTagPanelHeader) lastPanHeader = obj;
            continue;
        }

        BOOL dup = NO;
        for (int k = 0; k < seenCount; k++) {
            if (seenControls[k] == obj) { dup = YES; break; }
        }
        if (!dup && seenCount < 24) {
            seenControls[seenCount++] = obj;
        }
    }

    if (lastPanIcon) {
        sbm_handle_pan_locked(lastPanIcon, kSBTagIconBtn);
    }
    if (lastPanHeader) {
        sbm_handle_pan_locked(lastPanHeader, kSBTagPanelHeader);
    }

    for (int i = 0; i < seenCount; i++) {
        uint64_t ctrl = seenControls[i];
        if (ctrl == g_sbIconBtn) {
            sbm_handle_button_tap_locked(kSBTagIconBtn);
            continue;
        }
        if (ctrl == g_sbCloseBtn) {
            sbm_handle_button_tap_locked(kSBTagCloseBtn);
            continue;
        }
        BOOL matchedTab = NO;
        for (int t = 0; t < SBMenuTabCount; t++) {
            if (ctrl == g_sbTabBtns[t]) {
                sbm_handle_button_tap_locked(kSBTagTabBase + t);
                matchedTab = YES;
                break;
            }
        }
        if (matchedTab) continue;

        SBControlBinding *matchedBinding = NULL;
        for (int bi = 0; bi < g_bindingCount; bi++) {
            if (g_bindings[bi].control == ctrl) {
                matchedBinding = &g_bindings[bi];
                break;
            }
        }
        if (matchedBinding) {
            sbm_handle_control_event_locked(matchedBinding);
        } else {
            NSInteger tag = (NSInteger)r_msg2_main(ctrl, "tag", 0, 0, 0, 0);
            if (tag > 0 && tag < kSBTagSwitchBase) {
                sbm_handle_button_tap_locked(tag);
            }
        }
    }

    sbm_release_main(copy);
}

static void sbm_poll_step(void) {
    if (!g_sbMenuLoopRunning || !g_sbMenuUp) return;

    const BOOL draggingNow = (g_iconPan.dragging || g_headerPan.dragging);
    if (!draggingNow) {
        if (!SBoardTryIoLock()) return;
    } else {
        BOOL got = NO;
        for (int i = 0; i < 4; i++) {
            if (SBoardTryIoLock()) { got = YES; break; }
            usleep(1000);
        }
        if (!got) return;
    }

    uint32_t prevSettle = r_settle_us(20);
    @try {
        if (!sbm_session_ok() || !g_sbMenuUp || !r_is_objc_ptr(g_sbMenuWin)) {
            return;
        }
        const uint64_t qcnt = sbm_fast_queue_count_locked();
        if (qcnt > 0) {
            sbm_drain_events_locked();
            g_sbFastUntilUS = sbm_now_us() + 750000ULL;
        } else if (!g_iconPan.dragging && !g_headerPan.dragging &&
                   !sbm_prebuild_all_done_locked() &&
                   sbm_now_us() >= g_sbNextPrebuildUS) {
            // Spaced 250ms background slice so overlay rendering keeps top priority.
            sbm_prebuild_step_locked();
            g_sbNextPrebuildUS = sbm_now_us() + 250000ULL;
        }

        if (g_sbPanelExpanded && g_activeTab == SBMenuTabSkin &&
            CosmeticStatusRevision() != g_sbSkinSyncedRev) {
            if (CosmeticCatalogTotalCount() != g_sbSkinLastCatalogCount) {
                sbm_invalidate_all_tabs_locked(YES);
                sbm_select_tab_locked(SBMenuTabSkin);
            } else {
                sbm_sync_tab_controls_locked(SBMenuTabSkin);
            }
        }

        int wantOrient = sbm_desired_orient_code_locked(NO);
        if (wantOrient != g_curOrientCode) {
            sbm_apply_orientation_locked(wantOrient, NO);
        }

        BOOL wantStreamer = ESPPrefsStreamerEnabled();
        if ((int)wantStreamer != g_appliedCaptureHidden) {
            SBoardMenuSyncCaptureHiddenLocked(wantStreamer);
            g_appliedCaptureHidden = wantStreamer ? 1 : 0;
        }
        BOOL wantMenuVisible = ESPPrefsBool(@"ShowFloatingMenu", YES);
        const uint64_t dmNowUS = sbm_now_us();
        if (dmNowUS >= g_nextMenuDeadmanUS) {
            sbm_arm_deadman_locked(YES);
            SBoardKickWinDeadmanLocked(YES);
        }
        if ((int)wantMenuVisible != g_appliedMenuVisible) {
            SBoardMenuSyncVisibleLocked(wantMenuVisible);
        }
    } @finally {
        r_settle_us(prevSettle);
        SBoardUnlockIoLock();
    }

    // 3-tier timer cadence: 14ms active drag, 35ms open/burst, 180ms collapsed idle.
    const BOOL nowDrag = (g_iconPan.dragging || g_headerPan.dragging);
    const int wantTier = nowDrag ? 2 : ((g_sbPanelExpanded || sbm_now_us() < g_sbFastUntilUS) ? 1 : 0);
    if (wantTier != g_sbCadenceTier && g_sbMenuTimer) {
        g_sbCadenceTier = wantTier;
        uint64_t interval = (wantTier == 2) ? (14ULL * NSEC_PER_MSEC)
                          : (wantTier == 1) ? (35ULL * NSEC_PER_MSEC)
                                            : (180ULL * NSEC_PER_MSEC);
        uint64_t leeway   = (wantTier == 2) ? (2ULL * NSEC_PER_MSEC)
                          : (wantTier == 1) ? (4ULL * NSEC_PER_MSEC)
                                            : (20ULL * NSEC_PER_MSEC);
        dispatch_source_set_timer(g_sbMenuTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval,
                                  leeway);
    }
}

void SBoardMenuBuildLocked(uint64_t windowScene, const double bounds[4]) {
    if (!sbm_session_ok()) return;

    sbm_start_orient_observer();

    uint32_t prevSettle = r_settle_us(20);
    @try {
        if (r_is_objc_ptr(g_sbMenuWin)) {
            g_sbMenuUp = YES;
            sbm_apply_orientation_locked(sbm_desired_orient_code_locked(YES), YES);
            SBoardMenuSyncVisibleLocked(ESPPrefsBool(@"ShowFloatingMenu", YES));
            return;
        }

        if (bounds && bounds[2] > 1.0 && bounds[3] > 1.0) {
            g_portW = MIN(bounds[2], bounds[3]);
            g_portH = MAX(bounds[2], bounds[3]);
        }

        uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
        if (!r_is_objc_ptr(app)) return;
        g_sbApp = app;

        // Detach any orphaned SpringBoard menu window left from an earlier session.
        uint64_t assocKey = r_sel("mdSbMenuWindow");
        if (assocKey) {
            uint64_t prevWin = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject", app, assocKey, 0,0,0,0,0,0);
            if (r_is_objc_ptr(prevWin)) {
                uint64_t dmKey = r_sel("mdSbMenuDeadman");
                if (dmKey) {
                    uint64_t prevDm = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject", prevWin, dmKey, 0,0,0,0,0,0);
                    uint64_t invokeSel = r_sel("invoke");
                    uint64_t nsobjCls = r_class("NSObject");
                    if (r_is_objc_ptr(prevDm) && invokeSel && r_is_objc_ptr(nsobjCls)) {
                        r_msg2_main(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                                    prevDm, invokeSel, 0, 0);
                    }
                    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", prevWin, dmKey, 0, 1, 0,0,0,0);
                }
                r_msg2_main(prevWin, "setHidden:", 1, 0, 0, 0);
                r_msg2_main(prevWin, "setUserInteractionEnabled:", 0, 0, 0, 0);
                if (r_responds_main(prevWin, "setWindowScene:")) {
                    r_msg2_main(prevWin, "setWindowScene:", 0, 0, 0, 0);
                }
                r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", app, assocKey, 0, 1, 0,0,0,0);
            }
        }

        // Ensure a valid UIWindowScene before initializing SBFTouchPassThroughWindow:
        // on iOS 27.2, -[SBFTouchPassThroughWindow initWithFrame:] throws NSException.
        if (!r_is_objc_ptr(windowScene)) {
            uint64_t keyWin = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
            if (r_is_objc_ptr(keyWin)) {
                windowScene = r_msg2_main(keyWin, "windowScene", 0, 0, 0, 0);
            }
            if (!r_is_objc_ptr(windowScene)) {
                uint64_t scenes = r_msg2_main(app, "connectedScenes", 0, 0, 0, 0);
                uint64_t arr = r_is_objc_ptr(scenes) ? r_msg2_main(scenes, "allObjects", 0, 0, 0, 0) : 0;
                uint64_t cnt = r_is_objc_ptr(arr) ? r_msg2_main(arr, "count", 0, 0, 0, 0) : 0;
                uint64_t clsWS = r_class("UIWindowScene");
                for (uint64_t si = 0; si < cnt && si < 16; si++) {
                    uint64_t cand = r_msg2_main(arr, "objectAtIndex:", si, 0, 0, 0);
                    if (!r_is_objc_ptr(cand)) continue;
                    if (r_is_objc_ptr(clsWS) && !r_msg2_main(cand, "isKindOfClass:", clsWS, 0, 0, 0)) continue;
                    if (!r_is_objc_ptr(windowScene)) windowScene = cand;
                    if (r_msg2_main(cand, "activationState", 0, 0, 0, 0) == 0) {
                        windowScene = cand;
                        break;
                    }
                }
            }
        }
        g_sbWindowScene = windowScene;

        uint64_t clsPassWin = r_class("SBFTouchPassThroughWindow");
        uint64_t clsPassView = r_class("SBFTouchPassThroughView");
        g_canFullPassThrough = (r_is_objc_ptr(clsPassWin) && r_is_objc_ptr(clsPassView));

        const char *viewClass = r_is_objc_ptr(clsPassView) ? "SBFTouchPassThroughView" : "UIView";

        uint64_t win = 0;
        if (r_is_objc_ptr(clsPassWin) && r_is_objc_ptr(windowScene)) {
            uint64_t passAlloc = r_msg2_main(clsPassWin, "alloc", 0, 0, 0, 0);
            if (r_is_objc_ptr(passAlloc)) {
                win = r_msg2_main(passAlloc, "initWithWindowScene:", windowScene, 0, 0, 0);
            }
        }
        if (!r_is_objc_ptr(win)) {
            uint64_t uiWinCls = r_class("UIWindow");
            if (r_is_objc_ptr(uiWinCls) && r_is_objc_ptr(windowScene)) {
                uint64_t wAlloc = r_msg2_main(uiWinCls, "alloc", 0, 0, 0, 0);
                if (r_is_objc_ptr(wAlloc)) {
                    win = r_msg2_main(wAlloc, "initWithWindowScene:", windowScene, 0, 0, 0);
                }
            }
            if (!r_is_objc_ptr(win)) {
                win = sbm_alloc_init_frame("UIWindow", CGRectMake(0, 0, g_portW, g_portH));
                g_canFullPassThrough = NO;
            }
        }
        if (!r_is_objc_ptr(win)) return;

        sbm_set_frame(win, CGRectMake(0, 0, g_portW, g_portH));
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

        if (assocKey) {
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

        g_curOrientCode = 3;
        g_rootW = g_portH;
        g_rootH = g_portW;

        double ix = ESPPrefsFloat(@"FloatingMenuBtnX", 18.0f);
        double iy = ESPPrefsFloat(@"FloatingMenuBtnY", 120.0f);
        g_iconCenter = sbm_clamp_icon_point(CGPointMake(ix + kSBMenuIconSize * 0.5, iy + kSBMenuIconSize * 0.5));

        uint64_t iconBtn = sbm_alloc_init_frame("UIButton", CGRectMake(ix, iy, kSBMenuIconSize, kSBMenuIconSize));
        if (r_is_objc_ptr(iconBtn)) {
            BOOL light = sbm_is_light();
            double ar, ag, ab;
            sbm_current_accent(&ar, &ag, &ab);

            uint64_t il = r_msg2_main(iconBtn, "layer", 0, 0, 0, 0);
            sbm_set_corner(il, kSBMenuIconCorner, YES);
            sbm_set_border(il, 1.25, ar, ag, ab, 0.72);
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

            r_msg2_main(iconBtn, "setUserInteractionEnabled:", 1, 0, 0, 0);
            r_msg2_main(iconBtn, "setTag:", (uint64_t)kSBTagIconBtn, 0, 0, 0);
            sbm_hook_target(iconBtn, UIControlEventTouchUpInside);
            g_sbIconPanObj = sbm_attach_pan(iconBtn);
            r_msg2_main(root, "addSubview:", iconBtn, 0, 0, 0);
            g_sbIconBtn = iconBtn;
        }

        g_sbMenuUp = YES;
        g_sbPanelExpanded = NO;
        g_sbNextPrebuildUS = sbm_now_us() + 300000ULL;
        sbm_sync_window_interface_style_locked(sbm_is_light());
        sbm_apply_orientation_locked(sbm_desired_orient_code_locked(YES), YES);

        BOOL hideCap = ESPPrefsStreamerEnabled();
        SBoardMenuSyncCaptureHiddenLocked(hideCap);
        g_appliedCaptureHidden = hideCap ? 1 : 0;
        SBoardMenuSyncVisibleLocked(ESPPrefsBool(@"ShowFloatingMenu", YES));
        sbm_arm_deadman_locked(YES);

        NSLog(@"[SBMenu] Native UIKit menu live in SpringBoard (win=0x%llx pt=%d orient=%d)",
              (unsigned long long)g_sbMenuWin, (int)g_canFullPassThrough, g_curOrientCode);
    } @finally {
        r_settle_us(prevSettle);
    }
}

void SBoardMenuSyncCaptureHiddenLocked(BOOL hide) {
    if (!r_is_objc_ptr(g_sbMenuWin) || !sbm_session_ok()) return;
    uint64_t layer = r_msg2_main(g_sbMenuWin, "layer", 0, 0, 0, 0);
    if (r_is_objc_ptr(layer)) {
        SBoardSetLayerCaptureHiddenLocked(layer, hide);
    }
    g_appliedCaptureHidden = hide ? 1 : 0;
}

void SBoardMenuSyncVisibleLocked(BOOL visible) {
    if (!r_is_objc_ptr(g_sbMenuWin) || !sbm_session_ok()) return;
    if (!visible && g_sbPanelExpanded) {
        sbm_set_expanded_locked(NO);
    }
    r_msg2_main(g_sbMenuWin, "setUserInteractionEnabled:", visible ? 1 : 0, 0, 0, 0);
    r_msg2_main(g_sbMenuWin, "setHidden:", visible ? 0 : 1, 0, 0, 0);
    g_appliedMenuVisible = visible ? 1 : 0;
}

void SBoardMenuForgetLocalStateEx(BOOL allowRemote) {
    const BOOL canRemote = allowRemote && sbm_session_ok();
    g_sbCountSel = 0;
    g_sbHasFrontOrient = -1;
    g_sbHasActiveOrient = -1;
    g_sbHasSceneOrient = -1;
    g_sbNextPrebuildUS = 0;
    g_iconPan.dragging = NO;
    g_headerPan.dragging = NO;
    g_loggedPanOnce = NO;
    g_loggedPanelPanOnce = NO;
    g_sbIconPanObj = 0;
    g_sbHeaderPanObj = 0;
    g_sbSidebarPanObj = 0;
    sbm_invalidate_all_tabs_locked(canRemote);
    sbm_clear_style_caches_locked(canRemote);

    if (canRemote) {
        if (r_is_objc_ptr(g_sbMenuDeadmanInv)) {
            uint64_t invokeSel = r_sel("invoke");
            uint64_t nsobjCls = r_class("NSObject");
            if (invokeSel && r_is_objc_ptr(nsobjCls)) {
                r_msg2_main(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                            g_sbMenuDeadmanInv, invokeSel, 0, 0);
            }
            sbm_release_main(g_sbMenuDeadmanInv);
        }
        sbm_release_main(g_sbMenuDeadmanCancelInv);
        sbm_release_main(g_sbMenuDeadmanArmInv);
        sbm_release_main(g_sbMenuDeadmanModes);
        if (g_sbMenuDeadmanArgBuf) {
            r_dlsym_call(R_TIMEOUT, "free", g_sbMenuDeadmanArgBuf, 0, 0, 0, 0, 0, 0, 0);
        }
        sbm_release_main(g_sbIconBtn);
        sbm_release_main(g_sbIconBlur);
        sbm_release_main(g_sbLogoImage);
        sbm_release_main(g_sbPanelShadowWrap);
        sbm_release_main(g_sbPanelView);
        sbm_release_main(g_sbPanelBlur);
        sbm_release_main(g_sbPanelHeader);
        sbm_release_main(g_sbHeaderGrip);
        sbm_release_main(g_sbHeaderTitle);
        sbm_release_main(g_sbCloseBtn);
        sbm_release_main(g_sbSidebar);
        for (int i = 0; i < SBMenuTabCount; i++) {
            sbm_release_main(g_sbTabBtns[i]);
            g_sbTabBtns[i] = 0;
        }
        sbm_release_main(g_sbSkinStatusLbl);
        sbm_release_main(g_sbSkinSummaryLbl);
        sbm_release_main(g_sbMenuRoot);
        sbm_release_main(g_sbEventQueue);
        sbm_release_main(g_sbMenuWin);
    }
    g_sbApp = 0;
    g_sbWindowScene = 0;
    g_sbMenuWin = 0;
    g_sbMenuDeadmanInv = 0;
    g_sbMenuDeadmanCancelInv = 0;
    g_sbMenuDeadmanArmInv = 0;
    g_sbMenuDeadmanModes = 0;
    g_sbMenuDeadmanArgBuf = 0;
    g_nextMenuDeadmanUS = 0;
    g_lastMenuDeadmanUS = 0;
    g_sbMenuRoot = 0;
    g_sbEventQueue = 0;
    g_sbIconBtn = 0;
    g_sbIconBlur = 0;
    g_sbLogoImage = 0;
    g_sbPanelShadowWrap = 0;
    g_sbPanelView = 0;
    g_sbPanelBlur = 0;
    g_sbPanelHeader = 0;
    g_sbHeaderGrip = 0;
    g_sbHeaderTitle = 0;
    g_sbCloseBtn = 0;
    g_sbSidebar = 0;
    g_sbSkinStatusLbl = 0;
    g_sbSkinSummaryLbl = 0;
    g_sbSkinSyncedRev = 0;
    for (int i = 0; i < SBMenuTabCount; i++) g_sbTabBtns[i] = 0;
    g_sbPanelBuilt = NO;
    g_sbPanelExpanded = NO;
    g_sbMenuUp = NO;
    g_appliedCaptureHidden = -1;
    g_appliedMenuVisible = -1;
    g_nextSbOrientPollUS = 0;
    g_panelScale = 1.0;
}

void SBoardMenuForgetLocalState(void) {
    SBoardMenuForgetLocalStateEx(NO);
}

void SBoardMenuTeardownLocked(void) {
    if (sbm_session_ok() && r_is_objc_ptr(g_sbMenuWin)) {
        sbm_arm_deadman_locked(NO);
        uint64_t dmKey = r_sel("mdSbMenuDeadman");
        if (dmKey) {
            r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", g_sbMenuWin, dmKey, 0, 1, 0,0,0,0);
        }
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
    SBoardMenuForgetLocalStateEx(YES);
}

void SBoardMenuStartLoop(void) {
    sbm_start_orient_observer();
    pthread_mutex_lock(&g_sbMenuStateLock);
    if (!g_sbMenuQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_DEFAULT, 0);
        g_sbMenuQueue = dispatch_queue_create("com.md.sb.menu", attr);
    }
    if (g_sbMenuLoopRunning && g_sbMenuTimer) {
        pthread_mutex_unlock(&g_sbMenuStateLock);
        return;
    }
    g_sbMenuLoopRunning = YES;
    g_sbCadenceTier = 0;
    if (g_sbMenuTimer) {
        dispatch_source_cancel(g_sbMenuTimer);
        g_sbMenuTimer = nil;
    }
    g_sbMenuTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_sbMenuQueue);
    if (g_sbMenuTimer) {
        uint64_t interval = 100ULL * NSEC_PER_MSEC;
        dispatch_source_set_timer(g_sbMenuTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval,
                                  12ULL * NSEC_PER_MSEC);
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
