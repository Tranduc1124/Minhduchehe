#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace bioaim {

constexpr float kPi      = 3.14159265358979323846f;
constexpr float kDeg2Rad = kPi / 180.0f;
constexpr float kRad2Deg = 180.0f / kPi;

struct Vec3 {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;

    Vec3() = default;
    Vec3(float ix, float iy, float iz) : x(ix), y(iy), z(iz) {}

    Vec3 operator+(const Vec3& o) const { return {x + o.x, y + o.y, z + o.z}; }
    Vec3 operator-(const Vec3& o) const { return {x - o.x, y - o.y, z - o.z}; }
    Vec3 operator*(float s) const { return {x * s, y * s, z * s}; }
    Vec3 operator/(float s) const { return {x / s, y / s, z / s}; }

    float Dot(const Vec3& o) const { return x * o.x + y * o.y + z * o.z; }
    Vec3 Cross(const Vec3& o) const {
        return {y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x};
    }
    float LengthSq() const { return x * x + y * y + z * z; }
    float Length() const { return std::sqrt(LengthSq()); }
    Vec3 Normalized() const {
        float len = Length();
        if (len < 1e-6f) return {0.0f, 0.0f, 1.0f};
        return *this / len;
    }
    static Vec3 Lerp(const Vec3& a, const Vec3& b, float t) {
        t = std::clamp(t, 0.0f, 1.0f);
        return a + (b - a) * t;
    }
};

struct Quat {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float w = 1.0f;

    Quat() = default;
    Quat(float ix, float iy, float iz, float iw) : x(ix), y(iy), z(iz), w(iw) {}

    static Quat Identity() { return {0.0f, 0.0f, 0.0f, 1.0f}; }

    float Dot(const Quat& o) const { return x * o.x + y * o.y + z * o.z + w * o.w; }

    Quat Normalized() const {
        float len = std::sqrt(x * x + y * y + z * z + w * w);
        if (len < 1e-6f) return Identity();
        float inv = 1.0f / len;
        return {x * inv, y * inv, z * inv, w * inv};
    }

    Vec3 Forward() const {
        return {
            2.0f * (x * z + w * y),
            2.0f * (y * z - w * x),
            1.0f - 2.0f * (x * x + y * y)
        };
    }

    static Quat LookRotation(const Vec3& forward, const Vec3& up = {0.0f, 1.0f, 0.0f}) {
        Vec3 zAxis = forward.Normalized();
        Vec3 xAxis = up.Cross(zAxis);
        if (xAxis.LengthSq() < 1e-6f) {
            xAxis = Vec3{1.0f, 0.0f, 0.0f};
        } else {
            xAxis = xAxis.Normalized();
        }
        Vec3 yAxis = zAxis.Cross(xAxis);

        float m00 = xAxis.x, m01 = yAxis.x, m02 = zAxis.x;
        float m10 = xAxis.y, m11 = yAxis.y, m12 = zAxis.y;
        float m20 = xAxis.z, m21 = yAxis.z, m22 = zAxis.z;

        float trace = m00 + m11 + m22;
        Quat q;
        if (trace > 0.0f) {
            float s = std::sqrt(trace + 1.0f) * 2.0f;
            q.w = 0.25f * s;
            q.x = (m21 - m12) / s;
            q.y = (m02 - m20) / s;
            q.z = (m10 - m01) / s;
        } else if (m00 > m11 && m00 > m22) {
            float s = std::sqrt(1.0f + m00 - m11 - m22) * 2.0f;
            q.w = (m21 - m12) / s;
            q.x = 0.25f * s;
            q.y = (m01 + m10) / s;
            q.z = (m02 + m20) / s;
        } else if (m11 > m22) {
            float s = std::sqrt(1.0f + m11 - m00 - m22) * 2.0f;
            q.w = (m02 - m20) / s;
            q.x = (m01 + m10) / s;
            q.y = 0.25f * s;
            q.z = (m12 + m21) / s;
        } else {
            float s = std::sqrt(1.0f + m22 - m00 - m11) * 2.0f;
            q.w = (m10 - m01) / s;
            q.x = (m02 + m20) / s;
            q.y = (m12 + m21) / s;
            q.z = 0.25f * s;
        }
        return q.Normalized();
    }

    static float AngleDeg(const Quat& a, const Quat& b) {
        float d = std::min(std::abs(a.Normalized().Dot(b.Normalized())), 1.0f);
        return 2.0f * std::acos(d) * kRad2Deg;
    }

    static Quat Slerp(const Quat& a, const Quat& b, float t) {
        t = std::clamp(t, 0.0f, 1.0f);
        Quat q1 = a.Normalized();
        Quat q2 = b.Normalized();
        float dot = q1.Dot(q2);
        if (dot < 0.0f) {
            q2 = {-q2.x, -q2.y, -q2.z, -q2.w};
            dot = -dot;
        }
        if (dot > 0.9995f) {
            Quat res{
                q1.x + t * (q2.x - q1.x),
                q1.y + t * (q2.y - q1.y),
                q1.z + t * (q2.z - q1.z),
                q1.w + t * (q2.w - q1.w)
            };
            return res.Normalized();
        }
        float theta0 = std::acos(std::clamp(dot, -1.0f, 1.0f));
        float theta  = theta0 * t;
        float sin0   = std::sin(theta0);
        float s1     = std::cos(theta) - dot * std::sin(theta) / sin0;
        float s2     = std::sin(theta) / sin0;
        return Quat{
            s1 * q1.x + s2 * q2.x,
            s1 * q1.y + s2 * q2.y,
            s1 * q1.z + s2 * q2.z,
            s1 * q1.w + s2 * q2.w
        }.Normalized();
    }

    static void ToPitchYawDeg(const Quat& q, float& pitchDeg, float& yawDeg) {
        Vec3 fwd = q.Forward().Normalized();
        pitchDeg = std::asin(std::clamp(fwd.y, -1.0f, 1.0f)) * kRad2Deg;
        yawDeg   = std::atan2(fwd.x, fwd.z) * kRad2Deg;
    }

    static Quat FromPitchYawDeg(float pitchDeg, float yawDeg) {
        pitchDeg = std::clamp(pitchDeg, -85.0f, 85.0f);
        float pr = pitchDeg * kDeg2Rad;
        float yr = yawDeg * kDeg2Rad;
        float cp = std::cos(pr);
        Vec3 fwd{std::sin(yr) * cp, std::sin(pr), std::cos(yr) * cp};
        return LookRotation(fwd);
    }
};

inline float WrapAngleDeg(float deg) {
    while (deg > 180.0f)  deg -= 360.0f;
    while (deg < -180.0f) deg += 360.0f;
    return deg;
}

inline float SmoothStep(float edge0, float edge1, float x) {
    if (edge1 <= edge0) return x >= edge1 ? 1.0f : 0.0f;
    float t = std::clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

inline void ComputeHumanMicroTremor(float timeSec, uint32_t seed, float ampDeg, float& dPitch, float& dYaw) {
    float p1 = static_cast<float>(seed & 0xFFu) * 0.02454f;
    float p2 = static_cast<float>((seed >> 8) & 0xFFu) * 0.02454f;
    dPitch = ampDeg * (0.65f * std::sin(timeSec * 5.7f + p1) + 0.35f * std::sin(timeSec * 13.1f + p2));
    dYaw   = ampDeg * (0.65f * std::cos(timeSec * 4.9f + p2) + 0.35f * std::sin(timeSec * 11.3f + p1));
}

} // namespace bioaim
