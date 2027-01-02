#pragma once

#include "bio_aim_config.hpp"
#include "bio_aim_math.hpp"

#include <cstdint>
#include <vector>

namespace bioaim {

struct TargetSnapshot {
    uint64_t id        = 0;
    Vec3     headPos   = {};
    Vec3     chestPos  = {};
    Vec3     hipPos    = {};
    Vec3     velocity  = {};
    int32_t  curHp     = 200;
    int32_t  maxHp     = 200;
    bool     isDead    = false;
    bool     isKnocked = false;
    bool     isTeammate = false;
    bool     isVisible = true;
};

struct FrameContext {
    Vec3  cameraEyePos        = {};
    Quat  currentAimRot       = Quat::Identity();
    Quat  userDesiredRot      = Quat::Identity();
    Quat  nativeAssistedRot   = Quat::Identity();
    bool  nativeDidAssist     = false;
    bool  isFiring            = false;
    bool  isSighting          = false;
    float weaponMaxRange      = 140.0f;
    float deltaTimeSec        = 1.0f / 60.0f;
    float timeSec             = 0.0f;
};

struct AssistOutput {
    Quat     finalRotation = Quat::Identity();
    bool     assisted      = false;
    uint64_t lockedTarget  = 0;
    float    headBlend     = 0.0f;
    float    appliedDegSec = 0.0f;
};

class BioAimEngine {
public:
    explicit BioAimEngine(const AimConfig& cfg = AimConfig::MakePreset(AimPreset::LegitRanked));

    void SetConfig(const AimConfig& cfg) { cfg_ = cfg; }
    const AimConfig& GetConfig() const { return cfg_; }

    void ResetState();

    AssistOutput Evaluate(const FrameContext& ctx, const std::vector<TargetSnapshot>& candidates);

    float GetCurrentHeadshotRatio() const;
    uint32_t GetTotalEngagements() const { return totalEngagements_; }
    uint32_t GetHeadEngagements() const { return headEngagements_; }

private:
    const TargetSnapshot* SelectBestTarget(const FrameContext& ctx,
                                           const std::vector<TargetSnapshot>& candidates,
                                           float activeFovDeg,
                                           float effectiveRange);

    Vec3 ComputeAdaptiveAimPoint(const TargetSnapshot& target,
                                 const FrameContext& ctx,
                                 float userPitchDeltaDeg,
                                 float& outHeadBlend);

    void RecordEngagement(bool targetedHead);

    AimConfig cfg_;

    uint64_t lockedTargetId_       = 0;
    float    lockDurationSec_      = 0.0f;
    float    switchCooldownSec_    = 0.0f;
    float    dragHeadBlend_        = 0.0f;
    float    prevPitchVelDegSec_   = 0.0f;
    float    prevYawVelDegSec_     = 0.0f;
    bool     wasFiringLastFrame_   = false;
    bool     allowHeadThisBurst_   = true;

    uint32_t totalEngagements_     = 0;
    uint32_t headEngagements_      = 0;
    uint32_t frameCounter_         = 0;
};

} // namespace bioaim
