#define APICLIENT_NO_AUTO_SETUP 1
#import "MDShield.h"
#import "MDBrand.h"
#import "APIClient.h"
#include "md_build_seal.h"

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
#include <unistd.h>
#include <vector>
#include <string>
#include <algorithm>

#pragma mark - Sealed Multi-Section Integrity Slot (__DATA,__mdseal)

struct __attribute__((packed)) MDBinarySealSlot {
    uint8_t  magic[16];
    uint8_t  sealedFlag;     // 0xA5 when sealed
    uint8_t  flags;          // bit0: matrix & resource bundle sealed
    uint8_t  reserved[6];
    uint8_t  textHashXor[32];
    uint8_t  matHashXor[32];
    uint8_t  hmacTag[32];
    uint64_t matrixBytes;
};

__attribute__((used, section("__DATA,__mdseal")))
static volatile MDBinarySealSlot g_mdBinarySeal = {
    {
        0x9B, 0x4E, 0xA1, 0x2F, 0xC8, 0x73, 0x15, 0xE6,
        0x3A, 0x8D, 0x50, 0xF2, 0x61, 0x09, 0xB4, 0x7C
    },
    0x00,
    0x00,
    { 0, 0, 0, 0, 0, 0 },
    { 0 },
    { 0 },
    { 0 },
    0ULL
};

static constexpr uint64_t kCapPartA = 0x3E51728491AB4CD2ULL;
static constexpr uint64_t kCapPartB = 0x99929B96C573FA23ULL;
static constexpr uint64_t kRuntimeMaskA = 0x61D48F2E9A735C1BULL;
static constexpr uint64_t kRuntimeMaskB = 0xC4A71E39B052D86FULL;

MD_SHIELD_HIDDEN volatile uint64_t g_mdCapWordA = 0;
MD_SHIELD_HIDDEN volatile uint64_t g_mdCapWordB = 0;
MD_SHIELD_HIDDEN volatile uint8_t  g_mdSealArmed = 0;

namespace {

static std::atomic<uint64_t> g_capStateA{0};
static std::atomic<uint64_t> g_capStateB{0};
static std::atomic<bool>     g_matrixVerifiedOnce{false};
static dispatch_source_t     g_watchdogTimer = nil;

struct MDCodeWatch {
    const void *expectedPtr;
    uint8_t     headDigest[32];
    BOOL        isMethod;
    Class       cls;
    SEL         sel;
};

static pthread_mutex_t gWatchMutex = PTHREAD_MUTEX_INITIALIZER;
static std::vector<MDCodeWatch> gCodeWatches;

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

__attribute__((noreturn))
static void MDTerminateAppNow(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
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
    if (i1 == 0xD65F03C0u && ((i0 & 0xFFE0001Fu) == 0x52800000u || (i0 & 0xFFE0001Fu) == 0xD2800000u)) {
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

static BOOL MDVerifyWatchedEntries(const void *mainBase) {
    pthread_mutex_lock(&gWatchMutex);
    BOOL ok = YES;
    for (const MDCodeWatch &w : gCodeWatches) {
        const void *livePtr = w.expectedPtr;
        if (w.isMethod && w.cls && w.sel) {
            livePtr = MDStripPtr((const void *)method_getImplementation(class_getInstanceMethod(w.cls, w.sel)));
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
    if (g_mdBinarySeal.sealedFlag != 0xA5) {
        return NO;
    }

    uint8_t sealKey[32], buildSalt[32], dynMask[32], expectedText[32], expectedMat[32];
    MDReconstructBuildSealMaterial(sealKey, buildSalt, dynMask);

    for (size_t i = 0; i < 32; i++) {
        expectedText[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ dynMask[(i + 7) & 31] ^ ((0x6Bu + i * 0x1Du) & 0xFFu));
        expectedMat[i]  = (uint8_t)(g_mdBinarySeal.matHashXor[i]  ^ dynMask[(i + 13) & 31] ^ ((0x91u + i * 0x33u) & 0xFFu));
    }

    uint8_t liveText[32];
    if (!MDComputeMultiTextDigest(buildSalt, liveText) || !MDConstTimeEqual(liveText, expectedText, 32)) {
        MDZeroMem(sealKey, sizeof(sealKey));
        MDZeroMem(buildSalt, sizeof(buildSalt));
        MDZeroMem(dynMask, sizeof(dynMask));
        MDZeroMem(expectedText, sizeof(expectedText));
        MDZeroMem(expectedMat, sizeof(expectedMat));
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
                MDZeroMem(liveText, sizeof(liveText));
                return NO;
            }
            memcpy(liveMat, expectedMat, 32);
        }
    }

    uint8_t msg[96];
    memcpy(msg, buildSalt, 32);
    memcpy(msg + 32, liveText, 32);
    memcpy(msg + 64, liveMat, 32);

    uint8_t liveHmac[32], storedHmac[32];
    CCHmac(kCCHmacAlgSHA256, sealKey, sizeof(sealKey), msg, sizeof(msg), liveHmac);
    for (size_t i = 0; i < 32; i++) storedHmac[i] = g_mdBinarySeal.hmacTag[i];

    BOOL ok = MDConstTimeEqual(liveHmac, storedHmac, 32) ? YES : NO;

    MDZeroMem(sealKey, sizeof(sealKey));
    MDZeroMem(buildSalt, sizeof(buildSalt));
    MDZeroMem(dynMask, sizeof(dynMask));
    MDZeroMem(expectedText, sizeof(expectedText));
    MDZeroMem(expectedMat, sizeof(expectedMat));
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

    char n0[16], n1[16], n2[24], n3[16], n4[20], n5[20], n6[16], n7[16], n8[16], n9[20], n10[16], n11[16], n12[16], n13[16];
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
    const char *needles[14] = { n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11, n12, n13 };

    BOOL hit = NO;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count && !hit; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        for (int k = 0; k < 14; k++) {
            if (strcasestr(name, needles[k]) != nullptr) {
                hit = YES;
                break;
            }
        }
    }

    MDZeroMem(n0, sizeof(n0)); MDZeroMem(n1, sizeof(n1)); MDZeroMem(n2, sizeof(n2)); MDZeroMem(n3, sizeof(n3));
    MDZeroMem(n4, sizeof(n4)); MDZeroMem(n5, sizeof(n5)); MDZeroMem(n6, sizeof(n6)); MDZeroMem(n7, sizeof(n7));
    MDZeroMem(n8, sizeof(n8)); MDZeroMem(n9, sizeof(n9)); MDZeroMem(n10, sizeof(n10)); MDZeroMem(n11, sizeof(n11));
    MDZeroMem(n12, sizeof(n12)); MDZeroMem(n13, sizeof(n13));
    return hit;
}

static BOOL MDShieldFastTokenOK(void) {
    uint64_t a = g_capStateA.load(std::memory_order_acquire) ^ kRuntimeMaskA;
    uint64_t b = ~(g_capStateB.load(std::memory_order_acquire) ^ kRuntimeMaskB);
    uint64_t expected = (kCapPartA ^ kCapPartB);
    return (a == expected && b == expected && g_mdSealArmed == 0xA5u) ? YES : NO;
}

} // namespace

__attribute__((constructor(101)))
static void MDShieldEarlyConstructorCheck(void) {
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK((const void *)&MDShieldEnvironmentIntegrityOK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyLive, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyRenderTick, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnforceIntegrityOrTerminate, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldSyncWithSDK, mainBase) ||
        MDHasBlockedDylib()) {
        MDTerminateAppNow();
    }

    if (g_mdBinarySeal.sealedFlag != 0xA5) {
        MDTerminateAppNow();
    }

    uint8_t sealKey[32], buildSalt[32], dynMask[32], expectedText[32], liveText[32];
    MDReconstructBuildSealMaterial(sealKey, buildSalt, dynMask);
    for (size_t i = 0; i < 32; i++) {
        expectedText[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ dynMask[(i + 7) & 31] ^ ((0x6Bu + i * 0x1Du) & 0xFFu));
    }

    BOOL match = MDComputeMultiTextDigest(buildSalt, liveText) && MDConstTimeEqual(liveText, expectedText, 32);
    MDZeroMem(sealKey, sizeof(sealKey));
    MDZeroMem(buildSalt, sizeof(buildSalt));
    MDZeroMem(dynMask, sizeof(dynMask));
    MDZeroMem(expectedText, sizeof(expectedText));
    MDZeroMem(liveText, sizeof(liveText));
    if (!match) {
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
    MDCodeWatch w{};
    w.expectedPtr = p;
    CC_SHA256(p, 32, w.headDigest);
    w.isMethod = NO;

    pthread_mutex_lock(&gWatchMutex);
    gCodeWatches.push_back(w);
    pthread_mutex_unlock(&gWatchMutex);
    APIClientProtectHostFunction(fn);
}

void MDShieldProtectHostMethod(Class cls, SEL sel) {
    if (!cls || !sel) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        MDTerminateAppNow();
    }
    const void *imp = MDStripPtr((const void *)method_getImplementation(m));
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK(imp, mainBase)) {
        MDTerminateAppNow();
    }
    MDCodeWatch w{};
    w.expectedPtr = imp;
    CC_SHA256(imp, 32, w.headDigest);
    w.isMethod = YES;
    w.cls = cls;
    w.sel = sel;

    pthread_mutex_lock(&gWatchMutex);
    gCodeWatches.push_back(w);
    pthread_mutex_unlock(&gWatchMutex);
    APIClientProtectHostMethod(cls, sel);
}

BOOL MDShieldEnvironmentIntegrityOK(NSString **outReason) {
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
        if (outReason) *outReason = MD_OBF_STR("Phát hiện hook hàm bảo mật.");
        return NO;
    }
    if (MDHasBlockedDylib()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện thư viện can thiệp runtime.");
        return NO;
    }
    return YES;
}

void MDShieldEnforceIntegrityOrTerminate(const char *siteTag) {
    (void)siteTag;
    BOOL fullMatrix = !g_matrixVerifiedOnce.load(std::memory_order_acquire);
    if (!MDBrandVerifyInfoPlistIntegrity() ||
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
                MDShieldEnforceIntegrityOrTerminate("watchdog");
            }
        });
        dispatch_resume(g_watchdogTimer);
    });
}

BOOL MDShieldSyncWithSDK(void) {
    MDShieldEnforceIntegrityOrTerminate("sync_sdk");
    BOOL sdkValid = APIClientValidConfirmed() &&
                    APIClientPerformAuthorized(MD_OBF_STR("paid"), nil, nil);
    if (!sdkValid) {
        MDShieldInvalidateLease();
        return NO;
    }

    uint64_t expectedCap = (kCapPartA ^ kCapPartB);
    g_capStateA.store(expectedCap ^ kRuntimeMaskA, std::memory_order_release);
    g_capStateB.store((~expectedCap) ^ kRuntimeMaskB, std::memory_order_release);
    g_mdCapWordA = expectedCap ^ kRuntimeMaskA;
    g_mdCapWordB = (~expectedCap) ^ kRuntimeMaskB;
    g_mdSealArmed = 0xA5u;
    return YES;
}

void MDShieldInvalidateLease(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
    g_mdSealArmed = 0;
}

BOOL MDShieldVerifyLive(const char *siteTag) {
    MDShieldEnforceIntegrityOrTerminate(siteTag);
    return MDShieldSyncWithSDK();
}

BOOL MDShieldVerifyRenderTick(void) {
    if (!MDShieldFastTokenOK()) return NO;

    static std::atomic<double> sLastHeavyCheck{0.0};
    double now = CACurrentMediaTime();
    double prev = sLastHeavyCheck.load(std::memory_order_relaxed);
    if (now - prev >= 2.5) {
        sLastHeavyCheck.store(now, std::memory_order_relaxed);
        return MDShieldVerifyLive("render_tick");
    }
    return YES;
}
