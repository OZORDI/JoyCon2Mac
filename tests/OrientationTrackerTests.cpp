#include "OrientationTracker.h"

#include <cstdlib>
#include <functional>
#include <iostream>

namespace {
struct Quat { double w, x, y, z; };
struct Vec { double x, y, z; };

Quat Mul(Quat a, Quat b) {
    return {a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
            a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w};
}
Quat Conj(Quat q) { return {q.w, -q.x, -q.y, -q.z}; }
Quat Axis(double x, double y, double z, double degrees) {
    const double h = degrees * M_PI / 360.0;
    return {std::cos(h), x * std::sin(h), y * std::sin(h), z * std::sin(h)};
}
Vec Rotate(Quat q, Vec v) {
    const Quat r = Mul(Mul(q, {0, v.x, v.y, v.z}), Conj(q));
    return {r.x, r.y, r.z};
}
// Heading (left positive), then roll (right edge down), then pitch (top up).
Quat Pose(double pitch, double roll, double yaw) {
    return Mul(Axis(0, 0, 1, yaw), Mul(Axis(0, 1, 0, roll), Axis(1, 0, 0, pitch)));
}
double AngleBetween(Quat a, Quat b) {
    const double w = std::fabs(Mul(Conj(a), b).w);
    return 2 * std::acos(std::min(1.0, w)) * 180.0 / M_PI;
}
Quat Of(const OrientationTracker &t) { return {t.w(), t.x(), t.y(), t.z()}; }

// Plays a motion to the tracker as an ideal IMU would report it, one report
// every 30 ms like a Joy-Con 2, and returns the final error in degrees.
double Play(OrientationTracker &tracker, const std::function<Quat(double)> &path, double seconds) {
    const double dt = 0.03, h = 1e-4;
    const int steps = static_cast<int>(std::lround(seconds / dt));
    for (int i = 0; i <= steps; ++i) {
        const double t = i * dt;
        Quat d = Mul(Conj(path(t - h)), path(t + h));
        if (d.w < 0) d = {-d.w, -d.x, -d.y, -d.z};
        const double k = 2.0 / (2 * h) * 180.0 / M_PI;
        const Vec up = Rotate(Conj(path(t)), {0, 0, 1});
        tracker.update(d.x * k, d.y * k, d.z * k, up.x, up.y, up.z, i ? dt : 0);
    }
    return AngleBetween(Of(tracker), path(steps * dt));
}

void Check(bool ok, const char *what, double value) {
    if (ok) return;
    std::cerr << "FAIL: " << what << " (" << value << ")\n";
    std::exit(1);
}

void TestFirstReportTakesTiltFromGravity() {
    const double poses[][2] = {{0, 0}, {80, 0}, {-40, 0}, {100, 0}, {0, 50}, {0, -50}};
    for (const auto &p : poses) {
        OrientationTracker t;
        const double error = Play(t, [&](double) { return Pose(p[0], p[1], 0); }, 0);
        Check(error < 0.01, "initial tilt", error);
    }
}

void TestTurnLeftFlatAndUpright() {
    // The upright case is the one the old per-axis sum got wrong: a 40 degree
    // turn read as 7.
    for (double pitch : {0.0, 80.0}) {
        OrientationTracker t;
        const double error = Play(t, [&](double s) {
            return Pose(pitch, 0, 40 * std::min(1.0, s / 3));
        }, 6);
        Check(error < 1, "turn left", error);
    }
}

void TestTiltingInCirclesDoesNotTurnTheHeading() {
    // The old sum gained 270 degrees of false yaw here.
    OrientationTracker t;
    const double error = Play(t, [](double s) {
        return Pose(45 + 35 * std::cos(2 * M_PI * s), 35 * std::sin(2 * M_PI * s), 0);
    }, 6);
    Check(error < 3, "closed tilt loop", error);
}

void TestWrongTiltRecoversWithoutTurningHeading() {
    OrientationTracker t;
    Play(t, [](double s) { return Pose(0, 0, 30 * std::min(1.0, s)); }, 2);
    // Tilt changed with no gyro (reports lost): gravity must bring it back.
    const double error = Play(t, [](double) { return Pose(60, 0, 30); }, 6);
    Check(error < 1, "tilt recovery", error);
}

void TestLongGapLevelsInsteadOfSpinning() {
    OrientationTracker t;
    t.update(0, 0, 0, 0, 0, 1, 0);
    t.update(0, 0, 500, 0, 0, 1, 5.0);
    const double error = AngleBetween(Of(t), {1, 0, 0, 0});
    Check(error < 0.01, "gap must not integrate", error);
}

// The heading in degrees, left positive.
double Heading(const OrientationTracker &t) {
    const Vec right = Rotate(Of(t), {1, 0, 0});
    return std::atan2(right.y, right.x) * 180.0 / M_PI;
}

void TestHeadingHoldsAtRest() {
    // A minute on the desk with 0.5 deg/s of offset left, 30 degrees without
    // the hold, and the vibration a real desk shows.
    OrientationTracker t;
    for (int i = 0; i < 2000; ++i) t.update(0, i % 2 ? 2 : -2, 0.5, 0, 0, i % 3 ? 1 : 1.005, 0.03);
    Check(std::fabs(Heading(t)) < 0.5, "heading at rest", Heading(t));
}

void TestTurnRightAfterRestCounts() {
    OrientationTracker t;
    const double error = Play(t, [](double s) {
        return Pose(0, 0, 30 * (1 - std::cos(M_PI * std::clamp((s - 5) / 0.5, 0.0, 1.0))));
    }, 6);
    Check(error < 1, "turn after rest", error);
}

void TestSlowTurnIsNotRest() {
    OrientationTracker t;
    const double error = Play(t, [](double s) { return Pose(0, 0, 2 * s); }, 30);
    Check(error < 1, "slow turn", error);
}

void TestTiltFollowsGravityAtRest() {
    OrientationTracker t;
    const double error = Play(t, [](double s) { return Pose(0.8 * s, 0, 0); }, 30);
    Check(error < 1, "slow tilt", error);
}

void TestNoDataStaysInvalid() {
    OrientationTracker t;
    t.update(0, 0, 0, 0, 0, 0, 0.03);
    Check(!t.valid(), "all-zero report must not start tracking", 0);
}
}  // namespace

int main() {
    TestFirstReportTakesTiltFromGravity();
    TestTurnLeftFlatAndUpright();
    TestTiltingInCirclesDoesNotTurnTheHeading();
    TestWrongTiltRecoversWithoutTurningHeading();
    TestLongGapLevelsInsteadOfSpinning();
    TestHeadingHoldsAtRest();
    TestTurnRightAfterRestCounts();
    TestSlowTurnIsNotRest();
    TestTiltFollowsGravityAtRest();
    TestNoDataStaysInvalid();
    std::cout << "OrientationTracker tests passed\n";
    return 0;
}
