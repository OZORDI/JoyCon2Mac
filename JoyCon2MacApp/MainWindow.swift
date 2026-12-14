import SwiftUI

private enum AppSection: String, CaseIterable, Identifiable {
    case controllers = "Controllers"
    case gamepad = "Gamepad"
    case mouse = "Mouse"
    case gyro = "Gyro"
    case nfc = "NFC"
    case settings = "Settings"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .controllers: return "gamecontroller"
        case .gamepad: return "dpad"
        case .mouse: return "computermouse"
        case .gyro: return "gyroscope"
        case .nfc: return "wave.3.right"
        case .settings: return "gearshape"
        }
    }
}

/// The window is a standard sidebar + detail split view. The sidebar and the
/// toolbar are system components, so they pick up Liquid Glass on their own;
/// nothing here paints a background behind either of them.
struct MainWindow: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    @State private var selection: AppSection? = .controllers
    // Panes that have been built. A pane is built once and then kept: see
    // `detail`.
    @State private var loadedSections: Set<AppSection> = []

    private var selectedSection: AppSection {
        selection ?? .controllers
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
                .navigationTitle(selectedSection.rawValue)
                .navigationSubtitle(statusSubtitle)
                // The toolbar always holds the same two items. The second
                // one changes its contents with the pane; adding and removing
                // toolbar items on every switch was a large part of the lag.
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        daemonButton
                    }
                    ToolbarGroupSpacer()
                    ToolbarItem {
                        PaneActions(section: selectedSection,
                                    daemonBridge: daemonBridge,
                                    overview: daemonBridge.overviewStore)
                    }
                }
        }
        .frame(minWidth: 900, minHeight: 600)
        .task {
            // Build the remaining panes one at a time while the window is
            // idle, so the first visit to each is as quick as a return visit.
            for section in AppSection.allCases {
                try? await Task.sleep(nanoseconds: 350_000_000)
                loadedSections.insert(section)
            }
        }
    }

    /// Every pane that has been built stays in the hierarchy and only the
    /// selected one is shown. Switching is then a visibility change instead
    /// of tearing one pane down and constructing the next, which was costing
    /// 100 ms or more per click.
    private var detail: some View {
        ZStack {
            ForEach(AppSection.allCases) { section in
                if section == selectedSection || loadedSections.contains(section) {
                    let isActive = section == selectedSection
                    pane(for: section)
                        // Live panes stop redrawing while this is false.
                        .environment(\.isActivePane, isActive)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                }
            }
        }
        .onChange(of: selection) { newValue in
            if let newValue {
                loadedSections.insert(newValue)
            }
        }
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Devices") {
                row(.controllers, badge: daemonBridge.connectedControllerCount)
            }

            Section("Input") {
                row(.gamepad)
                row(.mouse)
                row(.gyro)
                row(.nfc)
            }

            Section("App") {
                row(.settings)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
    }

    // `.tag` has to be the outermost modifier on a row. With `.badge` applied
    // after it, the list no longer saw the row as selectable, so clicking
    // Controllers did nothing.
    private func row(_ section: AppSection, badge: Int = 0) -> some View {
        Label(section.rawValue, systemImage: section.icon)
            .badge(badge)
            .tag(section)
    }

    /// Global daemon switch. A toggle rather than a Start/Stop button so its
    /// label never collides with a pane's own "Stop" action. The power glyph
    /// is drawn heavier than the title so it holds up against the tinted glass.
    private var daemonButton: some View {
        Toggle(isOn: Binding(
            get: { daemonBridge.isDaemonRunning },
            set: { $0 ? daemonBridge.startDaemon() : daemonBridge.stopDaemon() }
        )) {
            Label {
                Text("Daemon")
            } icon: {
                Image(systemName: "power")
                    .fontWeight(.bold)
            }
        }
        .toggleStyle(.button)
        .labelStyle(.toolbarButton)
        .help(daemonBridge.isDaemonRunning ? "Stop the JoyCon2Mac daemon" : "Start the JoyCon2Mac daemon")
    }

    private var statusSubtitle: String {
        guard daemonBridge.isDaemonRunning else { return "Daemon stopped" }
        let count = daemonBridge.connectedControllerCount
        switch count {
        case 0: return "Scanning for controllers"
        case 1: return "1 controller connected"
        default: return "\(count) controllers connected"
        }
    }

    @ViewBuilder
    private func pane(for section: AppSection) -> some View {
        switch section {
        case .controllers:
            ControllersView()
        case .gamepad:
            GamepadView()
        case .mouse:
            MouseView()
        case .gyro:
            GyroView()
        case .nfc:
            NFCView()
        case .settings:
            SettingsView()
        }
    }
}

// MARK: - Toolbar actions for the visible pane

/// The contents of the one toolbar item that follows the visible pane. Every
/// pane supplies an action, so the item is never empty and the toolbar's
/// structure never changes.
private struct PaneActions: View {
    let section: AppSection
    @ObservedObject var daemonBridge: DaemonBridge
    @ObservedObject var overview: ControllerOverviewStore
    @AppStorage("gyro.showRawValues") private var showRawValues = false
    @AppStorage("gyro.invertRightAxes") private var invertRightAxes = false

    var body: some View {
        switch section {
        case .controllers:
            Button {
                daemonBridge.restartDaemon()
            } label: {
                Label("Restart Scan", systemImage: "arrow.clockwise")
            }
            .labelStyle(.toolbarButton)
            .help("Restart the daemon and scan for controllers again")

        case .mouse:
            mouseAction

        case .gyro:
            Menu {
                Toggle("Show Raw Values", isOn: $showRawValues)
                Toggle("Invert Right Axes", isOn: $invertRightAxes)
            } label: {
                Label("View Options", systemImage: "slider.horizontal.3")
            }
            .labelStyle(.toolbarButton)
            .help("Motion view options. Only invert the right Joy-Con's Y and Z axes if it tilts opposite the left when both are held the same way.")

        case .nfc:
            Toggle(isOn: Binding(
                get: { daemonBridge.isScanningNFC },
                set: { daemonBridge.setNFCScanning($0) }
            )) {
                Label("Scan", systemImage: "wave.3.right")
            }
            .toggleStyle(.button)
            .labelStyle(.toolbarButton)
            .help(daemonBridge.isScanningNFC
                  ? "Stop scanning for NFC tags"
                  : "Scan for NFC tags with the right Joy-Con")

        case .gamepad:
            findMenu

        case .settings:
            Button {
                LogsWindow.show(daemonBridge: daemonBridge)
            } label: {
                Label("View Logs", systemImage: "text.alignleft")
            }
            .labelStyle(.toolbarButton)
            .help("Open the daemon log window")
        }
    }

    private var findMenu: some View {
        let hasLeft = overview.controllers.contains { $0.side == "left" }
        let hasRight = overview.controllers.contains { $0.side == "right" }
        let finding = daemonBridge.findingLeftJoyCon || daemonBridge.findingRightJoyCon
        return Menu {
            Button("Left Joy-Con") { daemonBridge.setFindJoyCon(left: true, right: false) }
                .disabled(!hasLeft)
            Button("Right Joy-Con") { daemonBridge.setFindJoyCon(left: false, right: true) }
                .disabled(!hasRight)
            Button("Both") { daemonBridge.setFindJoyCon(left: true, right: true) }
                .disabled(!hasLeft && !hasRight)
            Divider()
            Button("Stop") { daemonBridge.setFindJoyCon(left: false, right: false) }
                .disabled(!finding)
        } label: {
            Label("Find Joy-Con", systemImage: finding ? "speaker.wave.3.fill" : "speaker.wave.2")
        }
        .labelStyle(.toolbarButton)
        .help("Play a sound on a Joy-Con to locate it")
    }

    private var mouseAction: some View {
        let first = overview.controllers.first
        let gyroAiming = (first?.pointerMethod ?? .optical) == .gyroAiming
        let gyroEnabled = first?.gyroAimingEnabled ?? false
        return Button {
            if gyroAiming {
                daemonBridge.setGyroAimingEnabled(!gyroEnabled)
            } else {
                daemonBridge.toggleMouseMode()
            }
        } label: {
            Label(gyroAiming ? (gyroEnabled ? "Stop Aiming" : "Start Aiming") : "Cycle Mode",
                  systemImage: gyroAiming ? (gyroEnabled ? "stop.fill" : "scope") : "computermouse.fill")
        }
        .labelStyle(.toolbarButton)
        .help(gyroAiming ? "Start or stop gyro aiming" : "Cycle the mouse speed preset")
    }
}

#Preview {
    MainWindow()
        .environmentObject(DaemonBridge.shared)
        .environmentObject(DaemonBridge.shared.controllerStore)
        .environmentObject(DaemonBridge.shared.overviewStore)
}
