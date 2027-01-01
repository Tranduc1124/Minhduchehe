#pragma once
#include <cstdint>
#include <cstring>
#include "GameOffsets.h"
#include "SilentAimNativePolicy.h"

namespace SilentAimWeapon {
// GetWeaponOnHand -> GMOCOOEIFMK getter, from the supplied 1.132.1 / 1.134.1 native image.
inline constexpr uint64_t WeaponOwner   = 0x60;
inline constexpr uint64_t WeaponHandler = 0x80;
inline constexpr uint64_t HandlerWeapon      = 0x10;
inline constexpr uint64_t HandlerInfo        = 0x28;
inline constexpr uint64_t HandlerShotgunInfo = 0x278;
inline constexpr uint64_t InfoDirection      = 0x40;
inline constexpr uint64_t InfoOrigin         = 0x4C;

template <typename Reader, typename Validator>
uint64_t OnHand(uint64_t local, Reader read, Validator valid) {
    uint64_t manager = 0, owner = 0, weapon = 0;
    uint8_t combined = 0;
    const uint64_t holderOff = kWeaponHolder ? (uint64_t)kWeaponHolder : 0x7C0ULL;
    if (!valid(local) || !read(local + holderOff, manager) || !valid(manager) ||
        !read(manager + 0x30, owner) || owner != local ||
        !read(manager + 0x160, combined) || combined > 1 ||
        !read(manager + (combined ? 0xA8 : 0xA0), weapon) || !valid(weapon) ||
        !read(weapon + WeaponOwner, owner) || owner != local) return 0;
    return weapon;
}

template <typename Reader, typename ClassCheck, typename Validator>
uint64_t ResolveHandlerInfo(uint64_t local, Reader read, ClassCheck classCheck, Validator valid,
                            const char *expectedInfoClass,
                            uint64_t *outWeapon = nullptr, uint64_t *outHandler = nullptr,
                            uint64_t *outInfoOff = nullptr) {
    if (outWeapon) *outWeapon = 0;
    if (outHandler) *outHandler = 0;
    if (outInfoOff) *outInfoOff = 0;
    if (!valid(local)) return 0;

    uint64_t weapon = OnHand(local, read, valid);
    if (!valid(weapon) && kActiveWeapon) {
        uint64_t cand = 0, owner = 0;
        if (read(local + (uint64_t)kActiveWeapon, cand) && valid(cand) &&
            read(cand + WeaponOwner, owner) && owner == local) {
            weapon = cand;
        }
    }
    if (!valid(weapon) && kRuntimeWeapon) {
        uint64_t cand = 0, owner = 0;
        if (read(local + (uint64_t)kRuntimeWeapon, cand) && valid(cand) &&
            read(cand + WeaponOwner, owner) && owner == local) {
            weapon = cand;
        }
    }
    if (!valid(weapon)) return 0;
    if (outWeapon) *outWeapon = weapon;

    uint64_t handler = 0, hWeapon = 0, hKlass = 0;
    if (!read(weapon + WeaponHandler, handler) || !valid(handler) ||
        !read(handler + HandlerWeapon, hWeapon) || hWeapon != weapon ||
        !read(handler, hKlass) || !valid(hKlass)) {
        return 0;
    }
    if (outHandler) *outHandler = handler;

    auto dirSlotHasPtr = [&](uint64_t candInfo) -> bool {
        auto hasPtrBits = [](uint64_t q) -> bool {
            const uint64_t hi = q >> 32;
            return hi >= 0x00000001ULL && hi <= 0x00007FFFULL;
        };
        uint64_t q40 = 0, q48 = 0;
        if (read(candInfo + InfoDirection, q40) && hasPtrBits(q40)) return true;
        if (read(candInfo + InfoDirection + 8, q48) && hasPtrBits(q48)) return true;
        return false;
    };

    auto dirSlotHasActiveUnitDir = [&](uint64_t candInfo) -> bool {
        float d[3]{};
        if (!read(candInfo + InfoDirection, d)) return false;
        const float lenSq = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
        return (lenSq == lenSq) && lenSq >= 0.70f && lenSq <= 1.30f;
    };

    auto verifyInfoClass = [&](uint64_t candInfo, uint64_t candKlass, bool allowUnreadable) -> bool {
        if (!valid(candInfo) || !valid(candKlass)) return false;
        if (dirSlotHasPtr(candInfo)) return false;
        if (!expectedInfoClass || !expectedInfoClass[0]) return false;
        const int chk = classCheck(candKlass + 0x10, expectedInfoClass);
        if (chk < 0) return false;
        if (chk > 0) return true;
        return allowUnreadable && dirSlotHasActiveUnitDir(candInfo);
    };

    const uint64_t fastOffs[2] = { HandlerInfo, HandlerShotgunInfo };
    for (int i = 0; i < 2; i++) {
        const uint64_t off = fastOffs[i];
        if (off == 0) continue;
        uint64_t info = 0, infoKlass = 0;
        if (read(handler + off, info) && valid(info) &&
            read(info, infoKlass) && verifyInfoClass(info, infoKlass, false)) {
            if (outInfoOff) *outInfoOff = off;
            return info;
        }
    }

    const uint64_t dynOff = Il2CppFindHandlerInfoOffset(handler);
    const uint64_t candOffs[3] = {
        HandlerInfo,
        HandlerShotgunInfo,
        (dynOff != 0 && dynOff != HandlerInfo && dynOff != HandlerShotgunInfo) ? dynOff : 0
    };

    if (candOffs[2] != 0) {
        uint64_t info = 0, infoKlass = 0;
        if (read(handler + candOffs[2], info) && valid(info) &&
            read(info, infoKlass) && verifyInfoClass(info, infoKlass, false)) {
            if (outInfoOff) *outInfoOff = candOffs[2];
            return info;
        }
    }

    // Pass 2: if metadata/TypeInfo are both unreadable, allow only slots that already contain
    // a finite unit direction vector (never zero/uninitialized slots that might be NULL ptrs).
    for (int i = 0; i < 3; i++) {
        const uint64_t off = candOffs[i];
        if (off == 0) continue;
        uint64_t info = 0, infoKlass = 0;
        if (read(handler + off, info) && valid(info) &&
            read(info, infoKlass) && verifyInfoClass(info, infoKlass, true)) {
            if (outInfoOff) *outInfoOff = off;
            return info;
        }
    }
    return 0;
}
} // namespace SilentAimWeapon
