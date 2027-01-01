//
//  SpringBoardOverlay.m — Fl0rk DrawView: EXTRA trojan thread + 15fps
//
//  Fl0rk RemoteCallSession initWithProcess: defaults originalThreadOnly=NO
//  → creatingExtraThread=YES. Path mutate (CGPath*) runs on that EXTRA
//  thread; only performSelectorOnMainThread:invoke wait:NO touches SB main.
//
//  Our prior WATCHDOG: originalThreadOnly forced EVERY RemoteCall onto SB
//  main (CGPathClear/AddLines + setArgument + invoke) @20fps → main stuck.
//
//  This build matches Fl0rk:
//    - persistent session on EXTRA thread (not originalThreadOnly)
//    - cached setPath NSInvocation + invoke_cached_main_raw
//    - persistent remote path + pts buf
//    - 15fps gate + hash skip + in-flight drop
//

#import "SpringBoardOverlay.h"
#import "RemoteCall.h"
#import "PAC.h"
#import "remote_objc.h"
#import "ESPPrefs.h"
#import <CoreText/CoreText.h>
#import "../../kexploit/kexploit_opa334.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <unistd.h>
#import <pthread.h>
#import <string.h>
#import <mach/mach_time.h>

#define SB_OVERLAY_WIN_LEVEL 999999.0
// 15fps — Fl0rk-smooth with extra-thread IPC; safer than 20/30 on main.
// Publish interval. The measured rate is not set by this number alone but by how
// it lands against the render loop, and that is what made 30fps unreachable.
//
// With a 33.3ms interval and a render loop ticking about every 22.2ms, the
// deadline only ever falls due on every second frame, so the effective period
// stretched to 44.4ms and the overlay ran at 22fps while a frame cost 11ms.
// The budget was two thirds idle and it still looked like lag.
//
// Keeping the interval under one render frame period removes the quantisation
// entirely: every frame qualifies, and the rate becomes the render loop rate,
// bounded by how long a publish actually takes. Frame cost is 9 to 16ms here,
// so 16.6ms asks for 60fps and the loop supplies what it can.
// Keeping the interval under one render frame period removes the quantisation
// entirely: every frame qualifies, and the rate becomes the render loop rate,
// bounded by how long a publish actually takes.
//
// "Under" has to mean clearly under. At 16666us against a measured loop of
// 58 to 63fps, the frame period is about 16.5ms, so the deadline lands between
// frames and only every second frame qualifies. That is the same quantisation
// as before, just on the other side of the boundary, and it held the rate at
// 35fps while the frame cost 10ms and the loop ran at 60. 8000us is roughly
// half a frame, which leaves no boundary to fall on.
// Device log 2026-11-10: attHz 45-60, skipHz 16-22 at this gate. The timer's
// 2ms leeway makes many intervals shorter than 16ms, so the gate itself was
// throwing away a sixth of the frames while a publish averaged 8-13ms. 14ms
// passes every 60Hz frame and still bounds the publish interval.
#define SB_MIN_PUBLISH_INTERVAL_US 14000ULL
// Hard ceiling on remote draw calls per publish. A crowded match can emit one
// polyline call per name glyph outline; without a ceiling the publish floods
// SpringBoard's main thread and the overlay lags or the session dies. Boxes and
// health bars are batched as rectangles and stay cheap; the cap only drops the
// extra text/limb subpaths after the budget is spent.
#define SB_MAX_CALLS 64

// Startup diagnostics.
//
// Three measurement blocks still run on the way to the first painted frame, and
// between them they cost roughly a hundred and fifteen remote calls: the cost
// probe alone is about ninety, plus two thousand local dlsym lookups and an 8ms
// sleep. They are measurements, not work. The cost probe prints [SB-PROBE], the
// colour probe prints [SB-COLOR] with the components that arrived, and the
// lineWidth read-back proves the stroke call carried its argument. All three
// answered their questions and the answers are written down beside them.
//
// Off by default, which is the only place this kind of thing should ever end up:
// a diagnostic that delays the first frame is a cost with no benefit, and the
// person who needs to re-measure can turn it on and read the same three lines.
#define SB_STARTUP_DIAGNOSTICS 0

// Skeleton limbs are the only ESP element with no batchable CoreGraphics
// primitive: each one needs its own CGPathAddLines call, because the SDK has
// nothing that strokes N disjoint segments at once. 12 players x 12 limbs is
// 144 calls, which is the whole cost the rectangle batching exists to remove.
// Off by default; the limb count is logged either way so the cost of turning
// it on is visible before it is turned on.
#define SB_DRAW_BONES 0

// IOSurface direct rendering engine.
//
// Renders the entire frame (boxes, health bars, snaplines, FOV, name plates,
// name glyphs, and the red enemy counter) into a local CGBitmapContext at
// 1.5x scale (fits well inside RemoteCall's 256-page / 4MB shmem cache with
// zero LRU evictions), writes only the dirty page range to the IOSurface in
// SpringBoard, and triggers one cached async setContents: invocation so
// CoreAnimation's render server re-composites the surface on every frame.
// Falls back cleanly to the CGPath engine if IOSurface setup fails.
#define SB_IOSURFACE_RENDER 1
#define SB_IOS_BUFFERS      4

static BOOL g_sbOverlayOn = NO;
static volatile int32_t g_sbExiting = 0;
#if SB_IOSURFACE_RENDER
typedef struct {
    CGPathRef boxPaths[3];
    int boxCount;
    CGPathRef linePaths[3];
    int lineCount;
    CGPathRef hpTrackPath;
    CGPathRef hpGreenPath;
    CGPathRef hpOrangePath;
    CGPathRef hpRedPath;
    CGPathRef alertPath;
    CGPathRef fovPath;
    CGPathRef aimPath;
    CGPathRef nameBgPath;
    CGPathRef nameTextPath;
    CGPathRef pillOrderBgPath;
    CGPathRef pillOrderTextPath;
    CGPathRef pillDistTextPath;
    CGPathRef pillDividerPath;
    CGPathRef counterPath;
    CGFloat landW;
    CGFloat landH;
    uint64_t bandMask;
    int hasContent;
    uint32_t subCount;
    uint32_t gen;
    uint64_t acquireUS;
} SbIosFrameSnapshot;

static inline void sb_ios_release_snapshot(SbIosFrameSnapshot *snap) {
    if (!snap) return;
    for (int k = 0; k < snap->boxCount; k++) {
        if (snap->boxPaths[k]) CGPathRelease(snap->boxPaths[k]);
    }
    for (int k = 0; k < snap->lineCount; k++) {
        if (snap->linePaths[k]) CGPathRelease(snap->linePaths[k]);
    }
    if (snap->hpTrackPath) CGPathRelease(snap->hpTrackPath);
    if (snap->hpGreenPath) CGPathRelease(snap->hpGreenPath);
    if (snap->hpOrangePath) CGPathRelease(snap->hpOrangePath);
    if (snap->hpRedPath) CGPathRelease(snap->hpRedPath);
    if (snap->alertPath) CGPathRelease(snap->alertPath);
    if (snap->fovPath) CGPathRelease(snap->fovPath);
    if (snap->aimPath) CGPathRelease(snap->aimPath);
    if (snap->nameBgPath) CGPathRelease(snap->nameBgPath);
    if (snap->nameTextPath) CGPathRelease(snap->nameTextPath);
    if (snap->pillOrderBgPath) CGPathRelease(snap->pillOrderBgPath);
    if (snap->pillOrderTextPath) CGPathRelease(snap->pillOrderTextPath);
    if (snap->pillDistTextPath) CGPathRelease(snap->pillDistTextPath);
    if (snap->pillDividerPath) CGPathRelease(snap->pillDividerPath);
    if (snap->counterPath) CGPathRelease(snap->counterPath);
    memset(snap, 0, sizeof(*snap));
}

static BOOL     g_iosReady             = NO;
static SBPerfSnapshot g_sbPerfSnap     = {0};
static uint64_t g_iosSbSurf[SB_IOS_BUFFERS]  = {0}; // Quad-buffered IOSurfaces in SB process
static uint64_t g_iosSbBase[SB_IOS_BUFFERS]  = {0}; // Base addresses of the IOSurfaces in SB
static uint64_t g_iosSbStageBuf              = 0;   // Anonymous staging buffer in SB (avoids remapping IOSurface vm_objects)
static int      g_iosLastPresentedBuf  = 0;      // Most recently presented SB surface index
static size_t   g_iosBpr               = 0;      // bytes per row
static int      g_iosW                 = 0;      // surface pixel width (portrait)
static int      g_iosH                 = 0;      // surface pixel height (portrait)
static double   g_iosScale             = 1.5;    // pixel scale factor (1.5x -> permanently pinned in shmem)
static CGFloat  g_iosLandW             = 0;      // landscape width in points (= portrait H)
static CGFloat  g_iosLandH             = 0;      // landscape height in points (= portrait W)
static void    *g_iosLocalBuf          = NULL;   // Single worker-owned local bitmap buffer
static size_t   g_iosLocalSize         = 0;
static CGContextRef g_iosCtx           = NULL;   // Single worker-owned CGBitmapContext
static uint64_t g_iosLocalBandMask     = 0;      // 64-band dirty mask of g_iosLocalBuf
static uint64_t g_iosPrevRemoteBandMask[SB_IOS_BUFFERS] = {0}; // 64-band dirty mask per SB surface
static uint64_t g_iosLastPresentedMask = 0;      // Band mask of the surface currently shown in SB
static int      g_iosStagedHasContent  = 0;
static int      g_iosStagedValid       = 0;
static uint32_t g_iosSessionGen        = 1;
static uint32_t g_iosRepublishReqSeq   = 0;
static uint32_t g_iosRepublishAckSeq   = 0;
static pthread_mutex_t g_iosRenderMtx  = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_iosMailMtx    = PTHREAD_MUTEX_INITIALIZER;
static SbIosFrameSnapshot g_iosPendingSnap = {0};
static int      g_iosHasPendingSnap    = 0;
static int      g_iosWorkerRunning     = 0;
static dispatch_queue_t g_iosPubQueue  = nil;
static uint64_t g_sbSetContentsInv[SB_IOS_BUFFERS]    = {0};
static uint64_t g_sbSetContentsArgBuf[SB_IOS_BUFFERS] = {0};
#endif
static uint64_t g_sbWin = 0;
static uint64_t g_sbShape = 0;
static uint64_t g_sbCanvas = 0;
static uint64_t g_sbSecureField = 0;
static uint64_t g_sbSecureCanvas = 0;
static double   g_sbBounds[4] = {0, 0, 390, 844};
static int      g_sbAppliedStreamer = -1; // -1=unset, 0=off, 1=on

static uint64_t g_sbPersistentPath = 0;
// Paths handed to setPath: are still owned by SpringBoard's main thread until
// it has run, because the present is asynchronous. A ring this long keeps every
// path alive long after the frame that drew it, and releases it only once no
// queued present can still be holding it.
#define SB_PATH_HOLD_FRAMES 4
static uint64_t g_sbPathRing[SB_PATH_HOLD_FRAMES] = {0};
static int g_sbPathRingAt = 0;
static uint64_t g_sbMirrorPtsBuf = 0;
// How far into the point buffer the publish has written. Every set of points
// gets its own region, because the calls that are not waited for would
// otherwise have their points overwritten before the target reads them. See
// sb_pts_reserve.
static uint64_t g_sbPtsOffset = 0;
// How many presents were skipped because the path pointer never reached the
// target. Zero means remote_write has not silently lost one; anything else means
// the flicker has a cause and it is not the geometry.
static uint64_t g_sbPathArgMisses = 0;
static uint32_t g_sbPathHash = 0;
static NSUInteger g_sbLastPathBytes = 0;
static pthread_mutex_t g_sbLock = PTHREAD_MUTEX_INITIALIZER;

// Fl0rk: gDrawViewGeometryPathInvocation + invoke_cached_main_raw
static uint64_t g_sbSetPathInv = 0;
static uint64_t g_sbSetPathArgBuf = 0;
static uint64_t g_sbPerformMainSel = 0;
static uint64_t g_sbPerformMainModesSel = 0;
static uint64_t g_sbCommonModesArr = 0;
static uint64_t g_sbInvokeSel = 0;
// Same pair for the text layer, which had no equivalent. It was going through
// r_msg2_main, which builds a whole NSInvocation from scratch on every publish
// and settles before each of its inner messages, and settle is usleep(3000).
// Nine of those is 27ms of the 55ms a publish takes.
static uint64_t g_sbTextInv = 0;
static uint64_t g_sbTextArgBuf = 0;
static uint64_t g_sbWinDeadmanInv = 0;
static uint64_t g_sbWinDeadmanArgBuf = 0;
static uint64_t g_sbWinDeadmanModes = 0;
static uint64_t g_sbWinDeadmanCancelInv = 0;
static uint64_t g_sbWinDeadmanArmInv = 0;
static uint64_t g_lastWinDeadmanUS = 0;

// Text in SpringBoard, as a fixed pool of CATextLayers.
//
// CATextLayer and not UILabel: the overlay already builds CAShapeLayer this way
// and adds it to a container's layer, a label is a view and would need a
// window of its own, and CATextLayer is what the app side already uses for every
// string it draws, so one mirror routine serves all of them.
//
// A pool rather than one label because the per player text is the obvious next
// thing to want and the mechanism should not have to be rebuilt for it. Slots
// are handed out by index, a layer is built the first time its slot is used, and
// a slot whose string has not changed costs nothing. See sb_text_sync.
#define SB_TEXT_SLOTS 24

// The count, at the top of the screen. The only slot wired up so far: it is the
// one string that changes slowly enough to be affordable.
#define SB_TEXT_SLOT_COUNT 0

typedef struct {
    uint64_t layer;        // CATextLayer in the target, 0 until the slot is used
    uint64_t color;        // CGColor in the target, 0 until one is needed
    float    r, g, b, a;   // components of that colour, -1 until then
    char     last[40];     // what the target is already showing
    int      hidden;
} SbTextSlot;

static SbTextSlot g_sbText[SB_TEXT_SLOTS];

// The counter, drawn as a filled path on a layer of its own.
//
// It was a CATextLayer, and that was the wrong tool. A CATextLayer's string
// setter makes SpringBoard's main thread run CoreText layout and then rasterise
// glyphs at contentsScale 3, and the overlay's calls are
// performSelectorOnMainThread:withObject:waitUntilDone:YES, so every call after it
// queues behind that work. The device log put a number on it: 8 geometry calls
// cost 6 to 12ms, so a crossing is about 1ms, while one counter change cost 391 to
// 822ms, so a change was costing tens of milliseconds per call. The publishes that
// followed a change ran ms=391, 507, 703 and 822 against 6 to 12 for the rest, ups
// fell from 50 a second to 4, and bdrops climbed to 51. One digit cost the ESP
// half a second.
//
// A path has no layout. The main thread is handed geometry and fills it, and the
// glyph outlines are computed here, in this process, where CoreText is free.
//
// This is the second layer in SpringBoard and it is the first thing drawn other
// than the geometry, which is not the same claim as the FOV split that died in
// 75747c3c4: that added a layer, a path, a point buffer, an NSInvocation and a
// string all at once, on a session whose every remote operation can clear
// g_RC_success. This adds a layer, a path and one setPath, all of them lazy, and
// nothing it does can reach g_sbShape: a failure here leaves the geometry exactly
// as it was and the counter simply does not appear.
void SBoardKickWinDeadmanLocked(BOOL enable);

static uint64_t g_sbTextShape = 0;      // the CAShapeLayer, filled, in the target
// The name plate and the name glyphs. Both filled, both clipped at creation, both
// with their own path hold. Every player's plate is one path and every player's
// glyphs is another, so this is a fixed cost that does not grow with the roster.
static uint64_t g_sbNameBgShape = 0;
static uint64_t g_sbNameTextShape = 0;
static uint64_t g_sbNameTextFill = 0;
static uint64_t g_sbNameBgPath = 0;    // the plate's CGMutablePath, in the target
static uint64_t g_sbNameTextPath = 0;  // the glyphs' CGMutablePath, in the target
// Whether each name layer is showing something. A CAShapeLayer keeps the last
// path it was handed for the life of the session, so a layer that stops getting a
// marker needs one explicit empty path handed over, once, or the names freeze on
// screen when the pref is switched off.
static int s_sbNameBgLive = 0;
static int s_sbNameTextLive = 0;
// Declared up here rather than next to sb_invoke_name_cached, because
// sb_forget_local_paint_state tears these down and it is defined earlier in the
// file than that helper is.
static uint64_t g_sbNameInv[2] = {0, 0};
static uint64_t g_sbNameArgBuf[2] = {0, 0};
static uint64_t g_sbTextPath  = 0;      // its CGMutablePath, in the target
static uint64_t g_sbTextFill  = 0;      // its CGColor, in the target
// Whether the counter's layer is currently showing something, which is not the
// same as whether the pref is on. A CAShapeLayer keeps the last path it was given
// until it is given another, so with the pref off and no marker arriving the layer
// goes on showing the digits that were switched off. This is what lets the publish
// tell "off and already cleared" from "off but still showing the old number", and
// pay for the empty path only on the edge.
static int      s_sbTextLive   = 0;
// The built outline and what it was built from. Both in this process, so there is
// no remote state to lose on a rearm.
static CGPathRef g_sbTextGlyphPath = NULL;
static char      g_sbTextGlyphFor[40];
static double    g_sbTextGlyphSize = 0;
// Set when the glyphs were rebuilt, so the publish knows the target's path is
// stale and has to be replaced. Read and cleared by the publish thread.
// The index kShapeKeys does not have. The sixteen CAShapeLayers are the
// geometry's; this one is ours, and it is written into the same op stream after
// them so the decoder's existing marker carries it with no new framing.
#define SB_TEXT_LAYER_INDEX 16

// kCAAlignCenter, built once in the target and shared by every slot.
static uint64_t g_sbAlignStr = 0;
// How often the app's text is read. The counter's string changes about once a
// second, so twice a second is a hard ceiling rather than a target.
//
// The ceiling matters more than the rate. Every change costs about eleven
// process crossings and they run inside the publish that is drawing the boxes,
// because the transport is not safe to drive from two threads at once. So the
// number of text changes per second is the number of times the ESP can be held
// up, and this puts a bound on it no matter what the count does. The count has
// hysteresis of its own, which should keep it near one change a second; this is
// what stops a bad frame from turning into forty.
// A floor between two wakeups, not a gate on reading.
//
// It was 500ms and it wrapped the whole staging block, the semaphore signal
// included, so a change of the count waited on average a quarter of a second
// before anything downstream was even told. Added to the 85ms of hysteresis in the
// app and the retry while a publish holds the transport, that is about a second,
// which is what the device showed: the number fell a second after a kill.
//
// A signal that waits on a timer is not a ceiling, it is a delay. The floor is on
// the wakeup now. Reading is a KVC lookup and a string compare in this process,
// nothing next to the forty preferences the frame already reads, so there was never
// a reason to skip it, and doing it every frame is what makes the number track the
// screen instead of trailing it.
//
// 60ms is sixteen wakeups a second, which bounds the pathological case where the
// count genuinely changes every frame, and is far below anything a person sees.
#define SB_TEXT_SIGNAL_MIN_US 60000ULL
static uint64_t g_sbNextSignalUS = 0;

// Ownership of the transport.
//
// One session, one queue, one set of argument buffers, so two threads must
// never be inside it at once. The geometry publish takes this lock and holds it
// for the whole publish. The text thread takes it with trylock only and gives up
// if a publish is running.
//
// That asymmetry is the whole point. The ESP never waits for the counter, and
// the counter waits for the ESP. Sharing one thread could only ever have been
// the other way round, and that is what made the boxes stutter at the counter's
// rhythm: the counter's eleven process crossings sat inside the publish that was
// drawing them.
static pthread_mutex_t g_sbIoLock = PTHREAD_MUTEX_INITIALIZER;

#import "SpringBoardMenu.h"
static void sb_set_layer_capture_hidden(uint64_t layer, BOOL hide);
void SBoardIoLock(void) { pthread_mutex_lock(&g_sbIoLock); }
BOOL SBoardTryIoLock(void) { return pthread_mutex_trylock(&g_sbIoLock) == 0; }
void SBoardUnlockIoLock(void) { pthread_mutex_unlock(&g_sbIoLock); }
void SBoardSetLayerCaptureHiddenLocked(uint64_t layer, BOOL hide) { sb_set_layer_capture_hidden(layer, hide); }

// The hand-off from the app's thread, which is the only thread allowed to read
// the app's CATextLayer, to the text thread.
//
// A two slot sequence with a mutex rather than atomics because the payload is an
// NSString, and a block captured under ARC does not retain an object pointer
// inside it, so a bare pointer hand-off would be reading a possibly stale
// reference. The lock is held for a handful of assignments and is not the
// transport lock; it never waits on anything.
typedef struct {
    NSString *text;
    double    col[4];
    CGRect    frame;
    CGFloat   fontSize;
    int       on;
    int       changed;
} SbTextReq;

static SbTextReq       g_sbTextReq[2];
static int             g_sbTextSeq = 0;
static pthread_mutex_t g_sbTextHandoff = PTHREAD_MUTEX_INITIALIZER;
static pthread_t       g_sbTextThread = 0;
// Woken by the app's thread when it has something new to send.
//
// Polling was the first version and it was wrong in a way the device showed
// plainly: the counter appeared a beat after the geometry at the start of a
// match, and flipping a switch felt slow. Both are the same 250ms sleep, and
// both are the time between wanting to send and being awake to send. The
// semaphore removes that wait. The thread sleeps until it is signalled, and the
// timeout is only there so that a request staged before the semaphore existed
// is not lost.
static dispatch_semaphore_t g_sbTextWake = NULL;
// The last string staged, on the app's thread only, so the semaphore is posted
// when the value differs rather than on every frame.
static NSString *g_sbTextStaged = nil;
// The app view's bounds, so the text thread can do the landscape to portrait
// conversion without touching the view. Written by the app's thread while it
// stages a request, read by the text thread, and it only ever changes when the
// device rotates, so a stale read costs one frame of a wrong landH.
//
// Spelled out rather than CGRectZero. CGRectZero is not a compile time constant
// in every SDK, and a static initialiser has to be one: the 18.6 SDK that the
// build workflow uses rejects it, while the 17.5 SDK on this machine accepts it.
// The literal is a constant in both.
static CGRect g_sbTextStageBounds = { { 0.0, 0.0 }, { 0.0, 0.0 } };
// Defined next to SBRemotePushESPFrame, which is where the text belongs, and
// called from SBoardStartOverlay, which is above it.
static void sb_text_thread_start(void);

static uint64_t g_sbSummaryAttempts = 0;
static uint64_t g_sbSummarySkips = 0;
static uint64_t g_sbSummaryUpdates = 0;

// Self-heal state for the overlay. A single transient remote-call failure used
// to clear g_sbOverlayOn for the rest of the process lifetime, and nothing
// re-armed it: boot_start_sb_overlay only retries at 3s, 5s, 8s and 12s. The
// result was exactly one painted frame followed by a frozen overlay, which is
// the report that it "only picks up once when the kernel exploit runs".
//
// Consecutive failures are counted so a hiccup is not fatal, and once the
// overlay has genuinely died it is rebuilt on a backoff instead of staying
// dead. Both log lines carry PUSH so a PUSH filter shows them.
static int g_sbConsecFail = 0;
static int g_sbEverOn = 0;
static uint64_t g_sbRearmAfterUS = 0;

// Counts consecutive frames dropped because the remote session reported itself
// dead. That check sits before g_sbSummaryAttempts++, which is why the device
// log showed skip climbing at 60/s while att stuck at 8: frames were being
// discarded at the very first gate, not rate limited. The previous self-heal
// keyed off g_sbOverlayOn, which is still 1 in that state, so it never fired.
static int g_sbSessionDead = 0;
// A build is in flight. SBoardStartOverlay runs off the game's main queue and
// takes on the order of a second: about two dozen r_msg2_main calls, each of
// which settles nine times at 3ms. Two things must not happen during that
// window, and neither can be expressed through g_sbOverlayOn alone, because that
// flag has to be up for the publish side and the rearm side reads it as "not up".
//
// Publishing must wait, or the plate and the glyphs reach the decoder before
// their layers exist and are dropped, which is a second of empty space between
// the boxes appearing and the names appearing.
//
// Rearming must not fire. The no-overlay branch below dispatches a second
// SBoardStartOverlay whenever g_sbEverOn is set and the cooldown has passed, and
// that second call passes this function's own g_sbOverlayOn guard while the
// first is still running, because the flag is still down. It then builds a
// second UIWindow, and nothing ever hides the loser: the only setHidden:1 is in
// SBoardStopOverlay, which no rearm path calls. The orphan keeps whatever path it
// was last handed, which is a second copy of every box at the old position.
static int g_sbBuilding = 0;

// Wall clock of the last publish that actually completed. Recovery is driven
// off this rather than off a run of consecutive dead frames, because the
// failure is not steady: the device log shows ok flipping between 0 and 1
// several times a second, which resets any frame counter long before it can
// reach a threshold. A frame counter cannot see "nothing has been drawn for
// three seconds" when frames keep arriving and failing.
static uint64_t g_sbLastPublishUS = 0;

// Retry interval for the rebuild, doubling on each attempt up to a minute, and
// reset whenever a publish succeeds.
static uint64_t g_sbRearmBackoffUS = 5000000ULL;

// Busy-flag instrumentation: how many frames collided with a publish still in
// flight, and the total time the flag has been held. Reported as a per second
// rate so it can be compared against the frame rate.
static uint64_t g_sbBusyDrops = 0;
static uint64_t g_sbHoldUS = 0;
static uint64_t g_sbNextPublishUS = 0;
// Last publish cost, so the log says what the subpath fix actually costs.
static uint32_t g_sbLastSubpaths = 0;
static uint64_t g_sbLastCalls = 0;

// [SB-PUSH2] window accumulators. The 1 Hz [SB-PUSH] line reports one publish;
// these carry every publish in the window so the breakdown is an average and
// not the one frame that happened to land on the log tick.
static uint64_t g_sbWinMergeUS = 0;
static uint64_t g_sbWinCopyUS = 0;
static uint64_t g_sbWinMergeWasteUS = 0;
static uint64_t g_sbWinDispUS = 0;
static uint64_t g_sbWinLockUS = 0;
static uint64_t g_sbWinSetupUS = 0;
static uint64_t g_sbWinDecodeUS = 0;
static uint64_t g_sbWinPresentUS = 0;
static uint64_t g_sbWinPubUS = 0;
static uint64_t g_sbWinPubMaxUS = 0;
static uint64_t g_sbWinCalls = 0;
static uint64_t g_sbWinNameCalls = 0;
static uint64_t g_sbWinNameSub = 0;
static uint64_t g_sbWinRectCalls = 0;
static uint64_t g_sbWinOptionalCalls = 0;
static uint64_t g_sbWinNTrunc = 0;

// Index 0 to 15 are the geometry layers. 16 is the white filled text layer and is
// NOT in here: it is sampled straight from the app's statusLayer through sb_text_path
// rather than through KVC, because it is text and not a shape the app draws.
//
// 17 and 18 are the name plate background and the white name glyphs. The app
// already built both layers and never shipped them, because this list stopped at
// 16: alertNumBGLayer is the dark plate, and nameTextLayer is the new one. The
// app merges every player's plate into one path and every player's glyphs into
// one path, so these two cost the same two crossings the counter does and do not
// grow with the player count.
#define SB_NAME_BG_INDEX 17
#define SB_NAME_TEXT_INDEX 18
#define SB_PILL_ORDER_BG_INDEX 19
#define SB_PILL_ORDER_TEXT_INDEX 20
#define SB_PILL_DIST_TEXT_INDEX 21
#define SB_PILL_DIVIDER_INDEX 22
#define SB_SHAPE_KEY_COUNT 23
#define SB_LEGACY_CGPATH_KEY_COUNT 19
static const char *kShapeKeys[SB_SHAPE_KEY_COUNT] = {
    "boxLayer", "boxBotLayer", "boxKnockedLayer",
    "boneLayer", "boneBotLayer", "boneKnockedLayer",
    "snaplineLayer", "snaplineBotLayer", "snaplineKnockedLayer",
    "hpFillGreenLayer", "hpFillOrangeLayer", "hpFillRedLayer",
    "bgFillBlackLayer", "alertLayer", "fovLayer", "aimAssistLayer",
    NULL, "alertNumBGLayer", "nameTextLayer",
    "pillOrderBgLayer", "pillOrderTextLayer", "pillDistTextLayer", "pillDividerLayer"
};

static uint64_t dlsym_remote(const char *fn, uint64_t a0, uint64_t a1, uint64_t a2,
                             uint64_t a3, uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7) {
    // Name the remote call that kills the session. g_RC_success is cleared by
    // any failed remote operation, and the device log shows a healthy session
    // (ok=1) at 09:14:48, one publish at 09:14:49 costing 166 ms for two calls,
    // and ok=0 from 09:14:50 onward with no further recovery. persistentPath and
    // ptsBuffer both succeeded, since PUSH-PROBE stayed quiet, so the failure is
    // in one of the drawing calls below. This wrapper sees the symbol name of
    // every one of them, so a 1 to 0 transition names the culprit directly.
    const int okBefore = remote_call_current_success() ? 1 : 0;
    uint64_t r = r_dlsym_call(R_TIMEOUT, fn, a0,a1,a2,a3,a4,a5,a6,a7);
    if (okBefore && !remote_call_current_success()) {
        NSLog(@"[PUSH-DLSYM] %s broke the session (fn=%p)", fn, (const void *)fn);
    }
    return r;
}

// A remote call whose return value nobody reads.
//
// The publish makes 40 to 55 CoreGraphics crossings and the name glyphs are
// most of them. Each one used to pay for two exception round trips: the
// function's own return fault, and then the reply that re-parks the thread,
// which faults a second time so the next call has something to pick up.
//
// Not waiting for the return leaves that fault pending instead, and the next
// crossing picks it up. The thread ends up parked in exactly the state a
// waited call leaves it in -- one pending fault at the 0x401 sentinel -- so
// this changes the cost and not the mechanism.
//
// Only for calls whose result is genuinely ignored. A call whose result is
// read has to stay on dlsym_remote, or it reads the previous call's value
// instead of its own.
static void dlsym_remote_void(const char *fn, uint64_t a0, uint64_t a1, uint64_t a2,
                              uint64_t a3, uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7) {
    const int okBefore = remote_call_current_success() ? 1 : 0;
    (void)r_dlsym_call_void(fn, a0, a1, a2, a3, a4, a5, a6, a7);
    if (okBefore && !remote_call_current_success()) {
        NSLog(@"[PUSH-DLSYM] %s broke the session (fn=%p)", fn, (const void *)fn);
    }
}

static uint64_t now_us(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    uint64_t t = mach_absolute_time();
    return (t * tb.numer / tb.denom) / 1000ULL;
}

static uint64_t sb_build_retained_inv(uint64_t target, const char *selName,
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
    uint64_t r = r_msg(inv, r_sel("retain"), 0, 0, 0, 0);
    if (r_is_objc_ptr(r)) inv = r;
    r_msg2(inv, "setTarget:", target, 0, 0, 0);
    r_msg2(inv, "setSelector:", sel, 0, 0, 0);
    const void *ptrs[4] = { a0, a1, a2, a3 };
    const size_t sizes[4] = { s0, s1, s2, s3 };
    uint64_t tmpBuf = dlsym_remote("malloc", 16, 0, 0, 0, 0, 0, 0, 0);
    if (!tmpBuf) {
        r_msg2_main(inv, "release", 0, 0, 0, 0);
        return 0;
    }
    BOOL ok = YES;
    for (int i = 0; i < 4; i++) {
        if (!ptrs[i] || sizes[i] == 0) continue;
        if (!remote_write(tmpBuf, ptrs[i], sizes[i])) { ok = NO; break; }
        r_msg2(inv, "setArgument:atIndex:", tmpBuf, (uint64_t)(i + 2), 0, 0);
    }
    dlsym_remote("free", tmpBuf, 0, 0, 0, 0, 0, 0, 0);
    if (!ok) {
        r_msg2_main(inv, "release", 0, 0, 0, 0);
        return 0;
    }
    r_msg2(inv, "retainArguments", 0, 0, 0, 0);
    return inv;
}

void SBoardKickWinDeadmanLocked(BOOL enable) {
    if (!remote_call_has_local_state() || !remote_call_current_success()) return;
    uint64_t nsobjCls = r_class("NSObject");
    uint64_t invokeSel = r_sel("invoke");
    uint64_t performMainSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    if (!r_is_objc_ptr(nsobjCls) || !invokeSel || !performMainSel) return;

    if (!enable || !r_is_objc_ptr(g_sbWin)) {
        if (r_is_objc_ptr(g_sbWinDeadmanCancelInv)) {
            r_msg(g_sbWinDeadmanCancelInv, performMainSel, invokeSel, 0, 0, 0);
        } else if (r_is_objc_ptr(g_sbWinDeadmanInv)) {
            r_msg2_main(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                        g_sbWinDeadmanInv, invokeSel, 0, 0);
        }
        g_lastWinDeadmanUS = 0;
        return;
    }

    if (!r_is_objc_ptr(g_sbWinDeadmanInv)) {
        uint64_t hideSel = r_sel("setHidden:");
        uint64_t sig = hideSel ? r_msg2(g_sbWin, "methodSignatureForSelector:", hideSel, 0, 0, 0) : 0;
        uint64_t invCls = r_class("NSInvocation");
        uint64_t inv = (r_is_objc_ptr(sig) && r_is_objc_ptr(invCls))
                       ? r_msg2(invCls, "invocationWithMethodSignature:", sig, 0, 0, 0) : 0;
        if (r_is_objc_ptr(inv)) {
            uint64_t argBuf = dlsym_remote("malloc", 8, 0, 0, 0, 0, 0, 0, 0);
            if (argBuf) {
                dlsym_remote("memset", argBuf, 1, 1, 0, 0, 0, 0, 0);
                uint64_t r = r_msg(inv, r_sel("retain"), 0, 0, 0, 0);
                if (r_is_objc_ptr(r)) inv = r;
                r_msg2(inv, "setTarget:", g_sbWin, 0, 0, 0);
                r_msg2(inv, "setSelector:", hideSel, 0, 0, 0);
                r_msg2(inv, "setArgument:atIndex:", argBuf, 2, 0, 0);
                r_msg2(inv, "retainArguments", 0, 0, 0, 0);
                g_sbWinDeadmanArgBuf = argBuf;
                g_sbWinDeadmanInv = inv;
                uint64_t dmKey = r_sel("mdSbWinDeadman");
                if (dmKey) {
                    dlsym_remote("objc_setAssociatedObject", g_sbWin, dmKey, inv, 1, 0, 0, 0, 0);
                }
            }
        }
    }

    if (!r_is_objc_ptr(g_sbWinDeadmanModes)) {
        uint64_t modeStr = r_nsstr_retained("kCFRunLoopCommonModes");
        uint64_t clsArr = r_class("NSArray");
        if (r_is_objc_ptr(modeStr) && r_is_objc_ptr(clsArr)) {
            uint64_t arr = r_msg2_main(clsArr, "arrayWithObject:", modeStr, 0, 0, 0);
            if (r_is_objc_ptr(arr)) {
                uint64_t r = r_msg(arr, r_sel("retain"), 0, 0, 0, 0);
                g_sbWinDeadmanModes = r_is_objc_ptr(r) ? r : arr;
            }
        }
        if (r_is_objc_ptr(modeStr)) r_msg2_main(modeStr, "release", 0, 0, 0, 0);
    }

    if (r_is_objc_ptr(g_sbWinDeadmanInv) && r_is_objc_ptr(g_sbWinDeadmanModes)) {
        if (!r_is_objc_ptr(g_sbWinDeadmanCancelInv)) {
            uint64_t nilObj = 0;
            g_sbWinDeadmanCancelInv = sb_build_retained_inv(
                nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                &g_sbWinDeadmanInv, sizeof(g_sbWinDeadmanInv),
                &invokeSel, sizeof(invokeSel),
                &nilObj, sizeof(nilObj),
                NULL, 0);
        }
        if (!r_is_objc_ptr(g_sbWinDeadmanArmInv)) {
            double delay = 15.0;
            uint64_t nilObj = 0;
            g_sbWinDeadmanArmInv = sb_build_retained_inv(
                g_sbWinDeadmanInv, "performSelector:withObject:afterDelay:inModes:",
                &invokeSel, sizeof(invokeSel),
                &nilObj, sizeof(nilObj),
                &delay, sizeof(delay),
                &g_sbWinDeadmanModes, sizeof(g_sbWinDeadmanModes));
        }
        if (r_is_objc_ptr(g_sbWinDeadmanCancelInv) && r_is_objc_ptr(g_sbWinDeadmanArmInv)) {
            r_msg(g_sbWinDeadmanCancelInv, performMainSel, invokeSel, 0, 0, 0);
            r_msg(g_sbWinDeadmanArmInv, performMainSel, invokeSel, 0, 0, 0);
        } else {
            double delay = 15.0;
            uint64_t nilObj = 0;
            r_msg2_main(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                        g_sbWinDeadmanInv, invokeSel, 0, 0);
            r_msg2_main_raw(g_sbWinDeadmanInv,
                            "performSelector:withObject:afterDelay:inModes:",
                            &invokeSel, sizeof(invokeSel),
                            &nilObj, sizeof(nilObj),
                            &delay, sizeof(delay),
                            &g_sbWinDeadmanModes, sizeof(g_sbWinDeadmanModes));
        }
        const uint64_t nowUS = now_us();
        if (g_lastWinDeadmanUS != 0 && (nowUS - g_lastWinDeadmanUS) > 14000000ULL && g_sbOverlayOn) {
            r_msg2_main_async(g_sbWin, "setHidden:", 0, 0, 0, 0);
        }
        g_lastWinDeadmanUS = nowUS;
    }
}

// Chords emitted per cubic or quad curve. A quarter turn split into 12 chords
// sits r*(1-cos(7.5deg)) = r*0.0086 off the true arc, which is a fifth of a
// pixel across a 20pt head, so it is not distinguishable from a real curve.
#define SB_CURVE_CHORDS 12

typedef struct {
    NSMutableData *data;
    double landW, landH;
    double lastX, lastY;    // last point emitted, needed as a curve's start
    int haveLast;
} SerCtx;
static uint32_t g_sbSubpathCount = 0;

// Appends one point, rotated into SpringBoard's portrait space. This is the
// only place the landscape geometry and the portrait display meet.
//
//   px = landH - y,  py = x
//
// is a 90 degree rotation with determinant +1, so handedness survives and
// nothing is mirrored. If the overlay ever shows upside down, the other
// rotation is px = y, py = landW - x, and nothing else moves.
static void sbEmit(SerCtx *ctx, uint8_t op, double sx, double sy) {
    CGPoint p;
    p.x = ctx->landH - sy;
    p.y = sx;
    [ctx->data appendBytes:&op length:1];
    [ctx->data appendBytes:&p length:sizeof(p)];
    ctx->lastX = sx;
    ctx->lastY = sy;
    ctx->haveLast = 1;
}

// op stream: 1 = moveTo (starts a NEW subpath), 2 = lineTo.
//
// Curves are emitted as chords, not as their endpoint. Emitting only the
// endpoint of a cubic curve discards both control points, and four of those
// discard the four corners of a circle, which is why every ellipse in this
// overlay rendered as a diamond. The device log confirms the source: a head
// measured bone=128/16, that is four players at four curve elements each.
//
// The earlier attempt at this failed and the reason is worth keeping. It
// subdivided the whole path, so straight segments were divided too, a subpath
// that was already 73 points became 584, the decoder capped a subpath at 1024
// doubles, and the shape was cut in half mid figure. That drew garbage,
// flickered, and left the overlay swallowing touches until the device needed
// a hard reset. Only curves are divided here, so a straight segment costs
// exactly what it cost before. The FOV ring is 73 straight segments and
// arrives as the same 73 points it always did, and a head ellipse goes from 4
// elements to 49, well under the cap.
static void serFunc(void *info, const CGPathElement *e) {
    SerCtx *ctx = (SerCtx *)info;
    if (e->type == kCGPathElementCloseSubpath) return;

    if (e->type == kCGPathElementAddCurveToPoint && ctx->haveLast) {
        const double p0x = ctx->lastX, p0y = ctx->lastY;
        const double p1x = e->points[0].x, p1y = e->points[0].y;
        const double p2x = e->points[1].x, p2y = e->points[1].y;
        const double p3x = e->points[2].x, p3y = e->points[2].y;
        for (int k = 1; k <= SB_CURVE_CHORDS; k++) {
            const double t  = (double)k / (double)SB_CURVE_CHORDS;
            const double mt = 1.0 - t;
            const double b0 = mt*mt*mt, b1 = 3.0*mt*mt*t, b2 = 3.0*mt*t*t, b3 = t*t*t;
            sbEmit(ctx, 2,
                   b0*p0x + b1*p1x + b2*p2x + b3*p3x,
                   b0*p0y + b1*p1y + b2*p2y + b3*p3y);
        }
        return;
    }

    if (e->type == kCGPathElementAddQuadCurveToPoint && ctx->haveLast) {
        const double p0x = ctx->lastX, p0y = ctx->lastY;
        const double p1x = e->points[0].x, p1y = e->points[0].y;
        const double p2x = e->points[1].x, p2y = e->points[1].y;
        for (int k = 1; k <= SB_CURVE_CHORDS; k++) {
            const double t  = (double)k / (double)SB_CURVE_CHORDS;
            const double mt = 1.0 - t;
            sbEmit(ctx, 2,
                   mt*mt*p0x + 2.0*mt*t*p1x + t*t*p2x,
                   mt*mt*p0y + 2.0*mt*t*p1y + t*t*p2y);
        }
        return;
    }

    if (e->type == kCGPathElementMoveToPoint) g_sbSubpathCount++;
    const CGPoint *src = &e->points[0];
    sbEmit(ctx, (e->type == kCGPathElementMoveToPoint) ? 1 : 2, src->x, src->y);
}

// Builds an NSString inside SpringBoard.
//
// +stringWithUTF8String: rather than the alloc and init pair that
// r_nsstr_retained does, for two reasons. The class method autoreleases, so
// there is nothing to leak, and r_nsstr_retained's pair is a +1 retain that
// nothing ever balances. And it is one call instead of two. The cost either way
// is r_alloc_str, which is a malloc, a remote_writeStr and a verification read.
// The text layer's path in the target. Its own CGMutablePath, not the geometry's:
// the counter is filled and the geometry is stroked, and a CAShapeLayer has one
// fill colour, so they cannot share a path without the counter becoming an
// outline or the boxes becoming solid.
//
// Placed here rather than beside the declaration, because it calls dlsym_remote
// and that is defined further down the file.
static uint64_t sb_text_path(void) {
    if (g_sbTextPath) return g_sbTextPath;
    g_sbTextPath = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
    return g_sbTextPath;
}

static uint64_t sb_text_make_nsstring(const char *cstr) {
    uint64_t cls = r_class("NSString");
    uint64_t buf = r_alloc_str(cstr);
    if (!r_is_objc_ptr(cls) || !buf) { if (buf) r_free(buf); return 0; }
    uint64_t s = r_msg2_main(cls, "stringWithUTF8String:", buf, 0,0,0);
    r_free(buf);
    return s;
}

static int sb_text_push_string(uint64_t tl, const char *cstr) {
    if (!cstr) return 0;
    uint64_t s = sb_text_make_nsstring(cstr);
    if (!r_is_objc_ptr(s)) return 0;
    r_msg2_main(tl, "setString:", s, 0,0,0);
    return 1;
}

// Creates a colour in SpringBoard, but only when it has actually changed. The
// counter is one of a small number of flat colours, so after the first few
// changes this costs nothing at all.
//
// The components arrive as four doubles rather than a CGColorRef because the
// colour is read on the app's thread and sent across. A CGColorRef captured
// into a block is not retained under ARC, so between the read and the send the
// app's layer could have replaced it and the pointer would be stale. Four
// doubles cannot go stale.
static void sb_text_ensure_color(SbTextSlot *sl, uint64_t tl,
                                double cr, double cg, double cb, double ca) {
    const float r = (float)cr, g = (float)cg, b = (float)cb, a = (float)ca;
    if (sl->color && fabsf(r - sl->r) < 0.004f && fabsf(g - sl->g) < 0.004f &&
        fabsf(b - sl->b) < 0.004f && fabsf(a - sl->a) < 0.004f) return;
    uint64_t cls = r_class("UIColor");
    if (!r_is_objc_ptr(cls)) return;
    double v[4] = { r, g, b, a };
    uint64_t cObj = r_msg2_main_raw(cls, "colorWithRed:green:blue:alpha:",
                                    &v[0], 8, &v[1], 8, &v[2], 8, &v[3], 8);
    uint64_t cCG = r_is_objc_ptr(cObj) ? r_msg2_main(cObj, "CGColor", 0,0,0,0) : 0;
    if (!r_is_objc_ptr(cCG)) return;
    sl->color = cCG; sl->r = r; sl->g = g; sl->b = b; sl->a = a;
    r_msg2_main(tl, "setForegroundColor:", cCG, 0,0,0);
}

// Places the label so that, after the quarter turn, its glyphs occupy exactly
// the portrait rectangle the app's frame maps to.
//
// The arithmetic is written out because getting it wrong is invisible from the
// screen, and the first version of it was wrong.
//
// sbEmit sends landscape (sx, sy) to portrait (landH - sy, sx), so a frame of
// (x, y, w, h) has its corners at
//
//   (x,     y    ) -> (landH - y,     x    )
//   (x + w, y + h) -> (landH - y - h, x + w)
//
// which is the portrait rect x in [landH - y - h, landH - y], y in [x, x + w].
// The two ends of the x range differ by h because the rotation swaps the axes:
// the frame's height is what the portrait rect measures across.
//
// A quarter turn maps the layer's local (u, v) to portrait (-v, u) about the
// anchor, so with the anchor at the top left and bounds (0, 0, w, h) the drawn
// extent at position P is
//
//   x in [P.x - h, P.x]      y in [P.y, P.y + w]
//
// Matching the two ranges gives P.x = landH - y and P.y = x. That is the whole
// formula. The first version added h to P.x, which asked for one frame height
// too much: with the real numbers (x=312, y=25, h=29, landH=390) it wanted
// P.x = 394 instead of 365, so the band covered portrait x in [365, 394] on a
// screen 390 wide. Nine points hung off the edge and the rest of it sat under
// the game's own top HUD, which is why the count was in the wrong place and not
// visible at the same time.
//
// Both rotations have determinant +1, so the glyphs are not mirrored. The
// baseline runs the way the player's does, because landscape +x is portrait +y,
// and the text's up is portrait +x, which is landscape up.
static void sb_text_place(uint64_t tl, const CGRect *appFrame, double landH) {
    const double w = appFrame->size.width, h = appFrame->size.height;
    double bnd[4] = { 0.0, 0.0, w, h };
    r_msg2_main_raw(tl, "setBounds:", bnd, 32, NULL,0,NULL,0,NULL,0);
    double pos[2] = { landH - appFrame->origin.y, appFrame->origin.x };
    r_msg2_main_raw(tl, "setPosition:", pos, 16, NULL,0,NULL,0,NULL,0);
    double t[6] = { 0.0, 1.0, -1.0, 0.0, 0.0, 0.0 };   // +90 degrees
    r_msg2_main_raw(tl, "setAffineTransform:", t, 48, NULL,0,NULL,0,NULL,0);
    NSLog(@"[SB-TEXT] place app=%.0f,%.0f,%.0f,%.0f pos=%.0f,%.0f -> portrait x %.0f..%.0f y %.0f..%.0f (landH=%.0f)",
          appFrame->origin.x, appFrame->origin.y, w, h, pos[0], pos[1],
          pos[0] - h, pos[0], pos[1], pos[1] + w, landH);
}

// Drops every text slot. The layers, the colours and the alignment string are
// all objects inside the target, and the strings the slots remember describe a
// session that is going away. They are dropped, not released: the target's
// allocator and its autorelease pool are not ours to drive from a teardown.
static void sb_text_forget(void) {
    for (int i = 0; i < SB_TEXT_SLOTS; i++) {
        g_sbText[i].layer = 0;
        g_sbText[i].color = 0;
        g_sbText[i].r = g_sbText[i].g = g_sbText[i].b = g_sbText[i].a = -1;
        g_sbText[i].last[0] = 0;
        g_sbText[i].hidden = 1;
    }
    g_sbAlignStr = 0;
}

// Mirrors one CATextLayer from the app into a CATextLayer in SpringBoard.
//
// Slots are fixed and a layer is built the first time its slot is used, so the
// cost of a label that has not changed is zero: the string is compared and the
// function returns. That comparison is the entire design. A name label that
// changes every frame would cost about seven calls every frame, and twenty of
// them would be thousands of calls a second, which is why the pool alone is not
// enough for the per player text and the update rate has to come down too.
//
// The caller supplies the text, the colour components, the frame and the size
// rather than this reading the app's layer. That is not tidiness, it is a race:
// the app writes statusLayer.string on its own thread, and a background thread
// reading it mid write is a torn read waiting to happen. The existing code draws
// the same line by copying the serialised bytes on the calling thread and only
// decoding them on the publish thread, and the text is read the same way.
// Turns CoreAnimation's implicit animation off for one update.
//
// The geometry layer gets a clean repaint because sb_disable_layer_actions
// nulls "path" in its actions dictionary. A CATextLayer also animates bounds
// and position by default, and this label's frame moves every time the string or
// the font size changes, so without this the glyphs ease from the old frame to
// the new one instead of jumping. That is the flicker that was reported, and it
// was not the string changing: the number was changing and each change was being
// animated.
//
// A transaction is three calls and it covers string and hidden as well, where an
// actions dictionary needs three keys at about seven calls each to set up. It
// also replaces the trick of setting the string before addSublayer:, because the
// fade on a newly added sublayer is itself a transaction and this turns those
// off too.
// The glyph outline for a string, as a filled path, built in this process.
//
// Built here, in the app's own process, where CoreText is free. That is the whole
// point: the same characters in a CATextLayer on the far side of the process
// boundary make SpringBoard's main thread lay them out and rasterise them, and the
// device log put that at 391 to 822ms for a two digit number.
//
// CTFontCreatePathForGlyph and not CTLineCreatePath. The latter is a macOS API and
// is not in the iOS SDK at all, so the outline is assembled a glyph at a time and
// the advances are added by hand. CTFontGetGlyphsForCharacters supplies the glyph
// indices and CTFontGetAdvancesForGlyph supplies the widths, which is the same
// arithmetic CTLine would have done.
//
// The result is positioned the way CATextLayer had been positioning it inside the
// app's own frame, centred horizontally, so the counter does not move on screen
// when this replaces it.
static CGPathRef sb_text_glyphs(const char *utf8, CGFloat size, CGRect frame) {
    if (!utf8 || !*utf8) return NULL;
    NSString *s = [NSString stringWithUTF8String:utf8];
    if (!s.length) return NULL;

    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, size, NULL);
    if (!font) font = CTFontCreateWithName(CFSTR("HelveticaNeue-Bold"), size, NULL);
    if (!font) font = CTFontCreateWithName(CFSTR("Arial-BoldMT"), size, NULL);
    if (!font) return NULL;

    // UTF-8 to unichar. Surrogate pairs are not handled: the counter is digits
    // and a dash, and a name would need a proper decoder rather than a second
    // guess at one.
    UniChar ch[64];
    CFIndex n = 0;
    for (const unsigned char *p = (const unsigned char *)utf8; *p && n < 64; ) {
        unsigned int cp;
        if (*p < 0x80)                { cp = *p++; }
        else if ((*p & 0xE0) == 0xC0) { cp = (*p++ & 0x1F) << 6; cp |= (*p++ & 0x3F); }
        else if ((*p & 0xF0) == 0xE0) { cp = (*p++ & 0x0F) << 12;
                                         cp |= (*p++ & 0x3F) << 6; cp |= (*p++ & 0x3F); }
        else                          { cp = 0xFFFD; p++; }
        if (cp > 0xFFFF) { cp = 0xFFFD; }
        ch[n++] = (UniChar)cp;
    }
    if (n == 0) { CFRelease(font); return NULL; }

    CGGlyph glyphs[64];
    CGSize advances[64];
    if (!CTFontGetGlyphsForCharacters(font, ch, glyphs, n)) { CFRelease(font); return NULL; }

    // Count last, after the arrays, and the orientation second. Read out of
    // CTFont.h rather than assumed: the obvious order is not this one, and the
    // compiler caught the guess twice. It also returns the summed advance, so
    // there is no second pass to measure the width with.
    const double totalW = CTFontGetAdvancesForGlyphs(
            font, kCTFontOrientationHorizontal, glyphs, advances, n);
    if (totalW <= 0.0) { CFRelease(font); return NULL; }

    // CATextLayer centred the string in the frame, so the first glyph starts half
    // the shortfall in, and the baseline sits where the frame's vertical middle
    // puts it.
    const double descent = CTFontGetDescent(font);
    const double ascent  = CTFontGetAscent(font);
    const double dx = frame.origin.x + (frame.size.width - totalW) * 0.5;
    const double dy = frame.origin.y + (frame.size.height + ascent + descent) * 0.5 - descent;

    CGMutablePathRef out = CGPathCreateMutable();
    double penX = dx;
    for (CFIndex i = 0; i < n; i++) {
        if (glyphs[i] != 0) {
            // d = -1, and that is the whole fix for the text reading backwards.
            //
            // CoreText hands back glyph outlines in font space, where y grows
            // upwards from the baseline. Everything else in this file works in the
            // app's space, where y grows downwards: sbEmit's px = landH - sy says
            // so, and the geometry is visibly correct on the device. Placing a
            // font-space path into that space without flipping it puts every glyph
            // the right way up in a coordinate system that runs the other way, so
            // the counter came out mirrored along the baseline.
            //
            // So one scale of -1 on y, then the translation. CGAffineTransformMake
            // builds [a b 0; c d 0; tx ty 1] applied as (u*a + v*c + tx, u*b +
            // v*d + ty), which with c = 0 and d = -1 sends a glyph above the
            // baseline, v positive, to y below the baseline point: above it on a
            // screen.
            CGAffineTransform m = CGAffineTransformMake(1.0, 0.0, 0.0, -1.0, penX, dy);
            CGPathRef g = CTFontCreatePathForGlyph(font, glyphs[i], &m);
            if (g) { CGPathAddPath(out, NULL, g); CGPathRelease(g); }
        }
        penX += advances[i].width;
    }
    CFRelease(font);

    if (CGPathIsEmpty(out)) { CGPathRelease(out); return NULL; }
    return out;
}

static void sb_text_txn_begin(void) {
    uint64_t tx = r_class("CATransaction");
    if (!r_is_objc_ptr(tx)) return;
    r_msg2_main(tx, "begin", 0,0,0,0);
    r_msg2_main(tx, "setDisableActions:", 1, 0,0,0);
}

static void sb_text_txn_end(void) {
    uint64_t tx = r_class("CATransaction");
    if (r_is_objc_ptr(tx)) r_msg2_main(tx, "commit", 0,0,0,0);
}

static void sb_text_send(int slot, NSString *text,
                         double cr, double cg, double cb, double ca,
                         CGRect frame, CGFloat fontSize, double landH) {
    if (slot < 0 || slot >= SB_TEXT_SLOTS) return;
    SbTextSlot *sl = &g_sbText[slot];

    if (!text || text.length == 0) {
        if (r_is_objc_ptr(sl->layer) && !sl->hidden) {
            sb_text_txn_begin();
            r_msg2_main(sl->layer, "setHidden:", 1, 0,0,0);
            sb_text_txn_end();
            sl->hidden = 1;
        }
        return;
    }
    const char *c = text.UTF8String;
    if (!c) return;
    // The common case. Nothing to say and nothing to do.
    if (r_is_objc_ptr(sl->layer) && !sl->hidden && strcmp(c, sl->last) == 0) return;

    if (!r_is_objc_ptr(sl->layer)) {
        uint64_t tl = r_msg2_main(r_class("CATextLayer"), "layer", 0,0,0,0);
        if (!r_is_objc_ptr(tl)) { NSLog(@"[SB-TEXT] +[CATextLayer layer] nil"); return; }
        sl->layer = tl;
        // Anchor at the top left so position and bounds mean what they say. With
        // the default centre anchor a transform turns about the middle and the
        // frame has to be solved backwards, which is where the first attempt at
        // this went wrong.
        double zero[2] = { 0.0, 0.0 };
        r_msg2_main_raw(tl, "setAnchorPoint:", zero, 16, NULL,0,NULL,0,NULL,0);
        // "center", and not "kCAAlignCenter".
        //
        // alignmentMode takes a string, and kCAAlignCenter is the name of the
        // constant whose value is @"center". Passing the constant's name passes
        // a string the target has never heard of, so the setter keeps the
        // default, the default is natural, and natural puts the glyphs against
        // the leading edge of the bounds. That is a left aligned label in a
        // frame built to be centred, which put the count about 45 points left of
        // the middle on the device. There is no warning for it: a CALayer
        // accepts any string here and simply does not recognise it.
        //
        // Built once and shared by every slot. r_nsstr_retained is about six
        // operations and the value never changes.
        if (!r_is_objc_ptr(g_sbAlignStr)) g_sbAlignStr = r_nsstr_retained("center");
        if (r_is_objc_ptr(g_sbAlignStr)) r_msg2_main(tl, "setAlignmentMode:", g_sbAlignStr, 0,0,0);
        // Without this the glyphs rasterise at scale 1 and are scaled up, which
        // on a 3x panel is the difference between readable and a grey smear.
        double cs = (double)[UIScreen mainScreen].scale;
        r_msg2_main_raw(tl, "setContentsScale:", &cs, 8, NULL,0,NULL,0,NULL,0);
        // Above the geometry layer at 100, so text is not drawn through a box.
        double z = 200.0;
        r_msg2_main_raw(tl, "setZPosition:", &z, 8, NULL,0,NULL,0,NULL,0);
        // No font is set. CATextLayer falls back to Helvetica and a real
        // CFTypeRef would need CGFontCreateWithFontName inside the target. The
        // app draws its text in a loaded font, so the two will not match, and
        // matching is worth less than the calls.
        sl->last[0] = 0;
        sl->color = 0; sl->r = sl->g = sl->b = sl->a = -1;
    }

    double fs = (double)fontSize;
    sb_text_txn_begin();
    r_msg2_main_raw(sl->layer, "setFontSize:", &fs, 8, NULL,0,NULL,0,NULL,0);
    sb_text_ensure_color(sl, sl->layer, cr, cg, cb, ca);
    sb_text_place(sl->layer, &frame, landH);
    if (!sb_text_push_string(sl->layer, c)) { sb_text_txn_end(); return; }
    snprintf(sl->last, sizeof(sl->last), "%s", c);
    if (sl->hidden) {
        r_msg2_main(sl->layer, "setHidden:", 0, 0,0,0);
        sl->hidden = 0;
        uint64_t cl = r_msg2_main(g_sbCanvas, "layer", 0,0,0,0);
        // The string is in before the layer joins the hierarchy, so the implicit
        // fade CoreAnimation puts on a newly added sublayer has nothing to fade
        // from. The transaction above covers it as well, and this ordering is
        // kept because it costs nothing.
        if (r_is_objc_ptr(cl)) r_msg2_main(cl, "addSublayer:", sl->layer, 0,0,0);
        sb_text_txn_end();
        NSLog(@"[SB-TEXT] slot %d live \"%s\" size=%.0f canvas=%d", slot, sl->last, fs,
              (int)r_is_objc_ptr(cl));
        return;
    }
    sb_text_txn_end();
    NSLog(@"[SB-TEXT] slot %d set \"%s\" size=%.0f", slot, sl->last, fs);
}

// The counter's outline as it stands, or NULL when it should not be drawn. Cached
// by string and size, so CoreText runs on a change and not on a frame.
static CGPathRef sb_text_glyph_path_for_string(const char *c, CGFloat size, CGRect frame) {
#if SB_IOSURFACE_RENDER
    if (!g_sbTextShape && !g_iosReady) return NULL;
#else
    if (!g_sbTextShape) return NULL;
#endif
    if (!c || !*c || size <= 0.5) return NULL;
    if (g_sbTextGlyphPath && g_sbTextGlyphFor[0] != 0 &&
        strcmp(c, g_sbTextGlyphFor) == 0 && g_sbTextGlyphSize == (double)size) {
        return g_sbTextGlyphPath;
    }
    if (g_sbTextGlyphPath) { CGPathRelease(g_sbTextGlyphPath); g_sbTextGlyphPath = NULL; }
    g_sbTextGlyphFor[0] = 0;
    CGPathRef built = sb_text_glyphs(c, size, frame);
    if (!built) return NULL;
    g_sbTextGlyphPath = built;
    snprintf(g_sbTextGlyphFor, sizeof(g_sbTextGlyphFor), "%s", c);
    g_sbTextGlyphSize = (double)size;
    return g_sbTextGlyphPath;
}

static CGPathRef sb_text_glyph_path_for_frame(UIView *espView) {
#if SB_IOSURFACE_RENDER
    if (!g_sbTextShape && !g_iosReady) return NULL;
#else
    if (!g_sbTextShape) return NULL;
#endif
    if (!ESPPrefsAnyESPEnabled() ||
        !ESPPrefsBool(@"Count", YES)) return NULL;

    id sl = [espView valueForKey:@"statusLayer"];
    if (![sl isKindOfClass:[CATextLayer class]]) return NULL;
    CATextLayer *src = (CATextLayer *)sl;
    NSString *want = (NSString *)src.string;
    if (!want.length || src.hidden) return NULL;
    const char *c = want.UTF8String;
    if (!c || !*c) return NULL;
    return sb_text_glyph_path_for_string(c, src.fontSize, src.frame);
}

// textPath is the counter's outline, or NULL. Passed in rather than fetched, so
// the caller decides when a glyph rebuild happens.
static BOOL mergePaths(UIView *espView, CGPathRef textPath, NSMutableData *d) {
    [d setLength:0];

    SerCtx ctx = { .data = d, .landW = 0, .landH = 0, .lastX = 0, .lastY = 0, .haveLast = 0 };
    {
        const CGRect vb = espView.bounds;
        ctx.landW = (vb.size.width  > vb.size.height) ? vb.size.width  : vb.size.height;
        ctx.landH = (vb.size.width  > vb.size.height) ? vb.size.height : vb.size.width;
    }
    g_sbSubpathCount = 0;

    // Each layer is serialised separately and preceded by a layer marker, rather
    // than all sixteen being merged into one path first. The merge destroyed the
    // only information that told the decoder what a shape was, and without it a
    // two point subpath is ambiguous: a snapline, the head diamond, a bone, an
    // alert tick. Guessing that wrong cost twice. Dropping the bucket deleted the
    // snaplines and the user saw none. Admitting the whole bucket brought the
    // head diamonds back, so one player showed two lines, and it cost two remote
    // calls each which took the frame from 15 calls to 115.
    //
    // The marker is what makes the bucket decidable: draw the snapline layers,
    // drop the rest.
    int emitted = 0;
    // Names first. They are the most call-hungry layer (one polyline per glyph
    // outline), and the old order put them after the geometry, so a crowded
    // frame spent the whole call budget on snaplines and dropped every name.
    // Boxes and HP are rectangles and still flush in the batch at the end.
    int layerOrder[SB_LEGACY_CGPATH_KEY_COUNT];
    int orderCount = 0;
    layerOrder[orderCount++] = SB_NAME_BG_INDEX;
    layerOrder[orderCount++] = SB_NAME_TEXT_INDEX;
    for (int i = 0; i < SB_LEGACY_CGPATH_KEY_COUNT; i++) {
        if (i == SB_NAME_BG_INDEX || i == SB_NAME_TEXT_INDEX) continue;
        layerOrder[orderCount++] = i;
    }
    for (int oi = 0; oi < orderCount; oi++) {
        const int i = layerOrder[oi];
        // Slot 16 is the counter's text layer, which is sampled through
        // sb_text_path and not through KVC, so it has no key here.
        if (!kShapeKeys[i]) continue;
        NSString *key = [NSString stringWithUTF8String:kShapeKeys[i]];
        // valueForKey: on a key the view does not declare raises
        // NSUndefinedKeyException, which would take SpringBoard down. A missing
        // layer is a cosmetic problem, never a reason to die, so the selector is
        // checked first. This is not defensive paranoia: the two new keys are
        // read out of the game's view and the app side of this is a separate
        // change that can legitimately land later or not at all.
        if (![espView respondsToSelector:NSSelectorFromString(key)]) continue;
        id val = [espView valueForKey:key];
        if (![val isKindOfClass:[CAShapeLayer class]]) continue;
        CGPathRef p = ((CAShapeLayer *)val).path;
        if (!p || CGPathIsEmpty(p)) continue;
        uint8_t tag = 4;                       // op 4 = start of a layer
        uint8_t idx = (uint8_t)i;
        [d appendBytes:&tag length:1];
        [d appendBytes:&idx length:1];
        CGPathApply(p, &ctx, serFunc);
        emitted = 1;
    }
    // The counter's glyphs go into the same stream, after the sixteen, with a
    // marker of their own. Not a second stream: the decoder already reads one
    // layer marker per run and already switches on it, so one more index costs a
    // compare and rides the existing framing.
    if (textPath) {
        uint8_t ttag = 4;
        uint8_t tidx = SB_TEXT_LAYER_INDEX;
        [d appendBytes:&ttag length:1];
        [d appendBytes:&tidx length:1];
        CGPathApply(textPath, &ctx, serFunc);
        emitted = 1;
    }

    if (!emitted) return NO;

    uint32_t h = 2166136261u;
    for (NSUInteger i = 0; i < d.length; i++) {
        h ^= ((const uint8_t *)d.bytes)[i]; h *= 16777619u;
    }
    // Never suppress a frame. The hash comparison is gone.
    //
    // It looked safe because it required the hash and the length to both match,
    // but identical geometry across consecutive frames is the normal case
    // whenever the camera is still, which is most of the time. The device log
    // made the symptom exact: with the camera parked the screen showed two
    // lines for one player, and nudging the camera dropped it back to one. Both
    // were correct frames, but only one was being sent, so the other stayed on
    // screen indefinitely.
    //
    // A redundant repaint costs a handful of remote calls in a budget that has
    // room for them. A stale frame is what the user is looking at instead.
    (void)h;
    g_sbPathHash = h;
    g_sbLastPathBytes = d.length;
    return YES;
}

static void sb_forget_local_paint_state_ex(bool allowRemote) {
    // Only invoke remote release/free when g_sbIoLock is held and the remote session is healthy;
    // calling into a dead/poisoned or concurrent session causes hangs or 0x401 races.
    const bool canCallRemote = allowRemote && remote_call_has_local_state() && remote_call_current_success();
    // Fl0rk: release_all_cached_main_invocations / forget_remote_state (local side)
    if (r_is_objc_ptr(g_sbSetPathInv) && canCallRemote) {
        r_msg2(g_sbSetPathInv, "release", 0,0,0,0);
    }
    if (g_sbSetPathArgBuf && canCallRemote) {
        dlsym_remote("free", g_sbSetPathArgBuf, 0,0,0,0,0,0,0);
    }
    g_sbSetPathInv = 0;
    g_sbSetPathArgBuf = 0;
    g_sbPerformMainSel = 0;
    g_sbInvokeSel = 0;
    if (r_is_objc_ptr(g_sbTextInv) && canCallRemote) {
        r_msg2(g_sbTextInv, "release", 0,0,0,0);
    }
    if (g_sbTextArgBuf && canCallRemote) {
        dlsym_remote("free", g_sbTextArgBuf, 0,0,0,0,0,0,0);
    }
    g_sbTextInv = 0;
    g_sbTextArgBuf = 0;
    g_sbPersistentPath = 0;
    g_sbMirrorPtsBuf = 0;
    // The point buffer died with the session, so the bump into it starts over.
    // A new session gets a new buffer and the old offset would point past its
    // end.
    g_sbPtsOffset = 0;
    // The remote session is going away, so the path it was holding is not ours to
    // release later. Clearing it here also puts the off edge back to "nothing is
    // showing", so a rearmed overlay that starts with the counter off does not try
    // to clear a layer from the previous session.
    g_sbTextPath = 0;
    s_sbTextLive = 0;
    g_sbSecureField = 0;
    g_sbSecureCanvas = 0;
    g_sbAppliedStreamer = -1;
    // The name layers die with the session that created them, and so must the
    // paths they were handed. A new session gets new layers and new paths, so
    // holding the old ones here would be a dangling pointer into a dead overlay.
    g_sbNameBgShape = 0;
    g_sbNameTextShape = 0;
    g_sbNameTextFill = 0;
    g_sbNameBgPath = 0;
    g_sbNameTextPath = 0;
    s_sbNameBgLive = 0;
    s_sbNameTextLive = 0;
    for (int i = 0; i < 2; i++) {
        if (r_is_objc_ptr(g_sbNameInv[i]) && canCallRemote) {
            r_msg2(g_sbNameInv[i], "release", 0,0,0,0);
        }
        if (g_sbNameArgBuf[i] && canCallRemote) {
            dlsym_remote("free", g_sbNameArgBuf[i], 0,0,0,0,0,0,0);
        }
        g_sbNameInv[i] = 0;
        g_sbNameArgBuf[i] = 0;
    }
#if SB_IOSURFACE_RENDER
    for (int i = 0; i < SB_IOS_BUFFERS; i++) {
        if (r_is_objc_ptr(g_sbSetContentsInv[i]) && canCallRemote) {
            r_msg2(g_sbSetContentsInv[i], "release", 0,0,0,0);
        }
        if (g_sbSetContentsArgBuf[i] && canCallRemote) {
            dlsym_remote("free", g_sbSetContentsArgBuf[i], 0,0,0,0,0,0,0);
        }
        if (r_is_objc_ptr(g_iosSbSurf[i]) && canCallRemote) {
            r_msg2(g_iosSbSurf[i], "release", 0,0,0,0);
        }
        g_sbSetContentsInv[i] = 0;
        g_sbSetContentsArgBuf[i] = 0;
        g_iosSbSurf[i] = 0;
        g_iosSbBase[i] = 0;
        g_iosPrevRemoteBandMask[i] = 0;
    }
    if (g_iosSbStageBuf && canCallRemote) {
        dlsym_remote("free", g_iosSbStageBuf, 0,0,0,0,0,0,0);
    }
    g_iosSbStageBuf = 0;
    g_iosReady = NO;
    g_iosLastPresentedBuf = 0;
    g_iosLastPresentedMask = 0;
    g_iosStagedValid = 0;
    g_iosStagedHasContent = 0;
    if (r_is_objc_ptr(g_sbCommonModesArr) && canCallRemote) {
        r_msg2(g_sbCommonModesArr, "release", 0,0,0,0);
    }
    g_sbCommonModesArr = 0;
    pthread_mutex_lock(&g_iosMailMtx);
    if (g_iosHasPendingSnap) {
        sb_ios_release_snapshot(&g_iosPendingSnap);
        g_iosHasPendingSnap = 0;
    }
    pthread_mutex_unlock(&g_iosMailMtx);
    __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
#endif
    g_sbPathHash = 0;
    g_sbLastPathBytes = 0;
    g_sbLastSubpaths = 0;
    g_sbLastCalls = 0;
    g_sbNextPublishUS = 0;
    sb_text_forget();
    // The hold ring outlives the session pointer, so it is emptied here rather
    // than left for the next SBoardStartOverlay to overwrite.
    for (int k = 0; k < SB_PATH_HOLD_FRAMES; k++) g_sbPathRing[k] = 0;
    g_sbPathRingAt = 0;
    if (canCallRemote && r_is_objc_ptr(g_sbWinDeadmanInv)) {
        uint64_t invokeSel = r_sel("invoke");
        uint64_t nsobjCls = r_class("NSObject");
        if (invokeSel && r_is_objc_ptr(nsobjCls)) {
            r_msg2_main(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                        g_sbWinDeadmanInv, invokeSel, 0, 0);
        }
        r_msg2_main(g_sbWinDeadmanInv, "release", 0, 0, 0, 0);
    }
    if (canCallRemote && r_is_objc_ptr(g_sbWinDeadmanCancelInv)) {
        r_msg2_main(g_sbWinDeadmanCancelInv, "release", 0, 0, 0, 0);
    }
    if (canCallRemote && r_is_objc_ptr(g_sbWinDeadmanArmInv)) {
        r_msg2_main(g_sbWinDeadmanArmInv, "release", 0, 0, 0, 0);
    }
    if (canCallRemote && r_is_objc_ptr(g_sbWinDeadmanModes)) {
        r_msg2_main(g_sbWinDeadmanModes, "release", 0, 0, 0, 0);
    }
    if (canCallRemote && g_sbWinDeadmanArgBuf) {
        dlsym_remote("free", g_sbWinDeadmanArgBuf, 0, 0, 0, 0, 0, 0, 0);
    }
    g_sbWinDeadmanInv = 0;
    g_sbWinDeadmanCancelInv = 0;
    g_sbWinDeadmanArmInv = 0;
    g_sbWinDeadmanModes = 0;
    g_sbWinDeadmanArgBuf = 0;
    g_lastWinDeadmanUS = 0;
    SBoardMenuForgetLocalStateEx(allowRemote ? YES : NO);
}

static void sb_forget_local_paint_state(void) {
    sb_forget_local_paint_state_ex(true);
}

/// Drops local overlay/IOSurface handles and tears down the broken RemoteCall session
/// before rebuilding. Caller must hold g_sbIoLock and NOT hold g_sbLock.
static void sb_reset_broken_session_locked(uint64_t rearmDelayUS) {
    pthread_mutex_lock(&g_sbLock);
    g_sbOverlayOn = NO;
    g_sbWin = 0;
    g_sbShape = 0;
    g_sbCanvas = 0;
    pthread_mutex_unlock(&g_sbLock);
    sb_forget_local_paint_state();
    destroy_remote_call();
    if (rearmDelayUS > 0) {
        g_sbRearmAfterUS = now_us() + rearmDelayUS;
    }
}

static void sb_disable_layer_actions(uint64_t layer) {
    if (!r_is_objc_ptr(layer)) return;
    uint64_t NSMutableDictionary = r_class("NSMutableDictionary");
    uint64_t NSNullCls = r_class("NSNull");
    if (!r_is_objc_ptr(NSMutableDictionary) || !r_is_objc_ptr(NSNullCls)) return;
    uint64_t dict = r_msg2_main(NSMutableDictionary, "dictionary", 0,0,0,0);
    uint64_t nullObj = r_msg2_main(NSNullCls, "null", 0,0,0,0);
    static const char *const kActionKeys[] = {
        "path", "contents", "contentsScale", "bounds", "position", "hidden", "opacity"
    };
    if (r_is_objc_ptr(dict) && r_is_objc_ptr(nullObj)) {
        for (size_t i = 0; i < sizeof(kActionKeys) / sizeof(kActionKeys[0]); i++) {
            uint64_t key = r_nsstr_retained(kActionKeys[i]);
            if (r_is_objc_ptr(key)) {
                r_msg2_main(dict, "setObject:forKey:", nullObj, key, 0, 0);
                r_msg2(key, "release", 0,0,0,0);
            }
        }
        r_msg2_main(layer, "setActions:", dict, 0,0,0);
    }
}

static uint64_t persistentPath(void) {
    if (g_sbPersistentPath) return g_sbPersistentPath;
    g_sbPersistentPath = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
    return g_sbPersistentPath;
}

// The point buffer in the target, and the bump pointer into it.
//
// The buffer holds every set of points one publish hands to CoreGraphics. It
// used to be 64KB and every call reused the same place in it, which was safe
// only because every call was waited for: the target read the points after
// the reply, and the next write could not happen until that call had
// returned.
//
// The calls that do not need a return value are not waited for, and that
// breaks the reuse. The target reads the points after the reply, so a write
// that follows the reply can land in the buffer the target has not read yet,
// and the path is then built from the wrong points: the name comes out as
// another name's glyphs, or as noise.
//
// So every set of points gets its own region, and a region is only recycled
// after a waited call has proved that the calls before it have returned. The
// buffer holds several publishes, so the recycling is rare.
#define SB_PTS_CAPACITY (512 * 1024)

static uint64_t ptsBuffer(void) {
    if (g_sbMirrorPtsBuf) return g_sbMirrorPtsBuf;
    g_sbMirrorPtsBuf = dlsym_remote("malloc", SB_PTS_CAPACITY, 0,0,0,0,0,0,0);
    return g_sbMirrorPtsBuf;
}

// Reserve room for one set of points and return where it goes, or 0 when the
// request cannot be satisfied.
//
// Out of room means the buffer has to be recycled, and recycling is only
// allowed once everything written into it has been read. A waited call is
// that proof: its wait1 consumes the pending fault of the last call that was
// not waited for, and a call cannot leave a pending fault before it has
// returned. So one waited call, and the buffer is free again.
static uint64_t sb_pts_reserve(size_t bytes) {
    if (bytes > SB_PTS_CAPACITY) return 0;
    if (g_sbPtsOffset + bytes > SB_PTS_CAPACITY) {
        (void)dlsym_remote("getpid", 0,0,0,0,0,0,0,0);
        g_sbPtsOffset = 0;
    }
    const uint64_t addr = ptsBuffer() + g_sbPtsOffset;
    g_sbPtsOffset += bytes;
    return addr;
}

static BOOL sb_ensure_setpath_invocation(void) {
    if (r_is_objc_ptr(g_sbSetPathInv) && g_sbSetPathArgBuf) return YES;
    if (!r_is_objc_ptr(g_sbShape)) return NO;

    uint64_t rp = persistentPath();
    if (!rp) return NO;

    uint64_t setPathSel = r_sel("setPath:");
    if (!setPathSel) return NO;

    uint64_t sigSel = r_sel("methodSignatureForSelector:");
    uint64_t sig = r_msg(g_sbShape, sigSel, setPathSel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return NO;

    uint64_t NSInvocation = r_class("NSInvocation");
    if (!r_is_objc_ptr(NSInvocation)) return NO;

    uint64_t inv = r_msg(NSInvocation, r_sel("invocationWithMethodSignature:"), sig, 0, 0, 0);
    if (!r_is_objc_ptr(inv)) return NO;
    r_msg2(inv, "retain", 0, 0, 0, 0);

    r_msg2(inv, "setTarget:", g_sbShape, 0, 0, 0);
    r_msg2(inv, "setSelector:", setPathSel, 0, 0, 0);

    uint64_t argBuf = dlsym_remote("malloc", 8, 0,0,0,0,0,0,0);
    if (!argBuf) {
        r_msg2(inv, "release", 0, 0, 0, 0);
        return NO;
    }
    remote_write64(argBuf, rp);
    r_msg2(inv, "setArgument:atIndex:", argBuf, 2, 0, 0);
    r_msg2(inv, "retainArguments", 0, 0, 0, 0);

    g_sbSetPathInv = inv;
    g_sbSetPathArgBuf = argBuf;
    g_sbPerformMainSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    g_sbInvokeSel = r_sel("invoke");
    NSLog(@"[SBOverlay] GeometryPathInvocation=0x%llx path=0x%llx", inv, rp);
    return YES;
}

static void sb_invoke_cached_main_raw(void) {
    if (!sb_ensure_setpath_invocation()) {
        uint64_t rp = persistentPath();
        if (rp) r_msg2_main_async(g_sbShape, "setPath:", rp, 0,0,0);
        return;
    }
    remote_write64(g_sbSetPathArgBuf, persistentPath());
    // Read the pointer back before handing it over.
    //
    // remote_write64 is a memcpy into a page shared with the target, and the page
    // it writes can be an alias that is no longer the target's live page, in which
    // case it returns true and the target never sees the bytes. That is not a
    // guess: RemoteCall.h says so in as many words about remote_write, and
    // remote_objc.m wrote r_write_remote_arg, with a cache clear plus a read-back
    // compare and three retries, precisely to defend against it. Every argument
    // marshalling call uses that helper. This one does not, and this one decides
    // which frame the screen shows.
    //
    // A failed write here means setPath: receives last frame's path, or one the
    // hold ring has already released, so the layer draws a stale frame or nothing
    // and the line blinks. Cost of checking is one memcpy from a page we already
    // have mapped, no crossing, and skipping one present beats drawing a wrong
    // one.
    {
        const uint64_t want = persistentPath();
        if (remote_read64(g_sbSetPathArgBuf) != want) {
            g_sbPathArgMisses++;
            return;
        }
    }
    // r_msg, not r_msg2.
    //
    // r_msg2 settles, and settle is usleep(3000), so this one line was sleeping
    // three milliseconds on every publish and with the counter off that was the
    // entire measurable cost of a publish: nine CoreGraphics crossings measured at
    // roughly nothing, and three milliseconds of our own thread doing nothing.
    //
    // The sleep is pacing, not correctness. Ordering here is already guaranteed
    // without it: do_remote_call_stable serialises every crossing behind one mutex,
    // and the perform on the next line is asynchronous with waitUntilDone NO, so
    // there is no barrier for a sleep to provide. That perform has never had a
    // settle either, and it is the call that actually reaches SpringBoard's main
    // thread.
    uint64_t setArgSel = r_sel("setArgument:atIndex:");
    if (setArgSel) r_msg(g_sbSetPathInv, setArgSel, g_sbSetPathArgBuf, 2, 0, 0);
    if (g_sbPerformMainSel && g_sbInvokeSel) {
        r_msg(g_sbSetPathInv, g_sbPerformMainSel, g_sbInvokeSel, 0, 0, 0);
    }
}

// The text layer's twin of sb_ensure_setpath_invocation /
// sb_invoke_cached_main_raw. One invocation, built once, reused for the life of
// the session.
//
// r_msg2_main, which is what the text layer used, is the expensive spelling of
// the same thing. r_msg_main_raw assembles an NSInvocation through
// methodSignatureForSelector:, invocationWithMethodSignature:, setTarget:,
// setSelector:, malloc, setArgument:atIndex: and retainArguments, then performs
// it and frees it again. Eight of those inner messages are r_msg2, and every
// r_msg2 calls r_settle, which is usleep(3000) as sb_open_session set it. That
// is thirteen crossings and about 27ms of our own thread doing nothing, on
// every publish, to hand a layer one pointer it already knew last time.
//
// Sleeping is not what makes it correct. do_remote_call_stable serialises every
// crossing behind one mutex, and the perform below is asynchronous with
// waitUntilDone NO, so there is no barrier for a sleep to provide. The geometry
// layer has been doing exactly this without a settle since the comment at
// sb_invoke_cached_main_raw was written, on the call that actually reaches
// SpringBoard's main thread.
static BOOL sb_ensure_text_setpath_invocation(void) {
    if (r_is_objc_ptr(g_sbTextInv) && g_sbTextArgBuf) return YES;
    if (!r_is_objc_ptr(g_sbTextShape)) return NO;

    uint64_t setPathSel = r_sel("setPath:");
    if (!setPathSel) return NO;

    uint64_t sigSel = r_sel("methodSignatureForSelector:");
    uint64_t sig = r_msg(g_sbTextShape, sigSel, setPathSel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return NO;

    uint64_t NSInvocation = r_class("NSInvocation");
    if (!r_is_objc_ptr(NSInvocation)) return NO;

    uint64_t inv = r_msg(NSInvocation, r_sel("invocationWithMethodSignature:"), sig, 0, 0, 0);
    if (!r_is_objc_ptr(inv)) return NO;
    r_msg2(inv, "retain", 0, 0, 0, 0);

    r_msg2(inv, "setTarget:", g_sbTextShape, 0, 0, 0);
    r_msg2(inv, "setSelector:", setPathSel, 0, 0, 0);

    uint64_t argBuf = dlsym_remote("malloc", 8, 0,0,0,0,0,0,0);
    if (!argBuf) {
        r_msg2(inv, "release", 0, 0, 0, 0);
        return NO;
    }
    remote_write64(argBuf, 0);
    // Index 2, not 1. setPath: is an instance method, so slot 1 is self and the
    // path is the first real argument.
    r_msg2(inv, "setArgument:atIndex:", argBuf, 2, 0, 0);
    r_msg2(inv, "retainArguments", 0, 0, 0, 0);

    g_sbTextInv = inv;
    g_sbTextArgBuf = argBuf;
    NSLog(@"[SBOverlay] TextPathInvocation=0x%llx argBuf=0x%llx", inv, argBuf);
    return YES;
}

// Returns YES when the path was handed to the layer, NO when the caller should
// fall back. The fallback matters: if the invocation cannot be built the text
// must still appear, so the caller keeps one r_msg2_main for that case. That
// costs 27ms but only once per session, which is what the old code paid on
// every single publish.
// path may be 0: setPath: nil is the legal way to clear a CAShapeLayer, and the
// off edges use it because it is one crossing with nothing left to own, where the
// empty-path version was three — CGPathCreateMutable, setPath:, CGPathRelease —
// and put three path-lifetime questions on the edge that runs at the moment the
// user flips a switch.
static BOOL sb_invoke_text_cached_main_raw(uint64_t path) {
    if (path && !r_is_objc_ptr(path)) return NO;
    if (!sb_ensure_text_setpath_invocation()) return NO;
    remote_write64(g_sbTextArgBuf, path);
    // Read the pointer back before handing it over, for the same reason the
    // geometry layer does: remote_write64 is a memcpy into a page shared with
    // the target and can land on a page the target is not actually using, in
    // which case it reports success and the target never sees the bytes. The
    // cost is a memcpy from a page already mapped and no crossing at all.
    if (remote_read64(g_sbTextArgBuf) != path) {
        g_sbPathArgMisses++;
        return NO;
    }
    uint64_t setArgSel = r_sel("setArgument:atIndex:");
    if (!setArgSel) return NO;
    if (!r_msg(g_sbTextInv, setArgSel, g_sbTextArgBuf, 2, 0, 0)) return NO;
    if (g_sbPerformMainSel && g_sbInvokeSel) {
        r_msg(g_sbTextInv, g_sbPerformMainSel, g_sbInvokeSel, 0, 0, 0);
    }
    return YES;
}

// Slot 0 is the name plate, slot 1 the name glyphs. Same construction and the
// same no-settle perform as the two invocations above, which is why it is a loop
// and not a third copy of them. The storage is at the top of the file, next to
// the live flags, because sb_forget_local_paint_state needs it.

static BOOL sb_invoke_name_cached(int slot, uint64_t target, uint64_t path) {
    if (slot < 0 || slot > 1) return NO;
    // path 0 is nil, which is how a layer is cleared. See the note on
    // sb_invoke_text_cached_main_raw above.
    if (path && !r_is_objc_ptr(path)) return NO;
    if (!r_is_objc_ptr(target)) return NO;

    if (!r_is_objc_ptr(g_sbNameInv[slot])) {
        uint64_t setPathSel = r_sel("setPath:");
        if (!setPathSel) return NO;
        uint64_t sig = r_msg(target, r_sel("methodSignatureForSelector:"), setPathSel, 0, 0, 0);
        if (!r_is_objc_ptr(sig)) return NO;
        uint64_t NSInv = r_class("NSInvocation");
        if (!r_is_objc_ptr(NSInv)) return NO;
        uint64_t inv = r_msg(NSInv, r_sel("invocationWithMethodSignature:"), sig, 0, 0, 0);
        if (!r_is_objc_ptr(inv)) return NO;
        r_msg2(inv, "retain", 0, 0, 0, 0);
        r_msg2(inv, "setTarget:", target, 0, 0, 0);
        r_msg2(inv, "setSelector:", setPathSel, 0, 0, 0);
        uint64_t argBuf = dlsym_remote("malloc", 8, 0,0,0,0,0,0,0);
        if (!argBuf) { r_msg2(inv, "release", 0, 0, 0, 0); return NO; }
        remote_write64(argBuf, 0);
        r_msg2(inv, "setArgument:atIndex:", argBuf, 2, 0, 0);
        r_msg2(inv, "retainArguments", 0, 0, 0, 0);
        g_sbNameInv[slot] = inv;
        g_sbNameArgBuf[slot] = argBuf;
    }
    remote_write64(g_sbNameArgBuf[slot], path);
    if (remote_read64(g_sbNameArgBuf[slot]) != path) {
        g_sbPathArgMisses++;
        return NO;
    }
    uint64_t setArgSel = r_sel("setArgument:atIndex:");
    if (!setArgSel) return NO;
    if (!r_msg(g_sbNameInv[slot], setArgSel, g_sbNameArgBuf[slot], 2, 0, 0)) return NO;
    if (g_sbPerformMainSel && g_sbInvokeSel) {
        r_msg(g_sbNameInv[slot], g_sbPerformMainSel, g_sbInvokeSel, 0, 0, 0);
    }
    return YES;
}

#if SB_IOSURFACE_RENDER
static BOOL sb_ensure_setcontents_invocation(void) {
    BOOL allReady = YES;
    for (int i = 0; i < SB_IOS_BUFFERS; i++) {
        if (!r_is_objc_ptr(g_sbSetContentsInv[i]) || !g_sbSetContentsArgBuf[i]) {
            allReady = NO;
            break;
        }
    }
    if (allReady) return YES;
    if (!r_is_objc_ptr(g_sbShape)) return NO;
    for (int i = 0; i < SB_IOS_BUFFERS; i++) {
        if (!r_is_objc_ptr(g_iosSbSurf[i])) return NO;
    }

    uint64_t setContentsSel = r_sel("setContents:");
    if (!setContentsSel) return NO;

    uint64_t sigSel = r_sel("methodSignatureForSelector:");
    uint64_t sig = r_msg(g_sbShape, sigSel, setContentsSel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return NO;

    uint64_t NSInvocation = r_class("NSInvocation");
    if (!r_is_objc_ptr(NSInvocation)) return NO;

    for (int i = 0; i < SB_IOS_BUFFERS; i++) {
        if (!r_is_objc_ptr(g_sbSetContentsInv[i]) || !g_sbSetContentsArgBuf[i]) {
            uint64_t sInv = r_msg(NSInvocation, r_sel("invocationWithMethodSignature:"), sig, 0, 0, 0);
            if (!r_is_objc_ptr(sInv)) return NO;
            r_msg2(sInv, "retain", 0, 0, 0, 0);
            r_msg2(sInv, "setTarget:", g_sbShape, 0, 0, 0);
            r_msg2(sInv, "setSelector:", setContentsSel, 0, 0, 0);
            uint64_t sBuf = dlsym_remote("malloc", 8, 0,0,0,0,0,0,0);
            if (!sBuf) {
                r_msg2(sInv, "release", 0, 0, 0, 0);
                return NO;
            }
            remote_invalidate_shmem_range(sBuf, 8);
            remote_write64(sBuf, g_iosSbSurf[i]);
            if (remote_read64(sBuf) != g_iosSbSurf[i]) {
                r_msg2(sInv, "release", 0, 0, 0, 0);
                dlsym_remote("free", sBuf, 0,0,0,0,0,0,0);
                return NO;
            }
            r_msg2(sInv, "setArgument:atIndex:", sBuf, 2, 0, 0);
            r_msg2(sInv, "retainArguments", 0, 0, 0, 0);
            g_sbSetContentsInv[i] = sInv;
            g_sbSetContentsArgBuf[i] = sBuf;
        }
    }

    if (!g_sbPerformMainSel) {
        g_sbPerformMainSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:");
    }
    if (!g_sbPerformMainModesSel) {
        g_sbPerformMainModesSel = r_sel("performSelectorOnMainThread:withObject:waitUntilDone:modes:");
    }
    if (!r_is_objc_ptr(g_sbCommonModesArr)) {
        uint64_t modeStr = r_nsstr_retained("kCFRunLoopCommonModes");
        uint64_t clsArr = r_class("NSArray");
        if (r_is_objc_ptr(modeStr) && r_is_objc_ptr(clsArr)) {
            uint64_t arr = r_msg2_main(clsArr, "arrayWithObject:", modeStr, 0, 0, 0);
            if (r_is_objc_ptr(arr)) {
                r_msg2(arr, "retain", 0, 0, 0, 0);
                g_sbCommonModesArr = arr;
            }
        }
        if (r_is_objc_ptr(modeStr)) r_msg2(modeStr, "release", 0, 0, 0, 0);
    }
    if (!g_sbInvokeSel) {
        g_sbInvokeSel = r_sel("invoke");
    }
    NSLog(@"[SB-IOS] QuadBuffer Invocations ready inv0=0x%llx inv1=0x%llx inv2=0x%llx inv3=0x%llx",
          (unsigned long long)g_sbSetContentsInv[0],
          (unsigned long long)g_sbSetContentsInv[1],
          (unsigned long long)g_sbSetContentsInv[2],
          (unsigned long long)g_sbSetContentsInv[3]);
    return YES;
}

static uint64_t g_iosLockAddr        = 0;
static uint64_t g_iosUnlockAddr      = 0;
static uint64_t g_iosMemcpyAddr      = 0;
static uint64_t g_iosObjcMsgSendAddr = 0;

static inline void sb_ios_ensure_surface_fns(void) {
    if (!g_iosLockAddr) {
        g_iosLockAddr = native_strip((uint64_t)dlsym(RTLD_DEFAULT, "IOSurfaceLock"));
    }
    if (!g_iosUnlockAddr) {
        g_iosUnlockAddr = native_strip((uint64_t)dlsym(RTLD_DEFAULT, "IOSurfaceUnlock"));
    }
    if (!g_iosMemcpyAddr) {
        g_iosMemcpyAddr = native_strip((uint64_t)dlsym(RTLD_DEFAULT, "memcpy"));
    }
    if (!g_iosObjcMsgSendAddr) {
        g_iosObjcMsgSendAddr = native_strip((uint64_t)dlsym(RTLD_DEFAULT, "objc_msgSend"));
    }
}

static bool sb_ios_lock_surface(uint64_t surf) {
    if (!r_is_objc_ptr(surf)) return false;
    sb_ios_ensure_surface_fns();
    const uint64_t lockOpts = 2; // kIOSurfaceLockAvoidSync
    if (g_iosLockAddr) {
        do_remote_call_stable_addr(R_TIMEOUT, g_iosLockAddr, "IOSurfaceLock",
                                   surf, lockOpts, 0, 0, 0, 0, 0, 0);
    } else {
        dlsym_remote_void("IOSurfaceLock", surf, lockOpts, 0, 0, 0, 0, 0, 0);
    }
    return remote_call_current_success();
}

static bool sb_ios_lock_surface_fast(uint64_t surf) {
    if (!r_is_objc_ptr(surf)) return false;
    sb_ios_ensure_surface_fns();
    const uint64_t lockOpts = 2; // kIOSurfaceLockAvoidSync
    if (g_iosLockAddr) {
        do_remote_call_stable_addr(RC_TIMEOUT_NORET, g_iosLockAddr, "IOSurfaceLock",
                                   surf, lockOpts, 0, 0, 0, 0, 0, 0);
    } else {
        dlsym_remote_void("IOSurfaceLock", surf, lockOpts, 0, 0, 0, 0, 0, 0);
    }
    return remote_call_current_success();
}

static void sb_ios_unlock_surface(uint64_t surf) {
    if (!r_is_objc_ptr(surf)) return;
    sb_ios_ensure_surface_fns();
    const uint64_t lockOpts = 2; // kIOSurfaceLockAvoidSync
    if (g_iosUnlockAddr) {
        do_remote_call_stable_addr(RC_TIMEOUT_NORET, g_iosUnlockAddr, "IOSurfaceUnlock",
                                   surf, lockOpts, 0, 0, 0, 0, 0, 0);
    } else {
        dlsym_remote_void("IOSurfaceUnlock", surf, lockOpts, 0, 0, 0, 0, 0, 0);
    }
}

static void sb_invoke_ios_present_only(int bufIdx) {
    if (bufIdx < 0 || bufIdx >= SB_IOS_BUFFERS) return;
    const uint64_t surf = g_iosSbSurf[bufIdx];
    if (!r_is_objc_ptr(surf) || !r_is_objc_ptr(g_sbShape)) return;
    if (!sb_ensure_setcontents_invocation()) {
        r_msg2_main_async(g_sbShape, "setContents:", surf, 0, 0, 0);
        return;
    }
    const uint64_t useSel = (g_sbPerformMainModesSel && r_is_objc_ptr(g_sbCommonModesArr))
                            ? g_sbPerformMainModesSel
                            : g_sbPerformMainSel;
    const uint64_t modesArg = (useSel == g_sbPerformMainModesSel) ? g_sbCommonModesArr : 0;
    if (useSel && g_sbInvokeSel) {
        sb_ios_ensure_surface_fns();
        if (g_iosObjcMsgSendAddr) {
            do_remote_call_stable_addr(RC_TIMEOUT_NORET, g_iosObjcMsgSendAddr, "objc_msgSend",
                                       g_sbSetContentsInv[bufIdx], useSel, g_sbInvokeSel,
                                       0, 0, modesArg, 0, 0);
        } else {
            r_msg(g_sbSetContentsInv[bufIdx], useSel, g_sbInvokeSel, 0, 0, modesArg);
        }
    }
}

static void sb_invoke_ios_present_cached(int bufIdx) {
    if (bufIdx < 0 || bufIdx >= SB_IOS_BUFFERS) return;
    const uint64_t surf = g_iosSbSurf[bufIdx];
    if (!r_is_objc_ptr(surf) || !r_is_objc_ptr(g_sbShape)) return;
    // Unlock with RC_TIMEOUT_NORET so Thread 10 runs unlock before dispatching setContents:
    // without paying a second return exception wait. Triple buffering (SB_IOS_BUFFERS = 3)
    // lets us present with waitUntilDone: NO (0) so SpringBoard's background main RunLoop
    // never stalls the publisher at 15-40ms/frame while still leaving displayed/queued buffers untouched.
    sb_ios_unlock_surface(surf);
    sb_invoke_ios_present_only(bufIdx);
}

#define SB_IOS_BANDS 64

static inline int sb_band_row_start(int b, int iosH) {
    return (b * iosH) / SB_IOS_BANDS;
}

static inline int sb_band_row_end(int b, int iosH) {
    int r = ((b + 1) * iosH + (SB_IOS_BANDS - 1)) / SB_IOS_BANDS;
    return (r > iosH) ? iosH : r;
}

static inline uint64_t sb_band_mask_for_xspan(double minSx, double maxSx, double scale, int iosH) {
    if (iosH <= 0 || maxSx < minSx) return 0;
    int minRow = (int)floor(minSx * scale);
    int maxRow = (int)ceil(maxSx * scale);
    if (maxRow <= 0 || minRow >= iosH) return 0;
    if (minRow < 0) minRow = 0;
    if (maxRow > iosH) maxRow = iosH;
    if (maxRow <= minRow) return 0;
    int b0 = (minRow * SB_IOS_BANDS) / iosH;
    int b1 = ((maxRow - 1) * SB_IOS_BANDS) / iosH;
    if (b0 < 0) b0 = 0;
    if (b1 >= SB_IOS_BANDS) b1 = SB_IOS_BANDS - 1;
    if (b1 < b0) return 0;
    int span = b1 - b0 + 1;
    return (span >= 64) ? ~0ULL : (((1ULL << span) - 1ULL) << b0);
}

static inline int sb_next_band_run(uint64_t *remMask, size_t bpr, int iosH, size_t localSize,
                                     size_t *outOffStart, size_t *outOffEnd) {
    uint64_t m = *remMask;
    if (!m) return 0;
    int b0 = __builtin_ctzll(m);
    uint64_t shifted = m >> b0;
    int len = (shifted == ~0ULL) ? (64 - b0) : __builtin_ctzll(~shifted);
    if (len <= 0) len = 1;
    int b1 = b0 + len - 1;
    if (b1 >= SB_IOS_BANDS) {
        b1 = SB_IOS_BANDS - 1;
        len = b1 - b0 + 1;
    }
    uint64_t clr = (len >= 64) ? ~0ULL : (((1ULL << len) - 1ULL) << b0);
    *remMask = m & ~clr;

    size_t s = (size_t)sb_band_row_start(b0, iosH) * bpr;
    size_t e = (size_t)sb_band_row_end(b1, iosH) * bpr;
    if (s > localSize) s = localSize;
    if (e > localSize) e = localSize;
    *outOffStart = s;
    *outOffEnd = e;
    return (e > s) ? 1 : 0;
}

typedef struct {
    double pad;
    double scale;
    int iosH;
    double subMinX;
    double subMaxX;
    int hasSub;
    uint64_t mask;
} SbBandApplyCtx;

static void sb_band_cgpath_cb(void *info, const CGPathElement *el) {
    SbBandApplyCtx *c = (SbBandApplyCtx *)info;
    const CGPoint *pts = el->points;
    switch (el->type) {
        case kCGPathElementMoveToPoint:
            if (c->hasSub) {
                c->mask |= sb_band_mask_for_xspan(c->subMinX - c->pad, c->subMaxX + c->pad, c->scale, c->iosH);
            }
            c->subMinX = c->subMaxX = (double)pts[0].x;
            c->hasSub = 1;
            break;
        case kCGPathElementAddLineToPoint:
            if (c->hasSub) {
                double x = (double)pts[0].x;
                if (x < c->subMinX) c->subMinX = x;
                if (x > c->subMaxX) c->subMaxX = x;
            }
            break;
        case kCGPathElementAddQuadCurveToPoint:
            if (c->hasSub) {
                for (int k = 0; k < 2; k++) {
                    double x = (double)pts[k].x;
                    if (x < c->subMinX) c->subMinX = x;
                    if (x > c->subMaxX) c->subMaxX = x;
                }
            }
            break;
        case kCGPathElementAddCurveToPoint:
            if (c->hasSub) {
                for (int k = 0; k < 3; k++) {
                    double x = (double)pts[k].x;
                    if (x < c->subMinX) c->subMinX = x;
                    if (x > c->subMaxX) c->subMaxX = x;
                }
            }
            break;
        case kCGPathElementCloseSubpath:
            if (c->hasSub) {
                c->mask |= sb_band_mask_for_xspan(c->subMinX - c->pad, c->subMaxX + c->pad, c->scale, c->iosH);
                c->hasSub = 0;
            }
            break;
    }
}

static inline uint64_t sb_band_mask_for_cgpath(CGPathRef p, double pad, double scale, int iosH) {
    if (!p) return 0;
    SbBandApplyCtx ctx = { pad, scale, iosH, 0.0, 0.0, 0, 0 };
    CGPathApply(p, &ctx, sb_band_cgpath_cb);
    if (ctx.hasSub) {
        ctx.mask |= sb_band_mask_for_xspan(ctx.subMinX - ctx.pad, ctx.subMaxX + ctx.pad, ctx.scale, ctx.iosH);
    }
    return ctx.mask;
}

// Capture immutable CGPath snapshot on caller thread (<0.05ms, zero bitmap/CG work).
static BOOL sb_ios_capture_snapshot(UIView *espView, SbIosFrameSnapshot *outSnap) {
    if (!outSnap || !g_iosReady || g_iosLocalSize == 0) return NO;
    memset(outSnap, 0, sizeof(*outSnap));

    const CGRect vb = espView.bounds;
    const CGFloat landW = (vb.size.width  > vb.size.height) ? vb.size.width  : vb.size.height;
    const CGFloat landH = (vb.size.width  > vb.size.height) ? vb.size.height : vb.size.width;
    if (landW <= 0 || landH <= 0) return NO;

    CGPathRef counterPath = sb_text_glyph_path_for_frame(espView);

    int curHasContent = 0;
    uint32_t subCount = 0;

    static NSString *s_shapeKeyStrs[SB_SHAPE_KEY_COUNT];
    static SEL s_shapeKeySels[SB_SHAPE_KEY_COUNT];
    static dispatch_once_t s_shapeKeysOnce;
    dispatch_once(&s_shapeKeysOnce, ^{
        for (int k = 0; k < SB_SHAPE_KEY_COUNT; k++) {
            if (kShapeKeys[k]) {
                s_shapeKeyStrs[k] = [NSString stringWithUTF8String:kShapeKeys[k]];
                s_shapeKeySels[k] = NSSelectorFromString(s_shapeKeyStrs[k]);
            }
        }
    });

    for (int i = 0; i < SB_SHAPE_KEY_COUNT; i++) {
        SEL sel = s_shapeKeySels[i];
        if (!s_shapeKeyStrs[i] || !sel) continue;
#if !SB_DRAW_BONES
        if (i >= 3 && i <= 5) continue;
#endif
        if (![espView respondsToSelector:sel]) continue;
        id val = ((id (*)(id, SEL))objc_msgSend)(espView, sel);
        if (![val isKindOfClass:[CAShapeLayer class]]) continue;
        CGPathRef p = ((CAShapeLayer *)val).path;
        if (!p || CGPathIsEmpty(p)) continue;

        curHasContent = 1;
        subCount++;
        if (i == SB_NAME_BG_INDEX) {
            if (!outSnap->nameBgPath) outSnap->nameBgPath = CGPathRetain(p);
        } else if (i == SB_NAME_TEXT_INDEX) {
            if (!outSnap->nameTextPath) outSnap->nameTextPath = CGPathRetain(p);
        } else if (i == SB_PILL_ORDER_BG_INDEX) {
            if (!outSnap->pillOrderBgPath) outSnap->pillOrderBgPath = CGPathRetain(p);
        } else if (i == SB_PILL_ORDER_TEXT_INDEX) {
            if (!outSnap->pillOrderTextPath) outSnap->pillOrderTextPath = CGPathRetain(p);
        } else if (i == SB_PILL_DIST_TEXT_INDEX) {
            if (!outSnap->pillDistTextPath) outSnap->pillDistTextPath = CGPathRetain(p);
        } else if (i == SB_PILL_DIVIDER_INDEX) {
            if (!outSnap->pillDividerPath) outSnap->pillDividerPath = CGPathRetain(p);
        } else if (i == 9) {
            if (!outSnap->hpGreenPath) outSnap->hpGreenPath = CGPathRetain(p);
        } else if (i == 10) {
            if (!outSnap->hpOrangePath) outSnap->hpOrangePath = CGPathRetain(p);
        } else if (i == 11) {
            if (!outSnap->hpRedPath) outSnap->hpRedPath = CGPathRetain(p);
        } else if (i == 12) {
            if (!outSnap->hpTrackPath) outSnap->hpTrackPath = CGPathRetain(p);
        } else if (i == 13) {
            if (!outSnap->alertPath) outSnap->alertPath = CGPathRetain(p);
        } else if (i == 14) {
            if (!outSnap->fovPath) outSnap->fovPath = CGPathRetain(p);
        } else if (i == 15) {
            if (!outSnap->aimPath) outSnap->aimPath = CGPathRetain(p);
        } else if (i <= 2 && outSnap->boxCount < 3) {
            outSnap->boxPaths[outSnap->boxCount++] = CGPathRetain(p);
        } else if (i >= 6 && i <= 8 && outSnap->lineCount < 3) {
            outSnap->linePaths[outSnap->lineCount++] = CGPathRetain(p);
        }
    }

    if (counterPath && !CGPathIsEmpty(counterPath)) {
        curHasContent = 1;
        subCount++;
        outSnap->counterPath = CGPathRetain(counterPath);
    }

    const uint32_t repSeq = __atomic_load_n(&g_iosRepublishReqSeq, __ATOMIC_ACQUIRE);
    const BOOL forceRepublish = (repSeq != g_iosRepublishAckSeq);
    if (!curHasContent && g_iosStagedValid && !g_iosStagedHasContent && !forceRepublish) {
        sb_ios_release_snapshot(outSnap);
        return NO;
    }

    g_iosStagedValid = 1;
    g_iosStagedHasContent = curHasContent;
    g_iosRepublishAckSeq = repSeq;

    outSnap->landW = landW;
    outSnap->landH = landH;
    outSnap->bandMask = 0;
    outSnap->hasContent = curHasContent;
    outSnap->subCount = subCount;
    outSnap->gen = __atomic_load_n(&g_iosSessionGen, __ATOMIC_ACQUIRE);
    outSnap->acquireUS = now_us();
    return YES;
}

typedef struct {
    CGContextRef ctx;
    double scale;
    double pts[10];
    int nPts;
    bool hasSub;
    bool nonRect;
} SbBoxRasterCtx;

static void sb_emit_adaptive_box_rects(CGContextRef ctx, double minX, double minY,
                                       double maxX, double maxY, double s) {
    if (s <= 0.0) s = 1.5;
    double wPt = maxX - minX;
    double hPt = maxY - minY;
    if (wPt <= 0.25 || hPt <= 0.25 || !isfinite(wPt) || !isfinite(hPt)) return;

    // Keep box edges in continuous sub-pixel coordinates (no floor/round grid snap)
    // so slow camera pans and strafing targets glide smoothly without staircase jitter,
    // while scaling thickness down for small distant boxes.
    double u = (hPt - 14.0) / 56.0;
    if (u < 0.0) u = 0.0;
    if (u > 1.0) u = 1.0;
    double tPt = (0.60 + u * 0.50) / s;
    tPt = fmin(tPt, fmin(wPt, hPt) * 0.35);

    double x0 = minX;
    double y0 = minY;
    double x1 = maxX - tPt;
    double y1 = maxY - tPt;

    CGContextAddRect(ctx, CGRectMake(x0, y0, wPt, tPt));
    CGContextAddRect(ctx, CGRectMake(x0, y1, wPt, tPt));

    double sideH = hPt - 2.0 * tPt;
    if (sideH > 0.02) {
        CGContextAddRect(ctx, CGRectMake(x0, y0 + tPt, tPt, sideH));
        CGContextAddRect(ctx, CGRectMake(x1, y0 + tPt, tPt, sideH));
    }
}

static void sb_flush_box_subpath(SbBoxRasterCtx *c) {
    if (!c->hasSub) return;
    c->hasSub = false;
    if (c->nPts != 4 && c->nPts != 5) {
        c->nonRect = true;
        return;
    }
    double minX = c->pts[0], maxX = c->pts[0];
    double minY = c->pts[1], maxY = c->pts[1];
    for (int k = 1; k < 4; k++) {
        double px = c->pts[k * 2], py = c->pts[k * 2 + 1];
        if (px < minX) minX = px;
        if (px > maxX) maxX = px;
        if (py < minY) minY = py;
        if (py > maxY) maxY = py;
    }
    int c00 = 0, c01 = 0, c11 = 0, c10 = 0;
    for (int k = 0; k < 4; k++) {
        double px = c->pts[k * 2], py = c->pts[k * 2 + 1];
        bool loX = fabs(px - minX) <= 0.25, hiX = fabs(px - maxX) <= 0.25;
        bool loY = fabs(py - minY) <= 0.25, hiY = fabs(py - maxY) <= 0.25;
        if (loX && loY) c00++;
        else if (hiX && loY) c01++;
        else if (hiX && hiY) c11++;
        else if (loX && hiY) c10++;
    }
    if (c00 == 1 && c01 == 1 && c11 == 1 && c10 == 1) {
        sb_emit_adaptive_box_rects(c->ctx, minX, minY, maxX, maxY, c->scale);
    } else {
        c->nonRect = true;
    }
}

static void sb_box_cgpath_cb(void *info, const CGPathElement *el) {
    SbBoxRasterCtx *c = (SbBoxRasterCtx *)info;
    const CGPoint *pts = el->points;
    switch (el->type) {
        case kCGPathElementMoveToPoint:
            if (c->hasSub) sb_flush_box_subpath(c);
            c->pts[0] = (double)pts[0].x;
            c->pts[1] = (double)pts[0].y;
            c->nPts = 1;
            c->hasSub = true;
            break;
        case kCGPathElementAddLineToPoint:
            if (c->hasSub) {
                if (c->nPts < 5) {
                    c->pts[c->nPts * 2]     = (double)pts[0].x;
                    c->pts[c->nPts * 2 + 1] = (double)pts[0].y;
                }
                c->nPts++;
            }
            break;
        case kCGPathElementAddQuadCurveToPoint:
        case kCGPathElementAddCurveToPoint:
            c->nonRect = true;
            c->hasSub = false;
            break;
        case kCGPathElementCloseSubpath:
            sb_flush_box_subpath(c);
            break;
    }
}

// Rasterize snapshot on g_iosPubQueue into single worker-owned bitmap (no pixel hashing).
static void sb_ios_rasterize_snapshot_worker(SbIosFrameSnapshot *snap) {
    if (!snap || !g_iosLocalBuf || !g_iosCtx || g_iosLocalSize == 0) return;

    uint64_t bandMask = 0;
    if (snap->hasContent) {
        for (int k = 0; k < snap->boxCount; k++) {
            bandMask |= sb_band_mask_for_cgpath(snap->boxPaths[k], 3.5, g_iosScale, g_iosH);
        }
        for (int k = 0; k < snap->lineCount; k++) {
            bandMask |= sb_band_mask_for_cgpath(snap->linePaths[k], 3.5, g_iosScale, g_iosH);
        }
        if (snap->hpTrackPath)       bandMask |= sb_band_mask_for_cgpath(snap->hpTrackPath, 3.5, g_iosScale, g_iosH);
        if (snap->hpGreenPath)       bandMask |= sb_band_mask_for_cgpath(snap->hpGreenPath, 3.5, g_iosScale, g_iosH);
        if (snap->hpOrangePath)      bandMask |= sb_band_mask_for_cgpath(snap->hpOrangePath, 3.5, g_iosScale, g_iosH);
        if (snap->hpRedPath)         bandMask |= sb_band_mask_for_cgpath(snap->hpRedPath, 3.5, g_iosScale, g_iosH);
        if (snap->alertPath)         bandMask |= sb_band_mask_for_cgpath(snap->alertPath, 3.5, g_iosScale, g_iosH);
        if (snap->fovPath)           bandMask |= sb_band_mask_for_cgpath(snap->fovPath, 3.5, g_iosScale, g_iosH);
        if (snap->aimPath)           bandMask |= sb_band_mask_for_cgpath(snap->aimPath, 3.5, g_iosScale, g_iosH);
        if (snap->nameBgPath)        bandMask |= sb_band_mask_for_cgpath(snap->nameBgPath, 3.5, g_iosScale, g_iosH);
        if (snap->nameTextPath)      bandMask |= sb_band_mask_for_cgpath(snap->nameTextPath, 3.5, g_iosScale, g_iosH);
        if (snap->pillOrderBgPath)   bandMask |= sb_band_mask_for_cgpath(snap->pillOrderBgPath, 3.5, g_iosScale, g_iosH);
        if (snap->pillOrderTextPath) bandMask |= sb_band_mask_for_cgpath(snap->pillOrderTextPath, 3.5, g_iosScale, g_iosH);
        if (snap->pillDistTextPath)  bandMask |= sb_band_mask_for_cgpath(snap->pillDistTextPath, 3.5, g_iosScale, g_iosH);
        if (snap->pillDividerPath)   bandMask |= sb_band_mask_for_cgpath(snap->pillDividerPath, 3.5, g_iosScale, g_iosH);
        if (snap->counterPath) {
            CGRect cbb = CGPathGetBoundingBox(snap->counterPath);
            if (!CGRectIsNull(cbb) && !CGRectIsEmpty(cbb) &&
                isfinite(cbb.origin.x) && isfinite(cbb.size.width)) {
                bandMask |= sb_band_mask_for_xspan(
                    (double)cbb.origin.x - 3.5,
                    (double)(cbb.origin.x + cbb.size.width) + 3.5,
                    g_iosScale, g_iosH);
            }
        }
    }
    snap->bandMask = bandMask;

    uint64_t prevRem = g_iosLocalBandMask;
    size_t clrStart = 0, clrEnd = 0;
    while (sb_next_band_run(&prevRem, g_iosBpr, g_iosH, g_iosLocalSize, &clrStart, &clrEnd)) {
        memset((uint8_t *)g_iosLocalBuf + clrStart, 0, clrEnd - clrStart);
    }
    g_iosLocalBandMask = 0;

    if (snap->hasContent && bandMask != 0) {
        CGContextRef ctx = g_iosCtx;
        CGContextSaveGState(ctx);
        const CGFloat s = (CGFloat)g_iosScale;
        CGAffineTransform ctm = CGAffineTransformMake(0.0, -s, -s, 0.0, snap->landH * s, snap->landW * s);
        CGContextConcatCTM(ctx, ctm);

        CGContextSetAllowsAntialiasing(ctx, true);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
        CGContextSetLineJoin(ctx, kCGLineJoinBevel);
        CGContextSetLineCap(ctx, kCGLineCapButt);

        // 1. Snaplines & FOV (antialiased white curves/diagonals)
        CGContextSetShouldAntialias(ctx, true);
        CGContextSetLineWidth(ctx, 0.85);
        if (snap->lineCount > 0 || snap->fovPath) {
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
            CGContextBeginPath(ctx);
            for (int k = 0; k < snap->lineCount; k++) CGContextAddPath(ctx, snap->linePaths[k]);
            if (snap->fovPath) CGContextAddPath(ctx, snap->fovPath);
            CGContextStrokePath(ctx);
        }
        if (snap->aimPath) {
            CGContextSetLineWidth(ctx, 0.85);
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->aimPath);
            CGContextStrokePath(ctx);
        }

        // 2. Boxes (pixel-aligned adaptive hairline: razor-thin at distance, crisp up close)
        if (snap->boxCount > 0) {
            CGContextSetShouldAntialias(ctx, true);
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
            CGContextBeginPath(ctx);
            SbBoxRasterCtx boxCtx;
            memset(&boxCtx, 0, sizeof(boxCtx));
            boxCtx.ctx = ctx;
            boxCtx.scale = g_iosScale;
            for (int k = 0; k < snap->boxCount; k++) {
                CGPathApply(snap->boxPaths[k], &boxCtx, sb_box_cgpath_cb);
                sb_flush_box_subpath(&boxCtx);
            }
            CGContextFillPath(ctx);
            if (boxCtx.nonRect) {
                CGContextSetLineWidth(ctx, 0.65);
                CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
                CGContextBeginPath(ctx);
                for (int k = 0; k < snap->boxCount; k++) CGContextAddPath(ctx, snap->boxPaths[k]);
                CGContextStrokePath(ctx);
            }
        }

        // 3. Health track & 3-tier gradient bars (antialiased to track smooth sub-pixel boxes)
        CGContextSetShouldAntialias(ctx, true);
        if (snap->hpTrackPath) {
            CGContextSetRGBFillColor(ctx, 0.04, 0.04, 0.05, 0.55);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->hpTrackPath);
            CGContextFillPath(ctx);
        }
        if (snap->hpGreenPath) {
            CGContextSetRGBFillColor(ctx, 0.16, 0.92, 0.33, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->hpGreenPath);
            CGContextFillPath(ctx);
        }
        if (snap->hpOrangePath) {
            CGContextSetRGBFillColor(ctx, 1.0, 0.65, 0.06, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->hpOrangePath);
            CGContextFillPath(ctx);
        }
        if (snap->hpRedPath) {
            CGContextSetRGBFillColor(ctx, 1.0, 0.13, 0.13, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->hpRedPath);
            CGContextFillPath(ctx);
        }

        // 4. Unified Pill Containers: dark right body + bright white left order badge
        CGContextSetShouldAntialias(ctx, true);
        if (snap->nameBgPath) {
            CGContextSetRGBFillColor(ctx, 0.055, 0.059, 0.075, 0.82);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->nameBgPath);
            CGContextFillPath(ctx);
        }
        if (snap->pillOrderBgPath) {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.94);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->pillOrderBgPath);
            CGContextFillPath(ctx);
        }
        if (snap->pillDividerPath) {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.26);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->pillDividerPath);
            CGContextFillPath(ctx);
        }

        // 5. Pill Text Layers: dark order index, white name, ice-blue distance
        CGContextSetShouldAntialias(ctx, true);
        if (snap->pillOrderTextPath) {
            CGContextSetRGBFillColor(ctx, 0.06, 0.06, 0.08, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->pillOrderTextPath);
            CGContextFillPath(ctx);
        }
        if (snap->nameTextPath) {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->nameTextPath);
            CGContextFillPath(ctx);
        }
        if (snap->pillDistTextPath) {
            CGContextSetRGBFillColor(ctx, 0.86, 0.91, 1.0, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->pillDistTextPath);
            CGContextFillPath(ctx);
        }

        // 6. Alerts & Top Red Enemy Counter
        if (snap->alertPath) {
            CGContextSetRGBFillColor(ctx, 0.40, 0.76, 0.16, 0.95);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->alertPath);
            CGContextFillPath(ctx);
        }
        if (snap->counterPath) {
            CGContextSetRGBFillColor(ctx, 1.0, 0.15, 0.15, 1.0);
            CGContextBeginPath(ctx);
            CGContextAddPath(ctx, snap->counterPath);
            CGContextFillPath(ctx);
        }

        CGContextRestoreGState(ctx);
    }

    g_iosLocalBandMask = bandMask;
}
static void sb_ios_kick_worker(SbIosFrameSnapshot *snap) {
    static dispatch_once_t s_iosQOnce;
    dispatch_once(&s_iosQOnce, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        g_iosPubQueue = dispatch_queue_create("com.md.ios.pub", attr);
    });

    g_sbNextPublishUS = now_us();
    BOOL needKick = NO;
    pthread_mutex_lock(&g_iosMailMtx);
    if (g_iosHasPendingSnap) {
        sb_ios_release_snapshot(&g_iosPendingSnap);
        g_sbBusyDrops++;
    }
    g_iosPendingSnap = *snap;
    memset(snap, 0, sizeof(*snap));
    g_iosHasPendingSnap = 1;
    if (!g_iosWorkerRunning) {
        g_iosWorkerRunning = 1;
        needKick = YES;
    }
    pthread_mutex_unlock(&g_iosMailMtx);

    if (needKick && g_iosPubQueue) {
        dispatch_async(g_iosPubQueue, ^{
            for (;;) {
                @autoreleasepool {
                    SbIosFrameSnapshot work;
                    pthread_mutex_lock(&g_iosMailMtx);
                    if (!g_iosHasPendingSnap || __atomic_load_n(&g_sbExiting, __ATOMIC_ACQUIRE)) {
                        if (g_iosHasPendingSnap) {
                            sb_ios_release_snapshot(&g_iosPendingSnap);
                            g_iosHasPendingSnap = 0;
                        }
                        g_iosWorkerRunning = 0;
                        pthread_mutex_unlock(&g_iosMailMtx);
                        break;
                    }
                    work = g_iosPendingSnap;
                    memset(&g_iosPendingSnap, 0, sizeof(g_iosPendingSnap));
                    g_iosHasPendingSnap = 0;
                    pthread_mutex_unlock(&g_iosMailMtx);

                    if (work.gen != __atomic_load_n(&g_iosSessionGen, __ATOMIC_ACQUIRE)) {
                        sb_ios_release_snapshot(&work);
                        continue;
                    }

                    const uint64_t tPubStart = now_us();
                    const uint64_t dispUS = (tPubStart > work.acquireUS) ? (tPubStart - work.acquireUS) : 0;

                    uint64_t slotMask = 0;
                    uint32_t slotSubCount = 0;
                    uint64_t renderUS = 0;
                    uint32_t rasterGen = 0;
                    BOOL wantClearOnly = NO;

                    pthread_mutex_lock(&g_iosRenderMtx);
                    @try {
                        if (g_iosReady && g_iosLocalBuf != NULL &&
                            work.gen == __atomic_load_n(&g_iosSessionGen, __ATOMIC_ACQUIRE)) {
                            const uint64_t tRender0 = now_us();
                            sb_ios_rasterize_snapshot_worker(&work);
                            renderUS = now_us() - tRender0;
                            slotMask = work.bandMask;
                            slotSubCount = work.subCount;
                            rasterGen = work.gen;
                            wantClearOnly = (slotMask == 0 && g_iosLastPresentedMask != 0);
                        }
                    } @finally {
                        sb_ios_release_snapshot(&work);
                        pthread_mutex_unlock(&g_iosRenderMtx);
                    }

                    if (!rasterGen || (slotMask == 0 && !wantClearOnly) ||
                        __atomic_load_n(&g_sbExiting, __ATOMIC_ACQUIRE)) {
                        continue;
                    }

                    const uint64_t tLockWait0 = now_us();
                    pthread_mutex_lock(&g_sbIoLock);
                    const uint64_t lockUS = now_us() - tLockWait0;
                    pthread_mutex_lock(&g_iosRenderMtx);
                    @try {
                        BOOL canUpload = (!__atomic_load_n(&g_sbExiting, __ATOMIC_ACQUIRE) &&
                                          g_sbOverlayOn &&
                                          remote_call_has_local_state() &&
                                          remote_call_current_success() &&
                                          g_iosReady &&
                                          g_iosLocalBuf != NULL &&
                                          rasterGen == __atomic_load_n(&g_iosSessionGen, __ATOMIC_ACQUIRE) &&
                                          g_iosLocalBandMask == slotMask);
                        int bufIdx = (g_iosLastPresentedBuf + 1) % SB_IOS_BUFFERS;
                        if (canUpload) {
                            if (slotMask == 0) {
                                for (int k = 1; k <= SB_IOS_BUFFERS; k++) {
                                    int cand = (g_iosLastPresentedBuf + k) % SB_IOS_BUFFERS;
                                    if (g_iosPrevRemoteBandMask[cand] == 0) {
                                        bufIdx = cand;
                                        break;
                                    }
                                }
                            }
                            if (!g_iosSbBase[bufIdx] || !g_iosSbSurf[bufIdx] || g_iosSbStageBuf <= 0x100000000ULL) canUpload = NO;
                        }
                        uint64_t uploadMask = canUpload ? (slotMask | g_iosPrevRemoteBandMask[bufIdx]) : 0;
                        if (canUpload && uploadMask != 0) {
                            size_t copyStarts[SB_IOS_BANDS];
                            size_t copyLens[SB_IOS_BANDS];
                            int copyCount = 0;
                            const uint64_t tWrite0 = now_us();
                            bool wOk = remote_call_current_success();
                            size_t writeLen = 0;
                            if (wOk) {
                                size_t rStart = 0, rEnd = 0;
                                uint64_t runRem = uploadMask;
                                while (sb_next_band_run(&runRem, g_iosBpr, g_iosH, g_iosLocalSize, &rStart, &rEnd)) {
                                    size_t chunk = rEnd - rStart;
                                    if (!remote_write(g_iosSbStageBuf + rStart,
                                                      (const uint8_t *)g_iosLocalBuf + rStart,
                                                      chunk) ||
                                        !remote_call_current_success()) {
                                        wOk = false;
                                        break;
                                    }
                                    if (copyCount < SB_IOS_BANDS) {
                                        copyStarts[copyCount] = rStart;
                                        copyLens[copyCount] = chunk;
                                        copyCount++;
                                    }
                                    writeLen += chunk;
                                }
                                if (wOk) __sync_synchronize();
                            }
                            bool lockOk = false;
                            if (wOk) {
                                lockOk = sb_ios_lock_surface_fast(g_iosSbSurf[bufIdx]);
                                wOk = lockOk && remote_call_current_success();
                                if (wOk) {
                                    sb_ios_ensure_surface_fns();
                                    for (int ci = 0; ci < copyCount; ci++) {
                                        if (g_iosMemcpyAddr) {
                                            do_remote_call_stable_addr(RC_TIMEOUT_NORET, g_iosMemcpyAddr, "memcpy",
                                                                       g_iosSbBase[bufIdx] + copyStarts[ci],
                                                                       g_iosSbStageBuf + copyStarts[ci],
                                                                       (uint64_t)copyLens[ci],
                                                                       0, 0, 0, 0, 0);
                                        } else {
                                            dlsym_remote_void("memcpy",
                                                              g_iosSbBase[bufIdx] + copyStarts[ci],
                                                              g_iosSbStageBuf + copyStarts[ci],
                                                              (uint64_t)copyLens[ci],
                                                              0, 0, 0, 0, 0);
                                        }
                                        if (!remote_call_current_success()) {
                                            wOk = false;
                                            break;
                                        }
                                    }
                                }
                            }
                            const uint64_t writeUS = now_us() - tWrite0;
                            if (!wOk || !remote_call_current_success()) {
                                if (lockOk && remote_call_current_success()) {
                                    sb_ios_unlock_surface(g_iosSbSurf[bufIdx]);
                                }
                                __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
                                if (++g_sbConsecFail >= 3) {
                                    NSLog(@"[PUSH-DEAD] IOSurface staged publish failed %d times — rebuilding",
                                          g_sbConsecFail);
                                    sb_reset_broken_session_locked(2000000ULL);
                                }
                            } else {
                                g_sbConsecFail = 0;
                                g_iosPrevRemoteBandMask[bufIdx] = slotMask;

                                const uint64_t tPres0 = now_us();
                                sb_invoke_ios_present_cached(bufIdx);
                                const uint64_t presentUS = now_us() - tPres0;
                                if (remote_call_current_success()) {
                                    g_iosLastPresentedBuf = bufIdx;
                                    g_iosLastPresentedMask = slotMask;
                                } else {
                                    __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
                                }
                                const uint64_t pubUS = now_us() - tPubStart;

                                g_sbSummaryUpdates++;
                                g_sbLastPublishUS = now_us();
                                g_sbRearmBackoffUS = 5000000ULL;
                                g_sbLastSubpaths = slotSubCount;
                                g_sbLastCalls = 3;
                                g_sbWinMergeUS += renderUS;
                                g_sbWinDispUS += dispUS;
                                g_sbWinLockUS += lockUS;
                                g_sbWinDecodeUS += writeUS;
                                g_sbWinPresentUS += presentUS;
                                g_sbWinPubUS += pubUS;
                                if (pubUS > g_sbWinPubMaxUS) g_sbWinPubMaxUS = pubUS;

                                static uint64_t s_iosWinStartUS = 0;
                                static uint64_t s_iosWinUpd = 0, s_iosWinDrops = 0;
                                static uint64_t s_iosWinRender = 0, s_iosWinWrite = 0, s_iosWinPres = 0, s_iosWinLock = 0, s_iosWinPub = 0;
                                const uint64_t nowS = now_us();
                                if (nowS - s_iosWinStartUS >= 1000000ULL) {
                                    const uint64_t winUS = nowS - s_iosWinStartUS;
                                    const uint64_t updWin = g_sbSummaryUpdates - s_iosWinUpd;
                                    const double hz = (double)updWin * 1e6 / (double)winUS;
                                    const double bdropHz = (double)(g_sbBusyDrops - s_iosWinDrops) * 1e6 / (double)winUS;
                                    const double n = updWin ? (double)updWin : 1.0;
                                    const double avgRenderMS = (double)(g_sbWinMergeUS - s_iosWinRender) / n / 1000.0;
                                    const double avgWriteMS  = (double)(g_sbWinDecodeUS - s_iosWinWrite) / n / 1000.0;
                                    const double avgPresMS   = (double)(g_sbWinPresentUS - s_iosWinPres) / n / 1000.0;
                                    const double avgLockMS   = (double)(g_sbWinLockUS - s_iosWinLock) / n / 1000.0;
                                    const double avgPubMS    = (double)(g_sbWinPubUS - s_iosWinPub) / n / 1000.0;
                                    s_iosWinStartUS = nowS;
                                    s_iosWinUpd = g_sbSummaryUpdates;
                                    s_iosWinDrops = g_sbBusyDrops;
                                    s_iosWinRender = g_sbWinMergeUS;
                                    s_iosWinWrite = g_sbWinDecodeUS;
                                    s_iosWinPres = g_sbWinPresentUS;
                                    s_iosWinLock = g_sbWinLockUS;
                                    s_iosWinPub = g_sbWinPubUS;
                                    g_sbPerfSnap.iosReady  = 1;
                                    g_sbPerfSnap.hz        = hz;
                                    g_sbPerfSnap.bdropHz   = bdropHz;
                                    g_sbPerfSnap.renderMS  = avgRenderMS;
                                    g_sbPerfSnap.writeMS   = avgWriteMS;
                                    g_sbPerfSnap.presentMS = avgPresMS;
                                    g_sbPerfSnap.lockMS    = avgLockMS;
                                    g_sbPerfSnap.pubMS     = avgPubMS;
                                    g_sbPerfSnap.dirtyKB   = (uint32_t)(writeLen / 1024);
                                    g_sbPerfSnap.subCount  = slotSubCount;
                                }
                            }
                        } else if (canUpload && slotMask == 0 && g_iosLastPresentedMask != 0) {
                            const uint64_t tPres0 = now_us();
                            sb_invoke_ios_present_only(bufIdx);
                            const uint64_t presentUS = now_us() - tPres0;
                            if (remote_call_current_success()) {
                                g_iosLastPresentedBuf = bufIdx;
                                g_iosLastPresentedMask = 0;
                                g_sbSummaryUpdates++;
                                g_sbLastPublishUS = now_us();
                                g_sbWinPresentUS += presentUS;
                            } else {
                                __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
                            }
                        }
                    } @finally {
                        pthread_mutex_unlock(&g_iosRenderMtx);
                        pthread_mutex_unlock(&g_sbIoLock);
                    }
                    {
                        static uint64_t s_lastSbPushLogUS = 0;
                        const uint64_t nowLogUS = now_us();
                        if (nowLogUS - s_lastSbPushLogUS >= 5000000ULL) {
                            s_lastSbPushLogUS = nowLogUS;
                            NSLog(@"[SB-PUSH] IOSURFACE-QB hz=%.1f bdropsHz=%.1f ups=%llu "
                                  @"render=%.2fms write=%.2fms present=%.2fms lock=%.2fms pubavg=%.2fms "
                                  @"dirtyKB=%u layers=%u",
                                  g_sbPerfSnap.hz, g_sbPerfSnap.bdropHz,
                                  (unsigned long long)g_sbSummaryUpdates,
                                  g_sbPerfSnap.renderMS, g_sbPerfSnap.writeMS, g_sbPerfSnap.presentMS,
                                  g_sbPerfSnap.lockMS, g_sbPerfSnap.pubMS,
                                  (unsigned)g_sbPerfSnap.dirtyKB, (unsigned)g_sbPerfSnap.subCount);
                        }
                    }
                }
            }
        });
    }
}

int SBRemotePushDirectPaths(const SBDirectFramePaths *paths) {
    if (!paths) return 0;
    if (!g_sbOverlayOn) {
        if (!g_sbBuilding && g_sbEverOn && now_us() > g_sbRearmAfterUS) {
            g_sbRearmAfterUS = now_us() + 3000000ULL;
            g_sbConsecFail = 0;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                (void)SBoardStartOverlay();
            });
        }
        return 1;
    }
    if (!g_iosReady || g_iosLocalSize == 0) return 0;

    const uint64_t tGate = now_us();
    g_sbSummaryAttempts++;
    g_sbLastPublishUS = tGate;

    SbIosFrameSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    int curHasContent = 0;
    uint32_t subCount = 0;

#define SB_TAKE_DIRECT_PATH(srcPath, dstField) do { \
    CGPathRef _sp = (srcPath); \
    if (_sp && !CGPathIsEmpty(_sp)) { \
        CGPathRef _cp = CGPathCreateCopy(_sp); \
        if (_cp) { snap.dstField = _cp; curHasContent = 1; subCount++; } \
    } \
} while (0)

    for (int i = 0; i < paths->boxCount && i < 3; i++) {
        if (paths->boxPaths[i] && !CGPathIsEmpty(paths->boxPaths[i])) {
            CGPathRef cp = CGPathCreateCopy(paths->boxPaths[i]);
            if (cp) { snap.boxPaths[snap.boxCount++] = cp; curHasContent = 1; subCount++; }
        }
    }
    for (int i = 0; i < paths->lineCount && i < 3; i++) {
        if (paths->linePaths[i] && !CGPathIsEmpty(paths->linePaths[i])) {
            CGPathRef cp = CGPathCreateCopy(paths->linePaths[i]);
            if (cp) { snap.linePaths[snap.lineCount++] = cp; curHasContent = 1; subCount++; }
        }
    }
    SB_TAKE_DIRECT_PATH(paths->hpGreenPath,       hpGreenPath);
    SB_TAKE_DIRECT_PATH(paths->hpOrangePath,      hpOrangePath);
    SB_TAKE_DIRECT_PATH(paths->hpRedPath,         hpRedPath);
    SB_TAKE_DIRECT_PATH(paths->hpTrackPath,       hpTrackPath);
    SB_TAKE_DIRECT_PATH(paths->alertPath,         alertPath);
    SB_TAKE_DIRECT_PATH(paths->fovPath,           fovPath);
    SB_TAKE_DIRECT_PATH(paths->aimPath,           aimPath);
    SB_TAKE_DIRECT_PATH(paths->nameBgPath,        nameBgPath);
    SB_TAKE_DIRECT_PATH(paths->nameTextPath,      nameTextPath);
    SB_TAKE_DIRECT_PATH(paths->pillOrderBgPath,   pillOrderBgPath);
    SB_TAKE_DIRECT_PATH(paths->pillOrderTextPath, pillOrderTextPath);
    SB_TAKE_DIRECT_PATH(paths->pillDistTextPath,  pillDistTextPath);
    SB_TAKE_DIRECT_PATH(paths->pillDividerPath,   pillDividerPath);
#undef SB_TAKE_DIRECT_PATH

    if (paths->counterText && paths->counterText[0]) {
        CGPathRef cp = sb_text_glyph_path_for_string(paths->counterText,
                                                     (CGFloat)paths->counterFontSize,
                                                     paths->counterFrame);
        if (cp && !CGPathIsEmpty(cp)) {
            snap.counterPath = CGPathRetain(cp);
            curHasContent = 1;
            subCount++;
        }
    }

    const uint32_t repSeq = __atomic_load_n(&g_iosRepublishReqSeq, __ATOMIC_ACQUIRE);
    const BOOL forceRepublish = (repSeq != g_iosRepublishAckSeq);
    if (!curHasContent && g_iosStagedValid && !g_iosStagedHasContent && !forceRepublish) {
        sb_ios_release_snapshot(&snap);
        g_sbSummarySkips++;
        return 1;
    }

    g_iosStagedValid = 1;
    g_iosStagedHasContent = curHasContent;
    g_iosRepublishAckSeq = repSeq;

    snap.landW = (paths->landW > 0.0) ? paths->landW : g_iosLandW;
    snap.landH = (paths->landH > 0.0) ? paths->landH : g_iosLandH;
    snap.bandMask = 0;
    snap.hasContent = curHasContent;
    snap.subCount = subCount;
    snap.gen = __atomic_load_n(&g_iosSessionGen, __ATOMIC_ACQUIRE);
    snap.acquireUS = tGate;

    sb_ios_kick_worker(&snap);
    return 1;
}

static void sb_ios_enqueue_view_snapshot(UIView *espView, uint64_t tGate) {
    g_sbLastPublishUS = tGate;
    SbIosFrameSnapshot snap;
    if (!sb_ios_capture_snapshot(espView, &snap)) {
        g_sbSummarySkips++;
        return;
    }
    sb_ios_kick_worker(&snap);
}
#endif

static int sb_open_session(void) {
    if (!g_kexploit_ready) return -1;
    if (remote_call_has_local_state()) {
        if (remote_call_current_success()) return 0;
        abandon_remote_call();
    }
    // 800, not 3000.
    //
    // SBoardStartOverlay issues about ninety r_msg2_main calls and each of those
    // settles around nine times inside r_msg_main_raw, so the three millisecond
    // sleep was paid roughly seven hundred and sixty five times, which is about
    // two and a quarter seconds of the overlay sitting there doing nothing. The
    // comment on the geometry present has been saying for a while that the sleep
    // is pacing rather than correctness, and the code agrees: every crossing is
    // serialised behind g_universal_ipc_mutex inside do_remote_call_stable, and
    // this build path performs with waitUntilDone 1, so the perform is the
    // barrier and there is nothing for a sleep to provide. The file's own
    // estimate of ninety to a hundred and fifty milliseconds for this function
    // counted one settle per call and understated it by seven to fifteen times.
    //
    // Not zero. A non-zero value still gives a failing perform somewhere to be
    // caught, and 800 leaves a few hundred microseconds of margin on a path that
    // already waits hundreds of milliseconds per timeout.
    // 150us settle during overlay construction (down from 800us/3000us) trims
    // ~0.5s of idle waits while keeping synchronous waitUntilDone:YES margin.
    r_settle_us(150);
    // Fl0rk: EXTRA trojan thread only. Never originalThreadOnly on SpringBoard —
    // that parks com.apple.main-thread at FAKE_PC 0x101 between calls → WATCHDOG
    // (seen IPS: main unresponsive, PC=0x101, 60s checkin timeout).
    int rc = init_remote_call_with_first_exception_timeout("SpringBoard", false, 15000);
    if (rc != 0) {
        NSLog(@"[SBOverlay] extra-thread init failed rc=%d — no originalThreadOnly fallback", rc);
        return -1;
    }
    uint64_t pid = do_remote_call_stable(5000, "getpid", 0,0,0,0,0,0,0,0);
    if (pid == 0) {
        destroy_remote_call();
        return -1;
    }
    return 0;
}

// One-shot cost probe.
//
// The two numbers that decide the whole drawing design have never been measured
// apart. [SB-PUSH] puts every CoreGraphics call and the present into one wall
// clock, and the only samples the device log has are calls=2 ms=6 and
// calls=67 ms=27. Those two are only compatible with a fixed cost near 5.4ms
// per publish on top of near 0.32ms per remote call, and nothing in the log
// says which call the 5.4ms belongs to. Guessing at that produced four wrong
// designs today, so it is measured instead.
//
// This runs once, at overlay start, and draws nothing. The only layer call is
// the same setPath: present every publish makes, and the path it hands over is
// replaced by the first real frame. Every remote call below is one the publish
// loop already makes, so the numbers are the numbers the design needs.
static uint64_t sb_now_ns(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return mach_absolute_time() * tb.numer / tb.denom;
}

static void sb_cost_probe(void) {
    static int s_done = 0;
    if (s_done) return;
    s_done = 1;
    if (!remote_call_has_local_state() || !remote_call_current_success()) return;

    // A. Local symbol lookup, nothing crosses the process boundary.
    // do_remote_call_stable runs exactly this on every single call, so this is
    // the per-call cost that resolving the address once would remove.
    uint64_t tA = sb_now_ns();
    for (int i = 0; i < 2000; i++) dlsym(RTLD_DEFAULT, "getpid");
    uint64_t aDlsym = (sb_now_ns() - tA) / 2000ULL;

    // B. One bare remote call, looked up by name every time. This is what the
    // publish loop pays per CGPath call today.
    uint64_t tB = sb_now_ns();
    for (int i = 0; i < 20; i++) r_dlsym_call(R_TIMEOUT, "getpid", 0,0,0,0,0,0,0,0);
    uint64_t bByName = (sb_now_ns() - tB) / 20ULL;

    // C. The identical call with the address resolved once. B minus C is the
    // whole value of never looking the name up again.
    uint64_t getpidAddr = native_strip((uint64_t)dlsym(RTLD_DEFAULT, "getpid"));
    uint64_t pidCheck = do_remote_call_stable_addr(R_TIMEOUT, getpidAddr, "getpid", 0,0,0,0,0,0,0,0);
    uint64_t tC = sb_now_ns();
    for (int i = 0; i < 20; i++) do_remote_call_stable_addr(R_TIMEOUT, getpidAddr, "getpid", 0,0,0,0,0,0,0,0);
    uint64_t cByAddr = (sb_now_ns() - tC) / 20ULL;

    // D. Cold call. If the fixed cost is a re-arm, the first call after an idle
    // gap is the expensive one and the rest are cheap, and that shows up here
    // as a large number sitting next to C.
    usleep(SB_MIN_PUBLISH_INTERVAL_US);
    uint64_t tD = sb_now_ns();
    do_remote_call_stable_addr(R_TIMEOUT, getpidAddr, "getpid", 0,0,0,0,0,0,0,0);
    uint64_t dCold = sb_now_ns() - tD;

    // E. Path creation, once per publish, because CGPathClear and CGPathReset
    // are both absent from CoreGraphics.tbd on iOS 17.5 and a fresh path is the
    // only way to empty one.
    uint64_t made[8] = {0};
    uint64_t tE = sb_now_ns();
    for (int i = 0; i < 8; i++) made[i] = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
    uint64_t eCreate = (sb_now_ns() - tE) / 8ULL;

    // F. Two point polyline, the smallest thing a publish can draw.
    double seg2[4] = {10.0, 10.0, 40.0, 40.0};
    remote_write(ptsBuffer(), seg2, sizeof(seg2));
    uint64_t tF = sb_now_ns();
    for (int i = 0; i < 8; i++) dlsym_remote("CGPathAddLines", made[i], 0, ptsBuffer(), 2, 0,0,0,0);
    uint64_t fLines = (sb_now_ns() - tF) / 8ULL;

    // G. CGPathAddRects is the only primitive that loops inside SpringBoard,
    // which is the only reason the rectangle batch is cheap at all. One call
    // and sixteen calls' worth of rectangles, to separate the per-call cost from
    // the per-rectangle cost. If the per-rectangle cost is negligible then
    // every shape that is a rectangle is free and the design stops having to
    // care about call counts, which is the whole question here.
    double rects16[64];
    for (int i = 0; i < 16; i++) {
        rects16[i*4+0] = 10.0 + (double)i;
        rects16[i*4+1] = 10.0 + (double)i;
        rects16[i*4+2] = 6.0;
        rects16[i*4+3] = 4.0;
    }
    remote_write(ptsBuffer(), rects16, sizeof(rects16));
    uint64_t tG1 = sb_now_ns();
    for (int i = 0; i < 8; i++) dlsym_remote("CGPathAddRects", made[i], 0, ptsBuffer(), 1, 0,0,0,0);
    uint64_t gRect1 = (sb_now_ns() - tG1) / 8ULL;
    uint64_t tG16 = sb_now_ns();
    for (int i = 0; i < 8; i++) dlsym_remote("CGPathAddRects", made[i], 0, ptsBuffer(), 16, 0,0,0,0);
    uint64_t gRect16 = (sb_now_ns() - tG16) / 8ULL;

    // H. remote_write. It is a memcpy into a page already shared with
    // SpringBoard, so it should cost nothing next to a call. If it does not,
    // then the transport is not the one RemoteCall.m says it is.
    uint64_t tH = sb_now_ns();
    for (int i = 0; i < 8; i++) remote_write(ptsBuffer(), rects16, sizeof(rects16));
    uint64_t hWrite = (sb_now_ns() - tH) / 8ULL;

    // I. The present, once per layer. This is the number that decides how many
    // colours the overlay can afford at all.
    uint64_t tI = sb_now_ns();
    for (int i = 0; i < 4; i++) sb_invoke_cached_main_raw();
    uint64_t iPresent = (sb_now_ns() - tI) / 4ULL;

    for (int i = 0; i < 8; i++) {
        if (made[i]) dlsym_remote("CGPathRelease", made[i], 0,0,0,0,0,0,0);
    }

    NSLog(@"[SB-PROBE] n=20 dlsymLocal=%.1fus callByName=%.1fus callByAddr=%.1fus "
          @"cold=%.1fus create=%.1fus addLines2=%.1fus addRects1=%.1fus "
          @"addRects16=%.1fus write512B=%.1fus present=%.1fus pidOk=%d",
          aDlsym / 1000.0, bByName / 1000.0, cByAddr / 1000.0, dCold / 1000.0,
          eCreate / 1000.0, fLines / 1000.0, gRect1 / 1000.0, gRect16 / 1000.0,
          hWrite / 1000.0, iPresent / 1000.0, (int)(pidCheck != 0));

    // A probe that breaks the session must not take the overlay down with it.
    if (remote_call_has_local_state() && !remote_call_current_success()) {
        NSLog(@"[SB-PROBE] session unhealthy after probe — dropping it so the rearm path rebuilds clean");
        sb_reset_broken_session_locked(2000000ULL);
    }
}

void SBGetPerfSnapshot(SBPerfSnapshot *out) {
    if (!out) return;
    *out = g_sbPerfSnap;
    out->iosReady = g_iosReady ? 1 : 0;
}

static sb_overlay_log_fn g_sbLogCb = NULL;

void SBoardSetLogCallback(sb_overlay_log_fn cb) {
    g_sbLogCb = cb;
}

static void sb_stage_log(const char *fmt, ...) {
    if (!fmt) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    NSLog(@"[SBOverlay] %s", buf);
    sb_overlay_log_fn cb = g_sbLogCb;
    if (cb) cb(buf);
}

static int sb_fail_start_overlay(bool destroySession) {
    if (destroySession && remote_call_has_local_state()) {
        if (remote_call_current_success()) {
            destroy_remote_call();
        } else {
            abandon_remote_call();
        }
    }
    pthread_mutex_unlock(&g_sbIoLock);
    pthread_mutex_lock(&g_sbLock);
    g_sbBuilding = 0;
    pthread_mutex_unlock(&g_sbLock);
    return -1;
}

static void sb_set_layer_capture_hidden(uint64_t layer, BOOL hide) {
    if (!r_is_objc_ptr(layer)) return;
    const uint64_t mask = hide ? ((1ULL << 1) | (1ULL << 4)) : 0ULL;
    if (r_responds_main(layer, "setDisableUpdateMask:")) {
        r_msg2_main(layer, "setDisableUpdateMask:", mask, 0, 0, 0);
    } else if (r_responds_main(layer, "disableUpdateMask")) {
        uint64_t num = r_msg2_main(r_class("NSNumber"), "numberWithUnsignedInteger:", mask, 0, 0, 0);
        uint64_t key = r_nsstr_retained("disableUpdateMask");
        if (r_is_objc_ptr(num) && r_is_objc_ptr(key)) {
            r_msg2_main(layer, "setValue:forKey:", num, key, 0, 0);
        }
        if (r_is_objc_ptr(key)) r_msg2(key, "release", 0, 0, 0, 0);
    }
}

static void sb_apply_capture_exclusion_locked(BOOL hide) {
    if (!r_is_objc_ptr(g_sbWin) || !r_is_objc_ptr(g_sbCanvas)) return;

    uint64_t winLayer = r_msg2_main(g_sbWin, "layer", 0, 0, 0, 0);
    uint64_t cLayer = r_msg2_main(g_sbCanvas, "layer", 0, 0, 0, 0);
    sb_set_layer_capture_hidden(winLayer, hide);
    sb_set_layer_capture_hidden(cLayer, hide);

    if (hide) {
        if (!r_is_objc_ptr(g_sbSecureField)) {
            uint64_t tfCls = r_class("UITextField");
            uint64_t tfAlloc = r_is_objc_ptr(tfCls) ? r_msg2_main(tfCls, "alloc", 0, 0, 0, 0) : 0;
            uint64_t tf = r_is_objc_ptr(tfAlloc)
                        ? r_msg2_main_raw(tfAlloc, "initWithFrame:", g_sbBounds, 32,
                                          NULL, 0, NULL, 0, NULL, 0)
                        : 0;
            if (r_is_objc_ptr(tf)) {
                uint64_t clsCol = r_class("UIColor");
                uint64_t clear = r_is_objc_ptr(clsCol) ? r_msg2_main(clsCol, "clearColor", 0, 0, 0, 0) : 0;
                uint64_t zwsp = r_nsstr_retained("\u200B");
                r_msg2_main(tf, "setUserInteractionEnabled:", 0, 0, 0, 0);
                r_msg2_main(tf, "setEnabled:", 0, 0, 0, 0);
                r_msg2_main(tf, "setClipsToBounds:", 0, 0, 0, 0);
                r_msg2_main(tf, "setBorderStyle:", 0, 0, 0, 0);
                if (r_is_objc_ptr(clear)) {
                    r_msg2_main(tf, "setBackgroundColor:", clear, 0, 0, 0);
                    r_msg2_main(tf, "setTextColor:", clear, 0, 0, 0);
                }
                if (r_is_objc_ptr(zwsp)) {
                    r_msg2_main(tf, "setText:", zwsp, 0, 0, 0);
                    r_msg2(zwsp, "release", 0, 0, 0, 0);
                }
                uint64_t tfLayer = r_msg2_main(tf, "layer", 0, 0, 0, 0);
                if (r_is_objc_ptr(tfLayer) && r_responds_main(tfLayer, "setAllowsHitTesting:")) {
                    r_msg2_main(tfLayer, "setAllowsHitTesting:", 0, 0, 0, 0);
                }
                r_msg2_main(g_sbWin, "addSubview:", tf, 0, 0, 0);
                g_sbSecureField = tf;
            }
        }
        if (r_is_objc_ptr(g_sbSecureField)) {
            r_msg2_main(g_sbSecureField, "setHidden:", 0, 0, 0, 0);
            r_msg2_main(g_sbSecureField, "setSecureTextEntry:", 1, 0, 0, 0);
            r_msg2_main(g_sbSecureField, "setNeedsLayout", 0, 0, 0, 0);
            r_msg2_main(g_sbSecureField, "layoutIfNeeded", 0, 0, 0, 0);
            uint64_t subs = r_msg2_main(g_sbSecureField, "subviews", 0, 0, 0, 0);
            uint64_t canvas = r_is_objc_ptr(subs) ? r_msg2_main(subs, "firstObject", 0, 0, 0, 0) : 0;
            if (!r_is_objc_ptr(canvas)) canvas = g_sbSecureField;
            r_msg2_main(canvas, "setUserInteractionEnabled:", 0, 0, 0, 0);
            r_msg2_main(canvas, "setClipsToBounds:", 0, 0, 0, 0);
            r_msg2_main_raw(canvas, "setFrame:", g_sbBounds, 32, NULL, 0, NULL, 0, NULL, 0);
            uint64_t canvasLayer = r_msg2_main(canvas, "layer", 0, 0, 0, 0);
            if (r_is_objc_ptr(canvasLayer) && r_responds_main(canvasLayer, "setAllowsHitTesting:")) {
                r_msg2_main(canvasLayer, "setAllowsHitTesting:", 0, 0, 0, 0);
            }
            sb_set_layer_capture_hidden(canvasLayer, YES);
            r_msg2_main(g_sbCanvas, "removeFromSuperview", 0, 0, 0, 0);
            r_msg2_main(canvas, "addSubview:", g_sbCanvas, 0, 0, 0);
            g_sbSecureCanvas = canvas;
        }
    } else {
        r_msg2_main(g_sbCanvas, "removeFromSuperview", 0, 0, 0, 0);
        r_msg2_main(g_sbWin, "addSubview:", g_sbCanvas, 0, 0, 0);
        if (r_is_objc_ptr(g_sbSecureField)) {
            r_msg2_main(g_sbSecureField, "setSecureTextEntry:", 0, 0, 0, 0);
            r_msg2_main(g_sbSecureField, "setHidden:", 1, 0, 0, 0);
        }
        g_sbSecureCanvas = 0;
    }
    g_sbAppliedStreamer = hide ? 1 : 0;
}

int SBoardStartOverlay(void) {
    __atomic_store_n(&g_sbExiting, 0, __ATOMIC_RELEASE);
    pthread_mutex_lock(&g_sbLock);
    if (g_sbBuilding) { pthread_mutex_unlock(&g_sbLock); return 0; }
    if (g_sbOverlayOn) {
        if (remote_call_has_local_state() && remote_call_current_success()) {
            pthread_mutex_unlock(&g_sbLock);
            return 0;
        }
        g_sbOverlayOn = NO;
    }
    g_sbBuilding = 1;
    pthread_mutex_unlock(&g_sbLock);

    bool gotLock = false;
    for (int i = 0; i < 16; i++) {
        if (pthread_mutex_trylock(&g_sbIoLock) == 0) {
            gotLock = true;
            break;
        }
        usleep(50000);
    }
    if (!gotLock) {
        NSLog(@"[SBOverlay] start skipped: g_sbIoLock busy");
        pthread_mutex_lock(&g_sbLock);
        g_sbBuilding = 0;
        pthread_mutex_unlock(&g_sbLock);
        return -1;
    }
    if (!g_kexploit_ready) return sb_fail_start_overlay(false);

    NSLog(@"[SBOverlay] Fl0rk start_esp_renderer_in_session (extra thread, 15fps)...");
    if (remote_call_has_local_state() && remote_call_current_success() &&
        r_is_objc_ptr(g_sbWin) && r_is_objc_ptr(g_sbShape)) {
        uint64_t livePid = do_remote_call_stable(3000, "getpid", 0,0,0,0,0,0,0,0);
        if (livePid != 0 && remote_call_current_success()) {
            r_msg2_main(g_sbWin, "setHidden:", 0, 0,0,0);
            SBoardKickWinDeadmanLocked(YES);
            const int wantStreamer = ESPPrefsStreamerEnabled() ? 1 : 0;
            if (g_sbAppliedStreamer != wantStreamer) {
                sb_apply_capture_exclusion_locked(wantStreamer != 0);
            }
            {
                uint64_t reuseScene = (r_is_objc_ptr(g_sbWin) && r_responds_main(g_sbWin, "windowScene"))
                                    ? r_msg2_main(g_sbWin, "windowScene", 0,0,0,0) : 0;
                double reuseBounds[4] = { 0.0, 0.0, 0.0, 0.0 };
                uint64_t scr = r_msg2_main(r_class("UIScreen"), "mainScreen", 0,0,0,0);
                if (r_is_objc_ptr(scr)) {
                    r_msg2_main_struct_ret(scr, "bounds", reuseBounds, sizeof(reuseBounds), NULL,0,NULL,0,NULL,0,NULL,0);
                }
                SBoardMenuBuildLocked(reuseScene, reuseBounds);
            }
            pthread_mutex_lock(&g_sbLock);
            g_sbConsecFail = 0;
            g_sbLastPublishUS = now_us();
            g_sbRearmAfterUS = 0;
            g_sbOverlayOn = YES;
            g_sbBuilding = 0;
            pthread_mutex_unlock(&g_sbLock);
            pthread_mutex_unlock(&g_sbIoLock);
            SBoardMenuStartLoop();
            NSLog(@"[SBOverlay] Reused existing SpringBoard overlay win=0x%llx shape=0x%llx",
                  (unsigned long long)g_sbWin, (unsigned long long)g_sbShape);
            return 0;
        }
        sb_reset_broken_session_locked(0);
    }
    if (sb_open_session() != 0) {
        sb_stage_log("session open failed: %s", remote_call_last_diag());
        return sb_fail_start_overlay(false);
    }
    sb_stage_log("host session open (pid=%d)", remote_call_current_pid());

    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0,0,0,0);
    if (!r_is_objc_ptr(app)) {
        sb_stage_log("UIApplication sharedApplication failed (remote objc check)");
        return sb_fail_start_overlay(true);
    }

    uint64_t scene = 0;
    uint64_t keyWin = r_msg2_main(app, "keyWindow", 0,0,0,0);
    if (!r_is_objc_ptr(keyWin)) {
        uint64_t ws = r_msg2_main(app, "windows", 0,0,0,0);
        uint64_t n = r_is_objc_ptr(ws) ? r_msg2_main(ws, "count", 0,0,0,0) : 0;
        if (n > 0 && n < 64) keyWin = r_msg2_main(ws, "objectAtIndex:", 0,0,0,0);
    }
    if (r_is_objc_ptr(keyWin)) {
        scene = r_msg2_main(keyWin, "windowScene", 0,0,0,0);
    }
    if (!r_is_objc_ptr(scene)) {
        uint64_t scenes = r_msg2_main(app, "connectedScenes", 0,0,0,0);
        uint64_t arr = r_is_objc_ptr(scenes) ? r_msg2_main(scenes, "allObjects", 0,0,0,0) : 0;
        uint64_t cnt = r_is_objc_ptr(arr) ? r_msg2_main(arr, "count", 0,0,0,0) : 0;
        uint64_t clsWS = r_class("UIWindowScene");
        for (uint64_t si = 0; si < cnt && si < 16; si++) {
            uint64_t candScene = r_msg2_main(arr, "objectAtIndex:", si, 0,0,0);
            if (!r_is_objc_ptr(candScene)) continue;
            if (r_is_objc_ptr(clsWS) && !r_msg2_main(candScene, "isKindOfClass:", clsWS, 0,0,0)) continue;
            if (!r_is_objc_ptr(scene)) scene = candScene;
            uint64_t state = r_msg2_main(candScene, "activationState", 0,0,0,0);
            if (state == 0) { scene = candScene; break; } // UISceneActivationStateForegroundActive
        }
    }
    if (!r_is_objc_ptr(scene)) {
        sb_stage_log("no UIWindowScene (keyWin=0x%llx)", (unsigned long long)keyWin);
        return sb_fail_start_overlay(true);
    }

    double bounds[4] = {0, 0, 390, 844};
    uint64_t clsScr = r_class("UIScreen");
    if (r_is_objc_ptr(clsScr)) {
        r_msg2_main_struct_ret(r_msg2_main(clsScr, "mainScreen", 0,0,0,0),
                               "bounds", bounds, 32, NULL,0,NULL,0,NULL,0,NULL,0);
    }

    uint64_t clsCol = r_class("UIColor");
    uint64_t clear = r_is_objc_ptr(clsCol) ? r_msg2_main(clsCol, "clearColor", 0,0,0,0) : 0;
    uint64_t whiteColor = r_is_objc_ptr(clsCol) ? r_msg2_main(clsCol, "whiteColor", 0,0,0,0) : 0;
    uint64_t whiteCGColor = r_is_objc_ptr(whiteColor) ? r_msg2_main(whiteColor, "CGColor", 0,0,0,0) : 0;

    // Built with four separate CGFloats, which is the call the diagnostic proved
    // carries its arguments: numberWithDouble: on the same path came back
    // describing itself as 1.5, and setLineWidth: read straight back out of the
    // CALayer as 1.50. So four doubles in one call is not the open question it
    // was three rounds ago.
    //
    // The green colour that was built here is gone. greenCGColor was only ever
    // read by the three lines that assigned it, so the UIColor plus its CGColor
    // was a four double r_msg2_main_raw and a nine settle r_msg2_main paid on
    // every build for nothing.
    // The green colour that used to be built here was dead: grep found
    // greenCGColor only on its own three lines and nowhere after, so a four
    // double r_msg2_main_raw and a nine settle r_msg2_main were paid on every
    // build for a value nothing read. About sixty six milliseconds, gone.
    // Detach any prior overlay UIWindow left in SpringBoard before creating
    // a fresh one so rebuilds cannot accumulate orphaned windows/layers.
    {
        uint64_t prevKey = r_sel("fl0rkffESPMenuWindow");
        uint64_t prevWin = r_is_objc_ptr(prevKey)
                         ? dlsym_remote("objc_getAssociatedObject", app, prevKey, 0,0,0,0,0,0)
                         : 0;
        if (r_is_objc_ptr(prevWin)) {
            uint64_t dmKey = r_sel("mdSbWinDeadman");
            if (dmKey) {
                uint64_t prevDm = dlsym_remote("objc_getAssociatedObject", prevWin, dmKey, 0,0,0,0,0,0);
                uint64_t invokeSel = r_sel("invoke");
                uint64_t nsobjCls = r_class("NSObject");
                if (r_is_objc_ptr(prevDm) && invokeSel && r_is_objc_ptr(nsobjCls)) {
                    r_msg2_main(nsobjCls, "cancelPreviousPerformRequestsWithTarget:selector:object:",
                                prevDm, invokeSel, 0, 0);
                }
                dlsym_remote("objc_setAssociatedObject", prevWin, dmKey, 0, 1, 0,0,0,0);
            }
            r_msg2_main(prevWin, "setHidden:", 1, 0,0,0);
            if (r_responds_main(prevWin, "setWindowScene:")) {
                r_msg2_main(prevWin, "setWindowScene:", 0, 0,0,0);
            }
            dlsym_remote("objc_setAssociatedObject", app, prevKey, 0, 1, 0,0,0,0);
        }
    }

    uint64_t win = 0;
    uint64_t passWinCls = r_class("SBFTouchPassThroughWindow");
    if (r_is_objc_ptr(passWinCls)) {
        uint64_t passAlloc = r_msg2_main(passWinCls, "alloc", 0,0,0,0);
        if (r_is_objc_ptr(passAlloc)) {
            win = r_msg2_main(passAlloc, "initWithWindowScene:", scene, 0,0,0);
            if (!r_is_objc_ptr(win)) {
                passAlloc = r_msg2_main(passWinCls, "alloc", 0,0,0,0);
                if (r_is_objc_ptr(passAlloc)) {
                    win = r_msg2_main_raw(passAlloc, "initWithFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
                }
            }
        }
    }
    if (!r_is_objc_ptr(win)) {
        uint64_t winAlloc = r_msg2_main(r_class("UIWindow"), "alloc", 0,0,0,0);
        if (!r_is_objc_ptr(winAlloc)) {
            sb_stage_log("UIWindow alloc failed");
            return sb_fail_start_overlay(true);
        }

        win = r_msg2_main(winAlloc, "initWithWindowScene:", scene, 0,0,0);
        if (!r_is_objc_ptr(win)) {
            winAlloc = r_msg2_main(r_class("UIWindow"), "alloc", 0,0,0,0);
            if (r_is_objc_ptr(winAlloc)) {
                win = r_msg2_main_raw(winAlloc, "initWithFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
            }
        }
    }
    if (!r_is_objc_ptr(win)) {
        sb_stage_log("UIWindow init failed");
        return sb_fail_start_overlay(true);
    }

    r_msg2_main_raw(win, "setFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
    double winLevel = SB_OVERLAY_WIN_LEVEL;
    r_msg2_main_raw(win, "setWindowLevel:", &winLevel, 8, NULL,0,NULL,0,NULL,0);
    r_msg2_main(win, "setUserInteractionEnabled:", 0, 0,0,0);
    if (r_responds_main(win, "_setIgnoresHitTest:")) {
        r_msg2_main(win, "_setIgnoresHitTest:", 1, 0,0,0);
    }
    uint64_t winLayer = r_msg2_main(win, "layer", 0,0,0,0);
    if (r_is_objc_ptr(winLayer) && r_responds_main(winLayer, "setAllowsHitTesting:")) {
        r_msg2_main(winLayer, "setAllowsHitTesting:", 0, 0,0,0);
    }
    if (r_is_objc_ptr(clear)) r_msg2_main(win, "setBackgroundColor:", clear, 0,0,0);

    uint64_t containerCls = r_class("SBFTouchPassThroughView");
    if (!r_is_objc_ptr(containerCls)) containerCls = r_class("UIView");
    uint64_t container = r_msg2_main_raw(r_msg2_main(containerCls, "alloc", 0,0,0,0),
                                         "initWithFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
    if (!r_is_objc_ptr(container)) return sb_fail_start_overlay(true);
    if (r_is_objc_ptr(clear)) r_msg2_main(container, "setBackgroundColor:", clear, 0,0,0);
    r_msg2_main(container, "setUserInteractionEnabled:", 0, 0,0,0);
    r_msg2_main(container, "setOpaque:", 0, 0,0,0);
    r_msg2_main(win, "addSubview:", container, 0,0,0);

#if SB_STARTUP_DIAGNOSTICS
    // [SB-COLOR] proves whether a multi argument selector can carry its
    // arguments at all, before any second shape layer is attempted.
    //
    // The previous six layer attempt drew nothing, and its colour call was
    // written as r_msg2_main_raw(clsCol, "colorWithRed:green:blue:alpha:",
    // rgba, 32, ...), that is one 32 byte pointer. Reading r_msg_main_raw shows
    // why that cannot work. It does not marshal through the x0..x7 injector at
    // all: it asks the real method signature for numberOfArguments, allocates a
    // buffer per argument and calls setArgument:atIndex: once for each. Passing
    // only a0 meant the remaining three arguments were never written, so the
    // selector ran with three uninitialised CGFloats and every group got a
    // colour nobody chose.
    //
    // The right call passes four separate eight byte doubles, which is what this
    // does. The colour is then read back through CGColor and its components
    // printed, so the device says what actually arrived instead of the log
    // claiming success on a call that may have produced anything.
    //
    //   rgba matching the request -> the transport is fine, a second layer for
    //                                fill is safe to build
    //   rgba wrong                 -> the marshalling is still wrong and the
    //                                number printed here says which part
    {
        // Everything is printed under one prefix because the device log filter
        // takes a single term, and splitting this across two prefixes cost a round.
        //
        // What is already established, by the log and not by reasoning:
        //   got=0.00,0.00,0.00,0.00 while col=1 and cg=1
        // col being non zero means r_write_remote_arg returned true, because a
        // false there sets argsOK false and the function returns 0. So the four
        // doubles were written to SpringBoard and read back matching. The read
        // side is sound too, because got starts at minus one and the sentinel
        // never appears. The write is confirmed good and the read is confirmed
        // good, and the value is still zero, so the argument is lost between the
        // buffer and the selector reading it.
        //
        // That leaves one untested step in r_msg_main_raw: maxUserArgs comes
        // from numberOfArguments on the signature, and if that is wrong then no
        // setArgument:atIndex: is ever issued and the selector reads whatever
        // happens to be in d0 to d3. So numArgs is printed here. The expectation
        // for a four argument selector plus self and _cmd is six.
        const uint64_t colSel = r_sel("colorWithRed:green:blue:alpha:");
        uint64_t sig = r_is_objc_ptr(colSel)
                      ? r_msg(clsCol, r_sel("methodSignatureForSelector:"), colSel, 0, 0, 0)
                      : 0;
        uint64_t numArgs = r_is_objc_ptr(sig)
                         ? r_msg2(sig, "numberOfArguments", 0, 0, 0, 0) : 0;

        double want[4] = { 0.0, 1.0, 0.0, 1.0 };   // opaque green, the health bar
        // Probe on for this one call only, so r_msg_main_raw reads the arguments
        // back out of the invocation just before invoking. That is the one step
        // between "the bytes are in the target's buffer", which is proven, and
        // "the selector used them", which is not.
        r_arg_probe_enabled = true;
        uint64_t col = r_msg2_main_raw(clsCol, "colorWithRed:green:blue:alpha:",
                                       &want[0], 8, &want[1], 8,
                                       &want[2], 8, &want[3], 8);
        r_arg_probe_enabled = false;
        double invGot[4] = { 0, 0, 0, 0 };
        for (int i = 0; i < 4 && i < (int)r_arg_probe_n; i++) {
            uint64_t bits = r_arg_probe_got[i];
            memcpy(&invGot[i], &bits, 8);
        }
        uint64_t cg  = r_is_objc_ptr(col) ? r_msg2_main(col, "CGColor", 0,0,0,0) : 0;

        // Number of components the target's colour actually has. A colour made
        // from red, green, blue and alpha is normally four or five depending on
        // whether the space is extended, and the out buffer is sized for that
        // rather than assuming four.
        uint64_t ncomp = 0;
        if (r_is_objc_ptr(cg)) {
            ncomp = dlsym_remote("CGColorGetNumberOfComponents", cg, 0,0,0,0,0,0,0);
        }

        // The out buffer is poisoned with a sentinel before the call. This is the
        // measurement that was missing for four rounds: the buffer came from malloc
        // and was never written to, and a fresh page reads as sixteen zero bytes,
        // which is exactly what was logged. A printed zero in a buffer nobody
        // wrote is not a measurement, and treating it as one is what sent the last
        // three rounds chasing a colour that may never have been black.
        double got[8] = { -1, -1, -1, -1, -1, -1, -1, -1 };
        uint64_t raw[4] = { 0, 0, 0, 0 };
        bool wrote = false;
        if (r_is_objc_ptr(cg) && ncomp >= 1 && ncomp <= 8) {
            uint64_t outBuf = dlsym_remote("malloc", 64, 0,0,0,0,0,0,0);
            if (outBuf) {
                double sentinel[8] = { -7, -7, -7, -7, -7, -7, -7, -7 };
                for (int k = 0; k < 3; k++) {
                    remote_write(outBuf, sentinel, sizeof(sentinel));
                    dlsym_remote("CGColorGetComponents", cg, outBuf, 0,0,0,0,0,0);
                    remote_read(outBuf, got, sizeof(got));
                    remote_read(outBuf, raw, 16);
                    if (got[0] != -7.0) { wrote = true; break; }
                }
                dlsym_remote("free", outBuf, 0,0,0,0,0,0,0);
            }
        }

        // The float layout theory is dead and the raw bytes say so: raw was
        // sixteen zero bytes, so the out buffer really was zero, and both dbl and
        // flt read the same zeros. The colour is black, not misread.
        //
        // The second invocation told us nothing. It returned the value 1, and
        // r_is_objc_ptr accepts any pointer above 0x100000000, so asking address 1
        // for CGColor gave nil and noRet was never measured. That result is dropped
        // rather than reinterpreted, because reading a conclusion out of a garbage
        // pointer is how the last two rounds went wrong.
        //
        // The measurement moves to a channel that returns text.
        // +[NSNumber numberWithDouble:] takes one CGFloat through exactly the same
        // path and hands back an object, and -description on that object prints the
        // number as characters. The colour test spent three rounds proving that a
        // printed zero was a real zero and not a misread layout, and every one of
        // those rounds was spent on the reading rather than on the transport. A
        // string has no such ambiguity: 1.5 and 0.0 are different strings, and no
        // byte layout turns one into the other.
        //
        // The integer case is the control. It travels through identical code with a
        // different register class, so T1 alone says whether the difference is
        // specifically about a floating point value, and T2 alone says whether the
        // path works at all. If T2 prints 7 then arguments arrive and a double is
        // the only thing that does not, which is a far narrower fault to fix than
        // arguments do not arrive.
        char t1[48] = { 0 };
        char t2[48] = { 0 };
        double wantInt = 7.0;
        double wantDbl = 1.5;

        uint64_t NSNum = r_class("NSNumber");
        uint64_t nDbl = r_is_objc_ptr(NSNum)
                      ? r_msg2_main_raw(NSNum, "numberWithDouble:", &wantDbl, 8,
                                        NULL, 0, NULL, 0, NULL, 0) : 0;
        uint64_t nInt = r_is_objc_ptr(NSNum)
                      ? r_msg2_main_raw(NSNum, "numberWithDouble:", &wantInt, 8,
                                        NULL, 0, NULL, 0, NULL, 0) : 0;
        if (r_is_objc_ptr(nDbl)) {
            uint64_t ds = r_msg2_main(nDbl, "description", 0, 0, 0, 0);
            if (r_is_objc_ptr(ds)) r_read_nsstring(ds, t1, sizeof(t1));
        }
        if (r_is_objc_ptr(nInt)) {
            uint64_t is = r_msg2_main(nInt, "description", 0, 0, 0, 0);
            if (r_is_objc_ptr(is)) r_read_nsstring(is, t2, sizeof(t2));
        }

        NSLog(@"[SB-COLOR] numArgs=%llu col=%d cg=%d ncomp=%llu wrote=%d "
              @"want=%.2f,%.2f,%.2f,%.2f inv=%.2f,%.2f,%.2f,%.2f "
              @"ret=%.2f,%.2f,%.2f,%.2f dbl=<%s> int=<%s>",
              (unsigned long long)numArgs,
              (int)r_is_objc_ptr(col), (int)r_is_objc_ptr(cg),
              (unsigned long long)ncomp, (int)wrote,
              want[0], want[1], want[2], want[3],
              invGot[0], invGot[1], invGot[2], invGot[3],
              got[0], got[1], got[2], got[3],
              t1, t2);
    }

#endif

    uint64_t shape = r_msg2_main(r_class("CAShapeLayer"), "layer", 0,0,0,0);
    if (!r_is_objc_ptr(shape)) return sb_fail_start_overlay(true);
    r_msg2_main_raw(shape, "setFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
    // White. It was green, and that was deliberate: commit 69cab125 set the
    // stroke to green as a one-round proof that four CGFloat arguments survive
    // the crossing, so the colour could be read off the screen instead of off a
    // log line that had already been wrong four times. The proof was made and
    // the diagnostic was never taken back down, so the overlay has been drawing
    // green ever since. The requested ESP is monochrome white.
    if (r_is_objc_ptr(whiteCGColor)) r_msg2_main(shape, "setStrokeColor:", whiteCGColor, 0,0,0);
    NSLog(@"[SB-COLOR] white=%d cg=%d", (int)r_is_objc_ptr(whiteColor),
          (int)r_is_objc_ptr(whiteCGColor));
    r_msg2_main(shape, "setFillColor:", 0, 0,0,0);
    // 0.75, down from 1.5. At 1.5 the box reads as a thick slab on a phone
    // screen and the horizontal health bar 2.5pt tall disappears into its own
    // outline. Half a point is the thinnest CAShapeLayer stroke that still
    // rasterises to a full pixel row on this display.
    double lw = 0.75;
    r_msg2_main_raw(shape, "setLineWidth:", &lw, 8, NULL,0,NULL,0,NULL,0);

    // Round joins, because every snapline leaves the same point and the fan draws
    // each ray as origin, target, origin. At the origin between two rays the
    // default miter join is asked for a corner whose two legs are frequently
    // near-opposite, since two players standing roughly below one another send
    // one ray up and the next down. The miter limit clips that to a bevel, but
    // the artifact sits at the top centre of the screen, right where the counter
    // is drawn, so it is worth not having.
    //
    // CALineJoin is a string type, not an enum that crosses as a number, so the
    // value has to be a real NSString in the target. That is the same trap as
    // alignmentMode, where passing the constant's name instead of its value fell
    // back to natural with no warning at all.
    uint64_t ljRound = r_nsstr_retained("round");
    if (r_is_objc_ptr(ljRound)) r_msg2_main(shape, "setLineJoin:", ljRound, 0,0,0);

    // Read the width straight back out of SpringBoard's own CALayer. This is the
    // most direct measurement available: it is the exact call the overlay depends
    // on for its stroke weight, and the read uses getReturnValue: into a target
    // buffer followed by remote_read, which is the same read path already proven
    // good by the colour test. No reinterpretation and no colour space involved.
    //
    // The sentinel is minus one, so a value of 0.00 is a real zero and minus one
    // means the read did not happen.
#if SB_STARTUP_DIAGNOSTICS
    double lwBack = -1.0;
    bool lwOK = r_msg2_main_struct_ret(shape, "lineWidth", &lwBack, 8,
                                       NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    NSLog(@"[SB-COLOR] lw want=%.2f got=%.2f ok=%d", lw, lwBack, (int)lwOK);
#endif
    r_msg2_main(shape, "setOpaque:", 0, 0,0,0);
    double z = 100;
    r_msg2_main_raw(shape, "setZPosition:", &z, 8, NULL,0,NULL,0,NULL,0);
    sb_disable_layer_actions(shape);

    // The counter's layer. Filled, where the geometry's is stroked, and at the
    // geometry's zPos plus one so the digits are not drawn under a box outline.
    // Its path is the only thing ever handed to it.
    uint64_t tShape = r_msg2_main(r_class("CAShapeLayer"), "layer", 0,0,0,0);
    if (r_is_objc_ptr(tShape)) {
        r_msg2_main_raw(tShape, "setFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
        // Red, matching the app's counter. Built here rather than mirrored,
        // because a CGColor is an object in the target and the app's is in this
        // process, and the counter has been red for every version of it.
        // Red, and it stays a flat literal rather than coming from the app's colour
        // preference, because the one time it was worth knowing exactly which layer
        // a colour came from is the time it should not have moved.
        //
        // It was blue for three builds while the FOV was being tracked down, and
        // that is how the cause was finally found: with both layers filled the same
        // way, the FOV turning blue proved the ring was on the counter's layer. The
        // ring is white and a thin ring again, so the instrument has done its job.
        double tc[4] = { 1.0, 0.0, 0.0, 1.0 };
        uint64_t tCol = r_msg2_main_raw(r_class("UIColor"),
                                        "colorWithRed:green:blue:alpha:",
                                        &tc[0], 8, &tc[1], 8, &tc[2], 8, &tc[3], 8);
        uint64_t tCG = r_is_objc_ptr(tCol) ? r_msg2_main(tCol, "CGColor", 0,0,0,0) : 0;
        if (r_is_objc_ptr(tCG)) {
            r_msg2_main(tShape, "setFillColor:", tCG, 0,0,0);
            g_sbTextFill = tCG;
        }
        r_msg2_main(tShape, "setStrokeColor:", 0, 0,0,0);
        double tzw = 0.0;   // a filled path with no stroke
        r_msg2_main_raw(tShape, "setLineWidth:", &tzw, 8, NULL,0,NULL,0,NULL,0);
        r_msg2_main(tShape, "setOpaque:", 0, 0,0,0);
        double tz = 101.0;
        r_msg2_main_raw(tShape, "setZPosition:", &tz, 8, NULL,0,NULL,0,NULL,0);
        // Clipped to where the counter can ever be, whatever the layer's path
        // turns out to contain.
        //
        // This is the belt to the backstop's braces, and it is here because the
        // FOV ring is still arriving on this layer by a route the decoder's layer
        // switch was supposed to cover and demonstrably does not, and because a
        // mistake in a remote draw call shows up as the whole screen turning the
        // counter's colour. A clip turns that failure into the counter being cut
        // off, which is a bug in one number instead of the whole overlay.
        //
        // In the layer's own space, which is the portrait one the geometry uses:
        // the counter's frame of (377, 25, 90, 33) in landscape maps to
        // x = landH - y - h = 332, y = x = 377, and the rotation has swapped the
        // axes, so the rect is 33 wide and 90 tall. Generously rounded, because
        // the counter's frame is read from the app each time and a clip that was
        // one point tight would clip a digit rather than show a problem.
        double clip[4] = { 300.0, 350.0, 90.0, 160.0 };
        r_msg2_main_raw(tShape, "setClip:", clip, 32, NULL,0,NULL,0,NULL,0);
        sb_disable_layer_actions(tShape);
        g_sbTextShape = tShape;
        // A brand new layer holds no path, so nothing is showing and the off edge
        // in the publish must not skip its one clearing call on this session's
        // account.
        s_sbTextLive = 0;
        uint64_t cLayer = r_msg2_main(container, "layer", 0,0,0,0);
        if (r_is_objc_ptr(cLayer)) {
            r_msg2_main(cLayer, "addSublayer:", shape, 0,0,0);
            r_msg2_main(cLayer, "addSublayer:", tShape, 0,0,0);
        }
        NSLog(@"[SB-TEXT] layer=0x%llx fill=%d", (unsigned long long)tShape,
              (int)r_is_objc_ptr(tCG));
    } else {
        uint64_t cLayer = r_msg2_main(container, "layer", 0,0,0,0);
        if (r_is_objc_ptr(cLayer)) r_msg2_main(cLayer, "addSublayer:", shape, 0,0,0);
    }


    r_msg2_main(win, "setHidden:", 0, 0,0,0);

    uint64_t key = r_sel("fl0rkffESPMenuWindow");
    if (r_is_objc_ptr(key)) {
        dlsym_remote("objc_setAssociatedObject", app, key, win, 1, 0,0,0,0);
    }

    pthread_mutex_lock(&g_sbLock);
    g_sbWin = win;
    g_sbShape = shape;
    g_sbCanvas = container;
    memcpy(g_sbBounds, bounds, sizeof(g_sbBounds));
    g_sbAppliedStreamer = -1;
    // A new session means every text slot and the alignment string are dangling.
    // Dropped here as well as in the teardown, because a rearm builds a fresh
    // window while the old pointers are still live in these globals.
    sb_text_forget();
    g_sbEverOn = 1;
    g_sbConsecFail = 0;
    // Arm the recovery clock here rather than waiting for a publish that may
    // never come, so a session that starts already broken still recovers.
    g_sbLastPublishUS = now_us();
    g_sbRearmAfterUS = 0;
    pthread_mutex_unlock(&g_sbLock);

    sb_forget_local_paint_state();

    // The name layers are built after sb_forget_local_paint_state, not before.
    // That call zeroes every one of the handles this block assigns, and when the
    // block ran first the two layer pointers were dead again the moment the
    // function returned. The decoder then failed both of its
    // r_is_objc_ptr(g_sbNameBgShape) guards, left rpNameBg and rpNameText at 0,
    // and sent the plate and the glyphs into rp, which is stroked white at 0.75.
    // That is all three of the reported symptoms at once: a white outline, no
    // grey plate, and letters that are outlines with nothing in them.
    //
    // g_sbTextShape is deliberately absent from that call's list, which is why
    // the counter kept working and made the asymmetry hard to see.
    // The two name layers: a dark plate behind, white glyphs in front.
    //
    // Both are filled, which is what a name has to be, and a filled layer is the
    // one thing that can turn a whole screen white. The counter's layer carries a
    // clip for exactly that reason, written down above, and these get the same
    // backstop for the same reason. A wrong coordinate on a stroked layer draws a
    // meaningless line; a wrong coordinate on a filled layer fills the screen. The
    // clip bounds that to a rectangle where a name can actually be, so a bad path
    // shows as a missing name rather than as a white flash.
    //
    // The plate is built here rather than mirrored from the app for the same
    // reason the counter's colour is: a CGColor is an object in the target, and
    // the app's is in this process. 0.42 grey at 0.55 alpha, which is dark enough
    // to read white text on and light enough to be a plate rather than a hole.
    uint64_t cLayer2 = r_msg2_main(container, "layer", 0,0,0,0);
    if (r_is_objc_ptr(cLayer2)) {
        // Darker and more opaque than the first pass. 0.42 grey at 0.55 alpha
        // read as a translucent haze over the game, which is not what a plate is
        // for: it is the solid ground the letters sit on. 0.16 at 0.82 is still
        // grey rather than black, so it does not punch a hole in the scene.
        double nc[4] = { 0.16, 0.16, 0.16, 0.82 };
        uint64_t nCol = r_msg2_main_raw(r_class("UIColor"),
                                        "colorWithRed:green:blue:alpha:",
                                        &nc[0], 8, &nc[1], 8, &nc[2], 8, &nc[3], 8);
        uint64_t nCG = r_is_objc_ptr(nCol) ? r_msg2_main(nCol, "CGColor", 0,0,0,0) : 0;

        uint64_t bgShape = r_msg2_main(r_class("CAShapeLayer"), "layer", 0,0,0,0);
        if (r_is_objc_ptr(bgShape)) {
            r_msg2_main_raw(bgShape, "setFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
            if (r_is_objc_ptr(nCG)) r_msg2_main(bgShape, "setFillColor:", nCG, 0,0,0);
            r_msg2_main(bgShape, "setStrokeColor:", 0, 0,0,0);
            double nzw = 0.0;
            r_msg2_main_raw(bgShape, "setLineWidth:", &nzw, 8, NULL,0,NULL,0,NULL,0);
            r_msg2_main(bgShape, "setOpaque:", 0, 0,0,0);
            double nzb = 101.0;
            r_msg2_main_raw(bgShape, "setZPosition:", &nzb, 8, NULL,0,NULL,0,NULL,0);
            double bgClip[4] = { -40.0, -40.0, 460.0, 660.0 };
            r_msg2_main_raw(bgShape, "setClip:", bgClip, 32, NULL,0,NULL,0,NULL,0);
            sb_disable_layer_actions(bgShape);
            g_sbNameBgShape = bgShape;
            r_msg2_main(cLayer2, "addSublayer:", bgShape, 0,0,0);
        }

        uint64_t txShape = r_msg2_main(r_class("CAShapeLayer"), "layer", 0,0,0,0);
        if (r_is_objc_ptr(txShape)) {
            r_msg2_main_raw(txShape, "setFrame:", bounds, 32, NULL,0,NULL,0,NULL,0);
            double wc[4] = { 1.0, 1.0, 1.0, 1.0 };
            uint64_t wCol = r_msg2_main_raw(r_class("UIColor"),
                                           "colorWithRed:green:blue:alpha:",
                                           &wc[0], 8, &wc[1], 8, &wc[2], 8, &wc[3], 8);
            uint64_t wCG = r_is_objc_ptr(wCol) ? r_msg2_main(wCol, "CGColor", 0,0,0,0) : 0;
            if (r_is_objc_ptr(wCG)) {
                r_msg2_main(txShape, "setFillColor:", wCG, 0,0,0);
                g_sbNameTextFill = wCG;
            }
            r_msg2_main(txShape, "setStrokeColor:", 0, 0,0,0);
            double xzw = 0.0;
            r_msg2_main_raw(txShape, "setLineWidth:", &xzw, 8, NULL,0,NULL,0,NULL,0);
            r_msg2_main(txShape, "setOpaque:", 0, 0,0,0);
            double xz = 102.0;
            r_msg2_main_raw(txShape, "setZPosition:", &xz, 8, NULL,0,NULL,0,NULL,0);
            // The backstop. This is a filled white layer, the exact combination
            // that produced a full-screen white flash when the name work was
            // reverted. Whatever the path turns out to contain, the damage is
            // bounded to where a name can be on screen.
            double txClip[4] = { -40.0, -40.0, 460.0, 660.0 };
            r_msg2_main_raw(txShape, "setClip:", txClip, 32, NULL,0,NULL,0,NULL,0);
            sb_disable_layer_actions(txShape);
            g_sbNameTextShape = txShape;
            r_msg2_main(cLayer2, "addSublayer:", txShape, 0,0,0);
        }
        NSLog(@"[SB-NAME] bg=0x%llx text=0x%llx",
              (unsigned long long)g_sbNameBgShape,
              (unsigned long long)g_sbNameTextShape);
        if (r_responds_main(cLayer2, "setAllowsHitTesting:")) {
            r_msg2_main(cLayer2, "setAllowsHitTesting:", 0, 0,0,0);
        }
    }
    if (r_responds_main(shape, "setAllowsHitTesting:")) {
        r_msg2_main(shape, "setAllowsHitTesting:", 0, 0,0,0);
    }

#if SB_IOSURFACE_RENDER
    {
        g_iosReady = NO;
        double scale = 1.5;
        int iosW = (int)lround(bounds[2] * scale);
        int iosH = (int)lround(bounds[3] * scale);
        if ((size_t)iosW * (size_t)iosH * 4ULL > 320ULL * 16384ULL) {
            scale = 1.25;
            iosW = (int)lround(bounds[2] * scale);
            iosH = (int)lround(bounds[3] * scale);
        }
        g_iosScale = scale;

        uint64_t clsIOS = r_class("IOSurface");
        uint64_t clsDict = r_class("NSMutableDictionary");
        uint64_t clsNum = r_class("NSNumber");
        if (r_is_objc_ptr(clsIOS) && r_is_objc_ptr(clsDict) && r_is_objc_ptr(clsNum) &&
            iosW > 0 && iosH > 0) {
            uint64_t props = r_msg2_main(clsDict, "dictionary", 0,0,0,0);
            uint64_t nW = r_msg2_main(clsNum, "numberWithInt:", (uint64_t)iosW, 0,0,0);
            uint64_t nH = r_msg2_main(clsNum, "numberWithInt:", (uint64_t)iosH, 0,0,0);
            uint64_t nBpe = r_msg2_main(clsNum, "numberWithInt:", 4, 0,0,0);
            uint64_t nFmt = r_msg2_main(clsNum, "numberWithUnsignedInt:", 0x42475241U, 0,0,0); // 'BGRA'
            uint64_t kW = r_nsstr_retained("IOSurfaceWidth");
            uint64_t kH = r_nsstr_retained("IOSurfaceHeight");
            uint64_t kBpe = r_nsstr_retained("IOSurfaceBytesPerElement");
            uint64_t kFmt = r_nsstr_retained("IOSurfacePixelFormat");
            if (r_is_objc_ptr(props) && r_is_objc_ptr(nW) && r_is_objc_ptr(nH) &&
                r_is_objc_ptr(nBpe) && r_is_objc_ptr(nFmt) &&
                r_is_objc_ptr(kW) && r_is_objc_ptr(kH) &&
                r_is_objc_ptr(kBpe) && r_is_objc_ptr(kFmt)) {
                r_msg2_main(props, "setObject:forKey:", nW, kW, 0,0);
                r_msg2_main(props, "setObject:forKey:", nH, kH, 0,0);
                r_msg2_main(props, "setObject:forKey:", nBpe, kBpe, 0,0);
                r_msg2_main(props, "setObject:forKey:", nFmt, kFmt, 0,0);
                r_msg2(kW, "release", 0,0,0,0);
                r_msg2(kH, "release", 0,0,0,0);
                r_msg2(kBpe, "release", 0,0,0,0);
                r_msg2(kFmt, "release", 0,0,0,0);

                uint64_t sbSurf[SB_IOS_BUFFERS] = {0};
                uint64_t sbBase[SB_IOS_BUFFERS] = {0};
                uint64_t sbBpr = 0;
                int surfOk = 1;
                for (int b = 0; b < SB_IOS_BUFFERS; b++) {
                    uint64_t surfAlloc = r_msg2_main(clsIOS, "alloc", 0,0,0,0);
                    sbSurf[b] = r_is_objc_ptr(surfAlloc)
                              ? r_msg2_main(surfAlloc, "initWithProperties:", props, 0,0,0)
                              : 0;
                    if (!r_is_objc_ptr(sbSurf[b])) { surfOk = 0; break; }
                    dlsym_remote("IOSurfaceLock", sbSurf[b], 0, 0, 0,0,0,0,0);
                    sbBase[b] = dlsym_remote("IOSurfaceGetBaseAddress", sbSurf[b], 0,0,0,0,0,0,0);
                    uint64_t bpr = dlsym_remote("IOSurfaceGetBytesPerRow", sbSurf[b], 0,0,0,0,0,0,0);
                    if (b == 0) sbBpr = bpr;
                    if (sbBase[b] <= 0x100000000ULL || bpr < (uint64_t)(iosW * 4) || bpr >= 32768ULL || bpr != sbBpr) {
                        dlsym_remote("IOSurfaceUnlock", sbSurf[b], 0, 0, 0,0,0,0,0);
                        surfOk = 0;
                        break;
                    }
                    size_t bufSize = (size_t)sbBpr * (size_t)iosH;
                    dlsym_remote("memset", sbBase[b], 0, (uint64_t)bufSize, 0,0,0,0,0);
                    dlsym_remote("IOSurfaceUnlock", sbSurf[b], 0, 0, 0,0,0,0,0);
                }

                uint64_t sbStage = 0;
                if (surfOk) {
                    if (g_iosSbStageBuf) {
                        dlsym_remote("free", g_iosSbStageBuf, 0,0,0,0,0,0,0);
                        g_iosSbStageBuf = 0;
                    }
                    size_t bufSize = (size_t)sbBpr * (size_t)iosH;
                    sbStage = dlsym_remote("malloc", (uint64_t)bufSize, 0,0,0,0,0,0,0);
                    if (sbStage <= 0x100000000ULL) {
                        sbStage = 0;
                        surfOk = 0;
                    } else {
                        dlsym_remote("memset", sbStage, 0, (uint64_t)bufSize, 0,0,0,0,0);
                    }
                }

                if (!surfOk) {
                    if (sbStage) {
                        dlsym_remote("free", sbStage, 0,0,0,0,0,0,0);
                        sbStage = 0;
                    }
                    for (int b = 0; b < SB_IOS_BUFFERS; b++) {
                        if (r_is_objc_ptr(sbSurf[b])) {
                            r_msg2_main(sbSurf[b], "release", 0,0,0,0);
                            sbSurf[b] = 0;
                        }
                    }
                }

                if (surfOk) {
                    size_t bufSize = (size_t)sbBpr * (size_t)iosH;
                    r_msg2_main(shape, "setContents:", sbSurf[0], 0,0,0);
                    r_msg2_main_raw(shape, "setContentsScale:", &g_iosScale, 8, NULL,0,NULL,0,NULL,0);

                    pthread_mutex_lock(&g_iosRenderMtx);
                    pthread_mutex_lock(&g_iosMailMtx);
                    if (g_iosHasPendingSnap) {
                        sb_ios_release_snapshot(&g_iosPendingSnap);
                        g_iosHasPendingSnap = 0;
                    }
                    BOOL sameGeom = (g_iosW == iosW && g_iosH == iosH && g_iosBpr == (size_t)sbBpr &&
                                     g_iosLocalSize == bufSize && g_iosLocalBuf != NULL && g_iosCtx != NULL);
                    int localOk = 1;
                    if (!sameGeom) {
                        if (g_iosCtx) { CGContextRelease(g_iosCtx); g_iosCtx = NULL; }
                        if (g_iosLocalBuf) { free(g_iosLocalBuf); g_iosLocalBuf = NULL; }
                        g_iosLocalBandMask = 0;
                        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                        g_iosLocalBuf = calloc(1, bufSize);
                        if (g_iosLocalBuf) {
                            g_iosCtx = CGBitmapContextCreate(
                                g_iosLocalBuf, (size_t)iosW, (size_t)iosH, 8, (size_t)sbBpr, cs,
                                (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
                                (CGBitmapInfo)kCGBitmapByteOrder32Little);
                        }
                        if (!g_iosLocalBuf || !g_iosCtx) {
                            localOk = 0;
                        }
                        CGColorSpaceRelease(cs);
                    } else {
                        uint64_t pm = g_iosLocalBandMask;
                        size_t rs = 0, re = 0;
                        while (sb_next_band_run(&pm, g_iosBpr, g_iosH, g_iosLocalSize, &rs, &re)) {
                            memset((uint8_t *)g_iosLocalBuf + rs, 0, re - rs);
                        }
                        g_iosLocalBandMask = 0;
                    }

                    if (localOk) {
                        for (int b = 0; b < SB_IOS_BUFFERS; b++) {
                            g_iosSbSurf[b] = sbSurf[b];
                            g_iosSbBase[b] = sbBase[b];
                            g_iosPrevRemoteBandMask[b] = 0;
                        }
                        g_iosSbStageBuf = sbStage;
                        g_iosLastPresentedBuf = 0;
                        g_iosLastPresentedMask = 0;
                        g_iosBpr = (size_t)sbBpr;
                        g_iosW = iosW;
                        g_iosH = iosH;
                        g_iosLandW = (bounds[3] > bounds[2]) ? bounds[3] : bounds[2];
                        g_iosLandH = (bounds[3] > bounds[2]) ? bounds[2] : bounds[3];
                        g_iosLocalSize = bufSize;
                        uint32_t nextGen = __atomic_add_fetch(&g_iosSessionGen, 1, __ATOMIC_RELEASE);
                        if (nextGen == 0) __atomic_store_n(&g_iosSessionGen, 1, __ATOMIC_RELEASE);
                        g_iosStagedValid = 0;
                        g_iosStagedHasContent = 0;
                        __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
                        g_iosReady = YES;
                        pthread_mutex_unlock(&g_iosMailMtx);
                        pthread_mutex_unlock(&g_iosRenderMtx);
                        (void)sb_ensure_setcontents_invocation();
                        sb_stage_log("IOSurface quad-buffer ready %dx%d scale=%.2f",
                                     iosW, iosH, g_iosScale);
                        NSLog(@"[SB-IOS] READY quad-buffer surf0=0x%llx/0x%llx surf1=0x%llx/0x%llx surf2=0x%llx/0x%llx surf3=0x%llx/0x%llx %dx%d bpr=%zu scale=%.2f pages=%zu",
                              (unsigned long long)sbSurf[0], (unsigned long long)sbBase[0],
                              (unsigned long long)sbSurf[1], (unsigned long long)sbBase[1],
                              (unsigned long long)sbSurf[2], (unsigned long long)sbBase[2],
                              (unsigned long long)sbSurf[3], (unsigned long long)sbBase[3],
                              iosW, iosH, (size_t)sbBpr, g_iosScale, (bufSize + 16383) / 16384);
                    } else {
                        if (g_iosCtx) { CGContextRelease(g_iosCtx); g_iosCtx = NULL; }
                        if (g_iosLocalBuf) { free(g_iosLocalBuf); g_iosLocalBuf = NULL; }
                        g_iosLocalBandMask = 0;
                        g_iosLocalSize = 0;
                        g_iosW = 0; g_iosH = 0; g_iosBpr = 0;
                        pthread_mutex_unlock(&g_iosMailMtx);
                        pthread_mutex_unlock(&g_iosRenderMtx);
                        if (sbStage) {
                            dlsym_remote("free", sbStage, 0,0,0,0,0,0,0);
                            sbStage = 0;
                        }
                        for (int b = 0; b < SB_IOS_BUFFERS; b++) {
                            if (r_is_objc_ptr(sbSurf[b])) r_msg2_main(sbSurf[b], "release", 0,0,0,0);
                        }
                        NSLog(@"[SB-IOS] local CGBitmapContext alloc failed — falling back to CGPath");
                    }
                } else {
                    NSLog(@"[SB-IOS] triple-buffer initWithProperties failed — falling back to CGPath");
                }
            }
        }
    }
#endif
    // Publishes only start now, at the end, once the name layers exist. This flag
    // used to be set about a hundred lines earlier, immediately after
    // sb_text_forget, which is what left the boxes on screen for a second before
    // the names could exist: the name layers are created at the two assignments
    // near the [SB-NAME] log further down, and everything between here and there
    // is r_msg2_main, which settles nine times at 3ms each, so the gap is about a
    // second and not the hundred and fifty milliseconds the comments assume.
    //
    // g_sbBuilding is what makes moving this safe. The rearm branch reads
    // g_sbOverlayOn as "not up" and would otherwise start a second build that
    // passes this function's own guard, and the loser of that race is never
    // hidden. Cleared immediately after, so the rearm can fire again on a later
    // frame but not during this one.
    (void)persistentPath();
    (void)ptsBuffer();
    (void)sb_ensure_setpath_invocation();
    sb_apply_capture_exclusion_locked(ESPPrefsStreamerEnabled());
    SBoardKickWinDeadmanLocked(YES);
    {
        uint64_t menuScene = scene;
        if (!r_is_objc_ptr(menuScene) && r_is_objc_ptr(g_sbWin) && r_responds_main(g_sbWin, "windowScene")) {
            menuScene = r_msg2_main(g_sbWin, "windowScene", 0,0,0,0);
        }
        SBoardMenuBuildLocked(menuScene, bounds);
    }
    pthread_mutex_unlock(&g_sbIoLock);
    SBoardMenuStartLoop();
    pthread_mutex_lock(&g_sbLock);
    g_sbOverlayOn = YES;
    g_sbBuilding = 0;
    pthread_mutex_unlock(&g_sbLock);
    // The cost probe, the colour probe and the lineWidth read-back are all behind
    // SB_STARTUP_DIAGNOSTICS. They used to run here, before the first frame, and
    // between them they were about a hundred and fifteen remote calls of
    // measurement in front of the first painted frame.
#if SB_STARTUP_DIAGNOSTICS
    sb_cost_probe();
#endif

    // Session STAYS OPEN — Fl0rk start_in_session until stop_in_session.
    // The text thread outlives any single session: it wakes, finds no session or
    // a busy transport, and does nothing. Restarting it per session would mean a
    // thread per rearm, and a rearm loop is exactly what must not accumulate.
    sb_text_thread_start();
    sb_stage_log("overlay session live win=0x%llx ios=%d",
                 win, (int)g_iosReady);
    NSLog(@"[SBOverlay] Fl0rk session LIVE win=0x%llx geom=0x%llx inv=%s @15fps extraThread",
          win, shape, r_is_objc_ptr(g_sbSetPathInv) ? "OK" : "NO");
    return 0;
}

// The text thread.
//
// Its whole job is to be somewhere else. Every version that ran the counter
// inside the publish made the boxes stutter at the counter's rhythm, because the
// two shared a thread and the shared thread was the one drawing the boxes.
//
// It wakes four times a second, takes the transport only if it is free, applies
// whatever the app's thread last staged, and gives the lock straight back. It
// never blocks on a publish and a publish never blocks on it, so neither can
// change the other's pace. If a publish is running the tick is dropped, and the
// next one picks up the same staged request, because staging is a snapshot and
// not a queue of events.
//
// Dropped ticks are not lost work: sb_text_send compares the string against what
// the target already shows and returns without a single call, so a tick that has
// nothing new to say is free.
static void sb_text_drain(void) {
    SbTextReq r;
    pthread_mutex_lock(&g_sbTextHandoff);
    r = g_sbTextReq[(g_sbTextSeq - 1) & 1];      // struct copy retains the string
    pthread_mutex_unlock(&g_sbTextHandoff);

    if (!r.on && !r.changed) return;
    if (!remote_call_has_local_state() || !remote_call_current_success()) return;

    const CGRect vb = g_sbTextStageBounds;
    if (CGRectIsEmpty(vb)) return;
    const double landH = (vb.size.width > vb.size.height) ? vb.size.height : vb.size.width;

    if (r.on && r.text) {
        sb_text_send(SB_TEXT_SLOT_COUNT, r.text, r.col[0], r.col[1], r.col[2], r.col[3],
                     r.frame, r.fontSize, landH);
    } else if (!r.on && r.changed) {
        // The switch was turned off. Stopping the updates is not taking the text
        // away: the label is already a layer over there and stays for the life of
        // the session, which is what was reported. One setHidden: and then
        // nothing, because the slot remembers it is hidden.
        sb_text_send(SB_TEXT_SLOT_COUNT, nil, 0, 0, 0, 0, CGRectZero, 0, landH);
    }
}

static void *sb_text_thread_main(void *arg) {
    (void)arg;
    // Nothing to do, and that is the point. The counter used to be sent from
    // here, as a CATextLayer's string, and that was costing 391 to 822ms of
    // SpringBoard main thread work per change, which stalled the publish that
    // draws the boxes: ms=391, 507, 703 and 822 against 6 to 12 for an ordinary
    // frame, ups down from 50 a second to 4, bdrops to 51.
    //
    // The counter is a filled path now, produced by sb_text_glyph_path_for_frame
    // and carried in the same op stream as the geometry, so it costs a few extra
    // CGPath calls inside a publish that was happening anyway and it needs no
    // thread of its own. What this thread would do now is race the publish for
    // the transport, which is the whole failure mode again.
    //
    // Left in place rather than deleted so the removal is one line in one place
    // if a future caller needs a per frame remote operation of its own.
    return NULL;
}

static void sb_text_thread_start(void) {
    if (g_sbTextThread) return;
    if (!g_sbTextWake) g_sbTextWake = dispatch_semaphore_create(0);
    if (pthread_create(&g_sbTextThread, NULL, sb_text_thread_main, NULL) == 0) {
        NSLog(@"[SB-TEXT] counter is a path in the geometry stream; no text thread needed");
    } else {
        g_sbTextThread = 0;
    }
}

void SBRemotePushESPFrame(UIView *espView) {
    if (!g_sbOverlayOn) {
        // Rebuild it instead of staying dead. This is the whole fix for the
        // "ESP paints once and then freezes" report: the old code cleared
        // g_sbOverlayOn on a single failure and had no path back, so the one
        // frame that did land stayed on screen for the rest of the session no
        // matter what happened in the match.
        if (!g_sbBuilding && g_sbEverOn && now_us() > g_sbRearmAfterUS) {
            g_sbRearmAfterUS = now_us() + 3000000ULL;   // 3s between attempts
            g_sbConsecFail = 0;
            // Off this thread, which is the game's main queue.
            //
            // SBRemotePushESPFrame is called from the game's frame timer, which is
            // a dispatch source on the main queue, so everything above and below
            // this runs on the game's main thread while the game is trying to draw.
            // SBoardStartOverlay makes about thirty r_msg2_main calls to build the
            // window, the layers and the cached invocation, and every one of those
            // settles, and settle is usleep(3000). That is a ninety to a hundred
            // and fifty millisecond stall of the game, and it repeats every three
            // seconds for as long as the overlay stays dead.
            //
            // It looks like periodic hitching that has nothing to do with drawing,
            // which is why it was never traced to this line. The recovery branch
            // further down already does exactly this and dispatches to a background
            // queue; this one did not.
            //
            // The three second cooldown set above is taken before the dispatch, so
            // at most one rebuild is ever in flight and they cannot stack. Nothing
            // between here and the return touches remote state, so there is
            // nothing to serialise against.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                if (SBoardStartOverlay() == 0) {
                    NSLog(@"[PUSH-REARM] overlay rebuilt — ESP is live again");
                } else {
                    NSLog(@"[PUSH-REARM] rebuild failed, retrying");
                }
            });
        }
        return;
    }
    if (!espView) return;

    // Unconditional 1 Hz state dump. Every other [SB-PUSH] line sits inside the
    // success path, so a publish loop that never completes logs nothing at all
    // and the overlay state becomes invisible. That is exactly what happened:
    // thirty seconds of device log with no [SB-PUSH], no [PUSH-DEAD] and no
    // [PUSH-REARM], because a dead overlay returns before reaching any of them.
    // This line prints regardless of whether a publish happens, and says which
    // gate is holding it.
    const uint64_t tGate = now_us();
    {
        static uint64_t s_hbUS = 0;
        if (tGate > s_hbUS) {
            s_hbUS = tGate + 1000000ULL;
            const int64_t nextIn = (int64_t)g_sbNextPublishUS - (int64_t)tGate;
            const int64_t sinceDraw = (g_sbLastPublishUS == 0)
                                   ? -1 : (int64_t)(tGate - g_sbLastPublishUS);
            NSLog(@"[PUSH-HB] on=%d ever=%d fail=%d sdead=%d ls=%d ok=%d "
                  @"upd=%llu att=%llu skip=%llu next=%lldms since=%lldms",
                  (int)g_sbOverlayOn, g_sbEverOn, g_sbConsecFail, g_sbSessionDead,
                  (int)remote_call_has_local_state(),
                  (int)remote_call_current_success(),
                  (unsigned long long)g_sbSummaryUpdates,
                  (unsigned long long)g_sbSummaryAttempts,
                  (unsigned long long)g_sbSummarySkips,
                  (long long)(nextIn / 1000),
                  (long long)(sinceDraw / 1000));
        }
    }

    // Recovery lives here, above every gate, because a frame that never
    // reaches a publish can fail in several different places and the symptom
    // is the same in all of them: nothing has been drawn for a long time.
    //
    // Time based, not frame based. The failure is not steady, ok flickers
    // between 0 and 1 several times a second, so a run of consecutive dead
    // frames never reaches any threshold. Only a clock can see that three
    // seconds have passed with no completed publish while frames kept coming.
    if (g_sbEverOn && g_sbLastPublishUS != 0 && tGate > g_sbRearmAfterUS &&
        (!g_sbOverlayOn || !remote_call_has_local_state() || !remote_call_current_success())) {
        if (tGate - g_sbLastPublishUS > 3000000ULL) {      // 3s
            // Backoff grows, because SBoardStartOverlay builds a fresh window
            // and layer in SpringBoard every time. A fixed 5 second retry turns
            // a session that cannot be repaired into a loop that keeps adding
            // overlays to SpringBoard, which is a second way to break it.
            uint64_t wait = g_sbRearmBackoffUS;
            g_sbRearmAfterUS = tGate + wait;
            // Clamp the DOUBLED value. Comparing wait against the ceiling and
            // then assigning wait*2 is off by one step: the sequence was
            // 5, 10, 20, 40, 80, 60, 60, so the ceiling was overshot and one
            // attempt sat for 80 seconds behind a limit that reads 60.
            uint64_t next = wait * 2;
            g_sbRearmBackoffUS = (next < 60000000ULL) ? next : 60000000ULL;
            g_sbConsecFail = 0;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                const char *why =
                    remote_call_init_failure_description(remote_call_last_init_failure());
                NSLog(@"[PUSH-REARM] nothing drawn for 3s (ls=%d ok=%d init=%s pid=%d) "
                      @"— re-initialising against SpringBoard",
                      (int)remote_call_has_local_state(),
                      (int)remote_call_current_success(),
                      why ? why : "?", remote_call_current_pid());
                if (SBoardStartOverlay() == 0) {
                    NSLog(@"[PUSH-REARM] session re-initialised, overlay live");
                } else {
                    NSLog(@"[PUSH-REARM] re-init failed, will retry in 5s");
                }
            });
        }
    }
    if (!remote_call_has_local_state() || !remote_call_current_success()) {
        // Session died (SB respawn?). Drop until restart.
        g_sbSummarySkips++;
        return;
    }
    g_sbSessionDead = 0;

    {
        const int wantStreamer = ESPPrefsStreamerEnabled() ? 1 : 0;
        if (g_sbAppliedStreamer != wantStreamer &&
            pthread_mutex_trylock(&g_sbIoLock) == 0) {
            @try {
                if (g_sbOverlayOn && remote_call_has_local_state() && remote_call_current_success()) {
                    sb_apply_capture_exclusion_locked(wantStreamer != 0);
                    SBoardMenuSyncCaptureHiddenLocked(wantStreamer != 0);
                }
            } @finally {
                pthread_mutex_unlock(&g_sbIoLock);
            }
        }
    }

    // Text sampling lives here, above every publish gate, and that placement is
    // the fix rather than a detail. It used to sit after the interval gate, after
    // mergePaths and after the in flight check, which meant the counter was only
    // ever looked at on the frames where geometry was about to be drawn.
    //
    // With nothing on screen mergePaths reports nothing to send and this function
    // returned before reaching it, so the pref was never read, so the switch had
    // no effect for as long as the screen was empty. That is what was reported:
    // the toggle did nothing. And at the start of a match the counter could not
    // appear until the first publish that had something to draw, which is why it
    // came up behind the ESP rather than with it.
    //
    // The counter is not a shape and shares none of the geometry's conditions, so
    // its sampling must not sit behind them. The 500ms ceiling below is the only
    // thing that limits how often it reads, and that is a ceiling on work, not a
    // dependency on the drawing.
    // Text is sampled here, on the thread that writes it, and sent by the text
    // thread. Three things forced that split.
    //
    // The race. The app assigns statusLayer.string on its own thread, so reading
    // it from the text thread can catch it mid write. The geometry already draws
    // this line, copying the serialised bytes on the calling thread and only
    // decoding them on the publish thread, and the text is sampled the same way.
    //
    // The rhythm. This used to be sent from inside the publish, which is the one
    // place that must not be delayed: eleven crossings inside a publish that is
    // drawing the boxes is what made the ESP stutter in time with the counter.
    // Now the publish does not touch text at all, and the text thread skips its
    // turn whenever a publish holds the transport. The two run at their own
    // rates and the geometry is never the one waiting.
    //
    // The cost. This is the frame path, so the read happens every frame: a KVC
    // lookup and a string compare, both local. The floor on how often the text
    // thread is woken lives on the signal, not here, because a signal that waits
    // on a timer is a delay rather than a ceiling.
    if (!SB_IOSURFACE_RENDER || !g_iosReady) {
        static int s_textPrev = -1;
        const int textOn = (ESPPrefsAnyESPEnabled() &&
                            ESPPrefsBool(@"Count", YES)) ? 1 : 0;
        const int textChanged = (s_textPrev != textOn);
        s_textPrev = textOn;
        g_sbTextStageBounds = espView.bounds;
        {
            SbTextReq r;
            // Field by field, not memset. The struct holds an NSString, so it is
            // not trivially default initialisable and memset on it is rejected
            // under the warning the build workflow turns into an error. Assigning
            // the fields is also what lets ARC release the previous string.
            r.text = nil;
            r.col[0] = 1.0; r.col[1] = 0.0; r.col[2] = 0.0; r.col[3] = 1.0;
            r.frame = CGRectMake(0, 0, 0, 0);
            r.fontSize = 0.0;
            r.on = textOn;
            r.changed = textChanged;
            if (textOn) {
                id obj = [espView valueForKey:@"statusLayer"];
                if ([obj isKindOfClass:[CATextLayer class]]) {
                    CATextLayer *src = (CATextLayer *)obj;
                    // CATextLayer declares string as id in this SDK.
                    NSString *s = (NSString *)src.string;
                    if (s.length > 0 && !src.hidden) {
                        r.text = s;
                        r.frame = src.frame;
                        r.fontSize = src.fontSize;
                        CGColorRef c = src.foregroundColor;
                        const size_t nc = c ? CGColorGetNumberOfComponents(c) : 0;
                        const CGFloat *cc = c ? CGColorGetComponents(c) : NULL;
                        r.col[0] = 1.0; r.col[1] = 0.0; r.col[2] = 0.0; r.col[3] = 1.0;
                        if (nc >= 3 && cc) {
                            r.col[0] = cc[0]; r.col[1] = cc[1]; r.col[2] = cc[2];
                            r.col[3] = (nc >= 4) ? cc[nc - 1] : 1.0;
                        }
                    }
                }
            }
            pthread_mutex_lock(&g_sbTextHandoff);
            g_sbTextReq[g_sbTextSeq & 1] = r;    // retains the string
            __sync_synchronize();
            g_sbTextSeq++;
            pthread_mutex_unlock(&g_sbTextHandoff);

            NSString *prev = g_sbTextStaged;
            BOOL differs = (r.text == nil || prev == nil)
                         ? (r.text != prev)
                         : ![r.text isEqualToString:prev];
            if (textChanged || differs) {
                g_sbTextStaged = r.text;
                const uint64_t tSig = now_us();
                if (g_sbTextWake && (textChanged || tSig >= g_sbNextSignalUS)) {
                    g_sbNextSignalUS = tSig + SB_TEXT_SIGNAL_MIN_US;
                    dispatch_semaphore_signal(g_sbTextWake);
                }
            }
        }
    }


    g_sbSummaryAttempts++;

    uint64_t t = now_us();
    static int s_remoteBusy = 0;
#if SB_IOSURFACE_RENDER
    if (g_iosReady) {
        sb_ios_enqueue_view_snapshot(espView, tGate);
        return;
    }
#endif

    if (t < g_sbNextPublishUS) {
        g_sbSummarySkips++;
        return;
    }
    static NSMutableData *ops = nil;
    if (!ops) ops = [NSMutableData dataWithCapacity:8192];

    // "Nothing to draw" is not "the overlay is dead". Turning a pref off, or
    // having no player on screen, both send an empty geometry: mergePaths
    // reports NO and the frame is dropped right here, before the publish body,
    // so g_sbLastPublishUS stops moving. The recovery clock at the top of this
    // function reads that stamp as a dead overlay, waits out three seconds and
    // then spends the next five drawing nothing at all, which is the toggle lag
    // that was reported: switch FOV off, switch it back on inside that window,
    // and nothing appears until the backoff expires.
    //
    // The frames are still arriving, so the transport is provably alive. Say so
    // by pushing the stamp forward. It is the same stamp the publish body
    // updates when it finishes, so no new state is introduced here.
    //
    // g_sbLastPublishUS is monotonic and both writers run on the game main
    // queue, so the one written here can never be older than the one the
    // publish body writes and the clock cannot move backwards.
    //
    // g_sbRearmBackoffUS is deliberately NOT reset on this path. An empty screen
    // is not a failure, so it must not earn a shorter retry either. It goes
    // back to 5s on the first publish that completes, which is inside
    // drawn>0, and that is where it belongs.
    g_sbLastPublishUS = tGate;
    // The merge is serialised on the caller's thread, which is the game's frame
    // timer. It is timed separately because it is the only part of the publish
    // that can stall the game itself; the remote work below runs on a global
    // queue. mergeUS is carried into the async block so [SB-PUSH2] can report
    // it per publish and the wasted merges can be counted.
    const uint64_t tMerge0 = now_us();
    CGPathRef textPath = sb_text_glyph_path_for_frame(espView);
    const BOOL haveFrame = mergePaths(espView, textPath, ops);
    const uint64_t mergeUS = now_us() - tMerge0;
    if (!haveFrame) {
        g_sbSummarySkips++;
        return;
    }

    if (__sync_lock_test_and_set(&s_remoteBusy, 1)) {
        // How long one publish holds the flag, and how often a frame arrives
        // while it is still held. The interval gate lets frames through
        // non-blockingly, so a drop here is not a wait, it is a collision with
        // the publish still in flight. With a frame cost of 10ms and a frame
        // period of 16.6ms the flag should be free again in time, and a
        // bdrops that climbs says it is not.
        g_sbBusyDrops++;
        g_sbWinMergeWasteUS += mergeUS;
        g_sbSummarySkips++;
        return;
    }
    const uint64_t tAcquire = now_us();

    g_sbNextPublishUS = t + SB_MIN_PUBLISH_INTERVAL_US;
    // The copy is also on the caller's thread. NSMutableData copy is a full
    // memcpy of the serialised frame, and it is the last main-thread cost before
    // the publish moves to the global queue.
    const uint64_t tCopy0 = now_us();
    NSData *frameBytes = [ops copy];
    const uint64_t copyUS = now_us() - tCopy0;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t tPubStart = now_us();
        // Time between handing the frame to the queue and this block actually
        // running. A large value means the global queue is saturated, which is
        // a different cause from a slow publish and has a different fix.
        const uint64_t dispUS = tPubStart - tAcquire;
        // The transport for the whole publish, and for the text thread when it
        // gets a turn. @finally rather than a pair of unlocks on the error paths,
        // because this body has several returns and a lock left held on any of
        // them would freeze the text thread permanently.
        bool gotLock = false;
    for (int i = 0; i < 16; i++) {
        if (pthread_mutex_trylock(&g_sbIoLock) == 0) {
            gotLock = true;
            break;
        }
        usleep(50000);
    }
    if (!gotLock) {
        NSLog(@"[SBOverlay] teardown skipped: g_sbIoLock busy during app exit");
        sb_forget_local_paint_state();
        __sync_lock_release(&s_remoteBusy);
        return;
    }
        // Time spent waiting behind the text thread or another publish. This is
        // inside the publish cost but is not remote-call cost.
        const uint64_t lockUS = now_us() - tPubStart;
        @try {
            if (!remote_call_has_local_state() || !remote_call_current_success()) return;
            if (!r_is_objc_ptr(g_sbShape)) return;

            const uint64_t tSetup0 = now_us();
            // Which operation poisons the session. g_RC_success is cleared by
            // every failed remote operation, and init_remote_call reporting
            // success does not mean the session works: the device log shows
            // "session re-initialised" immediately followed by ok=0 three
            // seconds later, so something in the first publish after a re-init
            // fails. persistentPath and ptsBuffer are the only remote work a
            // publish does before drawing, so they are probed either side of the
            // flag. Sampled only when something is actually wrong, to keep this
            // off the hot path.
            const int okBefore = remote_call_current_success() ? 1 : 0;
            uint64_t rp = persistentPath();
            const int okAfterPath = remote_call_current_success() ? 1 : 0;
            uint64_t ptsBuf = ptsBuffer();
            // The counter's path, in the target. Separate from the geometry's
            // because a CAShapeLayer has one fill colour and the digits are filled
            // while the boxes are stroked; sharing a path would make the digits
            // outlines or the boxes solid, and neither is wanted.
            uint64_t rpT = r_is_objc_ptr(g_sbTextShape) ? sb_text_path() : 0;
            // The two filled name paths. They cannot go into rp, which is stroked,
            // and they cannot go into rpT, which is red, so each needs its own.
            // Each is replaced at its own marker and the one it replaced is
            // released there, so exactly one of each is alive at a time.
            uint64_t rpNameBg = 0;
            uint64_t rpNameText = 0;
            const int okAfterBuf = remote_call_current_success() ? 1 : 0;
            // Everything from the first path lookup to here is transport setup:
            // persistentPath, ptsBuffer, the counter's path and the two name
            // paths. It is separate from the decode loop because a slow setup
            // means the path objects are expensive to reach, not that there are
            // too many subpaths.
            const uint64_t setupUS = now_us() - tSetup0;
            if (!okBefore || !rp || !ptsBuf || !okAfterBuf || !okAfterPath) {
                static uint64_t s_probeUS = 0;
                uint64_t tP = now_us();
                if (tP > s_probeUS) {
                    s_probeUS = tP + 2000000ULL;   // 2s
                    NSLog(@"[PUSH-PROBE] before=%d path=0x%llx afterPath=%d "
                          @"buf=0x%llx afterBuf=%d",
                          okBefore, (unsigned long long)rp, okAfterPath,
                          (unsigned long long)ptsBuf, okAfterBuf);
                }
            }
            if (!rp || !ptsBuf || !remote_call_current_success()) {
                // One failure is not a dead session. persistentPath() and
                // ptsBuffer() each make remote calls, and those are occasionally
                // flaky, so giving up here is what turned a hiccup into a
                // permanently frozen overlay. Three in a row is treated as real.
                if (remote_call_has_local_state() && !remote_call_current_success()) {
                    if (++g_sbConsecFail < 3) {
                        g_sbSummarySkips++;
                        return;   // keep the session, drop this frame
                    }
                    NSLog(@"[PUSH-DEAD] RemoteCall failed %d times in a row — overlay down, will rebuild",
                          g_sbConsecFail);
                    sb_reset_broken_session_locked(2000000ULL);
                }
                return;
            }
            g_sbConsecFail = 0;

            const uint64_t tDecode0 = now_us();
            size_t len = frameBytes.length;
            const uint8_t *b = (const uint8_t *)frameBytes.bytes;

            // Every CoreGraphics call below crosses the process boundary into
            // SpringBoard, so a frame costs (number of calls) x (cost of one
            // remote call). The previous loop spent 2 calls per subpath over 137
            // subpaths and measured 387 calls per publish, which is 0.05 fps on
            // screen: one repaint every 21 seconds, which is the "ESP does not
            // move" symptom.
            //
            // The batchable primitive is CGPathAddRects, which appends N
            // rectangles as N independent subpaths in a single call. It is the
            // only one that exists: CGContextStrokeLines and CGContextStrokeRects
            // are absent from CoreGraphics.tbd on iOS 17.5, not even privately,
            // so there is no way to stroke N disjoint segments in one call.
            //
            // Rule: anything geometrically a rectangle is batched. Boxes,
            // snaplines and HP bars are all rectangles and together they are
            // nearly the whole frame. Skeleton limbs are the one shape that
            // cannot be batched, so they are counted and dropped unless
            // SB_DRAW_BONES is set; keeping them would put the frame back at
            // 150+ calls, and the user has accepted losing them.
            uint32_t subpaths = 0;
            uint32_t rectCount = 0;
            uint32_t limbCount = 0;
            uint64_t calls = 0;
            uint32_t drawn = 0;

            // CGPathClear does not exist. It is absent from CoreGraphics.tbd on
            // iOS 17.5, and so is CGPathReset, so there is no way to empty a
            // CGMutablePathRef in place. Every dlsym for CGPathClear therefore
            // failed, and because a failed remote operation clears
            // g_RC_success, that one nonexistent symbol poisoned the session on
            // the very first publish of every session. That is what
            // [PUSH-DLSYM] CGPathClear broke the session was reporting, and it
            // is why the overlay painted once and then stayed frozen.
            //
            // Replace it the only way CoreGraphics allows: build a new path and
            // release the old one. sb_invoke_cached_main_raw writes
            // persistentPath() into the argument buffer on every present, so
            // the path is not baked into the cached invocation and a fresh one
            // per frame is correct.
            //
            // But the old path must not be released in the same breath. The
            // present is asynchronous: performSelectorOnMainThread is called
            // with no boolean, so waitUntilDone is NO and SpringBoard's main
            // thread runs setPath: on a later turn of its run loop, at least one
            // frame behind this thread. Releasing here freed the path out from
            // under that queued call. retainArguments does not save it either,
            // because that is only called once when the invocation is built; the
            // argument is overwritten with setArgument:atIndex: every frame and
            // the new value is never retained.
            //
            // The symptom was one snapline becoming two while the camera stood
            // still, and collapsing to one as soon as it moved. The device log
            // rules out a duplicate in the data: one player measures pts2=14,
            // which is thirteen bone segments plus exactly one snapline, so a
            // second line is not in the stream. A parked camera produces frames
            // that are byte identical, they queue faster than the main thread
            // drains them, and the stale path is what the layer still holds.
            // Moving the camera changes every frame, the queue drains, and the
            // count is right again.
            //
            // So the path is kept alive for SB_PATH_HOLD_FRAMES frames. At the
            // 8000us publish interval that is about 130ms, far longer than a
            // main thread turn.
            uint64_t freshPath = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
            calls++;
            if (!freshPath) {
                NSLog(@"[PUSH-PATH] CGPathCreateMutable returned 0 — skipping frame");
                return;
            }
            // Retire the path that fell out of the hold window, not the one the
            // previous present used.
            if (g_sbPathRing[g_sbPathRingAt]) {
                dlsym_remote_void("CGPathRelease", g_sbPathRing[g_sbPathRingAt], 0,0,0,0,0,0,0);
                g_sbPathRing[g_sbPathRingAt] = 0;
            }
            g_sbPathRing[g_sbPathRingAt] = freshPath;
            g_sbPathRingAt = (g_sbPathRingAt + 1) % SB_PATH_HOLD_FRAMES;
            rp = freshPath;
            g_sbPersistentPath = freshPath;

            // Scratch for the rectangle batch. ptsBuffer() holds 1024 doubles,
            // so 128 rectangles (4 doubles each) is a safe chunk; larger frames
            // are flushed in several CGPathAddRects calls rather than overrun it.
            double rectBuf[512];
            int rectDoubles = 0;
            // A subpath far larger than any real shape means the stream handed
            // us points belonging to more than one shape, which is what draws a
            // line across the screen. Recorded rather than assumed.
            int maxPts = 0;
            int nBig = 0;
            // Shape census. limb=47 against rect=9 does not say what those 47
            // are, and guessing is what produced three wrong fixes today. A
            // subpath is classified by its point count alone, so counting the
            // counts names every category without changing any drawing.
            int c2 = 0, c3 = 0, c4 = 0, c5to8 = 0, c9to32 = 0, c33p = 0;
            // First rectangle exactly as it is written into the remote buffer,
            // so it can be compared against the app side scr= for the same
            // player. If the two disagree the fault is in the hand-off; if they
            // agree, the fault is in the geometry upstream of the hand-off.
            double firstRect[4] = {0, 0, 0, 0};
            int haveFirstRect = 0;

            size_t i = 0;
            int curLayer = -1;
            // Where this run's points go. The counter is layer 16, it is filled,
            // and the geometry is stroked, and one CAShapeLayer has one fill
            // colour, so the two cannot share a path. Switching on the layer
            // marker is a compare per run; a second decode loop would be the
            // shape of code that has broken here before.
            uint64_t dstPath = rp;
            int dstLayer = -1;
            // The layer the points currently in run[] actually belong to.
            //
            // curLayer is not good enough for that. A marker used to overwrite
            // curLayer before the run it had interrupted was drawn, so a check
            // reading curLayer at the drawing site saw 16 for the FOV's points and
            // passed them through. runLayer is set when a subpath starts and is
            // never touched by a marker, so it is the honest answer and it makes
            // the backstop below reachable instead of decorative.
            int runLayer = -1;
            // The counter's path is replaced, and the replacement happens at the
            // first layer 16 marker of this publish, which is the moment the
            // content is known to differ from whatever the target is holding.
            //
            // It used to happen here instead, unconditionally, before the decode
            // loop. That is where a large part of the lag came from and it is worth
            // being exact about why. sb_text_path() caches, but this block set
            // g_sbTextPath to zero every time, so the cache could never hit and the
            // cache's own create ran as well: one path allocated and immediately
            // released, on every publish, whether or not the counter was on. Two
            // crossings wasted 60 times a second for a feature that was switched
            // off.
            //
            // It was also the reason the comment above this block claimed a thread
            // safety property it did not have. Replacing the path on the thread
            // that draws into it is the part that matters and it is preserved: no
            // flag crosses between threads, so a rebuild cannot be lost and digits
            // cannot be drawn over digits.
            int textPathReady = 0;
            int nameBgReady = 0;
            int nameTextReady = 0;
            uint32_t dstCount = 0;                 // runs sent to the text path
            uint32_t tCount = 0;                   // and their shapes
            uint8_t  tPts[64];
            uint32_t tPtsN[64];
            uint32_t nTrunc = 0;     // subpaths cut at the point cap
            // Per-publish breakdown for [SB-PUSH2]. nameSub/nameCalls are the
            // two name layers only; rectCalls is the number of CGPathAddRects
            // batches, not the number of rectangles inside them.
            uint32_t nameSub = 0;
            uint32_t nameCalls = 0;
            uint32_t rectCalls = 0;
            // Calls spent on optional polylines only. Name glyphs and rectangles
            // do not count: a name subpath that is dropped is a missing name, and
            // a rectangle joins the CGPathAddRects batch at the end of the
            // publish. The ceiling exists to shed snaplines and limbs, not the
            // two things the ESP is actually read for.
            int optionalCalls = 0;
            while (i < len) {
                // 2048 doubles is 1024 points per subpath. The largest shape in
                // this overlay is the FOV ring at 73 straight points; a head
                // ellipse is 49 after the curve chords. The previous cap of 512
                // points was cut in half mid figure in an earlier attempt and
                // that is what left the overlay swallowing touches, so the head
                // room is deliberate and nTrunc reports if it is ever used.
                double run[2048];
                int rn = 0;
                while (i < len) {
                    uint8_t op = b[i++];
                    if (op == 4) {                 // layer marker, no coordinates
                        // A marker arriving while run[] still holds the previous
                        // layer's points must not be acted on yet.
                        //
                        // This is why the FOV ring turned into a solid disc of the
                        // counter's colour. The handler used to switch dstPath and
                        // then continue, leaving the pending run in run[] while its
                        // destination had already been repointed. The run is drawn
                        // further down with whatever dstPath holds at that moment, so
                        // the last subpath of every layer was drawn into the NEXT
                        // layer's path. Layers 0 to 15 all share rp, so the mistake
                        // was invisible right up until the transition into layer 16,
                        // which is the counter's: the FOV is layer 14, the aim assist
                        // layer 15 is empty and emits no marker at all, so the ring's
                        // 73 points were the ones that landed in rpT and got filled.
                        //
                        // The backstop below could not catch it, and it is worth being
                        // clear about why rather than pretending it was close. It
                        // tested curLayer, and curLayer had already been overwritten
                        // to 16 by the line above. The corruption happened at the
                        // marker, so a check placed at the run cannot see it.
                        //
                        // The log said L16/87 on every line and agreed with itself,
                        // because the tally opens a bucket per distinct layer and the
                        // FOV's 73 were counted under the overwritten curLayer: 73
                        // plus 14 is 87. It was measuring the corruption, not
                        // contradicting it. The blue fill is what settled it.
                        //
                        // So: push the marker back and let the next outer pass consume
                        // it with rn == 0, exactly as the op == 1 branch below does
                        // for a moveTo. Only the one op byte has been consumed here.
                        if (rn > 0) { i -= 1; break; }
                        if (i >= len) { i = len; break; }
                        curLayer = b[i++];
                        if (curLayer != dstLayer) {
                            // Replace the counter's path here, at the first layer
                            // 16 marker, rather than unconditionally at the top of
                            // the publish.
                            //
                            // That unconditional version was most of the lag. It ran
                            // two remote calls on every publish whether or not the
                            // counter was on, and worse it defeated sb_text_path's
                            // own cache by zeroing g_sbTextPath first, so the cache
                            // allocated a path that was then immediately released.
                            // Sixty times a second, for a feature that was off.
                            //
                            // This is still the right thread: it is the one about to
                            // draw into the path, so no flag crosses between threads
                            // and digits cannot be drawn over digits.
                            if (curLayer == SB_TEXT_LAYER_INDEX && !textPathReady) {
                                textPathReady = 1;
                                if (r_is_objc_ptr(rpT)) {
                                    if (r_is_objc_ptr(g_sbTextPath)) {
                                        dlsym_remote_void("CGPathRelease", g_sbTextPath, 0,0,0,0,0,0,0);
                                        calls += 1;
                                    }
                                    g_sbTextPath = 0;
                                    rpT = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
                                    calls += 1;
                                    if (!r_is_objc_ptr(rpT)) {
                                        g_sbTextPath = 0;
                                    }
                                }
                            }
                            // The two name layers, same shape as the counter's.
                            // The plate and the glyphs each need their own filled
                            // path: neither can go into rp, which is stroked, and
                            // neither can go into rpT, which is red.
                            if (curLayer == SB_NAME_BG_INDEX && !nameBgReady) {
                                nameBgReady = 1;
                                if (r_is_objc_ptr(g_sbNameBgShape)) {
                                    if (r_is_objc_ptr(g_sbNameBgPath)) {
                                        dlsym_remote_void("CGPathRelease", g_sbNameBgPath, 0,0,0,0,0,0,0);
                                        calls += 1;
                                    }
                                    g_sbNameBgPath = 0;
                                    rpNameBg = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
                                    calls += 1;
                                    if (!r_is_objc_ptr(rpNameBg)) g_sbNameBgPath = 0;
                                }
                            }
                            if (curLayer == SB_NAME_TEXT_INDEX && !nameTextReady) {
                                nameTextReady = 1;
                                if (r_is_objc_ptr(g_sbNameTextShape)) {
                                    if (r_is_objc_ptr(g_sbNameTextPath)) {
                                        dlsym_remote_void("CGPathRelease", g_sbNameTextPath, 0,0,0,0,0,0,0);
                                        calls += 1;
                                    }
                                    g_sbNameTextPath = 0;
                                    rpNameText = dlsym_remote("CGPathCreateMutable", 0,0,0,0,0,0,0,0);
                                    calls += 1;
                                    if (!r_is_objc_ptr(rpNameText)) g_sbNameTextPath = 0;
                                }
                            }
                            // The pending rectangle batch is flushed before the
                            // switch, or a batch begun on one layer would finish
                            // into the next one's path.
                            if (rectDoubles >= 4) {
                                uint64_t rectDst = sb_pts_reserve((size_t)rectDoubles * 8);
                                if (rectDst) {
                                    remote_write(rectDst, rectBuf, (size_t)rectDoubles * 8);
                                    dlsym_remote_void("CGPathAddRects", dstPath, 0, rectDst,
                                                     rectDoubles / 4, 0, 0,0,0);
                                }
                                calls++; drawn++;
                                rectCalls++;
                                rectDoubles = 0;
                            }
                            dstLayer = curLayer;
                            // Never fall back to rp for a layer that needs a
                            // fill. rp is stroked white at 0.75 and has no fill
                            // colour, so anything routed there comes out as an
                            // outline, and that is what the name was doing: wrong
                            // for the window between g_sbOverlayOn being set and
                            // these two layers existing, which is about 150ms of
                            // r_msg2_main calls with a 3ms settle each. The frames
                            // that landed in that window drew a white outline, and
                            // the first frame after it drew correctly, which read
                            // as a flicker at startup and after every rearm.
                            //
                            // A null destination is the right answer, not rp. The
                            // CoreGraphics calls below take it and draw nothing,
                            // so the name simply is not there for those frames and
                            // appears when the layer is ready. The same guard now
                            // covers the counter, which had it too.
                            dstPath = 0;
                            if (curLayer == SB_TEXT_LAYER_INDEX) {
                                if (r_is_objc_ptr(rpT)) dstPath = rpT;
                            } else if (curLayer == SB_NAME_BG_INDEX) {
                                if (r_is_objc_ptr(rpNameBg)) dstPath = rpNameBg;
                            } else if (curLayer == SB_NAME_TEXT_INDEX) {
                                if (r_is_objc_ptr(rpNameText)) dstPath = rpNameText;
                            } else {
                                dstPath = rp;
                            }
                            if (dstPath && dstPath == rpT && tCount < 64) {
                                // Which run went to the text path, so a wrong
                                // destination is readable off the device instead
                                // of guessed at. The FOV arriving here is a 73
                                // point run and would say so.
                                tPts[tCount] = (uint8_t)curLayer;
                                tPtsN[tCount] = 0;
                                tCount++;
                            }
                        }
                        continue;
                    }
                    if (i + 16 > len) { i = len; break; }
                    double x, y; memcpy(&x, b+i, 8); memcpy(&y, b+i+8, 8); i += 16;
                    if (op == 1) {
                        // Rewind the 17 bytes just consumed (1 op + 2 doubles).
                        // Breaking here without rewinding threw away the first
                        // point of every subpath after the first, so a rectangle
                        // arrived with 3 points instead of 4 and failed the
                        // rectangle test: the device log showed rect=0 against
                        // mergedSub=69, and the subpath count collapsed from 69
                        // to 13. The next outer pass needs to see this moveTo
                        // with rn==0 in order to start the new subpath.
                        if (rn > 0) { i -= 17; break; }
                        run[rn++] = x; run[rn++] = y;
                        runLayer = curLayer;        // a subpath begins here
                        continue;
                    }
                    if (rn >= 2046) { nTrunc++; i = len; break; }
                    run[rn++] = x; run[rn++] = y;
                }
                // Two doubles is a single point. It cannot be drawn, and the old
                // code spent 3 calls on it (a remote_write plus moveTo plus
                // addLines with count=1, which renders nothing).
                if (rn < 4) continue;
                subpaths++;
                // Names are never truncated. Every player's name is built into
                // the two name paths, so the call ceiling was dropping whole
                // names in a crowded match: the budget ran out on the first
                // players and every later name lost its glyphs. The ceiling now
                // counts optional polylines only, and rectangles never enter it.
                const int runIsName = (runLayer == SB_NAME_BG_INDEX ||
                                       runLayer == SB_NAME_TEXT_INDEX);
                if (runIsName) nameSub++;
                if (!runIsName && optionalCalls >= SB_MAX_CALLS) {
                    // Budget spent: keep the frame bounded instead of queuing
                    // hundreds of SpringBoard calls. nTrunc is in the census log.
                    nTrunc++;
                    continue;
                }

                const int np = rn / 2;
                // This backstop is only about a misrouted run, and it reads dstPath
                // as an identity against rpT. dstPath can now legitimately be 0,
                // for a layer that needs a fill whose path does not exist yet, and
                // with rpT also 0 the comparison below became 0 == 0 and turned
                // true: every name plate and every glyph run was then redirected
                // into rp, the stroked geometry path, which is exactly the
                // opposite of what the 0 was for. So the null test has to be
                // here too.
                //
                // Nothing is skipped when dstPath is 0. The CoreGraphics calls
                // below take a null path and draw nothing, which is the intended
                // outcome, and drawn still increments, so the present at the end
                // of the publish still runs. An earlier version of this used
                // continue, which swallowed every drawn++ on that path and left
                // the geometry layer holding the previous frame's path whenever a
                // frame had nothing else to draw. The empty outline appearing
                // where a plate should be, offset up and left, is that.
                if (dstPath && dstPath == rpT && runLayer != SB_TEXT_LAYER_INDEX) {
                    dstPath = rp;
                    dstLayer = runLayer;
                }
                if (dstPath == rpT) {
                    if (tCount == 0 || tPts[tCount - 1] != (uint8_t)runLayer) {
                        if (tCount < 64) { tPts[tCount] = (uint8_t)runLayer; tPtsN[tCount] = 0; tCount++; }
                    }
                    tPtsN[tCount - 1] += (uint32_t)np;
                }
                if (np > maxPts) maxPts = np;
                if (np > 8) nBig++;
                if (np == 2) c2++;
                else if (np == 3) c3++;
                else if (np == 4) c4++;
                else if (np <= 8) c5to8++;
                else if (np <= 32) c9to32++;
                else c33p++;
                int isRect = 0;
                double rx = 0, ry = 0, rw = 0, rh = 0;

                if (np == 4) {
                    // A rectangle is accepted when the four points are the four
                    // distinct corners of the bounding box.
                    //
                    // The previous test also required run[0] equal run[6], that
                    // is, the first and last point of the subpath to be the same
                    // point. CGPathAddRect does not emit that. It emits moveTo
                    // (x,y), lineTo (x+w,y), lineTo (x+w,y+h), lineTo (x,y+h) and
                    // then a closeSubpath element, and serFunc drops closeSubpath
                    // because it carries no point. So the last point is (x,y+h)
                    // and the check was false for every rectangle more than half
                    // a pixel tall.
                    //
                    // That silently did two things. The shape fell through to the
                    // generic polyline branch, where CGPathAddLines draws an open
                    // three segment path, so the left edge was never stroked and a
                    // box was not a box. And it missed the CGPathAddRects batch
                    // entirely, so every box and every health bar cost a remote
                    // call of its own instead of being batched.
                    double minX = run[0], maxX = run[0];
                    double minY = run[1], maxY = run[1];
                    for (int k = 1; k < 4; k++) {
                        double px = run[k*2], py = run[k*2+1];
                        if (px < minX) minX = px;
                        if (px > maxX) maxX = px;
                        if (py < minY) minY = py;
                        if (py > maxY) maxY = py;
                    }
                    const double w = maxX - minX, h = maxY - minY;
                    if (w > 0.5 && h > 0.5) {
                        int c00 = 0, c01 = 0, c11 = 0, c10 = 0;
                        for (int k = 0; k < 4; k++) {
                            const double px = run[k*2], py = run[k*2+1];
                            const int lo  = fabs(px - minX) <= 0.5;
                            const int hi  = fabs(px - maxX) <= 0.5;
                            const int loY = fabs(py - minY) <= 0.5;
                            const int hiY = fabs(py - maxY) <= 0.5;
                            if (lo && loY) c00++;
                            else if (hi && loY) c01++;
                            else if (hi && hiY) c11++;
                            else if (lo && hiY) c10++;
                        }
                        if (c00 == 1 && c01 == 1 && c11 == 1 && c10 == 1) {
                            isRect = 1;
                            rx = minX; ry = minY; rw = w; rh = h;
                        }
                    }
                } else if (np == 2) {
                    // A lone segment. It used to be flattened into a two pixel
                    // thick rectangle whenever it was axis aligned, on the
                    // theory that a snapline is a rectangle in disguise so it
                    // could join the CGPathAddRects batch. That theory is wrong
                    // in the space the decoder actually works in.
                    //
                    // serFunc rotates every point by ninety degrees, so in the
                    // decoder's coordinates the snapline runs from
                    // (landH - 45, landW/2) to (landH - boxY, centerX). Its
                    // vertical extent is centerX - landW/2, which goes to zero
                    // precisely when the target is at the horizontal centre of
                    // the screen. A player being looked at is at the centre. So
                    // the snapline for the player under the crosshair is the one
                    // that gets caught, because its dy drops below half a pixel
                    // and it is rebuilt as a wide flat bar instead of a line.
                    //
                    // The device log confirms it. One player measures pts2=14,
                    // which is thirteen bone segments plus one snapline, and
                    // limb=13, so the snapline is not being counted as a limb;
                    // limbCount only counts non axis aligned segments. The
                    // remaining one was converted, and rect=3 accounts for it as
                    // the box, the health bar, and the squashed snapline.
                    //
                    // It is also why the count changed with the camera. Off
                    // centre, dy is large, the segment is drawn as the slanted
                    // line it is, and the player shows one line. On centre it
                    // becomes a bar, and the player shows the bar plus the
                    // neighbouring line.
                    //
                    // Two point subpaths are never rectangles. They are now
                    // always drawn as segments. This costs one remote call per
                    // player per frame, which the rectangle batching from b2cf77e2
                    // more than pays for.
                    {
                        // Skeleton limb. It must be skipped explicitly: falling
                        // through to the generic polyline branch below would draw
                        // it anyway and cost one remote call each, which is
                        // exactly what SB_DRAW_BONES=0 is meant to avoid. That
                        // fall-through is why the device log reported
                        // calls=58 against limb=43, with 1+1+13 = 15 expected.
                        limbCount++;
                        // Only the snapline layers, now that the stream says
                        // which layer a subpath came from. Layers 6, 7 and 8 are
                        // snaplineLayer, snaplineBotLayer and
                        // snaplineKnockedLayer in kShapeKeys.
                        //
                        // Everything else in this bucket is a segment that is
                        // not a snapline, and drawing them is what put two lines
                        // on one player: the head diamond is drawn as segments
                        // too, so allowing the whole bucket brought the diamonds
                        // back alongside the snapline. It also cost two remote
                        // calls each and took the frame from 15 calls to 115.
                        if ((curLayer >= 6 && curLayer <= 8) || curLayer == 15) {
                            uint64_t segDst = sb_pts_reserve((size_t)rn * 8);
                            if (segDst) {
                                remote_write(segDst, run, (size_t)rn * 8);
                                dlsym_remote_void("CGPathAddLines", rp, 0, segDst, 2, 0,0,0,0);
                            }
                            calls++; drawn++; optionalCalls++;
                        }
#if SB_DRAW_BONES
                        else if (curLayer >= 3 && curLayer <= 5) {
                            uint64_t segDst = sb_pts_reserve((size_t)rn * 8);
                            if (segDst) {
                                remote_write(segDst, run, (size_t)rn * 8);
                                dlsym_remote_void("CGPathAddLines", rp, 0, segDst, 2, 0,0,0,0);
                            }
                            calls++; drawn++; optionalCalls++;
                        }
#endif
                    }
                }

                if (isRect) {
                    if (rectDoubles + 4 > (int)(sizeof(rectBuf)/sizeof(rectBuf[0]))) {
                        uint64_t rectDst2 = sb_pts_reserve((size_t)rectDoubles * 8);
                        if (rectDst2) {
                            remote_write(rectDst2, rectBuf, (size_t)rectDoubles * 8);
                            dlsym_remote_void("CGPathAddRects", dstPath, 0, rectDst2,
                                         rectDoubles / 4, 0, 0,0,0);
                        }
                        calls++; drawn++;
                        rectCalls++;
                        rectDoubles = 0;
                    }
                    rectBuf[rectDoubles++] = rx;
                    rectBuf[rectDoubles++] = ry;
                    rectBuf[rectDoubles++] = rw;
                    rectBuf[rectDoubles++] = rh;
                    if (!haveFirstRect) {
                        firstRect[0] = rx; firstRect[1] = ry;
                        firstRect[2] = rw; firstRect[3] = rh;
                        haveFirstRect = 1;
                    }
                    rectCount++;
                    continue;
                }

                // Everything else is one polyline in one call. CGPathAddLines
                // begins a new subpath at its first point, so separate calls
                // never join: that is what the old single-polyline version got
                // wrong and produced chords across the screen.
                uint64_t polyDst = sb_pts_reserve((size_t)rn * 8);
                if (polyDst) {
                    remote_write(polyDst, run, (size_t)rn * 8);
                    dlsym_remote_void("CGPathAddLines", dstPath, 0, polyDst, np, 0,0,0,0);
                }
                calls++; drawn++;
                if (!runIsName) optionalCalls++;
                else nameCalls++;
            }

            if (rectDoubles >= 4) {
                uint64_t rectDst3 = sb_pts_reserve((size_t)rectDoubles * 8);
                if (rectDst3) {
                    remote_write(rectDst3, rectBuf, (size_t)rectDoubles * 8);
                    dlsym_remote_void("CGPathAddRects", dstPath, 0, rectDst3, rectDoubles / 4, 0,0,0,0);
                }
                calls++; drawn++;
                rectCalls++;
            }
            // The decode loop is over. Everything below is setPath:/present, and
            // the two are reported separately because the loop scales with the
            // subpath count while setPath is a fixed handful of crossings.
            const uint64_t decodeUS = now_us() - tDecode0;
            const uint64_t tPresent0 = now_us();

            // The counter's path goes to its own layer. One call, and the main
            // thread fills a path instead of laying out a string, which is the
            // whole reason for the change: ms=391 to 822 for a two digit number
            // before, against 6 to 12 for an ordinary frame.
            //
            // Gated on textPathReady, which is only set when a layer 16 marker
            // actually arrived. This call is not one remote call, it is thirteen:
            // r_msg_main_raw builds an NSInvocation through methodSignatureFor-
            // Selector, invocationWithMethodSignature:, setTarget:, setSelector:,
            // malloc, setArgument:atIndex:, retainArguments, then performs it with
            // waitUntilDone set to YES, then frees and releases. Eight of those
            // inner calls are r_msg2, and every r_msg2 calls r_settle, which is
            // usleep(3000) as set in sb_open_session. That is thirteen crossings
            // and about 27ms of sleeping per publish, and because the perform
            // waits, the sleep is serial rather than overlapped with anything.
            //
            // Measured, not assumed: a publish took 55ms and one remote call took
            // 0.33ms, so the crossings cannot account for it. 9 x 3ms of sleep
            // plus 13 x 0.33ms of crossings plus about 24ms of the rest of the
            // publish closes the 55ms. Both setPath: calls on this layer now go
            // through the cached invocation instead, so the sleeping is gone and
            // r_msg2_main survives only as the fallback for a session where that
            // invocation could not be built.
            //
            // Without the gate it ran on every publish even with the counter off,
            // handing a fresh empty path to a filled layer sixty times a second,
            // which is a wasted main thread wakeup and a wasted redraw.
            // Turning the counter OFF, which the gate above made impossible.
            //
            // This is my bug, from d205b8bf4. Gating setPath: on textPathReady was
            // right: it stopped the ungated call from running when there was no
            // counter. But a CAShapeLayer keeps whatever path it was last handed
            // for the life of the session, and nothing else here clears it. No
            // setHidden, no removeFromSuperlayer, no setOpacity, and the old
            // sb_text_send slot path that did hide it is dead code whose only
            // caller has none. So with the pref off there is no layer 16 marker,
            // textPathReady stays 0, setPath: never runs, and the digits the user
            // just switched off stay on screen permanently. Turning it off did
            // nothing at all.
            //
            // The fix is the off edge, once. A CAShapeLayer has no clearPath, so
            // an empty path is handed over instead, which is what the ungated code
            // was doing sixty times a second. Once is enough: the layer then holds
            // an empty path and there is nothing to redraw, so every later publish
            // with the counter off costs nothing, which is the whole point of the
            // gate. This also covers the other way the marker goes missing, where
            // the app hides its own statusLayer, since both arrive here as the same
            // absence of a marker.
            // All three off edges hand over nil.
            //
            // setPath: nil is how a CAShapeLayer is cleared, and it is one
            // crossing with nothing left to own. The empty-path version was three
            // per layer — CGPathCreateMutable, setPath:, CGPathRelease — and it
            // ran at exactly the moment a switch is flipped, which is when the
            // publish already has the most work and the transport the least room.
            // SpringBoard has now died twice with SIGBUS at 0x401, this project's
            // own FAKE_LR, on the frame after a feature was switched off. A publish
            // that cleared three layers at once was doing nine extra crossings
            // there; it does one per layer now.
            if (!textPathReady && s_sbTextLive && r_is_objc_ptr(g_sbTextShape)) {
                s_sbTextLive = 0;
                if (!sb_invoke_text_cached_main_raw(0)) {
                    r_msg2_main(g_sbTextShape, "setPath:", 0, 0,0,0);
                }
                calls++;
                // The layer dropped its own reference when it took nil, so ours
                // goes without a crossing.
                g_sbTextPath = 0;
            }
            // The same off edge for the two name layers. Without it, turning the
            // name pref off leaves the last frame's plate and glyphs sitting on
            // screen for the rest of the session, because nothing else ever clears
            // a CAShapeLayer. One nil each, once, and only when a marker that used
            // to arrive has stopped.
            if (!nameBgReady && s_sbNameBgLive && r_is_objc_ptr(g_sbNameBgShape)) {
                s_sbNameBgLive = 0;
                if (!sb_invoke_name_cached(0, g_sbNameBgShape, 0)) {
                    r_msg2_main(g_sbNameBgShape, "setPath:", 0, 0,0,0);
                }
                calls++;
                g_sbNameBgPath = 0;
            }
            if (!nameTextReady && s_sbNameTextLive && r_is_objc_ptr(g_sbNameTextShape)) {
                s_sbNameTextLive = 0;
                if (!sb_invoke_name_cached(1, g_sbNameTextShape, 0)) {
                    r_msg2_main(g_sbNameTextShape, "setPath:", 0, 0,0,0);
                }
                calls++;
                g_sbNameTextPath = 0;
            }
            // The name plate and the name glyphs, handed over here rather than
            // beside the counter below.
            //
            // They were inside the counter's if (textPathReady ...), which is a
            // copy and paste mistake: the counter's own condition has nothing to
            // do with names. With SbCountText off, textPathReady stayed 0, the
            // whole block was skipped, and the plate and the glyphs were decoded
            // correctly and then never given to their layers. Switching the
            // counter off would have turned the names off with it.
            //
            // Four crossings, no sleep, same as the counter. The paths are handed
            // over and kept, so the marker block above releases the previous one
            // instead of leaking it.
            if (nameBgReady && r_is_objc_ptr(rpNameBg) && r_is_objc_ptr(g_sbNameBgShape)) {
                if (!sb_invoke_name_cached(0, g_sbNameBgShape, rpNameBg)) {
                    r_msg2_main(g_sbNameBgShape, "setPath:", rpNameBg, 0,0,0);
                }
                calls++;
                g_sbNameBgPath = rpNameBg;
                s_sbNameBgLive = 1;
            }
            if (nameTextReady && r_is_objc_ptr(rpNameText) && r_is_objc_ptr(g_sbNameTextShape)) {
                if (!sb_invoke_name_cached(1, g_sbNameTextShape, rpNameText)) {
                    r_msg2_main(g_sbNameTextShape, "setPath:", rpNameText, 0,0,0);
                }
                calls++;
                g_sbNameTextPath = rpNameText;
                s_sbNameTextLive = 1;
            }
            if (textPathReady && r_is_objc_ptr(rpT) && r_is_objc_ptr(g_sbTextShape)) {
                // Two crossings instead of thirteen, and none of them sleep.
                // This was the single largest cost in a publish: r_msg2_main
                // settles nine times here, nine times usleep(3000), which is
                // 27ms of the 55ms the whole publish took. It ran on every
                // frame and it was the counter doing it.
                if (!sb_invoke_text_cached_main_raw(rpT)) {
                    r_msg2_main(g_sbTextShape, "setPath:", rpT, 0,0,0);
                }
                calls++;
                g_sbTextPath = rpT;
                s_sbTextLive = 1;
                // What actually went on the text layer. The FOV ring came out as a
                // solid red disc, which is what a filled closed circle looks like,
                // so either a geometry run reached this path or the glyphs did. The
                // two numbers settle it without a guess: subpaths and points are
                // the count for a layer of one or two glyphs, and a FOV ring is 73
                // points on its own.
                {
                    static uint64_t s_txtLogUS = 0;
                    const uint64_t tL = now_us();
                    if (tL >= s_txtLogUS) {
                        s_txtLogUS = tL + 1000000ULL;
                        uint32_t tp = 0, tn = 0;
                        for (uint32_t k = 0; k < tCount; k++) {
                            if (tPts[k] == SB_TEXT_LAYER_INDEX) { tn++; tp += tPtsN[k]; }
                        }
                        // The layers, not just the total. A single glyph is 80 to
                        // 130 points once the curves are chorded, and the FOV ring
                        // is 73 on its own, so a total near 73 means a geometry run
                        // arrived here and a total of several hundred means more
                        // than one did. The layer numbers say which.
                        NSMutableString *ls = [NSMutableString string];
                        for (uint32_t k = 0; k < tCount; k++) {
                            [ls appendFormat:@"L%u/%u ",
                                  (unsigned)tPts[k], (unsigned)tPtsN[k]];
                        }
                        NSLog(@"[SB-TEXT] present text=%llx runs=%u points=%u [%@]",
                              (unsigned long long)rpT, tn, tp, ls);
                    }
                }
            }

            if (drawn > 0) {
                sb_invoke_cached_main_raw();
                // Present is everything after the decode loop: the off edges,
                // the setPath: hand-offs and this invoke. It does not scale with
                // the subpath count, so a large present against a small decode
                // means the layers, not the geometry, are the cost.
                const uint64_t presentUS = now_us() - tPresent0;
                const uint64_t pubUS = now_us() - tPubStart;

                g_sbSummaryUpdates++;
                g_sbLastPublishUS = now_us();
                g_sbRearmBackoffUS = 5000000ULL;   // healthy again, reset backoff
                g_sbLastSubpaths = subpaths;
                g_sbLastCalls = calls;
                // Window totals for [SB-PUSH2]. Every completed publish adds
                // here; the 1 Hz log divides by the number of publishes in the
                // window, so the line is an average and not one lucky frame.
                g_sbWinMergeUS += mergeUS;
                g_sbWinCopyUS += copyUS;
                g_sbWinDispUS += dispUS;
                g_sbWinLockUS += lockUS;
                g_sbWinSetupUS += setupUS;
                g_sbWinDecodeUS += decodeUS;
                g_sbWinPresentUS += presentUS;
                g_sbWinPubUS += pubUS;
                if (pubUS > g_sbWinPubMaxUS) g_sbWinPubMaxUS = pubUS;
                g_sbWinCalls += calls;
                g_sbWinNameCalls += nameCalls;
                g_sbWinNameSub += nameSub;
                g_sbWinRectCalls += rectCalls;
                g_sbWinOptionalCalls += optionalCalls;
                g_sbWinNTrunc += nTrunc;
                // [SB-PUSH] 1 Hz: what SpringBoard actually received this publish.
                // Compare p0/p1 against the app-side [PUSH] scr values. If app scr
                // moves but these do not, the hand-off is dropping frames; if both
                // move and the screen is still static, the CAShapeLayer is not
                // presenting the new path.
                {
                    static uint64_t s_sbLogUS = 0;
                    static uint64_t s_winStartUS = 0;
                    static uint64_t s_winUpd = 0, s_winDrops = 0, s_winHoldUS = 0;
                    static uint64_t s_winAtt = 0, s_winSkip = 0;
                    static uint64_t s_winMerge = 0, s_winMergeWaste = 0;
                    static uint64_t s_winCopy = 0;
                    static uint64_t s_winDisp = 0, s_winLock = 0, s_winSetup = 0;
                    static uint64_t s_winDecode = 0, s_winPresent = 0;
                    static uint64_t s_winPub = 0;
                    static uint64_t s_winCalls = 0, s_winNameCalls = 0;
                    static uint64_t s_winNameSub = 0, s_winRectCalls = 0;
                    static uint64_t s_winOptionalCalls = 0;
                    static uint64_t s_winNTrunc = 0;
                    uint64_t nowS = now_us();
                    if (nowS - s_winStartUS >= 1000000ULL) {
                        // One timer, and the window is measured rather than
                        // assumed. The previous version had two independent one
                        // second timers gating each other: this outer one for the
                        // log line, and an inner one for the rate sample. They were
                        // set microseconds apart and drifted apart, and whenever
                        // the inner one was late at the moment the outer fired the
                        // delta was simply not taken. The line then read ups=0 for
                        // a second or two at a time and, on the tick where it did
                        // sample, reported a count spanning two or more seconds
                        // while claiming to be a rate.
                        //
                        // That matters more than it looks: ups=0 from that
                        // sampler is indistinguishable from a frozen overlay, and
                        // the one thing a sampler like this must never be is
                        // ambiguous between "stalled" and "did not look".
                        //
                        // hz is now divided by the elapsed window, so it is a rate
                        // and not a count that happens to land near one second.
                        // holdavg is the mean stall per completed publish, which is
                        // the number to compare against the frame period: below
                        // 16.7ms and nothing is queueing, above it and every
                        // frame behind is arriving late.
                        uint64_t winUS = nowS - s_winStartUS;
                        double hz = (double)(g_sbSummaryUpdates - s_winUpd) * 1e6 / (double)winUS;
                        double bdropHz = (double)(g_sbBusyDrops - s_winDrops) * 1e6 / (double)winUS;
                        uint64_t updWin = g_sbSummaryUpdates - s_winUpd;
                        uint64_t holdSumMS = (g_sbHoldUS - s_winHoldUS) / 1000ULL;
                        uint64_t holdAvgMS = updWin ? holdSumMS / updWin : 0;
                        // Window deltas for [SB-PUSH2]. Snapshot, subtract, then
                        // remember the totals; the counters are monotonic so a
                        // missed log tick cannot make a negative rate.
                        const uint64_t dMerge      = g_sbWinMergeUS - s_winMerge;
                        const uint64_t dCopy       = g_sbWinCopyUS - s_winCopy;
                        const uint64_t dMergeWaste = g_sbWinMergeWasteUS - s_winMergeWaste;
                        const uint64_t dDisp       = g_sbWinDispUS - s_winDisp;
                        const uint64_t dLock       = g_sbWinLockUS - s_winLock;
                        const uint64_t dSetup      = g_sbWinSetupUS - s_winSetup;
                        const uint64_t dDecode     = g_sbWinDecodeUS - s_winDecode;
                        const uint64_t dPresent    = g_sbWinPresentUS - s_winPresent;
                        const uint64_t dPub        = g_sbWinPubUS - s_winPub;
                        const uint64_t dCalls      = g_sbWinCalls - s_winCalls;
                        const uint64_t dNameCalls  = g_sbWinNameCalls - s_winNameCalls;
                        const uint64_t dNameSub    = g_sbWinNameSub - s_winNameSub;
                        const uint64_t dRectCalls  = g_sbWinRectCalls - s_winRectCalls;
                        const uint64_t dOptionalCalls = g_sbWinOptionalCalls - s_winOptionalCalls;
                        const uint64_t dNTrunc     = g_sbWinNTrunc - s_winNTrunc;
                        const uint64_t attWin      = g_sbSummaryAttempts - s_winAtt;
                        const uint64_t skipWin     = g_sbSummarySkips - s_winSkip;
                        s_winStartUS = nowS;
                        s_winUpd = g_sbSummaryUpdates;
                        s_winDrops = g_sbBusyDrops;
                        s_winHoldUS = g_sbHoldUS;
                        s_winAtt = g_sbSummaryAttempts;
                        s_winSkip = g_sbSummarySkips;
                        s_winMerge = g_sbWinMergeUS;
                        s_winCopy = g_sbWinCopyUS;
                        s_winMergeWaste = g_sbWinMergeWasteUS;
                        s_winDisp = g_sbWinDispUS;
                        s_winLock = g_sbWinLockUS;
                        s_winSetup = g_sbWinSetupUS;
                        s_winDecode = g_sbWinDecodeUS;
                        s_winPresent = g_sbWinPresentUS;
                        s_winPub = g_sbWinPubUS;
                        s_winCalls = g_sbWinCalls;
                        s_winNameCalls = g_sbWinNameCalls;
                        s_winNameSub = g_sbWinNameSub;
                        s_winRectCalls = g_sbWinRectCalls;
                        s_winOptionalCalls = g_sbWinOptionalCalls;
                        s_winNTrunc = g_sbWinNTrunc;
                        s_sbLogUS = nowS + 1000000ULL;
                        // ms = wall time of one whole publish. Divided by calls it
                        // gives the per-remote-call cost, which is the number that
                        // decides the drawing design:
                        //   ~4 ms/call  -> a remote call is the bottleneck, the
                        //                   subpath count must fall to ~15.
                        //   ~0.05 ms    -> calls are cheap, keep every subpath and
                        //                   only fix the geometry.
                        // Until this is measured, both are guesses.
                        uint64_t pubMS = (now_us() - tPubStart) / 1000ULL;
                        // attHz and skipHz are the gate picture around hz: a
                        // timer firing at 60 with hz=30 and attHz=60 means every
                        // other attempt is dropped, while hz=30 attHz=30 means
                        // the frame loop itself is only running at 30.
                        const double attHz  = (double)attWin * 1e6 / (double)winUS;
                        const double skipHz = (double)skipWin * 1e6 / (double)winUS;
                        NSLog(@"[SB-PUSH] hz=%.1f attHz=%.1f skipHz=%.1f bdropsHz=%.1f "
                              @"win=%llums calls=%llu "
                              @"ms=%llu holdavg=%llums holdsum=%llums ups=%llu "
                              @"att=%llu skip=%llu argmiss=%llu "
                              @"sub=%u rect=%u limb=%u mergedSub=%u trunc=%u "
                              @"pts2=%d pts3=%d pts4=%d pts58=%d pts932=%d pts33=%d "
                              @"maxPts=%d nBig=%d",
                              hz, attHz, skipHz, bdropHz,
                              (unsigned long long)(winUS / 1000ULL),
                              (unsigned long long)g_sbLastCalls,
                              (unsigned long long)pubMS,
                              (unsigned long long)holdAvgMS,
                              (unsigned long long)holdSumMS,
                              (unsigned long long)updWin,
                              (unsigned long long)g_sbSummaryAttempts,
                              (unsigned long long)g_sbSummarySkips,
                              (unsigned long long)g_sbPathArgMisses,
                              g_sbLastSubpaths, rectCount, limbCount,
                              g_sbSubpathCount, nTrunc,
                              c2, c3, c4, c5to8, c9to32, c33p,
                              maxPts, nBig);
                        // [SB-PUSH2] breaks the publish into the phases that can
                        // each be the bottleneck. Read it like this:
                        //   pubavg > 16.7ms      -> cannot hold 60 Hz, whatever
                        //                           the phases say.
                        //   merge large          -> the game's main thread is
                        //                           paying for CGPathApply; the
                        //                           overlay cannot fix this by
                        //                           dropping remote calls.
                        //   mergewaste large     -> merges are being thrown
                        //                           away because a publish was
                        //                           still in flight.
                        //   disp/lock large      -> the publish thread is not
                        //                           starting on time, or the text
                        //                           thread holds the transport.
                        //   decode large         -> subpath count is the cost;
                        //                           us/call says whether one
                        //                           crossing is expensive.
                        //   present large        -> setPath:/layer work, not
                        //                           geometry.
                        const double n = updWin ? (double)updWin : 1.0;
                        const uint64_t dDecodeCalls = dNameCalls + dOptionalCalls + dRectCalls;
                        g_sbPerfSnap.iosReady  = 0;
                        g_sbPerfSnap.hz        = hz;
                        g_sbPerfSnap.bdropHz   = bdropHz;
                        g_sbPerfSnap.renderMS  = (double)dMerge / n / 1000.0;
                        g_sbPerfSnap.writeMS   = (double)dDecode / n / 1000.0;
                        g_sbPerfSnap.presentMS = (double)dPresent / n / 1000.0;
                        g_sbPerfSnap.lockMS    = (double)dLock / n / 1000.0;
                        g_sbPerfSnap.pubMS     = (double)dPub / n / 1000.0;
                        g_sbPerfSnap.dirtyKB   = (uint32_t)(g_sbLastPathBytes / 1024);
                        g_sbPerfSnap.subCount  = g_sbLastSubpaths;
                        NSLog(@"[SB-PUSH2] n=%llu pubavg=%.2fms pubmax=%.2fms "
                              @"merge=%.2fms copy=%.2fms mergewaste=%.1fms/s disp=%.2fms "
                              @"lock=%.2fms setup=%.2fms decode=%.2fms present=%.2fms "
                              @"us/call=%.3f calls=%.1f decalls=%.1f namecalls=%.1f "
                              @"namesub=%.1f rectcalls=%.1f trunc=%.1f",
                              (unsigned long long)updWin,
                              (double)dPub / n / 1000.0,
                              (double)g_sbWinPubMaxUS / 1000.0,
                              (double)dMerge / n / 1000.0,
                              (double)dCopy / n / 1000.0,
                              (double)dMergeWaste * 1000.0 / (double)winUS,
                              (double)dDisp / n / 1000.0,
                              (double)dLock / n / 1000.0,
                              (double)dSetup / n / 1000.0,
                              (double)dDecode / n / 1000.0,
                              (double)dPresent / n / 1000.0,
                              (double)dDecode / (double)(dDecodeCalls ? dDecodeCalls : 1),
                              (double)dCalls / n,
                              (double)dDecodeCalls / n,
                              (double)dNameCalls / n,
                              (double)dNameSub / n,
                              (double)dRectCalls / n,
                              (double)dNTrunc / n);
                        g_sbWinPubMaxUS = 0;
                    }
                }
                // The old "[SBOverlay] 15fps" line is gone. It fired every 64
                // publishes, so it was not a rate at all: at fifty publishes a
                // second it printed roughly every 1.3s, and at four a second it
                // printed once every 16s. A perf line that goes quiet as the
                // thing gets slower is worse than no line, because silence reads
                // as "no news" when it actually means "four frames a second".
                // [SB-PUSH] above is the rate and it is on a wall clock.
            }
        } @finally {
            // The transport goes back before the busy flag, so the text thread
            // can take it the instant this publish is done with it. The order
            // matters: releasing the other way round would let a text tick start
            // while this publish was still unwinding, and the two would
            // interleave inside the transport.
            pthread_mutex_unlock(&g_sbIoLock);
            // hold = how long the busy flag was held, which is the delay a
            // frame arriving right now would have to wait.
            g_sbHoldUS += now_us() - tAcquire;
            __sync_lock_release(&s_remoteBusy);
        }
    });
}

void SBoardOverlaySetStatus(const char *utf8) { (void)utf8; }

// Plain read, no lock. g_sbOverlayOn is a single byte written under g_sbLock
// and read here once a second from the app's status card; a torn read of one
// byte is not possible on arm64, and taking the lock from the UI thread would
// put the status poll behind a build that can take milliseconds.
int SBoardOverlayIsOn(void) { return g_sbOverlayOn ? 1 : 0; }

// Has a frame actually been drawn, as opposed to a window existing.
//
// g_sbLastPublishUS is stamped only where a publish completes, and the same file
// already reads it as the difference between "has drawn before" and never:
// the [PUSH-HB] line prints since=-1 when it is zero, and the recovery branch
// below it treats non-zero as "has published at least once". So this is that
// same question with an answer instead of a log line.
//
// Both halves are needed. The overlay can be up while every publish is still
// being skipped, and the timestamp survives a session that has since gone away,
// so g_sbOverlayOn is what makes the answer mean "right now" rather than
// "once".
int SBoardOverlayHasPublishedFrame(void) {
    return (g_sbOverlayOn && g_sbLastPublishUS != 0) ? 1 : 0;
}

// Clear the two filled name layers, once, from outside a publish.
//
// The publish already has this as its off edge, and that is where it belongs —
// but the off edge only runs if a publish runs. A match ending makes the ESP go
// silent rather than empty: mergePaths returns NO and SBRemotePushESPFrame drops
// the frame before the publish body, so nothing reaches SpringBoard and the
// layers keep the last paths they were handed. Reported as the dark plate staying
// on screen after the match, with no name on it.
//
// Same work as the off edges, and the same live flags cleared so a later publish
// that does bring names re-arms them instead of thinking they are still up.
void SBClearESPNameLayers(void) {
    pthread_mutex_lock(&g_sbLock);
    const int on = g_sbOverlayOn ? 1 : 0;
    pthread_mutex_unlock(&g_sbLock);
    if (!on) return;
    if (!remote_call_has_local_state() || !remote_call_current_success()) return;

    // The transport, same as a publish: one session, one queue, one set of
    // argument buffers.
    bool gotLock = false;
    for (int i = 0; i < 16; i++) {
        if (pthread_mutex_trylock(&g_sbIoLock) == 0) {
            gotLock = true;
            break;
        }
        usleep(50000);
    }
    if (!gotLock) {
        NSLog(@"[SBOverlay] teardown skipped: g_sbIoLock busy during app exit");
        sb_forget_local_paint_state();
        return;
    }
    // Same nil hand-over as the publish's off edges, one crossing per layer.
    @try {
#if SB_IOSURFACE_RENDER
        if (g_iosReady && g_iosSbBase[0] && g_iosSbBase[1] && g_iosSbBase[2] && g_iosSbBase[3] &&
            g_iosLocalBuf && g_iosLocalSize > 0) {
            pthread_mutex_lock(&g_iosRenderMtx);
            pthread_mutex_lock(&g_iosMailMtx);
            if (g_iosHasPendingSnap) {
                sb_ios_release_snapshot(&g_iosPendingSnap);
                g_iosHasPendingSnap = 0;
            }
            uint64_t pm = g_iosLocalBandMask;
            size_t rs = 0, re = 0;
            while (sb_next_band_run(&pm, g_iosBpr, g_iosH, g_iosLocalSize, &rs, &re)) {
                memset((uint8_t *)g_iosLocalBuf + rs, 0, re - rs);
            }
            g_iosLocalBandMask = 0;
            g_iosStagedValid = 0;
            g_iosStagedHasContent = 0;
            __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
            pthread_mutex_unlock(&g_iosMailMtx);

            const int bufIdx = (g_iosLastPresentedBuf + 1) % SB_IOS_BUFFERS;
            uint64_t clearMask = g_iosPrevRemoteBandMask[bufIdx];
            if (clearMask != 0) {
                if (sb_ios_lock_surface(g_iosSbSurf[bufIdx])) {
                    size_t crs = 0, cre = 0;
                    uint64_t crem = clearMask;
                    while (sb_next_band_run(&crem, g_iosBpr, g_iosH, g_iosLocalSize, &crs, &cre)) {
                        remote_write(g_iosSbBase[bufIdx] + crs,
                                     (const uint8_t *)g_iosLocalBuf + crs,
                                     cre - crs);
                    }
                    __sync_synchronize();
                    sb_invoke_ios_present_cached(bufIdx);
                    g_iosPrevRemoteBandMask[bufIdx] = 0;
                    g_iosLastPresentedBuf = bufIdx;
                    g_iosLastPresentedMask = 0;
                }
            } else if (g_iosLastPresentedMask != 0) {
                sb_invoke_ios_present_only(bufIdx);
                g_iosLastPresentedBuf = bufIdx;
                g_iosLastPresentedMask = 0;
            }
            pthread_mutex_unlock(&g_iosRenderMtx);
            return;
        }
#endif
        if (s_sbNameTextLive && r_is_objc_ptr(g_sbNameTextShape)) {
            if (!sb_invoke_name_cached(1, g_sbNameTextShape, 0)) {
                r_msg2_main(g_sbNameTextShape, "setPath:", 0, 0,0,0);
            }
            g_sbNameTextPath = 0;
        }
        s_sbNameTextLive = 0;

        if (s_sbNameBgLive && r_is_objc_ptr(g_sbNameBgShape)) {
            if (!sb_invoke_name_cached(0, g_sbNameBgShape, 0)) {
                r_msg2_main(g_sbNameBgShape, "setPath:", 0, 0,0,0);
            }
            g_sbNameBgPath = 0;
        }
        s_sbNameBgLive = 0;
    } @finally {
        pthread_mutex_unlock(&g_sbIoLock);
    }
}

void SBoardStopOverlay(void) {
    SBoardMenuStopLoop();
    pthread_mutex_lock(&g_sbLock);
    if (!g_sbOverlayOn) { pthread_mutex_unlock(&g_sbLock); return; }
    uint64_t win = g_sbWin;
    g_sbOverlayOn = NO;
    pthread_mutex_unlock(&g_sbLock);

    // Pause the overlay while MINHDUC stays running: hide g_sbWin and clear
    // the local/remote IOSurface dirty ranges, but keep the healthy RemoteCall
    // session, UIWindow, and IOSurface double-buffers alive so Start ESP
    // resumes immediately without re-hijacking SpringBoard or leaking windows.
    bool gotLock = false;
    for (int i = 0; i < 16; i++) {
        if (pthread_mutex_trylock(&g_sbIoLock) == 0) {
            gotLock = true;
            break;
        }
        usleep(50000);
    }
    if (!gotLock) {
        NSLog(@"[SBOverlay] stop skipped: g_sbIoLock busy");
        sb_forget_local_paint_state_ex(false);
        return;
    }
    @try {
        if (remote_call_has_local_state()) {
            if (remote_call_current_success()) {
#if SB_IOSURFACE_RENDER
                if (g_iosReady && g_iosLocalBuf && g_iosLocalSize > 0) {
                    pthread_mutex_lock(&g_iosRenderMtx);
                    pthread_mutex_lock(&g_iosMailMtx);
                    if (g_iosHasPendingSnap) {
                        sb_ios_release_snapshot(&g_iosPendingSnap);
                        g_iosHasPendingSnap = 0;
                    }
                    memset(g_iosLocalBuf, 0, g_iosLocalSize);
                    g_iosLocalBandMask = 0;
                    g_iosStagedValid = 0;
                    g_iosStagedHasContent = 0;
                    __atomic_add_fetch(&g_iosRepublishReqSeq, 1, __ATOMIC_RELEASE);
                    pthread_mutex_unlock(&g_iosMailMtx);

                    for (int b = 0; b < SB_IOS_BUFFERS; b++) {
                        uint64_t rem = g_iosPrevRemoteBandMask[b];
                        if (g_iosSbBase[b] && rem != 0) {
                            if (sb_ios_lock_surface(g_iosSbSurf[b])) {
                                dlsym_remote("memset", g_iosSbBase[b], 0, (uint64_t)g_iosLocalSize, 0,0,0,0,0);
                                sb_ios_unlock_surface(g_iosSbSurf[b]);
                            }
                        }
                        g_iosPrevRemoteBandMask[b] = 0;
                    }
                    if (g_iosSbStageBuf > 0x100000000ULL && g_iosLocalSize > 0) {
                        dlsym_remote("memset", g_iosSbStageBuf, 0, (uint64_t)g_iosLocalSize, 0,0,0,0,0);
                    }
                    g_iosLastPresentedMask = 0;
                    pthread_mutex_unlock(&g_iosRenderMtx);
                }
#endif
                SBoardKickWinDeadmanLocked(NO);
                if (r_is_objc_ptr(win)) r_msg2_main(win, "setHidden:", 1, 0,0,0);
                SBoardMenuTeardownLocked();
            } else {
                sb_reset_broken_session_locked(0);
            }
        }
    } @finally {
        pthread_mutex_unlock(&g_sbIoLock);
    }
}

void SBoardTeardownOverlayForExit(void) {
    __atomic_store_n(&g_sbExiting, 1, __ATOMIC_RELEASE);
    SBoardMenuStopLoop();
    pthread_mutex_lock(&g_sbLock);
    uint64_t win = g_sbWin;
    g_sbOverlayOn = NO;
    g_sbWin = 0;
    g_sbShape = 0;
    g_sbCanvas = 0;
    pthread_mutex_unlock(&g_sbLock);

    // Wait up to 2.5s for any active frame publish to bail out cleanly via g_sbExiting
    // rather than skipping destroy_remote_call() and leaving a parked thread in the
    // compositor process when this app exits.
    bool gotLock = false;
    for (int i = 0; i < 50; i++) {
        if (pthread_mutex_trylock(&g_sbIoLock) == 0) {
            gotLock = true;
            break;
        }
        usleep(50000);
    }
    if (!gotLock) {
        NSLog(@"[SBOverlay] teardown: g_sbIoLock busy during app exit — attempting direct IPC teardown");
        sb_forget_local_paint_state_ex(false);
        SBoardMenuForgetLocalStateEx(NO);
        destroy_remote_call();
        return;
    }
    @try {
        if (remote_call_has_local_state()) {
            if (remote_call_current_success()) {
                SBoardKickWinDeadmanLocked(NO);
                if (r_is_objc_ptr(win)) {
                    r_msg2_main(win, "setHidden:", 1, 0,0,0);
                }
                SBoardMenuTeardownLocked();
                for (int k = 0; k < SB_PATH_HOLD_FRAMES; k++) g_sbPathRing[k] = 0;
                g_sbPathRingAt = 0;
                sb_forget_local_paint_state_ex(false);
            } else {
                for (int k = 0; k < SB_PATH_HOLD_FRAMES; k++) g_sbPathRing[k] = 0;
                g_sbPathRingAt = 0;
                sb_forget_local_paint_state();
                SBoardMenuTeardownLocked();
            }
            // Always try destroy_remote_call() rather than abandon_remote_call()
            // on exit/stop so a still-parked synthetic thread executes pthread_exit
            // before this process drops g_RC_secondExceptionPort.
            destroy_remote_call();
        } else {
            sb_forget_local_paint_state();
        }
    } @finally {
        pthread_mutex_unlock(&g_sbIoLock);
    }
}
