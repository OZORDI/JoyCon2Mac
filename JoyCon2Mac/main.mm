#import <Foundation/Foundation.h>
#import "BLEManager.h"
#import "PairingManager.h"
#import "DriverKitClient.h"
#import "MouseEmitter.h"
#include "JoyConDecoder.h"
#include "DualSenseMotion.h"
#include "TelemetryStream.h"
#include <iostream>
#include <iomanip>
#include <sstream>
#include <string>
#include <climits>
#include <cmath>
#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <signal.h>

// Global state for tracking controller data
struct ControllerState {
    uint32_t buttons = 0;
    uint32_t leftButtons = 0;
    uint32_t rightButtons = 0;
    StickData leftStick = {0, 0, 0, 0};
    StickData rightStick = {0, 0, 0, 0};
    // joycon2cpp emits IMU data per-side (each Joy-Con has its own accel +
    // gyro). Keep the last-seen samples separately so the UI can show stable
    // readouts for each side instead of one struct that flickers between
    // whichever controller pushed the most recent BLE notification.
    MotionData motionLeft  = {0, 0, 0, 0, 0, 0};
    MotionData motionRight = {0, 0, 0, 0, 0, 0};
    // Mouse telemetry per side. Both Joy-Con 2 halves carry the optical
    // sensor at the same packet offsets (0x10..0x13 for XY delta, 0x17 for
    // surface distance). Keeping a separate record per side lets the UI
    // show which controller is on a surface and lets the Auto source
    // picker flip based on which one has distance == 0.
    MouseData mouseLeft  = {0, 0, 0};
    MouseData mouseRight = {0, 0, 0};
    // Single "mouse" field preserved for the legacy printDetailedState().
    MouseData mouse = {0, 0, 0};
    BatteryData battery;
    BatteryData batteryLeft;
    BatteryData batteryRight;
    uint8_t triggerL = 0;
    uint8_t triggerR = 0;
    uint32_t packetCount = 0;
    bool isLeftJoyCon = true;
    JoyConSide lastSide = JoyConSide::Left;
};

static ControllerState g_state;
static bool g_showDetailedOutput = false;
static bool g_emitJSON = false;
static bool g_enableGamepad = true;
static bool g_sdlOnlyMode = false;
static bool g_debugInput = false;   // targeted dpad + right-stick trace, opt-in
                                    // with --debug-input to avoid routine disk I/O.
static FILE *g_debugInputFile = nullptr;    // mirrors trace lines to a file you can tail
// Telemetry stream to the GUI. The destination is a FIFO and the GUI is free
// to fall behind, so this must never block the input path: see
// TelemetryStream.h.
static TelemetryStream g_jsonStream;
static bool g_jsonFileRequested = false;
static id<NSObject> g_inputActivity = nil;
static NSString *g_jsonOutputPath = nil;
static NSDate *g_lastPrintTime = nil;
static CFAbsoluteTime g_lastJSONLeftTime = 0;
static CFAbsoluteTime g_lastJSONRightTime = 0;
static const CFTimeInterval kJSONStateIntervalSeconds = 1.0 / 30.0;
static DriverKitClient *g_driverClient = nil;
static MouseEmitter *g_mouseEmitter = nil;
static BLEManager *g_bleManager = nil;
// Control-file IPC. The GUI writes one JSON command per line into this file
// (e.g. {"cmd":"setMouseMode","value":2}). We poll it on a GCD timer and
// apply any new lines. Kept deliberately simple: no XPC, no Mach ports, no
// signing entitlements — just a file in Application Support the daemon
// already owns exclusively.
static NSString *g_controlFilePath = nil;
static unsigned long long g_controlFileOffset = 0;
static dispatch_source_t g_controlFileTimer = nullptr;
static dispatch_source_t g_rumblePollTimer = nullptr;
static uint32_t g_lastRumbleSequence = 0;
static JoyConReportData g_lastGamepadReport = {};
static bool g_haveLastGamepadReport = false;
// Set whenever the driver may not hold the current gamepad state (first
// report, a failed post, or a reopened driver connection), so the next packet
// is sent even if nothing changed.
static bool g_gamepadResendNeeded = true;
static NSUInteger g_lastDriverGeneration = 0;
static uint64_t g_heartbeatTicks = 0;
static bool g_findLeftActive = false;
static bool g_findRightActive = false;
static CFAbsoluteTime g_findShakeStartLeft = 0;
static CFAbsoluteTime g_findShakeStartRight = 0;
static MotionData g_findLastMotionLeft = {0, 0, 0, 0, 0, 0};
static MotionData g_findLastMotionRight = {0, 0, 0, 0, 0, 0};
static bool g_findHaveLastMotionLeft = false;
static bool g_findHaveLastMotionRight = false;
static std::string g_railBindingLeftSL = "none";
static std::string g_railBindingLeftSR = "none";
static std::string g_railBindingRightSL = "none";
static std::string g_railBindingRightSR = "none";

// Write one formatted debug-input line to stderr AND (if opened) to the
// mirror file so you can just `tail -f` the file without wrangling the
// unified log. Kept __attribute__((format(...))) so the compiler warns
// on format/argument mismatches.
__attribute__((format(printf, 1, 2)))
static void debugInputLog(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[256];
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    fputs(buf, stderr);
    if (g_debugInputFile) {
        fputs(buf, g_debugInputFile);
        // File is already line-buffered; no need to fflush per line.
    }
}

static bool unpackStickRaw12(const std::vector<uint8_t>& buffer, JoyConSide side, int& rawX, int& rawY) {
    if (buffer.size() < 16) {
        return false;
    }

    const uint8_t *data = (side == JoyConSide::Left) ? &buffer[10] : &buffer[13];
    rawX = ((data[1] & 0x0F) << 8) | data[0];
    rawY = (data[2] << 4) | ((data[1] & 0xF0) >> 4);
    return true;
}

static void traceRightStickDecode(const std::vector<uint8_t>& buffer, uint32_t packetCount, const StickData& decoded) {
    if (!g_debugInput || buffer.size() < 16) {
        return;
    }

    int rawX = 0;
    int rawY = 0;
    if (!unpackStickRaw12(buffer, JoyConSide::Right, rawX, rawY)) {
        return;
    }

    static bool first = true;
    static int lastRawX = 0;
    static int lastRawY = 0;
    static int lastX = 0;
    static int lastY = 0;
    if (!first && rawX == lastRawX && rawY == lastRawY && decoded.x == lastX && decoded.y == lastY) {
        return;
    }

    int deltaX = first ? 0 : int(decoded.x) - lastX;
    int deltaY = first ? 0 : int(decoded.y) - lastY;
    debugInputLog(
            "[RS-DEC] pkt=%u raw13..15=%02x:%02x:%02x raw12=(%4d,%4d) dec=(%6d,%6d) ddec=(%6d,%6d)\n",
            packetCount,
            buffer[13], buffer[14], buffer[15],
            rawX, rawY,
            decoded.x, decoded.y,
            deltaX, deltaY);

    first = false;
    lastRawX = rawX;
    lastRawY = rawY;
    lastX = decoded.x;
    lastY = decoded.y;
}

static void traceRightStickTransmit(uint32_t packetCount, JoyConSide side, const JoyConReportData& report) {
    if (!g_debugInput) {
        return;
    }

    static bool first = true;
    static int lastRX = 0;
    static int lastRY = 0;
    if (!first && report.stickRX == lastRX && report.stickRY == lastRY) {
        return;
    }

    int deltaX = first ? 0 : int(report.stickRX) - lastRX;
    int deltaY = first ? 0 : int(report.stickRY) - lastRY;
    debugInputLog(
            "[RS-TX]  pkt=%u source=%c reportRS=(%6d,%6d) dtx=(%6d,%6d) pairedLS=(%6d,%6d) T=(%3u,%3u)\n",
            packetCount,
            side == JoyConSide::Right ? 'R' : 'L',
            report.stickRX, report.stickRY,
            deltaX, deltaY,
            report.stickLX, report.stickLY,
            (unsigned)report.triggerL, (unsigned)report.triggerR);

    first = false;
    lastRX = report.stickRX;
    lastRY = report.stickRY;
}


static void flushJSONQueue() {
    if (g_jsonFileRequested) {
        g_jsonStream.flush();
    }
}

// `droppable` marks high-rate snapshots (controller state) that may be
// discarded when the GUI is not keeping up.
// Diagnostic raw-packet capture, started by the "captureIMU" control command.
// One line per input packet: monotonic nanoseconds, side, full packet hex.
// The file is fully buffered and only touched while a capture is running.
static FILE *g_captureFile = nullptr;
// NFC exchanges, for protocol work. Written while the logNFC command has it open.
static FILE *g_nfcLogFile = nullptr;
static uint64_t g_captureEndNanos = 0;

static void capturePacketIfActive(const std::vector<uint8_t>& buffer, JoyConSide side) {
    if (!g_captureFile) return;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now >= g_captureEndNanos) {
        fclose(g_captureFile);
        g_captureFile = nullptr;
        return;
    }
    char line[2 * 96 + 48];
    int length = snprintf(line, sizeof(line), "%llu %c ",
                          (unsigned long long)now, side == JoyConSide::Left ? 'L' : 'R');
    const size_t count = std::min<size_t>(buffer.size(), 96);
    for (size_t i = 0; i < count; i++) {
        length += snprintf(line + length, sizeof(line) - (size_t)length, "%02x", buffer[i]);
    }
    line[length++] = '\n';
    fwrite(line, 1, (size_t)length, g_captureFile);
}

static void emitJSONLine(const std::string& line, bool droppable = false) {
    if (!g_jsonFileRequested) {
        std::cout << line << std::endl;
        return;
    }
    g_jsonStream.emit(line, droppable);
}

static std::string jsonEscape(const char *value) {
    std::string input = value ? value : "";
    std::string output;
    output.reserve(input.size());
    for (char c : input) {
        switch (c) {
            case '\\': output += "\\\\"; break;
            case '"': output += "\\\""; break;
            case '\n': output += "\\n"; break;
            case '\r': output += "\\r"; break;
            case '\t': output += "\\t"; break;
            default: output += c; break;
        }
    }
    return output;
}

void onJoyConStatus(JoyConSide side, const char *status, const char *message, const char *name) {
    if (status && std::strcmp(status, "disconnected") == 0 && g_mouseEmitter) {
        // Drop any held or toggled activation, but keep aiming switched on.
        // This used to turn gyro aiming off whenever either Joy-Con dropped,
        // even the one that was not the gyro source.
        @synchronized (g_mouseEmitter) {
            [g_mouseEmitter clearGyroActivationState];
        }
    }
    if (!g_emitJSON) {
        return;
    }

    const char *sideName = side == JoyConSide::Right ? "right" : "left";
    std::string line = std::string("{")
        + "\"event\":\"controller\","
        + "\"side\":\"" + sideName + "\","
        + "\"status\":\"" + jsonEscape(status) + "\","
        + "\"message\":\"" + jsonEscape(message) + "\","
        + "\"name\":\"" + jsonEscape(name) + "\""
        + "}";
    emitJSONLine(line);
}

void onJoyConTelemetry(JoyConSide side, const char *phase, const char *detail, const char *name) {
    if (g_nfcLogFile && (strncmp(phase, "nfc.", 4) == 0
                         || (strcmp(phase, "command.write") == 0 && strstr(detail, "label=nfc")))) {
        fprintf(g_nfcLogFile, "%.3f %s %s\n",
                clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1.0e9, phase, detail);
    }
    if (!g_emitJSON) {
        return;
    }

    const char *sideName = side == JoyConSide::Right ? "right" : "left";
    std::string line = std::string("{")
        + "\"event\":\"telemetry\","
        + "\"side\":\"" + sideName + "\","
        + "\"phase\":\"" + jsonEscape(phase) + "\","
        + "\"detail\":\"" + jsonEscape(detail) + "\","
        + "\"name\":\"" + jsonEscape(name) + "\""
        + "}";
    emitJSONLine(line);
}

static std::string hexCompact(const std::vector<uint8_t>& bytes) {
    std::ostringstream out;
    out << std::hex << std::uppercase << std::setfill('0');
    for (uint8_t byte : bytes) {
        out << std::setw(2) << static_cast<unsigned>(byte);
    }
    return out.str();
}

static std::vector<uint8_t> bytesFromHex(id value) {
    std::vector<uint8_t> out;
    if (![value isKindOfClass:[NSString class]] || [value length] % 2 != 0) return out;
    const char *text = [value UTF8String];
    for (; text[0] && text[1]; text += 2) {
        if (!isxdigit((unsigned char)text[0]) || !isxdigit((unsigned char)text[1])) return {};
        const char pair[] = {text[0], text[1], 0};
        out.push_back((uint8_t)strtol(pair, nullptr, 16));
    }
    return out;
}

static const char *nfcKindName(NFCReader::EventKind kind) {
    switch (kind) {
        case NFCReader::EventKind::Detected: return "detected";
        case NFCReader::EventKind::Read: return "read";
        case NFCReader::EventKind::Failed: return "failed";
        case NFCReader::EventKind::Identified: return "identified";
        case NFCReader::EventKind::Written: return "written";
        case NFCReader::EventKind::WriteFailed: return "writeFailed";
    }
    return "";
}

void onJoyConNFCEvent(const NFCReader::Event &event) {
    using Kind = NFCReader::EventKind;
    if (g_driverClient && event.kind != Kind::Written && event.kind != Kind::WriteFailed) {
        // Status 0 = reading, 1 = done, 2 = could not be read.
        JoyConNFCReportData report = {};
        report.status = event.kind == Kind::Detected ? 0 : event.kind == Kind::Read ? 1 : 2;
        std::copy_n(event.uid.begin(), std::min(event.uid.size(), sizeof(report.tagId)), report.tagId);
        std::copy_n(event.memory.begin(), std::min(event.memory.size(), sizeof(report.payload)), report.payload);
        [g_driverClient postNFCReport:report];
    }

    if (!g_emitJSON) {
        return;
    }
    emitJSONLine(std::string("{\"event\":\"nfc\",\"side\":\"right\",")
        + "\"kind\":\"" + nfcKindName(event.kind) + "\","
        + "\"protocol\":" + std::to_string(event.protocol) + ","
        + "\"detail\":" + std::to_string(event.detail) + ","
        + "\"partial\":" + (event.partial ? "true" : "false") + ","
        + "\"chip\":\"" + jsonEscape(event.chip.c_str()) + "\","
        + "\"message\":\"" + jsonEscape(event.message.c_str()) + "\","
        + "\"uid\":\"" + hexCompact(event.uid) + "\","
        + "\"signature\":\"" + hexCompact(event.signature) + "\","
        + "\"memory\":\"" + hexCompact(event.memory) + "\"}");
}

void emitDaemonEvent(const char *status, const char *detail) {
    if (!g_emitJSON) {
        return;
    }

    std::string line = std::string("{")
        + "\"event\":\"daemon\","
        + "\"status\":\"" + jsonEscape(status) + "\","
        + "\"detail\":\"" + jsonEscape(detail) + "\""
        + "}";
    emitJSONLine(line);
}

void toggleMouseMode() {
    if (!g_mouseEmitter) return;

    // Cycle joycon2cpp-style: OFF -> FAST -> NORMAL -> SLOW -> OFF.
    g_mouseEmitter.currentMode = (MouseMode)((g_mouseEmitter.currentMode + 1) % 4);

    // Switch the player-LED pattern to mirror the mode, matching
    // joycon2cpp/testapp/src/testapp.cpp lines 990-1006:
    //   OFF    -> LED 1 (0x01)
    //   FAST   -> LED 2 (0x02)
    //   NORMAL -> LED 3 (0x04)
    //   SLOW   -> LED 4 (0x08)
    uint8_t ledPattern = 0x01;
    const char *modeName = "OFF";
    switch (g_mouseEmitter.currentMode) {
        case MouseModeFast:   modeName = "FAST";   ledPattern = 0x02; break;
        case MouseModeNormal: modeName = "NORMAL"; ledPattern = 0x04; break;
        case MouseModeSlow:   modeName = "SLOW";   ledPattern = 0x08; break;
        default: break;
    }
    std::cout << "[Mouse Mode] " << modeName << std::endl;

    if (g_bleManager) {
        [g_bleManager setPlayerLED:ledPattern];
    }
}

static void applySDLOnlyMode(bool enabled) {
    g_sdlOnlyMode = enabled;

    if (!g_driverClient) {
        emitDaemonEvent("sdlOnlyMode", enabled ? "pending=1 driver=missing" : "pending=0 driver=missing");
        return;
    }

    // The client remembers the mode even if the driver is not reachable
    // right now, and applies it when the connection is (re)opened.
    BOOL ok = [g_driverClient setSDLOnlyMode:enabled ? YES : NO];
    if (ok && enabled && g_haveLastGamepadReport) {
        [g_driverClient postGamepadReport:g_lastGamepadReport];
    }

    emitDaemonEvent("sdlOnlyMode", ok
        ? (enabled ? "applied=1" : "applied=0")
        : (enabled ? "failed=1" : "failed=0"));
    std::cout << "[Control] SDL Only Mode " << (enabled ? "ON" : "OFF")
              << (ok ? "" : " (driver rejected)") << std::endl;
}

static void applyFindJoyConMode(bool leftActive, bool rightActive, const char *reason) {
    g_findLeftActive = leftActive;
    g_findRightActive = rightActive;
    g_findShakeStartLeft = 0;
    g_findShakeStartRight = 0;
    g_findHaveLastMotionLeft = false;
    g_findHaveLastMotionRight = false;

    if (g_bleManager) {
        [g_bleManager setFindModeLeft:leftActive ? YES : NO
                                right:rightActive ? YES : NO];
    }

    NSString *detail = [NSString stringWithFormat:@"left=%d right=%d reason=%s",
                                                  leftActive ? 1 : 0,
                                                  rightActive ? 1 : 0,
                                                  reason ? reason : "unknown"];
    emitDaemonEvent("findJoyCon", [detail UTF8String]);
}

static void updateFindShakeStop(JoyConSide side, const MotionData& motion) {
    bool *active = side == JoyConSide::Right ? &g_findRightActive : &g_findLeftActive;
    CFAbsoluteTime *shakeStart = side == JoyConSide::Right ? &g_findShakeStartRight : &g_findShakeStartLeft;
    MotionData *lastMotion = side == JoyConSide::Right ? &g_findLastMotionRight : &g_findLastMotionLeft;
    bool *haveLastMotion = side == JoyConSide::Right ? &g_findHaveLastMotionRight : &g_findHaveLastMotionLeft;
    if (!*active) {
        *haveLastMotion = false;
        *shakeStart = 0;
        return;
    }

    float gyroMagnitude = std::sqrt(motion.gyroX * motion.gyroX +
                                    motion.gyroY * motion.gyroY +
                                    motion.gyroZ * motion.gyroZ);
    float accelMagnitude = std::sqrt(motion.accelX * motion.accelX +
                                     motion.accelY * motion.accelY +
                                     motion.accelZ * motion.accelZ);
    float accelJerk = 0.0f;
    if (*haveLastMotion) {
        float deltaX = motion.accelX - lastMotion->accelX;
        float deltaY = motion.accelY - lastMotion->accelY;
        float deltaZ = motion.accelZ - lastMotion->accelZ;
        accelJerk = std::sqrt(deltaX * deltaX + deltaY * deltaY + deltaZ * deltaZ);
    }
    *lastMotion = motion;
    *haveLastMotion = true;

    // Gyro limits were tuned under the old (~8x low) gyro scale.
    const float gyroScale = static_cast<float>(kGyroLegacyScaleRatio);
    bool strongShake = gyroMagnitude > 125.0f * gyroScale || accelJerk > 0.45f || std::fabs(accelMagnitude - 1.0f) > 0.55f;
    bool mediumShake = gyroMagnitude > 70.0f * gyroScale && accelJerk > 0.18f;
    const bool shaking = strongShake || mediumShake;
    if (!shaking) {
        *shakeStart = 0;
        return;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (*shakeStart == 0) {
        *shakeStart = now;
        return;
    }
    if ((now - *shakeStart) < 1.0) {
        return;
    }

    if (side == JoyConSide::Right) {
        applyFindJoyConMode(g_findLeftActive, false, "shake-right");
    } else {
        applyFindJoyConMode(false, g_findRightActive, "shake-left");
    }
}

static std::string sanitizedRailTarget(NSString *value) {
    if (![value isKindOfClass:[NSString class]]) {
        return "none";
    }
    std::string raw([value UTF8String]);
    static const char *valid[] = {
        "none", "cross", "circle", "square", "triangle",
        "l1", "r1", "l2", "r2",
        "share", "options", "l3", "r3",
        "dpadUp", "dpadDown", "dpadLeft", "dpadRight",
        "home", "capture"
    };
    for (const char *target : valid) {
        if (raw == target) {
            return raw;
        }
    }
    return "none";
}

static void applyRailTarget(const std::string& target, uint32_t& leftButtons, uint32_t& rightButtons) {
    if (target == "cross")         rightButtons |= BTN_RIGHT_X;
    else if (target == "circle")   rightButtons |= BTN_RIGHT_A;
    else if (target == "square")   rightButtons |= BTN_RIGHT_Y;
    else if (target == "triangle") rightButtons |= BTN_RIGHT_B;
    else if (target == "l1")       leftButtons  |= BTN_LEFT_L;
    else if (target == "r1")       rightButtons |= BTN_RIGHT_R;
    else if (target == "l2")       leftButtons  |= BTN_LEFT_ZL;
    else if (target == "r2")       rightButtons |= BTN_RIGHT_ZR;
    else if (target == "share")    leftButtons  |= BTN_LEFT_MINUS;
    else if (target == "options")  rightButtons |= BTN_RIGHT_PLUS;
    else if (target == "l3")       leftButtons  |= BTN_LEFT_L3;
    else if (target == "r3")       rightButtons |= BTN_RIGHT_R3;
    else if (target == "dpadUp")   leftButtons  |= BTN_LEFT_UP;
    else if (target == "dpadDown") leftButtons  |= BTN_LEFT_DOWN;
    else if (target == "dpadLeft") leftButtons  |= BTN_LEFT_LEFT;
    else if (target == "dpadRight") leftButtons |= BTN_LEFT_RIGHT;
    else if (target == "home")     rightButtons |= BTN_RIGHT_HOME;
    else if (target == "capture")  leftButtons  |= BTN_LEFT_CAPTURE;
}

static void applyRailBindingsToReport(uint32_t& leftButtons, uint32_t& rightButtons) {
    bool leftSLPressed = (leftButtons & BTN_LEFT_SLL) != 0;
    bool leftSRPressed = (leftButtons & BTN_LEFT_SRL) != 0;
    bool rightSLPressed = (rightButtons & BTN_RIGHT_SLR) != 0;
    bool rightSRPressed = (rightButtons & BTN_RIGHT_SRR) != 0;

    leftButtons &= ~(BTN_LEFT_SLL | BTN_LEFT_SRL);
    rightButtons &= ~(BTN_RIGHT_SLR | BTN_RIGHT_SRR);

    if (leftSLPressed)  applyRailTarget(g_railBindingLeftSL, leftButtons, rightButtons);
    if (leftSRPressed)  applyRailTarget(g_railBindingLeftSR, leftButtons, rightButtons);
    if (rightSLPressed) applyRailTarget(g_railBindingRightSL, leftButtons, rightButtons);
    if (rightSRPressed) applyRailTarget(g_railBindingRightSR, leftButtons, rightButtons);
}

// Apply one control command from the GUI. Kept as a small dispatch so we
// can extend it later (rumble trigger, re-pair, etc.) without rewriting
// the polling loop.
static void applyControlCommand(NSDictionary *command) {
    NSString *cmd = command[@"cmd"];
    if (![cmd isKindOfClass:[NSString class]]) return;

    if ([cmd isEqualToString:@"setMouseMode"]) {
        if (!g_mouseEmitter) return;
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        int raw = value.intValue;
        if (raw < 0 || raw > 3) return;
        MouseMode target = (MouseMode)raw;
        if (g_mouseEmitter.currentMode == target) {
            emitDaemonEvent("mouseMode", [[NSString stringWithFormat:@"already=%d", raw] UTF8String]);
            return;
        }
        g_mouseEmitter.currentMode = target;
        uint8_t ledPattern = 0x01;
        const char *modeName = "OFF";
        switch (target) {
            case MouseModeFast:   modeName = "FAST";   ledPattern = 0x02; break;
            case MouseModeNormal: modeName = "NORMAL"; ledPattern = 0x04; break;
            case MouseModeSlow:   modeName = "SLOW";   ledPattern = 0x08; break;
            default: break;
        }
        if (g_bleManager) {
            [g_bleManager setPlayerLED:ledPattern];
        }
        emitDaemonEvent("mouseMode",
                        [[NSString stringWithFormat:@"applied=%s (%d)", modeName, raw] UTF8String]);
        std::cout << "[Control] Mouse mode set to " << modeName << std::endl;
    } else if ([cmd isEqualToString:@"toggleMouseMode"]) {
        toggleMouseMode();
    } else if ([cmd isEqualToString:@"setMouseSource"]) {
        if (!g_mouseEmitter) return;
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        int raw = value.intValue;
        if (raw < 0 || raw > 2) return;
        MouseSource target = (MouseSource)raw;
        if (g_mouseEmitter.source == target) {
            emitDaemonEvent("mouseSource",
                            [[NSString stringWithFormat:@"already=%d", raw] UTF8String]);
            return;
        }
        g_mouseEmitter.source = target;
        const char *srcName = "AUTO";
        switch (target) {
            case MouseSourceLeft:  srcName = "LEFT";  break;
            case MouseSourceRight: srcName = "RIGHT"; break;
            default: break;
        }
        emitDaemonEvent("mouseSource",
                        [[NSString stringWithFormat:@"applied=%s (%d)", srcName, raw] UTF8String]);
        std::cout << "[Control] Mouse source set to " << srcName << std::endl;
    } else if ([cmd isEqualToString:@"setPointerMethod"]) {
        if (!g_mouseEmitter) return;
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        int raw = value.intValue;
        if (raw < 0 || raw > 1) return;
        g_mouseEmitter.pointerMethod = (PointerMethod)raw;
        emitDaemonEvent("pointerMethod",
                        [[NSString stringWithFormat:@"applied=%d", raw] UTF8String]);
    } else if ([cmd isEqualToString:@"setGyroMouseSource"]) {
        if (!g_mouseEmitter) return;
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        int raw = value.intValue;
        if (raw < 0 || raw > 2) return;
        g_mouseEmitter.gyroSource = (GyroMouseSource)raw;
        emitDaemonEvent("gyroMouseSource",
                        [[NSString stringWithFormat:@"applied=%d", raw] UTF8String]);
    } else if ([cmd isEqualToString:@"setGyroOutputMode"]) {
        if (!g_mouseEmitter) return;
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        int raw = value.intValue;
        if (raw < 0 || raw > 1) return;
        g_mouseEmitter.gyroOutputMode = (GyroOutputMode)raw;
        emitDaemonEvent("gyroOutputMode",
                        [[NSString stringWithFormat:@"applied=%d", raw] UTF8String]);
    } else if ([cmd isEqualToString:@"setGyroStickSettings"]) {
        if (!g_mouseEmitter) return;
        NSNumber *fullRate = command[@"fullRate"];
        NSNumber *minimumOutput = command[@"minimumOutput"];
        NSNumber *responseCurve = command[@"responseCurve"];
        if ([fullRate isKindOfClass:[NSNumber class]]) {
            g_mouseEmitter.gyroStickFullDeflectionRate = fullRate.doubleValue;
        }
        if ([minimumOutput isKindOfClass:[NSNumber class]]) {
            g_mouseEmitter.gyroStickMinimumOutput = minimumOutput.doubleValue;
        }
        if ([responseCurve isKindOfClass:[NSNumber class]]) {
            g_mouseEmitter.gyroStickResponseCurve = responseCurve.doubleValue;
        }
        NSNumber *style = command[@"style"];
        NSNumber *fullTilt = command[@"fullTilt"];
        if ([style isKindOfClass:[NSNumber class]]) {
            g_mouseEmitter.gyroStickStyle = style.integerValue;
        }
        if ([fullTilt isKindOfClass:[NSNumber class]]) {
            g_mouseEmitter.gyroStickFullTiltAngle = fullTilt.doubleValue;
        }
        emitDaemonEvent("gyroStickSettings", "applied=1");
    } else if ([cmd isEqualToString:@"setGyroAimingEnabled"]) {
        if (!g_mouseEmitter) return;
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        g_mouseEmitter.gyroAimingEnabled = value.boolValue;
        emitDaemonEvent("gyroAiming", value.boolValue ? "enabled=1" : "enabled=0");
    } else if ([cmd isEqualToString:@"captureIMU"]) {
        // {"cmd":"captureIMU","path":"/abs/file","seconds":20}
        NSString *path = command[@"path"];
        NSNumber *seconds = command[@"seconds"];
        if (![path isKindOfClass:[NSString class]] || !path.isAbsolutePath) return;
        if (g_captureFile) { fclose(g_captureFile); g_captureFile = nullptr; }
        const double duration = [seconds isKindOfClass:[NSNumber class]]
            ? std::clamp(seconds.doubleValue, 1.0, 300.0) : 20.0;
        g_captureFile = fopen(path.fileSystemRepresentation, "w");
        if (!g_captureFile) {
            emitDaemonEvent("captureIMU", "failed to open capture file");
            return;
        }
        g_captureEndNanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)(duration * 1.0e9);
        emitDaemonEvent("captureIMU", [[NSString stringWithFormat:@"capturing %.0fs to %@", duration, path] UTF8String]);
    } else if ([cmd isEqualToString:@"calibrateGyro"]) {
        if (!g_mouseEmitter) return;
        [g_mouseEmitter requestGyroCalibration];
        emitDaemonEvent("gyroCalibration", "requested=1");
    } else if ([cmd isEqualToString:@"setGyroActivation"]) {
        if (!g_mouseEmitter) return;
        NSNumber *mode = command[@"mode"];
        NSString *slot1 = command[@"slot1"];
        NSString *slot2 = command[@"slot2"];
        NSString *slot3 = command[@"slot3"];
        NSSet *allowed = [NSSet setWithArray:@[
            @"none", @"dpadUp", @"dpadDown", @"dpadLeft", @"dpadRight",
            @"l", @"zl", @"minus", @"leftStick", @"capture", @"leftSL", @"leftSR",
            @"a", @"b", @"x", @"y", @"r", @"zr", @"plus", @"rightStick",
            @"home", @"chat", @"rightSL", @"rightSR"
        ]];
        if (![mode isKindOfClass:[NSNumber class]]
            || mode.intValue < GyroActivationModeContinuous
            || mode.intValue > GyroActivationModeToggle
            || ![slot1 isKindOfClass:[NSString class]] || ![allowed containsObject:slot1]
            || ![slot2 isKindOfClass:[NSString class]] || ![allowed containsObject:slot2]
            || ![slot3 isKindOfClass:[NSString class]] || ![allowed containsObject:slot3]) {
            emitDaemonEvent("gyroActivation", "applied=0 invalid=1");
            return;
        }
        g_mouseEmitter.gyroActivationMode = (GyroActivationMode)mode.intValue;
        g_mouseEmitter.gyroActivationBinding1 = slot1;
        g_mouseEmitter.gyroActivationBinding2 = slot2;
        g_mouseEmitter.gyroActivationBinding3 = slot3;
        emitDaemonEvent("gyroActivation", "applied=1");
    } else if ([cmd isEqualToString:@"setStickSettings"]) {
        NSNumber *deadzone = command[@"deadzone"];
        NSNumber *sensitivity = command[@"sensitivity"];
        if (![deadzone isKindOfClass:[NSNumber class]] || ![sensitivity isKindOfClass:[NSNumber class]]) return;
        SetStickTuning(deadzone.floatValue, sensitivity.floatValue);
        emitDaemonEvent("stickSettings",
                        [[NSString stringWithFormat:@"deadzone=%.2f sensitivity=%.2f",
                          GetStickDeadzone(), GetStickSensitivity()] UTF8String]);
    } else if ([cmd isEqualToString:@"calibrateSticks"]) {
        ResetStickCalibration();
        g_gamepadResendNeeded = true;
        emitDaemonEvent("stickCalibration", "Recentering: leave both sticks untouched for a moment");
    } else if ([cmd isEqualToString:@"setAutoReconnect"]) {
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]] || !g_bleManager) return;
        [g_bleManager setAutoReconnectEnabled:value.boolValue];
    } else if ([cmd isEqualToString:@"setSDLOnlyMode"]) {
        NSNumber *value = command[@"value"];
        if (![value isKindOfClass:[NSNumber class]]) return;
        applySDLOnlyMode(value.boolValue);
    } else if ([cmd isEqualToString:@"setFindJoyCon"]) {
        NSNumber *left = command[@"left"];
        NSNumber *right = command[@"right"];
        if (![left isKindOfClass:[NSNumber class]] || ![right isKindOfClass:[NSNumber class]]) return;
        applyFindJoyConMode(left.boolValue, right.boolValue, "command");
    } else if ([cmd isEqualToString:@"scanNFC"]) {
        if (!g_bleManager) {
            emitDaemonEvent("nfc", "scan failed: BLE manager missing");
            return;
        }
        BOOL ok = [g_bleManager startNFCScanning];
        emitDaemonEvent("nfc", ok ? "scan started" : "scan waiting for the right Joy-Con");
    } else if ([cmd isEqualToString:@"writeNFC"]) {
        // {"cmd":"writeNFC","uid":"04…","data":"03…"} with data from page 4.
        const std::vector<uint8_t> uid = bytesFromHex(command[@"uid"]);
        const std::vector<uint8_t> data = bytesFromHex(command[@"data"]);
        const BOOL ok = !uid.empty() && !data.empty() && [g_bleManager writeNFCTag:uid userData:data];
        if (ok) {
            emitDaemonEvent("nfc", "write waiting for tag");
        } else {
            NFCReader::Event event;
            event.kind = NFCReader::EventKind::WriteFailed;
            event.uid = uid;
            event.message = "The right Joy-Con is not connected.";
            onJoyConNFCEvent(event);
        }
    } else if ([cmd isEqualToString:@"cancelNFCWrite"]) {
        [g_bleManager cancelNFCWrite];
    } else if ([cmd isEqualToString:@"logNFC"]) {
        // {"cmd":"logNFC","path":"/abs/file"}; without a path the log closes.
        NSString *path = command[@"path"];
        if (g_nfcLogFile) { fclose(g_nfcLogFile); g_nfcLogFile = nullptr; }
        if (![path isKindOfClass:[NSString class]] || !path.isAbsolutePath) return;
        g_nfcLogFile = fopen(path.fileSystemRepresentation, "w");
        if (g_nfcLogFile) setvbuf(g_nfcLogFile, nullptr, _IOLBF, 0);
    } else if ([cmd isEqualToString:@"nfcDiagnostic"]) {
        // {"cmd":"nfcDiagnostic","subcommand":5,"marker":0,"payload":""}
        NSNumber *subcommand = command[@"subcommand"];
        NSNumber *marker = command[@"marker"];
        if (![subcommand isKindOfClass:[NSNumber class]]) return;
        const BOOL ok = [g_bleManager sendNFCDiagnostic:subcommand.unsignedCharValue
                                                 marker:[marker isKindOfClass:[NSNumber class]] ? marker.unsignedCharValue : 0
                                                payload:bytesFromHex(command[@"payload"])];
        if (!ok) emitDaemonEvent("nfc", "diagnostic refused");
    } else if ([cmd isEqualToString:@"stopNFC"]) {
        if (g_bleManager) {
            [g_bleManager stopNFCScanning];
        }
        emitDaemonEvent("nfc", "scan stopped");
    } else if ([cmd isEqualToString:@"setRailBindings"]) {
        NSDictionary *bindings = command[@"bindings"];
        if (![bindings isKindOfClass:[NSDictionary class]]) return;

        g_railBindingLeftSL = sanitizedRailTarget(bindings[@"leftSL"]);
        g_railBindingLeftSR = sanitizedRailTarget(bindings[@"leftSR"]);
        g_railBindingRightSL = sanitizedRailTarget(bindings[@"rightSL"]);
        g_railBindingRightSR = sanitizedRailTarget(bindings[@"rightSR"]);

        emitDaemonEvent("railBindings", "applied=1");
    } else {
        emitDaemonEvent("controlUnknown",
                        [[NSString stringWithFormat:@"unknown cmd=%@", cmd] UTF8String]);
    }
}

static void pollControlFile() {
    if (!g_controlFilePath) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:g_controlFilePath]) {
        g_controlFileOffset = 0;
        return;
    }
    NSError *err = nil;
    NSDictionary *attrs = [fm attributesOfItemAtPath:g_controlFilePath error:&err];
    if (!attrs) return;
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size < g_controlFileOffset) {
        // File was truncated or rotated. Rewind.
        g_controlFileOffset = 0;
    }
    if (size <= g_controlFileOffset) return;

    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:g_controlFilePath];
    if (!fh) return;
    @try {
        [fh seekToFileOffset:g_controlFileOffset];
        NSData *data = [fh readDataToEndOfFile];
        g_controlFileOffset = [fh offsetInFile];
        [fh closeFile];
        if (data.length == 0) return;
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        for (NSString *rawLine in [chunk componentsSeparatedByString:@"\n"]) {
            NSString *line = [rawLine stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (line.length == 0) continue;
            NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
            NSError *jsonErr = nil;
            id obj = [NSJSONSerialization JSONObjectWithData:lineData
                                                     options:0
                                                       error:&jsonErr];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                applyControlCommand((NSDictionary *)obj);
            }
        }
    } @catch (NSException *e) {
        [fh closeFile];
    }
}

static void startControlFilePolling(NSString *path) {
    if (!path) return;
    g_controlFilePath = [path copy];
    // Ensure the file exists so the GUI's append-open doesn't race us, and
    // so we know where the read cursor is.
    if (![[NSFileManager defaultManager] fileExistsAtPath:g_controlFilePath]) {
        [[NSFileManager defaultManager] createFileAtPath:g_controlFilePath
                                                contents:nil
                                              attributes:nil];
    }
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:g_controlFilePath error:nil];
    g_controlFileOffset = [attrs[NSFileSize] unsignedLongLongValue];

    dispatch_queue_t queue = dispatch_get_main_queue();
    g_controlFileTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(g_controlFileTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                              (uint64_t)(0.1 * NSEC_PER_SEC),
                              (uint64_t)(0.02 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(g_controlFileTimer, ^{
        pollControlFile();
    });
    dispatch_resume(g_controlFileTimer);
    emitDaemonEvent("controlFile", [[NSString stringWithFormat:@"path=%@", path] UTF8String]);
}

static void pollRumbleReport() {
    if (!g_driverClient || !g_bleManager) {
        return;
    }

    JoyConRumbleReportData report = {};
    if (![g_driverClient copyLatestRumbleReport:&report]) {
        return;
    }
    if (report.sequence == g_lastRumbleSequence) {
        return;
    }

    g_lastRumbleSequence = report.sequence;
    [g_bleManager setRumbleLowFrequency:report.lowFrequency
                          highFrequency:report.highFrequency];
}

// Runs on the 60 Hz timer. Notices a driver connection that came up late or
// was reopened, tells the GUI, and emits a heartbeat the GUI uses to tell a
// live daemon from a hung one.
static void superviseDriverAndHeartbeat() {
    if (g_driverClient) {
        const NSUInteger generation = g_driverClient.connectionGeneration;
        if (generation != g_lastDriverGeneration) {
            const bool firstConnection = (g_lastDriverGeneration == 0);
            g_lastDriverGeneration = generation;
            g_gamepadResendNeeded = true;
            emitDaemonEvent("driverReady",
                            firstConnection ? "Connected to VirtualJoyConDriver"
                                            : "Reconnected to VirtualJoyConDriver");
        }
    }

    if (++g_heartbeatTicks % 300 == 0) {   // every 5 s
        const uint64_t dropped = g_jsonStream.droppedLines();
        char detail[160];
        snprintf(detail, sizeof(detail), "packets=%u driver=%d droppedLines=%llu",
                 g_state.packetCount,
                 (g_driverClient && g_driverClient.isRunning) ? 1 : 0,
                 (unsigned long long)dropped);
        emitDaemonEvent("heartbeat", detail);
    }
}

// Called for each packet; only those of the Joy-Con that stands for the pair
// are passed on. A Joy-Con that is used as a mouse is no part of the gamepad.
static void sendDualSenseMotion(JoyConSide side) {
    static MotionGate gate;
    if (!g_driverClient || !g_mouseEmitter) {
        return;
    }
    MotionData left, right;
    double leftTime = 0, rightTime = 0;
    const bool leftUsable = [g_mouseEmitter copyMotion:&left timestamp:&leftTime forSide:JoyConSide::Left]
        && ![g_mouseEmitter isSideMouseOwned:JoyConSide::Left];
    const bool rightUsable = [g_mouseEmitter copyMotion:&right timestamp:&rightTime forSide:JoyConSide::Right]
        && ![g_mouseEmitter isSideMouseOwned:JoyConSide::Right];
    if (side != ChooseDualSenseMotionSide(g_mouseEmitter.gyroSource == GyroMouseSourceLeft, leftUsable, rightUsable)
        || !(side == JoyConSide::Left ? leftUsable : rightUsable)) {
        return;
    }
    MotionData motion = side == JoyConSide::Left ? left : right;
    const double time = side == JoyConSide::Left ? leftTime : rightTime;
    const MotionGate::Result result = gate.update(motion, time);
    if (result == MotionGate::kSkip) {
        return;
    }
    if (result == MotionGate::kSendAtRest) {
        motion.gyroX = motion.gyroY = motion.gyroZ = 0;
    }
    const DualSenseMotion counts = ToDualSenseMotion(motion);
    JoyConMotionReportData report = {};
    memcpy(report.gyro, counts.gyro, sizeof(report.gyro));
    memcpy(report.accel, counts.accel, sizeof(report.accel));
    report.timestamp = static_cast<uint32_t>(static_cast<uint64_t>(time * 1e6));
    [g_driverClient postMotionReport:report];
}

static void sendSDLOnlyKeepalive() {
    if (!g_sdlOnlyMode || !g_enableGamepad || !g_driverClient || !g_haveLastGamepadReport) {
        return;
    }
    [g_driverClient postGamepadReport:g_lastGamepadReport];
}

static void startRumblePolling() {
    if (g_rumblePollTimer) {
        return;
    }

    dispatch_queue_t queue = dispatch_get_main_queue();
    g_rumblePollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(g_rumblePollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 16666667ULL),
                              16666667ULL,
                              4000000ULL);
    dispatch_source_set_event_handler(g_rumblePollTimer, ^{
        pollRumbleReport();
        sendSDLOnlyKeepalive();
        superviseDriverAndHeartbeat();
        // Push out any event lines that were queued while the GUI was behind.
        flushJSONQueue();
    });
    dispatch_resume(g_rumblePollTimer);
}

void printControllerState() {
    if (g_emitJSON) {
        return;
    }

    // Throttle output to once per 100ms
    if (g_lastPrintTime && [[NSDate date] timeIntervalSinceDate:g_lastPrintTime] < 0.1) {
        return;
    }
    g_lastPrintTime = [NSDate date];
    
    std::cout << "\r";
    std::cout << "BTN:0x" << std::hex << std::setw(6) << std::setfill('0') << g_state.buttons << std::dec << " ";
    std::cout << "L:(" << std::setw(6) << g_state.leftStick.x << "," << std::setw(6) << g_state.leftStick.y << ") ";
    
    if (g_state.rightStick.x != 0 || g_state.rightStick.y != 0) {
        std::cout << "R:(" << std::setw(6) << g_state.rightStick.x << "," << std::setw(6) << g_state.rightStick.y << ") ";
    }
    
    std::cout << "T:(" << std::setw(3) << (int)g_state.triggerL << "," << std::setw(3) << (int)g_state.triggerR << ") ";
    std::cout << "BAT:" << std::fixed << std::setprecision(2) << g_state.battery.voltage << "V ";
    
    if (g_mouseEmitter && g_mouseEmitter.currentMode != MouseModeOff) {
        const char *modeChars[] = {"", "S", "N", "F"};
        std::cout << "[MOUSE:" << modeChars[g_mouseEmitter.currentMode] << "] ";
    }
    
    std::cout << "#" << g_state.packetCount << std::flush;
}

void printDetailedState() {
    if (g_emitJSON) {
        return;
    }

    std::cout << "\n========== Joy-Con State ==========\n";
    std::cout << "Packet #" << g_state.packetCount << "\n\n";
    std::cout << "Buttons: 0x" << std::hex << g_state.buttons << std::dec << "\n";
    
    std::cout << "\nSticks:\n";
    std::cout << "  Left:  X=" << g_state.leftStick.x << " Y=" << g_state.leftStick.y << "\n";
    std::cout << "  Right: X=" << g_state.rightStick.x << " Y=" << g_state.rightStick.y << "\n";
    
    std::cout << "\nMotion (IMU):\n";
    // Print whichever side pushed the most recent packet. The per-side
    // slots above keep Left and Right separate for the JSON emitter; for
    // the human-readable dump we show the side we just received from so
    // the readout tracks the controller the user is moving.
    const MotionData &motion =
        g_state.lastSide == JoyConSide::Right ? g_state.motionRight : g_state.motionLeft;
    std::cout << "  Gyro:  X=" << std::fixed << std::setprecision(2) << motion.gyroX
              << "° Y=" << motion.gyroY << "° Z=" << motion.gyroZ << "°/s\n";
    std::cout << "  Accel: X=" << motion.accelX
              << "G Y=" << motion.accelY << "G Z=" << motion.accelZ << "G\n";
    
    std::cout << "\nMouse:\n";
    std::cout << "  Delta: X=" << g_state.mouse.deltaX << " Y=" << g_state.mouse.deltaY << "\n";
    std::cout << "  Distance: " << g_state.mouse.distance << "\n";
    
    std::cout << "\nTriggers:\n";
    std::cout << "  L=" << (int)g_state.triggerL << " R=" << (int)g_state.triggerR << "\n";
    
    std::cout << "\nBattery:\n";
    std::cout << "  Voltage: " << g_state.battery.voltage << "V\n";
    std::cout << "  Current: " << g_state.battery.current << "mA\n";
    std::cout << "  Controller temp: " << g_state.battery.temperature << "°C\n";
    
    std::cout << "===================================\n\n";
}

static uint8_t makeHIDDpad(bool up, bool down, bool left, bool right) {
    if (up && right) return 1;
    if (up && left) return 7;
    if (down && right) return 3;
    if (down && left) return 5;
    if (up) return 0;
    if (down) return 4;
    if (left) return 6;
    if (right) return 2;
    return 8;
}

static void printJSONState(const std::vector<uint8_t>& buffer, JoyConSide side, uint32_t sideButtons) {
    if (!g_emitJSON) {
        return;
    }

    const CFAbsoluteTime lastJSONTime = side == JoyConSide::Right
        ? g_lastJSONRightTime : g_lastJSONLeftTime;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (lastJSONTime > 0 && now - lastJSONTime < kJSONStateIntervalSeconds) {
        return;
    }
    if (side == JoyConSide::Right) {
        g_lastJSONRightTime = now;
    } else {
        g_lastJSONLeftTime = now;
    }

    const char *sideName = side == JoyConSide::Right ? "right" : "left";
    StickData sideStick = side == JoyConSide::Right ? g_state.rightStick : g_state.leftStick;
    // Match the per-side MotionData slot so a state line for the Left Joy-Con
    // only reports the Left IMU (and vice versa). Without this, the UI saw
    // the same gyro/accel trio for both controllers, which is the "wonky 3D
    // cube that doesn't match the physical Joy-Con" symptom.
    const MotionData &sideMotion = side == JoyConSide::Right ? g_state.motionRight : g_state.motionLeft;
    const MouseData &sideMouse = side == JoyConSide::Right ? g_state.mouseRight : g_state.mouseLeft;
    const BatteryData &sideBattery = side == JoyConSide::Right ? g_state.batteryRight : g_state.batteryLeft;
    int mouseMode = g_mouseEmitter ? (int)g_mouseEmitter.currentMode : 0;
    int mouseSource = g_mouseEmitter ? (int)g_mouseEmitter.source : 0;
    const char *mouseActive = g_mouseEmitter && g_mouseEmitter.lastActiveSide == JoyConSide::Left ? "left" : "right";
    int pointerMethod = g_mouseEmitter ? (int)g_mouseEmitter.pointerMethod : 0;
    int gyroMouseSource = g_mouseEmitter ? (int)g_mouseEmitter.gyroSource : 0;
    int gyroOutputMode = g_mouseEmitter ? (int)g_mouseEmitter.gyroOutputMode : 0;
    int gyroActivationMode = g_mouseEmitter
        ? (int)g_mouseEmitter.gyroActivationMode
        : (int)GyroActivationModeHold;
    double gyroStickFullRate = g_mouseEmitter ? g_mouseEmitter.gyroStickFullDeflectionRate : 180.0;
    double gyroStickMinimumOutput = g_mouseEmitter ? g_mouseEmitter.gyroStickMinimumOutput : 0.12;
    double gyroStickResponseCurve = g_mouseEmitter ? g_mouseEmitter.gyroStickResponseCurve : 1.0;
    bool gyroAimingEnabled = g_mouseEmitter && g_mouseEmitter.isGyroAimingEnabled;
    bool gyroOutputActive = g_mouseEmitter && g_mouseEmitter.isGyroOutputActive;
    bool gyroCalibrating = g_mouseEmitter && g_mouseEmitter.isGyroCalibrating;
    const char *gyroActiveSource = g_mouseEmitter ? [g_mouseEmitter.gyroActiveSourceName UTF8String] : "none";
    const char *gyroActivationSlot1 = g_mouseEmitter ? [g_mouseEmitter.gyroActivationBinding1 UTF8String] : "zl";
    const char *gyroActivationSlot2 = g_mouseEmitter ? [g_mouseEmitter.gyroActivationBinding2 UTF8String] : "none";
    const char *gyroActivationSlot3 = g_mouseEmitter ? [g_mouseEmitter.gyroActivationBinding3 UTF8String] : "none";

    const OrientationTracker orientation = g_mouseEmitter
        ? [g_mouseEmitter orientationForSide:side] : OrientationTracker();

    StickData outputRightStick = g_state.rightStick;
    if (g_enableGamepad && g_haveLastGamepadReport) {
        outputRightStick.x = g_lastGamepadReport.stickRX;
        outputRightStick.y = g_lastGamepadReport.stickRY;
    }

    std::ostringstream out;
    out << "{"
        << "\"event\":\"state\","
        << "\"side\":\"" << sideName << "\","
        << "\"packetCount\":" << g_state.packetCount << ","
        << "\"packetSize\":" << buffer.size() << ","
        << "\"buttons\":" << sideButtons << ","
        << "\"leftButtons\":" << g_state.leftButtons << ","
        << "\"rightButtons\":" << g_state.rightButtons << ","
        << "\"stickX\":" << sideStick.x << ","
        << "\"stickY\":" << sideStick.y << ","
        << "\"leftStickX\":" << g_state.leftStick.x << ","
        << "\"leftStickY\":" << g_state.leftStick.y << ","
        << "\"rightStickX\":" << g_state.rightStick.x << ","
        << "\"rightStickY\":" << g_state.rightStick.y << ","
        // What the virtual gamepad actually received for the right stick:
        // the physical stick plus any gyro contribution. The UI's Combined
        // Output card shows this, so gyro-to-stick aiming is visible there.
        << "\"outputRightStickX\":" << outputRightStick.x << ","
        << "\"outputRightStickY\":" << outputRightStick.y << ","
        << "\"gyroX\":" << sideMotion.gyroX << ","
        << "\"gyroY\":" << sideMotion.gyroY << ","
        << "\"gyroZ\":" << sideMotion.gyroZ << ","
        << "\"accelX\":" << sideMotion.accelX << ","
        << "\"accelY\":" << sideMotion.accelY << ","
        << "\"accelZ\":" << sideMotion.accelZ << ","
        // Body-to-world quaternion; all zero until tracking has started.
        << "\"orientationW\":" << (orientation.valid() ? orientation.w() : 0.0) << ","
        << "\"orientationX\":" << (orientation.valid() ? orientation.x() : 0.0) << ","
        << "\"orientationY\":" << (orientation.valid() ? orientation.y() : 0.0) << ","
        << "\"orientationZ\":" << (orientation.valid() ? orientation.z() : 0.0) << ","
        << "\"mouseX\":" << sideMouse.deltaX << ","
        << "\"mouseY\":" << sideMouse.deltaY << ","
        << "\"mouseDistance\":" << sideMouse.distance << ","
        << "\"batteryVoltage\":" << sideBattery.voltage << ","
        << "\"batteryCurrent\":" << sideBattery.current << ","
        << "\"batteryTemperature\":" << sideBattery.temperature << ","
        << "\"controllerTemperature\":" << sideBattery.temperature << ","
        << "\"batteryPercentage\":" << sideBattery.percentage << ","
        << "\"batteryChargeStatus\":" << (int)sideBattery.chargeStatus << ","
        << "\"batteryVoltageValid\":" << (sideBattery.voltageValid ? "true" : "false") << ","
        << "\"batteryCurrentValid\":" << (sideBattery.currentValid ? "true" : "false") << ","
        << "\"controllerTemperatureValid\":" << (sideBattery.temperatureValid ? "true" : "false") << ","
        << "\"triggerL\":" << (int)g_state.triggerL << ","
        << "\"triggerR\":" << (int)g_state.triggerR << ","
        << "\"mouseMode\":" << mouseMode << ","
        << "\"mouseSource\":" << mouseSource << ","
        << "\"mouseActiveSide\":\"" << mouseActive << "\","
        << "\"pointerMethod\":" << pointerMethod << ","
        << "\"gyroMouseSource\":" << gyroMouseSource << ","
        << "\"gyroOutputMode\":" << gyroOutputMode << ","
        << "\"gyroActivationMode\":" << gyroActivationMode << ","
        << "\"gyroStickFullRate\":" << gyroStickFullRate << ","
        << "\"gyroStickMinimumOutput\":" << gyroStickMinimumOutput << ","
        << "\"gyroStickResponseCurve\":" << gyroStickResponseCurve << ","
        << "\"gyroAimingEnabled\":" << (gyroAimingEnabled ? "true" : "false") << ","
        << "\"gyroOutputActive\":" << (gyroOutputActive ? "true" : "false") << ","
        << "\"gyroCalibrating\":" << (gyroCalibrating ? "true" : "false") << ","
        << "\"gyroActiveSource\":\"" << gyroActiveSource << "\","
        << "\"gyroActivationSlot1\":\"" << gyroActivationSlot1 << "\","
        << "\"gyroActivationSlot2\":\"" << gyroActivationSlot2 << "\","
        << "\"gyroActivationSlot3\":\"" << gyroActivationSlot3 << "\""
        << "}";
    emitJSONLine(out.str(), /*droppable=*/true);
}

void onJoyConData(const std::vector<uint8_t>& buffer, JoyConSide side) {
    capturePacketIfActive(buffer, side);
    g_state.packetCount++;
    g_state.lastSide = side;
    g_state.isLeftJoyCon = (side == JoyConSide::Left);
    
    uint32_t sideButtons = ExtractButtonState(buffer, side);
    if (side == JoyConSide::Left) {
        g_state.leftButtons = sideButtons;
        g_state.leftStick = DecodeJoystick(buffer, JoyConSide::Left, JoyConOrientation::Upright);

        // [BLE->DEC L] Fires only when dpad or left-stick bucket actually
        // changes. dpad bucket = the 4 dpad bits isolated from the rest of
        // the button word; without this key the log would still fire on
        // every face-button press and drown out the signal we want.
        if (g_debugInput) {
            static uint32_t lastDpadBits = ~0u;
            static int lastLX = INT32_MAX, lastLY = INT32_MAX;
            uint32_t dpadBits = sideButtons & 0x00000F; // bits 0..3 = D/U/R/L
            if (dpadBits != lastDpadBits || g_state.leftStick.x != lastLX || g_state.leftStick.y != lastLY) {
                bool u = dpadBits & 0x2, d = dpadBits & 0x1, l = dpadBits & 0x8, r = dpadBits & 0x4;
                debugInputLog(
                        "[BLE->DEC L] btn=0x%06x dpad=%c%c%c%c  LS=(%6d,%6d)\n",
                        sideButtons,
                        u ? 'U' : '.', d ? 'D' : '.', l ? 'L' : '.', r ? 'R' : '.',
                        g_state.leftStick.x, g_state.leftStick.y);
                lastDpadBits = dpadBits;
                lastLX = g_state.leftStick.x;
                lastLY = g_state.leftStick.y;
            }
        }
    } else {
        g_state.rightButtons = sideButtons;
        // Switch 2 per-side BLE packet: right Joy-Con stick lives at
        // [13..15] with the X/Y nibble layout swapped vs the left side.
        // See the extended comment in DecodeJoystick for the nibble map.
        g_state.rightStick = DecodeJoystick(buffer, JoyConSide::Right, JoyConOrientation::Upright);

        // Right-stick-only trace: raw packet bytes, unpacked 12-bit values,
        // final decoded stick, and per-line decoded deltas. This is cleaner
        // than the broad [HID-TX] line when isolating physical right-stick
        // movement from buttons, left stick, and trigger noise.
        traceRightStickDecode(buffer, g_state.packetCount, g_state.rightStick);
    }

    g_state.buttons = sideButtons;
    // Write motion into the per-side slot. The JSON emitter below picks the
    // matching slot so gyroX/gyroY/gyroZ for the left packet never bleed
    // into the right controller's telemetry row and vice versa.
    if (side == JoyConSide::Left) {
        g_state.motionLeft = DecodeMotion(buffer, side);
        updateFindShakeStop(side, g_state.motionLeft);
        g_state.mouseLeft  = DecodeMouse(buffer);
        g_state.mouse      = g_state.mouseLeft;
    } else {
        g_state.motionRight = DecodeMotion(buffer, side);
        updateFindShakeStop(side, g_state.motionRight);
        g_state.mouseRight  = DecodeMouse(buffer);
        g_state.mouse       = g_state.mouseRight;
    }
    MotionData sideMotion = side == JoyConSide::Left ? g_state.motionLeft : g_state.motionRight;
    StickData gyroStick = side == JoyConSide::Left ? g_state.leftStick : g_state.rightStick;
    if (g_mouseEmitter) {
        [g_mouseEmitter processGyroMotion:sideMotion
                                    side:side
                             buttonState:sideButtons
                            stickReading:gyroStick
                            deviceMillis:(buffer.size() >= 4
                                ? (uint32_t)buffer[0] | ((uint32_t)buffer[1] << 8)
                                  | ((uint32_t)buffer[2] << 16) | ((uint32_t)buffer[3] << 24)
                                : 0)];
    }
    g_state.battery = DecodeBattery(buffer);
    if (side == JoyConSide::Left) {
        g_state.batteryLeft = g_state.battery;
    } else {
        g_state.batteryRight = g_state.battery;
    }
    auto triggers = DecodeAnalogTriggers(buffer);
    // Only update the trigger for the side that sent this packet.
    // Otherwise a left packet (with 0 at offset 0x3D) would zero out
    // triggerR on every left-side frame, causing rapid flicker when R
    // is held on the right Joy-Con.
    if (side == JoyConSide::Left) {
        g_state.triggerL = triggers.first;
    } else {
        g_state.triggerR = triggers.second;
    }
    
    // joycon2cpp: only the Right Joy-Con / Joy-Con 2 has a Chat (C) button,
    // and that button is the *only* trigger for mouse mode. On the left
    // Joy-Con we do nothing here — Capture remains a normal gamepad button.
    if (side == JoyConSide::Right
        && (!g_mouseEmitter || g_mouseEmitter.pointerMethod == PointerMethodOptical)) {
        static bool wasChatPressed = false;
        bool chatPressed = (sideButtons & 0x000040) != 0;
        if (chatPressed && !wasChatPressed) {
            toggleMouseMode();
        }
        wasChatPressed = chatPressed;
    }

    // Mouse mode: feed the raw packet to the emitter so it can decide
    // (based on its `source` setting + per-side distance) whether to
    // consume this packet as a mouse event.
    //
    // IMPORTANT: the emitter mutates `workingBuffer` to suppress the
    // HID bits it consumed. We want those suppressions to land on the
    // gamepad report ONLY — the UI JSON must still report the real
    // button state so the on-screen gamepad visualisation works. So we
    // build two derived button/stick values:
    //
    //   sideButtonsForGamepad / sideStickForGamepad → fed to DS4/HID
    //   g_state.rightButtons / g_state.rightStick   → untouched, UI sees them
    std::vector<uint8_t> workingBuffer = buffer;
    uint32_t sideButtonsForGamepad = sideButtons;
    StickData sideStickForGamepad  = (side == JoyConSide::Right)
                                        ? g_state.rightStick
                                        : g_state.leftStick;
    // Always feed the emitter — even when mouse mode is Off — so it can
    // keep its per-side surface tracking up to date and drive the "Active"
    // badge in the GUI. The emitter short-circuits internally if the mode
    // is Off (returns NO, buffer untouched) so the gamepad path is unaffected.
    if (g_mouseEmitter) {
        StickData sideStick = sideStickForGamepad;
        uint16_t sideDistance = (side == JoyConSide::Right)
                                  ? g_state.mouseRight.distance
                                  : g_state.mouseLeft.distance;
        BOOL consumed = [g_mouseEmitter processBuffer:workingBuffer
                                                 side:side
                                          buttonState:sideButtons
                                         stickReading:sideStick
                                        mouseDistance:sideDistance];
        if (consumed) {
            // Only the gamepad-path values get the stripped data.
            sideButtonsForGamepad = ExtractButtonState(workingBuffer, side);
            sideStickForGamepad   = DecodeJoystick(workingBuffer, side, JoyConOrientation::Upright);
        }
    }

    if (g_enableGamepad && g_driverClient) {
        // Build the DS4/HID report using the STRIPPED side buttons/stick
        // so the virtual gamepad doesn't also see the mouse clicks and
        // cursor-drive stick tilts. The UI/telemetry path below still
        // uses g_state.{left,right}Buttons which are the real values.
        uint32_t leftButtonsForReport  = g_state.leftButtons;
        uint32_t rightButtonsForReport = g_state.rightButtons;
        StickData leftStickForReport   = g_state.leftStick;
        StickData rightStickForReport  = g_state.rightStick;
        uint8_t triggerLForReport = g_state.triggerL;
        uint8_t triggerRForReport = g_state.triggerR;
        if (side == JoyConSide::Left) {
            leftButtonsForReport = sideButtonsForGamepad;
            leftStickForReport   = sideStickForGamepad;
        } else {
            rightButtonsForReport = sideButtonsForGamepad;
            rightStickForReport   = sideStickForGamepad;
        }

        // When mouse mode owns a Joy-Con on a surface, remove that half from
        // the virtual controller entirely. Lifting it rejoins the pair because
        // isSideMouseOwned flips false as soon as distance becomes non-zero.
        if (g_mouseEmitter && [g_mouseEmitter isSideMouseOwned:JoyConSide::Left]) {
            leftButtonsForReport = 0;
            leftStickForReport = { 0, 0, 0, 0 };
            triggerLForReport = 0;
        }
        if (g_mouseEmitter && [g_mouseEmitter isSideMouseOwned:JoyConSide::Right]) {
            rightButtonsForReport = 0;
            rightStickForReport = { 0, 0, 0, 0 };
            triggerRForReport = 0;
        }

        const StickData physicalRightStick = rightStickForReport;
        if (g_mouseEmitter) {
            rightStickForReport =
                [g_mouseEmitter composeGyroRightStickWithPhysical:rightStickForReport];
        }

        applyRailBindingsToReport(leftButtonsForReport, rightButtonsForReport);

        bool up    = leftButtonsForReport & 0x0002;
        bool down  = leftButtonsForReport & 0x0001;
        bool left  = leftButtonsForReport & 0x0008;
        bool right = leftButtonsForReport & 0x0004;

        struct JoyConReportData report;
        report.buttons = [DriverKitClient convertButtonsToHID:leftButtonsForReport
                                                 rightButtons:rightButtonsForReport
                                                       dpadUp:up
                                                     dpadDown:down
                                                     dpadLeft:left
                                                    dpadRight:right];
        report.dpad = makeHIDDpad(up, down, left, right);
        report.stickLX = leftStickForReport.x;
        report.stickLY = leftStickForReport.y;
        report.stickRX = rightStickForReport.x;
        report.stickRY = rightStickForReport.y;
        report.triggerL = triggerLForReport;
        report.triggerR = triggerRForReport;
        g_lastGamepadReport = report;
        g_haveLastGamepadReport = true;

        // Only send a new HID report when something actually changed.
        // Without this gate we fire ~132 reports/sec (66 Hz per side),
        // and some games interpret each report-with-button-set as a new
        // press event rather than a held state — causing R1/ZR/face
        // buttons to appear to fire repeatedly while held.
        static JoyConReportData lastSentReport = {};
        bool inputChanged =
               report.buttons  != lastSentReport.buttons
            || report.dpad     != lastSentReport.dpad
            || report.stickLX  != lastSentReport.stickLX
            || report.stickLY  != lastSentReport.stickLY
            || report.stickRX  != lastSentReport.stickRX
            || report.stickRY  != lastSentReport.stickRY
            || report.triggerL != lastSentReport.triggerL
            || report.triggerR != lastSentReport.triggerR;
        bool reportChanged = inputChanged || g_gamepadResendNeeded;

        if (reportChanged) {
            // Only remember the report as sent if the driver took it. A
            // failed post used to be recorded as sent, so a button could
            // stay stuck (or never register) until the state changed again.
            if ([g_driverClient postGamepadReport:report]) {
                lastSentReport = report;
                g_gamepadResendNeeded = false;
            } else {
                g_gamepadResendNeeded = true;
            }
            if (inputChanged) {
                [g_driverClient declareUserActivity];
            }
        }

        if (reportChanged) {
            traceRightStickTransmit(g_state.packetCount, side, report);
        }

        sendDualSenseMotion(side);

        // [GYRO] One line per packet while gyro aiming is selected: the ZL bit
        // exactly as the left Joy-Con last sent it, whether activation counts
        // it as held, the gyro's own stick contribution, the physical right
        // stick, and what went to the driver. Separates "L2 really dropped",
        // "activation misread it" and "gyro leaked without L2".
        if (g_debugInput && g_mouseEmitter
            && g_mouseEmitter.pointerMethod == PointerMethodGyro) {
            const GyroDebugState gyro = [g_mouseEmitter gyroDebugState];
            // Decoded IMU of the packet's own Joy-Con: deg/s with the current
            // scale, and accel in G. Rotating the Joy-Con moves gravity in
            // the accel reading, which pins down the true gyro scale.
            const MotionData &imu = side == JoyConSide::Right ? g_state.motionRight : g_state.motionLeft;
            debugInputLog(
                    "[GYRO] t=%.3f pkt=%c rawZL=%d held=%llx enabled=%d active=%d cal=%d "
                    "gyro=(%+.3f,%+.3f) phys=(%6d,%6d) sent=(%6d,%6d) posted=%d "
                    "imu=(%+.3f,%+.3f,%+.3f|%+.4f,%+.4f,%+.4f)\n",
                    CFAbsoluteTimeGetCurrent(),
                    side == JoyConSide::Right ? 'R' : 'L',
                    (g_state.leftButtons & 0x000080) ? 1 : 0,
                    (unsigned long long)gyro.pressedBindings,
                    gyro.aimingEnabled ? 1 : 0,
                    gyro.outputActive ? 1 : 0,
                    gyro.calibrating ? 1 : 0,
                    gyro.gyroStickX, gyro.gyroStickY,
                    physicalRightStick.x, physicalRightStick.y,
                    report.stickRX, report.stickRY,
                    reportChanged ? 1 : 0,
                    imu.gyroX, imu.gyroY, imu.gyroZ,
                    imu.accelX, imu.accelY, imu.accelZ);
        }

        // [HID-TX] Fires only when we actually sent a new report (same
        // gate as the dedup check above). Shows the full button word,
        // hat, sticks, and triggers so you can verify the whole pipeline.
        // For right-stick work, grep RS-DEC/RS-TX instead; those lines are
        // dedicated to the physical right stick and its outgoing report.
        if (g_debugInput && reportChanged) {
            bool bU = report.buttons & (1u << 12);
            bool bD = report.buttons & (1u << 13);
            bool bL = report.buttons & (1u << 14);
            bool bR = report.buttons & (1u << 15);
            debugInputLog(
                    "[HID-TX] btn=0x%05x dpadBits=%c%c%c%c hat=%u "
                    "LS=(%6d,%6d) RS=(%6d,%6d) T=(%3u,%3u)\n",
                    report.buttons,
                    bU ? 'U' : '.', bD ? 'D' : '.', bL ? 'L' : '.', bR ? 'R' : '.',
                    (unsigned)report.dpad,
                    report.stickLX, report.stickLY,
                    report.stickRX, report.stickRY,
                    (unsigned)report.triggerL, (unsigned)report.triggerR);
        }
    }
    
    printJSONState(buffer, side, sideButtons);

    if (g_showDetailedOutput && g_state.packetCount % 60 == 0) {
        printDetailedState();
    } else {
        printControllerState();
    }
}

void printUsage() {
    std::cout << "\n╔════════════════════════════════════════════════════════╗\n";
    std::cout << "║         JoyCon2Mac Daemon - Composite DriverKit       ║\n";
    std::cout << "╚════════════════════════════════════════════════════════╝\n\n";
}

// Set on the main queue by the SIGTERM/SIGINT handler; main()'s run loop
// checks it after every pass.
static bool g_shutdownRequested = false;
static pid_t g_parentPid = 0;

// Disconnects the Joy-Cons and the virtual gamepad, then lets main()'s run
// loop exit. Runs on the main queue; safe to call more than once.
static void requestShutdown(const char *reason) {
    if (g_shutdownRequested) return;
    std::cout << "\n[Daemon] Shutdown requested (" << reason << "). Disconnecting Joy-Cons...\n";
    emitDaemonEvent("shutdownRequested", reason);
    if (g_rumblePollTimer) {
        dispatch_source_cancel(g_rumblePollTimer);
        g_rumblePollTimer = nullptr;
    }
    if (g_bleManager) {
        [g_bleManager setRumbleLowFrequency:0 highFrequency:0];
        [g_bleManager disconnect];
    }
    if (g_driverClient) {
        [g_driverClient stop];
    }
    g_shutdownRequested = true;
    CFRunLoopStop(CFRunLoopGetMain());
}

static NSMutableArray *g_shutdownSources = nil;

static void retainShutdownSource(dispatch_source_t source) {
    if (!g_shutdownSources) {
        g_shutdownSources = [NSMutableArray array];
    }
    [g_shutdownSources addObject:source];
}

static void installShutdownHandler(int signalNumber) {
    signal(signalNumber, SIG_IGN);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, signalNumber, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
        requestShutdown("signal received");
    });
    dispatch_resume(source);
    retainShutdownSource(source);
}

// The GUI launches the daemon through Launch Services, so the daemon is not
// its child and outlived it whenever the GUI quit, crashed or was force-quit,
// holding both Joy-Cons. Watch the GUI's pid and shut down when it goes.
static void watchParentProcess(pid_t parentPid) {
    if (parentPid <= 0) return;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)parentPid,
                                                      DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    if (!source) {
        // The pid is already gone (or invalid): the GUI is not there.
        dispatch_async(dispatch_get_main_queue(), ^{ requestShutdown("app not running"); });
        return;
    }
    dispatch_source_set_event_handler(source, ^{
        requestShutdown("app exited");
    });
    dispatch_resume(source);
    retainShutdownSource(source);
    // Covers the GUI exiting between launching us and the source arming.
    if (kill(parentPid, 0) != 0 && errno == ESRCH) {
        dispatch_async(dispatch_get_main_queue(), ^{ requestShutdown("app exited"); });
    }
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            std::string arg = argv[i];
            if (arg == "-v" || arg == "--verbose") g_showDetailedOutput = true;
            else if (arg == "--json") g_emitJSON = true;
            else if (arg == "--json-file" && i + 1 < argc) {
                g_emitJSON = true;
                g_jsonFileRequested = true;
                const char *jsonPath = argv[++i];
                g_jsonOutputPath = [NSString stringWithUTF8String:jsonPath];
                g_jsonStream.setPath(jsonPath);
            }
            else if (arg == "--control-file" && i + 1 < argc) {
                // Path must come from the GUI, which creates the file inside
                // Application Support/JoyCon2Mac and passes the same path we
                // pass to --json-file. Store for post-init wiring.
                g_controlFilePath = [NSString stringWithUTF8String:argv[++i]];
            }
            else if (arg == "--parent-pid" && i + 1 < argc) {
                g_parentPid = (pid_t)atoi(argv[++i]);
            }
            else if (arg == "-h" || arg == "--help") { printUsage(); return 0; }
            else if (arg == "--no-gamepad") g_enableGamepad = false;
            else if (arg == "--debug-input") g_debugInput = true;
            else if (arg == "--no-debug-input") g_debugInput = false;
            else if (arg == "--sdl-only") g_sdlOnlyMode = true;
        }

        signal(SIGPIPE, SIG_IGN);

        // This helper is a background-only app, so macOS will App Nap it:
        // timers get coalesced and the process is deprioritised, which shows
        // up as input that lags or never lands after the machine has sat
        // idle. Declare the work latency-critical for the life of the
        // process. Idle system sleep is still allowed.
        g_inputActivity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep
                                      | NSActivityLatencyCritical)
                              reason:@"Forwarding Joy-Con input to the virtual HID device"];
        if (g_debugInput && g_jsonOutputPath) {
            NSString *traceNSPath = [[g_jsonOutputPath stringByDeletingLastPathComponent]
                                      stringByAppendingPathComponent:@"input-trace.log"];
            g_debugInputFile = fopen(traceNSPath.UTF8String, "a");
            if (g_debugInputFile) {
                setvbuf(g_debugInputFile, nullptr, _IOLBF, 0);
            }
        }
        
        printUsage();
        emitDaemonEvent("started", "joycon2mac daemon main entered");
        if (g_debugInput) {
            if (g_debugInputFile) {
                fprintf(stderr, "[debug-input] tracing on; tail -f "
                                "~/Library/Application\\ Support/JoyCon2Mac/input-trace.log\n");
            } else {
                fprintf(stderr, "[debug-input] tracing on (stderr only; --json-file not set)\n");
            }
        }
        
        PairingManager *pairingManager = [PairingManager sharedManager];
        NSString *localMAC = [pairingManager getLocalBluetoothAddress];
        if (localMAC) std::cout << "Local Bluetooth MAC: " << [localMAC UTF8String] << "\n";
        
        // Initialize DriverKit client
        g_driverClient = [[DriverKitClient alloc] init];
        if ([g_driverClient startWithSDLOnlyMode:g_sdlOnlyMode ? YES : NO]) {
            std::cout << "✓ Connected to DriverKit Extension\n";
            applySDLOnlyMode(g_sdlOnlyMode);
            // "driverReady" is emitted by superviseDriverAndHeartbeat().
        } else {
            std::cout << "✗ DriverKit Extension not available yet; will keep retrying\n";
            emitDaemonEvent("driverMissing", "VirtualJoyConDriver not loaded yet; retrying every second");
        }
        g_mouseEmitter = [[MouseEmitter alloc] initWithDriverClient:g_driverClient];
        if (g_jsonOutputPath) {
            [g_mouseEmitter loadGyroCalibrationFromPath:
                [[g_jsonOutputPath stringByDeletingLastPathComponent]
                    stringByAppendingPathComponent:@"gyro-calibration.txt"]];
        }

        // Now that g_mouseEmitter + g_bleManager exist, hook up the GUI
        // control channel if a path was passed. Polls at 10 Hz on the main
        // queue, so mouse-mode changes show up within ~100ms.
        if (g_controlFilePath) {
            startControlFilePolling(g_controlFilePath);
        }
        
        std::cout << "Starting BLE manager...\n\n";
        
        BLEManager *bleManager = [[BLEManager alloc] init];
        g_bleManager = bleManager;
        [bleManager setDataCallback:onJoyConData];
        [bleManager setStatusCallback:onJoyConStatus];
        [bleManager setTelemetryCallback:onJoyConTelemetry];
        [bleManager setNFCCallback:onJoyConNFCEvent];
        startRumblePolling();
        installShutdownHandler(SIGTERM);
        installShutdownHandler(SIGINT);
        watchParentProcess(g_parentPid);
        
        std::cout << "Waiting for Bluetooth to power on...\n";
        // -[NSRunLoop run] never returns: CFRunLoopStop only ends the current
        // pass and it starts another, so SIGTERM disconnected the Joy-Cons but
        // left the process alive until something sent SIGKILL. Run one pass
        // at a time and leave once the shutdown handler sets the flag. The
        // port keeps the loop from returning at once if no other source is
        // attached yet.
        NSPort *keepAlivePort = [NSMachPort port];
        [[NSRunLoop currentRunLoop] addPort:keepAlivePort forMode:NSDefaultRunLoopMode];
        while (!g_shutdownRequested) {
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                         beforeDate:[NSDate distantFuture]];
            }
        }
        
        if (g_rumblePollTimer) {
            dispatch_source_cancel(g_rumblePollTimer);
            g_rumblePollTimer = nullptr;
        }
        if (g_driverClient) {
            [g_driverClient stop];
        }
        emitDaemonEvent("exiting", "run loop stopped");
        flushJSONQueue();
        g_jsonStream.close();
        if (g_debugInputFile) {
            fclose(g_debugInputFile);
            g_debugInputFile = nullptr;
        }
    }
    return 0;
}
