//
//  SpringBoardOverlay.h — Fl0rk-style SpringBoard overlay
//  remote_objc mirrors the local ESP_View frame into a UIView hosted in
//  SpringBoard's process — full ESP (box/bone/line/hp/name/dist/weapon/
//  fov/aim) renders above EVERY app. No entitlement.
//
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Call AFTER kexploit_opa334(). Returns 0 on success.
int SBoardStartOverlay(void);
void SBoardStopOverlay(void);
void SBoardTeardownOverlayForExit(void);
typedef void (*sb_overlay_log_fn)(const char *line);
void SBoardSetLogCallback(sb_overlay_log_fn cb);

// Read-only view of whether the SpringBoard-hosted DrawView is currently up.
// The app UI needs a real answer for its status card: IsHUDEnabled() only
// knows about the separate -hud process and stays false while the session in
// this process is live and drawing.
int SBoardOverlayIsOn(void);
// Whether a frame has actually reached SpringBoard and been drawn.
//
// SBoardOverlayIsOn answers "the window exists", which is true the moment the
// build finishes and well before the first geometry is on screen. The app UI
// needs the other half to tell a session that is starting from one that is
// live, so it does not report Active while nothing has been painted yet.
int SBoardOverlayHasPublishedFrame(void);
// Mirror the local ESP_View into the SB-hosted view (called every frame
// from updateFrame; no-op when the overlay isn't up).
void SBRemotePushESPFrame(UIView *espView);

// Take the name plate and the name glyphs off the screen, once.
//
// A CAShapeLayer keeps whatever path it was last handed, and the layers that hold
// the plate and the names are cleared by the publish's "off edge" — which only
// runs inside a publish. When a match ends the ESP goes completely silent:
// mergePaths returns NO, SBRemotePushESPFrame drops the frame before the publish
// body, and no publish happens at all. So the plate and the names were never
// cleared and the dark plate stayed on screen for the rest of the session.
//
// Called by the app at the match -> lobby edge. Takes the transport lock, so it
// cannot interleave inside a publish.
void SBClearESPNameLayers(void);

typedef struct {
    uint8_t  iosReady;
    double   hz;
    double   bdropHz;
    double   renderMS;
    double   writeMS;
    double   presentMS;
    double   lockMS;
    double   pubMS;
    uint32_t dirtyKB;
    uint32_t subCount;
} SBPerfSnapshot;

void SBGetPerfSnapshot(SBPerfSnapshot *out);

typedef struct {
    CGPathRef   boxPaths[3];
    int         boxCount;
    CGPathRef   linePaths[3];
    int         lineCount;
    CGPathRef   hpGreenPath;
    CGPathRef   hpOrangePath;
    CGPathRef   hpRedPath;
    CGPathRef   hpTrackPath;
    CGPathRef   alertPath;
    CGPathRef   fovPath;
    CGPathRef   aimPath;
    CGPathRef   nameBgPath;
    CGPathRef   nameTextPath;
    CGPathRef   pillOrderBgPath;
    CGPathRef   pillOrderTextPath;
    CGPathRef   pillDistTextPath;
    CGPathRef   pillDividerPath;
    const char *counterText;
    CGRect      counterFrame;
    double      counterFontSize;
    double      landW;
    double      landH;
} SBDirectFramePaths;

// Off-main-thread fast path: hands CoreGraphics paths directly to the
// IOSurface publisher without touching UIView/CALayer or dispatch_get_main_queue().
// Returns 1 if accepted by IOSurface pipeline, 0 if caller should fall back to
// main-thread SBRemotePushESPFrame().
int SBRemotePushDirectPaths(const SBDirectFramePaths *paths);

#ifdef __cplusplus
}
#endif
