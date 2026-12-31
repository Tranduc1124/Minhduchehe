#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace AvatarVisibility {
// Renderer visibility (UmaAvatarSimple.IsVisible at +0x109 in FFVN 1.135.1).
// Eliminates unspawned pool dummies, hidden corpses, and spectator clones in playerDict
// without dereferencing read-only global-metadata klass->name/namespaze pages on every frame.
enum class CheckResult { Visible, Culled, Hidden, ReadError };

template<class Reader, class Valid>
CheckResult Check(uint64_t player, Reader read, Valid valid,
                  uint64_t avatarMgrOff = 0x7F0,
                  uint64_t mgrRecycledOff = 0xB8,
                  uint64_t mgrAvatarOff = 0x138,
                  uint64_t avatarVisibleOff = 0x109) {
    if (!valid(player)) return CheckResult::Hidden;
    uint64_t manager = 0, avatar = 0, klass = 0;
    uint8_t mgrRecycled = 0, visible = 0;

    if (!read(player + avatarMgrOff, &manager, sizeof(manager))) return CheckResult::ReadError;
    if (!valid(manager)) return CheckResult::Hidden;

    if (mgrRecycledOff != 0 &&
        read(manager + mgrRecycledOff, &mgrRecycled, sizeof(mgrRecycled)) && mgrRecycled != 0) {
        return CheckResult::Hidden;
    }

    if (!read(manager + mgrAvatarOff, &avatar, sizeof(avatar))) return CheckResult::ReadError;
    if (!valid(avatar)) return CheckResult::Hidden;

    if (!read(avatar, &klass, sizeof(klass))) return CheckResult::ReadError;
    if (!valid(klass)) return CheckResult::Hidden;

    if (avatarVisibleOff != 0) {
        if (!read(avatar + avatarVisibleOff, &visible, sizeof(visible))) return CheckResult::ReadError;
        if (visible != 1) return CheckResult::Culled;
    }
    return CheckResult::Visible;
}

template<class Reader, class Valid>
bool IsVisible(uint64_t player, Reader read, Valid valid,
               uint64_t avatarMgrOff = 0x7F0,
               uint64_t mgrRecycledOff = 0xB8,
               uint64_t mgrAvatarOff = 0x138,
               uint64_t avatarVisibleOff = 0x109) {
    return Check(player, read, valid, avatarMgrOff, mgrRecycledOff, mgrAvatarOff, avatarVisibleOff) ==
           CheckResult::Visible;
}
}
