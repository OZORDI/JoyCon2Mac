#ifndef MOUSE_EMITTER_H
#define MOUSE_EMITTER_H

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import "DriverKitClient.h"
#include "JoyConDecoder.h"
#include "GyroStickShaper.h"
#include "OrientationTracker.h"

// Mouse mode cycle matches joycon2cpp/testapp/src/testapp.cpp exactly:
//   0 = OFF, 1 = FAST (sens 1.0), 2 = NORMAL (sens 0.6), 3 = SLOW (sens 0.3)
// Do not reorder these — main.mm and the GUI depend on these raw values.
typedef NS_ENUM(NSInteger, MouseMode) {
    MouseModeOff    = 0,
    MouseModeFast   = 1,
    MouseModeNormal = 2,
    MouseModeSlow   = 3
};

// Which Joy-Con drives the mouse. joycon2cpp only implements Right, but the
// Joy-Con 2 (L) also carries an optical sensor and reports distance at the
// same packet offset. Auto picks whichever side is currently reading distance
// zero (resting on a surface), falling back to the last-active side if both are
// on surfaces.
typedef NS_ENUM(NSInteger, MouseSource) {
    MouseSourceAuto  = 0,
    MouseSourceLeft  = 1,
    MouseSourceRight = 2
};

typedef NS_ENUM(NSInteger, PointerMethod) {
    PointerMethodOptical = 0,
    PointerMethodGyro    = 1
};

typedef NS_ENUM(NSInteger, GyroMouseSource) {
    GyroMouseSourceFused = 0,
    GyroMouseSourceLeft  = 1,
    GyroMouseSourceRight = 2
};

typedef NS_ENUM(NSInteger, GyroOutputMode) {
    GyroOutputModeMouse      = 0,
    GyroOutputModeRightStick = 1
};

typedef NS_ENUM(NSInteger, GyroActivationMode) {
    GyroActivationModeContinuous = 0,
    GyroActivationModeHold       = 1,
    GyroActivationModeToggle     = 2
};

struct GyroPointerRate {
    double timestamp = 0;
    double pitch = 0;
    double yaw = 0;
};

struct GyroPointerSample {
    MotionData motion = {0, 0, 0, 0, 0, 0};
    double timestamp = 0;
    GyroPointerRate rateHistory[4] = {};
    uint8_t rateHistoryCount = 0;
    // Unit vector the accelerometer reports at rest, tracked through motion.
    // Despite the name it points UP, away from the ground: an accelerometer
    // measures the reaction to gravity, not gravity itself.
    double gravityX = 0;
    double gravityY = 0;
    double gravityZ = 0;
    float biasX = 0;
    float biasY = 0;
    float biasZ = 0;
    double stationaryStart = 0;
    double sumX = 0;
    double sumY = 0;
    double sumZ = 0;
    uint32_t stationarySamples = 0;
    bool valid = false;
    bool biasValid = false;
    bool manualPending = false;
    bool gravityValid = false;
    bool surfaceKnown = false;
    bool onSurface = false;
    bool rearmPending = false;
    double rearmStillStart = 0;
    uint8_t surfaceFrames = 0;
    uint8_t airFrames = 0;
    OrientationTracker orientation;   // for the GUI's 3D view
};

@interface MouseEmitter : NSObject {
@private
    GyroPointerSample _gyroLeft;
    GyroPointerSample _gyroRight;
    double _gyroLastEmitTimestamp;
    JoyConSide _gyroEmitClockSide;
    BOOL _gyroEmitClockValid;
    double _gyroFractionX;
    double _gyroFractionY;
    uint64_t _gyroActivationPressedBindings;
    BOOL _gyroToggleLatched;
    BOOL _gyroOutputActive;
    uint32_t _gyroButtonStateLeft;
    uint32_t _gyroButtonStateRight;
    double _gyroButtonTimestampLeft;
    double _gyroButtonTimestampRight;
    StickData _gyroStickLeft;
    StickData _gyroStickRight;
    double _gyroStickTimestampLeft;
    double _gyroStickTimestampRight;
    double _gyroScrollAccumulator;
    double _gyroRightStickX;
    double _gyroRightStickY;
    GyroStickShaper _gyroStickShaper;
    GyroTiltStick _gyroTiltStick;
    NSString *_gyroCalibrationPath;
    double _gyroCalibrationSavedAt;
    NSString *_gyroActiveSourceName;
    BOOL _gyroCalibrating;
    BOOL _opticalGestureChordActive;
    BOOL _opticalGestureTriggered;
    double _opticalGestureX;
    double _opticalGestureY;
}

@property (nonatomic, assign) MouseMode currentMode;
@property (nonatomic, assign) MouseSource source;
@property (nonatomic, assign) PointerMethod pointerMethod;
@property (nonatomic, assign) GyroMouseSource gyroSource;
@property (nonatomic, assign) GyroOutputMode gyroOutputMode;
@property (nonatomic, assign) GyroActivationMode gyroActivationMode;
@property (nonatomic, assign, getter=isGyroAimingEnabled) BOOL gyroAimingEnabled;
@property (nonatomic, assign) double gyroStickFullDeflectionRate;
@property (nonatomic, assign) double gyroStickMinimumOutput;
@property (nonatomic, assign) double gyroStickResponseCurve;
// 0 = tilt (stick follows how far the Joy-Con is tilted since aiming began),
// 1 = turn speed (stick follows how fast it is turning).
@property (nonatomic, assign) NSInteger gyroStickStyle;
// Tilt mode: degrees of tilt for a full stick.
@property (nonatomic, assign) double gyroStickFullTiltAngle;

// Reads saved gyro offsets (so a reconnect needs no calibration) and saves
// new ones to the same file from then on.
- (void)loadGyroCalibrationFromPath:(NSString *)path;
@property (nonatomic, copy) NSString *gyroActivationBinding1;
@property (nonatomic, copy) NSString *gyroActivationBinding2;
@property (nonatomic, copy) NSString *gyroActivationBinding3;
@property (nonatomic, assign) DriverKitClient *driverClient;

// The side the last optical sample was actually consumed from. Exposed so
// main.mm can emit it as telemetry (the GUI shows "Active: Left/Right").
@property (nonatomic, readonly, assign) JoyConSide lastActiveSide;
@property (nonatomic, readonly, copy) NSString *gyroActiveSourceName;
@property (nonatomic, readonly, assign, getter=isGyroCalibrating) BOOL gyroCalibrating;
@property (nonatomic, readonly, assign, getter=isGyroOutputActive) BOOL gyroOutputActive;

// Snapshot of the gyro pipeline for the opt-in input trace (--debug-input).
typedef struct {
    BOOL aimingEnabled;
    BOOL outputActive;
    BOOL calibrating;
    uint64_t pressedBindings;   // activation bindings currently counted as held
    double gyroStickX;          // gyro contribution to the right stick, -1...1
    double gyroStickY;
} GyroDebugState;

- (GyroDebugState)gyroDebugState;

// Tracked orientation of one Joy-Con; not valid() until it has sent motion data.
- (OrientationTracker)orientationForSide:(JoyConSide)side;

// The latest motion of one Joy-Con without the gyro's zero-rate offset, and its
// time on the host's clock. NO if it has not sent any for a moment.
- (BOOL)copyMotion:(MotionData *)motion timestamp:(double *)timestamp forSide:(JoyConSide)side;

- (instancetype)initWithDriverClient:(DriverKitClient *)client;

// Feed a fresh Joy-Con input buffer. Replaces the Right-only method. The
// emitter decides whether this packet is from the active side (using
// `source` + auto detection based on mouseDistance) and only then runs the
// mouse logic on it. If consumed, `buffer` is mutated to clear the HID bits
// the mouse used so the virtual gamepad doesn't see them either, mirroring
// joycon2cpp/testapp/src/testapp.cpp's suppression step.
//
// Returns YES if this packet was consumed as mouse input (so callers can
// re-decode buttons/stick from the stripped buffer before handing it to the
// DS4/HID report path). Returns NO otherwise — use the untouched buffer for
// the gamepad report.
- (BOOL)processBuffer:(std::vector<uint8_t> &)buffer
                 side:(JoyConSide)side
          buttonState:(uint32_t)btnState
         stickReading:(StickData)stickData
        mouseDistance:(uint16_t)mouseDistance;

// Feed the latest per-side IMU and buttons into the free-air pointer path.
// Activation buttons are conditions, not remaps, and always pass through to
// the virtual gamepad unchanged.
- (void)processGyroMotion:(MotionData)motion
                     side:(JoyConSide)side
              buttonState:(uint32_t)buttonState
             stickReading:(StickData)stickReading
             deviceMillis:(uint32_t)deviceMillis;   // bytes 0-3 of the input report

- (StickData)composeGyroRightStickWithPhysical:(StickData)physicalStick;

- (void)requestGyroCalibration;
- (void)resetGyroAiming;
// Clears held/toggled activation and any in-flight gyro output, but leaves
// gyro aiming switched on. Used when a controller drops, so it comes back
// working instead of silently stopped.
- (void)clearGyroActivationState;

// True when mouse mode is enabled and this side is the current on-surface
// mouse owner. The gamepad path uses this to remove that Joy-Con from the
// virtual DualSense report until it is lifted again.
- (BOOL)isSideMouseOwned:(JoyConSide)side;

@end

#endif // MOUSE_EMITTER_H
