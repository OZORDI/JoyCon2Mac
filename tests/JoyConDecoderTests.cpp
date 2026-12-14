#include "JoyConDecoder.h"

#include <cmath>
#include <iostream>
#include <string>
#include <vector>

namespace {

int failures = 0;

void Expect(bool condition, const std::string &message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        ++failures;
    }
}

void ExpectNear(float actual, float expected, float tolerance, const std::string &message) {
    Expect(std::fabs(actual - expected) <= tolerance, message);
}

void TestCommonReportBatteryLayout() {
    std::vector<uint8_t> report(0x3F, 0);

    // Poison the obsolete offsets so this test fails if the old layout returns.
    report[0x1C] = 0xAA;
    report[0x1D] = 0xBB;
    report[0x1E] = 0xCC;

    report[0x1F] = 0xD0;
    report[0x20] = 0x0D;
    report[0x21] = 0x07;
    report[0x22] = 0x39;
    report[0x23] = 0x30;
    report[0x2E] = 0x81;
    report[0x2F] = 0xFF;

    const BatteryData battery = DecodeBattery(report);
    ExpectNear(battery.voltage, 3.536f, 0.0001f, "voltage uses bytes 0x1F..0x20");
    ExpectNear(battery.current, 123.45f, 0.001f, "current uses bytes 0x22..0x23");
    ExpectNear(battery.temperature, 24.0f, 0.001f, "temperature is signed");
    ExpectNear(battery.percentage, 30.11236f, 0.001f, "percentage is estimated from voltage");
    Expect(battery.chargeStatus == 0x07, "charge status uses byte 0x21");
    Expect(battery.voltageValid, "nonzero voltage is valid");
    Expect(battery.currentValid, "nonzero current is valid");
    Expect(battery.temperatureValid, "full report contains temperature");
}

void TestUnavailableCurrentAndPositiveTemperature() {
    std::vector<uint8_t> report(0x30, 0);
    report[0x1F] = 0xD0;
    report[0x20] = 0x0D;
    report[0x2E] = 0xFE;

    const BatteryData battery = DecodeBattery(report);
    Expect(!battery.currentValid, "zero current is reported as unavailable");
    ExpectNear(battery.temperature, 27.0f, 0.001f, "positive temperature sample decodes");
}

void TestBatteryPercentageAnchors() {
    std::vector<uint8_t> report(0x30, 0);

    report[0x1F] = 0xB8;
    report[0x20] = 0x0B;
    ExpectNear(DecodeBattery(report).percentage, 0.0f, 0.001f, "empty voltage maps to zero");

    report[0x1F] = 0x32;
    report[0x20] = 0x0F;
    ExpectNear(DecodeBattery(report).percentage, 50.0f, 0.001f, "rated voltage is midpoint");

    report[0x1F] = 0x62;
    report[0x20] = 0x11;
    ExpectNear(DecodeBattery(report).percentage, 100.0f, 0.001f, "full voltage maps to 100");
}

void TestTruncatedReportIsInvalid() {
    const BatteryData battery = DecodeBattery(std::vector<uint8_t>(0x2F, 0xFF));
    Expect(!battery.voltageValid, "truncated report has no voltage");
    Expect(!battery.currentValid, "truncated report has no current");
    Expect(!battery.temperatureValid, "truncated report has no temperature");
    Expect(battery.percentage < 0.0f, "truncated report has no percentage");
}

std::vector<uint8_t> LeftStickReport(int rawX, int rawY) {
    std::vector<uint8_t> report(0x40, 0);
    report[10] = static_cast<uint8_t>(rawX & 0xFF);
    report[11] = static_cast<uint8_t>(((rawX >> 8) & 0x0F) | ((rawY & 0x0F) << 4));
    report[12] = static_cast<uint8_t>((rawY >> 4) & 0xFF);
    return report;
}

StickData DecodeLeft(int rawX, int rawY) {
    return DecodeJoystick(LeftStickReport(rawX, rawY), JoyConSide::Left, JoyConOrientation::Upright);
}

void CenterLeftStick() {
    for (int i = 0; i < 40; ++i) {
        DecodeLeft(2048, 2048);
    }
}

void TestStickTuningAndRecalibration() {
    SetStickTuning(0.08f, 1.0f);
    CenterLeftStick();

    // 205 raw counts is ~0.10 of travel: outside an 8% deadzone, inside 15%.
    const StickData base = DecodeLeft(2048 + 205, 2048);
    Expect(base.x > 0, "deflection beyond the default deadzone is reported");

    SetStickTuning(0.15f, 1.0f);
    Expect(DecodeLeft(2048 + 205, 2048).x == 0, "a wider deadzone swallows the same deflection");

    SetStickTuning(0.08f, 2.0f);
    const StickData boosted = DecodeLeft(2048 + 205, 2048);
    Expect(boosted.x > base.x, "higher sensitivity responds more to a small deflection");

    // Full travel (~1200 raw counts) reaches full output at any sensitivity.
    SetStickTuning(0.08f, 0.5f);
    Expect(DecodeLeft(2048 + 1250, 2048).x >= 32000, "low sensitivity still reaches full tilt");
    SetStickTuning(0.08f, 2.0f);
    Expect(DecodeLeft(2048 + 1250, 2048).x >= 32000, "high sensitivity reaches full tilt");

    // No jump at the deadzone edge: just past it the output is small.
    SetStickTuning(0.08f, 1.0f);
    const StickData edge = DecodeLeft(2048 + 170, 2048);   // 0.083 of half-range
    Expect(edge.x > 0 && edge.x < 0.03f * 32767, "output starts near zero at the deadzone edge");

    // Round deadzone: a diagonal inside it gives nothing.
    Expect(DecodeLeft(2048 + 110, 2048 + 110).x == 0, "diagonal inside the round deadzone is zero");

    SetStickTuning(0.9f, 100.0f);
    ExpectNear(GetStickDeadzone(), 0.5f, 0.0001f, "deadzone is clamped");
    ExpectNear(GetStickSensitivity(), 3.0f, 0.0001f, "sensitivity is clamped");

    SetStickTuning(0.08f, 1.0f);
    ResetStickCalibration();
    Expect(DecodeLeft(2048 + 600, 2048).x == 0, "no output until the stick is recentred");
    CenterLeftStick();
    Expect(DecodeLeft(2048 + 600, 2048).x > 0, "output resumes after recentring");
}

void TestGyroScale() {
    // 16384 counts is half of the +/-2000 deg/s range.
    std::vector<uint8_t> report(0x40, 0);
    report[0x36] = 0x00; report[0x37] = 0x40;   // +16384
    report[0x38] = 0x00; report[0x39] = 0xC0;   // -16384
    report[0x31] = 0x10;                        // accel X = 4096 = 1 G
    const MotionData motion = DecodeMotion(report, JoyConSide::Right);
    ExpectNear(motion.gyroX, 1000.0f, 0.01f, "gyro X uses the +/-2000 deg/s scale");
    ExpectNear(motion.gyroY, -1000.0f, 0.01f, "gyro Y sign and scale");
    ExpectNear(motion.accelX, 1.0f, 1e-6f, "accel 4096 counts = 1 G");
    Expect(std::fabs(kGyroLegacyScaleRatio - 8.138) < 0.001, "legacy ratio is ~8.14");
}

} // namespace

int main() {
    TestCommonReportBatteryLayout();
    TestUnavailableCurrentAndPositiveTemperature();
    TestBatteryPercentageAnchors();
    TestTruncatedReportIsInvalid();
    TestStickTuningAndRecalibration();
    TestGyroScale();

    if (failures != 0) {
        std::cerr << failures << " decoder test(s) failed\n";
        return 1;
    }

    std::cout << "All Joy-Con decoder tests passed\n";
    return 0;
}
