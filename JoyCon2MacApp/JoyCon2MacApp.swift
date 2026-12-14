import SwiftUI
import AppKit

@main
struct JoyCon2MacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var daemonBridge = DaemonBridge.shared
    
    var body: some Scene {
        // Main window
        WindowGroup {
            MainWindow()
                .environmentObject(daemonBridge)
                .environmentObject(daemonBridge.controllerStore)
                .environmentObject(daemonBridge.overviewStore)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            SidebarCommands()
            // Every toolbar action is also reachable from the menu bar.
            CommandMenu("Daemon") {
                Button(daemonBridge.isDaemonRunning ? "Stop Daemon" : "Start Daemon") {
                    daemonBridge.isDaemonRunning ? daemonBridge.stopDaemon() : daemonBridge.startDaemon()
                }
                Button("Restart Daemon") {
                    daemonBridge.restartDaemon()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
        
        // Settings window
        Settings {
            SettingsView()
                .environmentObject(daemonBridge)
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var daemonBridge: DaemonBridge? = DaemonBridge.shared
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Create menu bar icon
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "JoyCon2Mac")
            button.action = #selector(togglePopover)
            button.target = self
        }
        
        // Setup menu
        setupMenu()
        
        daemonBridge = DaemonBridge.shared
        activateBundledDriver()
    }

    func applicationWillTerminate(_ notification: Notification) {
        daemonBridge?.stopDaemonBeforeExit()
    }

    private func activateBundledDriver() {
        DriverExtensionInstaller.shared.activate { [weak self] status, shouldRestartDaemon in
            DispatchQueue.main.async {
                self?.daemonBridge?.driverInstallStatus = status
                if shouldRestartDaemon {
                    self?.daemonBridge?.restartDaemon()
                }
            }
        }
    }
    
    @objc func togglePopover() {
        // Show main window
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first?.makeKeyAndOrderFront(nil)
    }
    
    func setupMenu() {
        let menu = NSMenu()
        
        menu.addItem(NSMenuItem(title: "Show Window", action: #selector(togglePopover), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Mouse Mode: Normal", action: #selector(toggleMouseMode), keyEquivalent: "m"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        
        statusItem?.menu = menu
    }
    
    @objc func toggleMouseMode() {
        daemonBridge?.toggleMouseMode()
    }
}
