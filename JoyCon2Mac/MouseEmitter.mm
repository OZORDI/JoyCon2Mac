#import "MouseEmitter.h"
#import <ApplicationServices/ApplicationServices.h>
#include <algorithm>
#include <cstdlib>
#include <cmath>
#include <cstdint>
#include <ctime>

struct PointerRates;

enum class GyroRateSelectionResult {
    Unavailable,
    NotClockPacket,
    Ready
};

// Structurally a port of the single-Right-JoyCon mouse handler from
// joycon2cpp/testapp/src/testapp.cpp, extended so the left Joy-Con 2 can
// also drive the mouse. joycon2cpp's reference only wires it up for the
// right side, but both Joy-Con 2 halves carry the same optical sensor at
// packet offset 0x10..0x13 and distance flag at 0x17, so the same decode
// logic applies verbatim.
//
// Constants kept byte-for-byte with joycon2cpp:
//   scroll deadzone 4000, scroll cap 40 per packet, 120 units per wheel
//   click, XY side-button threshold 28000, sensitivities 1.0/0.6/0.3.

@interface MouseEmitter ()
// Per-side optical history. When the active side switches (either the user
// changed the picker or auto-detection flipped because the other Joy-Con
// just landed on a surface) we use the captured LAST value for *that* side,
// not the other side's last value. Using the wrong side's last value is
// where the "spazz out" came from — the delta was effectively (thisX -
// otherX) which is a random huge number.
@property (nonatomic, assign) BOOL firstOpticalReadLeft;
@property (nonatomic, assign) BOOL firstOpticalReadRight;
@property (nonatomic, assign) int16_t lastOpticalXLeft;
@property (nonatomic, assign) int16_t lastOpticalYLeft;
@property (nonatomic, assign) int16_t lastOpticalXRight;
@property (nonatomic, assign) int16_t lastOpticalYRight;
@property (nonatomic, assign) float scrollAccumulator;

// Per-side rolling state used by Auto to decide which Joy-Con owns the
// pointer. `lastDistance*` is the latest surface-distance reading; `airFrames*`
// counts consecutive packets where the side is airborne.
//
// Why: without hysteresis Auto ping-pongs every packet when both Joy-Cons
// rest on the same surface (both report distance > 0). The old rule —
// "switch to whatever side just reported distance > 0" — flipped ownership
// every BLE notification, so the cursor moved roughly 30 ns at a time before
// the other side took over. Hysteresis fixes it: only consider switching
// after the currently-active side has been airborne for a few packets, or
// when the other side's distance is *lower* (i.e. closer to the surface).
@property (nonatomic, assign) uint16_t lastDistanceLeft;
@property (nonatomic, assign) uint16_t lastDistanceRight;
@property (nonatomic, assign) BOOL hasDistanceLeft;
@property (nonatomic, assign) BOOL hasDistanceRight;
@property (nonatomic, assign) uint8_t airFramesLeft;
@property (nonatomic, assign) uint8_t airFramesRight;

// Shared click / scroll / side-button state. The mouse pointer is a single
// macOS object; it doesn't matter which Joy-Con clicked. We don't want
// clicks to stick down if you switch sides mid-press, so releasing a side
// releases all sticky state (handled in the Auto-switchover branch).
@property (nonatomic, assign) BOOL leftBtnPressed;
@property (nonatomic, assign) BOOL rightBtnPressed;
@property (nonatomic, assign) BOOL middleBtnPressed;
@property (nonatomic, assign) BOOL mb4Pressed;
@property (nonatomic, assign) BOOL mb5Pressed;
@property (nonatomic, assign) uint8_t hidButtons;

@property (nonatomic, assign) JoyConSide lastActiveSide;

- (void)sendMouseButton:(uint8_t)bit down:(BOOL)down;
- (void)postMouseReportDeltaX:(int)dx deltaY:(int)dy scroll:(int)scroll;
- (void)sendXButton:(int)which;
- (void)releaseAllMouseButtons;
- (BOOL)isSideOnSurface:(JoyConSide)side;
- (JoyConSide)resolvedActiveSide;
- (void)emitGyroPointerForPacketSide:(JoyConSide)side now:(double)now;
- (void)updateGyroRightStickForPacketSide:(JoyConSide)side now:(double)now;
- (GyroRateSelectionResult)selectGyroRatesForPacketSide:(JoyConSide)side
                                                     now:(double)now
                                                   rates:(PointerRates *)rates
                                               deltaTime:(double *)deltaTime;
- (void)updateGyroCalibration:(GyroPointerSample &)sample now:(double)now;
- (void)updateGyroCalibrationState;
- (void)saveGyroCalibrationIfDue:(double)now force:(BOOL)force;
- (void)updateGyroMouseButtons;
- (uint64_t)pressedGyroActivationBindingsAt:(double)now;
- (void)updateGyroOutputActive;
- (void)resetGyroOutputState;
- (void)resetOpticalGesture;
- (void)routeOpticalGestureDeltaX:(int)dx deltaY:(int)dy;
- (void)emitControlArrowUsage:(uint8_t)usage;
@end

static double MonotonicSeconds() {
    struct timespec time = {};
    clock_gettime(CLOCK_MONOTONIC, &time);
    return static_cast<double>(time.tv_sec) + static_cast<double>(time.tv_nsec) / 1000000000.0;
}

// Timing constants, from a raw capture of both controllers (1,942 packets):
// each Joy-Con 2 sends one input report every 30 ms (33 Hz), about 3% of
// reports are missing at the radio (60-90 ms device-side gaps), and host
// delivery is bursty (99th percentile 60 ms late, worst case 290 ms, followed
// by several reports in the same millisecond).
//
// A sample stays usable for kGyroFreshSeconds. The integration step comes
// from the controller's own clock and is capped at kGyroMaxStepSeconds, so a
// late or bunched delivery neither drops motion nor inflates it. These were
// 45.5 ms and 25 ms, tuned for an assumed 15 ms cadence: every normal step
// was clipped from 30 ms to 25 ms (pointer 17% slow) and roughly one report
// in twenty was thrown away as stale, resetting the pointer state.
static const double kGyroFreshSeconds = 0.15;
// How long a held activation button (e.g. ZL) counts as still held without a
// new report from its controller. Host delivery can stall for up to 290 ms
// (see above); with the 150 ms motion window a held button looked released
// during a stall and then pressed again, which flipped Toggle on its own and
// briefly dropped Hold.
static const double kGyroButtonHoldSeconds = 0.35;
static const double kGyroMaxStepSeconds = 0.10;

// Maps a controller's millisecond report timestamp (bytes 0-3 of the input
// report) onto the host's monotonic clock. The offset follows the smallest
// host-minus-device difference seen, i.e. the least-delayed delivery, which
// removes Bluetooth delivery jitter from every time difference below.
// Guarded by the emitter's @synchronized(self).
struct DeviceClock {
    bool valid = false;
    uint32_t lastDeviceMillis = 0;
    double deviceSeconds = 0;   // unwrapped device time
    double offset = 0;          // host seconds - device seconds
};
static DeviceClock g_deviceClockLeft;
static DeviceClock g_deviceClockRight;

static double HostTimeForDeviceMillis(DeviceClock &clock, uint32_t deviceMillis, double hostNow) {
    const int32_t deltaMillis = static_cast<int32_t>(deviceMillis - clock.lastDeviceMillis);
    if (!clock.valid || deltaMillis < 0 || deltaMillis > 5000) {
        // First report, or the controller restarted its clock (reconnect).
        clock.valid = true;
        clock.deviceSeconds = 0;
        clock.offset = hostNow;
    } else {
        clock.deviceSeconds += deltaMillis / 1000.0;
        // Let the offset creep up slowly so crystal drift cannot pin it to a
        // stale minimum, but snap down whenever a report arrives sooner.
        clock.offset = std::min(clock.offset + 0.00002, hostNow - clock.deviceSeconds);
    }
    clock.lastDeviceMillis = deviceMillis;
    return std::min(hostNow, clock.deviceSeconds + clock.offset);
}

static MotionData CanonicalGyroMotion(MotionData motion, JoyConSide side) {
    // Both halves report in the same frame. Measured: with the pair moved
    // together, every accel and gyro axis of the left correlates +0.96 to
    // +1.00 with the same axis of the right. Keep this explicit transform
    // boundary so a future firmware revision can be corrected per-side
    // without touching fusion.
    (void)side;
    return motion;
}

enum class GyroActivationBindingID : uint8_t {
    DpadUp,
    DpadDown,
    DpadLeft,
    DpadRight,
    L,
    ZL,
    Minus,
    LeftStick,
    Capture,
    LeftSL,
    LeftSR,
    A,
    B,
    X,
    Y,
    R,
    ZR,
    Plus,
    RightStick,
    Home,
    Chat,
    RightSL,
    RightSR
};

struct ResolvedGyroActivationBinding {
    JoyConSide side;
    uint32_t mask;
    GyroActivationBindingID id;
    bool valid;
};

static ResolvedGyroActivationBinding ResolveGyroActivationBinding(NSString *binding) {
    if ([binding isEqualToString:@"dpadUp"])
        return {JoyConSide::Left, BTN_LEFT_UP, GyroActivationBindingID::DpadUp, true};
    if ([binding isEqualToString:@"dpadDown"])
        return {JoyConSide::Left, BTN_LEFT_DOWN, GyroActivationBindingID::DpadDown, true};
    if ([binding isEqualToString:@"dpadLeft"])
        return {JoyConSide::Left, BTN_LEFT_LEFT, GyroActivationBindingID::DpadLeft, true};
    if ([binding isEqualToString:@"dpadRight"])
        return {JoyConSide::Left, BTN_LEFT_RIGHT, GyroActivationBindingID::DpadRight, true};
    if ([binding isEqualToString:@"l"])
        return {JoyConSide::Left, BTN_LEFT_L, GyroActivationBindingID::L, true};
    if ([binding isEqualToString:@"zl"])
        return {JoyConSide::Left, BTN_LEFT_ZL, GyroActivationBindingID::ZL, true};
    if ([binding isEqualToString:@"minus"])
        return {JoyConSide::Left, BTN_LEFT_MINUS, GyroActivationBindingID::Minus, true};
    if ([binding isEqualToString:@"leftStick"])
        return {JoyConSide::Left, BTN_LEFT_L3, GyroActivationBindingID::LeftStick, true};
    if ([binding isEqualToString:@"capture"])
        return {JoyConSide::Left, BTN_LEFT_CAPTURE, GyroActivationBindingID::Capture, true};
    if ([binding isEqualToString:@"leftSL"])
        return {JoyConSide::Left, BTN_LEFT_SLL, GyroActivationBindingID::LeftSL, true};
    if ([binding isEqualToString:@"leftSR"])
        return {JoyConSide::Left, BTN_LEFT_SRL, GyroActivationBindingID::LeftSR, true};
    if ([binding isEqualToString:@"a"])
        return {JoyConSide::Right, BTN_RIGHT_A, GyroActivationBindingID::A, true};
    if ([binding isEqualToString:@"b"])
        return {JoyConSide::Right, BTN_RIGHT_B, GyroActivationBindingID::B, true};
    if ([binding isEqualToString:@"x"])
        return {JoyConSide::Right, BTN_RIGHT_X, GyroActivationBindingID::X, true};
    if ([binding isEqualToString:@"y"])
        return {JoyConSide::Right, BTN_RIGHT_Y, GyroActivationBindingID::Y, true};
    if ([binding isEqualToString:@"r"])
        return {JoyConSide::Right, BTN_RIGHT_R, GyroActivationBindingID::R, true};
    if ([binding isEqualToString:@"zr"])
        return {JoyConSide::Right, BTN_RIGHT_ZR, GyroActivationBindingID::ZR, true};
    if ([binding isEqualToString:@"plus"])
        return {JoyConSide::Right, BTN_RIGHT_PLUS, GyroActivationBindingID::Plus, true};
    if ([binding isEqualToString:@"rightStick"])
        return {JoyConSide::Right, BTN_RIGHT_R3, GyroActivationBindingID::RightStick, true};
    if ([binding isEqualToString:@"home"])
        return {JoyConSide::Right, BTN_RIGHT_HOME, GyroActivationBindingID::Home, true};
    if ([binding isEqualToString:@"chat"])
        return {JoyConSide::Right, BTN_RIGHT_CHAT, GyroActivationBindingID::Chat, true};
    if ([binding isEqualToString:@"rightSL"])
        return {JoyConSide::Right, BTN_RIGHT_SLR, GyroActivationBindingID::RightSL, true};
    if ([binding isEqualToString:@"rightSR"])
        return {JoyConSide::Right, BTN_RIGHT_SRR, GyroActivationBindingID::RightSR, true};
    return {JoyConSide::Left, 0, GyroActivationBindingID::DpadUp, false};
}

static uint64_t GyroActivationBindingBit(GyroActivationBindingID id) {
    return uint64_t{1} << static_cast<uint8_t>(id);
}

static NSString *NormalizedGyroActivationBinding(NSString *binding) {
    if ([binding isEqualToString:@"none"]) return @"none";
    return ResolveGyroActivationBinding(binding).valid ? [binding copy] : @"none";
}

static int16_t ClampMouseDelta(int value) {
    return static_cast<int16_t>(std::clamp(value, -32768, 32767));
}

static int8_t ClampMouseWheel(int value) {
    return static_cast<int8_t>(std::clamp(value, -127, 127));
}

static int ExtractWholeMouseDelta(double value) {
    constexpr double epsilon = 1e-9;
    return value >= 0
        ? static_cast<int>(std::floor(value + epsilon))
        : static_cast<int>(std::ceil(value - epsilon));
}

static double NormalizedStickAxis(int16_t value) {
    return value < 0
        ? static_cast<double>(value) / 32768.0
        : static_cast<double>(value) / 32767.0;
}

static int16_t QuantizedStickAxis(double value) {
    value = std::clamp(value, -1.0, 1.0);
    const double scaled = value < 0 ? value * 32768.0 : value * 32767.0;
    return static_cast<int16_t>(std::lround(scaled));
}

static double GyroCountsPerDegree(MouseMode mode) {
    // Relative HID counts are subsequently transformed by macOS pointer
    // acceleration. Keep device gain independent of display geometry.
    // Tuned by feel when gyro rates read ~8x low; divided by the scale fix so
    // the cursor speed is unchanged.
    if (mode == MouseModeSlow) return 80.0 / kGyroLegacyScaleRatio;
    if (mode == MouseModeFast) return 160.0 / kGyroLegacyScaleRatio;
    return 120.0 / kGyroLegacyScaleRatio;
}

static bool NormalizeVector(double &x, double &y, double &z) {
    const double length = std::sqrt(x * x + y * y + z * z);
    if (length < 0.0001) return false;
    x /= length;
    y /= length;
    z /= length;
    return true;
}

static void UpdateFusedGravity(GyroPointerSample &sample, double previousTimestamp) {
    double accelX = sample.motion.accelX;
    double accelY = sample.motion.accelY;
    double accelZ = sample.motion.accelZ;
    const double accelMagnitude = std::sqrt(accelX * accelX + accelY * accelY + accelZ * accelZ);
    const bool accelValid = NormalizeVector(accelX, accelY, accelZ);

    if (!sample.gravityValid) {
        if (!accelValid) return;
        sample.gravityX = accelX;
        sample.gravityY = accelY;
        sample.gravityZ = accelZ;
        sample.gravityValid = true;
        return;
    }

    double dt = sample.timestamp - previousTimestamp;
    if (previousTimestamp <= 0 || dt <= 0 || dt > kGyroFreshSeconds) return;

    const double degreesToRadians = M_PI / 180.0;
    const double omegaX = (sample.motion.gyroX - sample.biasX) * degreesToRadians;
    const double omegaY = (sample.motion.gyroY - sample.biasY) * degreesToRadians;
    const double omegaZ = (sample.motion.gyroZ - sample.biasZ) * degreesToRadians;
    const double crossX = omegaY * sample.gravityZ - omegaZ * sample.gravityY;
    const double crossY = omegaZ * sample.gravityX - omegaX * sample.gravityZ;
    const double crossZ = omegaX * sample.gravityY - omegaY * sample.gravityX;
    sample.gravityX -= crossX * dt;
    sample.gravityY -= crossY * dt;
    sample.gravityZ -= crossZ * dt;
    NormalizeVector(sample.gravityX, sample.gravityY, sample.gravityZ);

    if (!accelValid || std::fabs(accelMagnitude - 1.0) >= 0.10) return;
    const double alignment = std::clamp(sample.gravityX * accelX
                                      + sample.gravityY * accelY
                                      + sample.gravityZ * accelZ, -1.0, 1.0);
    const double errorAngle = std::acos(alignment);
    const double correctionLimit = 10.0 * degreesToRadians;
    if (errorAngle >= correctionLimit) return;

    // Correct integration drift only when acceleration agrees with predicted
    // gravity. Translational hand acceleration must not steer the pointer.
    const double confidence = 1.0 - errorAngle / correctionLimit;
    const double correction = std::clamp(dt * 4.0 * confidence, 0.0, 1.0);
    sample.gravityX += (accelX - sample.gravityX) * correction;
    sample.gravityY += (accelY - sample.gravityY) * correction;
    sample.gravityZ += (accelZ - sample.gravityZ) * correction;
    NormalizeVector(sample.gravityX, sample.gravityY, sample.gravityZ);
}

static void UpdatePointerRates(GyroPointerSample &sample, JoyConSide side) {
    if (!sample.gravityValid) return;
    const double gyroX = sample.motion.gyroX - sample.biasX;
    const double gyroY = sample.motion.gyroY - sample.biasY;
    const double gyroZ = sample.motion.gyroZ - sample.biasZ;
    // "Player space" yaw (GyroWiki, Jibb Smart): the rotation rate about the
    // world's vertical axis, using only the yaw and roll gyro axes, with its
    // magnitude relaxed toward the local yaw/roll rate.
    //
    // Sign: by the right-hand rule, rotation about an axis pointing UP is
    // positive when turning LEFT (counter-clockwise seen from above). The
    // tracked vector points up (see GyroPointerSample), so the projection is
    // negated to make a turn to the RIGHT positive, which is what the cursor
    // and stick expect. The reference code gets the same result by tracking
    // gravity as -accel, pointing down.
    //
    // This negation was missing. Every source therefore steered backwards
    // left/right, and it had been patched with per-source inversions after
    // averaging (removed 2026-12-14, once Left, Right and Fused were all
    // confirmed correct with one global flip, which this replaces exactly).
    //
    // No per-side sign is needed. The right Joy-Con's IMU frame differs from
    // the left's by a half turn about X, which flips Y and Z on both the gyro
    // and the accelerometer, so this dot product and gyro X (pitch) come out
    // the same for both controllers. That is why Fused can average them.
    const double worldYaw = -(gyroY * sample.gravityY + gyroZ * sample.gravityZ);
    const double relaxedYaw = std::min(std::fabs(worldYaw) * std::sqrt(2.0),
                                       std::hypot(gyroY, gyroZ));
    (void)side;
    const double playerYaw = worldYaw == 0 ? 0 : std::copysign(relaxedYaw, worldYaw);
    const double playerPitch = gyroX;

    if (sample.rateHistoryCount == 4) {
        for (uint8_t index = 1; index < 4; ++index) {
            sample.rateHistory[index - 1] = sample.rateHistory[index];
        }
        sample.rateHistoryCount = 3;
    }
    sample.rateHistory[sample.rateHistoryCount++] = {sample.timestamp, playerPitch, playerYaw};
}

struct PointerRates {
    double pitch;
    double yaw;
};

static PointerRates PointerRatesAt(const GyroPointerSample &sample, double timestamp) {
    if (sample.rateHistoryCount == 0) return {0, 0};
    const GyroPointerRate &oldest = sample.rateHistory[0];
    if (timestamp <= oldest.timestamp) return {oldest.pitch, oldest.yaw};
    for (uint8_t index = 1; index < sample.rateHistoryCount; ++index) {
        const GyroPointerRate &previous = sample.rateHistory[index - 1];
        const GyroPointerRate &current = sample.rateHistory[index];
        if (timestamp > current.timestamp) continue;
        const double span = current.timestamp - previous.timestamp;
        if (span <= 0) return {current.pitch, current.yaw};
        const double amount = (timestamp - previous.timestamp) / span;
        return {
            previous.pitch + (current.pitch - previous.pitch) * amount,
            previous.yaw + (current.yaw - previous.yaw) * amount,
        };
    }
    const GyroPointerRate &newest = sample.rateHistory[sample.rateHistoryCount - 1];
    return {newest.pitch, newest.yaw};
}

// A requested calibration that cannot find a steady moment (the controller
// is being waved about) gives up after this long and keeps the previous
// offset, rather than holding the pointer indefinitely. Guarded by the
// emitter's @synchronized(self).
static const double kManualCalibrationTimeoutSeconds = 5.0;
static double g_manualCalibrationDeadline = 0;

static bool GyroSampleUsable(const GyroPointerSample &sample, double now) {
    return sample.valid && sample.surfaceKnown && !sample.onSurface
        && !sample.rearmPending && now - sample.timestamp <= kGyroFreshSeconds;
}

@implementation MouseEmitter

- (instancetype)initWithDriverClient:(DriverKitClient *)client {
    self = [super init];
    if (self) {
        _driverClient = client;
        _currentMode = MouseModeNormal;
        _source = MouseSourceAuto;
        _pointerMethod = PointerMethodOptical;
        _gyroSource = GyroMouseSourceFused;
        _gyroOutputMode = GyroOutputModeMouse;
        _gyroActivationMode = GyroActivationModeHold;
        _gyroAimingEnabled = NO;
        _gyroOutputActive = NO;
        _gyroToggleLatched = NO;
        _gyroActivationPressedBindings = 0;
        _gyroStickFullDeflectionRate = 180.0;
        _gyroStickMinimumOutput = 0.12;
        _gyroStickResponseCurve = 1.0;
        _gyroStickStyle = 0;
        _gyroStickFullTiltAngle = 20.0;
        _gyroActivationBinding1 = @"zl";
        _gyroActivationBinding2 = @"none";
        _gyroActivationBinding3 = @"none";
        _gyroActiveSourceName = @"none";
        _gyroCalibrating = YES;
        _opticalGestureChordActive = NO;
        _opticalGestureTriggered = NO;
        _opticalGestureX = 0;
        _opticalGestureY = 0;
        _gyroLastEmitTimestamp = 0;
        _gyroEmitClockSide = JoyConSide::Right;
        _gyroEmitClockValid = NO;
        _gyroFractionX = 0;
        _gyroFractionY = 0;
        _gyroButtonStateLeft = 0;
        _gyroButtonStateRight = 0;
        _gyroButtonTimestampLeft = 0;
        _gyroButtonTimestampRight = 0;
        _gyroStickLeft = {0, 0, 0, 0};
        _gyroStickRight = {0, 0, 0, 0};
        _gyroStickTimestampLeft = 0;
        _gyroStickTimestampRight = 0;
        _gyroScrollAccumulator = 0;
        _gyroRightStickX = 0;
        _gyroRightStickY = 0;
        _lastActiveSide = JoyConSide::Right;
        _lastDistanceLeft = 0;
        _lastDistanceRight = 0;
        _hasDistanceLeft = NO;
        _hasDistanceRight = NO;
        _airFramesLeft = 0;
        _airFramesRight = 0;
        _firstOpticalReadLeft = YES;
        _firstOpticalReadRight = YES;
        _lastOpticalXLeft = 0;
        _lastOpticalYLeft = 0;
        _lastOpticalXRight = 0;
        _lastOpticalYRight = 0;
        _scrollAccumulator = 0.0f;
        _leftBtnPressed = NO;
        _rightBtnPressed = NO;
        _middleBtnPressed = NO;
        _mb4Pressed = NO;
        _mb5Pressed = NO;
        _hidButtons = 0;

    }
    return self;
}

- (void)setCurrentMode:(MouseMode)currentMode {
    if (_currentMode == currentMode) return;
    _currentMode = currentMode;
    // Any transition resets the per-side optical history so the first
    // sample after re-enabling doesn't produce a giant delta (the "pointer
    // teleports across the screen" bug when you toggled OFF -> SLOW).
    _firstOpticalReadLeft = YES;
    _firstOpticalReadRight = YES;
    _scrollAccumulator = 0.0f;
    [self resetOpticalGesture];
    if (currentMode == MouseModeOff) {
        self.gyroAimingEnabled = NO;
        [self releaseAllMouseButtons];
    }
}

- (void)setPointerMethod:(PointerMethod)pointerMethod {
    if (_pointerMethod == pointerMethod) return;
    _pointerMethod = pointerMethod;
    [self resetGyroAiming];
    _firstOpticalReadLeft = YES;
    _firstOpticalReadRight = YES;
    [self releaseAllMouseButtons];
    [self resetOpticalGesture];
}

- (void)setGyroSource:(GyroMouseSource)gyroSource {
    if (_gyroSource == gyroSource) return;
    _gyroSource = gyroSource;
    [self resetGyroAiming];
    [self updateGyroCalibrationState];
}

- (void)setGyroOutputMode:(GyroOutputMode)gyroOutputMode {
    if (_gyroOutputMode == gyroOutputMode) return;
    _gyroOutputMode = gyroOutputMode;
    [self resetGyroOutputState];
    [self releaseAllMouseButtons];
}

- (void)setGyroActivationMode:(GyroActivationMode)gyroActivationMode {
    if (gyroActivationMode < GyroActivationModeContinuous
        || gyroActivationMode > GyroActivationModeToggle) {
        gyroActivationMode = GyroActivationModeContinuous;
    }
    if (_gyroActivationMode == gyroActivationMode) return;
    _gyroActivationMode = gyroActivationMode;
    _gyroToggleLatched = NO;
    _gyroActivationPressedBindings = 0;
    [self updateGyroOutputActive];
}

- (void)setGyroStickFullDeflectionRate:(double)value {
    _gyroStickFullDeflectionRate = std::clamp(value, 30.0, 720.0);
}

- (void)setGyroStickMinimumOutput:(double)value {
    _gyroStickMinimumOutput = std::clamp(value, 0.0, 0.5);
}

- (void)setGyroStickResponseCurve:(double)value {
    _gyroStickResponseCurve = std::clamp(value, 0.25, 4.0);
}

- (void)setGyroStickStyle:(NSInteger)value {
    @synchronized (self) {
        const NSInteger style = value == 1 ? 1 : 0;
        if (style == _gyroStickStyle) return;
        _gyroStickStyle = style;
        _gyroStickShaper.reset();
        _gyroTiltStick.reset();
        _gyroRightStickX = _gyroRightStickY = 0;
    }
}

- (void)setGyroStickFullTiltAngle:(double)value {
    _gyroStickFullTiltAngle = std::clamp(value, 5.0, 60.0);
}

- (void)setGyroAimingEnabled:(BOOL)gyroAimingEnabled {
    if (_gyroAimingEnabled == gyroAimingEnabled) return;
    _gyroAimingEnabled = gyroAimingEnabled;
    if (!gyroAimingEnabled) _gyroToggleLatched = NO;
    [self updateGyroOutputActive];
}

- (BOOL)isGyroOutputActive {
    return _gyroOutputActive;
}

- (void)resetGyroOutputState {
    _gyroLastEmitTimestamp = 0;
    _gyroEmitClockValid = NO;
    _gyroFractionX = 0;
    _gyroFractionY = 0;
    _gyroScrollAccumulator = 0;
    _gyroRightStickX = 0;
    _gyroRightStickY = 0;
}

- (void)updateGyroOutputActive {
    BOOL activationSatisfied = NO;
    switch (_gyroActivationMode) {
        case GyroActivationModeContinuous:
            activationSatisfied = YES;
            break;
        case GyroActivationModeHold:
            activationSatisfied = _gyroActivationPressedBindings != 0;
            break;
        case GyroActivationModeToggle:
            activationSatisfied = _gyroToggleLatched;
            break;
    }

    const BOOL nextActive = _gyroAimingEnabled && activationSatisfied;
    if (_gyroOutputActive == nextActive) return;
    _gyroOutputActive = nextActive;
    [self resetGyroOutputState];
    if (!nextActive) {
        _gyroActiveSourceName = @"none";
        [self releaseAllMouseButtons];
    }
}

- (void)setGyroActivationBinding1:(NSString *)binding {
    _gyroActivationBinding1 = NormalizedGyroActivationBinding(binding);
    _gyroToggleLatched = NO;
    _gyroActivationPressedBindings = 0;
    [self updateGyroOutputActive];
}

- (void)setGyroActivationBinding2:(NSString *)binding {
    _gyroActivationBinding2 = NormalizedGyroActivationBinding(binding);
    _gyroToggleLatched = NO;
    _gyroActivationPressedBindings = 0;
    [self updateGyroOutputActive];
}

- (void)setGyroActivationBinding3:(NSString *)binding {
    _gyroActivationBinding3 = NormalizedGyroActivationBinding(binding);
    _gyroToggleLatched = NO;
    _gyroActivationPressedBindings = 0;
    [self updateGyroOutputActive];
}

- (void)resetGyroAiming {
    self.gyroAimingEnabled = NO;
    [self clearGyroActivationState];
}

- (void)clearGyroActivationState {
    _gyroToggleLatched = NO;
    _gyroActivationPressedBindings = 0;
    _gyroOutputActive = NO;
    _gyroButtonStateLeft = 0;
    _gyroButtonStateRight = 0;
    _gyroButtonTimestampLeft = 0;
    _gyroButtonTimestampRight = 0;
    _gyroStickTimestampLeft = 0;
    _gyroStickTimestampRight = 0;
    [self resetGyroOutputState];
}

- (BOOL)copyMotion:(MotionData *)motion timestamp:(double *)timestamp forSide:(JoyConSide)side {
    @synchronized (self) {
        const GyroPointerSample &sample = side == JoyConSide::Left ? _gyroLeft : _gyroRight;
        if (!sample.valid || MonotonicSeconds() - sample.timestamp > kGyroFreshSeconds) return NO;
        *motion = sample.motion;
        motion->gyroX -= sample.biasX;
        motion->gyroY -= sample.biasY;
        motion->gyroZ -= sample.biasZ;
        *timestamp = sample.timestamp;
        return YES;
    }
}

- (void)requestGyroCalibration {
    @synchronized (self) {
        // Aiming stays enabled. Output is held while the manual pass runs
        // (see emitGyroPointerForPacketSide) and resumes by itself; this
        // used to switch aiming off and leave it off.
        const double now = MonotonicSeconds();
        const bool leftFresh = _gyroLeft.valid && now - _gyroLeft.timestamp <= kGyroFreshSeconds;
        const bool rightFresh = _gyroRight.valid && now - _gyroRight.timestamp <= kGyroFreshSeconds;
        _gyroLeft.manualPending = leftFresh;
        _gyroRight.manualPending = rightFresh;
        g_manualCalibrationDeadline = now + kManualCalibrationTimeoutSeconds;
        if (_gyroLeft.manualPending) {
            _gyroLeft.stationaryStart = 0;
            _gyroLeft.stationarySamples = 0;
            _gyroLeft.sumX = _gyroLeft.sumY = _gyroLeft.sumZ = 0;
        }
        if (_gyroRight.manualPending) {
            _gyroRight.stationaryStart = 0;
            _gyroRight.stationarySamples = 0;
            _gyroRight.sumX = _gyroRight.sumY = _gyroRight.sumZ = 0;
        }
        [self updateGyroCalibrationState];
    }
}

- (uint64_t)pressedGyroActivationBindingsAt:(double)now {
    NSString *bindings[] = {
        _gyroActivationBinding1,
        _gyroActivationBinding2,
        _gyroActivationBinding3
    };
    uint64_t pressedBindings = 0;
    for (NSString *binding : bindings) {
        const ResolvedGyroActivationBinding resolved = ResolveGyroActivationBinding(binding);
        if (!resolved.valid) continue;

        const uint32_t buttonState = resolved.side == JoyConSide::Left
            ? _gyroButtonStateLeft : _gyroButtonStateRight;
        const double timestamp = resolved.side == JoyConSide::Left
            ? _gyroButtonTimestampLeft : _gyroButtonTimestampRight;
        const bool fresh = timestamp > 0 && now >= timestamp && now - timestamp <= kGyroButtonHoldSeconds;
        if (fresh && (buttonState & resolved.mask) != 0) {
            pressedBindings |= GyroActivationBindingBit(resolved.id);
        }
    }
    return pressedBindings;
}

- (void)processGyroMotion:(MotionData)motion
                     side:(JoyConSide)side
              buttonState:(uint32_t)buttonState
             stickReading:(StickData)stickReading
             deviceMillis:(uint32_t)deviceMillis {
    const double now = MonotonicSeconds();
    @synchronized (self) {
        GyroPointerSample &sample = side == JoyConSide::Left ? _gyroLeft : _gyroRight;
        const double previousTimestamp = sample.timestamp;
        sample.motion = CanonicalGyroMotion(motion, side);
        DeviceClock &deviceClock = side == JoyConSide::Left ? g_deviceClockLeft : g_deviceClockRight;
        sample.timestamp = HostTimeForDeviceMillis(deviceClock, deviceMillis, now);
        sample.valid = true;
        [self updateGyroCalibration:sample now:now];
        if (sample.manualPending && now > g_manualCalibrationDeadline) {
            sample.manualPending = false;
            sample.stationaryStart = 0;
            sample.stationarySamples = 0;
            sample.sumX = sample.sumY = sample.sumZ = 0;
        }
        UpdateFusedGravity(sample, previousTimestamp);
        sample.orientation.update(sample.motion.gyroX - sample.biasX,
                                  sample.motion.gyroY - sample.biasY,
                                  sample.motion.gyroZ - sample.biasZ,
                                  sample.motion.accelX, sample.motion.accelY, sample.motion.accelZ,
                                  sample.timestamp - previousTimestamp);
        UpdatePointerRates(sample, side);

        if (sample.rearmPending && !sample.onSurface) {
            const MotionData &m = sample.motion;
            const double accelMagnitude = std::sqrt(m.accelX * m.accelX
                                                  + m.accelY * m.accelY
                                                  + m.accelZ * m.accelZ);
            const double gyroMagnitude = std::sqrt(m.gyroX * m.gyroX
                                                 + m.gyroY * m.gyroY
                                                 + m.gyroZ * m.gyroZ);
            const bool settled = std::fabs(accelMagnitude - 1.0) < 0.18
                              && gyroMagnitude < 8.0 * kGyroLegacyScaleRatio;
            if (settled) {
                if (sample.rearmStillStart == 0) sample.rearmStillStart = now;
                if (now - sample.rearmStillStart >= 0.15) {
                    sample.rearmPending = false;
                    sample.rearmStillStart = 0;
                }
            } else {
                sample.rearmStillStart = 0;
            }
        }

        if (side == JoyConSide::Left) {
            _gyroButtonStateLeft = buttonState;
            _gyroButtonTimestampLeft = now;
            _gyroStickLeft = stickReading;
            _gyroStickTimestampLeft = now;
        } else {
            _gyroButtonStateRight = buttonState;
            _gyroButtonTimestampRight = now;
            _gyroStickRight = stickReading;
            _gyroStickTimestampRight = now;
        }

        const uint64_t pressedBindings = [self pressedGyroActivationBindingsAt:now];
        const uint64_t risingBindings = pressedBindings & ~_gyroActivationPressedBindings;
        _gyroActivationPressedBindings = pressedBindings;
        if (_pointerMethod == PointerMethodGyro
            && _gyroAimingEnabled
            && _gyroActivationMode == GyroActivationModeToggle
            && risingBindings != 0) {
            _gyroToggleLatched = !_gyroToggleLatched;
        }
        [self updateGyroOutputActive];

        if (_pointerMethod == PointerMethodGyro && _gyroOutputMode == GyroOutputModeMouse) {
            [self updateGyroMouseButtons];
            [self emitGyroPointerForPacketSide:side now:now];
        } else if (_pointerMethod == PointerMethodGyro) {
            [self releaseAllMouseButtons];
            [self updateGyroRightStickForPacketSide:side now:now];
        }
        [self updateGyroCalibrationState];
    }
}

- (void)updateGyroCalibration:(GyroPointerSample &)sample now:(double)now {
    const MotionData &m = sample.motion;
    const double accelMagnitude = std::sqrt(m.accelX * m.accelX
                                          + m.accelY * m.accelY
                                          + m.accelZ * m.accelZ);
    const double gyroMagnitude = std::sqrt(m.gyroX * m.gyroX
                                         + m.gyroY * m.gyroY
                                         + m.gyroZ * m.gyroZ);
    // "Stationary" means the readings are steady, not that they are near
    // zero: what is measured here is the sensor's zero-rate offset (about
    // 0.2-0.7 deg/s on these Joy-Cons, very stable over minutes), so the
    // magnitude limit only has to reject real motion.
    //
    // Three cases:
    //  - Manual (Calibrate button): the user is told to hold still; average
    //    1.5 s so hand tremor, which is zero-mean, cancels out.
    //  - Initial (no offset yet): must finish even if the Joy-Con is never put
    //    down, or stick output stays off; same tolerance, 1 s.
    //  - Refine (offset known): keep it accurate from then on. Runs whenever
    //    the Joy-Con is genuinely still (set down on a desk, or held very
    //    steadily), anywhere, not only when the optical sensor sees a surface.
    //    Strict limits, at ~4x the sensor's 0.11 deg/s noise, so a hand
    //    holding a tilt or a slow deliberate turn is not mistaken for offset.
    //
    // Tilt-to-stick integrates whatever offset error is left, so 0.5 deg/s of
    // error moved the stick a quarter of the way in 10 s and the user had to
    // keep pressing Calibrate. The old version measured only 0.75 s, accepted
    // up to 12 deg/s of movement while calibrating, and after the first
    // calibration only re-measured on a surface, which in practice was never.
    //
    // Manual and initial are deliberately tolerant so they finish within a
    // few seconds even in the hand (in-hand wobble is ~3 deg/s); averaging
    // cancels most of it, refinement removes the rest once the Joy-Con rests,
    // and the result is saved so the next connect skips calibration entirely.
    const bool refining = sample.biasValid && !sample.manualPending;
    const double magnitudeLimit = refining ? 5.0 : 30.0;
    const double spreadLimit = sample.manualPending ? 3.0 : (refining ? 0.5 : 4.0);
    const double windowSeconds = sample.manualPending ? 1.5 : 1.0;
    // Refinement only corrects small residuals; a larger difference is slow
    // motion, not offset.
    const double maxRefineCorrection = 3.0;

    bool steady = true;
    if (sample.stationarySamples > 0) {
        const double count = static_cast<double>(sample.stationarySamples);
        steady = std::fabs(m.gyroX - sample.sumX / count) <= spreadLimit
              && std::fabs(m.gyroY - sample.sumY / count) <= spreadLimit
              && std::fabs(m.gyroZ - sample.sumZ / count) <= spreadLimit;
    }
    const bool stationary = std::fabs(accelMagnitude - 1.0) < 0.12
                         && gyroMagnitude < magnitudeLimit
                         && steady;
    if (!stationary) {
        sample.stationaryStart = 0;
        sample.stationarySamples = 0;
        sample.sumX = sample.sumY = sample.sumZ = 0;
        return;
    }

    if (sample.stationaryStart == 0) sample.stationaryStart = now;
    sample.sumX += m.gyroX;
    sample.sumY += m.gyroY;
    sample.sumZ += m.gyroZ;
    sample.stationarySamples += 1;

    if (now - sample.stationaryStart < windowSeconds || sample.stationarySamples < 20) return;

    const float averageX = static_cast<float>(sample.sumX / sample.stationarySamples);
    const float averageY = static_cast<float>(sample.sumY / sample.stationarySamples);
    const float averageZ = static_cast<float>(sample.sumZ / sample.stationarySamples);
    sample.stationaryStart = now;
    sample.stationarySamples = 0;
    sample.sumX = sample.sumY = sample.sumZ = 0;

    if (refining) {
        if (std::fabs(averageX - sample.biasX) > maxRefineCorrection
            || std::fabs(averageY - sample.biasY) > maxRefineCorrection
            || std::fabs(averageZ - sample.biasZ) > maxRefineCorrection) {
            return;
        }
        // Each second of stillness moves the offset 30% of the way, so a
        // couple of seconds on the desk corrects it.
        sample.biasX += (averageX - sample.biasX) * 0.3f;
        sample.biasY += (averageY - sample.biasY) * 0.3f;
        sample.biasZ += (averageZ - sample.biasZ) * 0.3f;
        [self saveGyroCalibrationIfDue:now force:NO];
        return;
    }
    sample.biasX = averageX;
    sample.biasY = averageY;
    sample.biasZ = averageZ;
    sample.biasValid = true;
    sample.manualPending = false;
    [self saveGyroCalibrationIfDue:now force:YES];
}

// The offsets are stable for minutes to days, so keep them between runs: on
// the next connect the saved values are used at once (no "Calibrating"), and
// refinement keeps them accurate. One line per side: "L x y z" / "R x y z",
// deg/s in the emitter's canonical frame.
static NSString *GyroCalibrationLine(char side, const GyroPointerSample &sample) {
    return [NSString stringWithFormat:@"%c %.5f %.5f %.5f\n", side,
            sample.biasX, sample.biasY, sample.biasZ];
}

- (void)loadGyroCalibrationFromPath:(NSString *)path {
    @synchronized (self) {
        _gyroCalibrationPath = [path copy];
        NSString *contents = [NSString stringWithContentsOfFile:path
                                                       encoding:NSUTF8StringEncoding
                                                          error:nil];
        if (!contents) return;
        for (NSString *line in [contents componentsSeparatedByString:@"\n"]) {
            char side = 0;
            float x = 0, y = 0, z = 0;
            if (sscanf(line.UTF8String, " %c %f %f %f", &side, &x, &y, &z) != 4) continue;
            // A saved offset this large is not an offset; ignore it.
            if (std::fabs(x) > 5 || std::fabs(y) > 5 || std::fabs(z) > 5) continue;
            GyroPointerSample *sample = side == 'L' ? &_gyroLeft : side == 'R' ? &_gyroRight : nullptr;
            if (!sample) continue;
            sample->biasX = x;
            sample->biasY = y;
            sample->biasZ = z;
            sample->biasValid = true;
        }
        [self updateGyroCalibrationState];
    }
}

- (void)saveGyroCalibrationIfDue:(double)now force:(BOOL)force {
    if (_gyroCalibrationPath.length == 0) return;
    if (!force && now - _gyroCalibrationSavedAt < 30.0) return;
    _gyroCalibrationSavedAt = now;
    NSMutableString *contents = [NSMutableString string];
    if (_gyroLeft.biasValid) [contents appendString:GyroCalibrationLine('L', _gyroLeft)];
    if (_gyroRight.biasValid) [contents appendString:GyroCalibrationLine('R', _gyroRight)];
    NSString *path = _gyroCalibrationPath;
    // Off the input path: this runs inside the per-packet lock.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [contents writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
}

- (void)updateGyroCalibrationState {
    const bool anySample = _gyroLeft.valid || _gyroRight.valid;
    bool needsLeft = _gyroSource != GyroMouseSourceRight && _gyroLeft.valid;
    bool needsRight = _gyroSource != GyroMouseSourceLeft && _gyroRight.valid;
    // No motion data yet is not "calibrating": nothing is being measured, and
    // the status sat on "Calibrating" whenever the Joy-Cons were asleep or
    // reconnecting. Output is off in that case anyway (no usable samples).
    (void)anySample;
    _gyroCalibrating = (needsLeft && (!_gyroLeft.biasValid || _gyroLeft.manualPending))
                    || (needsRight && (!_gyroRight.biasValid || _gyroRight.manualPending));
}

- (void)updateGyroMouseButtons {
    if (_pointerMethod != PointerMethodGyro || _gyroOutputMode != GyroOutputModeMouse
        || !_gyroOutputActive) {
        [self releaseAllMouseButtons];
        return;
    }
    const double now = MonotonicSeconds();
    const bool useLeft = _gyroSource != GyroMouseSourceRight;
    const bool useRight = _gyroSource != GyroMouseSourceLeft;
    const bool leftFresh = now - _gyroButtonTimestampLeft <= kGyroFreshSeconds;
    const bool rightFresh = now - _gyroButtonTimestampRight <= kGyroFreshSeconds;
    const BOOL leftClick = (useLeft && leftFresh && (_gyroButtonStateLeft & BTN_LEFT_L))
                        || (useRight && rightFresh && (_gyroButtonStateRight & BTN_RIGHT_R));
    const BOOL rightClick = (useLeft && leftFresh && (_gyroButtonStateLeft & BTN_LEFT_ZL))
                         || (useRight && rightFresh && (_gyroButtonStateRight & BTN_RIGHT_ZR));
    const BOOL middleClick = (useLeft && leftFresh && (_gyroButtonStateLeft & BTN_LEFT_L3))
                          || (useRight && rightFresh && (_gyroButtonStateRight & BTN_RIGHT_R3));
    if (leftClick != _leftBtnPressed) {
        [self sendMouseButton:0x01 down:leftClick];
        _leftBtnPressed = leftClick;
    }
    if (rightClick != _rightBtnPressed) {
        [self sendMouseButton:0x02 down:rightClick];
        _rightBtnPressed = rightClick;
    }
    if (middleClick != _middleBtnPressed) {
        [self sendMouseButton:0x04 down:middleClick];
        _middleBtnPressed = middleClick;
    }
}

- (GyroRateSelectionResult)selectGyroRatesForPacketSide:(JoyConSide)side
                                                     now:(double)now
                                                   rates:(PointerRates *)rates
                                               deltaTime:(double *)deltaTime {
    const bool leftFresh = GyroSampleUsable(_gyroLeft, now);
    const bool rightFresh = GyroSampleUsable(_gyroRight, now);
    const bool packetSideFresh = side == JoyConSide::Left ? leftFresh : rightFresh;

    JoyConSide clockSide = side;
    bool haveClock = false;
    if (_gyroSource == GyroMouseSourceLeft) {
        if (leftFresh) {
            clockSide = JoyConSide::Left;
            haveClock = true;
        }
    } else if (_gyroSource == GyroMouseSourceRight) {
        if (rightFresh) {
            clockSide = JoyConSide::Right;
            haveClock = true;
        }
    } else {
        if (_gyroEmitClockValid) {
            const bool clockFresh = _gyroEmitClockSide == JoyConSide::Left
                                  ? leftFresh : rightFresh;
            if (clockFresh) {
                clockSide = _gyroEmitClockSide;
                haveClock = true;
            }
        }
        if (!haveClock && packetSideFresh) {
            clockSide = side;
            haveClock = true;
        }
    }

    if (!haveClock) {
        _gyroActiveSourceName = @"none";
        _gyroLastEmitTimestamp = 0;
        _gyroEmitClockValid = NO;
        if (deltaTime) *deltaTime = 0;
        return GyroRateSelectionResult::Unavailable;
    }

    const bool clockChanged = !_gyroEmitClockValid || _gyroEmitClockSide != clockSide;
    const double clockTimestamp = (clockSide == JoyConSide::Left ? _gyroLeft : _gyroRight).timestamp;
    _gyroEmitClockSide = clockSide;
    _gyroEmitClockValid = YES;
    if (side != clockSide) {
        return GyroRateSelectionResult::NotClockPacket;
    }

    const GyroPointerSample *first = nullptr;
    const GyroPointerSample *second = nullptr;
    if (_gyroSource == GyroMouseSourceLeft) {
        if (leftFresh) first = &_gyroLeft;
    } else if (_gyroSource == GyroMouseSourceRight) {
        if (rightFresh) first = &_gyroRight;
    } else {
        if (leftFresh) first = &_gyroLeft;
        if (rightFresh) {
            if (first) second = &_gyroRight;
            else first = &_gyroRight;
        }
    }

    if (!first) {
        _gyroActiveSourceName = @"none";
        _gyroLastEmitTimestamp = 0;
        _gyroEmitClockValid = NO;
        if (deltaTime) *deltaTime = 0;
        return GyroRateSelectionResult::Unavailable;
    }

    double alignedTimestamp = first->timestamp;
    if (second) alignedTimestamp = std::min(first->timestamp, second->timestamp);
    PointerRates selectedRates = PointerRatesAt(*first, alignedTimestamp);
    if (second) {
        const PointerRates secondRates = PointerRatesAt(*second, alignedTimestamp);
        selectedRates.pitch = (selectedRates.pitch + secondRates.pitch) * 0.5;
        selectedRates.yaw = (selectedRates.yaw + secondRates.yaw) * 0.5;
        _gyroActiveSourceName = @"fused";
    } else {
        _gyroActiveSourceName = first == &_gyroLeft ? @"left" : @"right";
    }
    // No per-source sign corrections: UpdatePointerRates produces rates in one
    // frame for both controllers (turn right = +yaw, tilt up = +pitch).
    if (rates) *rates = selectedRates;

    double dt = 0;
    if (!clockChanged && _gyroLastEmitTimestamp > 0) {
        // Step by the clock controller's own report time, not by when the
        // host happened to deliver the report.
        dt = clockTimestamp - _gyroLastEmitTimestamp;
        if (dt <= 0 || dt > kGyroFreshSeconds) dt = 0;
        else dt = std::min(dt, kGyroMaxStepSeconds);
    }
    _gyroLastEmitTimestamp = clockTimestamp;
    if (deltaTime) *deltaTime = dt;
    return GyroRateSelectionResult::Ready;
}

- (void)emitGyroPointerForPacketSide:(JoyConSide)side now:(double)now {
    if (_pointerMethod != PointerMethodGyro || !_gyroOutputActive
        || _gyroOutputMode != GyroOutputModeMouse || _currentMode == MouseModeOff
        || !_driverClient || ![_driverClient isRunning]) {
        _gyroLastEmitTimestamp = 0;
        _gyroEmitClockValid = NO;
        _gyroFractionX = _gyroFractionY = 0;
        _gyroScrollAccumulator = 0;
        return;
    }

    PointerRates rates = {0, 0};
    double dt = 0;
    const GyroRateSelectionResult result =
        [self selectGyroRatesForPacketSide:side now:now rates:&rates deltaTime:&dt];
    if (result == GyroRateSelectionResult::Unavailable) {
        _gyroFractionX = _gyroFractionY = 0;
        _gyroScrollAccumulator = 0;
        return;
    }
    if (result == GyroRateSelectionResult::NotClockPacket) return;
    // Hold the pointer while a requested calibration is measuring, so the
    // user is not fighting drift from the offset that is about to be replaced.
    const bool manualCalibrationRunning =
        (_gyroSource != GyroMouseSourceRight && _gyroLeft.manualPending)
        || (_gyroSource != GyroMouseSourceLeft && _gyroRight.manualPending);
    if (manualCalibrationRunning) {
        _gyroFractionX = _gyroFractionY = 0;
        _gyroScrollAccumulator = 0;
        return;
    }
    if (dt <= 0) {
        _gyroFractionX = _gyroFractionY = 0;
        _gyroScrollAccumulator = 0;
        return;
    }

    int scroll = 0;
    const bool useLeftStick = _gyroSource != GyroMouseSourceRight
                           && now - _gyroStickTimestampLeft <= kGyroFreshSeconds;
    const bool useRightStick = _gyroSource != GyroMouseSourceLeft
                            && now - _gyroStickTimestampRight <= kGyroFreshSeconds;
    int stickY = 0;
    if (useLeftStick) stickY = _gyroStickLeft.y;
    if (useRightStick && std::abs((int)_gyroStickRight.y) > std::abs(stickY)) {
        stickY = _gyroStickRight.y;
    }
    static const int SCROLL_DEADZONE = 4000;
    if (std::abs(stickY) > SCROLL_DEADZONE) {
        const double intensity = (std::abs(stickY) - SCROLL_DEADZONE)
                               / (32767.0 - SCROLL_DEADZONE);
        static const double MAX_SCROLL_CLICKS_PER_SECOND = 22.222222222222225;
        _gyroScrollAccumulator += std::copysign(intensity * MAX_SCROLL_CLICKS_PER_SECOND * dt,
                                                static_cast<double>(stickY));
        scroll = ExtractWholeMouseDelta(_gyroScrollAccumulator);
        _gyroScrollAccumulator -= scroll;
    } else {
        _gyroScrollAccumulator = 0;
    }

    const double countsPerDegree = GyroCountsPerDegree(_currentMode);
    _gyroFractionX += rates.yaw * dt * countsPerDegree;
    _gyroFractionY += -rates.pitch * dt * countsPerDegree;
    const int dx = ExtractWholeMouseDelta(_gyroFractionX);
    const int dy = ExtractWholeMouseDelta(_gyroFractionY);
    _gyroFractionX -= dx;
    _gyroFractionY -= dy;
    if (dx != 0 || dy != 0 || scroll != 0) {
        [self postMouseReportDeltaX:dx deltaY:dy scroll:scroll];
    }
}

- (void)updateGyroRightStickForPacketSide:(JoyConSide)side now:(double)now {
    // The mouse Speed preset (including Off) applies to the cursor only. It is
    // hidden in Right Stick mode, so it must not be able to switch this off.
    if (_pointerMethod != PointerMethodGyro || !_gyroOutputActive
        || _gyroOutputMode != GyroOutputModeRightStick) {
        _gyroRightStickX = _gyroRightStickY = 0;
        _gyroStickShaper.reset();
        _gyroTiltStick.reset();
        return;
    }

    PointerRates rates = {0, 0};
    double dt = 0;
    const GyroRateSelectionResult result =
        [self selectGyroRatesForPacketSide:side now:now rates:&rates deltaTime:&dt];
    if (result == GyroRateSelectionResult::NotClockPacket) return;
    // A Bluetooth stall makes motion briefly unavailable. In tilt mode the
    // stick position is accumulated, so clearing it here snapped the stick to
    // centre while the Joy-Con was still held at an angle. Hold the current
    // position until motion resumes; only calibration (or releasing aim,
    // above) starts a new centre.
    if (result == GyroRateSelectionResult::Unavailable && !_gyroCalibrating
        && _gyroStickStyle == 0) {
        return;
    }
    if (result == GyroRateSelectionResult::Unavailable || _gyroCalibrating) {
        _gyroRightStickX = _gyroRightStickY = 0;
        _gyroStickShaper.reset();
        _gyroTiltStick.reset();
        return;
    }

    if (_gyroStickStyle == 0) {
        GyroTiltSettings tilt;
        tilt.fullTiltAngle = _gyroStickFullTiltAngle;
        tilt.minimumOutput = _gyroStickMinimumOutput;
        tilt.responseCurve = _gyroStickResponseCurve;
        _gyroTiltStick.process(rates.yaw, -rates.pitch, dt, tilt,
                               _gyroRightStickX, _gyroRightStickY);
        return;
    }

    GyroStickSettings settings;
    settings.fullDeflectionRate = _gyroStickFullDeflectionRate;
    settings.minimumOutput = _gyroStickMinimumOutput;
    settings.responseCurve = _gyroStickResponseCurve;
    _gyroStickShaper.process(rates.yaw, -rates.pitch, settings,
                             _gyroRightStickX, _gyroRightStickY);
}

- (OrientationTracker)orientationForSide:(JoyConSide)side {
    @synchronized (self) {
        return side == JoyConSide::Left ? _gyroLeft.orientation : _gyroRight.orientation;
    }
}

- (GyroDebugState)gyroDebugState {
    @synchronized (self) {
        GyroDebugState state = {};
        state.aimingEnabled = _gyroAimingEnabled;
        state.outputActive = _gyroOutputActive;
        state.calibrating = _gyroCalibrating;
        state.pressedBindings = _gyroActivationPressedBindings;
        state.gyroStickX = _gyroRightStickX;
        state.gyroStickY = _gyroRightStickY;
        return state;
    }
}

- (StickData)composeGyroRightStickWithPhysical:(StickData)physicalStick {
    @synchronized (self) {
        if (_pointerMethod != PointerMethodGyro || !_gyroOutputActive
            || _gyroOutputMode != GyroOutputModeRightStick || _gyroCalibrating) {
            return physicalStick;
        }

        double x = NormalizedStickAxis(physicalStick.x) + _gyroRightStickX;
        double y = NormalizedStickAxis(physicalStick.y) + _gyroRightStickY;
        const double magnitude = std::hypot(x, y);
        if (magnitude > 1.0) {
            x /= magnitude;
            y /= magnitude;
        }
        physicalStick.x = QuantizedStickAxis(x);
        physicalStick.y = QuantizedStickAxis(y);
        return physicalStick;
    }
}

- (void)setSource:(MouseSource)source {
    if (_source == source) return;
    _source = source;
    // Switching between Left / Right / Auto wipes the pending delta history
    // for both sides so we don't compute a stale-vs-fresh delta.
    _firstOpticalReadLeft = YES;
    _firstOpticalReadRight = YES;
    _scrollAccumulator = 0.0f;
    // Snap the active side to the picker's choice right away so the GUI's
    // "Active" badge flips the moment the user makes the selection, instead
    // of waiting for the next BLE packet to arrive from the chosen side.
    if (source == MouseSourceLeft) {
        _lastActiveSide = JoyConSide::Left;
    } else if (source == MouseSourceRight) {
        _lastActiveSide = JoyConSide::Right;
    }
    // Reset the airborne counters on explicit switches so hysteresis does
    // not immediately flip us back to the side we were on before.
    _airFramesLeft = 0;
    _airFramesRight = 0;
    [self resetOpticalGesture];
    [self releaseAllMouseButtons];
}

- (BOOL)processBuffer:(std::vector<uint8_t> &)buffer
                 side:(JoyConSide)side
          buttonState:(uint32_t)btnState
         stickReading:(StickData)stickData
        mouseDistance:(uint16_t)mouseDistance {

    // Always record per-side distance + airborne-frame state, even when the
    // mouse is OFF. Two reasons:
    //   1. The GUI's "Active" badge (lastActiveSide) needs to reflect the
    //      real current owner whether or not the pointer is being driven —
    //      otherwise users see the badge stuck on the init default (Right),
    //      while the controllers tab clearly shows Left is on a surface.
    //   2. When the user *does* turn mouse mode on, we want the hysteresis
    //      counters to already be accurate so the very first packet picks
    //      the right side instead of taking ~120 ms to catch up.
    //
    // Byte 0x17 (MouseData.distance) semantic, confirmed on hardware:
    //   distance == 0  → Joy-Con is TOUCHING a surface (distance is zero)
    //   distance >  0  → Joy-Con is airborne, typical value ~12
    // `airFrames*` is "how many consecutive packets have shown this side
    // in the air", so it increments when distance > 0 and resets on 0.
    if (side == JoyConSide::Left) {
        _hasDistanceLeft = YES;
        _lastDistanceLeft = mouseDistance;
        if (mouseDistance > 0) {
            if (_airFramesLeft < 255) _airFramesLeft += 1;
        } else {
            _airFramesLeft = 0;
        }
    } else {
        _hasDistanceRight = YES;
        _lastDistanceRight = mouseDistance;
        if (mouseDistance > 0) {
            if (_airFramesRight < 255) _airFramesRight += 1;
        } else {
            _airFramesRight = 0;
        }
    }

    GyroPointerSample &gyroSample = side == JoyConSide::Left ? _gyroLeft : _gyroRight;
    static const uint8_t GYRO_SURFACE_CONFIRM_FRAMES = 3;
    if (mouseDistance == 0) {
        gyroSample.airFrames = 0;
        if (gyroSample.surfaceFrames < GYRO_SURFACE_CONFIRM_FRAMES) {
            gyroSample.surfaceFrames += 1;
        }
        if (gyroSample.surfaceFrames >= GYRO_SURFACE_CONFIRM_FRAMES
            && (!gyroSample.surfaceKnown || !gyroSample.onSurface)) {
            gyroSample.surfaceKnown = true;
            gyroSample.onSurface = true;
            gyroSample.rearmPending = true;
            gyroSample.rearmStillStart = 0;
        }
    } else {
        gyroSample.surfaceFrames = 0;
        if (gyroSample.airFrames < GYRO_SURFACE_CONFIRM_FRAMES) {
            gyroSample.airFrames += 1;
        }
        if (gyroSample.airFrames >= GYRO_SURFACE_CONFIRM_FRAMES
            && (!gyroSample.surfaceKnown || gyroSample.onSurface)) {
            const bool wasOnSurface = gyroSample.surfaceKnown && gyroSample.onSurface;
            gyroSample.surfaceKnown = true;
            gyroSample.onSurface = false;
            gyroSample.rearmPending = wasOnSurface;
            gyroSample.rearmStillStart = 0;
        }
    }

    // Update `lastActiveSide` in Auto mode so the UI badge is correct
    // regardless of the mouse emitter's on/off state. With manual Left /
    // Right, lastActiveSide is already pinned by setSource.
    if (_source == MouseSourceAuto) {
        // A side is "on surface" iff its last distance reading is 0 AND
        // it hasn't just been airborne for a single blip frame. We adopt
        // whichever side is on the surface exclusively; if both are on
        // or neither is, we keep the current choice (stickiness kills
        // the per-packet ping-pong).
        BOOL leftOn  = [self isSideOnSurface:JoyConSide::Left];
        BOOL rightOn = [self isSideOnSurface:JoyConSide::Right];

        if (leftOn && !rightOn) {
            _lastActiveSide = JoyConSide::Left;
        } else if (rightOn && !leftOn) {
            _lastActiveSide = JoyConSide::Right;
        } else if (leftOn && rightOn) {
            // Both on surface — keep current choice to avoid ping-pong.
        } else {
            // Neither on a surface. Only hand over once the active side
            // has clearly been lifted for a sustained window, to avoid
            // snap-backs when the sensor blips. Actual handover happens
            // in the leftOn/rightOn branches above when the next
            // on-surface packet arrives.
            static const uint8_t AIR_HYST = 8; // ~120 ms at 66 Hz
            BOOL activeIsLeft = (_lastActiveSide == JoyConSide::Left);
            uint8_t activeAir = activeIsLeft ? _airFramesLeft  : _airFramesRight;
            (void)activeAir;
            (void)AIR_HYST;
        }
    }

    if (_currentMode == MouseModeOff) {
        // Emitter is off: surface tracking above keeps the UI badge accurate,
        // but we don't drive the cursor or consume the packet.
        return NO;
    }
    if (_pointerMethod != PointerMethodOptical) {
        return NO;
    }
    if (!_driverClient || ![_driverClient isRunning]) {
        return NO;
    }

    // Resolve the active side for THIS packet's processing using the same
    // data the badge-update block just refreshed. Manual picks short-circuit
    // to the forced side.
    JoyConSide activeSide = [self resolvedActiveSide];

    if (side != activeSide) {
        // Not the active side — don't consume the packet. Update the
        // inactive side's optical baseline so if we switch to it later the
        // first delta is sane, and leave the gamepad path untouched.
        if (side == JoyConSide::Left) {
            _firstOpticalReadLeft = YES;
        } else {
            _firstOpticalReadRight = YES;
        }
        return NO;
    }

    if (![self isSideOnSurface:activeSide]) {
        if (side == JoyConSide::Left) {
            _firstOpticalReadLeft = YES;
        } else {
            _firstOpticalReadRight = YES;
        }
        _scrollAccumulator = 0.0f;
        [self resetOpticalGesture];
        [self releaseAllMouseButtons];
        return NO;
    }

    if (activeSide != _lastActiveSide) {
        // Auto just promoted a different side. Drop any sticky clicks so
        // a press that never released on the old side doesn't leak over.
        [self releaseAllMouseButtons];
        _lastActiveSide = activeSide;
    }

    BOOL isLeft = (activeSide == JoyConSide::Left);

    // --- 1. Optical mouse movement (joycon2cpp testapp.cpp) ---
    std::pair<int16_t, int16_t> raw = GetRawOpticalMouse(buffer);
    int16_t rawX = raw.first;
    int16_t rawY = raw.second;

    BOOL *firstReadPtr  = isLeft ? &_firstOpticalReadLeft  : &_firstOpticalReadRight;
    int16_t *lastXPtr   = isLeft ? &_lastOpticalXLeft      : &_lastOpticalXRight;
    int16_t *lastYPtr   = isLeft ? &_lastOpticalYLeft      : &_lastOpticalYRight;
    int moveX = 0;
    int moveY = 0;

    if (*firstReadPtr) {
        *lastXPtr = rawX;
        *lastYPtr = rawY;
        *firstReadPtr = NO;
    } else {
        int16_t dx = (int16_t)(rawX - *lastXPtr);
        int16_t dy = (int16_t)(rawY - *lastYPtr);
        *lastXPtr = rawX;
        *lastYPtr = rawY;

        if (dx != 0 || dy != 0) {
            float sensitivity = 1.0f;
            switch (_currentMode) {
                case MouseModeFast:   sensitivity = 1.0f; break;
                case MouseModeNormal: sensitivity = 0.6f; break;
                case MouseModeSlow:   sensitivity = 0.3f; break;
                default: break;
            }
            moveX = static_cast<int>(std::lrintf(dx * sensitivity));
            moveY = static_cast<int>(std::lrintf(dy * sensitivity));
        }
    }

    // --- 2. Mouse buttons ---
    // joycon2cpp maps R (0x004000) → left, ZR (0x008000) → right, R3
    // (0x000004) → middle on the RIGHT Joy-Con. The left Joy-Con's
    // matching buttons live in the lower 16 bits: L (0x0040), ZL (0x0080),
    // L3 (0x0800).
    uint32_t leftMask, rightMask, middleMask;
    if (isLeft) {
        leftMask   = 0x0040;    // L
        rightMask  = 0x0080;    // ZL
        middleMask = 0x0800;    // L3
    } else {
        leftMask   = 0x004000;  // R
        rightMask  = 0x008000;  // ZR
        middleMask = 0x000004;  // R3
    }

    BOOL mouseLeftNow   = (btnState & leftMask)   != 0;
    BOOL mouseRightNow  = (btnState & rightMask)  != 0;
    BOOL mouseMiddleNow = (btnState & middleMask) != 0;

    // Optical-only system gesture chord. A normal mouse HID cannot produce
    // multitouch contacts, so translate the completed direction to macOS's
    // documented Control+Arrow navigation shortcuts through our keyboard HID.
    BOOL gestureChordNow = mouseLeftNow && mouseRightNow;
    if (gestureChordNow && !_opticalGestureChordActive) {
        _opticalGestureChordActive = YES;
        _opticalGestureTriggered = NO;
        _opticalGestureX = 0;
        _opticalGestureY = 0;
        [self releaseAllMouseButtons];
    } else if (!gestureChordNow && _opticalGestureChordActive) {
        [self resetOpticalGesture];
    }

    if (_opticalGestureChordActive) {
        mouseLeftNow = NO;
        mouseRightNow = NO;
        mouseMiddleNow = NO;
    }

    if (mouseLeftNow != _leftBtnPressed) {
        [self sendMouseButton:0x01 down:mouseLeftNow];
        _leftBtnPressed = mouseLeftNow;
    }
    if (mouseRightNow != _rightBtnPressed) {
        [self sendMouseButton:0x02 down:mouseRightNow];
        _rightBtnPressed = mouseRightNow;
    }
    if (mouseMiddleNow != _middleBtnPressed) {
        [self sendMouseButton:0x04 down:mouseMiddleNow];
        _middleBtnPressed = mouseMiddleNow;
    }

    // --- 3. Stick scrolling + side buttons (joycon2cpp constants) ---
    int scroll = 0;
    const int SCROLL_DEADZONE = 4000;
    if (!_opticalGestureChordActive && std::abs((int)stickData.y) > SCROLL_DEADZONE) {
        float intensity = (std::abs((int)stickData.y) - SCROLL_DEADZONE) /
                          (32767.0f - SCROLL_DEADZONE);
        float speed = intensity * 40.0f;
        if (stickData.y > 0) _scrollAccumulator += speed; // Up
        else                 _scrollAccumulator -= speed; // Down

        if (std::fabs(_scrollAccumulator) >= 120.0f) {
            scroll = static_cast<int>(_scrollAccumulator / 120.0f);
            _scrollAccumulator -= scroll * 120.0f;
        }
    } else {
        _scrollAccumulator = 0.0f;
    }

    if (_opticalGestureChordActive) {
        [self routeOpticalGestureDeltaX:moveX deltaY:moveY];
    } else if (moveX != 0 || moveY != 0 || scroll != 0) {
        [self postMouseReportDeltaX:moveX deltaY:moveY scroll:scroll];
    }

    const int BUTTON_THRESHOLD = 28000;
    if (!_opticalGestureChordActive && stickData.x < -BUTTON_THRESHOLD) {
        if (!_mb4Pressed) {
            [self sendXButton:1]; // Back
            _mb4Pressed = YES;
        }
    } else {
        _mb4Pressed = NO;
    }
    if (!_opticalGestureChordActive && stickData.x > BUTTON_THRESHOLD) {
        if (!_mb5Pressed) {
            [self sendXButton:2]; // Forward
            _mb5Pressed = YES;
        }
    } else {
        _mb5Pressed = NO;
    }

    // --- 4. Suppress consumed inputs in the buffer for the gamepad path ---
    //     The caller will re-extract buttons/stick from this stripped
    //     buffer, so the virtual gamepad never sees the mouse clicks.
    //     Per-side: left Joy-Con's bit layout is in the low byte (buffer[6]
    //     for L/ZL, buffer[5] for L3 which is 0x0800 = buffer[5] & 0x08).
    //     Right's bits live in buffer[4]/buffer[5] per joycon2cpp.
    if (isLeft) {
        if (buffer.size() >= 7) {
            buffer[6] &= ~0x40;   // L
            buffer[6] &= ~0x80;   // ZL
            buffer[5] &= ~0x08;   // L3 (0x0800 in the 24-bit state)
        }
        if (buffer.size() >= 13) {
            // Left stick bytes at 10..12, neutral = 00 08 80 (same pattern
            // joycon2cpp uses for the right stick at 13..15 — the byte
            // layout is identical, only the offset differs).
            buffer[10] = 0x00;
            buffer[11] = 0x08;
            buffer[12] = 0x80;
        }
    } else {
        if (buffer.size() >= 6) {
            buffer[4] &= ~0x40;   // R
            buffer[4] &= ~0x80;   // ZR
            buffer[5] &= ~0x04;   // R3
        }
        if (buffer.size() >= 16) {
            buffer[13] = 0x00;
            buffer[14] = 0x08;
            buffer[15] = 0x80;
        }
    }

    return YES;
}

// MARK: - HID mouse helpers

- (JoyConSide)resolvedActiveSide {
    if (_source == MouseSourceLeft) {
        return JoyConSide::Left;
    }
    if (_source == MouseSourceRight) {
        return JoyConSide::Right;
    }
    return _lastActiveSide;
}

- (BOOL)isSideOnSurface:(JoyConSide)side {
    if (side == JoyConSide::Left) {
        return _hasDistanceLeft && _lastDistanceLeft == 0 && _airFramesLeft == 0;
    }
    return _hasDistanceRight && _lastDistanceRight == 0 && _airFramesRight == 0;
}

- (BOOL)isSideMouseOwned:(JoyConSide)side {
    if (_pointerMethod != PointerMethodOptical || _currentMode == MouseModeOff) {
        return NO;
    }
    if (!_driverClient || ![_driverClient isRunning]) {
        return NO;
    }
    if (side != [self resolvedActiveSide]) {
        return NO;
    }
    return [self isSideOnSurface:side];
}

- (void)postMouseReportDeltaX:(int)dx deltaY:(int)dy scroll:(int)scroll {
    if (!_driverClient || ![_driverClient isRunning]) {
        return;
    }

    uint8_t buttons = 0;
    @synchronized (self) {
        buttons = _hidButtons & 0x1F;
    }

    struct JoyConMouseReportData report = {};
    report.buttons = buttons;
    report.deltaX = ClampMouseDelta(dx);
    report.deltaY = ClampMouseDelta(dy);
    report.scroll = ClampMouseWheel(scroll);
    [_driverClient postMouseReport:report];
}

- (void)sendMouseButton:(uint8_t)bit down:(BOOL)down {
    bit &= 0x1F;
    uint8_t oldButtons = _hidButtons;
    if (down) {
        _hidButtons |= bit;
    } else {
        _hidButtons &= ~bit;
    }
    if (_hidButtons != oldButtons) {
        [self postMouseReportDeltaX:0 deltaY:0 scroll:0];
    }
}

- (void)sendXButton:(int)which {
    uint8_t bit = (which == 1) ? 0x08 : 0x10;
    uint8_t savedButtons = _hidButtons;
    _hidButtons = savedButtons | bit;
    [self postMouseReportDeltaX:0 deltaY:0 scroll:0];
    _hidButtons = savedButtons;
    [self postMouseReportDeltaX:0 deltaY:0 scroll:0];
}

- (void)releaseAllMouseButtons {
    if (_hidButtons != 0) {
        _hidButtons = 0;
        [self postMouseReportDeltaX:0 deltaY:0 scroll:0];
    }
    _leftBtnPressed = NO;
    _rightBtnPressed = NO;
    _middleBtnPressed = NO;
    _mb4Pressed = NO;
    _mb5Pressed = NO;
}

- (void)resetOpticalGesture {
    _opticalGestureChordActive = NO;
    _opticalGestureTriggered = NO;
    _opticalGestureX = 0;
    _opticalGestureY = 0;
}

- (void)routeOpticalGestureDeltaX:(int)dx deltaY:(int)dy {
    if (!_opticalGestureChordActive || _opticalGestureTriggered) return;

    _opticalGestureX += dx;
    _opticalGestureY += dy;
    constexpr double threshold = 60.0;
    if (std::fabs(_opticalGestureX) < threshold &&
        std::fabs(_opticalGestureY) < threshold) {
        return;
    }

    uint8_t usage = 0;
    if (std::fabs(_opticalGestureX) >= std::fabs(_opticalGestureY)) {
        usage = _opticalGestureX < 0 ? 0x50 : 0x4F; // Left / Right Arrow
    } else {
        usage = _opticalGestureY < 0 ? 0x52 : 0x51; // Up / Down Arrow
    }
    _opticalGestureTriggered = YES;
    [self emitControlArrowUsage:usage];
}

- (void)emitControlArrowUsage:(uint8_t)usage {
    if (!_driverClient || ![_driverClient isRunning]) return;

    struct JoyConKeyboardReportData pressed = {};
    pressed.modifiers = 0x01; // Left Control
    pressed.keys[0] = usage;
    [_driverClient postKeyboardReport:pressed];

    // Keep the chord down long enough for the HID event system to observe it
    // as a real key press instead of coalescing adjacent press/release reports.
    __weak MouseEmitter *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        MouseEmitter *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.driverClient ||
            ![strongSelf.driverClient isRunning]) {
            return;
        }
        struct JoyConKeyboardReportData released = {};
        [strongSelf.driverClient postKeyboardReport:released];
    });
}

@end
