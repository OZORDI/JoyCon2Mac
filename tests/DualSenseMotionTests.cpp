#include "DualSenseMotion.h"

#include <cstdio>
#include <cstdlib>

static void Expect(bool ok, const char *what) {
    if (!ok) {
        std::fprintf(stderr, "FAILED: %s\n", what);
        std::exit(1);
    }
}

static bool Is(const int16_t (&v)[3], int x, int y, int z) { return v[0] == x && v[1] == y && v[2] == z; }

int main() {
    // Lying flat, face up: SDL and GameController expect +1 G on Y.
    Expect(Is(ToDualSenseMotion({0, 0, 0, 0, 0, 1}).accel, 0, 8192, 0), "flat: up is +Y");
    // Standing on its bottom edge, the top points up: away from the player is -Z.
    Expect(Is(ToDualSenseMotion({0, 0, 0, 0, 1, 0}).accel, 0, 0, -8192), "upright: up is -Z");
    Expect(Is(ToDualSenseMotion({0, 0, 0, 1, 0, 0}).accel, 8192, 0, 0), "on its left edge: up is +X");
    Expect(Is(ToDualSenseMotion({100, 0, 0, 0, 0, 0}).gyro, 1600, 0, 0), "top edge up is +pitch");
    Expect(Is(ToDualSenseMotion({0, 0, 100, 0, 0, 0}).gyro, 0, 1600, 0), "turn to the left is +yaw");
    Expect(Is(ToDualSenseMotion({0, 100, 0, 0, 0, 0}).gyro, 0, 0, -1600), "right edge down is -roll");
    Expect(ToDualSenseMotion({3000, 0, 0, 0, 0, 0}).gyro[0] == 32767, "clamped");

    const JoyConSide L = JoyConSide::Left, R = JoyConSide::Right;
    Expect(ChooseDualSenseMotionSide(false, true, true) == R, "right stands for the pair");
    Expect(ChooseDualSenseMotionSide(false, true, false) == L, "left alone");
    Expect(ChooseDualSenseMotionSide(true, true, true) == L, "source left");
    Expect(ChooseDualSenseMotionSide(true, false, true) == R, "source left, right alone");

    // On a table with a gyro offset: open for a moment, one report at rest, then nothing.
    MotionGate gate;
    int sent = 0, atRest = 0;
    double t = 0;
    for (; t < 60; t += 0.015) {
        const float noise = (static_cast<int>(t / 0.015) % 2) ? 0.5f : -0.5f;
        const MotionGate::Result r = gate.update({4 + noise, 2, -3, 0, 0, 1 + noise * 0.01f}, t);
        sent += r == MotionGate::kSend;
        atRest += r == MotionGate::kSendAtRest;
    }
    Expect(sent > 150 && sent < 250 && atRest == 1, "quiet on a table");
    Expect(gate.update({60, 2, -3, 0, 0, 1}, t) == MotionGate::kSend, "the first movement goes through at once");
    std::puts("DualSense motion tests passed");
    return 0;
}
