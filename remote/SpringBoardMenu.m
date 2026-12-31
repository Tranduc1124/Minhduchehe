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

static const CGFloat kSBMenuIconSize = 56.0f;
static const CGFloat kSBMenuIconCorner = 14.0f;
static const CGFloat kSBPanelMaxW = 544.0f;
static const CGFloat kSBPanelMaxH = 322.0f;
static const CGFloat kSBHeaderH = 50.0f;
static const CGFloat kSBSidebarW = 112.0f;

typedef NS_ENUM(NSInteger, SBMenuTab) {
    SBMenuTabESP = 0,
    SBMenuTabAim = 1,
    SBMenuTabSetting = 2,
    SBMenuTabCount = 3
};

enum {
    kSBTagIconBtn      = 1001,
    kSBTagPanelHeader  = 1010,
    kSBTagCloseBtn     = 1011,
    kSBTagCollapseBtn  = 1012,
    kSBTagTabBase      = 1100, // +0..2
    kSBTagSwitchBase   = 2000, // +idx
    kSBTagSliderBase   = 3000, // +idx
    kSBTagSegBase      = 4000, // +idx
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
    uint64_t inv;
    uint64_t argBuf;
    uint64_t retBuf;
} SBMCachedInv;

typedef struct {
    uint64_t pan;
    SBMCachedInv stateInv;
    SBMCachedInv transInv;
    BOOL dragging;
    CGPoint startCenter;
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
static uint64_t g_sbHeaderTitle = 0;
static uint64_t g_sbHeaderBadge = 0;
static uint64_t g_sbCloseBtn = 0;
static uint64_t g_sbSidebar = 0;
static uint64_t g_sbTabBtns[SBMenuTabCount] = { 0, 0, 0 };

// Per-tab cached scroll containers (built once lazily, switched via setHidden:).
static uint64_t g_sbTabScrolls[SBMenuTabCount] = { 0, 0, 0 };
static uint64_t g_sbTabContents[SBMenuTabCount] = { 0, 0, 0 };
static BOOL     g_sbTabBuilt[SBMenuTabCount] = { NO, NO, NO };
static uint64_t g_sbActiveBuildContent = 0;

// Cached NSInvocations for fast queue checks, orientation queries, and smooth drag.
static uint64_t g_sbPerformMainSel = 0;
static uint64_t g_sbInvokeSel = 0;
static uint64_t g_sbGetRetSel = 0;
static SBMCachedInv g_sbCountInv = { 0, 0, 0 };
static SBMCachedInv g_sbLastObjInv = { 0, 0, 0 };
static SBMCachedInv g_sbFirstObjInv = { 0, 0, 0 };
static SBMCachedInv g_sbRemoveAllInv = { 0, 0, 0 };
static SBMCachedInv g_sbOrientInv = { 0, 0, 0 };
static SBMCachedInv g_sbSceneOrientInv = { 0, 0, 0 };
static SBMCachedInv g_sbIconCenterInv = { 0, 0, 0 };
static SBMCachedInv g_sbPanelCenterInv = { 0, 0, 0 };
static SBMFastPan g_iconPan = { 0 };
static SBMFastPan g_headerPan = { 0 };
static BOOL g_loggedPanOnce = NO;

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

static void sbm_ensure_dispatch_sels_locked(void) {
    if (!g_sbPerformMainSel) g_sbPerformMainSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    if (!g_sbInvokeSel)      g_sbInvokeSel      = r_sel("invoke");
    if (!g_sbGetRetSel)      g_sbGetRetSel      = r_sel("getReturnValue:");
}

static BOOL sbm_write_remote_verified(uint64_t dst, const void *src, size_t len) {
    if (!dst || !src || len == 0) return NO;
    uint8_t stackRead[64];
    void *rbuf = (len <= sizeof(stackRead)) ? stackRead : malloc(len);
    if (!rbuf) return NO;

    BOOL ok = NO;
    for (int attempt = 0; attempt < 4; attempt++) {
        if (attempt > 0) remote_clear_shmem_cache();
        if (!remote_write(dst, src, len)) continue;
        if (remote_read(dst, rbuf, len) && memcmp(rbuf, src, len) == 0) {
            ok = YES;
            break;
        }
    }
    if (rbuf != stackRead) free(rbuf);
    return ok;
}

static BOOL sbm_cached_inv_init(SBMCachedInv *c, uint64_t target, const char *selName,
                                const void *initArg, size_t argSize, size_t retSize) {
    if (!c || !r_is_objc_ptr(target) || !selName || !sbm_session_ok()) return NO;
    if (r_is_objc_ptr(c->inv)) return YES;

    uint64_t sel = r_sel(selName);
    if (!sel) return NO;
    uint64_t sig = r_msg(target, r_sel("methodSignatureForSelector:"), sel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return NO;
    sig = sbm_retain(sig);

    uint64_t NSInv = r_class("NSInvocation");
    if (!r_is_objc_ptr(NSInv)) {
        sbm_release_main(sig);
        return NO;
    }
    uint64_t inv = r_msg(NSInv, r_sel("invocationWithMethodSignature:"), sig, 0, 0, 0);
    sbm_release_main(sig);
    if (!r_is_objc_ptr(inv)) return NO;
    inv = sbm_retain(inv);

    r_msg2(inv, "setTarget:", target, 0, 0, 0);
    r_msg2(inv, "setSelector:", sel, 0, 0, 0);

    uint64_t argBuf = 0;
    if (argSize > 0) {
        size_t allocLen = (argSize > 8) ? argSize : 8;
        argBuf = r_dlsym_call(R_TIMEOUT, "malloc", (uint64_t)allocLen, 0,0,0,0,0,0,0);
        if (!argBuf) {
            r_msg2(inv, "release", 0, 0, 0, 0);
            return NO;
        }
        uint8_t zero[64];
        memset(zero, 0, sizeof(zero));
        if (initArg) {
            size_t cp = (argSize <= sizeof(zero)) ? argSize : sizeof(zero);
            memcpy(zero, initArg, cp);
        }
        size_t wlen = (allocLen <= sizeof(zero)) ? allocLen : sizeof(zero);
        if (!sbm_write_remote_verified(argBuf, zero, wlen)) {
            r_dlsym_call(R_TIMEOUT, "free", argBuf, 0,0,0,0,0,0,0);
            r_msg2(inv, "release", 0, 0, 0, 0);
            return NO;
        }
        r_msg2(inv, "setArgument:atIndex:", argBuf, 2, 0, 0);
    }

    r_msg2(inv, "retainArguments", 0, 0, 0, 0);

    uint64_t retBuf = 0;
    if (retSize > 0) {
        size_t allocLen = (retSize > 8) ? retSize : 8;
        retBuf = r_dlsym_call(R_TIMEOUT, "malloc", (uint64_t)allocLen, 0,0,0,0,0,0,0);
        if (!retBuf) {
            if (argBuf) r_dlsym_call(R_TIMEOUT, "free", argBuf, 0,0,0,0,0,0,0);
            r_msg2(inv, "release", 0, 0, 0, 0);
            return NO;
        }
        remote_write64(retBuf, 0);
    }

    sbm_ensure_dispatch_sels_locked();
    c->inv = inv;
    c->argBuf = argBuf;
    c->retBuf = retBuf;
    return YES;
}

static void sbm_cached_inv_free(SBMCachedInv *c, BOOL allowRemote) {
    if (!c) return;
    if (allowRemote && sbm_session_ok()) {
        if (r_is_objc_ptr(c->inv)) r_msg2(c->inv, "release", 0, 0, 0, 0);
        if (c->argBuf) r_dlsym_call(R_TIMEOUT, "free", c->argBuf, 0,0,0,0,0,0,0);
        if (c->retBuf) r_dlsym_call(R_TIMEOUT, "free", c->retBuf, 0,0,0,0,0,0,0);
    }
    c->inv = 0;
    c->argBuf = 0;
    c->retBuf = 0;
}

static BOOL sbm_cached_inv_invoke_struct(SBMCachedInv *c, BOOL onMain, void *outRet, size_t outSize) {
    if (!c || !r_is_objc_ptr(c->inv) || !sbm_session_ok()) return NO;
    sbm_ensure_dispatch_sels_locked();
    if (onMain) {
        if (!g_sbPerformMainSel || !g_sbInvokeSel) return NO;
        r_msg(c->inv, g_sbPerformMainSel, g_sbInvokeSel, 0, 1, 0);
    } else {
        if (!g_sbInvokeSel) return NO;
        r_msg(c->inv, g_sbInvokeSel, 0, 0, 0, 0);
    }
    if (outRet && outSize > 0 && c->retBuf && g_sbGetRetSel) {
        if (outSize == sizeof(uint64_t)) {
            remote_write64(c->retBuf, 0);
        }
        r_msg(c->inv, g_sbGetRetSel, c->retBuf, 0, 0, 0);
        return remote_read(c->retBuf, outRet, outSize);
    }
    return YES;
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

static void sbm_set_center_direct(uint64_t view, CGPoint p) {
    if (!r_is_objc_ptr(view)) return;
    double pt[2] = { p.x, p.y };
    r_msg2_main_raw(view, "setCenter:", pt, sizeof(pt), NULL, 0, NULL, 0, NULL, 0);
}

static void sbm_set_icon_center_fast(CGPoint p) {
    g_iconCenter = p;
    if (!r_is_objc_ptr(g_sbIconBtn) || !sbm_session_ok()) return;
    double pt[2] = { p.x, p.y };
    if (sbm_cached_inv_init(&g_sbIconCenterInv, g_sbIconBtn, "setCenter:", pt, sizeof(pt), 0) &&
        sbm_write_remote_verified(g_sbIconCenterInv.argBuf, pt, sizeof(pt))) {
        sbm_cached_inv_invoke_struct(&g_sbIconCenterInv, YES, NULL, 0);
        return;
    }
    sbm_set_center_direct(g_sbIconBtn, p);
}

static void sbm_set_panel_center_fast(CGPoint p) {
    g_panelCenter = p;
    if (!r_is_objc_ptr(g_sbPanelShadowWrap) || !sbm_session_ok()) return;
    double pt[2] = { p.x, p.y };
    if (sbm_cached_inv_init(&g_sbPanelCenterInv, g_sbPanelShadowWrap, "setCenter:", pt, sizeof(pt), 0) &&
        sbm_write_remote_verified(g_sbPanelCenterInv.argBuf, pt, sizeof(pt))) {
        sbm_cached_inv_invoke_struct(&g_sbPanelCenterInv, YES, NULL, 0);
        return;
    }
    sbm_set_center_direct(g_sbPanelShadowWrap, p);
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

static void sbm_attach_pan(uint64_t view, SBMFastPan *outPan) {
    if (!r_is_objc_ptr(view) || !r_is_objc_ptr(g_sbEventQueue) || !outPan) return;
    memset(outPan, 0, sizeof(*outPan));
    uint64_t clsPan = r_class("UIPanGestureRecognizer");
    uint64_t selAdd = r_sel("addObject:");
    if (!r_is_objc_ptr(clsPan) || !selAdd) return;
    uint64_t obj = r_msg2_main(clsPan, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return;
    uint64_t pan = r_msg2_main(obj, "initWithTarget:action:", g_sbEventQueue, selAdd, 0, 0);
    if (r_is_objc_ptr(pan)) {
        r_msg2_main(pan, "setCancelsTouchesInView:", 1, 0, 0, 0);
        r_msg2_main(pan, "setDelaysTouchesBegan:", 0, 0, 0, 0);
        r_msg2_main(view, "addGestureRecognizer:", pan, 0, 0, 0);
        outPan->pan = pan; // Keep +1 retained until teardown so we can match obj == pan with 0 IPC
        if (r_is_objc_ptr(g_sbMenuRoot)) {
            sbm_cached_inv_init(&outPan->stateInv, pan, "state", NULL, 0, sizeof(NSInteger));
            sbm_cached_inv_init(&outPan->transInv, pan, "translationInView:",
                                &g_sbMenuRoot, sizeof(g_sbMenuRoot), sizeof(double) * 2);
        }
    }
}

static void sbm_free_pan(SBMFastPan *p, BOOL allowRemote) {
    if (!p) return;
    sbm_cached_inv_free(&p->stateInv, allowRemote);
    sbm_cached_inv_free(&p->transInv, allowRemote);
    if (allowRemote && r_is_objc_ptr(p->pan) && sbm_session_ok()) {
        sbm_release_main(p->pan);
    }
    memset(p, 0, sizeof(*p));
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
    bool wrote = remote_write(buf, png.bytes, png.length);
    if (!wrote) {
        remote_clear_shmem_cache();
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
    if (sbm_cached_inv_init(&g_sbCountInv, g_sbEventQueue, "count", NULL, 0, sizeof(uint64_t))) {
        uint64_t cnt = 0;
        if (sbm_cached_inv_invoke_struct(&g_sbCountInv, YES, &cnt, sizeof(cnt))) {
            return cnt;
        }
    }
    return r_msg2_main(g_sbEventQueue, "count", 0, 0, 0, 0);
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
    g_nextSbOrientPollUS = now + (g_sbPanelExpanded ? 180000ULL : 350000ULL);

    if (!r_is_objc_ptr(g_sbOrientInv.inv)) {
        if (r_responds_main(g_sbApp, "_frontMostAppOrientation")) {
            sbm_cached_inv_init(&g_sbOrientInv, g_sbApp, "_frontMostAppOrientation", NULL, 0, sizeof(int64_t));
        } else if (r_responds_main(g_sbApp, "activeInterfaceOrientation")) {
            sbm_cached_inv_init(&g_sbOrientInv, g_sbApp, "activeInterfaceOrientation", NULL, 0, sizeof(int64_t));
        }
    }
    int sbO = 0;
    if (r_is_objc_ptr(g_sbOrientInv.inv)) {
        int64_t val = 0;
        if (sbm_cached_inv_invoke_struct(&g_sbOrientInv, YES, &val, sizeof(val))) {
            if (val >= 1 && val <= 4) sbO = (int)val;
        }
    }

    // Fallback to UIWindowScene.interfaceOrientation if frontMost/active reported 0 or 1.
    if ((sbO == 0 || sbO == 1) && r_is_objc_ptr(g_sbWindowScene)) {
        if (!r_is_objc_ptr(g_sbSceneOrientInv.inv) && r_responds_main(g_sbWindowScene, "interfaceOrientation")) {
            sbm_cached_inv_init(&g_sbSceneOrientInv, g_sbWindowScene, "interfaceOrientation", NULL, 0, sizeof(int64_t));
        }
        if (r_is_objc_ptr(g_sbSceneOrientInv.inv)) {
            int64_t sval = 0;
            if (sbm_cached_inv_invoke_struct(&g_sbSceneOrientInv, YES, &sval, sizeof(sval))) {
                if (sval == 3 || sval == 4) sbO = (int)sval;
                else if (sbO == 0 && (sval >= 1 && sval <= 4)) sbO = (int)sval;
            }
        }
    }
    return sbO;
}

static int sbm_desired_orient_code_locked(BOOL forceQuery) {
    // 1. Live FrontBoardServices observer (tracks frontmost app orientation in real time).
    int fbs = atomic_load(&g_fbsOrient);
    if (atomic_load(&g_fbsHasCallback) && (fbs >= 1 && fbs <= 4)) {
        return fbs;
    }

    // 2. Query SpringBoard's own active / frontmost app interface orientation.
    int sbO = sbm_query_sb_orient_locked(forceQuery);
    if (sbO == 3 || sbO == 4) return sbO;
    if (fbs == 3 || fbs == 4) return fbs;
    if (sbO >= 1 && sbO <= 4) return sbO;
    if (fbs >= 1 && fbs <= 4) return fbs;

    // 3. Final fallback to UIDevice orientation if both FrontBoard & SpringBoard returned 0.
    UIDeviceOrientation dev = [UIDevice currentDevice].orientation;
    if (dev == UIDeviceOrientationLandscapeLeft)  return 3; // Interface LandscapeRight (+M_PI_2)
    if (dev == UIDeviceOrientationLandscapeRight) return 4; // Interface LandscapeLeft  (-M_PI_2)
    if (dev == UIDeviceOrientationPortrait)       return 1;
    if (dev == UIDeviceOrientationPortraitUpsideDown) return 2;
    return g_curOrientCode;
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

static CGPoint sbm_clamp_panel_point(CGPoint pc, double effW, double effH) {
    if (!isfinite(pc.x) || pc.x <= 1.0) pc.x = g_rootW * 0.5;
    if (!isfinite(pc.y) || pc.y <= 1.0) pc.y = g_rootH * 0.5;
    double halfW = effW * 0.5;
    double halfH = effH * 0.5;
    if (pc.x < halfW + 4.0) pc.x = halfW + 4.0;
    if (pc.x > g_rootW - halfW - 4.0) pc.x = g_rootW - halfW - 4.0;
    if (pc.y < halfH + 4.0) pc.y = halfH + 4.0;
    if (pc.y > g_rootH - halfH - 4.0) pc.y = g_rootH - halfH - 4.0;
    return pc;
}

static void sbm_apply_orientation_locked(int code, BOOL force) {
    if (!r_is_objc_ptr(g_sbMenuRoot) || !r_is_objc_ptr(g_sbMenuWin)) return;
    if (code < 1 || code > 4) code = 1;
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
    } else if (code == 2) {
        angle = M_PI;
        g_rootW = g_portW;
        g_rootH = g_portH;
    } else {
        angle = 0.0;
        g_rootW = g_portW;
        g_rootH = g_portH;
    }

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
        sbm_set_panel_center_fast(
            sbm_clamp_panel_point(g_panelCenter, g_panelSize.width * g_panelScale, g_panelSize.height * g_panelScale));
    }

    if (!g_canFullPassThrough) {
        sbm_set_frame(g_sbMenuWin, CGRectMake(0, 0, g_portW, g_portH));
    }
}

static void sbm_add_section_header_locked(const char *title, double *ioY, double contentW, double ar, double ag, double ab) {
    if (!r_is_objc_ptr(g_sbActiveBuildContent)) return;
    uint64_t lbl = sbm_alloc_init_frame("UILabel", CGRectMake(12, *ioY + 2, contentW - 24, 18));
    if (!r_is_objc_ptr(lbl)) return;
    sbm_set_label_text(lbl, title);
    sbm_set_label_font(lbl, 11.0, UIFontWeightBold);
    sbm_set_label_color(lbl, ar, ag, ab, 0.95);
    r_msg2_main(g_sbActiveBuildContent, "addSubview:", lbl, 0, 0, 0);
    sbm_release_main(lbl);
    *ioY += 24.0;
}

static void sbm_add_switch_locked(SBMenuTab tab, const char *en, const char *vi, const char *key, BOOL defVal,
                                  double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    if (g_bindingCount >= SB_MAX_BINDINGS || !r_is_objc_ptr(g_sbActiveBuildContent)) return;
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
                                  double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    if (g_bindingCount >= SB_MAX_BINDINGS || !r_is_objc_ptr(g_sbActiveBuildContent)) return;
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
                                   double *ioY, double contentW, BOOL light, double ar, double ag, double ab) {
    if (g_bindingCount >= SB_MAX_BINDINGS || items.count == 0 || !r_is_objc_ptr(g_sbActiveBuildContent)) return;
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
                                      double *ioY, double contentW, double ar, double ag, double ab) {
    if (!r_is_objc_ptr(g_sbActiveBuildContent)) return;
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

static void sbm_refresh_sidebar_selection_locked(void) {
    if (!g_sbPanelBuilt) return;
    BOOL light = sbm_is_light();
    double ar, ag, ab;
    sbm_current_accent(&ar, &ag, &ab);
    for (int i = 0; i < SBMenuTabCount; i++) {
        uint64_t tb = g_sbTabBtns[i];
        if (!r_is_objc_ptr(tb)) continue;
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

    static const char *const kTabsEN[SBMenuTabCount] = { "ESP", "Aim", "Settings" };
    static const char *const kTabsVI[SBMenuTabCount] = { "ESP", "Ngắm", "Cài đặt" };
    for (int i = 0; i < SBMenuTabCount; i++) {
        uint64_t tb = g_sbTabBtns[i];
        if (!r_is_objc_ptr(tb)) continue;
        sbm_set_btn_title(tb, sbm_loc(kTabsEN[i], kTabsVI[i]));
    }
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
    } else {
        for (int t = 0; t < SBMenuTabCount; t++) {
            g_sbTabScrolls[t] = 0;
            g_sbTabContents[t] = 0;
            g_sbTabBuilt[t] = NO;
        }
    }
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

    BOOL light = sbm_is_light();
    double ar, ag, ab;
    sbm_current_accent(&ar, &ag, &ab);
    double y = 10.0;

    if (tab == SBMenuTabESP) {
        sbm_add_section_header_locked(sbm_loc("OVERLAY", "HIỂN THỊ"), &y, svW, ar, ag, ab);
        sbm_add_switch_locked(tab, "Enable ESP", "Bật ESP", "EnableESP", NO, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Line", "Đường kẻ", "Line", NO, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Box", "Khung hộp", "Box", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Health", "Thanh máu", "Health", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Name", "Tên", "Name", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Distance", "Khoảng cách", "Distance", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Player Count", "Đếm người", "Count", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "ESP Bot", "Bật vẽ BOT", "EspBot", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Check Visible", "Kiểm tra tầm nhìn", "EspCheckVisible", NO, &y, svW, light, ar, ag, ab);
        sbm_add_slider_locked(tab, "ESP Distance", "Tầm xa ESP", "EspDistanceLimit",
                              10.0f, 500.0f, 150.0f, NO, YES, NO, &y, svW, light, ar, ag, ab);
    } else if (tab == SBMenuTabAim) {
        sbm_add_section_header_locked(sbm_loc("AIM", "NGẮM"), &y, svW, ar, ag, ab);
        sbm_add_switch_locked(tab, "FOV Circle", "Vòng FOV", "ShowFovCircle", YES, &y, svW, light, ar, ag, ab);
        sbm_add_slider_locked(tab, "FOV Size", "Kích thước FOV", "FovSize",
                              10.0f, 190.0f, 120.0f, NO, NO, YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Aim Silent", "Aim Silent", "AimSilent", NO, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Kill Game AA", "Tắt hỗ trợ ngắm game", "KillGameAA", YES, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Aim Behind Wall", "Ngắm xuyên tường", "AimBehindWall", NO, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Ignore Knocked", "Bỏ qua đã gục", "AimIgnoreKnock", NO, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Line to Target", "Đường tới mục tiêu", "AimTargetLine", YES, &y, svW, light, ar, ag, ab);
        sbm_add_segment_locked(tab, "Aim Position", "Vị trí ngắm", "AimPos",
                               sbm_is_vi() ? @[@"Đầu", @"Cổ", @"Ngực"] : @[@"Head", @"Neck", @"Chest"],
                               (int)ESPPrefsFloat(@"AimPos", 0.0f),
                               &y, svW, light, ar, ag, ab);
        sbm_add_slider_locked(tab, "Headshot Rate", "Tỉ lệ Headshot", "HeadshotRate",
                              0.0f, 100.0f, 100.0f, YES, NO, NO, &y, svW, light, ar, ag, ab);
        sbm_add_segment_locked(tab, "Target", "Ưu tiên mục tiêu", "AimTargetMode",
                               sbm_is_vi() ? @[@"Tâm", @"Máu thấp", @"Gần nhất"] : @[@"Crosshair", @"Low HP", @"Closest"],
                               (int)ESPPrefsFloat(@"AimTargetMode", 0.0f),
                               &y, svW, light, ar, ag, ab);
        sbm_add_slider_locked(tab, "Aim Distance", "Tầm xa ngắm", "AimDistance",
                              1.0f, 400.0f, 200.0f, NO, YES, NO, &y, svW, light, ar, ag, ab);
    } else {
        sbm_add_section_header_locked(sbm_loc("SETTINGS", "CÀI ĐẶT"), &y, svW, ar, ag, ab);
        sbm_add_switch_locked(tab, "Hide Screenshot/Recording", "Ẩn khi chụp & quay màn hình", "StreamerMode", NO, &y, svW, light, ar, ag, ab);
        sbm_add_switch_locked(tab, "Lock Icon Position", "Khóa vị trí icon", "LockMenuIcon", NO, &y, svW, light, ar, ag, ab);

        sbm_add_segment_locked(tab, "Language", "Ngôn ngữ", "AppLanguage",
                               @[@"English", @"Tiếng Việt"],
                               sbm_is_vi() ? 1 : 0, &y, svW, light, ar, ag, ab);
        sbm_add_segment_locked(tab, "Appearance", "Giao diện", "AppThemeMode",
                               sbm_is_vi() ? @[@"Tự động", @"Tối", @"Sáng"] : @[@"Auto", @"Dark", @"Light"],
                               (int)ESPPrefsFloat(@"AppThemeMode", 0.0f),
                               &y, svW, light, ar, ag, ab);

        sbm_add_action_btn_locked("Minimize to Icon", "Thu gọn thành Icon", kSBTagCollapseBtn, &y, svW, ar, ag, ab);
    }

    sbm_set_frame(ct, CGRectMake(0, 0, svW, y + 12.0));
    double csz[2] = { svW, y + 12.0 };
    r_msg2_main_raw(sv, "setContentSize:", csz, sizeof(csz), NULL, 0, NULL, 0, NULL, 0);
    g_sbTabBuilt[tab] = YES;
    g_sbActiveBuildContent = 0;
}

static void sbm_select_tab_locked(SBMenuTab tab) {
    if (!g_sbPanelBuilt) return;
    if (tab < 0 || tab >= SBMenuTabCount) tab = SBMenuTabESP;
    g_activeTab = tab;
    ESPPrefsSetFloat(@"MenuLastTab", (float)tab);

    if (!g_sbTabBuilt[tab]) {
        sbm_build_tab_locked(tab);
    }
    for (int i = 0; i < SBMenuTabCount; i++) {
        if (r_is_objc_ptr(g_sbTabScrolls[i])) {
            r_msg2_main(g_sbTabScrolls[i], "setHidden:", (i == (int)tab) ? 0 : 1, 0, 0, 0);
        }
    }
    sbm_refresh_sidebar_selection_locked();
}

static void sbm_ensure_panel_built_locked(void) {
    if (g_sbPanelBuilt || !r_is_objc_ptr(g_sbMenuRoot) || !sbm_session_ok()) return;

    double pw = MIN(kSBPanelMaxW, MAX(290.0, g_rootW - 20.0));
    double ph = MIN(kSBPanelMaxH, MAX(240.0, g_rootH - 36.0));
    g_panelSize = CGSizeMake(pw, ph);
    g_panelScale = 1.0;

    double px = ESPPrefsFloat(@"FloatingPanelX", (float)((g_rootW - pw) * 0.5));
    double py = ESPPrefsFloat(@"FloatingPanelY", (float)((g_rootH - ph) * 0.5));
    g_panelCenter = sbm_clamp_panel_point(CGPointMake(px + pw * 0.5, py + ph * 0.5), pw, ph);

    g_sbPanelShadowWrap = sbm_alloc_init_frame("UIView",
        CGRectMake(g_panelCenter.x - pw * 0.5, g_panelCenter.y - ph * 0.5, pw, ph));
    if (!r_is_objc_ptr(g_sbPanelShadowWrap)) return;
    sbm_set_bg_color(g_sbPanelShadowWrap, 0, 0, 0, 0);
    sbm_set_shadow(r_msg2_main(g_sbPanelShadowWrap, "layer", 0,0,0,0), 0.42, 22.0, 0.0, 10.0);
    r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 1, 0, 0, 0);

    double pt[2] = { g_panelCenter.x, g_panelCenter.y };
    sbm_cached_inv_init(&g_sbPanelCenterInv, g_sbPanelShadowWrap, "setCenter:", pt, sizeof(pt), 0);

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
        sbm_attach_pan(g_sbPanelHeader, &g_headerPan);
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

    r_msg2_main(g_sbPanelShadowWrap, "addSubview:", g_sbPanelView, 0, 0, 0);
    r_msg2_main(g_sbMenuRoot, "addSubview:", g_sbPanelShadowWrap, 0, 0, 0);

    g_sbPanelBuilt = YES;
    sbm_refresh_theme_and_sidebar_locked();

    int savedTab = (int)ESPPrefsFloat(@"MenuLastTab", (float)SBMenuTabESP);
    if (savedTab < 0 || savedTab >= SBMenuTabCount) savedTab = SBMenuTabESP;
    sbm_select_tab_locked((SBMenuTab)savedTab);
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
        sbm_apply_orientation_locked(sbm_desired_orient_code_locked(YES), YES);
    } else {
        g_sbPanelExpanded = NO;
        if (r_is_objc_ptr(g_sbPanelShadowWrap)) {
            r_msg2_main(g_sbPanelShadowWrap, "setHidden:", 1, 0, 0, 0);
        }
        if (r_is_objc_ptr(g_sbIconBtn)) {
            r_msg2_main(g_sbIconBtn, "setHidden:", 0, 0, 0, 0);
            sbm_set_alpha(g_sbIconBtn, 1.0);
        }
        sbm_apply_orientation_locked(sbm_desired_orient_code_locked(YES), YES);
    }
    g_sbFastUntilUS = sbm_now_us() + 1000000ULL;
}

static void sbm_handle_pan_locked(SBMFastPan *p, BOOL isIcon) {
    if (!p || !r_is_objc_ptr(p->pan) || !r_is_objc_ptr(g_sbMenuRoot)) return;
    if (isIcon && ESPPrefsBool(@"LockMenuIcon", NO)) return;

    NSInteger state = 0;
    if (!sbm_cached_inv_invoke_struct(&p->stateInv, YES, &state, sizeof(state))) {
        state = (NSInteger)r_msg2_main(p->pan, "state", 0, 0, 0, 0);
    }
    if (state != UIGestureRecognizerStateBegan &&
        state != UIGestureRecognizerStateChanged &&
        state != UIGestureRecognizerStateEnded &&
        state != UIGestureRecognizerStateCancelled &&
        state != UIGestureRecognizerStateFailed) {
        return;
    }

    double delta[2] = { 0.0, 0.0 };
    if (!sbm_cached_inv_invoke_struct(&p->transInv, YES, delta, sizeof(delta)) ||
        !isfinite(delta[0]) || !isfinite(delta[1]) ||
        (state == UIGestureRecognizerStateChanged && delta[0] == 0.0 && delta[1] == 0.0)) {
        r_msg2_main_struct_ret(p->pan, "translationInView:", delta, sizeof(delta),
                               &g_sbMenuRoot, sizeof(g_sbMenuRoot), NULL,0,NULL,0,NULL,0);
    }
    if (!isfinite(delta[0]) || !isfinite(delta[1])) {
        delta[0] = 0.0;
        delta[1] = 0.0;
    }

    if (state == UIGestureRecognizerStateBegan || !p->dragging) {
        p->dragging = YES;
        p->startCenter = isIcon ? g_iconCenter : g_panelCenter;
    }

    if (!g_loggedPanOnce) {
        g_loggedPanOnce = YES;
        NSLog(@"[SBMenu] pan active icon=%d st=%ld d=(%.1f,%.1f) base=(%.1f,%.1f)",
              (int)isIcon, (long)state, delta[0], delta[1], p->startCenter.x, p->startCenter.y);
    }

    if (isIcon) {
        CGPoint next = CGPointMake(p->startCenter.x + delta[0], p->startCenter.y + delta[1]);
        next = sbm_clamp_icon_point(next);
        sbm_set_icon_center_fast(next);

        if (state == UIGestureRecognizerStateEnded ||
            state == UIGestureRecognizerStateCancelled ||
            state == UIGestureRecognizerStateFailed) {
            p->dragging = NO;
            ESPPrefsSetFloat(@"FloatingMenuBtnX", (float)(next.x - kSBMenuIconSize * 0.5));
            ESPPrefsSetFloat(@"FloatingMenuBtnY", (float)(next.y - kSBMenuIconSize * 0.5));
            ESPPrefsSync();
        }
    } else if (r_is_objc_ptr(g_sbPanelShadowWrap)) {
        CGPoint next = CGPointMake(p->startCenter.x + delta[0], p->startCenter.y + delta[1]);
        next = sbm_clamp_panel_point(next,
                                     g_panelSize.width * g_panelScale,
                                     g_panelSize.height * g_panelScale);
        sbm_set_panel_center_fast(next);

        if (state == UIGestureRecognizerStateEnded ||
            state == UIGestureRecognizerStateCancelled ||
            state == UIGestureRecognizerStateFailed) {
            p->dragging = NO;
            ESPPrefsSetFloat(@"FloatingPanelX", (float)(next.x - g_panelSize.width * 0.5));
            ESPPrefsSetFloat(@"FloatingPanelY", (float)(next.y - g_panelSize.height * 0.5));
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
        } else if ([k isEqualToString:@"AppThemeMode"]) {
            ESPPrefsSetFloat(k, (float)segIdx);
            ESPPrefsSync();
            MDThemeNotifyChanged();
            sbm_refresh_theme_and_sidebar_locked();
            sbm_invalidate_all_tabs_locked(YES);
            sbm_select_tab_locked(g_activeTab);
        } else {
            ESPPrefsSetFloat(k, (float)segIdx);
            ESPPrefsSync();
            ESPSyncFromPrefs();
        }
    }
}

static void sbm_dispatch_single_control_locked(uint64_t ctrl, uint64_t panCls, uint64_t selIsKind) {
    if (!r_is_objc_ptr(ctrl)) return;
    if (ctrl == g_iconPan.pan) {
        sbm_handle_pan_locked(&g_iconPan, YES);
        return;
    }
    if (ctrl == g_headerPan.pan) {
        sbm_handle_pan_locked(&g_headerPan, NO);
        return;
    }
    if (ctrl == g_sbIconBtn) {
        sbm_handle_button_tap_locked(kSBTagIconBtn);
        return;
    }
    if (ctrl == g_sbCloseBtn) {
        sbm_handle_button_tap_locked(kSBTagCloseBtn);
        return;
    }
    for (int t = 0; t < SBMenuTabCount; t++) {
        if (ctrl == g_sbTabBtns[t]) {
            sbm_handle_button_tap_locked(kSBTagTabBase + t);
            return;
        }
    }
    for (int bi = 0; bi < g_bindingCount; bi++) {
        if (g_bindings[bi].control == ctrl) {
            sbm_handle_control_event_locked(&g_bindings[bi]);
            return;
        }
    }
    if (r_is_objc_ptr(panCls) && selIsKind &&
        (r_msg2_main(ctrl, "isKindOfClass:", panCls, 0, 0, 0) & 0xFF) != 0) {
        uint64_t v = r_msg2_main(ctrl, "view", 0, 0, 0, 0);
        NSInteger vt = r_is_objc_ptr(v) ? (NSInteger)r_msg2_main(v, "tag", 0, 0, 0, 0) : 0;
        if (vt == kSBTagIconBtn) {
            if (!g_iconPan.pan) g_iconPan.pan = sbm_retain(ctrl);
            sbm_handle_pan_locked(&g_iconPan, YES);
        } else if (vt == kSBTagPanelHeader) {
            if (!g_headerPan.pan) g_headerPan.pan = sbm_retain(ctrl);
            sbm_handle_pan_locked(&g_headerPan, NO);
        }
        return;
    }
    NSInteger tag = (NSInteger)r_msg2_main(ctrl, "tag", 0, 0, 0, 0);
    if (tag > 0 && tag < kSBTagSwitchBase) {
        sbm_handle_button_tap_locked(tag);
    }
}

static void sbm_drain_events_locked(void) {
    if (!r_is_objc_ptr(g_sbEventQueue) || !sbm_session_ok()) return;
    uint64_t cnt = sbm_fast_queue_count_locked();
    if (cnt == 0) return;

    // Fast path for single events or pure drag-coalesced bursts (zero copy/release allocs).
    if (sbm_cached_inv_init(&g_sbLastObjInv, g_sbEventQueue, "lastObject", NULL, 0, sizeof(uint64_t)) &&
        sbm_cached_inv_init(&g_sbRemoveAllInv, g_sbEventQueue, "removeAllObjects", NULL, 0, 0)) {
        uint64_t lastObj = 0;
        if (sbm_cached_inv_invoke_struct(&g_sbLastObjInv, YES, &lastObj, sizeof(lastObj)) &&
            r_is_objc_ptr(lastObj)) {
            if (cnt == 1) {
                sbm_cached_inv_invoke_struct(&g_sbRemoveAllInv, YES, NULL, 0);
                sbm_dispatch_single_control_locked(lastObj, 0, 0);
                return;
            }
            if ((lastObj == g_iconPan.pan || lastObj == g_headerPan.pan) &&
                sbm_cached_inv_init(&g_sbFirstObjInv, g_sbEventQueue, "firstObject", NULL, 0, sizeof(uint64_t))) {
                uint64_t firstObj = 0;
                if (sbm_cached_inv_invoke_struct(&g_sbFirstObjInv, YES, &firstObj, sizeof(firstObj)) &&
                    firstObj == lastObj) {
                    sbm_cached_inv_invoke_struct(&g_sbRemoveAllInv, YES, NULL, 0);
                    sbm_handle_pan_locked((lastObj == g_iconPan.pan) ? &g_iconPan : &g_headerPan,
                                          lastObj == g_iconPan.pan);
                    return;
                }
            }
        }
    }

    uint64_t copy = r_msg2_main(g_sbEventQueue, "copy", 0, 0, 0, 0);
    r_msg2_main(g_sbEventQueue, "removeAllObjects", 0, 0, 0, 0);
    if (!r_is_objc_ptr(copy)) return;
    copy = sbm_retain(copy);

    uint64_t n = r_msg2_main(copy, "count", 0, 0, 0, 0);
    uint64_t panCls = r_class("UIPanGestureRecognizer");
    uint64_t selIsKind = r_sel("isKindOfClass:");
    BOOL panIcon = NO;
    BOOL panHeader = NO;
    uint64_t seenControls[24];
    int seenCount = 0;

    for (uint64_t i = 0; i < n && i < 64; i++) {
        uint64_t obj = r_msg2_main(copy, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(obj)) continue;

        if (obj == g_iconPan.pan) {
            panIcon = YES;
            continue;
        }
        if (obj == g_headerPan.pan) {
            panHeader = YES;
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

    if (panIcon)   sbm_handle_pan_locked(&g_iconPan, YES);
    if (panHeader) sbm_handle_pan_locked(&g_headerPan, NO);

    for (int i = 0; i < seenCount; i++) {
        sbm_dispatch_single_control_locked(seenControls[i], panCls, selIsKind);
    }

    sbm_release_main(copy);
}

static void sbm_poll_step(void) {
    if (!g_sbMenuLoopRunning || !g_sbMenuUp) return;

    const BOOL draggingNow = (g_iconPan.dragging || g_headerPan.dragging);
    const BOOL wantFast = (draggingNow || g_sbPanelExpanded || sbm_now_us() < g_sbFastUntilUS);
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

    uint32_t prevSettle = r_settle_us(0);
    @try {
        if (!sbm_session_ok() || !g_sbMenuUp || !r_is_objc_ptr(g_sbMenuWin)) {
            return;
        }
        sbm_drain_events_locked();

        int wantOrient = sbm_desired_orient_code_locked(NO);
        if (wantOrient != g_curOrientCode) {
            sbm_apply_orientation_locked(wantOrient, NO);
        }

        BOOL wantStreamer = ESPPrefsStreamerEnabled();
        if ((int)wantStreamer != g_appliedCaptureHidden) {
            SBoardMenuSyncCaptureHiddenLocked(wantStreamer);
            g_appliedCaptureHidden = wantStreamer ? 1 : 0;
        }
    } @finally {
        r_settle_us(prevSettle);
        SBoardUnlockIoLock();
    }

    // Dynamically switch timer cadence (8ms active/dragging, 50ms idle).
    BOOL nowFast = (g_iconPan.dragging || g_headerPan.dragging || g_sbPanelExpanded || sbm_now_us() < g_sbFastUntilUS);
    if (nowFast != g_sbFastCadence && g_sbMenuTimer) {
        g_sbFastCadence = nowFast;
        uint64_t interval = nowFast ? (8ULL * NSEC_PER_MSEC) : (50ULL * NSEC_PER_MSEC);
        uint64_t leeway   = nowFast ? (1ULL * NSEC_PER_MSEC) : (4ULL * NSEC_PER_MSEC);
        dispatch_source_set_timer(g_sbMenuTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval,
                                  leeway);
    }
}

void SBoardMenuBuildLocked(uint64_t windowScene, const double bounds[4]) {
    if (!sbm_session_ok()) return;

    sbm_start_orient_observer();

    uint32_t prevSettle = r_settle_us(0);
    @try {
        if (r_is_objc_ptr(g_sbMenuWin)) {
            r_msg2_main(g_sbMenuWin, "setHidden:", 0, 0, 0, 0);
            g_sbMenuUp = YES;
            sbm_apply_orientation_locked(sbm_desired_orient_code_locked(YES), YES);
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

        g_curOrientCode = 1;
        g_rootW = g_portW;
        g_rootH = g_portH;

        double ix = ESPPrefsFloat(@"FloatingMenuBtnX", 18.0f);
        double iy = ESPPrefsFloat(@"FloatingMenuBtnY", 120.0f);
        g_iconCenter = CGPointMake(ix + kSBMenuIconSize * 0.5, iy + kSBMenuIconSize * 0.5);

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

            r_msg2_main(iconBtn, "setUserInteractionEnabled:", 1, 0, 0, 0);
            r_msg2_main(iconBtn, "setTag:", (uint64_t)kSBTagIconBtn, 0, 0, 0);
            sbm_hook_target(iconBtn, UIControlEventTouchUpInside);
            sbm_attach_pan(iconBtn, &g_iconPan);
            r_msg2_main(root, "addSubview:", iconBtn, 0, 0, 0);
            g_sbIconBtn = iconBtn;

            double pt[2] = { g_iconCenter.x, g_iconCenter.y };
            sbm_cached_inv_init(&g_sbIconCenterInv, iconBtn, "setCenter:", pt, sizeof(pt), 0);
        }

        g_sbMenuUp = YES;
        g_sbPanelExpanded = NO;
        sbm_sync_window_interface_style_locked(sbm_is_light());
        sbm_apply_orientation_locked(sbm_desired_orient_code_locked(YES), YES);

        BOOL hideCap = ESPPrefsStreamerEnabled();
        SBoardMenuSyncCaptureHiddenLocked(hideCap);
        g_appliedCaptureHidden = hideCap ? 1 : 0;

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

void SBoardMenuForgetLocalStateEx(BOOL allowRemote) {
    const BOOL canRemote = allowRemote && sbm_session_ok();
    sbm_free_pan(&g_iconPan, canRemote);
    sbm_free_pan(&g_headerPan, canRemote);
    sbm_cached_inv_free(&g_sbCountInv, canRemote);
    sbm_cached_inv_free(&g_sbLastObjInv, canRemote);
    sbm_cached_inv_free(&g_sbFirstObjInv, canRemote);
    sbm_cached_inv_free(&g_sbRemoveAllInv, canRemote);
    sbm_cached_inv_free(&g_sbOrientInv, canRemote);
    sbm_cached_inv_free(&g_sbSceneOrientInv, canRemote);
    sbm_cached_inv_free(&g_sbIconCenterInv, canRemote);
    sbm_cached_inv_free(&g_sbPanelCenterInv, canRemote);
    g_loggedPanOnce = NO;
    sbm_invalidate_all_tabs_locked(canRemote);

    if (canRemote) {
        sbm_release_main(g_sbIconBtn);
        sbm_release_main(g_sbIconBlur);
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
        sbm_release_main(g_sbMenuRoot);
        sbm_release_main(g_sbEventQueue);
        sbm_release_main(g_sbMenuWin);
    }
    g_sbPerformMainSel = 0;
    g_sbInvokeSel = 0;
    g_sbGetRetSel = 0;
    g_sbApp = 0;
    g_sbWindowScene = 0;
    g_sbMenuWin = 0;
    g_sbMenuRoot = 0;
    g_sbEventQueue = 0;
    g_sbIconBtn = 0;
    g_sbIconBlur = 0;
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
    g_sbPanelBuilt = NO;
    g_sbPanelExpanded = NO;
    g_sbMenuUp = NO;
    g_appliedCaptureHidden = -1;
    g_nextSbOrientPollUS = 0;
    g_panelScale = 1.0;
}

void SBoardMenuForgetLocalState(void) {
    SBoardMenuForgetLocalStateEx(NO);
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
    SBoardMenuForgetLocalStateEx(YES);
}

void SBoardMenuStartLoop(void) {
    sbm_start_orient_observer();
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
