#ifndef ORIENTATION_TRACKER_H
#define ORIENTATION_TRACKER_H

#include <algorithm>
#include <cmath>

// Tracks one Joy-Con's orientation as a quaternion (body -> world).
//
// Body frame, as the IMU reports it: +X out of the right edge, +Y out of the
// top (shoulder button end), +Z out of the face. World frame: +Z up, heading
// zero wherever the Joy-Con pointed on the first report. Both right-handed, so
// a positive turn about +Z is to the LEFT. At rest the accelerometer reads +1 G
// along whichever body axis points UP.
//
// This lives in the daemon because it needs every report, the controller's own
// clock and the calibrated gyro offset. The GUI only receives a throttled
// subset of reports, and integrating those lost roughly half of the motion.
//
// It must be a quaternion, not three accumulated angles: gyro axes turn with
// the controller, so summing them as pitch/roll/yaw is only right while it
// lies flat. Held upright, a turn went into roll and yaw barely moved.
class OrientationTracker {
public:
    // How quickly gravity pulls the tilt back in line with the accelerometer.
    static constexpr double kGravityTimeConstant = 0.7;   // seconds
    // Trust in the accelerometer fades to nothing this far from 1 G.
    static constexpr double kGravityTolerance = 0.3;      // G
    // Past this gap the rotation in between is unknown: keep the heading and
    // take the tilt from gravity.
    static constexpr double kMaxStepSeconds = 0.25;
    // A Joy-Con is at rest once the accelerometer has been steady and the
    // average turn rate below kRestRate for kRestSeconds. What the gyro still
    // reports then is offset error and noise. The average, because on a desk
    // single reports reach several deg/s; one above kRestPeak ends the rest at
    // once, so the start of a real turn is not lost.
    static constexpr double kRestRate = 1.0;       // deg/s
    static constexpr double kRestPeak = 6.0;       // deg/s
    static constexpr double kRestAccel = 0.02;     // G; a hand wobbles more
    static constexpr double kRestSeconds = 0.5;
    static constexpr double kRestAverageTime = 0.3;   // seconds

    bool valid() const { return valid_; }
    double w() const { return w_; }
    double x() const { return x_; }
    double y() const { return y_; }
    double z() const { return z_; }

    // Gyro in deg/s with the zero-rate offset already removed, accel in G,
    // dt in seconds since the previous report on the controller's clock.
    void update(double gx, double gy, double gz,
                double ax, double ay, double az, double dt) {
        const double accel = std::sqrt(ax * ax + ay * ay + az * az);
        if (!valid_) {
            if (accel < 0.5) return;   // no IMU data yet
            w_ = 1;
            x_ = y_ = z_ = 0;
            valid_ = true;
            levelTowards(ax / accel, ay / accel, az / accel, 1.0);
        } else if (dt > 0) {
            // At rest the rates are left out, so the heading cannot drift. The
            // tilt still follows gravity below, which never turns the heading.
            const bool resting = updateRest(gx, gy, gz, ax, ay, az, dt);
            if (dt <= kMaxStepSeconds && !resting) {
                // Average of the rates at both ends of the step; at 30 ms per
                // report a single end is noticeably off during fast turns.
                // The cross product accounts for the rotation axis itself
                // turning during the step (coning), which otherwise adds up to
                // heading error when the Joy-Con is waved in circles.
                const double c = dt * M_PI / 180.0 / 12.0;
                integrate((gx + lastX_) * 0.5 + (lastY_ * gz - lastZ_ * gy) * c,
                          (gy + lastY_) * 0.5 + (lastZ_ * gx - lastX_ * gz) * c,
                          (gz + lastZ_) * 0.5 + (lastX_ * gy - lastY_ * gx) * c, dt);
            }
            const double trust = 1.0 - std::fabs(accel - 1.0) / kGravityTolerance;
            if (trust > 0) {
                levelTowards(ax / accel, ay / accel, az / accel,
                             trust * (1.0 - std::exp(-dt / kGravityTimeConstant)));
            }
        }
        lastX_ = gx;
        lastY_ = gy;
        lastZ_ = gz;
    }

private:
    static double length(double x, double y, double z) { return std::sqrt(x * x + y * y + z * z); }

    bool updateRest(double gx, double gy, double gz, double ax, double ay, double az, double dt) {
        if (dt > kMaxStepSeconds || length(gx, gy, gz) > kRestPeak
            || length(ax - restAccelX_, ay - restAccelY_, az - restAccelZ_) > kRestAccel) {
            restSeconds_ = 0;
            restAccelX_ = ax;
            restAccelY_ = ay;
            restAccelZ_ = az;
            averageX_ = gx;
            averageY_ = gy;
            averageZ_ = gz;
            return false;
        }
        const double k = 1.0 - std::exp(-dt / kRestAverageTime);
        averageX_ += (gx - averageX_) * k;
        averageY_ += (gy - averageY_) * k;
        averageZ_ += (gz - averageZ_) * k;
        restSeconds_ = length(averageX_, averageY_, averageZ_) < kRestRate ? restSeconds_ + dt : 0;
        return restSeconds_ >= kRestSeconds;
    }

    void integrate(double gx, double gy, double gz, double dt) {
        const double rate = std::sqrt(gx * gx + gy * gy + gz * gz);
        if (rate < 1e-9) return;
        const double half = rate * dt * M_PI / 360.0;
        const double s = std::sin(half) / rate;
        const double bw = std::cos(half), bx = gx * s, by = gy * s, bz = gz * s;
        // Body rates, so the step multiplies on the right.
        set(w_ * bw - x_ * bx - y_ * by - z_ * bz,
            w_ * bx + x_ * bw + y_ * bz - z_ * by,
            w_ * by - x_ * bz + y_ * bw + z_ * bx,
            w_ * bz + x_ * by - y_ * bx + z_ * bw);
    }

    // Rotates by `amount` (0...1) of the way that brings the measured up
    // direction onto world up. The axis is horizontal, so this never turns the
    // heading.
    void levelTowards(double ax, double ay, double az, double amount) {
        // The measured up direction in the world frame.
        const double ux = (1 - 2 * (y_ * y_ + z_ * z_)) * ax + 2 * (x_ * y_ - w_ * z_) * ay
                        + 2 * (x_ * z_ + w_ * y_) * az;
        const double uy = 2 * (x_ * y_ + w_ * z_) * ax + (1 - 2 * (x_ * x_ + z_ * z_)) * ay
                        + 2 * (y_ * z_ - w_ * x_) * az;
        const double uz = 2 * (x_ * z_ - w_ * y_) * ax + 2 * (y_ * z_ + w_ * x_) * ay
                        + (1 - 2 * (x_ * x_ + y_ * y_)) * az;
        const double horizontal = std::hypot(ux, uy);
        const double half = std::atan2(horizontal, uz) * amount * 0.5;
        // u x worldUp = (uy, -ux, 0). Exactly upside down has no unique axis.
        const double axisX = horizontal > 1e-9 ? uy / horizontal : 1.0;
        const double axisY = horizontal > 1e-9 ? -ux / horizontal : 0.0;
        const double cw = std::cos(half), cx = axisX * std::sin(half), cy = axisY * std::sin(half);
        // World-frame correction, so it multiplies on the left.
        set(cw * w_ - cx * x_ - cy * y_,
            cw * x_ + cx * w_ + cy * z_,
            cw * y_ - cx * z_ + cy * w_,
            cw * z_ + cx * y_ - cy * x_);
    }

    void set(double w, double x, double y, double z) {
        const double length = std::sqrt(w * w + x * x + y * y + z * z);
        w_ = w / length;
        x_ = x / length;
        y_ = y / length;
        z_ = z / length;
    }

    bool valid_ = false;
    double w_ = 1, x_ = 0, y_ = 0, z_ = 0;
    double lastX_ = 0, lastY_ = 0, lastZ_ = 0;
    double restSeconds_ = 0;
    double restAccelX_ = 0, restAccelY_ = 0, restAccelZ_ = 0;
    double averageX_ = 0, averageY_ = 0, averageZ_ = 0;
};

#endif // ORIENTATION_TRACKER_H
