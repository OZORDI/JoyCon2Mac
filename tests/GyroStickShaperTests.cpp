// Checks the gyro-to-right-stick shaping: no output from noise, no jump at the
// activation threshold, jitter damped at slow rates, no lag at fast rates.

#include "GyroStickShaper.h"

#include <cmath>
#include <iostream>
#include <string>

namespace {

int failures = 0;

void Expect(bool condition, const std::string &message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

double Magnitude(GyroStickShaper &shaper, double x, double y, int repeats = 1) {
    GyroStickSettings settings;
    double outX = 0, outY = 0;
    for (int i = 0; i < repeats; ++i) shaper.process(x, y, settings, outX, outY);
    return std::hypot(outX, outY);
}

void TestNoiseGivesNoOutput() {
    GyroStickShaper shaper;
    Expect(Magnitude(shaper, 0.5, 0.3, 20) == 0.0, "rates under the activation rate stay at zero");
}

void TestNoJumpAtActivation() {
    // Just past the activation rate the output must be tiny, not the 12% floor.
    GyroStickShaper shaper;
    const double justPast = GyroStickShaper::kActivationRate + 0.05;
    const double out = Magnitude(shaper, justPast, 0, GyroStickShaper::kHistory);
    Expect(out > 0.0 && out < 0.02, "output fades in just past activation (got " + std::to_string(out) + ")");

    GyroStickShaper ramped;
    const double pastRamp = GyroStickShaper::kActivationRate + GyroStickShaper::kRampWidth + 0.1;
    const double full = Magnitude(ramped, pastRamp, 0, GyroStickShaper::kHistory);
    Expect(full >= 0.12, "full minimum output once past the ramp (got " + std::to_string(full) + ")");
}

void TestSlowJitterIsDamped() {
    // Alternating +/- 3 deg/s noise (below the smoothing tier) averages away.
    GyroStickShaper shaper;
    GyroStickSettings settings;
    double outX = 0, outY = 0, worst = 0;
    for (int i = 0; i < 40; ++i) {
        shaper.process(i % 2 ? 3.0 : -3.0, 0, settings, outX, outY);
        if (i >= GyroStickShaper::kHistory) worst = std::max(worst, std::abs(outX));
    }
    Expect(worst == 0.0, "slow alternating jitter is averaged out (worst " + std::to_string(worst) + ")");
}

void TestFastTurnHasNoLag() {
    // A sudden fast turn after rest reaches its full value on the first packet.
    GyroStickShaper shaper;
    Magnitude(shaper, 0, 0, GyroStickShaper::kHistory);
    const double out = Magnitude(shaper, 180.0, 0);
    Expect(std::abs(out - 1.0) < 1e-9, "fast turn maps straight to full deflection (got " + std::to_string(out) + ")");
}

void TestDirectionPreserved() {
    GyroStickShaper shaper;
    GyroStickSettings settings;
    double outX = 0, outY = 0;
    shaper.process(-60.0, 30.0, settings, outX, outY);
    Expect(outX < 0 && outY > 0 && std::abs(outX / outY + 2.0) < 1e-6, "direction follows the rate vector");
}

void TestResetClearsHistory() {
    GyroStickShaper shaper;
    Magnitude(shaper, 3.0, 0, GyroStickShaper::kHistory);
    shaper.reset();
    Expect(Magnitude(shaper, 0, 0) == 0.0, "reset forgets earlier motion");
}

// --- Tilt mode ---------------------------------------------------------------

double TiltStep(GyroTiltStick &stick, double x, double y, double seconds, double &outX, double &outY) {
    GyroTiltSettings settings;   // 20 deg full tilt
    const double dt = 1.0 / 62.0;
    for (double t = 0; t < seconds - 1e-9; t += dt) stick.process(x, y, dt, settings, outX, outY);
    return std::hypot(outX, outY);
}

void TestTiltHoldsAfterTurningStops() {
    GyroTiltStick stick;
    double x = 0, y = 0;
    TiltStep(stick, 20.0, 0, 0.5, x, y);                // turn right 10 deg
    const double moving = x;
    const double held = TiltStep(stick, 0, 0, 2.0, x, y);  // then hold still for 2 s
    Expect(moving > 0.4 && std::abs(held - moving) < 1e-9,
           "stick stays deflected while the tilt is held (moving " + std::to_string(moving)
           + ", held " + std::to_string(held) + ")");
}

void TestTiltBackCenters() {
    GyroTiltStick stick;
    double x = 0, y = 0;
    TiltStep(stick, 20.0, 10.0, 0.5, x, y);
    const double back = TiltStep(stick, -20.0, -10.0, 0.5, x, y);
    Expect(back == 0.0, "tilting back to the start centres the stick");
}

void TestTiltClampsSoReturnIsImmediate() {
    GyroTiltStick stick;
    double x = 0, y = 0;
    TiltStep(stick, 100.0, 0, 1.0, x, y);               // 100 deg: far past full tilt
    Expect(std::abs(x - 1.0) < 1e-9, "past full tilt gives a full stick");
    TiltStep(stick, -100.0, 0, 0.1, x, y);              // back 10 deg
    Expect(x < 0.6, "coming back from over-tilt responds at once (got " + std::to_string(x) + ")");
}

void TestTiltDeadzoneAbsorbsTremor() {
    GyroTiltStick stick;
    GyroTiltSettings settings;
    double x = 0, y = 0, worst = 0;
    for (int i = 0; i < 120; ++i) {                     // +/-15 deg/s tremor at 8 Hz
        stick.process(std::sin(i * 0.8) * 15.0, 0, 1.0 / 62.0, settings, x, y);
        worst = std::max(worst, std::hypot(x, y));
    }
    Expect(worst == 0.0, "hand tremor at centre gives no output (worst " + std::to_string(worst) + ")");
}

void TestTiltResetRecenters() {
    GyroTiltStick stick;
    double x = 0, y = 0;
    TiltStep(stick, 20.0, 0, 0.5, x, y);
    stick.reset();
    Expect(TiltStep(stick, 0, 0, 0.1, x, y) == 0.0, "reset makes the current orientation centre");
}

}  // namespace

int main() {
    TestNoiseGivesNoOutput();
    TestNoJumpAtActivation();
    TestSlowJitterIsDamped();
    TestFastTurnHasNoLag();
    TestDirectionPreserved();
    TestResetClearsHistory();
    TestTiltHoldsAfterTurningStops();
    TestTiltBackCenters();
    TestTiltClampsSoReturnIsImmediate();
    TestTiltDeadzoneAbsorbsTremor();
    TestTiltResetRecenters();
    if (failures == 0) std::cout << "GyroStickShaper tests passed\n";
    return failures == 0 ? 0 : 1;
}
