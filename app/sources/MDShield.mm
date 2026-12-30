#define APICLIENT_NO_AUTO_SETUP 1
#import "MDShield.h"
#import "MDBrand.h"
#import "APIClient.h"

#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>

#include <atomic>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <vector>

#pragma mark - Sealed Mach-O Integrity Slot (__DATA,__mdseal)

struct __attribute__((packed)) MDBinarySealSlot {
    uint8_t  magic[16];
    uint8_t  sealedFlag;     // 0xA5 when sealed by scripts/seal_binary.py
    uint8_t  flags;          // bit0: matrix blob sealed
    uint8_t  reserved[6];
    uint8_t  sealKeyXor[32]; // per-build random key ^ kSealKeyMask
    uint8_t  textHashXor[32];// SHA256(__TEXT,__text || __cstring || __const) ^ kTextMask
    uint8_t  matHashXor[32]; // SHA256(md_shield.dat) ^ kMatMask
    uint8_t  hmacTag[32];    // HMAC-SHA256(sealKey, textHash || matHash)
    uint64_t matrixBytes;    // expected byte size of md_shield.dat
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
    { 0 },
    0ULL
};

static const uint8_t kSecShardA[64] = {
    0xEA, 0xEB, 0x54, 0xBC, 0xBD, 0x79, 0x6E, 0x69, 0x42, 0xE5, 0x1F, 0x49, 0xC2, 0x93, 0x5A, 0xF7,
    0x6D, 0x44, 0x1A, 0xD7, 0x08, 0xF1, 0x30, 0xCC, 0xB8, 0x49, 0x3F, 0x4F, 0x5C, 0x25, 0xA6, 0xF7,
    0x2C, 0xE3, 0xD7, 0xAC, 0x1E, 0xDA, 0xA2, 0xAF, 0xBD, 0xD9, 0x55, 0x5C, 0x48, 0x27, 0x10, 0xAE,
    0x2E, 0xED, 0x56, 0xD6, 0xD7, 0x3D, 0x61, 0x89, 0x5C, 0x8B, 0x81, 0x12, 0xB8, 0xC9, 0x95, 0x02
};
static const uint8_t kSecShardB[64] = {
    0x86, 0x0F, 0x82, 0x58, 0x87, 0x73, 0x53, 0xD5, 0xC5, 0x0E, 0x73, 0x4A, 0x94, 0x2D, 0xD5, 0x27,
    0x50, 0x45, 0x4D, 0x3C, 0x83, 0x22, 0x0C, 0xC2, 0xB9, 0xA2, 0xE6, 0xC8, 0x2F, 0x7D, 0xF0, 0x57,
    0xA2, 0x34, 0xF7, 0xA8, 0x40, 0x71, 0x78, 0x73, 0x9E, 0x84, 0x0E, 0xF8, 0xED, 0xFA, 0x67, 0xD6,
    0x21, 0x43, 0xA4, 0x0D, 0xFD, 0x49, 0x3B, 0x29, 0xA0, 0x01, 0xA8, 0x64, 0xFE, 0x37, 0x64, 0xC4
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

static void MDReconstructLocalSecret(uint8_t out64[64]) {
    for (size_t i = 0; i < 64; i++) {
        out64[i] = (uint8_t)(kSecShardA[i] ^ kSecShardB[i] ^ ((0x5Cu + i * 0x2Bu) & 0xFFu));
    }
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

static BOOL MDComputeTextDigest(uint8_t outDigest[32]) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return NO;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);

    const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
    const uint8_t *textAddr = nullptr;
    uint64_t textSize = 0;
    const uint8_t *cstrAddr = nullptr;
    uint64_t cstrSize = 0;
    const uint8_t *constAddr = nullptr;
    uint64_t constSize = 0;

    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (strncmp(seg->segname, "__TEXT", 6) == 0) {
                const struct section_64 *secs = (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    if (strncmp(secs[s].sectname, "__text", 16) == 0) {
                        textAddr = (const uint8_t *)((uintptr_t)secs[s].addr + (uintptr_t)slide);
                        textSize = secs[s].size;
                    } else if (strncmp(secs[s].sectname, "__cstring", 16) == 0) {
                        cstrAddr = (const uint8_t *)((uintptr_t)secs[s].addr + (uintptr_t)slide);
                        cstrSize = secs[s].size;
                    } else if (strncmp(secs[s].sectname, "__const", 16) == 0) {
                        constAddr = (const uint8_t *)((uintptr_t)secs[s].addr + (uintptr_t)slide);
                        constSize = secs[s].size;
                    }
                }
            }
        }
        cmdPtr += lc->cmdsize;
    }

    if (!textAddr || textSize == 0) return NO;

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, textAddr, (CC_LONG)textSize);
    if (cstrAddr && cstrSize > 0) {
        CC_SHA256_Update(&ctx, cstrAddr, (CC_LONG)cstrSize);
    }
    if (constAddr && constSize > 0) {
        CC_SHA256_Update(&ctx, constAddr, (CC_LONG)constSize);
    }
    CC_SHA256_Final(outDigest, &ctx);
    return YES;
}

static BOOL MDVerifySealedArtifacts(BOOL verifyFullMatrix) {
    if (g_mdBinarySeal.sealedFlag != 0xA5) {
        return NO;
    }

    uint8_t liveText[32];
    if (!MDComputeTextDigest(liveText)) {
        return NO;
    }

    uint8_t sealKey[32], expectedText[32], expectedMat[32], liveMat[32];
    for (size_t i = 0; i < 32; i++) {
        sealKey[i]      = (uint8_t)(g_mdBinarySeal.sealKeyXor[i]  ^ ((0x39u + i * 0x25u) & 0xFFu));
        expectedText[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ ((0x6Bu + i * 0x1Du) & 0xFFu));
        expectedMat[i]  = (uint8_t)(g_mdBinarySeal.matHashXor[i]  ^ ((0x91u + i * 0x33u) & 0xFFu));
    }

    if (!MDConstTimeEqual(liveText, expectedText, 32)) {
        MDZeroMem(sealKey, sizeof(sealKey));
        MDZeroMem(expectedText, sizeof(expectedText));
        MDZeroMem(expectedMat, sizeof(expectedMat));
        MDZeroMem(liveText, sizeof(liveText));
        return NO;
    }

    BOOL hasMatrix = ((g_mdBinarySeal.flags & 0x01u) != 0);
    if (hasMatrix) {
        NSString *matPath = [[[NSBundle mainBundle] bundlePath]
                             stringByAppendingPathComponent:MD_OBF_STR("md_shield.dat")];
        struct stat st{};
        if (stat(matPath.UTF8String, &st) != 0 ||
            (uint64_t)st.st_size != g_mdBinarySeal.matrixBytes) {
            MDZeroMem(sealKey, sizeof(sealKey));
            MDZeroMem(expectedText, sizeof(expectedText));
            MDZeroMem(expectedMat, sizeof(expectedMat));
            MDZeroMem(liveText, sizeof(liveText));
            return NO;
        }
        if (verifyFullMatrix || !g_matrixVerifiedOnce.load(std::memory_order_acquire)) {
            NSData *matData = [NSData dataWithContentsOfFile:matPath
                                                     options:NSDataReadingMappedIfSafe
                                                       error:nil];
            if (!matData || matData.length != (NSUInteger)g_mdBinarySeal.matrixBytes) {
                MDZeroMem(sealKey, sizeof(sealKey));
                MDZeroMem(expectedText, sizeof(expectedText));
                MDZeroMem(expectedMat, sizeof(expectedMat));
                MDZeroMem(liveText, sizeof(liveText));
                return NO;
            }
            CC_SHA256(matData.bytes, (CC_LONG)matData.length, liveMat);
            if (!MDConstTimeEqual(liveMat, expectedMat, 32)) {
                MDZeroMem(sealKey, sizeof(sealKey));
                MDZeroMem(expectedText, sizeof(expectedText));
                MDZeroMem(expectedMat, sizeof(expectedMat));
                MDZeroMem(liveText, sizeof(liveText));
                MDZeroMem(liveMat, sizeof(liveMat));
                return NO;
            }
            g_matrixVerifiedOnce.store(true, std::memory_order_release);
        } else {
            memcpy(liveMat, expectedMat, 32);
        }
    } else {
        memset(liveMat, 0, 32);
    }

    uint8_t msg[64];
    memcpy(msg, liveText, 32);
    memcpy(msg + 32, liveMat, 32);

    uint8_t liveHmac[32];
    CCHmac(kCCHmacAlgSHA256, sealKey, sizeof(sealKey), msg, sizeof(msg), liveHmac);
    uint8_t storedHmac[32];
    for (size_t i = 0; i < 32; i++) storedHmac[i] = g_mdBinarySeal.hmacTag[i];

    BOOL ok = MDConstTimeEqual(liveHmac, storedHmac, 32) ? YES : NO;

    MDZeroMem(sealKey, sizeof(sealKey));
    MDZeroMem(expectedText, sizeof(expectedText));
    MDZeroMem(expectedMat, sizeof(expectedMat));
    MDZeroMem(liveText, sizeof(liveText));
    MDZeroMem(liveMat, sizeof(liveMat));
    MDZeroMem(msg, sizeof(msg));
    MDZeroMem(liveHmac, sizeof(liveHmac));
    MDZeroMem(storedHmac, sizeof(storedHmac));
    return ok;
}

static inline const void *MDStripPtr(const void *p) {
    return (const void *)((uintptr_t)p & 0x0000007FFFFFFFFFULL);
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
    if (i0 == 0xD65F03C0u) return NO;
    if (i1 == 0xD65F03C0u && ((i0 & 0xFFE0001Fu) == 0x52800000u || (i0 & 0xFFE0001Fu) == 0xD2800000u)) {
        return NO;
    }
    if ((i0 == 0x58000050u && i1 == 0xD61F0200u) || (i0 == 0x58000051u && i1 == 0xD61F0220u)) {
        return NO;
    }
    if ((i0 & 0xFC000000u) == 0x14000000u) {
        return NO;
    }
    if ((i0 & 0xFFE0001Fu) == 0xD4200000u) {
        return NO;
    }
#endif
    return YES;
}

static BOOL MDHasBlockedDylib(void) {
    if (getenv([MD_OBF_STR("DYLD_INSERT_LIBRARIES") UTF8String]) != nullptr) {
        return YES;
    }
    if (getenv([MD_OBF_STR("DYLD_FORCE_FLAT_NAMESPACE") UTF8String]) != nullptr) {
        return YES;
    }

    NSArray<NSString *> *blocked = @[
        MD_OBF_STR("frida"),
        MD_OBF_STR("cycript"),
        MD_OBF_STR("sslkillswitch"),
        MD_OBF_STR("libflex"),
        MD_OBF_STR("flexloader"),
        MD_OBF_STR("revealserver"),
        MD_OBF_STR("igamegod"),
        MD_OBF_STR("h5gg"),
        MD_OBF_STR("satella"),
        MD_OBF_STR("localiapstore"),
        MD_OBF_STR("libdobby"),
        MD_OBF_STR("flexing"),
        MD_OBF_STR("crack"),
        MD_OBF_STR("keybypass"),
    ];

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        NSString *lower = [[NSString stringWithUTF8String:name] lowercaseString];
        if (!lower.length) continue;
        for (NSString *needle in blocked) {
            if ([lower containsString:needle]) {
                return YES;
            }
        }
    }
    return NO;
}

static BOOL MDShieldFastTokenOK(void) {
    uint64_t a = g_capStateA.load(std::memory_order_acquire) ^ kRuntimeMaskA;
    uint64_t b = ~(g_capStateB.load(std::memory_order_acquire) ^ kRuntimeMaskB);
    uint64_t expected = (kCapPartA ^ kCapPartB);
    return (a == expected && b == expected && g_mdSealArmed == 0xA5u) ? YES : NO;
}

} // namespace

// Early binary & prologue self-check at process load before Cocoa startup.
__attribute__((constructor(101)))
static void MDShieldEarlyConstructorCheck(void) {
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK((const void *)&MDShieldEnvironmentIntegrityOK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyLive, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyRenderTick, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldEnforceIntegrityOrTerminate, mainBase) ||
        MDHasBlockedDylib()) {
        MDTerminateAppNow();
    }
    uint8_t liveText[32];
    if (g_mdBinarySeal.sealedFlag != 0xA5 || !MDComputeTextDigest(liveText)) {
        MDTerminateAppNow();
    }
    uint8_t expectedText[32];
    for (size_t i = 0; i < 32; i++) {
        expectedText[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ ((0x6Bu + i * 0x1Du) & 0xFFu));
    }
    BOOL match = MDConstTimeEqual(liveText, expectedText, 32) ? YES : NO;
    MDZeroMem(liveText, sizeof(liveText));
    MDZeroMem(expectedText, sizeof(expectedText));
    if (!match) {
        MDTerminateAppNow();
    }
}

#pragma mark - Public C Interface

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
        !MDFunctionPrologueOK((const void *)&MDShieldSyncWithSDK, mainBase)) {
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

static void MDDeriveLocalKeys(NSString *hwSeed, uint8_t outEnc[32], uint8_t outMac[32]) {
    uint8_t sec[64];
    MDReconstructLocalSecret(sec);
    NSString *s1 = [NSString stringWithFormat:@"%@:%@", MD_OBF_STR("MD-LOC-ENC"), hwSeed ?: @""];
    NSString *s2 = [NSString stringWithFormat:@"%@:%@", MD_OBF_STR("MD-LOC-MAC"), hwSeed ?: @""];
    NSData *d1 = [s1 dataUsingEncoding:NSUTF8StringEncoding];
    NSData *d2 = [s2 dataUsingEncoding:NSUTF8StringEncoding];

    CC_SHA256_CTX c1;
    CC_SHA256_Init(&c1);
    CC_SHA256_Update(&c1, sec, sizeof(sec));
    CC_SHA256_Update(&c1, d1.bytes, (CC_LONG)d1.length);
    CC_SHA256_Final(outEnc, &c1);

    CC_SHA256_CTX c2;
    CC_SHA256_Init(&c2);
    CC_SHA256_Update(&c2, sec, sizeof(sec));
    CC_SHA256_Update(&c2, d2.bytes, (CC_LONG)d2.length);
    CC_SHA256_Final(outMac, &c2);

    MDZeroMem(sec, sizeof(sec));
}

NSData *MDShieldEncryptLocalBlob(NSData *plain, NSString *hwSeed) {
    if (!plain.length || !hwSeed.length) return nil;
    uint8_t encKey[32], macKey[32], iv[16];
    MDDeriveLocalKeys(hwSeed, encKey, macKey);
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(iv), iv) != errSecSuccess) {
        for (size_t i = 0; i < sizeof(iv); i++) iv[i] = (uint8_t)arc4random_uniform(256);
    }

    std::vector<uint8_t> ct(plain.length + kCCBlockSizeAES128);
    size_t ctLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey), iv,
                                 plain.bytes, plain.length,
                                 ct.data(), ct.size(), &ctLen);
    MDZeroMem(encKey, sizeof(encKey));
    if (st != kCCSuccess || ctLen == 0) {
        MDZeroMem(macKey, sizeof(macKey));
        return nil;
    }

    NSMutableData *out = [NSMutableData dataWithCapacity:4 + 16 + ctLen + 32];
    const uint8_t hdr[4] = { 'M', 'D', 'L', '2' };
    [out appendBytes:hdr length:4];
    [out appendBytes:iv length:16];
    [out appendBytes:ct.data() length:ctLen];

    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), out.bytes, out.length, mac);
    MDZeroMem(macKey, sizeof(macKey));
    [out appendBytes:mac length:sizeof(mac)];
    return out;
}

NSData *MDShieldDecryptLocalBlob(NSData *blob, NSString *hwSeed) {
    if (blob.length < 4 + 16 + 16 + 32 || !hwSeed.length) return nil;
    const uint8_t *b = (const uint8_t *)blob.bytes;
    if (b[0] != 'M' || b[1] != 'D' || b[2] != 'L' || b[3] != '2') return nil;

    size_t bodyLen = blob.length - 32;
    size_t ctLen = bodyLen - 20;
    if (ctLen < 16 || (ctLen % 16) != 0) return nil;

    uint8_t encKey[32], macKey[32], expectedMac[32];
    MDDeriveLocalKeys(hwSeed, encKey, macKey);
    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), b, bodyLen, expectedMac);
    MDZeroMem(macKey, sizeof(macKey));
    if (!MDConstTimeEqual(expectedMac, b + bodyLen, 32)) {
        MDZeroMem(encKey, sizeof(encKey));
        return nil;
    }

    std::vector<uint8_t> pt(ctLen + kCCBlockSizeAES128);
    size_t ptLen = 0;
    CCCryptorStatus st = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey), b + 4,
                                 b + 20, ctLen,
                                 pt.data(), pt.size(), &ptLen);
    MDZeroMem(encKey, sizeof(encKey));
    if (st != kCCSuccess || ptLen == 0) return nil;

    NSData *res = [NSData dataWithBytes:pt.data() length:ptLen];
    MDZeroMem(pt.data(), pt.size());
    return res;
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
