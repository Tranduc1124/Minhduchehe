#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace AvatarVisibility {
// Verify an active, non-recycled character avatar without requiring
// UmaAvatarSimple.IsVisible == 1 (which flips 0/1 when occluded, culled, or
// using DynamicCharacterAvatar) and without dereferencing RO metadata strings.
template<class Reader, class Valid>
bool IsVisible(uint64_t player, Reader read, Valid valid,
               uint64_t avatarMgrOff = 0x7F0,
               uint64_t mgrRecycledOff = 0xB8,
               uint64_t mgrAvatarOff = 0x138) {
    uint64_t manager = 0, avatar = 0, klass = 0;
    uint8_t mgrRecycled = 0;
    auto readPtr = [&](uint64_t base, uint64_t off, uint64_t &out) -> bool {
        return valid(base) && read(base + off, &out, sizeof(out)) && valid(out);
    };
    if (!readPtr(player, avatarMgrOff, manager)) return false;
    if (mgrRecycledOff != 0 &&
        read(manager + mgrRecycledOff, &mgrRecycled, sizeof(mgrRecycled)) && mgrRecycled != 0) {
        return false;
    }
    return readPtr(manager, mgrAvatarOff, avatar) &&
           readPtr(avatar, 0, klass);
}
}
