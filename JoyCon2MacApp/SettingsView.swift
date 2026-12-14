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
                .help("Reconnect controllers that drop, and restart the daemon if it stops or hangs")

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
                        daemonBridge.restartDaemon()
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
                    Text("Adjust analog stick response curve")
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
                LabeledContent("Version", value: "1.0.0")
                LabeledContent("Build", value: "2026.05.05")
                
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
                value.wrappedValue = ($0 / step).rounded() * step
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
    private static let exportedPrefixes = ["mouse.", "railBinding."]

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
                for (key, value) in config where Self.isExportedKey(key) {
                    if value is String || value is NSNumber {
                        defaults.set(value, forKey: key)
                    }
                }
                // The daemon reads all of these when it starts.
                daemonBridge.restartDaemon()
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
            daemonBridge.restartDaemon()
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
