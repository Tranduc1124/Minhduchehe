#ifdef __APPLE__
#import <Foundation/Foundation.h>
#endif
#include <stdint.h>
#include <stddef.h>

#ifdef __APPLE__

NS_ASSUME_NONNULL_BEGIN

#define TSERVER_SDK_RELEASE_VERSION @"2.2.0"
#define APICLIENT_HAS_TERMINAL_EVENTS 1

typedef void (^APIClientTerminalEventBlock)(NSDictionary *result);

FOUNDATION_EXTERN void APIClientConfigure(NSString * _Nullable packageToken);
FOUNDATION_EXTERN void APIClientRegisterObfThreadBuffer(void * _Nullable buffer, size_t byteLength);
/// Optional strict license key format rule (e.g. prefix @"MINDZE", groupCount 3, groupLength 4
/// requires exact format @"MINDZE-XXXX-XXXX-XXXX"). Pass nil or 0 to disable.
FOUNDATION_EXTERN void APIClientSetRequiredKeyFormat(NSString * _Nullable requiredPrefix,
                                                     NSUInteger groupCount,
                                                     NSUInteger groupLength);
/// Require a valid post-link build-time code seal over __TEXT,__tscore and __TEXT,__text.
/// When invoked by a sealed host app, any static on-disk binary modification fails closed.
FOUNDATION_EXTERN void APIClientRequireSealedCore(void);

// ---- C Bridge (tương thích style APIKey) ----
FOUNDATION_EXTERN void setTokenC(const char * _Nullable token);
FOUNDATION_EXTERN void setENC(int enable);
FOUNDATION_EXTERN void setVerC(const char * _Nullable ver);
FOUNDATION_EXTERN void loadingC(void (^ _Nullable execute)(void));
FOUNDATION_EXTERN void APIClientStartAuthorization(dispatch_block_t _Nullable onValid,
                                                    dispatch_block_t _Nullable onRevoked);
FOUNDATION_EXTERN void APIClientStartAuthorizationWithEvents(dispatch_block_t _Nullable onValid,
                                                              dispatch_block_t _Nullable onRevoked,
                                                              APIClientTerminalEventBlock _Nullable onTerminal);
FOUNDATION_EXTERN BOOL APIClientPerformAuthorized(NSString * _Nullable capability,
                                                   dispatch_block_t _Nullable work,
                                                   dispatch_block_t _Nullable denied);
FOUNDATION_EXTERN void APIClientOpenPaid(dispatch_block_t _Nullable onPaid);
FOUNDATION_EXTERN void APIClientConfirmKey(NSString * _Nullable key,
                                            APIClientTerminalEventBlock _Nullable success,
                                            APIClientTerminalEventBlock _Nullable failure);
FOUNDATION_EXTERN BOOL APIClientHandleOpenURL(NSURL * _Nullable url);
/// YES only after the user confirmed the VALID/key screen. The paid menu must
/// stay closed until this returns YES (prevents auto-opening after UUID verify).
FOUNDATION_EXTERN BOOL APIClientValidConfirmed(void);
FOUNDATION_EXTERN NSString *APIClientRenderTemplate(NSString * _Nullable text);
/// 32-byte license-bound content key, available only while the signed lease is
/// valid and the ECIES envelope authenticates. Nil otherwise (expired, revoked,
/// tampered, or legacy build identity). Encrypt paid assets with this key.
FOUNDATION_EXTERN NSData * _Nullable APIClientContentKey(void);
// Bảo vệ hàm mở menu của host khỏi bị hook/patch (tuỳ chọn, gọi 1 lần).
FOUNDATION_EXTERN BOOL APIClientProtectHostFunction(const void * _Nullable function);
FOUNDATION_EXTERN BOOL APIClientProtectHostMethod(Class _Nullable cls, SEL _Nullable selector);

@interface APIClient : NSObject
+ (void)startAuthorization:(dispatch_block_t _Nullable)onValid onRevoked:(dispatch_block_t _Nullable)onRevoked;
+ (void)startAuthorization:(dispatch_block_t _Nullable)onValid onRevoked:(dispatch_block_t _Nullable)onRevoked onTerminal:(APIClientTerminalEventBlock _Nullable)onTerminal;
+ (BOOL)performAuthorized:(NSString * _Nullable)capability work:(dispatch_block_t _Nullable)work denied:(dispatch_block_t _Nullable)denied;
+ (void)openPaid:(dispatch_block_t _Nullable)onPaid;
+ (void)confirmKey:(NSString * _Nullable)key success:(APIClientTerminalEventBlock _Nullable)success failure:(APIClientTerminalEventBlock _Nullable)failure;
+ (NSString *)renderTemplate:(NSString * _Nullable)text;
+ (BOOL)protectHostFunction:(const void * _Nullable)function;
+ (BOOL)protectHostMethod:(Class _Nullable)cls selector:(SEL _Nullable)selector;
+ (void)setRequiredKeyFormat:(NSString * _Nullable)requiredPrefix
                  groupCount:(NSUInteger)groupCount
                 groupLength:(NSUInteger)groupLength;
+ (void)requireSealedCore;
@end

NS_ASSUME_NONNULL_END

#else // !__APPLE__ (portable C/C++ host test environment)

#ifndef _Nonnull
#define _Nonnull
#endif
#ifndef _Nullable
#define _Nullable
#endif
#ifdef __cplusplus
extern "C" void APIClientRegisterObfThreadBuffer(void *buffer, size_t byteLength);
#else
extern void APIClientRegisterObfThreadBuffer(void *buffer, size_t byteLength);
#endif

#endif // __APPLE__

// ============================================================================
// Compile-time polymorphic token obfuscation (C++14 / C++17, for .mm/.xm sources)
// ============================================================================
// Customers only need these 2 files (APIClient.h + libAPIClient.a). Use:
//
//   #define APICLIENT_NO_AUTO_SETUP
//   #import "APIClient/APIClient.h"
//   setTokenC(TS_OBF_STR("pkg_your_token_here"));
//
// Plaintext literals never enter __cstring/.rodata; each callsite and build
// derives a distinct 64-bit SplitMix64 + ARX keystream, and setTokenC scrubs
// the caller's thread-local decode slot immediately after token ingestion.
#ifdef __cplusplus
namespace TserverApiClientObf {

constexpr uint64_t splitMix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

template <size_t M>
constexpr uint64_t constexprHash64(const char (&s)[M]) {
    uint64_t h = 0xCBF29CE484222325ULL;
    for (size_t i = 0; i < M; ++i) {
        h ^= static_cast<uint64_t>(static_cast<uint8_t>(s[i]));
        h *= 0x100000001B3ULL;
    }
    return splitMix64(h ^ (static_cast<uint64_t>(M) * 0x9E3779B97F4A7C15ULL));
}

constexpr uint64_t deriveSeed(uint64_t line,
                              uint64_t counter,
                              uint64_t timeHash,
                              uint64_t fileHash,
                              size_t litSize) {
    uint64_t mixed = (line * 0x9E3779B97F4A7C15ULL)
                   ^ (counter * 0xBF58476D1CE4E5B9ULL)
                   ^ timeHash
                   ^ (fileHash * 0xD6E8FEB86659FD93ULL)
                   ^ (static_cast<uint64_t>(litSize) * 0x94D049BB133111EBULL);
    uint64_t s = splitMix64(mixed ^ 0x6A09E667F3BCC908ULL);
    return s != 0ULL ? s : 0x9E3779B97F4A7C15ULL;
}

constexpr uint8_t rotl8(uint8_t v, unsigned int r) {
    return static_cast<uint8_t>(((static_cast<uint32_t>(v) << r) | (static_cast<uint32_t>(v) >> (8u - r))) & 0xFFu);
}

constexpr uint8_t rotr8(uint8_t v, unsigned int r) {
    return static_cast<uint8_t>(((static_cast<uint32_t>(v) >> r) | (static_cast<uint32_t>(v) << (8u - r))) & 0xFFu);
}

inline void volatileZero(void * _Nonnull ptr, size_t len) {
    volatile uint8_t *p = static_cast<volatile uint8_t *>(ptr);
    for (size_t i = 0; i < len; ++i) {
        p[i] = 0u;
    }
#if defined(__GNUC__) || defined(__clang__)
    __asm__ __volatile__("" : : "r"(ptr) : "memory");
#endif
}

struct Ring {
    char slots[4][512];
    size_t cursor;
    int registered;
};

inline Ring &threadRing() {
    static __thread Ring ring;
    if (!ring.registered) {
        ring.registered = 1;
        APIClientRegisterObfThreadBuffer(ring.slots, sizeof(ring.slots));
    }
    return ring;
}

template <size_t N, uint64_t Seed>
struct ObfStr {
    uint8_t data[N];

    constexpr ObfStr(const char (&str)[N]) : data{} {
        uint64_t state = Seed ^ 0xBF58476D1CE4E5B9ULL;
        for (size_t i = 0; i < N; ++i) {
            uint64_t ks = splitMix64(Seed ^ (static_cast<uint64_t>(i) * 0x9E3779B97F4A7C15ULL) ^ state);
            uint8_t k0 = static_cast<uint8_t>(ks & 0xFFu);
            uint8_t k1 = static_cast<uint8_t>((ks >> 8) & 0xFFu);
            uint8_t k2 = static_cast<uint8_t>((ks >> 16) & 0xFFu);
            unsigned int r1 = static_cast<unsigned int>((ks >> 24) & 7u);
            if (r1 == 0u) r1 = 3u;
            unsigned int r2 = static_cast<unsigned int>((ks >> 32) & 7u);
            if (r2 == 0u) r2 = 5u;

            uint8_t c = static_cast<uint8_t>(static_cast<uint8_t>(str[i]) ^ k0);
            c = rotl8(c, r1);
            c = static_cast<uint8_t>((static_cast<uint32_t>(c) + static_cast<uint32_t>(k1)) & 0xFFu);
            c = rotr8(c, r2);
            c = static_cast<uint8_t>(c ^ k2);
            data[i] = c;
            state = splitMix64(state ^ ks ^ (static_cast<uint64_t>(c) * 0x94D049BB133111EBULL));
        }
    }

    inline void decrypt(char * _Nonnull out) const {
        const uint8_t *src = data;
        uint64_t rtSeed = Seed;
#if defined(__GNUC__) || defined(__clang__)
        __asm__ __volatile__("" : "+r"(src), "+r"(rtSeed) : : "memory");
#endif
        uint64_t state = rtSeed ^ 0xBF58476D1CE4E5B9ULL;
        for (size_t i = 0; i < N; ++i) {
            uint64_t ks = splitMix64(rtSeed ^ (static_cast<uint64_t>(i) * 0x9E3779B97F4A7C15ULL) ^ state);
            uint8_t k0 = static_cast<uint8_t>(ks & 0xFFu);
            uint8_t k1 = static_cast<uint8_t>((ks >> 8) & 0xFFu);
            uint8_t k2 = static_cast<uint8_t>((ks >> 16) & 0xFFu);
            unsigned int r1 = static_cast<unsigned int>((ks >> 24) & 7u);
            if (r1 == 0u) r1 = 3u;
            unsigned int r2 = static_cast<unsigned int>((ks >> 32) & 7u);
            if (r2 == 0u) r2 = 5u;

            uint8_t encByte = src[i];
            uint8_t c = static_cast<uint8_t>(encByte ^ k2);
            c = rotl8(c, r2);
            c = static_cast<uint8_t>((static_cast<uint32_t>(c) + 256u - static_cast<uint32_t>(k1)) & 0xFFu);
            c = rotr8(c, r1);
            out[i] = static_cast<char>(c ^ k0);
            state = splitMix64(state ^ ks ^ (static_cast<uint64_t>(encByte) * 0x94D049BB133111EBULL));
        }
    }
};

template <size_t N, uint64_t Seed>
inline const char * _Nonnull materializeToRing(const ObfStr<N, Seed> &enc) {
    Ring &ring = threadRing();
    char *slot = ring.slots[(ring.cursor++) & 3u];
    volatileZero(slot, sizeof(ring.slots[0]));

    char tmp[N > 0 ? N : 1];
    enc.decrypt(tmp);
    size_t payloadLen = N > 0 ? (N - 1u) : 0u;
    size_t maxChars = sizeof(ring.slots[0]) - 1u;
    size_t copyLen = payloadLen < maxChars ? payloadLen : maxChars;
    for (size_t i = 0; i < copyLen; ++i) {
        slot[i] = tmp[i];
    }
    slot[copyLen] = '\0';
    volatileZero(tmp, sizeof(tmp));
    return slot;
}

} // namespace TserverApiClientObf

#define APICLIENT_OBF_SEED(literal) \
    (::TserverApiClientObf::deriveSeed( \
        static_cast<uint64_t>(__LINE__), \
        static_cast<uint64_t>(__COUNTER__), \
        ::TserverApiClientObf::constexprHash64(__TIME__), \
        ::TserverApiClientObf::constexprHash64(__FILE__), \
        sizeof(literal)))

#define APICLIENT_OBF_STR(literal) \
    ([]() -> const char * _Nonnull { \
        constexpr static const ::TserverApiClientObf::ObfStr< \
            sizeof(literal), APICLIENT_OBF_SEED(literal)> _enc(literal); \
        return ::TserverApiClientObf::materializeToRing(_enc); \
    })()

#ifndef TS_OBF_STR
#define TS_OBF_STR(literal) APICLIENT_OBF_STR(literal)
#endif
#endif // __cplusplus
