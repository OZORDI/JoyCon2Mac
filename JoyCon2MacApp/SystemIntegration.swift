import Foundation
import ServiceManagement
import UserNotifications

/// Severity for lines shown in the log view. The Settings "Log Level" picker
/// chooses the lowest severity that is kept.
enum LogLevel: Int, Comparable {
    case error = 0
    case warning = 1
    case info = 2
    case debug = 3

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Reads the "logLevel" preference written by SettingsView.
    static var current: LogLevel {
        switch UserDefaults.standard.string(forKey: "logLevel") ?? "Info" {
        case "Error": return .error
        case "Warning": return .warning
        case "Debug": return .debug
        default: return .info
        }
    }

    /// Classifies a daemon telemetry phase such as "connect.failed".
    static func forTelemetryPhase(_ phase: String) -> LogLevel {
        let lowered = phase.lowercased()
        let problemMarkers = ["fail", "timeout", "stall", "dropped", "unauthorized",
                              "unsupported", "poweredoff", "resetting", "error"]
        if problemMarkers.contains(where: lowered.contains) {
            return .warning
        }
        let lifecyclePrefixes = ["connect.", "central.", "init.ready", "init.start",
                                 "watchdog", "reconnect", "scan.start", "scan.stop", "daemon."]
        if lifecyclePrefixes.contains(where: lowered.hasPrefix) {
            return .info
        }
        return .debug
    }

    /// Classifies a daemon lifecycle status such as "driverMissing".
    static func forDaemonStatus(_ status: String) -> LogLevel {
        let lowered = status.lowercased()
        if lowered.contains("missing") || lowered.contains("fail") || lowered.contains("unknown") {
            return .warning
        }
        return .info
    }
}

/// Launch-at-login through the modern login item API. The system owns the
/// state (the user can also flip it in System Settings), so it is read back
/// from SMAppService rather than trusted from a stored preference.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Returns nil on success, or a message suitable for showing the user.
    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status != .notRegistered {
                // Also unregister while still awaiting approval; otherwise a
                // later approval in System Settings would launch the app at
                // login even though the user turned it off.
                try SMAppService.mainApp.unregister()
            }
            if enabled, SMAppService.mainApp.status == .requiresApproval {
                return "Allow JoyCon2Mac under System Settings › General › Login Items."
            }
            return nil
        } catch {
            return "Could not change the login item: \(error.localizedDescription)"
        }
    }
}

/// Posts a notification when a controller becomes usable or drops.
final class ControllerNotifier {
    static let shared = ControllerNotifier()

    private let lock = NSLock()
    private var readySides: Set<String> = []
    private var authorizationRequested = false

    private init() {}

    /// Unset means on, matching the toggle's default.
    private var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "showNotifications") as? Bool ?? true
    }

    /// UNUserNotificationCenter traps without a bundle identifier (for
    /// example when the binary is run outside its .app).
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    func requestAuthorizationIfNeeded() {
        lock.lock()
        let alreadyRequested = authorizationRequested
        authorizationRequested = true
        lock.unlock()
        guard !alreadyRequested, isEnabled, let center else { return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                TelemetryStore.shared.append("Notification permission error: \(error.localizedDescription)",
                                             level: .warning)
            } else if !granted {
                TelemetryStore.shared.append("Notifications are turned off for JoyCon2Mac in System Settings.",
                                             level: .info)
            }
        }
    }

    /// Called for every controller status the daemon reports. Safe from any
    /// thread. Only transitions into and out of "ready" produce a banner.
    func controllerStatusChanged(side: String, name: String, status: String) {
        let becameReady: Bool
        let dropped: Bool
        lock.lock()
        let wasReady = readySides.contains(side)
        switch status {
        case "ready":
            becameReady = !wasReady
            dropped = false
            readySides.insert(side)
        case "disconnected", "daemonStopped", "connectFailed":
            becameReady = false
            dropped = wasReady
            readySides.remove(side)
        default:
            becameReady = false
            dropped = false
        }
        lock.unlock()

        guard isEnabled, becameReady || dropped else { return }
        requestAuthorizationIfNeeded()
        let label = side == "right" ? "Right Joy-Con" : "Left Joy-Con"
        post(title: becameReady ? "\(label) connected" : "\(label) disconnected",
             body: name,
             identifier: "controller.\(side)")
    }

    func daemonRecovered(reason: String) {
        guard isEnabled else { return }
        post(title: "JoyCon2Mac restarted its daemon", body: reason, identifier: "daemon.recovery")
    }

    /// Forget who was connected, e.g. when the daemon stops.
    func reset() {
        lock.lock()
        readySides.removeAll()
        lock.unlock()
    }

    private func post(title: String, body: String, identifier: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // Reusing the identifier replaces the previous banner for that
        // controller instead of stacking a history of connects and drops.
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}
