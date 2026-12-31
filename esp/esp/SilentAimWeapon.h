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

template <typename Reader, typename TextCheck, typename Validator>
uint64_t ResolveHandlerInfo(uint64_t local, Reader read, TextCheck textEq, Validator valid,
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

    auto verifyInfoClass = [&](uint64_t candInfo, uint64_t candKlass) -> bool {
        if (!valid(candInfo) || !valid(candKlass)) return false;
        if (!expectedInfoClass || !expectedInfoClass[0]) return true;
        return textEq(candKlass + 0x10, expectedInfoClass);
    };

    uint64_t info = 0, infoKlass = 0;
    if (read(handler + HandlerInfo, info) && valid(info) &&
        read(info, infoKlass) && verifyInfoClass(info, infoKlass)) {
        if (outInfoOff) *outInfoOff = HandlerInfo;
        return info;
    }
    info = 0; infoKlass = 0;
    if (read(handler + HandlerShotgunInfo, info) && valid(info) &&
        read(info, infoKlass) && verifyInfoClass(info, infoKlass)) {
        if (outInfoOff) *outInfoOff = HandlerShotgunInfo;
        return info;
    }
    const uint64_t dynOff = Il2CppFindHandlerInfoOffset(handler);
    if (dynOff != 0 && dynOff != HandlerInfo && dynOff != HandlerShotgunInfo) {
        info = 0; infoKlass = 0;
        if (read(handler + dynOff, info) && valid(info) &&
            read(info, infoKlass) && verifyInfoClass(info, infoKlass)) {
            if (outInfoOff) *outInfoOff = dynOff;
            return info;
        }
    }
    return 0;
}
} // namespace SilentAimWeapon
