import SwiftUI

struct MouseView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    // The form is settings and status, so it reads the low-rate store and is
    // rebuilt when a setting changes rather than on every packet. The one
    // truly live part, the optical readout, is its own small view below.
    @EnvironmentObject var controllerStore: ControllerOverviewStore
    @AppStorage("mouse.gyroOutputMode") private var gyroOutputModeRaw = GyroOutputMode.mouse.rawValue
    @AppStorage("mouse.gyroStickFullRate") private var gyroStickFullRate = 180.0
    @AppStorage("mouse.gyroStickMinimumOutput") private var gyroStickMinimumOutput = 0.12
    @AppStorage("mouse.gyroStickResponseCurve") private var gyroStickResponseCurve = 1.0
    // 0 = tilt holds the stick, 1 = stick follows turn speed.
    @AppStorage("mouse.gyroStickStyle") private var gyroStickStyle = 0
    @AppStorage("mouse.gyroStickFullTilt") private var gyroStickFullTilt = 20.0

    private var leftController: ControllerState? {
        controllerStore.controllers.first(where: { $0.side == "left" })
    }
    private var rightController: ControllerState? {
        controllerStore.controllers.first(where: { $0.side == "right" })
    }
    // Source / mode live on the first controller. Any controller works —
    // the daemon is the authority, the `controllers[*].mouseSource` field
    // is just a mirror and both rows get updated together when the user
    // changes the picker.
    private var mouseMode: MouseMode {
        controllerStore.controllers.first?.mouseMode ?? .normal
    }
    private var mouseSource: MouseSource {
        controllerStore.controllers.first?.mouseSource ?? .auto
    }
    private var activeSide: String {
        controllerStore.controllers.first?.mouseActiveSide ?? "right"
    }
    private var pointerMethod: PointerMethod {
        controllerStore.controllers.first?.pointerMethod ?? .optical
    }
    private var gyroSource: GyroMouseSource {
        controllerStore.controllers.first?.gyroMouseSource ?? .fused
    }
    private var gyroOutputMode: GyroOutputMode {
        GyroOutputMode(rawValue: gyroOutputModeRaw) ?? .mouse
    }
    private var gyroEnabled: Bool {
        controllerStore.controllers.first?.gyroAimingEnabled ?? false
    }
    private var gyroOutputActive: Bool {
        controllerStore.controllers.first?.gyroOutputActive ?? false
    }
    private var gyroCalibrating: Bool {
        controllerStore.controllers.first?.gyroCalibrating ?? true
    }
    private var gyroActiveSource: String {
        controllerStore.controllers.first?.gyroActiveSource ?? "none"
    }
    private var gyroActivationMode: GyroActivationMode {
        controllerStore.controllers.first?.gyroActivationMode ?? .hold
    }
    private var gyroActivationSlot1: GyroActivationBinding {
        controllerStore.controllers.first?.gyroActivationSlot1 ?? .zl
    }
    private var gyroActivationSlot2: GyroActivationBinding {
        controllerStore.controllers.first?.gyroActivationSlot2 ?? .none
    }
    private var gyroActivationSlot3: GyroActivationBinding {
        controllerStore.controllers.first?.gyroActivationSlot3 ?? .none
    }

    // A settings-style pane, so it is a grouped Form: the system draws the
    // section surfaces and control styling. No custom glass in the content
    // layer; the one pane-level action lives in the glass toolbar (see
    // PaneActions in MainWindow).
    var body: some View {
        Form {
            pointerSection

            if pointerMethod == .optical {
                opticalSourceSection
            } else {
                gyroSection
                gyroActivationSection
            }

            buttonMappingSection
            liveSection
        }
        .formStyle(.grouped)
    }

    private var pointerSection: some View {
        Section {
            Picker("Input", selection: Binding<PointerMethod>(
                get: { pointerMethod },
                set: { daemonBridge.setPointerMethod($0) }
            )) {
                Text("Optical").tag(PointerMethod.optical)
                Text("Gyro Aiming").tag(PointerMethod.gyroAiming)
            }
            .pickerStyle(.segmented)

            if pointerMethod == .optical || gyroOutputMode == .mouse {
                // Binding goes directly through setMouseMode() which forwards
                // to the daemon's control channel. Picker tag ordering matches
                // the daemon-authoritative enum (OFF / FAST / NORMAL / SLOW).
                Picker("Speed", selection: Binding<MouseMode>(
                    get: { mouseMode },
                    set: { daemonBridge.setMouseMode($0) }
                )) {
                    Text("Off").tag(MouseMode.off)
                    Text("Slow").tag(MouseMode.slow)
                    Text("Normal").tag(MouseMode.normal)
                    Text("Fast").tag(MouseMode.fast)
                }
                .pickerStyle(.segmented)
            }
        } header: {
            Text("Pointer")
        } footer: {
            if pointerMethod == .optical || gyroOutputMode == .mouse {
                footnote(pointerMethod == .optical
                         ? "Press Chat (C) on the Right Joy-Con to cycle modes."
                         : "The selected preset controls free-air pointer speed.")
            }
        }
    }

    private var opticalSourceSection: some View {
        Section {
            Picker("Source", selection: Binding<MouseSource>(
                get: { mouseSource },
                set: { daemonBridge.setMouseSource($0) }
            )) {
                Text("Auto").tag(MouseSource.auto)
                Text("Left Joy-Con").tag(MouseSource.left)
                Text("Right Joy-Con").tag(MouseSource.right)
            }
            .pickerStyle(.segmented)

            // Shows which Joy-Con is currently being used as the mouse right
            // now (in Auto it flips whenever the other one is placed on a
            // surface).
            LabeledContent("Active") {
                StatusBadge(title: activeSide.capitalized,
                            color: activeSide == "left" ? .blue : .green)
            }

            // Per-side surface read-out. distance==0 means the Joy-Con
            // is touching a surface; distance>0 (~12) means it's
            // airborne at that distance. Auto adopts whichever side has
            // distance==0 consistently.
            LabeledContent("Surface") {
                HStack(spacing: 8) {
                    surfaceBadge(side: "left", distance: leftController?.mouseDistance ?? 0)
                    surfaceBadge(side: "right", distance: rightController?.mouseDistance ?? 0)
                }
            }
        } header: {
            Text("Optical Source")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                footnote("Auto picks whichever Joy-Con is resting on a surface (distance == 0). Switch sides any time without unpairing — the optical baseline resets on every switch so the cursor won't jump.")
                footnote("Hold L + ZL or R + ZR on the active optical Joy-Con while moving it to invoke system swipes: left/right changes Spaces, up opens Mission Control, and down opens App Expose.")
            }
        }
    }

    private func surfaceBadge(side: String, distance: Int16) -> some View {
        // Byte 0x17 is the optical sensor's distance reading. Zero means
        // the Joy-Con is physically touching a surface (distance = 0);
        // a non-zero value (~12) means it's airborne at that distance.
        let onSurface = distance == 0
        return StatusBadge(
            title: "\(side.capitalized) · \(onSurface ? "on surface" : "airborne") (d=\(distance))",
            color: onSurface ? .green : .secondary
        )
    }

    private var gyroSection: some View {
        Section {
            LabeledContent("Status") {
                StatusBadge(title: gyroStatusText,
                            color: gyroOutputActive ? .green : (gyroEnabled ? .orange : .secondary),
                            systemImage: gyroStatusIcon)
            }

            Picker("Source", selection: Binding<GyroMouseSource>(
                get: { gyroSource },
                set: { daemonBridge.setGyroMouseSource($0) }
            )) {
                Text("Fused").tag(GyroMouseSource.fused)
                Text("Left Joy-Con").tag(GyroMouseSource.left)
                Text("Right Joy-Con").tag(GyroMouseSource.right)
            }
            .pickerStyle(.segmented)

            Picker("Output", selection: Binding<GyroOutputMode>(
                get: { gyroOutputMode },
                set: {
                    gyroOutputModeRaw = $0.rawValue
                    daemonBridge.setGyroOutputMode($0)
                }
            )) {
                Text("Mouse Cursor").tag(GyroOutputMode.mouse)
                Text("Right Stick").tag(GyroOutputMode.rightStick)
            }
            .pickerStyle(.segmented)

            if gyroOutputMode == .rightStick {
                Picker("Stick Follows", selection: Binding<Int>(
                    get: { gyroStickStyle },
                    set: {
                        gyroStickStyle = $0
                        applyGyroStickSettings()
                    }
                )) {
                    Text("Tilt").tag(0)
                    Text("Turn Speed").tag(1)
                }
                .pickerStyle(.segmented)
                if gyroStickStyle == 0 {
                    sliderRow("Full Stick Tilt",
                              value: $gyroStickFullTilt, in: 5...60, step: 1,
                              display: "\(Int(gyroStickFullTilt))°")
                } else {
                    sliderRow("Full Stick Rate",
                              value: $gyroStickFullRate, in: 30...720, step: 10,
                              display: "\(Int(gyroStickFullRate)) deg/s")
                }
                sliderRow("Minimum Output",
                          value: $gyroStickMinimumOutput, in: 0...0.5, step: 0.01,
                          display: gyroStickMinimumOutput.formatted(.number.precision(.fractionLength(2))))
                sliderRow("Response Curve",
                          value: $gyroStickResponseCurve, in: 0.25...4, step: 0.05,
                          display: gyroStickResponseCurve.formatted(.number.precision(.fractionLength(2))))
            }

            LabeledContent("Calibration") {
                Button {
                    daemonBridge.calibrateGyroPointer()
                } label: {
                    Label("Calibrate", systemImage: "scope")
                }
            }
        } header: {
            Text("Gyro Aiming")
        } footer: {
            footnote(gyroOutputMode == .mouse
                     ? "Hold the selected Joy-Con still while calibrating. Rotation moves the pointer; stopping rotation stops it."
                     : (gyroStickStyle == 0
                        ? "Gyro aiming is added to the physical right stick. Where the Joy-Con points when aiming starts is center; tilt away to push the stick and hold the tilt to keep it there."
                        : "Gyro aiming is added to the physical right stick. Turning the Joy-Con pushes the stick; it returns to center when you stop turning."))
        }
    }

    private var gyroActivationSection: some View {
        Section {
            Picker("Mode", selection: Binding<GyroActivationMode>(
                get: { gyroActivationMode },
                set: { applyGyroActivation(mode: $0) }
            )) {
                ForEach(GyroActivationMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if gyroActivationMode != .continuous {
                activationBindingPicker("Primary", selection: Binding(
                    get: { gyroActivationSlot1 },
                    set: { applyGyroActivation(slot1: $0) }
                ))
                activationBindingPicker("Secondary", selection: Binding(
                    get: { gyroActivationSlot2 },
                    set: { applyGyroActivation(slot2: $0) }
                ))
                activationBindingPicker("Tertiary", selection: Binding(
                    get: { gyroActivationSlot3 },
                    set: { applyGyroActivation(slot3: $0) }
                ))
            }
        } header: {
            Text("Activation")
        } footer: {
            footnote(gyroActivationHelpText)
        }
    }

    private func sliderRow(_ title: String,
                           value: Binding<Double>,
                           in range: ClosedRange<Double>,
                           step: Double,
                           display: String) -> some View {
        let snapped = Binding<Double>(
            get: { value.wrappedValue },
            set: {
                value.wrappedValue = $0
                applyGyroStickSettings()
            }
        ).snapped(to: step)

        return LabeledContent(title) {
            HStack(spacing: 12) {
                Slider(value: snapped, in: range)
                    .labelsHidden()
                    .frame(minWidth: 160, idealWidth: 240, maxWidth: 280)
                Text(display)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 72, alignment: .trailing)
            }
        }
    }

    private func activationBindingPicker(_ title: String,
                                         selection: Binding<GyroActivationBinding>) -> some View {
        Picker(title, selection: selection) {
            ForEach(GyroActivationBinding.allCases) { binding in
                Text(binding.label).tag(binding)
            }
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func applyGyroActivation(mode: GyroActivationMode? = nil,
                                     slot1: GyroActivationBinding? = nil,
                                     slot2: GyroActivationBinding? = nil,
                                     slot3: GyroActivationBinding? = nil) {
        daemonBridge.setGyroActivation(
            mode: mode ?? gyroActivationMode,
            slot1: slot1 ?? gyroActivationSlot1,
            slot2: slot2 ?? gyroActivationSlot2,
            slot3: slot3 ?? gyroActivationSlot3
        )
    }

    private var gyroActivationButtonSummary: String {
        let labels = [gyroActivationSlot1, gyroActivationSlot2, gyroActivationSlot3]
            .filter { $0 != .none }
            .map(\.label)
        return labels.isEmpty ? "a configured button" : labels.joined(separator: " or ")
    }

    private var gyroActivationHelpText: String {
        switch gyroActivationMode {
        case .continuous:
            return "Gyro output remains active whenever Gyro Aiming is started."
        case .hold:
            return "Hold \(gyroActivationButtonSummary) to activate gyro output. The buttons still pass through to games."
        case .toggle:
            return "Press \(gyroActivationButtonSummary) to toggle gyro output. The buttons still pass through to games."
        }
    }

    private func applyGyroStickSettings() {
        daemonBridge.setGyroStickSettings(
            fullRate: gyroStickFullRate,
            minimumOutput: gyroStickMinimumOutput,
            responseCurve: gyroStickResponseCurve,
            style: gyroStickStyle,
            fullTilt: gyroStickFullTilt
        )
    }

    private var gyroStatusText: String {
        if !controllerStore.controllers.contains(where: { $0.isConnected }) {
            return "Waiting for Joy-Con"
        }
        if gyroCalibrating { return "Calibrating" }
        if !gyroEnabled { return "Stopped" }
        if gyroOutputActive { return "Active: \(gyroActiveSource.capitalized)" }
        switch gyroActivationMode {
        case .continuous: return "Starting"
        case .hold: return "Waiting for Hold"
        case .toggle: return "Ready to Toggle"
        }
    }

    private var gyroStatusIcon: String {
        if gyroCalibrating { return "circle.dotted" }
        if gyroOutputActive { return "scope" }
        return gyroEnabled ? "hand.raised.fill" : "pause.circle"
    }

    private var buttonMappingSection: some View {
        Section("Button Mapping") {
            // Mapping depends on which side is the active mouse.
            // joycon2cpp's right layout: R = Left-click, ZR = Right-click, R3 = Middle-click.
            // Matching left layout: L = Left, ZL = Right, L3 = Middle.
            if pointerMethod == .gyroAiming && gyroSource == .fused {
                mappingRow(from: "L / R", to: "Left Click")
                mappingRow(from: "ZL / ZR", to: "Right Click")
                mappingRow(from: "L3 / R3", to: "Middle Click")
            } else {
                let isLeftMouse = pointerMethod == .gyroAiming
                    ? gyroSource == .left
                    : activeSide == "left"
                mappingRow(from: isLeftMouse ? "L" : "R", to: "Left Click")
                mappingRow(from: isLeftMouse ? "ZL" : "ZR", to: "Right Click")
                mappingRow(from: isLeftMouse ? "L3" : "R3", to: "Middle Click")
                if pointerMethod == .optical {
                    mappingRow(from: "Joystick Y", to: "Scroll Wheel")
                    mappingRow(from: "Joystick X ± edge", to: "Forward / Back")
                }
            }
        }
    }

    private func mappingRow(from source: String, to target: String) -> some View {
        LabeledContent(source) {
            Text(target)
        }
    }

    private var liveSection: some View {
        Section("Live Sensor") {
            if pointerMethod == .gyroAiming {
                LabeledContent("Gyro Pointer") {
                    StatusBadge(title: gyroEnabled ? "Active" : "Paused",
                                color: gyroEnabled ? .green : .secondary,
                                systemImage: "scope")
                }
                LabeledContent("Source", value: gyroActiveSource.capitalized)
            } else if (activeSide == "left" ? leftController : rightController) != nil {
                LabeledContent("Optical Sensor", value: activeSide.capitalized)
                OpticalLiveReadout(side: activeSide)
                footnote("Move the active Joy-Con over a surface to test.")
            } else {
                Text("No controller connected")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Live optical-sensor numbers. Observes the 30 Hz store by itself so that
/// only this row is redrawn at that rate, not the whole form.
private struct OpticalLiveReadout: View {
    let side: String
    @EnvironmentObject private var liveStore: ControllerStore
    @Environment(\.isActivePane) private var isActivePane

    var body: some View {
        // Skips the redraw entirely while the pane is hidden.
        Memo([isActivePane ? AnyHashable(liveStore.revision) : AnyHashable(false), side]) {
            readout
        }
        .equatable()
    }

    private var readout: some View {
        let controller = liveStore.controllers.first { $0.side == side }
        return HStack(spacing: 0) {
            cell(label: "ΔX", value: controller.map { "\($0.mouseX)" } ?? "–")
            Divider()
            cell(label: "ΔY", value: controller.map { "\($0.mouseY)" } ?? "–")
            Divider()
            cell(label: "Distance", value: controller.map { "\($0.mouseDistance)" } ?? "–")
        }
        .padding(.vertical, 6)
    }

    private func cell(label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.title2.weight(.medium))
                .monospacedDigit()
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    MouseView()
        .environmentObject(DaemonBridge.shared)
        .environmentObject(DaemonBridge.shared.controllerStore)
        .environmentObject(DaemonBridge.shared.overviewStore)
        .frame(width: 800, height: 600)
}
