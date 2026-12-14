import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    @AppStorage("launchAtLogin") private var launchAtLogin = false
    @AppStorage("autoReconnect") private var autoReconnect = true
    @AppStorage("showNotifications") private var showNotifications = true
    @AppStorage("sdlOnlyMode") private var sdlOnlyMode = false
    @AppStorage("logLevel") private var logLevel = "Info"
    @AppStorage("deadzone") private var deadzone: Double = 0.08
    @AppStorage("stickSensitivity") private var stickSensitivity: Double = 1.0
    @State private var loginItemMessage: String?
    
    var body: some View {
        Form {
            Section {
                // The system owns login-item state (it can also be changed in
                // System Settings), so the toggle reads it back rather than
                // trusting the stored preference.
                Toggle("Launch at Login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in
                        loginItemMessage = LoginItem.setEnabled(enabled)
                        launchAtLogin = LoginItem.isEnabled
                    }
                ))
                .help("Automatically start JoyCon2Mac when you log in")

                Toggle("Auto-Reconnect", isOn: Binding(
                    get: { autoReconnect },
                    set: { enabled in
                        autoReconnect = enabled
                        daemonBridge.setAutoReconnect(enabled)
                    }
                ))
                .help("Reconnect controllers that drop, and restart the daemon if it stops or hangs. When off, use Restart Scan on the Controllers page to bring back a dropped Joy-Con.")

                Toggle("Show Notifications", isOn: Binding(
                    get: { showNotifications },
                    set: { enabled in
                        showNotifications = enabled
                        if enabled {
                            ControllerNotifier.shared.requestAuthorizationIfNeeded()
                        }
                    }
                ))
                .help("Show notifications when controllers connect/disconnect")
            } header: {
                Text("General")
            } footer: {
                if let loginItemMessage {
                    Text(loginItemMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .onAppear {
                launchAtLogin = LoginItem.isEnabled
            }

            Section("Daemon") {
                LabeledContent("Status") {
                    StatusBadge(title: daemonBridge.isDaemonRunning ? "Running" : "Stopped",
                                color: daemonBridge.isDaemonRunning ? .green : .red)
                }
                
                Picker("Log Level", selection: $logLevel) {
                    Text("Error").tag("Error")
                    Text("Warning").tag("Warning")
                    Text("Info").tag("Info")
                    Text("Debug").tag("Debug")
                }
                .help("Lowest severity kept in the log. Applies to new lines; Debug includes every Bluetooth command and packet sample.")
                
                HStack {
                    Button("Restart Daemon") {
                        daemonBridge.restartDaemon()
                    }
                    
                    Button("View Logs") {
                        showLogs()
                    }
                }
            }

            Section("Virtual Driver") {
                Toggle("SDL Only Mode", isOn: Binding(
                    get: { sdlOnlyMode },
                    set: { enabled in
                        sdlOnlyMode = enabled
                        daemonBridge.setSDLOnlyMode(enabled)
                        // Takes effect on the next start; don't start a
                        // daemon the user switched off.
                        if daemonBridge.isDaemonRunning { daemonBridge.restartDaemon() }
                    }
                ))
                .help("Expose only the DualSense-compatible HID device for SDL/cloud clients")

                SettingsActionRow(
                    icon: "puzzlepiece.extension",
                    title: "System Gamepad and Mouse",
                    subtitle: "Install and load the local DriverKit extension so macOS and games can see JoyCon2Mac as a real HID device.",
                    buttonTitle: "Install/Load",
                    role: nil,
                    action: daemonBridge.installAndLoadDriver
                )

                if !daemonBridge.driverInstallStatus.isEmpty {
                    Text(daemonBridge.driverInstallStatus)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section("Telemetry") {
                Text("Recent daemon events are kept in memory and capped; live controller state is not written to disk.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    Button("Copy Visible Logs") {
                        daemonBridge.copyTelemetryToClipboard()
                    }

                    Button("Clear View") {
                        daemonBridge.clearTelemetryView()
                    }
                }
            }
            
            Section("Controller") {
                LabeledContent {
                    HStack(spacing: 12) {
                        Slider(value: stickBinding($deadzone, step: 0.01), in: 0.0...0.3)
                            .labelsHidden()
                            .frame(minWidth: 140, idealWidth: 220, maxWidth: 260)
                        Text("\(deadzone, specifier: "%.2f")")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                    }
                } label: {
                    Text("Deadzone")
                    Text("Ignore small stick movements below this threshold")
                }

                LabeledContent {
                    HStack(spacing: 12) {
                        Slider(value: stickBinding($stickSensitivity, step: 0.1), in: 0.5...2.0)
                            .labelsHidden()
                            .frame(minWidth: 140, idealWidth: 220, maxWidth: 260)
                        Text("\(stickSensitivity, specifier: "%.2f")x")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                    }
                } label: {
                    Text("Stick Sensitivity")
                    Text("Higher responds more to small movements; full tilt always reaches the edge")
                }
                
                LabeledContent {
                    Button("Calibrate Sticks") {
                        daemonBridge.calibrateSticks()
                    }
                    .disabled(!daemonBridge.isDaemonRunning)
                } label: {
                    Text("Stick Centre")
                    Text("Let go of both sticks, then calibrate. Use this if a stick drifts.")
                }
            }
            
            Section("Data") {
                SettingsActionRow(
                    icon: "square.and.arrow.up",
                    title: "Export Configuration",
                    subtitle: "Save every preference, including mouse and rail-button settings, as JSON.",
                    buttonTitle: "Export",
                    role: nil,
                    action: exportConfig
                )

                SettingsActionRow(
                    icon: "square.and.arrow.down",
                    title: "Import Configuration",
                    subtitle: "Load preferences from a JSON file.",
                    buttonTitle: "Import",
                    role: nil,
                    action: importConfig
                )

                SettingsActionRow(
                    icon: "arrow.counterclockwise",
                    title: "Defaults",
                    subtitle: "Restore app preferences to their initial values.",
                    buttonTitle: "Reset",
                    role: .destructive,
                    action: resetToDefaults
                )
            }
            
            Section("About") {
                LabeledContent("Version") {
                    if let url = AppVersion.current.releaseURL {
                        Link(AppVersion.current.displayVersion, destination: url)
                    } else {
                        Text(AppVersion.current.displayVersion)
                    }
                }
                LabeledContent("Build") {
                    if let url = AppVersion.current.commitURL {
                        Link(AppVersion.current.displayBuild, destination: url)
                    } else {
                        Text(AppVersion.current.displayBuild)
                    }
                }
                
                Link("GitHub Repository", destination: URL(string: "https://github.com/OZORDI/JoyCon2Mac")!)
                
                Link("Report Issue", destination: URL(string: "https://github.com/OZORDI/JoyCon2Mac/issues/new")!)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 500, minHeight: 600)
    }
    
    func showLogs() {
        LogsWindow.show(daemonBridge: daemonBridge)
    }

    /// Writes a slider value, snapped to `step`, and pushes both stick
    /// settings to the daemon so the change is felt immediately.
    private func stickBinding(_ value: Binding<Double>, step: Double) -> Binding<Double> {
        Binding(
            get: { value.wrappedValue },
            set: {
                let snapped = ($0 / step).rounded() * step
                // A drag reports many positions per snapped step; sending each
                // one appended a command to control.jsonl every tick.
                guard abs(snapped - value.wrappedValue) > step / 1000 else { return }
                value.wrappedValue = snapped
                daemonBridge.setStickSettings(deadzone: deadzone, sensitivity: stickSensitivity)
            }
        )
    }

    /// Every preference the app stores, by key prefix or exact name. Export
    /// and import used to cover only this pane, silently leaving out the
    /// mouse, gyro and rail-button settings.
    private static let exportedKeys: Set<String> = [
        "autoReconnect", "showNotifications", "sdlOnlyMode", "logLevel",
        "deadzone", "stickSensitivity"
    ]
    private static let exportedPrefixes = ["mouse.", "railBinding.", "gyro.", "diagnostics."]

    /// Accepted ranges for imported numbers, matching the controls that edit
    /// them. Out-of-range values used to be stored as-is: the daemon used them
    /// while the sliders could not show them.
    private static let importRanges: [String: ClosedRange<Double>] = [
        "deadzone": 0.0...0.3,
        "stickSensitivity": 0.5...2.0,
        "mouse.gyroStickFullRate": 30...720,
        "mouse.gyroStickMinimumOutput": 0...0.5,
        "mouse.gyroStickResponseCurve": 0.25...4,
        "mouse.gyroStickFullTilt": 5...60,
        "mouse.gyroStickStyle": 0...1
    ]
    private static let booleanKeys: Set<String> = [
        "autoReconnect", "showNotifications", "sdlOnlyMode",
        "mouse.gyroAimingEnabled", "gyro.showRawValues", "gyro.invertRightAxes",
        "diagnostics.inputTrace"
    ]

    /// The value to store for an imported key, or nil if its type or range
    /// is wrong.
    private static func validatedImportValue(_ key: String, _ value: Any) -> Any? {
        if booleanKeys.contains(key) {
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            return nil
        }
        if let range = importRanges[key] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            let clamped = min(max(number.doubleValue, range.lowerBound), range.upperBound)
            return key == "mouse.gyroStickStyle" ? Int(clamped.rounded()) : clamped
        }
        // Anything else must keep the type it already has, if it has one.
        if let existing = UserDefaults.standard.object(forKey: key) {
            if existing is String { return value as? String }
            if existing is NSNumber { return value as? NSNumber }
            return nil
        }
        return (value is String || value is NSNumber) ? value : nil
    }

    private static func isExportedKey(_ key: String) -> Bool {
        exportedKeys.contains(key) || exportedPrefixes.contains(where: key.hasPrefix)
    }

    private func currentConfiguration() -> [String: Any] {
        var config: [String: Any] = [
            "autoReconnect": autoReconnect,
            "showNotifications": showNotifications,
            "sdlOnlyMode": sdlOnlyMode,
            "logLevel": logLevel,
            "deadzone": deadzone,
            "stickSensitivity": stickSensitivity
        ]
        for (key, value) in UserDefaults.standard.dictionaryRepresentation()
        where Self.exportedPrefixes.contains(where: key.hasPrefix) {
            if value is String || value is NSNumber {
                config[key] = value
            }
        }
        return config
    }

    func exportConfig() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "joycon2mac_config.json"
        panel.allowedContentTypes = [.json]

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try JSONSerialization.data(withJSONObject: currentConfiguration(),
                                                      options: [.prettyPrinted, .sortedKeys])
                try data.write(to: url, options: .atomic)
            } catch {
                presentError("Could not export the configuration.", error)
            }
        }
    }

    func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try Data(contentsOf: url)
                guard let config = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                // Only known keys with plain values are accepted, so a file
                // from elsewhere cannot plant arbitrary preferences.
                let defaults = UserDefaults.standard
                var skipped: [String] = []
                for (key, value) in config {
                    guard Self.isExportedKey(key),
                          let accepted = Self.validatedImportValue(key, value) else {
                        skipped.append(key)
                        continue
                    }
                    defaults.set(accepted, forKey: key)
                }
                // The daemon reads all of these when it starts; if it is
                // switched off they apply at the next start.
                if daemonBridge.isDaemonRunning { daemonBridge.restartDaemon() }
                if !skipped.isEmpty {
                    let alert = NSAlert()
                    alert.messageText = "Some settings were not imported"
                    alert.informativeText = "Unknown keys or values of the wrong type: "
                        + skipped.sorted().joined(separator: ", ")
                    alert.alertStyle = .informational
                    alert.runModal()
                }
            } catch {
                presentError("Could not import that configuration file.", error)
            }
        }
    }

    private func presentError(_ message: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    func resetToDefaults() {
        let alert = NSAlert()
        alert.messageText = "Reset to Defaults?"
        alert.informativeText = "This will reset all settings, including mouse and rail-button settings, to their default values and restart the daemon."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let defaults = UserDefaults.standard
            for key in defaults.dictionaryRepresentation().keys where Self.isExportedKey(key) {
                defaults.removeObject(forKey: key)
            }
            loginItemMessage = LoginItem.setEnabled(false)
            launchAtLogin = LoginItem.isEnabled
            if daemonBridge.isDaemonRunning { daemonBridge.restartDaemon() }
        }
    }
}

struct SettingsActionRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let buttonTitle: String
    let role: ButtonRole?
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(role == .destructive ? .red : .accentColor)
                .frame(width: 28, height: 28)
                .background((role == .destructive ? Color.red : Color.accentColor).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 16)

            Button(role: role, action: action) {
                Text(buttonTitle)
                    .frame(minWidth: 72)
            }
        }
        .padding(.vertical, 4)
    }
}

/// The log window. One instance, reused: the old code created an unowned
/// NSWindow on every click, which stacked up duplicate windows.
enum LogsWindow {
    private static var window: NSWindow?

    static func show(daemonBridge: DaemonBridge) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Daemon Logs"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LogsView().environmentObject(daemonBridge))
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }
}

struct LogsView: View {
    @ObservedObject private var telemetry = TelemetryStore.shared

    var body: some View {
        ScrollView {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    Text(telemetry.displayedOutput)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding()
                        .id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: telemetry.telemetryLineCount) { _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("JoyCon2Mac Telemetry")
                        .font(.headline)
                    Text("Live, memory-only event history")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Copy") {
                    telemetry.copyToClipboard()
                }
                Button("Clear") {
                    telemetry.clear()
                }
            }
            .padding(12)
            .background(.bar)
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(DaemonBridge.shared)
}
