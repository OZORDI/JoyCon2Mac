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
    // Collapsing the sidebar leaves an icon rail instead of nothing. The rail
    // is not a narrow sidebar: the system sidebar is hidden as usual (so the
    // toolbar spans the window and the sidebar button sits by the window
    // controls) and the rail is drawn at the leading edge of the detail.
    @AppStorage("sidebar.compact") private var compactSidebar = false
    // On expanding, macOS keeps the page still while the glass sidebar
    // slides in and then narrows it in one step. The rail stays until that
    // step and goes in the same layout pass (see `body`), so the page moves
    // once. Removing it at the click made the page jump left first.
    @State private var expandingFromRail = false
    @State private var compactDetailWidth: CGFloat = 0
    @State private var detailWidth: CGFloat = 0
    // Page width with the full sidebar showing, to know how wide it is.
    @State private var expandedDetailWidth: CGFloat = 0
    // macOS moves the page in one step when the sidebar opens or closes.
    // The page is drawn offset back to where it was and then eased to its
    // new place, so the step reads as a glide.
    @State private var pageGlideOffset: CGFloat = 0
    // macOS widens the page about 100 ms before it reports the collapse. The
    // split view's own collapsed flag is already set then, so the rail and
    // the glide start with the widening instead of after it.
    @State private var collapsingToRail = false
    // Set at the first width change of a collapse, when AppKit's flag is
    // still true; it reads false again by the time the page jumps.
    @State private var collapseArmed = false
    @State private var collapseFallback: DispatchWorkItem?
    @State private var splitView = SplitViewLocator()
    @State private var expandFallback: DispatchWorkItem?

    private var selectedSection: AppSection {
        selection ?? .controllers
    }

    var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { compactSidebar ? .detailOnly : .all },
            set: { compactSidebar = ($0 == .detailOnly) }
        )) {
            sidebar
                .background(SplitViewFinder(locator: splitView))
        } detail: {
            GeometryReader { geometry in
                let width = geometry.size.width
                // Shown while collapsed, and while expanding until the page
                // narrows (the sidebar has arrived).
                // The frame in which macOS moves the page. The rail change and
                // the glide's starting offset are worked out here, in the same
                // layout pass, so that frame is never drawn at the new place;
                // `onChange(of: width)` then starts the glide from the same
                // offset.
                let sidebarArrived = expandingFromRail && width < compactDetailWidth - 1
                let collapseStep = width - expandedDetailWidth
                let sidebarLeft = collapseArmed && !collapsingToRail
                    && collapseStep > Self.railTotalWidth
                let showRail = (compactSidebar || collapsingToRail || expandingFromRail || sidebarLeft)
                    && !sidebarArrived
                let startOffset: CGFloat? = sidebarArrived
                    ? Self.railTotalWidth - (compactDetailWidth - width)
                    : (sidebarLeft ? collapseStep - Self.railTotalWidth : nil)
                HStack(spacing: 0) {
                    if showRail {
                        // Appears at full width with no layout animation,
                        // only a fade (inside SidebarRail). Sliding it in
                        // pushed the page a second time right after macOS
                        // had moved it.
                        SidebarRail(selection: $selection,
                                    controllerCount: daemonBridge.connectedControllerCount)
                        Divider()
                    }
                    detail
                        .offset(x: startOffset ?? pageGlideOffset)
                }
                .onAppear {
                    detailWidth = width
                    if compactSidebar { compactDetailWidth = width } else { expandedDetailWidth = width }
                }
                .onChange(of: width) { newWidth in
                    detailWidth = newWidth
                    if compactSidebar {
                        compactDetailWidth = newWidth
                    } else if expandingFromRail && newWidth < compactDetailWidth - 1 {
                        // The sidebar arrived: the page moved right by the
                        // sidebar's width, less the rail that just went.
                        let sidebarWidth = compactDetailWidth - newWidth
                        endExpanding()
                        glidePage(from: Self.railTotalWidth - sidebarWidth)
                    } else if !expandingFromRail && !collapsingToRail {
                        if splitView.sidebarCollapsed && !collapseArmed {
                            armCollapse()
                        }
                        let step = newWidth - expandedDetailWidth
                        if collapseArmed && step > Self.railTotalWidth {
                            beginCollapsing(pageMovedLeftBy: step)
                        } else if !collapseArmed {
                            expandedDetailWidth = newWidth
                        }
                    }
                }
            }
            .onChange(of: compactSidebar) { compact in
                if compact {
                    // macOS widens the page just before reporting the
                    // collapse, so the width change above saw compact=false.
                    compactDetailWidth = detailWidth
                    endExpanding()
                    if collapsingToRail {
                        // Rail and glide already started with the widening.
                        endCollapsing()
                    } else {
                        // Collapsed some other way (e.g. at launch or by
                        // narrowing the window): glide if the page moved.
                        let sidebarWidth = detailWidth - expandedDetailWidth
                        if sidebarWidth > Self.railTotalWidth {
                            glidePage(from: sidebarWidth - Self.railTotalWidth)
                        }
                    }
                } else {
                    expandingFromRail = true
                    // In case the page never narrows (e.g. a very narrow window).
                    let fallback = DispatchWorkItem { endExpanding() }
                    expandFallback = fallback
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: fallback)
                }
            }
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
    /// Rail plus its divider.
    private static let railTotalWidth: CGFloat = 61

    private func glidePage(from offset: CGFloat) {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { pageGlideOffset = offset }
        withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
            pageGlideOffset = 0
        }
    }

    private func armCollapse() {
        collapseArmed = true
        let fallback = DispatchWorkItem {
            if !collapsingToRail && !compactSidebar { collapseArmed = false }
        }
        collapseFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: fallback)
    }

    private func beginCollapsing(pageMovedLeftBy step: CGFloat) {
        collapseFallback?.cancel()
        collapseArmed = false
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { collapsingToRail = true }
        glidePage(from: step - Self.railTotalWidth)
        // If the collapse is never reported, put things back.
        let fallback = DispatchWorkItem {
            if !compactSidebar { endCollapsing() }
        }
        collapseFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: fallback)
    }

    private func endCollapsing() {
        collapseFallback?.cancel()
        collapseFallback = nil
        collapseArmed = false
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { collapsingToRail = false }
    }

    private func endExpanding() {
        expandFallback?.cancel()
        expandFallback = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { expandingFromRail = false }
    }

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

// MARK: - Split view lookup

/// Reference to the window's AppKit split view, to read whether the sidebar
/// is collapsed before SwiftUI reports it.
final class SplitViewLocator {
    weak var controller: NSSplitViewController?
    var sidebarCollapsed: Bool { controller?.splitViewItems.first?.isCollapsed ?? false }
}

private struct SplitViewFinder: NSViewRepresentable {
    let locator: SplitViewLocator

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard locator.controller == nil else { return }
        DispatchQueue.main.async {
            var ancestor: NSView? = view
            while let current = ancestor, !(current is NSSplitView) { ancestor = current.superview }
            locator.controller = (ancestor as? NSSplitView)?.delegate as? NSSplitViewController
        }
    }
}

// MARK: - Icon rail shown while the sidebar is collapsed

/// The sidebar's rows as icons only, in the same groups. The name of each
/// pane is its tooltip and accessibility label; the controller count, which
/// has no room here, becomes a small dot.
private struct SidebarRail: View {
    @Binding var selection: AppSection?
    let controllerCount: Int
    @State private var visible = false

    var body: some View {
        icons
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeOut(duration: 0.28)) { visible = true }
            }
    }

    private var icons: some View {
        VStack(spacing: 6) {
            item(.controllers, dot: controllerCount > 0)
            groupGap
            item(.gamepad)
            item(.mouse)
            item(.gyro)
            item(.nfc)
            groupGap
            item(.settings)
            Spacer(minLength: 0)
        }
        .padding(.top, 14)
        .frame(width: 60)
        .frame(maxHeight: .infinity)
    }

    private var groupGap: some View {
        Color.clear.frame(height: 10)
    }

    private func item(_ section: AppSection, dot: Bool = false) -> some View {
        let isSelected = (selection ?? .controllers) == section
        return Button {
            selection = section
        } label: {
            Image(systemName: section.icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isSelected ? Color.primary.opacity(0.08) : Color.clear)
                )
                .overlay(alignment: .topTrailing) {
                    if dot {
                        Circle()
                            .fill(Color.secondary)
                            .frame(width: 7, height: 7)
                            .offset(x: -5, y: 5)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(section.rawValue)
        .accessibilityLabel(section.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
