#import "MDShield.h"
#import "MDBrand.h"

#import <Security/Security.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <CFNetwork/CFNetwork.h>
#import <QuartzCore/QuartzCore.h>

#include <atomic>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <string.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <vector>

#pragma mark - Sealed Mach-O __TEXT Integrity Slot (__DATA,__mdseal)

struct __attribute__((packed)) MDBinarySealSlot {
    uint8_t magic[16];
    uint8_t sealedFlag;
    uint8_t reserved[7];
    uint8_t textHashXor[32];
};

__attribute__((used, section("__DATA,__mdseal")))
static volatile MDBinarySealSlot g_mdBinarySeal = {
    {
        0x9B, 0x4E, 0xA1, 0x2F, 0xC8, 0x73, 0x15, 0xE6,
        0x3A, 0x8D, 0x50, 0xF2, 0x61, 0x09, 0xB4, 0x7C
    },
    0x00,
    { 0, 0, 0, 0, 0, 0, 0 },
    { 0 }
};

#pragma mark - Split Obfuscated Cryptographic Constants + Anti-Hex Cross-Hash

// ECDSA P-256 uncompressed public key (65 bytes) split into two masked shards.
static const uint8_t kPubShardA[65] = {
    0x3C, 0xC7, 0x6D, 0xA9, 0x8F, 0xAD, 0x4A, 0x46, 0x79, 0xF4, 0xDB, 0xFE, 0x9F, 0x45, 0x9C, 0x19,
    0x9B, 0x29, 0xDF, 0xFE, 0xB7, 0x97, 0xBB, 0x16, 0xCD, 0x8A, 0xD2, 0x5B, 0x9E, 0x1E, 0x5A, 0xA0,
    0x83, 0x19, 0xDC, 0x51, 0xFF, 0x09, 0x20, 0x25, 0xD3, 0xEA, 0x54, 0x96, 0x91, 0xD6, 0x6A, 0xFC,
    0x75, 0x33, 0x9D, 0x03, 0x16, 0x68, 0x42, 0x0E, 0x3E, 0xDE, 0x12, 0x04, 0xD9, 0xFA, 0x18, 0x3B,
    0x0D
};
static const uint8_t kPubShardB[65] = {
    0x9D, 0xBB, 0x0B, 0xA2, 0xBF, 0x54, 0xA6, 0xEE, 0x40, 0x63, 0xB7, 0x00, 0xBF, 0x72, 0x66, 0xA6,
    0x16, 0x30, 0xEF, 0xF9, 0x41, 0x14, 0x86, 0x16, 0xF7, 0x73, 0xD2, 0xA4, 0xA5, 0xCC, 0xB6, 0x7E,
    0x29, 0xBC, 0x5A, 0x1E, 0xBE, 0x62, 0xD2, 0x0D, 0xCA, 0xA3, 0x75, 0xCD, 0xA1, 0xBC, 0xD8, 0x8F,
    0xFF, 0x9D, 0xBD, 0x9B, 0xF5, 0xFB, 0x9D, 0x46, 0x10, 0x60, 0x02, 0x8D, 0xD1, 0x1D, 0xC0, 0xB4,
    0x73
};

// Transport KDF secret (64 bytes) split into two masked shards.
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

// Pinned Let's Encrypt root public key SHA-256 digests (ISRG Root X1 & ISRG Root X2).
static const uint8_t kPin1Mask[32] = {
    0xC3, 0x11, 0x63, 0x74, 0x7C, 0x40, 0x01, 0x60, 0x40, 0x6E, 0x38, 0x33, 0x1E, 0xD1, 0x04, 0xB5,
    0x11, 0xAF, 0xE8, 0x37, 0x10, 0xBE, 0x39, 0x23, 0x28, 0xA5, 0x17, 0x2B, 0x8A, 0x28, 0x59, 0x26
};
static const uint8_t kPin2Mask[32] = {
    0x70, 0xA1, 0x5A, 0x1C, 0xD8, 0xB4, 0x93, 0x30, 0xBD, 0xA8, 0x44, 0xA4, 0xD5, 0xD9, 0xB6, 0x0E,
    0x5D, 0x7C, 0x4B, 0x37, 0x3C, 0xC1, 0x83, 0x72, 0x34, 0x03, 0x37, 0x8D, 0x5B, 0x7E, 0xD8, 0xC4
};

// Anti-hex cross-integrity SHA-256 over (pub65 || sec64 || endpointURL || pin1 || pin2).
static const uint8_t kCrossHashMask[32] = {
    0x47, 0xFD, 0xDA, 0xAD, 0xA9, 0xAF, 0x3E, 0xB9, 0xB1, 0x6C, 0xB6, 0x5E, 0x5C, 0x94, 0x93, 0xF2,
    0xF1, 0xCC, 0x26, 0x5D, 0x24, 0x24, 0x00, 0x2B, 0xC0, 0x22, 0x43, 0x21, 0x9C, 0x60, 0x55, 0x9A
};

// Expected unmasked server capability seed (0xA7C3E91254D8B6F1) split into two parts.
static constexpr uint64_t kCapPartA = 0x3E51728491AB4CD2ULL;
static constexpr uint64_t kCapPartB = 0x99929B96C573FA23ULL; // kCapPartA ^ kCapPartB == 0xA7C3E91254D8B6F1

static constexpr uint64_t kRuntimeMaskA = 0x61D48F2E9A735C1BULL;
static constexpr uint64_t kRuntimeMaskB = 0xC4A71E39B052D86FULL;

// Exported hidden capability words for inline verification at call sites
MD_SHIELD_HIDDEN volatile uint64_t g_mdCapWordA = 0;
MD_SHIELD_HIDDEN volatile uint64_t g_mdCapWordB = 0;
MD_SHIELD_HIDDEN volatile uint8_t  g_mdSealArmed = 0;

namespace {

static std::atomic<uint64_t> g_capStateA{0};
static std::atomic<uint64_t> g_capStateB{0};
static std::atomic<int64_t>  g_leaseExpTs{0};
static std::atomic<bool>     g_leaseLifetime{false};

struct StoredLeaseProof {
    NSString *canonical = nil;
    NSData   *ecSigDer  = nil;
    NSString *uuid      = nil;
    NSString *nonceHex  = nil;
    uint64_t  capMask   = 0;
};

static StoredLeaseProof g_leaseProof;
static dispatch_queue_t MDShieldLeaseQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.md.shield.lease", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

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

static void MDReconstructPubKey(uint8_t out65[65]) {
    for (size_t i = 0; i < 65; i++) {
        out65[i] = (uint8_t)(kPubShardA[i] ^ kPubShardB[i] ^ ((0xA5u + i * 0x3Du) & 0xFFu));
    }
}

static void MDReconstructTransportSecret(uint8_t out64[64]) {
    for (size_t i = 0; i < 64; i++) {
        out64[i] = (uint8_t)(kSecShardA[i] ^ kSecShardB[i] ^ ((0x5Cu + i * 0x2Bu) & 0xFFu));
    }
}

static void MDReconstructPin1(uint8_t out32[32]) {
    for (size_t i = 0; i < 32; i++) out32[i] = (uint8_t)(kPin1Mask[i] ^ ((0x37u + i * 0x11u) & 0xFFu));
}

static void MDReconstructPin2(uint8_t out32[32]) {
    for (size_t i = 0; i < 32; i++) out32[i] = (uint8_t)(kPin2Mask[i] ^ ((0x89u + i * 0x17u) & 0xFFu));
}

static BOOL MDVerifyCrossTableAntiHex(void) {
    uint8_t pub[65], sec[64], p1[32], p2[32], expected[32], actual[32];
    MDReconstructPubKey(pub);
    MDReconstructTransportSecret(sec);
    MDReconstructPin1(p1);
    MDReconstructPin2(p2);
    for (size_t i = 0; i < 32; i++) expected[i] = (uint8_t)(kCrossHashMask[i] ^ ((0x73u + i * 0x13u) & 0xFFu));

    NSString *urlStr = MD_OBF_STR("https://mindo.tphat.store/api.php");
    NSData *urlData = [urlStr dataUsingEncoding:NSUTF8StringEncoding];

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, pub, sizeof(pub));
    CC_SHA256_Update(&ctx, sec, sizeof(sec));
    CC_SHA256_Update(&ctx, urlData.bytes, (CC_LONG)urlData.length);
    CC_SHA256_Update(&ctx, p1, sizeof(p1));
    CC_SHA256_Update(&ctx, p2, sizeof(p2));
    CC_SHA256_Final(actual, &ctx);

    BOOL ok = MDConstTimeEqual(actual, expected, 32) ? YES : NO;
    MDZeroMem(pub, sizeof(pub));
    MDZeroMem(sec, sizeof(sec));
    MDZeroMem(p1, sizeof(p1));
    MDZeroMem(p2, sizeof(p2));
    MDZeroMem(expected, sizeof(expected));
    MDZeroMem(actual, sizeof(actual));
    return ok;
}

static BOOL MDVerifyMachOTextSeal(void) {
    if (g_mdBinarySeal.sealedFlag != 0xA5) {
        return NO;
    }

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
    uint8_t liveDigest[32];
    CC_SHA256_Final(liveDigest, &ctx);

    uint8_t expected[32];
    for (size_t i = 0; i < 32; i++) {
        expected[i] = (uint8_t)(g_mdBinarySeal.textHashXor[i] ^ ((0x6Bu + i * 0x1Du) & 0xFFu));
    }

    BOOL ok = MDConstTimeEqual(liveDigest, expected, 32) ? YES : NO;
    g_mdSealArmed = ok ? 0xA5u : 0x00u;
    MDZeroMem(liveDigest, sizeof(liveDigest));
    MDZeroMem(expected, sizeof(expected));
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
    // Immediate RET
    if (i0 == 0xD65F03C0u) return NO;
    // MOV W0/X0, #imm ; RET
    if (i1 == 0xD65F03C0u && ((i0 & 0xFFE0001Fu) == 0x52800000u || (i0 & 0xFFE0001Fu) == 0xD2800000u)) {
        return NO;
    }
    // LDR X16/X17, #8 ; BR X16/X17 (inline trampoline)
    if ((i0 == 0x58000050u && i1 == 0xD61F0200u) || (i0 == 0x58000051u && i1 == 0xD61F0220u)) {
        return NO;
    }
    // Unconditional immediate branch at entry (B <offset>)
    if ((i0 & 0xFC000000u) == 0x14000000u) {
        return NO;
    }
    // BRK trap instruction
    if ((i0 & 0xFFE0001Fu) == 0xD4200000u) {
        return NO;
    }
#endif
    return YES;
}

static BOOL MDIsDebuggerAttached(void) {
    struct kinfo_proc info{};
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    if (sysctl(mib, 4, &info, &size, nullptr, 0) == 0) {
        if ((info.kp_proc.p_flag & P_TRACED) != 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL MDHasBlockedDylib(void) {
    // Check environment injection variables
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

static void MDDeriveTransportKeys(const char *dir,
                                  NSString *nonceHex,
                                  uint64_t ts,
                                  uint8_t outEnc[32],
                                  uint8_t outMac[32]) {
    uint8_t sec[64];
    MDReconstructTransportSecret(sec);

    NSString *encTag = [NSString stringWithFormat:@":ENC:%s:%@:%llu", dir, nonceHex, (unsigned long long)ts];
    NSString *macTag = [NSString stringWithFormat:@":MAC:%s:%@:%llu", dir, nonceHex, (unsigned long long)ts];
    NSData *encTagData = [encTag dataUsingEncoding:NSUTF8StringEncoding];
    NSData *macTagData = [macTag dataUsingEncoding:NSUTF8StringEncoding];

    CC_SHA256_CTX c1;
    CC_SHA256_Init(&c1);
    CC_SHA256_Update(&c1, sec, sizeof(sec));
    CC_SHA256_Update(&c1, encTagData.bytes, (CC_LONG)encTagData.length);
    CC_SHA256_Final(outEnc, &c1);

    CC_SHA256_CTX c2;
    CC_SHA256_Init(&c2);
    CC_SHA256_Update(&c2, sec, sizeof(sec));
    CC_SHA256_Update(&c2, macTagData.bytes, (CC_LONG)macTagData.length);
    CC_SHA256_Final(outMac, &c2);

    MDZeroMem(sec, sizeof(sec));
}

static NSString *MDBytesToLowerHex(const uint8_t *bytes, size_t len) {
    NSMutableString *s = [NSMutableString stringWithCapacity:len * 2];
    for (size_t i = 0; i < len; i++) [s appendFormat:@"%02x", bytes[i]];
    return s;
}

static BOOL MDHexToBytes(NSString *hex, uint8_t *outBuf, size_t expectedLen) {
    if (hex.length != expectedLen * 2) return NO;
    const char *cstr = hex.UTF8String;
    if (!cstr) return NO;
    for (size_t i = 0; i < expectedLen; i++) {
        char hi = cstr[i * 2];
        char lo = cstr[i * 2 + 1];
        auto val = [](char c) -> int {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            if (c >= 'A' && c <= 'F') return c - 'A' + 10;
            return -1;
        };
        int h = val(hi), l = val(lo);
        if (h < 0 || l < 0) return NO;
        outBuf[i] = (uint8_t)((h << 4) | l);
    }
    return YES;
}

static BOOL MDVerifyECDSASignature(NSString *canonical, NSData *sigDer) {
    if (!canonical.length || !sigDer.length) return NO;
    if (!MDVerifyCrossTableAntiHex()) return NO;

    uint8_t pubRaw[65];
    MDReconstructPubKey(pubRaw);
    NSData *pubData = [NSData dataWithBytes:pubRaw length:sizeof(pubRaw)];
    MDZeroMem(pubRaw, sizeof(pubRaw));

    NSDictionary *attrs = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
        (__bridge id)kSecAttrKeySizeInBits: @(256),
    };
    CFErrorRef err = NULL;
    SecKeyRef pubKey = SecKeyCreateWithData((__bridge CFDataRef)pubData, (__bridge CFDictionaryRef)attrs, &err);
    if (err) CFRelease(err);
    if (!pubKey) return NO;

    NSData *msgData = [canonical dataUsingEncoding:NSUTF8StringEncoding];
    CFErrorRef verifyErr = NULL;
    Boolean ok = SecKeyVerifySignature(pubKey,
                                       kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                       (__bridge CFDataRef)msgData,
                                       (__bridge CFDataRef)sigDer,
                                       &verifyErr);
    if (verifyErr) CFRelease(verifyErr);
    CFRelease(pubKey);
    return ok ? YES : NO;
}

static uint64_t MDUnmaskCapValue(uint64_t maskedCap, NSString *nonceHex, NSString *uuid) {
    NSString *padSeed = [NSString stringWithFormat:@"%@:%@:%@", MD_OBF_STR("MD-CAP-V2"), nonceHex, uuid];
    NSData *seedData = [padSeed dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t h[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(seedData.bytes, (CC_LONG)seedData.length, h);
    uint64_t pad = ((uint64_t)h[0] << 56) | ((uint64_t)h[1] << 48) | ((uint64_t)h[2] << 40) | ((uint64_t)h[3] << 32) |
                   ((uint64_t)h[4] << 24) | ((uint64_t)h[5] << 16) | ((uint64_t)h[6] << 8)  | ((uint64_t)h[7]);
    return maskedCap ^ pad;
}

} // namespace

#pragma mark - Public C Interface

BOOL MDShieldEnvironmentIntegrityOK(NSString **outReason) {
    if (!MDBrandVerifyInfoPlistIntegrity()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện chỉnh sửa thông tin gói ứng dụng.");
        return NO;
    }
    if (!MDVerifyCrossTableAntiHex()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện chỉnh sửa dữ liệu ứng dụng (Anti-Hex).");
        return NO;
    }
    if (!MDVerifyMachOTextSeal()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện can thiệp mã thực thi (Binary Seal).");
        return NO;
    }
    const void *mainBase = _dyld_get_image_header(0);
    if (!MDFunctionPrologueOK((const void *)&MDShieldEnvironmentIntegrityOK, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyLive, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldVerifyRenderTick, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldCommitVerifiedLease, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDShieldValidateServerTrust, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDVerifyMachOTextSeal, mainBase) ||
        !MDFunctionPrologueOK((const void *)&MDVerifyECDSASignature, mainBase)) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện hook hàm bảo mật.");
        return NO;
    }
    if (MDIsDebuggerAttached()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện trình gỡ lỗi (Debugger).");
        return NO;
    }
    if (MDHasBlockedDylib()) {
        if (outReason) *outReason = MD_OBF_STR("Phát hiện công cụ can thiệp bộ nhớ / injection.");
        return NO;
    }
    return YES;
}

BOOL MDShieldIsProxyActive(void) {
    CFDictionaryRef proxySettings = CFNetworkCopySystemProxySettings();
    if (!proxySettings) return NO;
    NSDictionary *dict = (__bridge_transfer NSDictionary *)proxySettings;
    BOOL httpOn  = [dict[(__bridge NSString *)kCFNetworkProxiesHTTPEnable] boolValue];
    BOOL httpsOn = [dict[@"HTTPSEnable"] boolValue];
    BOOL socksOn = [dict[@"SOCKSEnable"] boolValue];
    BOOL pacOn   = [dict[(__bridge NSString *)kCFNetworkProxiesProxyAutoConfigEnable] boolValue];
    NSString *httpProxy  = [dict[(__bridge NSString *)kCFNetworkProxiesHTTPProxy] isKindOfClass:[NSString class]] ? dict[(__bridge NSString *)kCFNetworkProxiesHTTPProxy] : @"";
    NSString *httpsProxy = [dict[@"HTTPSProxy"] isKindOfClass:[NSString class]] ? dict[@"HTTPSProxy"] : @"";
    return (httpOn && httpProxy.length > 0) || (httpsOn && httpsProxy.length > 0) || socksOn || pacOn;
}

BOOL MDShieldValidateServerTrust(SecTrustRef serverTrust, NSString *host) {
    if (!serverTrust || host.length == 0) return NO;
    if (!MDVerifyCrossTableAntiHex()) return NO;

    NSString *expectedHost = MD_OBF_STR("mindo.tphat.store");
    if (![[host lowercaseString] isEqualToString:expectedHost]) return NO;

    SecPolicyRef policy = SecPolicyCreateSSL(true, (__bridge CFStringRef)expectedHost);
    SecTrustSetPolicies(serverTrust, policy);
    CFRelease(policy);

    CFErrorRef evalErr = NULL;
    BOOL trusted = SecTrustEvaluateWithError(serverTrust, &evalErr);
    if (evalErr) CFRelease(evalErr);
    if (!trusted) return NO;

    uint8_t pin1[32], pin2[32];
    MDReconstructPin1(pin1);
    MDReconstructPin2(pin2);

    BOOL pinMatched = NO;
    CFArrayRef chain = SecTrustCopyCertificateChain(serverTrust);
    if (chain) {
        CFIndex count = CFArrayGetCount(chain);
        for (CFIndex i = 0; i < count; i++) {
            SecCertificateRef cert = (SecCertificateRef)CFArrayGetValueAtIndex(chain, i);
            if (!cert) continue;
            SecKeyRef key = SecCertificateCopyKey(cert);
            if (!key) continue;
            CFDataRef rawKey = SecKeyCopyExternalRepresentation(key, NULL);
            CFRelease(key);
            if (!rawKey) continue;

            uint8_t digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256(CFDataGetBytePtr(rawKey), (CC_LONG)CFDataGetLength(rawKey), digest);
            CFRelease(rawKey);

            if (MDConstTimeEqual(digest, pin1, 32) || MDConstTimeEqual(digest, pin2, 32)) {
                pinMatched = YES;
                break;
            }
        }
        CFRelease(chain);
    }

    MDZeroMem(pin1, sizeof(pin1));
    MDZeroMem(pin2, sizeof(pin2));
    return pinMatched;
}

NSString *MDShieldEndpointURL(void) {
    if (!MDVerifyCrossTableAntiHex()) return nil;
    return MD_OBF_STR("https://mindo.tphat.store/api.php");
}

NSString *MDShieldPackC2S(NSDictionary *payload, uint64_t timestamp, NSData *nonce16) {
    if (!payload || nonce16.length != 16) return nil;
    if (!MDVerifyCrossTableAntiHex()) return nil;

    NSError *err = nil;
    NSData *plain = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (!plain.length) return nil;

    uint8_t iv[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(iv), iv) != errSecSuccess) {
        for (size_t i = 0; i < sizeof(iv); i++) iv[i] = (uint8_t)arc4random_uniform(256);
    }

    NSString *nonceHex = MDBytesToLowerHex((const uint8_t *)nonce16.bytes, 16);
    uint8_t encKey[32], macKey[32];
    MDDeriveTransportKeys("C2S", nonceHex, timestamp, encKey, macKey);

    std::vector<uint8_t> ctBuf(plain.length + kCCBlockSizeAES128);
    size_t ctLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt,
                                 kCCAlgorithmAES,
                                 kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey),
                                 iv,
                                 plain.bytes, plain.length,
                                 ctBuf.data(), ctBuf.size(),
                                 &ctLen);
    MDZeroMem(encKey, sizeof(encKey));
    if (st != kCCSuccess || ctLen == 0) {
        MDZeroMem(macKey, sizeof(macKey));
        return nil;
    }

    NSMutableData *blob = [NSMutableData dataWithCapacity:48 + ctLen + 32];
    const uint8_t magic[4] = { 'M', 'D', 'V', '2' };
    [blob appendBytes:magic length:4];

    uint8_t tsBE[8];
    for (int i = 0; i < 8; i++) tsBE[i] = (uint8_t)((timestamp >> ((7 - i) * 8)) & 0xFFu);
    [blob appendBytes:tsBE length:8];
    [blob appendData:nonce16];
    [blob appendBytes:iv length:16];

    uint8_t lenBE[4] = {
        (uint8_t)((ctLen >> 24) & 0xFFu),
        (uint8_t)((ctLen >> 16) & 0xFFu),
        (uint8_t)((ctLen >> 8)  & 0xFFu),
        (uint8_t)(ctLen & 0xFFu),
    };
    [blob appendBytes:lenBE length:4];
    [blob appendBytes:ctBuf.data() length:ctLen];

    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), blob.bytes, blob.length, mac);
    MDZeroMem(macKey, sizeof(macKey));

    [blob appendBytes:mac length:sizeof(mac)];
    return [blob base64EncodedStringWithOptions:0];
}

NSDictionary *MDShieldUnpackS2C(NSString *b64Blob, NSData *expectedNonce16, uint64_t *outServerTs) {
    if (!b64Blob.length || expectedNonce16.length != 16) return nil;
    if (!MDVerifyCrossTableAntiHex()) return nil;

    NSData *blob = [[NSData alloc] initWithBase64EncodedString:b64Blob options:0];
    if (blob.length < 48 + 16 + 32) return nil;

    const uint8_t *b = (const uint8_t *)blob.bytes;
    if (b[0] != 'M' || b[1] != 'D' || b[2] != 'V' || b[3] != '2') return nil;

    uint64_t ts = 0;
    for (int i = 0; i < 8; i++) ts = (ts << 8) | b[4 + i];

    const uint8_t *noncePtr = b + 12;
    if (!MDConstTimeEqual(noncePtr, (const uint8_t *)expectedNonce16.bytes, 16)) return nil;

    const uint8_t *ivPtr = b + 28;
    uint32_t ctLen = ((uint32_t)b[44] << 24) | ((uint32_t)b[45] << 16) | ((uint32_t)b[46] << 8) | (uint32_t)b[47];
    if (ctLen < 16 || ctLen > 65536 || (ctLen % 16) != 0) return nil;
    if (blob.length != (NSUInteger)(48 + ctLen + 32)) return nil;

    NSString *nonceHex = MDBytesToLowerHex(noncePtr, 16);
    uint8_t encKey[32], macKey[32];
    MDDeriveTransportKeys("S2C", nonceHex, ts, encKey, macKey);

    uint8_t expectedMac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), b, 48 + ctLen, expectedMac);
    MDZeroMem(macKey, sizeof(macKey));

    if (!MDConstTimeEqual(expectedMac, b + 48 + ctLen, 32)) {
        MDZeroMem(encKey, sizeof(encKey));
        return nil;
    }

    std::vector<uint8_t> ptBuf(ctLen + kCCBlockSizeAES128);
    size_t ptLen = 0;
    CCCryptorStatus st = CCCrypt(kCCDecrypt,
                                 kCCAlgorithmAES,
                                 kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey),
                                 ivPtr,
                                 b + 48, ctLen,
                                 ptBuf.data(), ptBuf.size(),
                                 &ptLen);
    MDZeroMem(encKey, sizeof(encKey));
    if (st != kCCSuccess || ptLen == 0) return nil;

    NSData *ptData = [NSData dataWithBytes:ptBuf.data() length:ptLen];
    MDZeroMem(ptBuf.data(), ptBuf.size());

    NSError *jsonErr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:ptData options:0 error:&jsonErr];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    if (outServerTs) *outServerTs = ts;
    return (NSDictionary *)obj;
}

static void MDDeriveLocalKeys(NSString *hwSeed, uint8_t outEnc[32], uint8_t outMac[32]) {
    uint8_t sec[64];
    MDReconstructTransportSecret(sec);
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

BOOL MDShieldCommitVerifiedLease(BOOL okFlag,
                                 NSString *code,
                                 NSString *key,
                                 NSString *uuid,
                                 int64_t expiresTs,
                                 int64_t serverTs,
                                 NSString *nonceHex,
                                 NSString *leaseId,
                                 NSString *capMaskHex,
                                 NSString *ecSigB64,
                                 BOOL isLifetime) {
    if (!MDShieldEnvironmentIntegrityOK(nil)) {
        MDShieldInvalidateLease();
        return NO;
    }

    NSData *sigDer = [[NSData alloc] initWithBase64EncodedString:ecSigB64 options:0];
    if (!sigDer.length) {
        MDShieldInvalidateLease();
        return NO;
    }

    NSString *canonical = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%lld|%lld|%@|%@|%@",
                           MD_OBF_STR("MDV2"),
                           okFlag ? @"1" : @"0",
                           code,
                           key,
                           uuid,
                           (long long)expiresTs,
                           (long long)serverTs,
                           nonceHex,
                           leaseId,
                           capMaskHex];

    if (!MDVerifyECDSASignature(canonical, sigDer)) {
        MDShieldInvalidateLease();
        return NO;
    }

    if (!okFlag || ![code isEqualToString:MD_OBF_STR("OK")]) {
        MDShieldInvalidateLease();
        return NO;
    }

    uint8_t capBytes[8];
    if (!MDHexToBytes(capMaskHex, capBytes, 8)) {
        MDShieldInvalidateLease();
        return NO;
    }
    uint64_t maskedCap = 0;
    for (int i = 0; i < 8; i++) maskedCap = (maskedCap << 8) | capBytes[i];

    uint64_t unmasked = MDUnmaskCapValue(maskedCap, nonceHex, uuid);
    uint64_t expectedCap = (kCapPartA ^ kCapPartB);
    if (unmasked != expectedCap) {
        MDShieldInvalidateLease();
        return NO;
    }

    dispatch_sync(MDShieldLeaseQueue(), ^{
        g_leaseProof.canonical = [canonical copy];
        g_leaseProof.ecSigDer  = [sigDer copy];
        g_leaseProof.uuid      = [uuid copy];
        g_leaseProof.nonceHex  = [nonceHex copy];
        g_leaseProof.capMask   = maskedCap;
        g_leaseLifetime.store(isLifetime, std::memory_order_release);
        g_leaseExpTs.store(isLifetime ? 0 : expiresTs, std::memory_order_release);
        g_capStateA.store(unmasked ^ kRuntimeMaskA, std::memory_order_release);
        g_capStateB.store((~unmasked) ^ kRuntimeMaskB, std::memory_order_release);
        g_mdCapWordA = unmasked ^ kRuntimeMaskA;
        g_mdCapWordB = (~unmasked) ^ kRuntimeMaskB;
        g_mdSealArmed = 0xA5u;
    });
    return YES;
}

void MDShieldInvalidateLease(void) {
    g_capStateA.store(0, std::memory_order_release);
    g_capStateB.store(0, std::memory_order_release);
    g_mdCapWordA = 0;
    g_mdCapWordB = 0;
    g_mdSealArmed = 0;
    g_leaseExpTs.store(0, std::memory_order_release);
    g_leaseLifetime.store(false, std::memory_order_release);
    dispatch_sync(MDShieldLeaseQueue(), ^{
        g_leaseProof.canonical = nil;
        g_leaseProof.ecSigDer  = nil;
        g_leaseProof.uuid      = nil;
        g_leaseProof.nonceHex  = nil;
        g_leaseProof.capMask   = 0;
    });
}

static BOOL MDShieldFastTokenOK(void) {
    uint64_t a = g_capStateA.load(std::memory_order_acquire) ^ kRuntimeMaskA;
    uint64_t b = ~(g_capStateB.load(std::memory_order_acquire) ^ kRuntimeMaskB);
    uint64_t expected = (kCapPartA ^ kCapPartB);
    if (a != expected || b != expected) return NO;

    if (!g_leaseLifetime.load(std::memory_order_acquire)) {
        int64_t exp = g_leaseExpTs.load(std::memory_order_acquire);
        if (exp > 0 && (int64_t)[[NSDate date] timeIntervalSince1970] >= exp) {
            MDShieldInvalidateLease();
            return NO;
        }
    }
    return YES;
}

BOOL MDShieldVerifyLive(const char *siteTag) {
    (void)siteTag;
    if (!MDShieldFastTokenOK()) return NO;
    if (!MDShieldEnvironmentIntegrityOK(nil)) {
        MDShieldInvalidateLease();
        return NO;
    }

    __block NSString *canonical = nil;
    __block NSData *sigDer = nil;
    __block NSString *nonceHex = nil;
    __block NSString *uuid = nil;
    __block uint64_t maskedCap = 0;

    dispatch_sync(MDShieldLeaseQueue(), ^{
        canonical = g_leaseProof.canonical;
        sigDer    = g_leaseProof.ecSigDer;
        nonceHex  = g_leaseProof.nonceHex;
        uuid      = g_leaseProof.uuid;
        maskedCap = g_leaseProof.capMask;
    });

    if (!canonical.length || !sigDer.length || !nonceHex.length || !uuid.length) {
        MDShieldInvalidateLease();
        return NO;
    }

    if (!MDVerifyECDSASignature(canonical, sigDer)) {
        MDShieldInvalidateLease();
        return NO;
    }

    if (MDUnmaskCapValue(maskedCap, nonceHex, uuid) != (kCapPartA ^ kCapPartB)) {
        MDShieldInvalidateLease();
        return NO;
    }
    return YES;
}

BOOL MDShieldVerifyRenderTick(void) {
    if (!MDShieldFastTokenOK()) return NO;

    static std::atomic<double> sLastHeavyCheck{0.0};
    double now = CACurrentMediaTime();
    double prev = sLastHeavyCheck.load(std::memory_order_relaxed);
    if (now - prev >= 3.0) {
        sLastHeavyCheck.store(now, std::memory_order_relaxed);
        if (!MDShieldVerifyLive("esp_render_tick")) {
            return NO;
        }
    }
    return YES;
}
