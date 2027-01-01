#pragma once

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
#include <string>

namespace MDPolyObf {

constexpr uint64_t splitMix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

template <size_t M>
constexpr uint64_t hashLiteral(const char (&s)[M]) {
    uint64_t h = 0xCBF29CE484222325ULL;
    for (size_t i = 0; i < M; i++) {
        h ^= static_cast<uint64_t>(static_cast<uint8_t>(s[i]));
        h *= 0x100000001B3ULL;
    }
    return splitMix64(h ^ (static_cast<uint64_t>(M) * 0x9E3779B97F4A7C15ULL));
}

constexpr uint64_t deriveSeed(uint64_t line,
                              uint64_t counter,
                              uint64_t timeHash,
                              uint64_t fileHash,
                              size_t litLen) {
    uint64_t mixed = (line * 0x9E3779B97F4A7C15ULL) ^
                     (counter * 0xBF58476D1CE4E5B9ULL) ^
                     timeHash ^
                     (fileHash * 0xD6E8FEB86659FD93ULL) ^
                     (static_cast<uint64_t>(litLen) * 0x94D049BB133111EBULL);
    uint64_t s = splitMix64(mixed ^ 0x6A09E667F3BCC908ULL);
    return s != 0ULL ? s : 0x9E3779B97F4A7C15ULL;
}

constexpr uint8_t rotl8(uint8_t v, unsigned int r) {
    return static_cast<uint8_t>(((static_cast<uint32_t>(v) << r) | (static_cast<uint32_t>(v) >> (8u - r))) & 0xFFu);
}

constexpr uint8_t rotr8(uint8_t v, unsigned int r) {
    return static_cast<uint8_t>(((static_cast<uint32_t>(v) >> r) | (static_cast<uint32_t>(v) << (8u - r))) & 0xFFu);
}

template <size_t N, uint64_t Seed>
struct MDObfString {
    uint8_t enc[N];

    constexpr MDObfString(const char (&str)[N]) : enc{} {
        uint64_t st = Seed ^ 0xBF58476D1CE4E5B9ULL;
        for (size_t i = 0; i < N; i++) {
            uint64_t ks = splitMix64(Seed ^ (static_cast<uint64_t>(i) * 0x9E3779B97F4A7C15ULL) ^ st);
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
            enc[i] = c;
            st = splitMix64(st ^ ks ^ (static_cast<uint64_t>(c) * 0x94D049BB133111EBULL));
        }
    }

    // Zero-allocation stack decode for constructors and hot verification paths.
    __attribute__((always_inline)) inline void decodeC(char * _Nonnull outBuf, size_t cap) const {
        if (cap == 0) return;
        const uint8_t *src = enc;
        uint64_t rtSeed = Seed;
#if defined(__GNUC__) || defined(__clang__)
        __asm__ __volatile__("" : "+r"(src), "+r"(rtSeed) : : "memory");
#endif
        const size_t payload = (N > 0) ? (N - 1u) : 0u;
        const size_t lim = payload < (cap - 1u) ? payload : (cap - 1u);
        uint64_t st = rtSeed ^ 0xBF58476D1CE4E5B9ULL;
        for (size_t i = 0; i < lim; i++) {
            uint64_t ks = splitMix64(rtSeed ^ (static_cast<uint64_t>(i) * 0x9E3779B97F4A7C15ULL) ^ st);
            uint8_t k0 = static_cast<uint8_t>(ks & 0xFFu);
            uint8_t k1 = static_cast<uint8_t>((ks >> 8) & 0xFFu);
            uint8_t k2 = static_cast<uint8_t>((ks >> 16) & 0xFFu);
            unsigned int r1 = static_cast<unsigned int>((ks >> 24) & 7u);
            if (r1 == 0u) r1 = 3u;
            unsigned int r2 = static_cast<unsigned int>((ks >> 32) & 7u);
            if (r2 == 0u) r2 = 5u;

            uint8_t eb = src[i];
            uint8_t c = static_cast<uint8_t>(eb ^ k2);
            c = rotl8(c, r2);
            c = static_cast<uint8_t>((static_cast<uint32_t>(c) + 256u - static_cast<uint32_t>(k1)) & 0xFFu);
            c = rotr8(c, r1);
            outBuf[i] = static_cast<char>(c ^ k0);
            st = splitMix64(st ^ ks ^ (static_cast<uint64_t>(eb) * 0x94D049BB133111EBULL));
        }
        outBuf[lim] = '\0';
    }

    __attribute__((always_inline)) inline std::string decode() const {
        char tmp[N > 0 ? N : 1];
        decodeC(tmp, sizeof(tmp));
        std::string out(tmp, (N > 0) ? (N - 1u) : 0u);
        volatile char *p = tmp;
        for (size_t i = 0; i < sizeof(tmp); i++) p[i] = 0;
        return out;
    }

    __attribute__((always_inline)) inline NSString * _Nonnull ns() const {
        char tmp[N > 0 ? N : 1];
        decodeC(tmp, sizeof(tmp));
        NSString *res = [[NSString alloc] initWithBytes:tmp
                                                 length:(N > 0 ? N - 1u : 0u)
                                               encoding:NSUTF8StringEncoding];
        volatile char *p = tmp;
        for (size_t i = 0; i < sizeof(tmp); i++) p[i] = 0;
        return res ?: @"";
    }
};

} // namespace MDPolyObf

#define MD_OBF_STR(lit) \
    ([]() -> NSString * _Nonnull { \
        constexpr ::MDPolyObf::MDObfString<sizeof(lit), ::MDPolyObf::deriveSeed( \
            static_cast<uint64_t>(__LINE__), \
            static_cast<uint64_t>(__COUNTER__), \
            ::MDPolyObf::hashLiteral(__TIME__), \
            ::MDPolyObf::hashLiteral(__FILE__), \
            sizeof(lit))> _s(lit); \
        return _s.ns(); \
    }())

#define MD_OBF_CSTR(lit, buf) \
    do { \
        constexpr ::MDPolyObf::MDObfString<sizeof(lit), ::MDPolyObf::deriveSeed( \
            static_cast<uint64_t>(__LINE__), \
            static_cast<uint64_t>(__COUNTER__), \
            ::MDPolyObf::hashLiteral(__TIME__), \
            ::MDPolyObf::hashLiteral(__FILE__), \
            sizeof(lit))> _s(lit); \
        _s.decodeC((buf), sizeof(buf)); \
    } while (0)
#endif

#include "md_build_seal.h"
#include <signal.h>
#include <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef MD_SHIELD_HIDDEN
#define MD_SHIELD_HIDDEN __attribute__((visibility("hidden")))
#endif

#define MD_INLINE_TERMINATE()     do {         kill(getpid(), SIGKILL);         _exit(1);         __builtin_trap();     } while (0)

MD_SHIELD_HIDDEN extern volatile uint64_t g_mdCapWordA;
MD_SHIELD_HIDDEN extern volatile uint64_t g_mdCapWordB;
MD_SHIELD_HIDDEN extern volatile uint64_t g_mdSealShadow;
MD_SHIELD_HIDDEN extern volatile uint8_t  g_mdSealArmed;

MD_SHIELD_HIDDEN BOOL MDShieldEnvironmentIntegrityOK(NSString * _Nullable * _Nullable outReason);
MD_SHIELD_HIDDEN void MDShieldEnforceIntegrityOrTerminate(uint32_t siteId);
MD_SHIELD_HIDDEN void MDShieldProtectHostMethod(Class _Nullable cls, SEL _Nullable sel);
MD_SHIELD_HIDDEN void MDShieldProtectHostFunc(const void * _Nullable fn);
MD_SHIELD_HIDDEN void MDShieldMarkObjCWatchesArmed(void);
MD_SHIELD_HIDDEN void MDShieldStartWatchdog(void);
MD_SHIELD_HIDDEN BOOL MDShieldSyncWithSDK(void);
MD_SHIELD_HIDDEN void MDShieldInvalidateLease(void);
MD_SHIELD_HIDDEN BOOL MDShieldVerifyLive(uint32_t siteId);
MD_SHIELD_HIDDEN BOOL MDShieldVerifyRenderTick(void);
MD_SHIELD_HIDDEN BOOL MDShieldKeyFormatValid(NSString * _Nullable keyOrMasked);
MD_SHIELD_HIDDEN BOOL MDShieldVerifyMainImageSelectors(void);
MD_SHIELD_HIDDEN BOOL MDShieldUnlockGameOffsets(const volatile void * _Nonnull slotPtr,
                                                size_t slotBytes,
                                                uint32_t slotIndex,
                                                void * _Nonnull outStruct,
                                                size_t outStructBytes);

// SDK gate symbols referenced by inline integrity checks across translation units.
extern BOOL APIClientValidConfirmed(void);
extern BOOL APIClientIsValid(void);
extern BOOL APIClientPerformAuthorized(NSString * _Nullable capability,
                                       dispatch_block_t _Nullable work,
                                       dispatch_block_t _Nullable denied);
extern NSData * _Nullable APIClientContentKey(void);
extern void APIClientRequireSealedCore(void);

static __attribute__((always_inline)) inline BOOL MDShieldOpcodeClean(const void * _Nullable rawFn) {
    if (!rawFn) return NO;
#if defined(__arm64__) || defined(__aarch64__)
    const uint32_t *ins = (const uint32_t *)((uintptr_t)rawFn & 0x0000007FFFFFFFFFULL);
    uint32_t i0 = ins[0];
    uint32_t i1 = ins[1];
    uint32_t i2 = ins[2];
    // Immediate RET / RETAA / RETAB
    if ((i0 & 0xFFFFFC1Fu) == 0xD65F0000u || i0 == 0xD65F0BFFu || i0 == 0xD65F0FFFu) return NO;
    // MOV w0/x0, #imm; RET
    if (((i1 & 0xFFFFFC1Fu) == 0xD65F0000u || i1 == 0xD65F0BFFu || i1 == 0xD65F0FFFu) &&
        ((i0 & 0xFFE0001Fu) == 0x52800000u || (i0 & 0xFFE0001Fu) == 0xD2800000u ||
         (i0 & 0xFFE0001Fu) == 0x12800000u || i0 == 0x2A1F03E0u || i0 == 0xAA1F03E0u)) return NO;
    // Unconditional branch at +0
    if ((i0 & 0xFC000000u) == 0x14000000u) return NO;
    // Software traps BRK / HLT / UDF at +0/+4
    if ((i0 & 0xFFE0001Fu) == 0xD4200000u || (i1 & 0xFFE0001Fu) == 0xD4200000u ||
        (i0 & 0xFFE0001Fu) == 0xD4400000u || (i1 & 0xFFE0001Fu) == 0xD4400000u ||
        (i0 & 0xFFFF0000u) == 0x00000000u || (i1 & 0xFFFF0000u) == 0x00000000u) return NO;
    // PC-literal LDR Xn, #imm; BR/BLR Xn
    if ((i0 & 0xFF000000u) == 0x58000000u &&
        ((i1 & 0xFFFFFC1Fu) == 0xD61F0000u || (i1 & 0xFFFFFC1Fu) == 0xD63F0000u ||
         (i1 & 0xFFFFFC1Fu) == 0xD61F081Fu || (i1 & 0xFFFFFC1Fu) == 0xD61F0C1Fu)) return NO;
    // NOP + RET
    if (i0 == 0xD503201Fu && (i1 == 0xD65F03C0u || i2 == 0xD65F03C0u)) return NO;

    // 8-instruction code-cave constant-return stub detection:
    //   stp x29,x30,[sp,#-16]!; mov x29,sp; bl cave; ldp x29,x30,[sp],#16; mov w0,#1; ret
    bool sawCond = false;
    int lastBl = -1;
    for (int k = 0; k < 8; ++k) {
        uint32_t op = ins[k];
        if (((op & 0xFF000010u) == 0x54000000u && (op & 0x0Fu) < 0x0Eu) ||
            ((op & 0x7E000000u) == 0x34000000u && (op & 0x1Fu) != 31u) ||
            ((op & 0x7E000000u) == 0x36000000u && (op & 0x1Fu) != 31u)) {
            sawCond = true;
            break;
        }
        if ((op & 0xFC000000u) == 0x94000000u) {
            lastBl = k;
        }
        if ((op & 0xFFFFFC1Fu) == 0xD65F0000u || op == 0xD65F0BFFu || op == 0xD65F0FFFu) {
            if (!sawCond && k > 0) {
                uint32_t p1 = ins[k - 1];
                bool p1Mov = ((p1 & 0xFFE0001Fu) == 0x52800000u || (p1 & 0xFFE0001Fu) == 0xD2800000u ||
                              (p1 & 0xFFE0001Fu) == 0x12800000u || p1 == 0x2A1F03E0u || p1 == 0xAA1F03E0u);
                if ((k - 1) > lastBl && p1Mov) return NO;
                if (k >= 2 && (k - 2) > lastBl) {
                    uint32_t p2 = ins[k - 2];
                    bool p2Mov = ((p2 & 0xFFE0001Fu) == 0x52800000u || (p2 & 0xFFE0001Fu) == 0xD2800000u ||
                                  (p2 & 0xFFE0001Fu) == 0x12800000u || p2 == 0x2A1F03E0u || p2 == 0xAA1F03E0u);
                    if (p2Mov && ((p1 & 0xFFC07FFFu) == 0xA8C07BFDu || (p1 & 0xFFC07FFFu) == 0xA9407BFDu)) {
                        return NO;
                    }
                }
            }
            break;
        }
    }
#endif
    return YES;
}

static __attribute__((always_inline)) inline BOOL MDShieldInlineCapCheck(void) {
    uint64_t a = g_mdCapWordA ^ MD_BUILD_MASK_A;
    uint64_t b = ~(g_mdCapWordB ^ MD_BUILD_MASK_B);
    uint64_t exp = (MD_BUILD_CAP_PART_A ^ MD_BUILD_CAP_PART_B);
    uint64_t sh = g_mdSealShadow ^ MD_BUILD_SHADOW_MSK;
    return (g_mdSealArmed == MD_BUILD_ARM_MAGIC &&
            a == exp && b == exp &&
            sh == MD_BUILD_SHADOW_VAL) ? YES : NO;
}

static __attribute__((always_inline)) inline BOOL MDShieldInlineGateCheck(void) {
    if (!MDShieldInlineCapCheck()) return NO;
    if (!MDShieldOpcodeClean((const void *)&MDShieldEnvironmentIntegrityOK) ||
        !MDShieldOpcodeClean((const void *)&MDShieldEnforceIntegrityOrTerminate) ||
        !MDShieldOpcodeClean((const void *)&MDShieldVerifyLive) ||
        !MDShieldOpcodeClean((const void *)&MDShieldSyncWithSDK) ||
        !MDShieldOpcodeClean((const void *)&APIClientValidConfirmed) ||
        !MDShieldOpcodeClean((const void *)&APIClientIsValid) ||
        !MDShieldOpcodeClean((const void *)&APIClientPerformAuthorized) ||
        !MDShieldOpcodeClean((const void *)&APIClientContentKey)) {
        return NO;
    }
    return YES;
}

#ifdef __cplusplus
}
#endif
