#ifndef DUALSENSE_MOTION_H
#define DUALSENSE_MOTION_H

#include <algorithm>
#include <cmath>
#include <cstdint>

#include "JoyConDecoder.h"

// Joy-Con motion in the form of the DualSense input report.
//
// Joy-Con body frame: +X out of the right edge, +Y out of the top (shoulder
// button end), +Z out of the face. DualSense frame: +X to the right, +Y up out
// of the face, +Z towards the player. Both are right-handed and both
// accelerometers read +1 G along the axis that points up at rest, so one
// rotation maps gyro and accelerometer alike.
//
// The scales have to agree with the calibration report (feature 0x05) in
// VirtualJoyConDriver.cpp; they are also what SDL assumes without one.
constexpr float kDualSenseGyroCountsPerDegree = 16.0f;
constexpr float kDualSenseAccelCountsPerG = 8192.0f;

struct DualSenseMotion {
    int16_t gyro[3];
    int16_t accel[3];
};

inline int16_t DualSenseMotionCount(float value) {
    return static_cast<int16_t>(std::lround(std::clamp(value, -32768.0f, 32767.0f)));
}

inline DualSenseMotion ToDualSenseMotion(const MotionData &m) {
    const float g = kDualSenseGyroCountsPerDegree, a = kDualSenseAccelCountsPerG;
    return {
        { DualSenseMotionCount(m.gyroX * g), DualSenseMotionCount(m.gyroZ * g), DualSenseMotionCount(-m.gyroY * g) },
        { DualSenseMotionCount(m.accelX * a), DualSenseMotionCount(m.accelZ * a), DualSenseMotionCount(-m.accelY * a) }
    };
}

// The DualSense has one motion sensor, a pair of Joy-Cons has two. The right
// one stands for both, as in the pair of the Switch, unless the gyro source is
// set to Left or only the left one is sending.
inline JoyConSide ChooseDualSenseMotionSide(bool prefersLeft, bool leftUsable, bool rightUsable) {
    if (prefersLeft) {
        return leftUsable || !rightUsable ? JoyConSide::Left : JoyConSide::Right;
    }
    return rightUsable || !leftUsable ? JoyConSide::Right : JoyConSide::Left;
}

// Lets motion through only while the Joy-Con moves. A Joy-Con that lies on a
// table would otherwise send input 66 times a second for as long as it is
// connected. Changes count, not values, so an offset of the gyro does not.
class MotionGate {
public:
    enum Result { kSkip, kSend, kSendAtRest };   // at rest: the last one, without rotation

    Result update(const MotionData &m, double now) {
        const bool moved = !hasReference_
            || Distance(m.gyroX - reference_.gyroX, m.gyroY - reference_.gyroY, m.gyroZ - reference_.gyroZ) > kGyroChange
            || Distance(m.accelX - reference_.accelX, m.accelY - reference_.accelY, m.accelZ - reference_.accelZ) > kAccelChange;
        if (moved) {
            reference_ = m;
            hasReference_ = true;
            lastMove_ = now;
            open_ = true;
            return kSend;
        }
        if (!open_) return kSkip;
        if (now - lastMove_ < kHoldSeconds) return kSend;
        open_ = false;
        return kSendAtRest;
    }

private:
    static constexpr float kGyroChange = 3.0f;     // deg/s
    static constexpr float kAccelChange = 0.03f;   // G
    static constexpr double kHoldSeconds = 3.0;

    static float Distance(float x, float y, float z) { return std::sqrt(x * x + y * y + z * z); }

    MotionData reference_ = {0, 0, 0, 0, 0, 0};
    bool hasReference_ = false;
    bool open_ = false;
    double lastMove_ = 0;
};

#endif // DUALSENSE_MOTION_H
