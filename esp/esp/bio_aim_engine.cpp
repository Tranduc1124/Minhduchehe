#include "bio_aim_engine.hpp"

#include <algorithm>
#include <cmath>
#include <limits>

namespace bioaim {

BioAimEngine::BioAimEngine(const AimConfig& cfg) : cfg_(cfg) {}

void BioAimEngine::ResetState() {
    lockedTargetId_     = 0;
    lockDurationSec_    = 0.0f;
    switchCooldownSec_  = 0.0f;
    dragHeadBlend_      = 0.0f;
    prevPitchVelDegSec_ = 0.0f;
    prevYawVelDegSec_   = 0.0f;
    wasFiringLastFrame_ = false;
    allowHeadThisBurst_ = true;
}

float BioAimEngine::GetCurrentHeadshotRatio() const {
    if (totalEngagements_ == 0) return 0.0f;
    return static_cast<float>(headEngagements_) / static_cast<float>(totalEngagements_);
}

void BioAimEngine::RecordEngagement(bool targetedHead) {
    ++totalEngagements_;
    if (targetedHead) {
        ++headEngagements_;
    }
    if (totalEngagements_ > 80) {
        totalEngagements_ /= 2;
        headEngagements_  /= 2;
    }
}

const TargetSnapshot* BioAimEngine::SelectBestTarget(
    const FrameContext& ctx,
    const std::vector<TargetSnapshot>& candidates,
    float activeFovDeg,
    float effectiveRange) {

    const Vec3 aimFwd = ctx.userDesiredRot.Forward().Normalized();
    const TargetSnapshot* best = nullptr;
    float bestScore = std::numeric_limits<float>::max();

    for (const auto& t : candidates) {
        if (t.id == 0 || t.isDead || t.isTeammate || t.curHp <= 0) {
            continue;
        }
        if (cfg_.ignoreKnocked && t.isKnocked) {
            continue;
        }
        if (cfg_.requireLineOfSight && !t.isVisible) {
            continue;
        }

        const Vec3 toTarget = t.chestPos - ctx.cameraEyePos;
        const float dist = toTarget.Length();
        if (dist < 0.8f || dist > effectiveRange) {
            continue;
        }

        const Vec3 dir = toTarget / dist;
        const float cosAngle = std::clamp(aimFwd.Dot(dir), -1.0f, 1.0f);
        const float angleDeg = std::acos(cosAngle) * kRad2Deg;

        const float fovLimit = (t.id == lockedTargetId_) ? (activeFovDeg * 1.15f) : activeFovDeg;
        if (angleDeg > fovLimit) {
            continue;
        }

        float score = angleDeg + (dist * 0.035f);
        if (t.id == lockedTargetId_) {
            score *= 0.82f;
        }

        if (score < bestScore) {
            bestScore = score;
            best = &t;
        }
    }

    return best;
}

Vec3 BioAimEngine::ComputeAdaptiveAimPoint(
    const TargetSnapshot& target,
    const FrameContext& ctx,
    float userPitchDeltaDeg,
    float& outHeadBlend) {

    const float dt = std::clamp(ctx.deltaTimeSec, 0.004f, 0.05f);

    if (cfg_.enableDragUpHeadshot && ctx.isFiring) {
        const float maxAllowedBlend = (cfg_.enableHeadshotRatioGuard && !allowHeadThisBurst_)
            ? 0.38f
            : 1.0f;

        if (userPitchDeltaDeg >= cfg_.dragUpTriggerPitchDeg) {
            dragHeadBlend_ = std::min(maxAllowedBlend, dragHeadBlend_ + cfg_.dragUpHeadRideSpeed * dt);
        } else {
            dragHeadBlend_ = std::max(0.0f, dragHeadBlend_ - cfg_.dragUpDecaySpeed * dt);
        }
    } else if (ctx.isSighting && allowHeadThisBurst_) {
        const float scopedTarget = cfg_.enableHeadshotRatioGuard ? 0.55f : 0.80f;
        dragHeadBlend_ += (scopedTarget - dragHeadBlend_) * std::min(1.0f, 4.0f * dt);
    } else {
        dragHeadBlend_ = std::max(0.0f, dragHeadBlend_ - cfg_.dragUpDecaySpeed * dt);
    }

    outHeadBlend = std::clamp(dragHeadBlend_, 0.0f, 1.0f);

    const Vec3 neckPos = Vec3::Lerp(target.chestPos, target.headPos, 0.62f);
    Vec3 aimPoint;
    if (outHeadBlend <= 0.5f) {
        aimPoint = Vec3::Lerp(target.chestPos, neckPos, outHeadBlend * 2.0f);
    } else {
        aimPoint = Vec3::Lerp(neckPos, target.headPos, (outHeadBlend - 0.5f) * 2.0f);
    }

    const uint32_t hash = static_cast<uint32_t>((target.id ^ (target.id >> 17)) * 2654435761u);
    const float lateralOffset = (static_cast<float>(hash & 0xFFu) / 255.0f - 0.5f) * 0.045f;
    const float verticalOffset = (static_cast<float>((hash >> 8) & 0xFFu) / 255.0f - 0.5f) * 0.03f;
    aimPoint.x += lateralOffset;
    aimPoint.y += verticalOffset;

    if (cfg_.enableVelocityLead && cfg_.bulletSpeedMetersPerSec > 1.0f) {
        const float dist = (aimPoint - ctx.cameraEyePos).Length();
        const float leadTime = std::clamp(dist / cfg_.bulletSpeedMetersPerSec, 0.0f, cfg_.maxLeadTimeSec);
        aimPoint = aimPoint + target.velocity * leadTime;
    }

    return aimPoint;
}

AssistOutput BioAimEngine::Evaluate(
    const FrameContext& ctx,
    const std::vector<TargetSnapshot>& candidates) {

    AssistOutput out;
    out.finalRotation = ctx.nativeDidAssist ? ctx.nativeAssistedRot : ctx.userDesiredRot;
    out.assisted      = ctx.nativeDidAssist;

    const float dt = std::clamp(ctx.deltaTimeSec, 0.004f, 0.05f);
    ++frameCounter_;

    if (!cfg_.enabled) {
        ResetState();
        return out;
    }

    if (ctx.isFiring && !wasFiringLastFrame_) {
        if (cfg_.enableHeadshotRatioGuard) {
            const float currentRatio = GetCurrentHeadshotRatio();
            if (totalEngagements_ < 3) {
                allowHeadThisBurst_ = true;
            } else {
                allowHeadThisBurst_ = (currentRatio < cfg_.maxHeadshotRatio);
            }
            RecordEngagement(allowHeadThisBurst_);
        } else {
            allowHeadThisBurst_ = true;
        }
    }
    wasFiringLastFrame_ = ctx.isFiring;

    if (cfg_.onlyWhenFiringOrScoping && !ctx.isFiring && !ctx.isSighting) {
        lockedTargetId_     = 0;
        lockDurationSec_    = 0.0f;
        dragHeadBlend_      = std::max(0.0f, dragHeadBlend_ - cfg_.dragUpDecaySpeed * dt);
        prevPitchVelDegSec_ *= 0.7f;
        prevYawVelDegSec_   *= 0.7f;
        return out;
    }

    float curPitch = 0.0f, curYaw = 0.0f;
    float desPitch = 0.0f, desYaw = 0.0f;
    Quat::ToPitchYawDeg(ctx.currentAimRot, curPitch, curYaw);
    Quat::ToPitchYawDeg(ctx.userDesiredRot, desPitch, desYaw);

    const float userPitchDelta = desPitch - curPitch;
    const float userYawDelta   = WrapAngleDeg(desYaw - curYaw);
    const float userInputMag   = std::hypot(userPitchDelta, userYawDelta);

    if (cfg_.requireActiveThumbDrag && userInputMag < 0.04f && !ctx.isFiring) {
        return out;
    }

    if (switchCooldownSec_ > 0.0f) {
        switchCooldownSec_ = std::max(0.0f, switchCooldownSec_ - dt);
        return out;
    }

    const float activeFov      = ctx.isSighting ? cfg_.fovScopedDeg : cfg_.fovHipfireDeg;
    const float effectiveRange = std::min(cfg_.maxRangeMeters,
                                          ctx.weaponMaxRange > 5.0f ? ctx.weaponMaxRange : cfg_.maxRangeMeters);

    const TargetSnapshot* target = SelectBestTarget(ctx, candidates, activeFov, effectiveRange);
    if (!target) {
        if (lockedTargetId_ != 0) {
            lockedTargetId_    = 0;
            lockDurationSec_   = 0.0f;
            switchCooldownSec_ = cfg_.targetSwitchCooldownSec;
        }
        prevPitchVelDegSec_ *= 0.75f;
        prevYawVelDegSec_   *= 0.75f;
        return out;
    }

    if (target->id != lockedTargetId_) {
        if (lockedTargetId_ != 0) {
            lockedTargetId_    = target->id;
            lockDurationSec_   = 0.0f;
            dragHeadBlend_     = 0.0f;
            switchCooldownSec_ = cfg_.targetSwitchCooldownSec;
            return out;
        }
        lockedTargetId_  = target->id;
        lockDurationSec_ = 0.0f;
    } else {
        lockDurationSec_ += dt;
    }

    float lockFade = 1.0f;
    if (cfg_.maxContinuousLockSec > 0.1f && lockDurationSec_ > cfg_.maxContinuousLockSec * 0.75f) {
        lockFade = 1.0f - SmoothStep(cfg_.maxContinuousLockSec * 0.75f,
                                     cfg_.maxContinuousLockSec,
                                     lockDurationSec_);
        if (lockFade <= 0.01f) {
            return out;
        }
    }

    float headBlend = 0.0f;
    const Vec3 aimPoint = ComputeAdaptiveAimPoint(*target, ctx, userPitchDelta, headBlend);
    const Quat targetRot = Quat::LookRotation((aimPoint - ctx.cameraEyePos).Normalized());

    float tgtPitch = 0.0f, tgtYaw = 0.0f;
    Quat::ToPitchYawDeg(targetRot, tgtPitch, tgtYaw);

    float errPitch = tgtPitch - desPitch;
    float errYaw   = WrapAngleDeg(tgtYaw - desYaw);
    float errMag   = std::hypot(errPitch, errYaw);

    if (errMag <= cfg_.microDeadzoneDeg) {
        out.lockedTarget = target->id;
        out.headBlend    = headBlend;
        return out;
    }

    const float edgeEase = 1.0f - SmoothStep(activeFov * 0.70f, activeFov * 1.15f, errMag);
    const float coreEase = SmoothStep(cfg_.microDeadzoneDeg, cfg_.microDeadzoneDeg + 1.4f, errMag);
    const float response = cfg_.assistStrength * edgeEase * coreEase * lockFade;

    float desiredPitchVel = (errPitch * cfg_.springStiffness * response);
    float desiredYawVel   = (errYaw   * cfg_.springStiffness * response);

    const float maxDeltaVel = cfg_.maxAngularAccelDegSec2 * dt;
    float dPitchVel = std::clamp(desiredPitchVel - prevPitchVelDegSec_, -maxDeltaVel, maxDeltaVel);
    float dYawVel   = std::clamp(desiredYawVel   - prevYawVelDegSec_,   -maxDeltaVel, maxDeltaVel);

    float pitchVel = prevPitchVelDegSec_ + dPitchVel;
    float yawVel   = prevYawVelDegSec_   + dYawVel;

    const float maxVel = ctx.isSighting ? cfg_.maxAngularVelScopeDegSec : cfg_.maxAngularVelHipDegSec;
    const float speed  = std::hypot(pitchVel, yawVel);
    if (speed > maxVel) {
        const float scale = maxVel / speed;
        pitchVel *= scale;
        yawVel   *= scale;
    }

    prevPitchVelDegSec_ = pitchVel;
    prevYawVelDegSec_   = yawVel;

    float stepPitch = pitchVel * dt;
    float stepYaw   = yawVel   * dt;
    if (std::abs(stepPitch) > std::abs(errPitch)) stepPitch = errPitch;
    if (std::abs(stepYaw)   > std::abs(errYaw))   stepYaw   = errYaw;

    float tremorP = 0.0f, tremorY = 0.0f;
    if (cfg_.microTremorAmpDeg > 0.0f) {
        ComputeHumanMicroTremor(ctx.timeSec,
                                static_cast<uint32_t>(target->id & 0xFFFFFFFFu),
                                cfg_.microTremorAmpDeg,
                                tremorP, tremorY);
    }

    const float finalPitch = std::clamp(desPitch + stepPitch + tremorP, -85.0f, 85.0f);
    const float finalYaw   = WrapAngleDeg(desYaw + stepYaw + tremorY);

    out.finalRotation = Quat::FromPitchYawDeg(finalPitch, finalYaw);
    out.assisted      = true;
    out.lockedTarget  = target->id;
    out.headBlend     = headBlend;
    out.appliedDegSec = std::hypot(stepPitch, stepYaw) / dt;
    return out;
}

} // namespace bioaim
