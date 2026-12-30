#define APICLIENT_NO_AUTO_SETUP 1
#import "MDShield.h"
#import "MDBrand.h"
#import "APIClient.h"
#import "ESPPrefs.h"

#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#include <atomic>
#include <dirent.h>
#include <dlfcn.h>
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

static constexpr size_t kMaxCodeWatches = 64u;
static constexpr size_t kMinCoreWatches = 20u;
static constexpr size_t kMinFullWatches = 30u;

static std::atomic<uint64_t> g_capStateA{0};
static std::atomic<uint64_t> g_capStateB{0};
static std::atomic<bool>     g_matrixVerifiedOnce{false};
static std::atomic<bool>     g_objcWatchesArmed{false};
static std::atomic<bool>     g_laSymFreezeArmed{false};
static uint8_t               g_laSymBaseline[32] = { 0 };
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
    char sysPfx[16], usrPfx[16];
    MD_OBF_CSTR("/System/", sysPfx);
    MD_OBF_CSTR("/usr/lib/", usrPfx);
    BOOL ok = (strncmp(path, sysPfx, strlen(sysPfx)) == 0) ||
              (strncmp(path, usrPfx, strlen(usrPfx)) == 0);
    MDZeroMem(sysPfx, sizeof(sysPfx));
    MDZeroMem(usrPfx, sizeof(usrPfx));
    return ok;
}

static BOOL MDDebuggerAttached(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info{};
    size_t sz = sizeof(info);
    if (sysctl(mib, 4, &info, &sz, nullptr, 0) != 0) {
        return NO;
    }
    return ((info.kp_proc.p_flag & 0x00000800) != 0) ? YES : NO;
}

static void MDApplyAttachGuard(void) {
    char kLib[64], pSym[16];
    MD_OBF_CSTR("/usr/lib/system/libsystem_kernel.dylib", kLib);
    MD_OBF_CSTR("ptrace", pSym);
    void *h = dlopen(kLib, RTLD_NOW | RTLD_LOCAL);
    if (h) {
        typedef int (*MDPtraceFn)(int, pid_t, caddr_t, int);
        void *sym = dlsym(h, pSym);
        Dl_info info{};
        if (sym && dladdr(MDStripPtr(sym), &info) != 0 &&
            info.dli_fname && MDIsSystemDylibPath(info.dli_fname)) {
            MDPtraceFn fn = (MDPtraceFn)sym;
            (void)fn(31 /* PT_DENY_ATTACH */, 0, (caddr_t)0, 0);
        }
    }
    MDZeroMem(kLib, sizeof(kLib));
    MDZeroMem(pSym, sizeof(pSym));
}

__attribute__((noreturn))
static void MDTerminateAppNow(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
    g_mdSealShadow = 0;
    g_mdSealArmed = 0;
    fflush(stdout);
    fflush(stderr);
    exit(0);
    kill(getpid(), SIGKILL);
    _exit(0);
    __builtin_trap();
}

static BOOL MDFunctionPrologueOK(const void *rawFn, const void *mainBase) {
    const void *fn = MDStripPtr(rawFn);
    if (!fn) return NO;

    Dl_info info{};
    if (dladdr(fn, &info) == 0 || !info.dli_fbase) return NO;
    if (mainBase && info.dli_fbase != mainBase) return NO;

#if defined(__arm64__) || defined(__aarch64__)
    const uint32_t *ins = (const uint32_t *)fn;
    uint32_t i0 = ins[0];
    uint32_t i1 = ins[1];
    uint32_t i2 = ins[2];
    if (i0 == 0xD65F03C0u) return NO;
    if (i1 == 0xD65F03C0u &&
        ((i0 & 0xFFE0001Fu) == 0x52800000u ||
         (i0 & 0xFFE0001Fu) == 0xD2800000u ||
         (i0 & 0xFFE0001Fu) == 0x12800000u)) {
        return NO;
    }
    if ((i0 == 0x58000050u && i1 == 0xD61F0200u) || (i0 == 0x58000051u && i1 == 0xD61F0220u)) {
        return NO;
    }
    if ((i0 & 0xFC000000u) == 0x14000000u) return NO;
    if ((i0 & 0xFFE0001Fu) == 0xD4200000u || (i1 & 0xFFE0001Fu) == 0xD4200000u) return NO;
    if (i0 == 0xD503201Fu && (i1 == 0xD65F03C0u || i2 == 0xD65F03C0u)) return NO;
#endif
    return YES;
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
}

static BOOL MDVerifyWatchedEntries(const void *mainBase) {
    pthread_mutex_lock(&gWatchMutex);
    BOOL ok = YES;
    const size_t minNeeded = g_objcWatchesArmed.load(std::memory_order_acquire)
                                 ? kMinFullWatches
                                 : kMinCoreWatches;
    if (gCodeWatchCount < minNeeded) {
        pthread_mutex_unlock(&gWatchMutex);
        return NO;
    }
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

static BOOL MDVerifyLazyPtrsOK(BOOL initBaseline) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr) return NO;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);

    uintptr_t laStart = 0, stubStart = 0;
    uint64_t laSize = 0, stubSize = 0;
    if (!MDFindMachOSection(hdr, slide, "__DATA", "__la_symbol_ptr", &laStart, &laSize) ||
        laStart == 0 || laSize < sizeof(uintptr_t)) {
        return YES;
    }
    (void)MDFindMachOSection(hdr, slide, "__TEXT", "__stub_helper", &stubStart, &stubSize);

    const uintptr_t *slots = (const uintptr_t *)laStart;
    const size_t count = (size_t)(laSize / sizeof(uintptr_t));
    BOOL allEagerResolved = YES;

    for (size_t i = 0; i < count; i++) {
        uintptr_t raw = slots[i];
        uintptr_t ptr = (uintptr_t)MDStripPtr((const void *)raw);
        if (ptr == 0) continue;
        if (stubStart != 0 && ptr >= stubStart && ptr < (stubStart + (uintptr_t)stubSize)) {
            allEagerResolved = NO;
            continue;
        }
        Dl_info info{};
        if (dladdr((const void *)ptr, &info) == 0 || !info.dli_fname) {
            return NO;
        }
        if (!MDIsSystemDylibPath(info.dli_fname)) {
            return NO;
        }
    }

    if (initBaseline && allEagerResolved) {
        CC_SHA256((const void *)laStart, (CC_LONG)laSize, g_laSymBaseline);
        g_laSymFreezeArmed.store(true, std::memory_order_release);
    } else if (g_laSymFreezeArmed.load(std::memory_order_acquire)) {
        uint8_t liveDigest[32];
        CC_SHA256((const void *)laStart, (CC_LONG)laSize, liveDigest);
        BOOL match = MDConstTimeEqual(liveDigest, g_laSymBaseline, 32) ? YES : NO;
        MDZeroMem(liveDigest, sizeof(liveDigest));
        if (!match) return NO;
    }
    return YES;
}

static BOOL MDComputeMachOLoadCmdDigest(const uint8_t buildSalt[32], uint8_t outDigest[32]) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, buildSalt, 32);

    uint32_t hdrFields[5] = {
        hdr->magic,
        (uint32_t)hdr->cputype,
        (uint32_t)hdr->cpusubtype,
        hdr->filetype,
        hdr->flags,
    };
    CC_SHA256_Update(&ctx, hdrFields, (CC_LONG)sizeof(hdrFields));

    uint32_t nonSigCmds = 0;
    uint32_t loadDylibCnt = 0;
    const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
    const uint8_t *cmdEnd = cmdPtr + hdr->sizeofcmds;

    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (cmdPtr + sizeof(struct load_command) > cmdEnd) return NO;
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdEnd) return NO;

        if (lc->cmd == LC_CODE_SIGNATURE || lc->cmd == LC_UUID) {
            cmdPtr += lc->cmdsize;
            continue;
        }
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (strncmp(seg->segname, "__LINKEDIT", 16) == 0) {
                cmdPtr += lc->cmdsize;
                continue;
            }
        }

        nonSigCmds++;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB ||
            lc->cmd == LC_REEXPORT_DYLIB || lc->cmd == LC_LAZY_LOAD_DYLIB ||
            lc->cmd == LC_LOAD_UPWARD_DYLIB || lc->cmd == LC_RPATH) {
            loadDylibCnt++;
        }
        CC_SHA256_Update(&ctx, cmdPtr, (CC_LONG)lc->cmdsize);
        cmdPtr += lc->cmdsize;
    }

    uint32_t counts[2] = { nonSigCmds, loadDylibCnt };
    CC_SHA256_Update(&ctx, counts, (CC_LONG)sizeof(counts));
    CC_SHA256_Final(outDigest, &ctx);
    return YES;
}

static BOOL MDComputeMultiTextDigest(const uint8_t buildSalt[32], uint8_t outDigest[32]) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);

    static const char *kSectNames[7] = {
        "__text",
        "__cstring",
        "__const",
        "__ustring",
        "__objc_methname",
        "__objc_classname",
        "__objc_methtype",
    };

    const uint8_t *addrs[7] = { nullptr };
    uint64_t sizes[7] = { 0 };

    const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (strncmp(seg->segname, "__TEXT", 6) == 0) {
                const struct section_64 *secs = (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    for (int k = 0; k < 7; k++) {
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
    for (int k = 0; k < 7; k++) {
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

static BOOL MDHasBlockedDylib(void) {
    char env1[32], env2[32];
    MD_OBF_CSTR("DYLD_INSERT_LIBRARIES", env1);
    MD_OBF_CSTR("DYLD_FORCE_FLAT_NAMESPACE", env2);
    BOOL hasEnv = (getenv(env1) != nullptr) || (getenv(env2) != nullptr);
    MDZeroMem(env1, sizeof(env1));
    MDZeroMem(env2, sizeof(env2));
    if (hasEnv) return YES;

    const char *rawMainPath = _dyld_get_image_name(0);
    const char *normMain = MDNormVarPrefix(rawMainPath);
    char bundleDir[512] = { 0 };
    if (normMain && normMain[0]) {
        const char *slash = strrchr(normMain, '/');
        if (slash && (size_t)(slash - normMain + 1) < sizeof(bundleDir)) {
            size_t dlen = (size_t)(slash - normMain + 1);
            memcpy(bundleDir, normMain, dlen);
            bundleDir[dlen] = '\0';
        }
    }

    char appFwMarker[32], appPlgMarker[24];
    MD_OBF_CSTR(".app/Frameworks/", appFwMarker);
    MD_OBF_CSTR(".app/PlugIns/", appPlgMarker);

    char n0[16], n1[16], n2[24], n3[16], n4[20], n5[20], n6[16], n7[16], n8[16], n9[20], n10[16], n11[16], n12[16], n13[16], n14[16], n15[16];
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
    const char *needles[16] = { n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11, n12, n13, n14, n15 };

    BOOL hit = NO;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count && !hit; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (i > 0) {
            const char *normName = MDNormVarPrefix(name);
            if ((bundleDir[0] && strncmp(normName, bundleDir, strlen(bundleDir)) == 0) ||
                strcasestr(name, appFwMarker) != nullptr ||
                strcasestr(name, appPlgMarker) != nullptr) {
                hit = YES;
                break;
            }
        }
        for (int k = 0; k < 16; k++) {
            if (strcasestr(name, needles[k]) != nullptr) {
                hit = YES;
                break;
            }
        }
    }

    MDZeroMem(appFwMarker, sizeof(appFwMarker));
    MDZeroMem(appPlgMarker, sizeof(appPlgMarker));
    MDZeroMem(bundleDir, sizeof(bundleDir));
    MDZeroMem(n0, sizeof(n0)); MDZeroMem(n1, sizeof(n1)); MDZeroMem(n2, sizeof(n2)); MDZeroMem(n3, sizeof(n3));
    MDZeroMem(n4, sizeof(n4)); MDZeroMem(n5, sizeof(n5)); MDZeroMem(n6, sizeof(n6)); MDZeroMem(n7, sizeof(n7));
    MDZeroMem(n8, sizeof(n8)); MDZeroMem(n9, sizeof(n9)); MDZeroMem(n10, sizeof(n10)); MDZeroMem(n11, sizeof(n11));
    MDZeroMem(n12, sizeof(n12)); MDZeroMem(n13, sizeof(n13)); MDZeroMem(n14, sizeof(n14)); MDZeroMem(n15, sizeof(n15));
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
    if (MDDebuggerAttached() ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnvironmentIntegrityOK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyLive, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyRenderTick, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnforceIntegrityOrTerminate, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldSyncWithSDK, mainBase) ||
        MDHasBlockedDylib()) {
        MDTerminateAppNow();
    }

    if (g_mdBinarySeal.sealedFlag != MD_BUILD_SEAL_FLAG || (g_mdBinarySeal.flags & 0x02u) == 0) {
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
        (const void *)&MDVerifySealedArtifacts,
        (const void *)&MDComputeMultiTextDigest,
        (const void *)&MDComputeMachOLoadCmdDigest,
        (const void *)&MDHasBlockedDylib,
        (const void *)&MDVerifyLazyPtrsOK,
        (const void *)&MDVerifyWatchedEntries,
        (const void *)&MDFunctionPrologueOK,
        (const void *)&MDDebuggerAttached,
        (const void *)&APIClientValidConfirmed,
        (const void *)&APIClientPerformAuthorized,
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
    if (MDHasBlockedDylib() || !MDVerifyLazyPtrsOK(NO)) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện thư viện hoặc liên kết runtime bất thường.");
        return NO;
    }
    return YES;
}

void MDShieldEnforceIntegrityOrTerminate(uint32_t siteId) {
    (void)siteId;
    BOOL fullMatrix = !g_matrixVerifiedOnce.load(std::memory_order_acquire);
    if (MDDebuggerAttached() ||
        !MDBrandVerifyInfoPlistIntegrity() ||
        !MDVerifySealedArtifacts(fullMatrix) ||
        !MDShieldEnvironmentIntegrityOK(nil)) {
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
    MDShieldEnforceIntegrityOrTerminate(0x9002u);
    BOOL sdkValid = APIClientValidConfirmed() &&
                    APIClientPerformAuthorized(MD_OBF_STR("paid"), nil, nil);
    if (!sdkValid) {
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
    return YES;
}

void MDShieldInvalidateLease(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
    g_mdSealShadow = 0;
    g_mdSealArmed = 0;
}

BOOL MDShieldVerifyLive(uint32_t siteId) {
    MDShieldEnforceIntegrityOrTerminate(siteId);
    return MDShieldSyncWithSDK();
}

BOOL MDShieldVerifyRenderTick(void) {
    if (!MDShieldFastTokenOK()) return NO;

    static std::atomic<double> sLastHeavyCheck{0.0};
    double now = CACurrentMediaTime();
    double prev = sLastHeavyCheck.load(std::memory_order_relaxed);
    if (now - prev >= 2.5) {
        sLastHeavyCheck.store(now, std::memory_order_relaxed);
        return MDShieldVerifyLive(0x9003u);
    }
    return YES;
}
