#pragma once

#include <cstdint>

namespace bioaim {

enum class AimPreset : uint8_t {
    LegitRanked  = 0,
    DragHeadshot = 1,
    SubtleAssist = 2
};

struct AimConfig {
    bool  enabled                  = true;
    bool  onlyWhenFiringOrScoping  = true;
    bool  requireActiveThumbDrag   = false;
    bool  requireLineOfSight       = true;
    bool  ignoreKnocked            = true;
    bool  enableDragUpHeadshot     = true;
    bool  enableVelocityLead       = true;
    bool  enableHeadshotRatioGuard = true;

    float fovHipfireDeg            = 9.5f;
    float fovScopedDeg             = 6.0f;
    float maxRangeMeters           = 140.0f;

    float maxAngularVelHipDegSec   = 210.0f;
    float maxAngularVelScopeDegSec = 135.0f;
    float maxAngularAccelDegSec2   = 1100.0f;
    float springStiffness          = 18.0f;
    float assistStrength           = 0.52f;
    float microDeadzoneDeg         = 0.18f;
    float microTremorAmpDeg        = 0.06f;

    float dragUpTriggerPitchDeg    = 0.18f;
    float dragUpHeadRideSpeed      = 6.5f;
    float dragUpDecaySpeed         = 3.0f;

    float maxHeadshotRatio         = 0.52f;
    float maxContinuousLockSec     = 2.6f;
    float targetSwitchCooldownSec  = 0.18f;

    float bulletSpeedMetersPerSec  = 185.0f;
    float maxLeadTimeSec           = 0.14f;

    int32_t visibilityLayerMask    = 0x00000401;

    static AimConfig MakePreset(AimPreset preset) {
        AimConfig cfg;
        switch (preset) {
            case AimPreset::LegitRanked:
                cfg.fovHipfireDeg            = 9.0f;
                cfg.fovScopedDeg             = 5.5f;
                cfg.maxAngularVelHipDegSec   = 195.0f;
                cfg.maxAngularVelScopeDegSec = 125.0f;
                cfg.assistStrength           = 0.48f;
                cfg.maxHeadshotRatio         = 0.48f;
                cfg.enableDragUpHeadshot     = true;
                break;
            case AimPreset::DragHeadshot:
                cfg.fovHipfireDeg            = 11.5f;
                cfg.fovScopedDeg             = 7.0f;
                cfg.maxAngularVelHipDegSec   = 245.0f;
                cfg.maxAngularVelScopeDegSec = 155.0f;
                cfg.assistStrength           = 0.62f;
                cfg.dragUpTriggerPitchDeg    = 0.12f;
                cfg.dragUpHeadRideSpeed      = 8.5f;
                cfg.maxHeadshotRatio         = 0.58f;
                cfg.enableDragUpHeadshot     = true;
                break;
            case AimPreset::SubtleAssist:
                cfg.fovHipfireDeg            = 6.5f;
                cfg.fovScopedDeg             = 4.2f;
                cfg.maxAngularVelHipDegSec   = 155.0f;
                cfg.maxAngularVelScopeDegSec = 100.0f;
                cfg.assistStrength           = 0.34f;
                cfg.maxHeadshotRatio         = 0.42f;
                cfg.requireActiveThumbDrag   = true;
                cfg.enableDragUpHeadshot     = true;
                break;
        }
        return cfg;
    }
};

} // namespace bioaim
