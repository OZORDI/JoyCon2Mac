import SwiftUI

// ─── Joy-Con 2 IMU axis convention ───────────────────────────────────────
//
// The joycon2cpp reference (our known-good Switch 2 implementation) reads
// both Joy-Cons' accel/gyro as raw int16 at the same packet offsets and
// pipes them straight into a DS4 report without any per-side sign flip:
//
//   accel X/Y/Z  at 0x30 / 0x32 / 0x34   (scale: 4096 = 1 G)
//   gyro  X/Y/Z  at 0x36 / 0x38 / 0x3A   (scale: ±2000 °/s, 16.4 counts per °/s)
//
// (Source: joycon2cpp/README.md + testapp GenerateDS4Report / GenerateDual-
// JoyConDS4Report, which memcpys wAccelX..wGyroZ one-to-one. Content was
// rephrased for compliance with licensing restrictions.)
//
// The Linux `hid-nintendo` driver DOES negate Y and Z on the original
// Joy-Con (v1) right controller because its IMU chip is physically
// rotated 180° relative to the left. I initially copied that flip here,
// but joycon2cpp (the Switch 2 reference) does not apply it, which
// suggests the Joy-Con 2 IMU mounting differs. We expose both options
// via `invertRightAxes` so the user can verify on real hardware: flat
// on desk, face up → both sides should read accel ≈ (0, 0, +1 G). If
// the right reads (0, 0, -1 G), flip the toggle.
//
// The daemon turns these readings into an orientation (OrientationTracker.h);
// this pane shows that orientation next to the raw rates and forces.

import simd

// Which source feeds the 3D view. Auto uses the fused average of both
// canonicalized sides when both are available, falling back to whichever
// one is streaming data.
enum GyroSource: String, CaseIterable, Identifiable {
    case fused = "Fused"
    case left  = "Left"
    case right = "Right"
    var id: String { rawValue }
}

struct GyroView: View {
    @EnvironmentObject var controllerStore: ControllerStore
    // Shared with the toolbar's View Options menu (PaneActions in MainWindow).
    @AppStorage("gyro.showRawValues") private var showRawValues = false
    @Environment(\.isActivePane) private var isActivePane
    @State private var gyroSource: GyroSource = .fused
    // Defaults to OFF because joycon2cpp's known-good Switch 2 path does
    // not negate any right-side axes. Flip this if the right Joy-Con's
    // gravity vector points opposite the left when both are flat on the
    // desk — that means the IMU is physically mounted 180° like the
    // original v1 Joy-Con.
    @AppStorage("gyro.invertRightAxes") private var invertRightAxes: Bool = false

    private var leftController: ControllerState? {
        controllerStore.controllers.first { $0.side == "left" }
    }
    private var rightController: ControllerState? {
        controllerStore.controllers.first { $0.side == "right" }
    }

    private var anyController: ControllerState? {
        leftController ?? rightController
    }

    // Canonicalized readings (accel in G, gyro in °/s).
    private var canonicalLeft: IMUSample? {
        guard let c = leftController, c.isConnected else { return nil }
        return IMUSample(accel: SIMD3(c.accelX, c.accelY, c.accelZ),
                         gyro:  SIMD3(c.gyroX,  c.gyroY,  c.gyroZ))
    }
    private var canonicalRight: IMUSample? {
        guard let c = rightController, c.isConnected else { return nil }
        // joycon2cpp passes raw int16s straight through for both sides, so
        // the default here is "no flip". Enable invertRightAxes if you see
        // the right stick tilt opposite the left when both are held the
        // same way — that would mean the IMU is mounted flipped on this
        // hardware revision.
        let sy: Double = invertRightAxes ? -1 : 1
        let sz: Double = invertRightAxes ? -1 : 1
        return IMUSample(accel: SIMD3(c.accelX, sy * c.accelY, sz * c.accelZ),
                         gyro:  SIMD3(c.gyroX,  sy * c.gyroY,  sz * c.gyroZ))
    }

    // Sample shown in the bars, depending on the picker.
    private var fusedSample: IMUSample? {
        switch gyroSource {
        case .left:  return canonicalLeft
        case .right: return canonicalRight
        case .fused:
            if let l = canonicalLeft, let r = canonicalRight {
                return combineSamples(l, r)
            }
            return canonicalLeft ?? canonicalRight
        }
    }

    // Tracked orientations, nil while that Joy-Con is not sending motion.
    private var leftOrientation: simd_quatd? {
        guard let c = leftController, c.isConnected else { return nil }
        return c.orientation.map { simd_quatd(vector: $0) }
    }
    private var rightOrientation: simd_quatd? {
        guard let c = rightController, c.isConnected, let vector = c.orientation else { return nil }
        let q = simd_quatd(vector: vector)
        // Negating Y and Z is a half turn of the body frame about X.
        return invertRightAxes ? q * simd_quatd(ix: 1, iy: 0, iz: 0, r: 0) : q
    }

    private func combineSamples(_ left: IMUSample, _ right: IMUSample) -> IMUSample? {
        let leftValid = hasLiveIMU(left)
        let rightValid = hasLiveIMU(right)

        if leftValid && rightValid {
            return IMUSample(accel: (left.accel + right.accel) * 0.5,
                             gyro:  (left.gyro  + right.gyro)  * 0.5)
        }
        if leftValid { return left }
        if rightValid { return right }
        return nil
    }

    private func hasLiveIMU(_ sample: IMUSample) -> Bool {
        simd_length(sample.accel) > 0.05 || simd_length(sample.gyro) > 0.05
    }

    var body: some View {
        Group {
            if anyController != nil {
                // Everything here changes with every IMU sample, so while the
                // pane is hidden the key is held constant and none of it is
                // redrawn.
                Memo([isActivePane ? AnyHashable(controllerStore.revision) : AnyHashable(false),
                      showRawValues, invertRightAxes, gyroSource]) {
                    DetailPage {
                        orientationSection
                        gyroBars
                        accelBars
                        if showRawValues {
                            rawValuesSection
                        }
                    }
                }
                .equatable()
            } else {
                EmptyState("No Controller Connected",
                           systemImage: "gyroscope",
                           message: "Connect a Joy-Con 2 to see live motion data.")
            }
        }
    }

    private var orientationSection: some View {
        Card("3D Orientation") {
            Picker("Source", selection: $gyroSource) {
                ForEach(GyroSource.allCases) { src in
                    Text(src.rawValue).tag(src)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
        } content: {
            JoyConOrientationView(left: leftOrientation, right: rightOrientation, source: gyroSource)

            Text("Source: \(gyroSource.rawValue) · pitch and roll come from gravity, yaw from the gyro. Yaw recenters when held still near straight ahead.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // Gyro axis labels in the grip-frame display convention:
    //   X → pitch rate (upright/forward tilt)
    //   Y → roll rate  (side-to-side tilt)
    //   Z → yaw rate   (spin on table)
    private var gyroBars: some View {
        Card("Gyroscope") {
            unitLabel("°/s")
        } content: {
            HStack(spacing: 24) {
                MotionBar(label: "Pitch (X)",
                          value: fusedSample?.gyro.x ?? 0,
                          range: -720...720, color: .red)
                MotionBar(label: "Roll (Y)",
                          value: fusedSample?.gyro.y ?? 0,
                          range: -720...720, color: .green)
                MotionBar(label: "Yaw (Z)",
                          value: fusedSample?.gyro.z ?? 0,
                          range: -720...720, color: .blue)
            }
        }
    }

    private var accelBars: some View {
        Card("Accelerometer") {
            unitLabel("G")
        } content: {
            HStack(spacing: 24) {
                MotionBar(label: "X", value: fusedSample?.accel.x ?? 0,
                          range: -2...2, color: .red)
                MotionBar(label: "Y", value: fusedSample?.accel.y ?? 0,
                          range: -2...2, color: .green)
                MotionBar(label: "Z", value: fusedSample?.accel.z ?? 0,
                          range: -2...2, color: .blue)
            }
        }
    }

    private func unitLabel(_ unit: String) -> some View {
        Text("\(unit) · \(gyroSource.rawValue)")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var rawValuesSection: some View {
        Card("Raw Values") {
            Text(invertRightAxes
                 ? "Right-side Y,Z shown both raw and after the invertRightAxes flip."
                 : "Right side passed through as joycon2cpp does — no flip.")
                .font(.caption)
                .foregroundStyle(.secondary)

            rawRow(label: "Left", c: leftController)
            rawRow(label: invertRightAxes ? "Right (raw)" : "Right",
                   c: rightController, canonicalize: false)
            if invertRightAxes {
                rawRow(label: "Right (after Y,Z flip)", c: rightController, canonicalize: true)
            }
        }
    }

    @ViewBuilder
    private func rawRow(label: String, c: ControllerState?, canonicalize: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            if let c {
                let ax = c.accelX
                let ay = canonicalize ? -c.accelY : c.accelY
                let az = canonicalize ? -c.accelZ : c.accelZ
                let gx = c.gyroX
                let gy = canonicalize ? -c.gyroY : c.gyroY
                let gz = canonicalize ? -c.gyroZ : c.gyroZ
                Text(String(format: "accel  X=%+.3fG  Y=%+.3fG  Z=%+.3fG", ax, ay, az))
                    .font(.system(.caption, design: .monospaced))
                Text(String(format: "gyro   X=%+7.2f°/s  Y=%+7.2f°/s  Z=%+7.2f°/s", gx, gy, gz))
                    .font(.system(.caption, design: .monospaced))
            } else {
                Text("not connected").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .well()
    }
}

// MARK: - Sample container

struct IMUSample: Equatable {
    var accel: SIMD3<Double>  // in G (1 G = 1 gravity)
    var gyro:  SIMD3<Double>  // in °/s
}

// MARK: - Bars

struct MotionBar: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let color: Color

    var normalizedValue: Double {
        let clamped = max(range.lowerBound, min(range.upperBound, value))
        return (clamped - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    var body: some View {
        VStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            GeometryReader { proxy in
                let knob: CGFloat = 14
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Rectangle()
                        .fill(Color.primary.opacity(0.25))
                        .frame(width: 1)
                        .offset(x: proxy.size.width / 2)
                    Circle()
                        .fill(color)
                        .frame(width: knob, height: knob)
                        .offset(x: 3 + normalizedValue * (proxy.size.width - knob - 6))
                }
            }
            .frame(height: 20)
            Text(String(format: "%.1f", value))
                .font(.caption).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Joy-Con 3D visualiser

struct JoyConOrientationView: View {
    let left: simd_quatd?
    let right: simd_quatd?
    let source: GyroSource

    @Environment(\.isActivePane) private var isActivePane
    @State private var leftReference = HeadingReference()
    @State private var rightReference = HeadingReference()

    private var orientation: simd_quatd? {
        let l = left.map(leftReference.apply)
        let r = right.map(rightReference.apply)
        switch source {
        case .left: return l
        case .right: return r
        case .fused:
            if let l, let r { return simd_slerp(l, r, 0.5) }
            return l ?? r
        }
    }

    private func recenter() {
        leftReference.reset()
        rightReference.reset()
    }

    var body: some View {
        let angles = orientation.map(JoyConPose.angles)
        // The model is content. The readouts and Recenter float above it, so
        // they are the one place in this pane that earns Liquid Glass: the
        // rotating model passes underneath and shows through.
        ZStack(alignment: .bottom) {
            // The double-click is on this layer rather than the whole panel: a
            // button inside it would wait out the double-click interval first.
            ZStack {
                Color.clear
                if let orientation {
                    JoyConModelView(orientation: orientation)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: recenter)

            GlassGroup(spacing: 12) {
                HStack(spacing: 12) {
                    HStack(spacing: 14) {
                        angleReadout(label: "Pitch", value: angles?.pitch ?? 0, color: .red)
                        angleReadout(label: "Roll", value: angles?.roll ?? 0, color: .green)
                        angleReadout(label: "Yaw", value: angles?.yaw ?? 0, color: .blue)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .floatingGlass()

                    Spacer()

                    // The view recenters by itself only near straight ahead;
                    // this is for when yaw has drifted further than that.
                    Button {
                        recenter()
                    } label: {
                        Label("Recenter", systemImage: "scope")
                    }
                    .glassButton()
                    .controlSize(.large)
                    .help("Make the direction the Joy-Con is pointing now straight ahead (yaw 0)")
                }
            }
            .padding(12)
        }
        .frame(height: 320)
        .well()
        .clipShape(RoundedRectangle(cornerRadius: Layout.wellRadius, style: .continuous))
        // Panes stay alive once opened, so onAppear would run only the first
        // time. While hidden this view gets no reports.
        .onChange(of: isActivePane) { if $0 { recenter() } }
        // Uses the value passed in: this form of onChange runs with the view as
        // it was before the change, where `left` and `right` are still nil when
        // a Joy-Con first sends data.
        .onChange(of: left) { leftReference.update($0, at: ProcessInfo.processInfo.systemUptime) }
        .onChange(of: right) { rightReference.update($0, at: ProcessInfo.processInfo.systemUptime) }
    }

    private func angleReadout(label: String, value: Double, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .foregroundStyle(.secondary)
            Text(String(format: "%+.0f°", value))
                .monospacedDigit()
                .frame(minWidth: 38, alignment: .trailing)
        }
        .font(.callout)
    }
}

#Preview {
    GyroView()
        .environmentObject(DaemonBridge.shared.controllerStore)
        .frame(width: 800, height: 600)
}
