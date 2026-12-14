import SwiftUI

struct GamepadView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    @EnvironmentObject var controllerStore: ControllerStore
    @AppStorage("railBinding.leftSL") private var leftSLBinding = RailBindingTarget.none.rawValue
    @AppStorage("railBinding.leftSR") private var leftSRBinding = RailBindingTarget.none.rawValue
    @AppStorage("railBinding.rightSL") private var rightSLBinding = RailBindingTarget.none.rawValue
    @AppStorage("railBinding.rightSR") private var rightSRBinding = RailBindingTarget.none.rawValue
    @State private var captureSource: RailButtonSource?
    @State private var captureNeedsRelease = false
    @Environment(\.isActivePane) private var isActivePane

    private var leftController: ControllerState? {
        controllerStore.controllers.first { $0.side == "left" }
    }

    private var rightController: ControllerState? {
        controllerStore.controllers.first { $0.side == "right" }
    }

    private var primaryController: ControllerState? {
        leftController ?? rightController ?? controllerStore.controllers.first
    }

    private var leftButtons: UInt32 {
        leftController?.leftButtons ?? primaryController?.leftButtons ?? 0
    }

    private var rightButtons: UInt32 {
        rightController?.rightButtons ?? primaryController?.rightButtons ?? 0
    }

    private var leftStick: (x: Int16, y: Int16) {
        (leftController?.leftStickX ?? primaryController?.leftStickX ?? 0,
         leftController?.leftStickY ?? primaryController?.leftStickY ?? 0)
    }

    private var rightStick: (x: Int16, y: Int16) {
        // Show what the game receives (physical stick + gyro aiming), falling
        // back to the physical stick when no gamepad report is being sent.
        let source = rightController ?? primaryController
        return (source?.outputRightStickX ?? source?.rightStickX ?? 0,
                source?.outputRightStickY ?? source?.rightStickY ?? 0)
    }

    private var triggerL: UInt8 {
        leftController?.triggerL ?? primaryController?.triggerL ?? 0
    }

    private var triggerR: UInt8 {
        rightController?.triggerR ?? primaryController?.triggerR ?? 0
    }

    var body: some View {
        Group {
            if primaryController == nil {
                emptyState
            } else {
                // While the pane is hidden the key is constant, so nothing
                // below is redrawn however busy the controller is.
                Memo([isActivePane ? AnyHashable(controllerStore.revision) : AnyHashable(false),
                      daemonBridge.findingLeftJoyCon, daemonBridge.findingRightJoyCon,
                      leftSLBinding, leftSRBinding, rightSLBinding, rightSRBinding,
                      captureSource?.rawValue ?? ""]) {
                    // body runs on every controller sample. Each section is
                    // keyed on exactly what it draws, so an idle controller (or a
                    // press that only affects one section) redraws next to nothing.
                    DetailPage {
                        Memo([leftButtons, rightButtons, leftStick.x, leftStick.y, rightStick.x, rightStick.y]) {
                            controllerSurface
                        }
                        .equatable()

                        Memo([leftButtons & 0x00C0, rightButtons & 0x00C000, triggerL, triggerR]) {
                            shoulderSection
                        }
                        .equatable()

                        Memo([leftController != nil, rightController != nil,
                              daemonBridge.findingLeftJoyCon, daemonBridge.findingRightJoyCon]) {
                            findControls
                        }
                        .equatable()

                        Memo([leftButtons & 0x0030, rightButtons & 0x003000,
                              leftSLBinding, leftSRBinding, rightSLBinding, rightSRBinding,
                              captureSource?.rawValue ?? ""]) {
                            railButtons
                        }
                        .equatable()

                        Memo([leftButtons & 0x2900, rightButtons & 0x000016]) {
                            systemButtons
                        }
                        .equatable()
                    }
                }
                .equatable()
            }
        }
        .transaction { transaction in
            transaction.animation = nil
        }
        .onAppear {
            syncRailBindings()
        }
        .onChange(of: buttonSnapshotKey) { _ in
            handleCaptureUpdate()
        }
        .onChange(of: leftSLBinding) { _ in syncRailBindings() }
        .onChange(of: leftSRBinding) { _ in syncRailBindings() }
        .onChange(of: rightSLBinding) { _ in syncRailBindings() }
        .onChange(of: rightSRBinding) { _ in syncRailBindings() }
    }

    private var emptyState: some View {
        EmptyState("No Controller Connected",
                   systemImage: "gamecontroller",
                   message: "Connect a Joy-Con 2 to see the combined gamepad report.")
    }

    private var controllerSurface: some View {
        Card("Combined Output") {
            PacketSummary()
        } content: {
            HStack(alignment: .center, spacing: 42) {
                VStack(spacing: 18) {
                    dpad
                    StickIndicator(
                        title: "Left Stick",
                        x: leftStick.x,
                        y: leftStick.y,
                        color: .blue
                    )
                }

                Spacer(minLength: 42)
                    .frame(maxWidth: 200)

                VStack(spacing: 18) {
                    faceButtons
                    StickIndicator(
                        title: "Right Stick",
                        x: rightStick.x,
                        y: rightStick.y,
                        color: .green
                    )
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
            .well()
        }
    }

    // Content-layer controls: standard bordered buttons on a card. Glass is
    // kept for the toolbar and for controls that float over content.
    private var findControls: some View {
        Card(findStatusText, systemImage: "dot.radiowaves.left.and.right") {
            HStack(spacing: 8) {
                Button("Left") {
                    daemonBridge.setFindJoyCon(left: true, right: false)
                }
                .disabled(leftController == nil)

                Button("Right") {
                    daemonBridge.setFindJoyCon(left: false, right: true)
                }
                .disabled(rightController == nil)

                Button("Both") {
                    daemonBridge.setFindJoyCon(left: true, right: true)
                }
                .disabled(leftController == nil && rightController == nil)

                Button("Stop", role: .cancel) {
                    daemonBridge.setFindJoyCon(left: false, right: false)
                }
                .disabled(!daemonBridge.findingLeftJoyCon && !daemonBridge.findingRightJoyCon)
            }
        } content: {
            Text("Plays a sound on the selected Joy-Con so you can locate it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var dpad: some View {
        VStack(spacing: 5) {
            ButtonIndicator(isPressed: leftButtons & 0x0002 != 0, label: "↑")
            HStack(spacing: 5) {
                ButtonIndicator(isPressed: leftButtons & 0x0008 != 0, label: "←")
                Color.clear.frame(width: 34, height: 34)
                ButtonIndicator(isPressed: leftButtons & 0x0004 != 0, label: "→")
            }
            ButtonIndicator(isPressed: leftButtons & 0x0001 != 0, label: "↓")
        }
    }

    private var faceButtons: some View {
        VStack(spacing: 5) {
            ButtonIndicator(isPressed: rightButtons & 0x000200 != 0, label: "X", color: .blue)
            HStack(spacing: 5) {
                ButtonIndicator(isPressed: rightButtons & 0x000100 != 0, label: "Y", color: .green)
                Color.clear.frame(width: 34, height: 34)
                ButtonIndicator(isPressed: rightButtons & 0x000800 != 0, label: "A", color: .red)
            }
            ButtonIndicator(isPressed: rightButtons & 0x000400 != 0, label: "B", color: .yellow)
        }
    }

    private var shoulderSection: some View {
        HStack(alignment: .top, spacing: 16) {
            ShoulderGroup(
                title: "Left Shoulder",
                primaryLabel: "L",
                primaryPressed: leftButtons & 0x0040 != 0,
                secondaryLabel: "ZL",
                secondaryPressed: leftButtons & 0x0080 != 0,
                triggerValue: triggerL
            )

            ShoulderGroup(
                title: "Right Shoulder",
                primaryLabel: "R",
                primaryPressed: rightButtons & 0x004000 != 0,
                secondaryLabel: "ZR",
                secondaryPressed: rightButtons & 0x008000 != 0,
                triggerValue: triggerR
            )
        }
    }

    private var railButtons: some View {
        Card("Side Rail Buttons") {
            if let captureSource {
                StatusBadge(title: "Press a button to bind \(captureSource.title)",
                            color: .orange,
                            systemImage: "record.circle")
            }
        } content: {
            HStack(spacing: 12) {
                ButtonIndicator(isPressed: leftButtons & 0x0020 != 0, label: "SL L", color: .purple)
                ButtonIndicator(isPressed: leftButtons & 0x0010 != 0, label: "SR L", color: .purple)
                ButtonIndicator(isPressed: rightButtons & 0x002000 != 0, label: "SL R", color: .blue)
                ButtonIndicator(isPressed: rightButtons & 0x001000 != 0, label: "SR R", color: .blue)
            }

            VStack(spacing: 0) {
                ForEach(RailButtonSource.allCases) { source in
                    Divider()
                    railBindingRow(source)
                        .padding(.vertical, 8)
                }
            }
        }
    }

    private func railBindingRow(_ source: RailButtonSource) -> some View {
        let target = RailBindingTarget(rawValue: bindingValue(for: source)) ?? .none
        return HStack(spacing: 10) {
            ButtonIndicator(isPressed: source.isPressed(leftButtons: leftButtons, rightButtons: rightButtons),
                            label: source.shortLabel,
                            color: source.sideColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(source.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(target.displayName)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button {
                beginCapture(for: source)
            } label: {
                Label(captureSource == source ? "Listening" : "Bind",
                      systemImage: captureSource == source ? "record.circle" : "arrow.triangle.2.circlepath")
            }

            Button {
                setBinding(.none, for: source)
            } label: {
                Label("Clear", systemImage: "xmark")
            }
            .disabled(target == .none)
        }
    }

    private var systemButtons: some View {
        Card("System Buttons") {
            HStack(spacing: 12) {
                ButtonIndicator(isPressed: leftButtons & 0x0100 != 0, label: "−", color: .gray)
                ButtonIndicator(isPressed: rightButtons & 0x000002 != 0, label: "+", color: .gray)
                ButtonIndicator(isPressed: leftButtons & 0x2000 != 0, label: "CAP", color: .gray)
                ButtonIndicator(isPressed: rightButtons & 0x000010 != 0, label: "HOME", color: .gray)
                ButtonIndicator(isPressed: leftButtons & 0x0800 != 0, label: "L3", color: .gray)
                ButtonIndicator(isPressed: rightButtons & 0x000004 != 0, label: "R3", color: .gray)
            }
        }
    }

    private var findStatusText: String {
        switch (daemonBridge.findingLeftJoyCon, daemonBridge.findingRightJoyCon) {
        case (true, true): return "Finding both Joy-Cons"
        case (true, false): return "Finding left Joy-Con"
        case (false, true): return "Finding right Joy-Con"
        case (false, false): return "Find Joy-Con"
        }
    }

    private var buttonSnapshotKey: String {
        "\(leftButtons):\(rightButtons)"
    }

    private var railBindingsPayload: [String: String] {
        [
            "leftSL": leftSLBinding,
            "leftSR": leftSRBinding,
            "rightSL": rightSLBinding,
            "rightSR": rightSRBinding
        ]
    }

    private func bindingValue(for source: RailButtonSource) -> String {
        switch source {
        case .leftSL: return leftSLBinding
        case .leftSR: return leftSRBinding
        case .rightSL: return rightSLBinding
        case .rightSR: return rightSRBinding
        }
    }

    private func setBinding(_ target: RailBindingTarget, for source: RailButtonSource) {
        switch source {
        case .leftSL: leftSLBinding = target.rawValue
        case .leftSR: leftSRBinding = target.rawValue
        case .rightSL: rightSLBinding = target.rawValue
        case .rightSR: rightSRBinding = target.rawValue
        }
    }

    private func syncRailBindings() {
        daemonBridge.setRailBindings(railBindingsPayload)
    }

    private func beginCapture(for source: RailButtonSource) {
        captureSource = source
        captureNeedsRelease = RailBindingTarget.detect(leftButtons: leftButtons, rightButtons: rightButtons) != nil
        handleCaptureUpdate()
    }

    private func handleCaptureUpdate() {
        guard let source = captureSource else { return }
        let target = RailBindingTarget.detect(leftButtons: leftButtons, rightButtons: rightButtons)
        if captureNeedsRelease {
            if target == nil {
                captureNeedsRelease = false
            }
            return
        }
        guard let target else { return }
        setBinding(target, for: source)
        captureSource = nil
        captureNeedsRelease = false
    }
}

/// Per-side packet totals. They change with every packet, so this reads the
/// low-rate store instead of dragging the whole surface card along at 30 Hz.
private struct PacketSummary: View {
    @EnvironmentObject private var overview: ControllerOverviewStore

    var body: some View {
        let left = overview.controllers.first { $0.side == "left" }
        let right = overview.controllers.first { $0.side == "right" }
        Text("\(left.map { "L \($0.packetCount)" } ?? "L missing") · \(right.map { "R \($0.packetCount)" } ?? "R missing")")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }
}

private enum RailButtonSource: String, CaseIterable, Identifiable {
    case leftSL
    case leftSR
    case rightSL
    case rightSR

    var id: String { rawValue }

    var title: String {
        switch self {
        case .leftSL: return "Left SL"
        case .leftSR: return "Left SR"
        case .rightSL: return "Right SL"
        case .rightSR: return "Right SR"
        }
    }

    var shortLabel: String {
        switch self {
        case .leftSL: return "SL L"
        case .leftSR: return "SR L"
        case .rightSL: return "SL R"
        case .rightSR: return "SR R"
        }
    }

    var sideColor: Color {
        switch self {
        case .leftSL, .leftSR: return .purple
        case .rightSL, .rightSR: return .blue
        }
    }

    func isPressed(leftButtons: UInt32, rightButtons: UInt32) -> Bool {
        switch self {
        case .leftSL: return leftButtons & 0x0020 != 0
        case .leftSR: return leftButtons & 0x0010 != 0
        case .rightSL: return rightButtons & 0x002000 != 0
        case .rightSR: return rightButtons & 0x001000 != 0
        }
    }
}

private enum RailBindingTarget: String, CaseIterable, Identifiable {
    case none
    case cross
    case circle
    case square
    case triangle
    case l1
    case r1
    case l2
    case r2
    case share
    case options
    case l3
    case r3
    case dpadUp
    case dpadDown
    case dpadLeft
    case dpadRight
    case home
    case capture

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "No output"
        case .cross: return "Cross"
        case .circle: return "Circle"
        case .square: return "Square"
        case .triangle: return "Triangle"
        case .l1: return "L1"
        case .r1: return "R1"
        case .l2: return "L2"
        case .r2: return "R2"
        case .share: return "Share"
        case .options: return "Options"
        case .l3: return "L3"
        case .r3: return "R3"
        case .dpadUp: return "D-pad Up"
        case .dpadDown: return "D-pad Down"
        case .dpadLeft: return "D-pad Left"
        case .dpadRight: return "D-pad Right"
        case .home: return "Home"
        case .capture: return "Capture"
        }
    }

    static func detect(leftButtons: UInt32, rightButtons: UInt32) -> RailBindingTarget? {
        if rightButtons & 0x000400 != 0 { return .cross }
        if rightButtons & 0x000800 != 0 { return .circle }
        if rightButtons & 0x000100 != 0 { return .square }
        if rightButtons & 0x000200 != 0 { return .triangle }
        if leftButtons & 0x0040 != 0 { return .l1 }
        if rightButtons & 0x004000 != 0 { return .r1 }
        if leftButtons & 0x0080 != 0 { return .l2 }
        if rightButtons & 0x008000 != 0 { return .r2 }
        if leftButtons & 0x0100 != 0 { return .share }
        if rightButtons & 0x000002 != 0 { return .options }
        if leftButtons & 0x0800 != 0 { return .l3 }
        if rightButtons & 0x000004 != 0 { return .r3 }
        if leftButtons & 0x0002 != 0 { return .dpadUp }
        if leftButtons & 0x0001 != 0 { return .dpadDown }
        if leftButtons & 0x0008 != 0 { return .dpadLeft }
        if leftButtons & 0x0004 != 0 { return .dpadRight }
        if rightButtons & 0x000010 != 0 { return .home }
        if leftButtons & 0x2000 != 0 { return .capture }
        return nil
    }
}

private struct ShoulderGroup: View {
    let title: String
    let primaryLabel: String
    let primaryPressed: Bool
    let secondaryLabel: String
    let secondaryPressed: Bool
    let triggerValue: UInt8

    var body: some View {
        Card(title) {
            HStack(spacing: 12) {
                ButtonIndicator(isPressed: primaryPressed, label: primaryLabel, color: .purple)
                ButtonIndicator(isPressed: secondaryPressed, label: secondaryLabel, color: .purple)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Analog")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(triggerValue)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
                TriggerMeter(value: triggerValue, color: .purple)
            }
        }
    }
}

private struct TriggerMeter: View {
    let value: UInt8
    let color: Color

    private var normalizedValue: CGFloat {
        CGFloat(value) / 255.0
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * normalizedValue)
            }
        }
        .frame(height: 6)
    }
}

private struct StickIndicator: View {
    let title: String
    let x: Int16
    let y: Int16
    let color: Color

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(color.opacity(0.14))
                    .frame(width: 108, height: 108)
                Circle()
                    .strokeBorder(color.opacity(0.3), lineWidth: 1)
                    .frame(width: 108, height: 108)
                Circle()
                    .fill(color)
                    .frame(width: 18, height: 18)
                    // UI-only axis remap. Y needed flipping on its own —
                    // the decoder emits joycon2cpp's `-y * 32767`, which
                    // games/DS4 want but which the SwiftUI screen-space
                    // rendered upside down. X is already correct as-is:
                    // tilt right → outX positive → dot offsets right.
                    // Keeping this comment because I broke this twice by
                    // negating X "to be consistent".
                    .offset(
                        x: CGFloat(x) / 32767 * 42,
                        y: CGFloat(y) / 32767 * 42
                    )
            }

            VStack(spacing: 1) {
                Text(title)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("\(x), \(y)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

struct ButtonIndicator: View {
    let isPressed: Bool
    let label: String
    var color: Color = .blue

    var body: some View {
        Text(label)
            .font(.system(size: label.count > 3 ? 10 : 13, weight: .semibold))
            .foregroundColor(isPressed ? .white : .secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(width: 38, height: 38)
            .background(isPressed ? color : Color.primary.opacity(0.08), in: Circle())
    }
}

#Preview {
    GamepadView()
        .environmentObject(DaemonBridge.shared)
        .environmentObject(DaemonBridge.shared.controllerStore)
        .environmentObject(DaemonBridge.shared.overviewStore)
        .frame(width: 800, height: 600)
}
