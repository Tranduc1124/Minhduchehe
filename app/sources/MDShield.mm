#define APICLIENT_NO_AUTO_SETUP 1
#import "MDShield.h"
#import "MDBrand.h"
#import "APIClient.h"
#import "ESPPrefs.h"

#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <Security/Security.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#include <atomic>
#include <dirent.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/thread_act.h>
#include <mach/vm_map.h>
#include <mach/vm_prot.h>
#include <mach/vm_region.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <unistd.h>
#include <vector>
#include <string>
#include <algorithm>

#ifdef __cplusplus
extern "C" {
#endif
extern int StartESPHost(void);
extern void StopESPHost(void);
extern void kernelBootStart(void);
extern void kernelBootStartKernelOnly(void);
extern int HUDMainEntry(int argc, char *argv[]);
extern void GameOffsetsReload(void);
extern void GameOffsetsLockAndScrub(void);
#ifdef __cplusplus
}
#endif

#pragma mark - Sealed Multi-Section & Header Integrity Slot (__DATA,__data)

struct __attribute__((packed)) MDBinarySealSlot {
    uint8_t  magic[16];
    uint8_t  sealedFlag;     // MD_BUILD_SEAL_FLAG when sealed
    uint8_t  flags;          // bit0: matrix sealed, bit1: header cmds sealed
    uint8_t  reserved[6];
    uint8_t  textHashXor[32];
    uint8_t  matHashXor[32];
    uint8_t  lcHashXor[32];
    uint8_t  hmacTag[32];
    uint64_t matrixBytes;
};

__attribute__((used))
static volatile MDBinarySealSlot g_mdBinarySeal = {
    MD_BUILD_SEAL_MAGIC_BYTES,
    0x00,
    0x00,
    { 0, 0, 0, 0, 0, 0 },
    { 0 },
    { 0 },
    { 0 },
    { 0 },
    0ULL
};

MD_SHIELD_HIDDEN volatile uint64_t g_mdCapWordA = 0;
MD_SHIELD_HIDDEN volatile uint64_t g_mdCapWordB = 0;
MD_SHIELD_HIDDEN volatile uint64_t g_mdSealShadow = 0;
MD_SHIELD_HIDDEN volatile uint8_t  g_mdSealArmed = 0;

namespace {

static constexpr size_t kMaxCodeWatches = 96u;
static constexpr size_t kMinCoreWatches = 22u;
static constexpr size_t kMinFullWatches = 40u;

static std::atomic<uint64_t> g_capStateA{0};
static std::atomic<uint64_t> g_capStateB{0};
static std::atomic<bool>     g_matrixVerifiedOnce{false};
static std::atomic<bool>     g_objcWatchesArmed{false};
static std::atomic<bool>     g_laSymFreezeArmed{false};
static std::atomic<bool>     g_gotFreezeArmed{false};
static uint8_t               g_laSymBaseline[32] = { 0 };
static uint8_t               g_gotBaseline[32]   = { 0 };
static dispatch_source_t     g_watchdogTimer = nil;

struct MDCodeWatch {
    const void *expectedPtr;
    uint8_t     headDigest[32];
    uint8_t     kind; // 0 = function, 1 = instance method, 2 = class method
    Class       cls;
    SEL         sel;
};

static pthread_mutex_t gWatchMutex = PTHREAD_MUTEX_INITIALIZER;
static MDCodeWatch     gCodeWatches[kMaxCodeWatches];
static size_t          gCodeWatchCount = 0u;
static bool            gWatchSealInit = false;
static uint8_t         gWatchKeyA[32] = { 0 };
static uint8_t         gWatchKeyB[32] = { 0 };
static uint8_t         gWatchTableTag[32] = { 0 };

__attribute__((always_inline))
static inline void MDZeroMem(void *ptr, size_t len) {
    volatile uint8_t *p = reinterpret_cast<volatile uint8_t *>(ptr);
    while (len--) *p++ = 0;
}

__attribute__((always_inline))
static inline bool MDConstTimeEqual(const uint8_t *a, const uint8_t *b, size_t len) {
    uint8_t diff = 0;
    for (size_t i = 0; i < len; i++) diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

static inline const void *MDStripPtr(const void *p) {
    return (const void *)((uintptr_t)p & 0x0000007FFFFFFFFFULL);
}

static inline const char *MDNormVarPrefix(const char *path) {
    if (!path) return "";
    if (strncmp(path, "/private/var/", 13) == 0) {
        return path + 8; // starts at "/var/"
    }
    return path;
}

static BOOL MDIsSystemDylibPath(const char *path) {
    if (!path) return NO;
    char sysPfx[16], usrPfx[16], crxPfx[32], scrxPfx[24];
    MD_OBF_CSTR("/System/", sysPfx);
    MD_OBF_CSTR("/usr/lib/", usrPfx);
    MD_OBF_CSTR("/private/preboot/Cryptexes/", crxPfx);
    MD_OBF_CSTR("/System/Cryptexes/", scrxPfx);
    BOOL ok = (strncmp(path, sysPfx, strlen(sysPfx)) == 0) ||
              (strncmp(path, usrPfx, strlen(usrPfx)) == 0) ||
              (strncmp(path, crxPfx, strlen(crxPfx)) == 0) ||
              (strncmp(path, scrxPfx, strlen(scrxPfx)) == 0);
    MDZeroMem(sysPfx, sizeof(sysPfx));
    MDZeroMem(usrPfx, sizeof(usrPfx));
    MDZeroMem(crxPfx, sizeof(crxPfx));
    MDZeroMem(scrxPfx, sizeof(scrxPfx));
    return ok;
}

static void *MDGetKernelDylibHandle(void) {
    static void *sHandle = nullptr;
    static std::atomic<bool> sInit{false};
    if (!sInit.load(std::memory_order_acquire)) {
        char kLib[64];
        MD_OBF_CSTR("/usr/lib/system/libsystem_kernel.dylib", kLib);
        void *h = dlopen(kLib, RTLD_NOW | RTLD_LOCAL);
        MDZeroMem(kLib, sizeof(kLib));
        if (h) sHandle = h;
        sInit.store(true, std::memory_order_release);
    }
    return sHandle;
}

static void *MDResolveKernelSym(const char *symName) {
    if (!symName || !symName[0]) return nullptr;
    void *h = MDGetKernelDylibHandle();
    if (!h) return nullptr;
    void *sym = dlsym(h, symName);
    if (!sym) return nullptr;
    Dl_info info{};
    if (dladdr(MDStripPtr(sym), &info) == 0 || !info.dli_fname || !MDIsSystemDylibPath(info.dli_fname)) {
        return nullptr;
    }
    return sym;
}

static BOOL MDHasActiveJailbreakRuntime(void) {
    char t0[16], t1[16], t2[16], t3[16], t4[16], t5[16], t6[16], t7[16];
    MD_OBF_CSTR("systemhook", t0);
    MD_OBF_CSTR("roothide", t1);
    MD_OBF_CSTR("libjailbreak", t2);
    MD_OBF_CSTR("/.jbroot-", t3);
    MD_OBF_CSTR("ellekit", t4);
    MD_OBF_CSTR("substrate", t5);
    MD_OBF_CSTR("substitute", t6);
    MD_OBF_CSTR("libhooker", t7);
    const char *tokens[8] = { t0, t1, t2, t3, t4, t5, t6, t7 };

    BOOL hit = NO;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count && !hit; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        for (int k = 0; k < 8; k++) {
            if (strcasestr(name, tokens[k]) != nullptr) {
                hit = YES;
                break;
            }
        }
    }
    MDZeroMem(t0, sizeof(t0)); MDZeroMem(t1, sizeof(t1)); MDZeroMem(t2, sizeof(t2)); MDZeroMem(t3, sizeof(t3));
    MDZeroMem(t4, sizeof(t4)); MDZeroMem(t5, sizeof(t5)); MDZeroMem(t6, sizeof(t6)); MDZeroMem(t7, sizeof(t7));
    return hit;
}

static BOOL MDHasHardwareBreakpoints(void) {
#if defined(__arm64__) || defined(__aarch64__)
    arm_debug_state64_t dbg{};
    mach_msg_type_number_t count = ARM_DEBUG_STATE64_COUNT;
    mach_port_t selfThread = mach_thread_self();
    kern_return_t kr = thread_get_state(selfThread, ARM_DEBUG_STATE64, (thread_state_t)&dbg, &count);
    if (MACH_PORT_VALID(selfThread)) {
        mach_port_deallocate(mach_task_self(), selfThread);
    }
    if (kr == KERN_SUCCESS) {
        for (int i = 0; i < 16; i++) {
            if ((dbg.__bcr[i] & 1u) != 0u || (dbg.__wcr[i] & 1u) != 0u) {
                return YES;
            }
        }
    }
#endif
    return NO;
}

static BOOL MDDebuggerAttached(void) {
    if (MDHasHardwareBreakpoints()) {
        return YES;
    }
    // Skip P_TRACED hard-failure on active jailbreak runtimes where jailbreakd
    // may hold P_LTRACED; full dual-path enforcement runs on stock/sideloaded iOS.
    if (MDHasActiveJailbreakRuntime()) {
        return NO;
    }

    const pid_t libcPid = getpid();
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, libcPid };
    struct kinfo_proc info{};
    size_t sz = sizeof(info);
    int libcRc = sysctl(mib, 4, &info, &sz, nullptr, 0);
    if (libcRc == 0 && (info.kp_proc.p_flag & 0x00000800) != 0) {
        return YES;
    }

    // Dual-path direct libsystem_kernel.dylib cross-check against sysctl hooks
    char sSysctl[16], sGetpid[16];
    MD_OBF_CSTR("__sysctl", sSysctl);
    MD_OBF_CSTR("__getpid", sGetpid);
    typedef int (*MDKernelSysctlFn)(int *, u_int, void *, size_t *, void *, size_t);
    typedef pid_t (*MDKernelPidFn)(void);

    void *rawGetpid = MDResolveKernelSym(sGetpid);
    void *rawSysctl = MDResolveKernelSym(sSysctl);
    MDZeroMem(sSysctl, sizeof(sSysctl));
    MDZeroMem(sGetpid, sizeof(sGetpid));

    pid_t targetPid = libcPid;
    if (rawGetpid) {
        pid_t kp = ((MDKernelPidFn)rawGetpid)();
        if (kp <= 0 || kp != libcPid) {
            return YES;
        }
        targetPid = kp;
    }
    if (rawSysctl) {
        int kmib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, targetPid };
        struct kinfo_proc kinfo{};
        size_t ksz = sizeof(kinfo);
        int krc = ((MDKernelSysctlFn)rawSysctl)(kmib, 4u, &kinfo, &ksz, nullptr, 0u);
        if (krc == 0) {
            if (kinfo.kp_proc.p_pid != targetPid) return YES;
            if ((kinfo.kp_proc.p_flag & 0x00000800) != 0) return YES;
            if (libcRc != 0 || info.kp_proc.p_pid != kinfo.kp_proc.p_pid) return YES;
        }
    }
    return NO;
}

static void MDApplyAttachGuard(void) {
    if (MDHasActiveJailbreakRuntime()) {
        return;
    }
    char pSymA[16], pSymB[16];
    MD_OBF_CSTR("__ptrace", pSymA);
    MD_OBF_CSTR("ptrace", pSymB);
    void *sym = MDResolveKernelSym(pSymA);
    if (!sym) sym = MDResolveKernelSym(pSymB);
    MDZeroMem(pSymA, sizeof(pSymA));
    MDZeroMem(pSymB, sizeof(pSymB));
    if (sym) {
        typedef int (*MDPtraceFn)(int, pid_t, caddr_t, int);
        (void)((MDPtraceFn)sym)(31 /* PT_DENY_ATTACH */, 0, (caddr_t)0, 0);
    }
}

__attribute__((noreturn))
static void MDTerminateAppNow(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
    g_mdSealShadow = 0;
    g_mdSealArmed = 0;
    MDZeroMem(gWatchKeyA, sizeof(gWatchKeyA));
    MDZeroMem(gWatchKeyB, sizeof(gWatchKeyB));
    MDZeroMem(gWatchTableTag, sizeof(gWatchTableTag));
    fflush(stdout);
    fflush(stderr);

    // Direct verified kernel termination bypasses userland exit()/kill() hooks
    char sKillA[16], sKillB[16], sExit[16];
    MD_OBF_CSTR("__kill", sKillA);
    MD_OBF_CSTR("kill", sKillB);
    MD_OBF_CSTR("_exit", sExit);
    void *kKillRaw = MDResolveKernelSym(sKillA);
    void *kKill    = MDResolveKernelSym(sKillB);
    void *kExit    = MDResolveKernelSym(sExit);
    MDZeroMem(sKillA, sizeof(sKillA));
    MDZeroMem(sKillB, sizeof(sKillB));
    MDZeroMem(sExit, sizeof(sExit));

    pid_t pid = getpid();
    if (kKillRaw) {
        typedef int (*MDRawKillFn)(pid_t, int, int);
        (void)((MDRawKillFn)kKillRaw)(pid, SIGKILL, 1);
    }
    if (kKill) {
        typedef int (*MDKillFn)(pid_t, int);
        (void)((MDKillFn)kKill)(pid, SIGKILL);
    }
    (void)kill(pid, SIGKILL);
    if (kExit) {
        typedef void (*MDExitFn)(int);
        ((MDExitFn)kExit)(0);
    }
    exit(0);
    _exit(0);
    __builtin_trap();
}

static BOOL MDGetMainTextBounds(uintptr_t *outStart, uintptr_t *outEnd) {
    static std::atomic<bool> sCached{false};
    static uintptr_t sStart = 0;
    static uintptr_t sEnd = 0;
    if (!sCached.load(std::memory_order_acquire)) {
        const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
        if (!hdr || hdr->magic != MH_MAGIC_64) return NO;
        const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
        const uint8_t *cmdEnd = cmdPtr + hdr->sizeofcmds;
        for (uint32_t i = 0; i < hdr->ncmds; i++) {
            if (cmdPtr + sizeof(struct load_command) > cmdEnd) break;
            const struct load_command *lc = (const struct load_command *)cmdPtr;
            if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdEnd) break;
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
                if (strncmp(seg->segname, "__TEXT", 16) == 0 && seg->vmsize > 0) {
                    sStart = (uintptr_t)hdr;
                    sEnd = sStart + (uintptr_t)seg->vmsize;
                    sCached.store(true, std::memory_order_release);
                    break;
                }
            }
            cmdPtr += lc->cmdsize;
        }
    }
    if (!sCached.load(std::memory_order_acquire) || sEnd <= sStart) return NO;
    if (outStart) *outStart = sStart;
    if (outEnd)   *outEnd   = sEnd;
    return YES;
}

#if defined(__arm64__) || defined(__aarch64__)
static inline bool MDArm64IsReturn(uint32_t w) {
    return ((w & 0xFFFFFC1Fu) == 0xD65F0000u) || (w == 0xD65F0BFFu) || (w == 0xD65F0FFFu);
}

static inline bool MDArm64IsCondBranch(uint32_t w) {
    if ((w & 0xFF000010u) == 0x54000000u) return (w & 0x0Fu) < 0x0Eu;
    if ((w & 0x7E000000u) == 0x34000000u) return (w & 0x1Fu) != 31u;
    if ((w & 0x7E000000u) == 0x36000000u) return (w & 0x1Fu) != 31u;
    return false;
}

static inline bool MDArm64IsFrameCommit(uint32_t w) {
    if ((w & 0xFF8003FFu) == 0xD10003FFu) return true;
    if ((w & 0xFFC003E0u) == 0xA98003E0u) return true;
    if ((w & 0xFFC003E0u) == 0x6D8003E0u) return true;
    if ((w & 0xFFC07FFFu) == 0xA9007BFDu) return true;
    if ((w & 0xFFC003FFu) == 0x910003FDu) return true;
    return false;
}

static inline bool MDArm64MatchUncondIndirectJump(uint32_t w, uint32_t *outRn) {
    uint32_t m1f = w & 0xFFFFFC1Fu;
    if (m1f == 0xD61F0000u || m1f == 0xD61F081Fu || m1f == 0xD61F0C1Fu) {
        if (outRn) *outRn = (w >> 5) & 0x1Fu;
        return true;
    }
    uint32_t m00 = w & 0xFFFFFC00u;
    if (m00 == 0xD71F0800u || m00 == 0xD71F0C00u) {
        if (outRn) *outRn = (w >> 5) & 0x1Fu;
        return true;
    }
    return false;
}

static inline bool MDArm64MatchAnyIndirectBranch(uint32_t w, uint32_t *outRn) {
    if (MDArm64MatchUncondIndirectJump(w, outRn)) return true;
    uint32_t m1f = w & 0xFFFFFC1Fu;
    if (m1f == 0xD63F0000u || m1f == 0xD63F081Fu || m1f == 0xD63F0C1Fu) {
        if (outRn) *outRn = (w >> 5) & 0x1Fu;
        return true;
    }
    uint32_t m00 = w & 0xFFFFFC00u;
    if (m00 == 0xD73F0800u || m00 == 0xD73F0C00u) {
        if (outRn) *outRn = (w >> 5) & 0x1Fu;
        return true;
    }
    return false;
}

static inline int64_t MDArm64DecodeBranch26(uint32_t insn) {
    uint32_t imm26 = insn & 0x03FFFFFFu;
    int64_t words = ((imm26 & 0x02000000u) != 0u)
        ? ((int64_t)(imm26 | 0xFC000000u) - (int64_t)0x100000000LL)
        : (int64_t)imm26;
    return words * 4LL;
}
#endif

static BOOL MDFunctionPrologueOK(const void *rawFn, const void *mainBase) {
    const void *fn = MDStripPtr(rawFn);
    if (!fn) return NO;

    Dl_info info{};
    if (dladdr(fn, &info) == 0 || !info.dli_fbase) return NO;
    if (mainBase && info.dli_fbase != mainBase) return NO;

    uintptr_t textStart = 0, textEnd = 0;
    const uintptr_t fnAddr = (uintptr_t)fn;
    if (MDGetMainTextBounds(&textStart, &textEnd)) {
        if (fnAddr < textStart || fnAddr + 16u > textEnd) return NO;
    }

#if defined(__arm64__) || defined(__aarch64__)
    const uint32_t *ins = (const uint32_t *)fn;
    uint32_t i0 = ins[0];
    uint32_t i1 = ins[1];
    uint32_t i2 = ins[2];

    // Direct function-neuter stubs
    if (MDArm64IsReturn(i0)) return NO;
    if (MDArm64IsReturn(i1) &&
        ((i0 & 0xFFE0001Fu) == 0x52800000u ||
         (i0 & 0xFFE0001Fu) == 0xD2800000u ||
         (i0 & 0xFFE0001Fu) == 0x12800000u)) {
        return NO;
    }
    if ((i0 & 0xFC000000u) == 0x14000000u) return NO;
    if (i0 == 0xD503201Fu && (MDArm64IsReturn(i1) || MDArm64IsReturn(i2))) return NO;

    // 8-instruction (32-byte) trampoline, out-of-text detour, and trap inspection
    size_t avail = (textEnd > fnAddr) ? (size_t)(textEnd - fnAddr) : 32u;
    size_t rawInsns = (avail < 32u ? avail : 32u) / 4u;
    if (rawInsns < 3u) return NO;

    uint32_t w[8];
    for (size_t k = 0; k < rawInsns; k++) w[k] = ins[k];

    auto isMovImmW0X0 = [](uint32_t op) -> bool {
        return ((op & 0xFFE0001Fu) == 0x52800000u ||
                (op & 0xFFE0001Fu) == 0xD2800000u ||
                (op & 0xFFE0001Fu) == 0x12800000u ||
                (op & 0xFFE0001Fu) == 0x92800000u ||
                op == 0x2A1F03E0u || op == 0xAA1F03E0u);
    };

    size_t effInsns = rawInsns;
    bool seenCondPre = false;
    int lastBlIdx = -1;
    for (size_t k = 0; k < rawInsns; k++) {
        uint32_t op = w[k];
        if (MDArm64IsReturn(op)) {
            if (!seenCondPre && k > 0u) {
                if ((int)(k - 1u) > lastBlIdx && isMovImmW0X0(w[k - 1u])) return NO;
                if (k >= 2u && (int)(k - 2u) > lastBlIdx && isMovImmW0X0(w[k - 2u]) &&
                    ((w[k - 1u] & 0xFFC07FFFu) == 0xA8C07BFDu || (w[k - 1u] & 0xFFC07FFFu) == 0xA9407BFDu)) {
                    return NO;
                }
            }
            effInsns = k;
            break;
        }
        if (MDArm64MatchUncondIndirectJump(op, nullptr)) {
            effInsns = k + 1u;
            break;
        }
        bool isB  = ((op & 0xFC000000u) == 0x14000000u);
        bool isBL = ((op & 0xFC000000u) == 0x94000000u);
        if (isBL) lastBlIdx = (int)k;
        if ((isB || isBL) && textStart < textEnd) {
            uintptr_t pc = fnAddr + (uintptr_t)(k * 4u);
            uintptr_t tgt = (uintptr_t)((uint64_t)pc + (uint64_t)MDArm64DecodeBranch26(op));
            if (tgt < textStart || tgt >= textEnd) return NO;
            if (isB && (tgt < fnAddr || tgt >= (fnAddr + (uintptr_t)(rawInsns * 4u)))) {
                effInsns = k + 1u;
                break;
            }
        }
        if (!seenCondPre) {
            if ((op & 0xFFE0001Fu) == 0xD4200000u ||
                (op & 0xFFE0001Fu) == 0xD4400000u ||
                (op & 0xFFFF0000u) == 0x00000000u) {
                return NO;
            }
        }
        if (MDArm64IsCondBranch(op)) seenCondPre = true;
    }

    bool seenCond = false;
    bool frameCommitted = false;
    for (size_t k = 0; k < effInsns; k++) {
        uint32_t w0 = w[k];
        // PC-literal LDR Xn, #imm19 + indirect branch on Xn
        if ((w0 & 0xFF000000u) == 0x58000000u) {
            uint32_t targetReg = w0 & 0x1Fu;
            if (targetReg < 31u) {
                for (size_t step = 1u; step <= 3u && (k + step) < effInsns; step++) {
                    uint32_t wk = w[k + step];
                    uint32_t brReg = 32u;
                    if (MDArm64MatchAnyIndirectBranch(wk, &brReg) && brReg == targetReg) {
                        return NO;
                    }
                    if ((wk & 0xFFE0FFE0u) == 0xAA0003E0u) {
                        uint32_t rm = (wk >> 16) & 0x1Fu;
                        uint32_t rd = wk & 0x1Fu;
                        if (rm == targetReg && rd < 31u) targetReg = rd;
                    }
                }
            }
        }
        // ADRP + ADD/LDR + unconditional indirect jump before frame commit
        if (!frameCommitted && !seenCond && ((w0 & 0x9F000000u) == 0x90000000u)) {
            uint32_t adrpReg = w0 & 0x1Fu;
            if (adrpReg < 31u) {
                for (size_t d1 = 1u; d1 <= 2u && (k + d1) < effInsns; d1++) {
                    uint32_t w1 = w[k + d1];
                    if (MDArm64IsCondBranch(w1) || MDArm64IsFrameCommit(w1)) break;
                    bool isAdd = ((w1 & 0xFFC00000u) == 0x91000000u) && (((w1 >> 5) & 0x1Fu) == adrpReg);
                    bool isLdr = ((w1 & 0xFFC00000u) == 0xF9400000u) && (((w1 >> 5) & 0x1Fu) == adrpReg);
                    if (isAdd || isLdr) {
                        uint32_t midReg = w1 & 0x1Fu;
                        if (midReg < 31u) {
                            for (size_t d2 = 1u; d2 <= 2u && (k + d1 + d2) < effInsns; d2++) {
                                uint32_t w2 = w[k + d1 + d2];
                                if (MDArm64IsCondBranch(w2) || MDArm64IsFrameCommit(w2)) break;
                                uint32_t brReg = 32u;
                                if (MDArm64MatchUncondIndirectJump(w2, &brReg) && brReg == midReg) {
                                    return NO;
                                }
                                if (isAdd && d2 == 1u &&
                                    ((w2 & 0xFFC00000u) == 0xF9400000u) &&
                                    (((w2 >> 5) & 0x1Fu) == midReg) &&
                                    (k + d1 + 2u) < effInsns) {
                                    uint32_t ptrReg = w2 & 0x1Fu;
                                    uint32_t w3 = w[k + d1 + 2u];
                                    uint32_t brReg3 = 32u;
                                    if (ptrReg < 31u && !MDArm64IsCondBranch(w3) && !MDArm64IsFrameCommit(w3) &&
                                        MDArm64MatchUncondIndirectJump(w3, &brReg3) && brReg3 == ptrReg) {
                                        return NO;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        // MOVZ/MOVN + MOVK + indirect jump
        if (((w0 & 0xFF800000u) == 0xD2800000u) || ((w0 & 0xFF800000u) == 0x92800000u)) {
            uint32_t movReg = w0 & 0x1Fu;
            if (movReg < 31u) {
                uint32_t movkCount = 0u;
                size_t lastMovk = k;
                for (size_t j = k + 1u; j < effInsns; j++) {
                    uint32_t wj = w[j];
                    if (((wj & 0xFF800000u) == 0xF2800000u) && ((wj & 0x1Fu) == movReg)) {
                        movkCount++;
                        lastMovk = j;
                        continue;
                    }
                    if (movkCount >= 1u) {
                        if ((j - lastMovk) > 3u) break;
                        uint32_t brReg = 32u;
                        if (MDArm64MatchAnyIndirectBranch(wj, &brReg) && brReg == movReg) {
                            return NO;
                        }
                    } else if ((j - k) > 1u) {
                        break;
                    }
                }
            }
        }
        if (MDArm64IsCondBranch(w0)) seenCond = true;
        if (MDArm64IsFrameCommit(w0)) frameCommitted = true;
    }
#endif
    return YES;
}

static void MDComputeWatchTableMacLocked(uint8_t outMac[32]) {
    uint8_t key[32];
    for (size_t i = 0; i < 32; i++) {
        key[i] = (uint8_t)(gWatchKeyA[i] ^ gWatchKeyB[i] ^ ((0x6Du + i * 0x1Fu) & 0xFFu));
    }
    CCHmacContext ctx;
    CCHmacInit(&ctx, kCCHmacAlgSHA256, key, sizeof(key));
    uint64_t cnt64 = (uint64_t)gCodeWatchCount;
    CCHmacUpdate(&ctx, &cnt64, sizeof(cnt64));
    for (size_t i = 0; i < gCodeWatchCount; i++) {
        CCHmacUpdate(&ctx, &gCodeWatches[i], sizeof(MDCodeWatch));
    }
    CCHmacFinal(&ctx, outMac);
    MDZeroMem(key, sizeof(key));
}

static void MDResealWatchTableLocked(void) {
    if (!gWatchSealInit) {
        uint8_t rawKey[32];
        arc4random_buf(rawKey, sizeof(rawKey));
        arc4random_buf(gWatchKeyA, sizeof(gWatchKeyA));
        for (size_t i = 0; i < 32; i++) {
            gWatchKeyB[i] = (uint8_t)(rawKey[i] ^ gWatchKeyA[i] ^ ((0x6Du + i * 0x1Fu) & 0xFFu));
        }
        MDZeroMem(rawKey, sizeof(rawKey));
        gWatchSealInit = true;
    }
    MDComputeWatchTableMacLocked(gWatchTableTag);
}

static void MDRegisterWatchLocked(const void *ptr, uint8_t kind, Class cls, SEL sel) {
    if (!ptr) MDTerminateAppNow();
    for (size_t i = 0; i < gCodeWatchCount; i++) {
        if (gCodeWatches[i].kind == kind &&
            (kind == 0 ? (gCodeWatches[i].expectedPtr == ptr)
                       : (gCodeWatches[i].cls == cls && gCodeWatches[i].sel == sel))) {
            return;
        }
    }
    if (gCodeWatchCount >= kMaxCodeWatches) return;
    MDCodeWatch &w = gCodeWatches[gCodeWatchCount++];
    w.expectedPtr = ptr;
    CC_SHA256(ptr, 32, w.headDigest);
    w.kind = kind;
    w.cls = cls;
    w.sel = sel;
    MDResealWatchTableLocked();
}

static BOOL MDVerifyWatchedEntries(const void *mainBase) {
    pthread_mutex_lock(&gWatchMutex);
    BOOL ok = YES;
    const size_t minNeeded = g_objcWatchesArmed.load(std::memory_order_acquire)
                                 ? kMinFullWatches
                                 : kMinCoreWatches;
    if (!gWatchSealInit || gCodeWatchCount < minNeeded || gCodeWatchCount > kMaxCodeWatches) {
        pthread_mutex_unlock(&gWatchMutex);
        return NO;
    }
    uint8_t liveTag[32];
    MDComputeWatchTableMacLocked(liveTag);
    if (!MDConstTimeEqual(liveTag, gWatchTableTag, 32)) {
        MDZeroMem(liveTag, sizeof(liveTag));
        pthread_mutex_unlock(&gWatchMutex);
        return NO;
    }
    MDZeroMem(liveTag, sizeof(liveTag));

    for (size_t i = 0; i < gCodeWatchCount; i++) {
        const MDCodeWatch &w = gCodeWatches[i];
        const void *livePtr = w.expectedPtr;
        if (w.kind != 0 && w.cls && w.sel) {
            Method m = (w.kind == 2)
                         ? class_getClassMethod(w.cls, w.sel)
                         : class_getInstanceMethod(w.cls, w.sel);
            livePtr = m ? MDStripPtr((const void *)method_getImplementation(m)) : nullptr;
            if (livePtr != w.expectedPtr) {
                ok = NO;
                break;
            }
        }
        if (!MDFunctionPrologueOK(livePtr, mainBase)) {
            ok = NO;
            break;
        }
        uint8_t digest[32];
        CC_SHA256(livePtr, 32, digest);
        if (!MDConstTimeEqual(digest, w.headDigest, 32)) {
            MDZeroMem(digest, sizeof(digest));
            ok = NO;
            break;
        }
        MDZeroMem(digest, sizeof(digest));
    }
    pthread_mutex_unlock(&gWatchMutex);
    return ok;
}

static BOOL MDFindMachOSection(const struct mach_header_64 *hdr,
                               intptr_t slide,
                               const char *segName,
                               const char *sectName,
                               uintptr_t *outStart,
                               uint64_t *outSize) {
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;
    const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
    const uint8_t *cmdEnd = cmdPtr + hdr->sizeofcmds;
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (cmdPtr + sizeof(struct load_command) > cmdEnd) break;
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdEnd) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (strncmp(seg->segname, segName, 16) == 0) {
                const struct section_64 *secs = (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    if (strncmp(secs[s].sectname, sectName, 16) == 0) {
                        if (outStart) *outStart = (uintptr_t)secs[s].addr + (uintptr_t)slide;
                        if (outSize)  *outSize  = secs[s].size;
                        return YES;
                    }
                }
            }
        }
        cmdPtr += lc->cmdsize;
    }
    return NO;
}

static BOOL MDVerifySectionRX(uintptr_t startAddr, uint64_t byteLen) {
    if (startAddr == 0 || byteLen == 0) return YES;
    uintptr_t cursor = startAddr & 0x0000007FFFFFFFFFULL;
    uintptr_t endAddr = cursor + (uintptr_t)byteLen;
    if (endAddr <= cursor) return NO;

    for (uint32_t steps = 0; cursor < endAddr && steps < 256u; steps++) {
        vm_address_t qAddr = (vm_address_t)cursor;
        vm_size_t qSize = 0;
        natural_t depth = 0;
        vm_region_submap_info_data_64_t info{};
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        while (true) {
            kern_return_t kr = vm_region_recurse_64(
                mach_task_self(), &qAddr, &qSize, &depth, (vm_region_recurse_info_t)&info, &count);
            if (kr != KERN_SUCCESS) return YES;
            if (info.is_submap) {
                depth += 1;
                count = VM_REGION_SUBMAP_INFO_COUNT_64;
                continue;
            }
            break;
        }
        if ((info.protection & VM_PROT_WRITE) != 0 || (info.protection & VM_PROT_EXECUTE) == 0) {
            return NO;
        }
        uintptr_t next = (uintptr_t)qAddr + (uintptr_t)qSize;
        if (next <= cursor) break;
        cursor = next;
    }
    return YES;
}

static BOOL MDVerifyCodePagesRX(void) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr) return NO;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t textStart = 0, tscoreStart = 0;
    uint64_t textSize = 0, tscoreSize = 0;
    if (MDFindMachOSection(hdr, slide, "__TEXT", "__text", &textStart, &textSize)) {
        if (!MDVerifySectionRX(textStart, textSize)) return NO;
    }
    if (MDFindMachOSection(hdr, slide, "__TEXT", "__tscore", &tscoreStart, &tscoreSize)) {
        if (!MDVerifySectionRX(tscoreStart, tscoreSize)) return NO;
    }
    return YES;
}

static BOOL MDIsAddressWritableMem(uintptr_t addr) {
    vm_address_t qAddr = (vm_address_t)(addr & 0x0000007FFFFFFFFFULL);
    vm_size_t qSize = 0;
    natural_t depth = 0;
    vm_region_submap_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    while (true) {
        kern_return_t kr = vm_region_recurse_64(
            mach_task_self(), &qAddr, &qSize, &depth, (vm_region_recurse_info_t)&info, &count);
        if (kr != KERN_SUCCESS) return NO;
        if (info.is_submap) {
            depth += 1;
            count = VM_REGION_SUBMAP_INFO_COUNT_64;
            continue;
        }
        return ((info.protection & VM_PROT_WRITE) != 0) ? YES : NO;
    }
}

static BOOL MDVerifyLazyPtrsOK(BOOL initBaseline) {
    (void)initBaseline;
    uintptr_t mainStart = 0, mainEnd = 0;
    if (!MDGetMainTextBounds(&mainStart, &mainEnd)) return NO;

    static void *sSecHandle = nullptr;
    static void *sCcHandle  = nullptr;
    if (!sSecHandle || !sCcHandle) {
        char secPath[64], ccPath[48];
        MD_OBF_CSTR("/System/Library/Frameworks/Security.framework/Security", secPath);
        MD_OBF_CSTR("/usr/lib/system/libcommonCrypto.dylib", ccPath);
        if (!sSecHandle) sSecHandle = dlopen(secPath, RTLD_NOW | RTLD_LOCAL);
        if (!sCcHandle)  sCcHandle  = dlopen(ccPath, RTLD_NOW | RTLD_LOCAL);
        MDZeroMem(secPath, sizeof(secPath));
        MDZeroMem(ccPath, sizeof(ccPath));
    }
    if (!sSecHandle || !sCcHandle) return NO;

    char s0[32], s1[32], s2[32], s3[32], s4[32], s5[24], s6[16], s7[16];
    MD_OBF_CSTR("SecKeyVerifySignature", s0);
    MD_OBF_CSTR("SecKeyCreateSignature", s1);
    MD_OBF_CSTR("SecKeyCopyKeyExchangeResult", s2);
    MD_OBF_CSTR("SecTrustEvaluateWithError", s3);
    MD_OBF_CSTR("SecCertificateCopyKey", s4);
    MD_OBF_CSTR("SecRandomCopyBytes", s5);
    MD_OBF_CSTR("CCHmac", s6);
    MD_OBF_CSTR("CC_SHA256", s7);

    const char *names[8] = { s0, s1, s2, s3, s4, s5, s6, s7 };
    void *handles[8] = {
        sSecHandle, sSecHandle, sSecHandle, sSecHandle,
        sSecHandle, sSecHandle, sCcHandle,  sCcHandle
    };
    const void * volatile refs[8];
    refs[0] = (const void *)&SecKeyVerifySignature;
    refs[1] = (const void *)&SecKeyCreateSignature;
    refs[2] = (const void *)&SecKeyCopyKeyExchangeResult;
    refs[3] = (const void *)&SecTrustEvaluateWithError;
    refs[4] = (const void *)&SecCertificateCopyKey;
    refs[5] = (const void *)&SecRandomCopyBytes;
    refs[6] = (const void *)&CCHmac;
    refs[7] = (const void *)&CC_SHA256;

    BOOL ok = YES;
    for (int i = 0; i < 8; i++) {
        uintptr_t auth = (uintptr_t)MDStripPtr(dlsym(handles[i], names[i]));
        uintptr_t ref  = (uintptr_t)MDStripPtr(refs[i]);
        if (auth == 0 || ref == 0) {
            ok = NO;
            break;
        }
        Dl_info info{};
        if (dladdr((const void *)auth, &info) == 0 || !info.dli_fname ||
            !MDIsSystemDylibPath(info.dli_fname) || MDIsAddressWritableMem(auth)) {
            ok = NO;
            break;
        }
        if (!(ref >= mainStart && ref < mainEnd) && ref != auth) {
            ok = NO;
            break;
        }
    }

    MDZeroMem(s0, sizeof(s0)); MDZeroMem(s1, sizeof(s1));
    MDZeroMem(s2, sizeof(s2)); MDZeroMem(s3, sizeof(s3));
    MDZeroMem(s4, sizeof(s4)); MDZeroMem(s5, sizeof(s5));
    MDZeroMem(s6, sizeof(s6)); MDZeroMem(s7, sizeof(s7));
    return ok;
}

// Signer-invariant Mach-O core execution geometry digest: hashes (magic, cputype, filetype),
// (__PAGEZERO & __TEXT vmaddr/vmsize/maxprot/initprot/nsects), and LC_MAIN.entryoff so all
// iOS IPA signers (ESign, KSign, GBox, Scarlet, Feather, Sideloadly, AltStore, zsign, ldid)
// can inject LC_RPATH / sideload fixup dylibs and re-sign __LINKEDIT cleanly while entry-point
// or __TEXT segment tampering fails closed.
static BOOL MDComputeMachOLoadCmdDigest(const uint8_t buildSalt[32], uint8_t outDigest[32]) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, buildSalt, 32);

    uint32_t hdrFields[3] = {
        hdr->magic,
        (uint32_t)hdr->cputype,
        hdr->filetype,
    };
    CC_SHA256_Update(&ctx, hdrFields, (CC_LONG)sizeof(hdrFields));

    uint32_t segCount = 0;
    uint32_t metaCmdCount = 0;
    const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
    const uint8_t *cmdEnd = cmdPtr + hdr->sizeofcmds;

    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (cmdPtr + sizeof(struct load_command) > cmdEnd) return NO;
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdEnd) return NO;

        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (strncmp(seg->segname, "__PAGEZERO", 16) == 0 ||
                strncmp(seg->segname, "__TEXT", 16) == 0) {
                segCount++;
                CC_SHA256_Update(&ctx, cmdPtr + 8, 32);  // segname[16], vmaddr, vmsize
                CC_SHA256_Update(&ctx, cmdPtr + 56, 12); // maxprot, initprot, nsects
            }
        } else if (lc->cmd == LC_MAIN && lc->cmdsize >= 24u) {
            metaCmdCount++;
            CC_SHA256_Update(&ctx, cmdPtr + 8, 8);       // entryoff
        }
        cmdPtr += lc->cmdsize;
    }

    uint32_t counts[2] = { segCount, metaCmdCount };
    CC_SHA256_Update(&ctx, counts, (CC_LONG)sizeof(counts));
    CC_SHA256_Final(outDigest, &ctx);
    return YES;
}

static BOOL MDComputeMultiTextDigest(const uint8_t buildSalt[32], uint8_t outDigest[32]) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);

    static const char *kSectNames[9] = {
        "__text",
        "__tscore",
        "__cstring",
        "__const",
        "__ustring",
        "__objc_methname",
        "__objc_classname",
        "__objc_methtype",
        "__objc_methlist",
    };

    const uint8_t *addrs[9] = { nullptr };
    uint64_t sizes[9] = { 0 };

    const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (strncmp(seg->segname, "__TEXT", 6) == 0) {
                const struct section_64 *secs = (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    for (int k = 0; k < 9; k++) {
                        if (strncmp(secs[s].sectname, kSectNames[k], 16) == 0) {
                            addrs[k] = (const uint8_t *)((uintptr_t)secs[s].addr + (uintptr_t)slide);
                            sizes[k] = secs[s].size;
                            break;
                        }
                    }
                }
            }
        }
        cmdPtr += lc->cmdsize;
    }

    if (!addrs[0] || sizes[0] == 0) return NO;

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, buildSalt, 32);
    for (int k = 0; k < 9; k++) {
        if (addrs[k] && sizes[k] > 0) {
            CC_SHA256_Update(&ctx, addrs[k], (CC_LONG)sizes[k]);
        }
    }
    CC_SHA256_Final(outDigest, &ctx);
    return YES;
}

static BOOL MDComputeBundleMatrixAndTemplatesDigest(uint64_t expectedMatBytes, uint8_t outDigest[32]) {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    if (bundlePath.length == 0) return NO;

    char matName[32];
    MD_OBF_CSTR("md_shield.dat", matName);
    NSString *matPath = [bundlePath stringByAppendingPathComponent:[NSString stringWithUTF8String:matName]];
    MDZeroMem(matName, sizeof(matName));

    struct stat st{};
    if (stat(matPath.UTF8String, &st) != 0 || (uint64_t)st.st_size != expectedMatBytes) {
        return NO;
    }

    NSData *matData = [NSData dataWithContentsOfFile:matPath
                                             options:NSDataReadingMappedIfSafe
                                               error:nil];
    if (!matData || matData.length != (NSUInteger)expectedMatBytes) {
        return NO;
    }

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, matData.bytes, (CC_LONG)matData.length);

    const char *dirUtf8 = bundlePath.UTF8String;
    if (!dirUtf8) return NO;
    DIR *dp = opendir(dirUtf8);
    if (!dp) return NO;

    std::vector<std::string> hwxFiles;
    struct dirent *ent = nullptr;
    while ((ent = readdir(dp)) != nullptr) {
        const char *fn = ent->d_name;
        size_t len = strlen(fn);
        if (len > 4 && strcmp(fn + len - 4, ".hwx") == 0) {
            hwxFiles.emplace_back(fn);
        }
    }
    closedir(dp);
    std::sort(hwxFiles.begin(), hwxFiles.end());

    for (const std::string &fn : hwxFiles) {
        std::string full = std::string(dirUtf8) + "/" + fn;
        NSData *hd = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:full.c_str()]
                                            options:NSDataReadingMappedIfSafe
                                              error:nil];
        if (!hd) return NO;
        CC_SHA256_Update(&ctx, fn.data(), (CC_LONG)fn.size());
        CC_SHA256_Update(&ctx, ":", 1);
        CC_SHA256_Update(&ctx, hd.bytes, (CC_LONG)hd.length);
    }

    CC_SHA256_Final(outDigest, &ctx);
    return YES;
}

static BOOL MDVerifySealedArtifacts(BOOL verifyFullMatrix) {
    if (g_mdBinarySeal.sealedFlag != MD_BUILD_SEAL_FLAG || (g_mdBinarySeal.flags & 0x02u) == 0) {
        return NO;
    }

    uint8_t sealKey[32], buildSalt[32], dynMask[32], expectedText[32], expectedMat[32], expectedLc[32];
    MDReconstructBuildSealMaterial(sealKey, buildSalt, dynMask);

    for (size_t i = 0; i < 32; i++) {
        expectedText[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ dynMask[(i + MD_BUILD_TEXT_ROT) & 31u] ^ ((MD_BUILD_TEXT_BIAS + i * MD_BUILD_TEXT_STEP) & 0xFFu));
        expectedMat[i]  = (uint8_t)(g_mdBinarySeal.matHashXor[i]  ^ dynMask[(i + MD_BUILD_MAT_ROT)  & 31u] ^ ((MD_BUILD_MAT_BIAS  + i * MD_BUILD_MAT_STEP)  & 0xFFu));
        expectedLc[i]   = (uint8_t)(g_mdBinarySeal.lcHashXor[i]   ^ dynMask[(i + MD_BUILD_LC_ROT)   & 31u] ^ ((MD_BUILD_LC_BIAS   + i * MD_BUILD_LC_STEP)   & 0xFFu));
    }

    uint8_t liveLc[32], liveText[32];
    if (!MDComputeMachOLoadCmdDigest(buildSalt, liveLc) || !MDConstTimeEqual(liveLc, expectedLc, 32) ||
        !MDComputeMultiTextDigest(buildSalt, liveText) || !MDConstTimeEqual(liveText, expectedText, 32)) {
        MDZeroMem(sealKey, sizeof(sealKey));
        MDZeroMem(buildSalt, sizeof(buildSalt));
        MDZeroMem(dynMask, sizeof(dynMask));
        MDZeroMem(expectedText, sizeof(expectedText));
        MDZeroMem(expectedMat, sizeof(expectedMat));
        MDZeroMem(expectedLc, sizeof(expectedLc));
        MDZeroMem(liveLc, sizeof(liveLc));
        MDZeroMem(liveText, sizeof(liveText));
        return NO;
    }

    uint8_t liveMat[32] = { 0 };
    BOOL hasMatrix = ((g_mdBinarySeal.flags & 0x01u) != 0);
    if (hasMatrix) {
        if (verifyFullMatrix || !g_matrixVerifiedOnce.load(std::memory_order_acquire)) {
            if (!MDComputeBundleMatrixAndTemplatesDigest(g_mdBinarySeal.matrixBytes, liveMat) ||
                !MDConstTimeEqual(liveMat, expectedMat, 32)) {
                MDZeroMem(sealKey, sizeof(sealKey));
                MDZeroMem(buildSalt, sizeof(buildSalt));
                MDZeroMem(dynMask, sizeof(dynMask));
                MDZeroMem(expectedText, sizeof(expectedText));
                MDZeroMem(expectedMat, sizeof(expectedMat));
                MDZeroMem(expectedLc, sizeof(expectedLc));
                MDZeroMem(liveLc, sizeof(liveLc));
                MDZeroMem(liveText, sizeof(liveText));
                MDZeroMem(liveMat, sizeof(liveMat));
                return NO;
            }
            g_matrixVerifiedOnce.store(true, std::memory_order_release);
        } else {
            char matName[32];
            MD_OBF_CSTR("md_shield.dat", matName);
            NSString *matPath = [[[NSBundle mainBundle] bundlePath]
                                 stringByAppendingPathComponent:[NSString stringWithUTF8String:matName]];
            MDZeroMem(matName, sizeof(matName));
            struct stat st{};
            if (stat(matPath.UTF8String, &st) != 0 || (uint64_t)st.st_size != g_mdBinarySeal.matrixBytes) {
                MDZeroMem(sealKey, sizeof(sealKey));
                MDZeroMem(buildSalt, sizeof(buildSalt));
                MDZeroMem(dynMask, sizeof(dynMask));
                MDZeroMem(expectedText, sizeof(expectedText));
                MDZeroMem(expectedMat, sizeof(expectedMat));
                MDZeroMem(expectedLc, sizeof(expectedLc));
                MDZeroMem(liveLc, sizeof(liveLc));
                MDZeroMem(liveText, sizeof(liveText));
                return NO;
            }
            memcpy(liveMat, expectedMat, 32);
        }
    }

    uint8_t msg[128];
    memcpy(msg, buildSalt, 32);
    memcpy(msg + 32, liveLc, 32);
    memcpy(msg + 64, liveText, 32);
    memcpy(msg + 96, liveMat, 32);

    uint8_t liveHmac[32], storedHmac[32];
    CCHmac(kCCHmacAlgSHA256, sealKey, sizeof(sealKey), msg, sizeof(msg), liveHmac);
    for (size_t i = 0; i < 32; i++) storedHmac[i] = g_mdBinarySeal.hmacTag[i];

    BOOL ok = MDConstTimeEqual(liveHmac, storedHmac, 32) ? YES : NO;

    MDZeroMem(sealKey, sizeof(sealKey));
    MDZeroMem(buildSalt, sizeof(buildSalt));
    MDZeroMem(dynMask, sizeof(dynMask));
    MDZeroMem(expectedText, sizeof(expectedText));
    MDZeroMem(expectedMat, sizeof(expectedMat));
    MDZeroMem(expectedLc, sizeof(expectedLc));
    MDZeroMem(liveLc, sizeof(liveLc));
    MDZeroMem(liveText, sizeof(liveText));
    MDZeroMem(liveMat, sizeof(liveMat));
    MDZeroMem(msg, sizeof(msg));
    MDZeroMem(liveHmac, sizeof(liveHmac));
    MDZeroMem(storedHmac, sizeof(storedHmac));
    return ok;
}

static BOOL MDHasInstrumentationThreads(void) {
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t threadCount = 0;
    if (task_threads(mach_task_self(), &threads, &threadCount) != KERN_SUCCESS) {
        return NO;
    }

    char t0[16], t1[16], t2[16], t3[16], t4[16];
    MD_OBF_CSTR("gum-js-loop", t0);
    MD_OBF_CSTR("pool-frida", t1);
    MD_OBF_CSTR("frida-gadget", t2);
    MD_OBF_CSTR("hluda", t3);
    MD_OBF_CSTR("florida", t4);
    const char *tokens[5] = { t0, t1, t2, t3, t4 };

    BOOL detected = NO;
    for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
        if (!detected) {
            pthread_t pt = pthread_from_mach_thread_np(threads[i]);
            if (pt) {
                char name[128] = { 0 };
                if (pthread_getname_np(pt, name, sizeof(name)) == 0 && name[0] != '\0') {
                    for (int k = 0; k < 5; k++) {
                        if (strcasestr(name, tokens[k]) != nullptr) {
                            detected = YES;
                            break;
                        }
                    }
                    MDZeroMem(name, sizeof(name));
                }
            }
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, threadCount * sizeof(thread_act_t));
    MDZeroMem(t0, sizeof(t0)); MDZeroMem(t1, sizeof(t1)); MDZeroMem(t2, sizeof(t2));
    MDZeroMem(t3, sizeof(t3)); MDZeroMem(t4, sizeof(t4));
    return detected;
}

static BOOL MDHasBlockedDylib(void) {
    char envFrida1[24], envFrida2[24], envInsert[32];
    MD_OBF_CSTR("FRIDA_AGENT", envFrida1);
    MD_OBF_CSTR("FRIDA_SERVER", envFrida2);
    MD_OBF_CSTR("DYLD_INSERT_LIBRARIES", envInsert);

    const char *f1 = getenv(envFrida1);
    const char *f2 = getenv(envFrida2);
    const char *insEnv = getenv(envInsert);
    MDZeroMem(envFrida1, sizeof(envFrida1));
    MDZeroMem(envFrida2, sizeof(envFrida2));
    MDZeroMem(envInsert, sizeof(envInsert));

    if ((f1 && f1[0] != '\0') || (f2 && f2[0] != '\0')) {
        return YES;
    }

    char n0[16], n1[16], n2[24], n3[16], n4[20], n5[20], n6[16], n7[16], n8[16], n9[20];
    char n10[16], n11[16], n12[16], n13[16], n14[16], n15[16], n16[16], n17[16], n18[16], n19[16];
    char n20[16], n21[16], n22[16], n23[16], n24[16], n25[16], n26[16], n27[16];
    MD_OBF_CSTR("frida", n0);
    MD_OBF_CSTR("cycript", n1);
    MD_OBF_CSTR("sslkillswitch", n2);
    MD_OBF_CSTR("libflex", n3);
    MD_OBF_CSTR("flexloader", n4);
    MD_OBF_CSTR("revealserver", n5);
    MD_OBF_CSTR("igamegod", n6);
    MD_OBF_CSTR("h5gg", n7);
    MD_OBF_CSTR("satella", n8);
    MD_OBF_CSTR("localiapstore", n9);
    MD_OBF_CSTR("libdobby", n10);
    MD_OBF_CSTR("flexing", n11);
    MD_OBF_CSTR("crack", n12);
    MD_OBF_CSTR("keybypass", n13);
    MD_OBF_CSTR("trollfools", n14);
    MD_OBF_CSTR("fishhook", n15);
    MD_OBF_CSTR("libgum", n16);
    MD_OBF_CSTR("hluda", n17);
    MD_OBF_CSTR("florida", n18);
    MD_OBF_CSTR("shadowhook", n19);
    MD_OBF_CSTR("hookzz", n20);
    MD_OBF_CSTR("dumpdecrypted", n21);
    MD_OBF_CSTR("bfinject", n22);
    MD_OBF_CSTR("objection", n23);
    MD_OBF_CSTR("zyrex", n24);
    MD_OBF_CSTR("mindzegate", n25);
    MD_OBF_CSTR("cheatiosvip", n26);
    MD_OBF_CSTR("crackcyipa", n27);
    const char *needles[28] = {
        n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11,
        n12, n13, n14, n15, n16, n17, n18, n19, n20, n21, n22, n23,
        n24, n25, n26, n27
    };

    BOOL hit = NO;
    if (insEnv && insEnv[0] != '\0') {
        for (int k = 0; k < 28; k++) {
            if (strcasestr(insEnv, needles[k]) != nullptr) {
                hit = YES;
                break;
            }
        }
    }

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 1; i < count && !hit; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (MDIsSystemDylibPath(name)) continue;
        for (int k = 0; k < 28; k++) {
            if (strcasestr(name, needles[k]) != nullptr) {
                hit = YES;
                break;
            }
        }
    }

    MDZeroMem(n0, sizeof(n0)); MDZeroMem(n1, sizeof(n1)); MDZeroMem(n2, sizeof(n2)); MDZeroMem(n3, sizeof(n3));
    MDZeroMem(n4, sizeof(n4)); MDZeroMem(n5, sizeof(n5)); MDZeroMem(n6, sizeof(n6)); MDZeroMem(n7, sizeof(n7));
    MDZeroMem(n8, sizeof(n8)); MDZeroMem(n9, sizeof(n9)); MDZeroMem(n10, sizeof(n10)); MDZeroMem(n11, sizeof(n11));
    MDZeroMem(n12, sizeof(n12)); MDZeroMem(n13, sizeof(n13)); MDZeroMem(n14, sizeof(n14)); MDZeroMem(n15, sizeof(n15));
    MDZeroMem(n16, sizeof(n16)); MDZeroMem(n17, sizeof(n17)); MDZeroMem(n18, sizeof(n18)); MDZeroMem(n19, sizeof(n19));
    MDZeroMem(n20, sizeof(n20)); MDZeroMem(n21, sizeof(n21)); MDZeroMem(n22, sizeof(n22)); MDZeroMem(n23, sizeof(n23));
    MDZeroMem(n24, sizeof(n24)); MDZeroMem(n25, sizeof(n25)); MDZeroMem(n26, sizeof(n26)); MDZeroMem(n27, sizeof(n27));
    return hit;
}

static BOOL MDShieldFastTokenOK(void) {
    uint64_t a = g_capStateA.load(std::memory_order_acquire) ^ MD_BUILD_MASK_A;
    uint64_t b = ~(g_capStateB.load(std::memory_order_acquire) ^ MD_BUILD_MASK_B);
    uint64_t expected = (MD_BUILD_CAP_PART_A ^ MD_BUILD_CAP_PART_B);
    uint64_t sh = g_mdSealShadow ^ MD_BUILD_SHADOW_MSK;
    return (a == expected && b == expected && g_mdSealArmed == MD_BUILD_ARM_MAGIC &&
            sh == MD_BUILD_SHADOW_VAL) ? YES : NO;
}

} // namespace

__attribute__((constructor(101)))
static void MDShieldEarlyConstructorCheck(void) {
    MDApplyAttachGuard();

    const void *mainBase = _dyld_get_image_header(0);
    APIClientRequireSealedCore();
    if (MDDebuggerAttached() ||
        !MDVerifyCodePagesRX() ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnvironmentIntegrityOK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyLive, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyRenderTick, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnforceIntegrityOrTerminate, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldSyncWithSDK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&APIClientValidConfirmed, mainBase) ||
        !MDFunctionPrologueOK((const void *)&APIClientIsValid, mainBase) ||
        !MDFunctionPrologueOK((const void *)&APIClientPerformAuthorized, mainBase) ||
        !MDFunctionPrologueOK((const void *)&APIClientContentKey, mainBase) ||
        MDHasBlockedDylib() ||
        MDHasInstrumentationThreads()) {
        MD_INLINE_TERMINATE();
        MDTerminateAppNow();
    }

    if (g_mdBinarySeal.sealedFlag != MD_BUILD_SEAL_FLAG || (g_mdBinarySeal.flags & 0x02u) == 0) {
        MD_INLINE_TERMINATE();
        MDTerminateAppNow();
    }

    uint8_t sealKey[32], buildSalt[32], dynMask[32], expectedText[32], liveText[32], expectedLc[32], liveLc[32];
    MDReconstructBuildSealMaterial(sealKey, buildSalt, dynMask);
    for (size_t i = 0; i < 32; i++) {
        expectedText[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ dynMask[(i + MD_BUILD_TEXT_ROT) & 31u] ^ ((MD_BUILD_TEXT_BIAS + i * MD_BUILD_TEXT_STEP) & 0xFFu));
        expectedLc[i]   = (uint8_t)(g_mdBinarySeal.lcHashXor[i]   ^ dynMask[(i + MD_BUILD_LC_ROT)   & 31u] ^ ((MD_BUILD_LC_BIAS   + i * MD_BUILD_LC_STEP)   & 0xFFu));
    }

    BOOL match = MDComputeMachOLoadCmdDigest(buildSalt, liveLc) &&
                 MDConstTimeEqual(liveLc, expectedLc, 32) &&
                 MDComputeMultiTextDigest(buildSalt, liveText) &&
                 MDConstTimeEqual(liveText, expectedText, 32);

    MDZeroMem(sealKey, sizeof(sealKey));
    MDZeroMem(buildSalt, sizeof(buildSalt));
    MDZeroMem(dynMask, sizeof(dynMask));
    MDZeroMem(expectedText, sizeof(expectedText));
    MDZeroMem(liveText, sizeof(liveText));
    MDZeroMem(expectedLc, sizeof(expectedLc));
    MDZeroMem(liveLc, sizeof(liveLc));
    if (!match) {
        MD_INLINE_TERMINATE();
        MDTerminateAppNow();
    }

    // Arm core native C integrity, helper & gate watches before main() runs.
    const void *coreFuncs[] = {
        (const void *)&MDShieldEnvironmentIntegrityOK,
        (const void *)&MDShieldEnforceIntegrityOrTerminate,
        (const void *)&MDShieldVerifyLive,
        (const void *)&MDShieldVerifyRenderTick,
        (const void *)&MDShieldSyncWithSDK,
        (const void *)&MDShieldStartWatchdog,
        (const void *)&MDShieldInvalidateLease,
        (const void *)&MDShieldMarkObjCWatchesArmed,
        (const void *)&MDBrandVerifyInfoPlistIntegrity,
        (const void *)&MDVerifySealedArtifacts,
        (const void *)&MDComputeMultiTextDigest,
        (const void *)&MDComputeMachOLoadCmdDigest,
        (const void *)&MDHasBlockedDylib,
        (const void *)&MDHasInstrumentationThreads,
        (const void *)&MDVerifyCodePagesRX,
        (const void *)&MDVerifyLazyPtrsOK,
        (const void *)&MDVerifyWatchedEntries,
        (const void *)&MDFunctionPrologueOK,
        (const void *)&MDDebuggerAttached,
        (const void *)&APIClientValidConfirmed,
        (const void *)&APIClientIsValid,
        (const void *)&APIClientPerformAuthorized,
        (const void *)&APIClientContentKey,
        (const void *)&APIClientStartAuthorizationWithEvents,
        (const void *)&APIClientHandleOpenURL,
        (const void *)&StartESPHost,
        (const void *)&StopESPHost,
        (const void *)&kernelBootStart,
        (const void *)&kernelBootStartKernelOnly,
        (const void *)&HUDMainEntry,
        (const void *)&ESPPrefsAnyESPEnabled,
    };
    pthread_mutex_lock(&gWatchMutex);
    for (const void *raw : coreFuncs) {
        const void *p = MDStripPtr(raw);
        if (!MDFunctionPrologueOK(p, mainBase)) {
            pthread_mutex_unlock(&gWatchMutex);
            MDTerminateAppNow();
        }
        MDRegisterWatchLocked(p, 0, Nil, nullptr);
    }
    pthread_mutex_unlock(&gWatchMutex);

    if (!MDVerifyLazyPtrsOK(YES)) {
        MDTerminateAppNow();
    }
}

#pragma mark - Public C Interface

void MDShieldProtectHostFunc(const void *fn) {
    const void *p = MDStripPtr(fn);
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK(p, mainBase)) {
        MDTerminateAppNow();
    }
    pthread_mutex_lock(&gWatchMutex);
    MDRegisterWatchLocked(p, 0, Nil, nullptr);
    pthread_mutex_unlock(&gWatchMutex);
    APIClientProtectHostFunction(fn);
}

void MDShieldProtectHostMethod(Class cls, SEL sel) {
    if (!cls || !sel) return;
    uint8_t kind = 1;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        m = class_getClassMethod(cls, sel);
        kind = 2;
    }
    if (!m) {
        MDTerminateAppNow();
    }
    const void *imp = MDStripPtr((const void *)method_getImplementation(m));
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK(imp, mainBase)) {
        MDTerminateAppNow();
    }
    pthread_mutex_lock(&gWatchMutex);
    MDRegisterWatchLocked(imp, kind, cls, sel);
    pthread_mutex_unlock(&gWatchMutex);
    APIClientProtectHostMethod(cls, sel);
}

void MDShieldMarkObjCWatchesArmed(void) {
    g_objcWatchesArmed.store(true, std::memory_order_release);
}

BOOL MDShieldEnvironmentIntegrityOK(NSString **outReason) {
    if (MDDebuggerAttached()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện trình gỡ lỗi đang gắn vào tiến trình.");
        return NO;
    }
    if (!MDVerifyCodePagesRX()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện thay đổi quyền bộ nhớ vùng mã thực thi.");
        return NO;
    }
    if (!MDBrandVerifyInfoPlistIntegrity()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện chỉnh sửa thông tin gói ứng dụng.");
        return NO;
    }
    if (!MDVerifySealedArtifacts(NO)) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện thay đổi mã thực thi hoặc dữ liệu ứng dụng.");
        return NO;
    }
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK((const void *)&MDShieldEnvironmentIntegrityOK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyLive, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyRenderTick, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnforceIntegrityOrTerminate, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldSyncWithSDK, mainBase) ||
        !MDVerifyWatchedEntries(mainBase)) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện sửa đổi hàm kiểm tra.");
        return NO;
    }
    if (MDHasBlockedDylib() || MDHasInstrumentationThreads() || !MDVerifyLazyPtrsOK(NO) ||
        !MDShieldVerifyMainImageSelectors()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện thư viện hoặc liên kết runtime bất thường.");
        return NO;
    }
    return YES;
}

BOOL MDShieldKeyFormatValid(NSString *keyOrMasked) {
    if (![keyOrMasked isKindOfClass:[NSString class]]) return NO;
    NSString *trimmed = [[keyOrMasked stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    NSArray<NSString *> *prefixes = @[
        MD_OBF_STR("VANHUMINDZE-"),
        MD_OBF_STR("MINHDUC-"),
        MD_OBF_STR("MINDZE-"),
    ];
    NSUInteger pLen = 0u;
    for (NSString *prefix in prefixes) {
        if ([trimmed hasPrefix:prefix]) {
            pLen = prefix.length;
            break;
        }
    }
    if (pLen == 0u) return NO;
    NSUInteger len = trimmed.length;

    auto isAlnum = [](unichar c) -> bool {
        return (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    };

    // Exact full key: <PREFIX>-XXXX-XXXX-XXXX (pLen + 14 chars)
    if (len == pLen + 14u) {
        if ([trimmed characterAtIndex:(pLen + 4u)] != '-' ||
            [trimmed characterAtIndex:(pLen + 9u)] != '-') {
            return NO;
        }
        for (NSUInteger i = pLen; i < len; i++) {
            if (i == pLen + 4u || i == pLen + 9u) continue;
            if (!isAlnum([trimmed characterAtIndex:i])) return NO;
        }
        return YES;
    }
    // Server-masked key: <PREFIX>-****-XXXX (or <PREFIX>-****-****-XXXX)
    if (len >= pLen + 9u && len <= pLen + 17u && [trimmed characterAtIndex:(len - 5u)] == '-') {
        NSUInteger stars = 0;
        for (NSUInteger i = pLen; i < len - 5u; i++) {
            unichar c = [trimmed characterAtIndex:i];
            if (c == '*') stars++;
            else if (c != '-') return NO;
        }
        if (stars < 4u) return NO;
        for (NSUInteger i = len - 4u; i < len; i++) {
            if (!isAlnum([trimmed characterAtIndex:i])) return NO;
        }
        return YES;
    }
    return NO;
}

static BOOL MDContentKeyLooksNonDegenerate(NSData *ck) {
    if (![ck isKindOfClass:[NSData class]] || ck.length != 32u) return NO;
    const uint8_t *b = (const uint8_t *)ck.bytes;
    uint8_t accOr = 0u;
    bool allSame = true;
    for (size_t i = 0; i < 32u; i++) {
        accOr |= b[i];
        if (b[i] != b[0]) allSame = false;
    }
    return (accOr != 0u && !allSame) ? YES : NO;
}

BOOL MDShieldVerifyMainImageSelectors(void) {
    const void *mainBase = _dyld_get_image_header(0);
    if (!mainBase) return NO;

    auto checkMethod = [mainBase](Class cls, SEL sel) -> BOOL {
        if (!cls || !sel) return YES;
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return YES;
        const void *imp = MDStripPtr((const void *)method_getImplementation(m));
        if (!imp) return NO;
        Dl_info info{};
        if (dladdr(imp, &info) == 0 || info.dli_fbase != mainBase) return NO;
        return YES;
    };

    Class licCls = NSClassFromString(MD_OBF_STR("_0x913726c"));
    if (licCls) {
        if (!checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("_0x92fea67"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("_0x92f2200"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("currentKey"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("isLifetime"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("maxDevices"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("isAuthorized"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("refreshMetadataFromSDK"))) ||
            !checkMethod(licCls, NSSelectorFromString(MD_OBF_STR("startWithAuthorizedHandler:revokedHandler:")))) {
            return NO;
        }
    }
    Class gvcCls = NSClassFromString(MD_OBF_STR("_0x91065d9"));
    if (gvcCls) {
        if (!checkMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("viewWillAppear:"))) ||
            !checkMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("_0x92c4c4c"))) ||
            !checkMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("_0x92595c8"))) ||
            !checkMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("_0x926761a:")))) {
            return NO;
        }
    }
    Class setCls = NSClassFromString(MD_OBF_STR("_0x91cbccc"));
    if (setCls) {
        if (!checkMethod(setCls, NSSelectorFromString(MD_OBF_STR("viewWillAppear:"))) ||
            !checkMethod(setCls, NSSelectorFromString(MD_OBF_STR("contact"))) ||
            !checkMethod(setCls, NSSelectorFromString(MD_OBF_STR("_0x92f70b6")))) {
            return NO;
        }
    }
    return YES;
}

void MDShieldEnforceIntegrityOrTerminate(uint32_t siteId) {
    (void)siteId;
    BOOL fullMatrix = !g_matrixVerifiedOnce.load(std::memory_order_acquire);
    if (MDDebuggerAttached() ||
        !MDVerifyCodePagesRX() ||
        !MDBrandVerifyInfoPlistIntegrity() ||
        !MDVerifySealedArtifacts(fullMatrix) ||
        !MDShieldEnvironmentIntegrityOK(nil)) {
        GameOffsetsLockAndScrub();
        MD_INLINE_TERMINATE();
        MDTerminateAppNow();
    }
}

void MDShieldStartWatchdog(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        g_watchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        if (!g_watchdogTimer) return;
        dispatch_source_set_timer(g_watchdogTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                                  (uint64_t)(2.5 * NSEC_PER_SEC),
                                  (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(g_watchdogTimer, ^{
            @autoreleasepool {
                MDShieldEnforceIntegrityOrTerminate(0x9001u);
            }
        });
        dispatch_resume(g_watchdogTimer);
    });
}

BOOL MDShieldSyncWithSDK(void) {
    APIClientRequireSealedCore();
    MDShieldEnforceIntegrityOrTerminate(0x9002u);
    if (!MDShieldVerifyMainImageSelectors()) {
        MDShieldInvalidateLease();
        return NO;
    }
    BOOL sdkValid = APIClientValidConfirmed() &&
                    APIClientIsValid() &&
                    APIClientPerformAuthorized(MD_OBF_STR("paid"), nil, nil);
    if (!sdkValid) {
        MDShieldInvalidateLease();
        return NO;
    }

    NSData *contentKey = APIClientContentKey();
    if (!MDContentKeyLooksNonDegenerate(contentKey)) {
        MDShieldInvalidateLease();
        return NO;
    }

    NSString *activeKey = APIClientRenderTemplate(MD_OBF_STR("%tserver_key%"));
    if (!MDShieldKeyFormatValid(activeKey)) {
        MDShieldInvalidateLease();
        return NO;
    }

    uint64_t expectedCap = (MD_BUILD_CAP_PART_A ^ MD_BUILD_CAP_PART_B);
    g_capStateA.store(expectedCap ^ MD_BUILD_MASK_A, std::memory_order_release);
    g_capStateB.store((~expectedCap) ^ MD_BUILD_MASK_B, std::memory_order_release);
    g_mdCapWordA = expectedCap ^ MD_BUILD_MASK_A;
    g_mdCapWordB = (~expectedCap) ^ MD_BUILD_MASK_B;
    g_mdSealShadow = MD_BUILD_SHADOW_VAL ^ MD_BUILD_SHADOW_MSK;
    g_mdSealArmed = MD_BUILD_ARM_MAGIC;
    GameOffsetsReload();
    return YES;
}

void MDShieldInvalidateLease(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
    g_mdSealShadow = 0;
    g_mdSealArmed = 0;
    GameOffsetsLockAndScrub();
}

BOOL MDShieldUnlockGameOffsets(const volatile void *slotPtr,
                               size_t slotBytes,
                               uint32_t slotIndex,
                               void *outStruct,
                               size_t outStructBytes) {
    if (!outStruct || outStructBytes == 0u) return NO;
    MDZeroMem(outStruct, outStructBytes);

    if (!slotPtr || slotBytes < 72u + (outStructBytes * 2u)) return NO;
    if (!MDShieldInlineGateCheck() || !MDShieldVerifyMainImageSelectors()) return NO;
    if (!APIClientValidConfirmed() || !APIClientIsValid() ||
        !APIClientPerformAuthorized(MD_OBF_STR("paid"), nil, nil)) {
        return NO;
    }
    NSData *contentKey = APIClientContentKey();
    if (!MDContentKeyLooksNonDegenerate(contentKey)) return NO;
    NSString *activeKey = APIClientRenderTemplate(MD_OBF_STR("%tserver_key%"));
    if (!MDShieldKeyFormatValid(activeKey)) return NO;

    const volatile uint8_t *raw = (const volatile uint8_t *)slotPtr;
    if (raw[16] != MD_BUILD_OFFSETS_FLAG) return NO;

    const uint32_t slotCount = (raw[17] >= 2u && raw[17] <= 8u) ? (uint32_t)raw[17] : 2u;
    if (slotIndex >= slotCount || slotBytes < 72u + (outStructBytes * (size_t)slotCount)) return NO;

    uint32_t storedStructBytes =
        (uint32_t)raw[20] |
        ((uint32_t)raw[21] << 8) |
        ((uint32_t)raw[22] << 16) |
        ((uint32_t)raw[23] << 24);
    if (storedStructBytes != (uint32_t)outStructBytes) return NO;

    // Independently recompute live code/header/bundle digests so stubbing MDVerifySealedArtifacts
    // cannot produce the decryption key for GameOffsets.
    uint8_t sealKey[32], buildSalt[32], dynMask[32];
    MDReconstructBuildSealMaterial(sealKey, buildSalt, dynMask);

    uint8_t liveLc[32] = {0}, liveText[32] = {0}, liveMat[32] = {0};
    BOOL hasMatrix = ((g_mdBinarySeal.flags & 0x01u) != 0);
    BOOL digestOk = MDComputeMachOLoadCmdDigest(buildSalt, liveLc) &&
                    MDComputeMultiTextDigest(buildSalt, liveText);
    if (digestOk && hasMatrix) {
        digestOk = MDComputeBundleMatrixAndTemplatesDigest(g_mdBinarySeal.matrixBytes, liveMat);
    }
    if (!digestOk) {
        MDZeroMem(sealKey, sizeof(sealKey));
        MDZeroMem(buildSalt, sizeof(buildSalt));
        MDZeroMem(dynMask, sizeof(dynMask));
        MDZeroMem(liveLc, sizeof(liveLc));
        MDZeroMem(liveText, sizeof(liveText));
        MDZeroMem(liveMat, sizeof(liveMat));
        return NO;
    }

    // offsetKey = HMAC-SHA256(sealKey, "MD-OFFSETS-V7:" || liveText || liveLc || liveMat)
    char prefixBuf[20];
    MD_OBF_CSTR("MD-OFFSETS-V7:", prefixBuf);
    const size_t prefixLen = strlen(prefixBuf);
    uint8_t kdfMsg[128];
    memcpy(kdfMsg, prefixBuf, prefixLen);
    memcpy(kdfMsg + prefixLen, liveText, 32u);
    memcpy(kdfMsg + prefixLen + 32u, liveLc, 32u);
    memcpy(kdfMsg + prefixLen + 64u, liveMat, 32u);

    uint8_t offsetKey[32] = {0};
    CCHmac(kCCHmacAlgSHA256, sealKey, 32u, kdfMsg, prefixLen + 96u, offsetKey);

    MDZeroMem(prefixBuf, sizeof(prefixBuf));
    MDZeroMem(kdfMsg, sizeof(kdfMsg));
    MDZeroMem(sealKey, sizeof(sealKey));
    MDZeroMem(buildSalt, sizeof(buildSalt));
    MDZeroMem(dynMask, sizeof(dynMask));
    MDZeroMem(liveLc, sizeof(liveLc));
    MDZeroMem(liveText, sizeof(liveText));
    MDZeroMem(liveMat, sizeof(liveMat));

    uint8_t nonce[16];
    uint8_t storedTag[32];
    for (size_t i = 0; i < 16u; i++) nonce[i] = raw[24u + i];
    for (size_t i = 0; i < 32u; i++) storedTag[i] = raw[40u + i];

    const size_t totalCtLen = outStructBytes * (size_t)slotCount;
    std::vector<uint8_t> ct(totalCtLen);
    for (size_t i = 0; i < totalCtLen; i++) ct[i] = raw[72u + i];

    // Authenticate HMAC-SHA256(offsetKey, nonce || ct)
    CCHmacContext hmacCtx;
    uint8_t liveTag[32] = {0};
    CCHmacInit(&hmacCtx, kCCHmacAlgSHA256, offsetKey, sizeof(offsetKey));
    CCHmacUpdate(&hmacCtx, nonce, sizeof(nonce));
    CCHmacUpdate(&hmacCtx, ct.data(), ct.size());
    CCHmacFinal(&hmacCtx, liveTag);
    MDZeroMem(&hmacCtx, sizeof(hmacCtx));

    if (!MDConstTimeEqual(liveTag, storedTag, 32u)) {
        MDZeroMem(liveTag, sizeof(liveTag));
        MDZeroMem(storedTag, sizeof(storedTag));
        MDZeroMem(offsetKey, sizeof(offsetKey));
        MDZeroMem(nonce, sizeof(nonce));
        MDZeroMem(ct.data(), ct.size());
        return NO;
    }

    // Decrypt via SHA-256 CTR keystream: SHA256(offsetKey || nonce || le32(blk))
    std::vector<uint8_t> plain(totalCtLen);
    uint8_t blockIn[32u + 16u + 4u];
    memcpy(blockIn, offsetKey, 32u);
    memcpy(blockIn + 32u, nonce, 16u);
    uint32_t blk = 0u;
    size_t pos = 0u;
    while (pos < totalCtLen) {
        blockIn[48] = (uint8_t)(blk & 0xFFu);
        blockIn[49] = (uint8_t)((blk >> 8) & 0xFFu);
        blockIn[50] = (uint8_t)((blk >> 16) & 0xFFu);
        blockIn[51] = (uint8_t)((blk >> 24) & 0xFFu);
        uint8_t ks[32];
        CC_SHA256(blockIn, sizeof(blockIn), ks);
        size_t take = (totalCtLen - pos < 32u) ? (totalCtLen - pos) : 32u;
        for (size_t j = 0; j < take; j++) {
            plain[pos + j] = (uint8_t)(ct[pos + j] ^ ks[j]);
        }
        MDZeroMem(ks, sizeof(ks));
        pos += take;
        blk++;
    }

    const size_t srcOff = (size_t)slotIndex * outStructBytes;
    memcpy(outStruct, plain.data() + srcOff, outStructBytes);

    MDZeroMem(blockIn, sizeof(blockIn));
    MDZeroMem(liveTag, sizeof(liveTag));
    MDZeroMem(storedTag, sizeof(storedTag));
    MDZeroMem(offsetKey, sizeof(offsetKey));
    MDZeroMem(nonce, sizeof(nonce));
    MDZeroMem(ct.data(), ct.size());
    MDZeroMem(plain.data(), plain.size());
    return YES;
}

BOOL MDShieldVerifyLive(uint32_t siteId) {
    MDShieldEnforceIntegrityOrTerminate(siteId);
    return MDShieldSyncWithSDK();
}

BOOL MDShieldVerifyRenderTick(void) {
    if (!MDShieldFastTokenOK()) return NO;

    static std::atomic<double> sLastHeavyCheck{0.0};
    static std::atomic<bool> sLiveOK{true};
    static std::atomic<bool> sCheckInFlight{false};
    static dispatch_queue_t sVerifyQueue = nil;
    static dispatch_once_t sVerifyOnce;
    dispatch_once(&sVerifyOnce, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        sVerifyQueue = dispatch_queue_create("com.md.shield.verify", attr);
    });

    double now = CACurrentMediaTime();
    double prev = sLastHeavyCheck.load(std::memory_order_relaxed);
    if (now - prev >= 5.0) {
        if (sLastHeavyCheck.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
            bool expected = false;
            if (sCheckInFlight.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
                dispatch_async(sVerifyQueue, ^{
                    @autoreleasepool {
                        BOOL ok = MDShieldVerifyLive(0x9003u);
                        sLiveOK.store(ok ? true : false, std::memory_order_release);
                        sCheckInFlight.store(false, std::memory_order_release);
                    }
                });
            }
        }
    }
    return sLiveOK.load(std::memory_order_acquire) ? YES : NO;
}
