#pragma once

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
#include <array>
#include <string>

// Compile-time rolling-XOR string encryption so sensitive strings never appear
// in plaintext inside __TEXT,__cstring.
template <size_t N, uint8_t KeySeed>
struct MDObfString {
    std::array<uint8_t, N> enc{};

    constexpr MDObfString(const char (&str)[N]) {
        for (size_t i = 0; i < N; i++) {
            uint8_t k = static_cast<uint8_t>(KeySeed + static_cast<uint8_t>(i * 0x29u) + 0x17u);
            enc[i] = static_cast<uint8_t>(static_cast<uint8_t>(str[i]) ^ k);
        }
    }

    __attribute__((always_inline)) inline std::string decode() const {
        std::string out(N > 0 ? N - 1 : 0, '\0');
        for (size_t i = 0; i + 1 < N; i++) {
            uint8_t k = static_cast<uint8_t>(KeySeed + static_cast<uint8_t>(i * 0x29u) + 0x17u);
            out[i] = static_cast<char>(enc[i] ^ k);
        }
        return out;
    }

    __attribute__((always_inline)) inline NSString * _Nonnull ns() const {
        std::string s = decode();
        NSString *res = [[NSString alloc] initWithBytes:s.data()
                                                 length:s.size()
                                               encoding:NSUTF8StringEncoding];
        volatile char *p = const_cast<char *>(s.data());
        for (size_t i = 0; i < s.size(); i++) p[i] = 0;
        return res ?: @"";
    }
};

#define MD_OBF_STR(lit) \
    ([]() -> NSString * _Nonnull { \
        constexpr MDObfString<sizeof(lit), static_cast<uint8_t>((__LINE__ * 31u + sizeof(lit) * 13u) & 0xFFu)> _s(lit); \
        return _s.ns(); \
    }())
#endif

#ifdef __cplusplus
extern "C" {
#endif

#ifndef MD_SHIELD_HIDDEN
#define MD_SHIELD_HIDDEN __attribute__((visibility("hidden")))
#endif

// Split runtime capability words (populated ONLY after ECDSA P-256 verification).
// Checked directly inline at protected call sites so patching a single function
// cannot forge runtime capability state.
MD_SHIELD_HIDDEN extern volatile uint64_t g_mdCapWordA;
MD_SHIELD_HIDDEN extern volatile uint64_t g_mdCapWordB;
MD_SHIELD_HIDDEN extern volatile uint8_t  g_mdSealArmed;

static __attribute__((always_inline)) inline BOOL MDShieldInlineCapCheck(void) {
    uint64_t a = g_mdCapWordA ^ 0x61D48F2E9A735C1BULL;
    uint64_t b = ~(g_mdCapWordB ^ 0xC4A71E39B052D86FULL);
    uint64_t exp = (0x3E51728491AB4CD2ULL ^ 0x99929B96C573FA23ULL);
    return (g_mdSealArmed == 0xA5u && a == exp && b == exp) ? YES : NO;
}

MD_SHIELD_HIDDEN BOOL MDShieldEnvironmentIntegrityOK(NSString * _Nullable * _Nullable outReason);
MD_SHIELD_HIDDEN BOOL MDShieldIsProxyActive(void);
MD_SHIELD_HIDDEN BOOL MDShieldValidateServerTrust(SecTrustRef _Nonnull serverTrust, NSString * _Nonnull host);
MD_SHIELD_HIDDEN NSString * _Nullable MDShieldEndpointURL(void);
MD_SHIELD_HIDDEN NSString * _Nullable MDShieldPackC2S(NSDictionary * _Nonnull payload,
                                                      uint64_t timestamp,
                                                      NSData * _Nonnull nonce16);
MD_SHIELD_HIDDEN NSDictionary * _Nullable MDShieldUnpackS2C(NSString * _Nonnull b64Blob,
                                                            NSData * _Nonnull expectedNonce16,
                                                            uint64_t * _Nullable outServerTs);
MD_SHIELD_HIDDEN NSData * _Nullable MDShieldEncryptLocalBlob(NSData * _Nonnull plain, NSString * _Nonnull hwSeed);
MD_SHIELD_HIDDEN NSData * _Nullable MDShieldDecryptLocalBlob(NSData * _Nonnull blob, NSString * _Nonnull hwSeed);
MD_SHIELD_HIDDEN BOOL MDShieldCommitVerifiedLease(BOOL okFlag,
                                                  NSString * _Nonnull code,
                                                  NSString * _Nonnull key,
                                                  NSString * _Nonnull uuid,
                                                  int64_t expiresTs,
                                                  int64_t serverTs,
                                                  NSString * _Nonnull nonceHex,
                                                  NSString * _Nonnull leaseId,
                                                  NSString * _Nonnull capMaskHex,
                                                  NSString * _Nonnull ecSigB64,
                                                  BOOL isLifetime);
MD_SHIELD_HIDDEN void MDShieldInvalidateLease(void);
MD_SHIELD_HIDDEN BOOL MDShieldVerifyLive(const char * _Nonnull siteTag);
MD_SHIELD_HIDDEN BOOL MDShieldVerifyRenderTick(void);

#ifdef __cplusplus
}
#endif
