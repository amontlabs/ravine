import AppKit
import Carbon.HIToolbox
import Darwin
import RavineAppCore
import RavineClient
import SwiftUI

/// The coordinate space of the window, including its custom titlebar.
enum ShellSpace {
    static let name = "ravine.shell"
}

// MARK: - What the shell reads from the store

extension RavineStore {
    /// The computer the window shows, if it shows one.
    var activeComputerId: UInt64? {
        if case .computer(let id) = activeView { return id }
        return nil
    }

    var visibleDockHost: DockHost? {
        guard let projection else { return nil }
        if let id = activeComputerId, projection.computer(id) != nil { return .computer(id) }
        return .overview
    }

    /// Every computer, in the order used by the Go menu and computer switcher.
    var peerComputers: [ComputerRow] {
        guard let p = projection else { return [] }
        let byId = Dictionary(p.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UInt64>()
        var out = peerTabOrder.compactMap { id -> ComputerRow? in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
        for c in p.computers where seen.insert(c.id).inserted { out.append(c) }
        return out
    }

    /// The mark of the connection to the engine.
    var connectionMark: EngineConnection {
        switch connectionState {
        case .live: .connected
        case .syncing, .resyncing: .connecting
        case .disconnected: .disconnected
        }
    }

    /// The name of a computer the engine's state holds or held in this history.
    func computerName(_ id: UInt64) -> String? {
        projection?.computer(id)?.name ?? observedComputerNames[id]
    }
}

// MARK: - Root

/// The window: a 40pt titlebar over three collapsible strips (confirmation, health, waiting asks)
/// and the stage. The computer switcher, floating panels and notices float above everything.
struct RootShellView<OverviewContent: View, WorkspaceContent: View>: View {
    let store: RavineStore
    let shell: ShellState
    private let overview: (_ onOpenNewComputer: @escaping () -> Void) -> OverviewContent
    private let workspace: (_ computerId: UInt64, _ onOpenSecrets: @escaping () -> Void) -> WorkspaceContent

    @State private var isFullScreen = false
    /// Where the traffic lights end, as the window reports it.
    @State private var leadingChromeInset = TopBar.defaultLeadingInset
    @State private var windowWidth: CGFloat = 1260
    @Environment(\.palette) private var palette
    @Environment(\.fleet) private var fleet

    init(
        store: RavineStore,
        shell: ShellState,
        @ViewBuilder overview: @escaping (_ onOpenNewComputer: @escaping () -> Void) -> OverviewContent,
        @ViewBuilder workspace: @escaping (_ computerId: UInt64, _ onOpenSecrets: @escaping () -> Void) -> WorkspaceContent
    ) {
        self.store = store
        self.shell = shell
        self.overview = overview
        self.workspace = workspace
    }

    private var isNarrow: Bool { windowWidth < Metrics.narrowBreakpoint }
    private var isExtraNarrow: Bool { windowWidth < Metrics.extraNarrowBreakpoint }

    var body: some View {
        VStack(spacing: 0) {
            TopBar(
                store: store,
                shell: shell,
                isFullScreen: isFullScreen,
                leadingChromeInset: leadingChromeInset,
                narrow: isNarrow,
                extraNarrow: isExtraNarrow
            )
            .zIndex(1)

            ShellConfirmationStrip(store: store, shell: shell, narrow: isNarrow)
                .zIndex(0)
            ShellHealthStrip(store: store, shell: shell)
                .zIndex(0)
            ShellWaitingAsksStrip(store: store, narrow: isNarrow)
                .zIndex(0)

            HStack(spacing: 0) {
                if let fleet, !fleet.remoteHosts.isEmpty {
                    FleetHostSidebar(fleet: fleet, shell: shell)
                }
                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            .zIndex(0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.e1)
        .coordinateSpace(name: ShellSpace.name)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0, abs(width - windowWidth) > 0.5 {
                windowWidth = width
            }
        }
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if shell.showsSwitcher {
                    PeerSwitcherLayer(store: store, shell: shell)
                        .transition(PanelFade())
                }
            }
            .ravineAnimation(Motion.hover, value: shell.showsSwitcher)
        }
        .overlay {
            ZStack {
                panelLayer
            }
            .ravineAnimation(Motion.select, value: shell.panel)
        }
        .overlay(alignment: .bottomTrailing) {
            ToastOverlay(store: store)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowChrome(isFullScreen: $isFullScreen, leadingChromeInset: $leadingChromeInset))
        .background(ShellEscapeMonitor(store: store, shell: shell))
        .background { FleetApertureClockObserver(store: store) }
        .environment(\.shellState, shell)
        .environment(\.shellEscape, handleEscape)
        .environment(\.shellWindowWidth, windowWidth)
        .onExitCommand { handleEscape() }
        .onAppear { KeyboardFocusTracker.shared.install() }
        .task(id: FleetPollKey(epoch: store.epoch, isLive: store.connectionState.isLive)) {
            guard store.connectionState.isLive else { return }
            while !Task.isCancelled && store.connectionState.isLive {
                if FleetFollow.isVisible {
                    await store.pollFleetRecords(activeOnly: true)
                }
                do { try await Task.sleep(for: .seconds(FleetFollow.pollSeconds)) } catch { return }
            }
        }
        .onChange(of: store.visibleDockHost, initial: true) { _, host in
            AppKitTracerBridge.shared.noteDockHostChanged(host)
        }
        .onChange(of: store.projection?.history) { _, _ in
            shell.retainComputerDocks(in: [])
            shell.cancelConfirmation()
        }
        .onChange(of: store.peerTabOrder) { _, order in
            shell.retainComputerDocks(in: Set(order))
            if let id = store.activeComputerId, !order.contains(id) {
                store.showOverview()
            }
        }
    }

    @ViewBuilder
    private var stage: some View {
        if store.projection == nil {
            WaitingForEngineView(store: store)
        } else {
            switch store.activeView {
            case .overview:
                overviewStage
            case .computer(let id):
                if store.projection?.computer(id) != nil {
                    HStack(spacing: 0) {
                        workspace(id) {
                            shell.openDock(.secrets(returnToBoundary: true), for: .computer(id))
                        }
                    }
                    .id(id)
                } else {
                    overviewStage
                }
            }
        }
    }

    private var overviewStage: some View {
        let showsSecrets = shell.dock(for: .overview)?.isSecrets == true
        return HStack(spacing: 0) {
            overview { shell.open(.newComputer) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            SlidingSidePanel(
                isOpen: showsSecrets,
                width: Metrics.dockWidth,
                background: palette.e2,
                animation: Motion.dock
            ) {
                DockColumn(
                    host: .overview,
                    content: .secrets(returnToBoundary: false),
                    isPresented: showsSecrets,
                    drawsLeadingHairline: false
                ) {
                    SecretsDockContent(store: store, shell: shell, host: .overview)
                }
            }
        }
    }

    @ViewBuilder
    private var panelLayer: some View {
        switch shell.panel {
        case .newComputer:
            NewComputerPanel(store: store, fleet: fleet) { shell.close(.newComputer) }
                .transition(PanelFade())
        case .jumpTo:
            JumpToPalette(store: store, shell: shell, fleet: fleet)
                .transition(PanelFade())
        case .extensions:
            ExtensionsPanel(store: store, computer: store.activeComputerId) { shell.close(.extensions) }
                .transition(PanelFade())
        case .hosts:
            if let fleet {
                HostsPanel(fleet: fleet, shell: shell) { shell.close(.hosts) }
                    .transition(PanelFade())
            }
        case nil:
            EmptyView()
        }
    }

    private func handleEscape() {
        shell.unwindEscape(in: store)
    }

    private struct FleetPollKey: Equatable {
        let epoch: UInt64
        let isLive: Bool
    }
}

/// Keeps every computer's aperture decaying across both Overview and Workspace, isolated from
/// `RootShellView.body` so decay ticks never rebuild the shell.
private struct FleetApertureClockObserver: View {
    let store: RavineStore

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .task(id: FleetFollow.apertureClockKey(store: store)) {
                guard let next = FleetFollow.nextApertureChange(store: store) else { return }
                let delay = max(0, TimelineAxis.span(GrainBenchClock.nowNs(), next)) / 1_000_000_000
                do { try await Task.sleep(for: .seconds(delay + 0.01)) } catch { return }
                let now = GrainBenchClock.nowNs()
                for computer in store.fleetSummary.computers {
                    if let due = store.feed(computer.id).aperture.nextChangeNs, due <= now {
                        store.refreshApertureClock(computer: computer.id, nowNs: now)
                    }
                }
            }
    }
}

@MainActor
private enum FleetFollow {
    static let pollSeconds: Double = 4

    struct ClockEntry: Equatable {
        let id: UInt64
        let nextChangeNs: Int64?
    }

    static var isVisible: Bool {
        (RavineMainWindow.current ?? NSApp.mainWindow)?.occlusionState.contains(.visible) ?? false
    }

    static func apertureClockKey(store: RavineStore) -> [ClockEntry] {
        store.fleetSummary.computers.map {
            ClockEntry(id: $0.id, nextChangeNs: store.feed($0.id).aperture.nextChangeNs)
        }
    }

    static func nextApertureChange(store: RavineStore) -> Int64? {
        store.fleetSummary.computers.compactMap { store.feed($0.id).aperture.nextChangeNs }.min()
    }
}

/// Window-level Escape & `⌘↩` monitor so Escape always closes overlays or cancels confirmation
/// strips even while a text field holds focus, `⌘↩` confirms an open confirmation strip, and
/// Escape unwinds open docks or Receipt scope when the window holds first responder.
struct ShellEscapeMonitor: NSViewRepresentable {
    let store: RavineStore
    let shell: ShellState

    func makeNSView(context: Context) -> Host {
        let host = Host(frame: .zero)
        update(host)
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        update(host)
    }

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        host.removeMonitor()
    }

    private func update(_ host: Host) {
        let store = store
        let shell = shell
        host.handle = { event, window in
            Self.handle(event: event, in: window, store: store, shell: shell)
        }
    }

    @MainActor
    static func handle(event: NSEvent, in window: NSWindow, store: RavineStore, shell: ShellState) -> Bool {
        guard !hasVisiblePopoverOrSheet(on: window) else { return false }

        let modifiers = event.modifierFlags.intersection([.command, .option, .control])

        // ⌘↩ confirms the open confirmation strip directly under the titlebar.
        if event.keyCode == UInt16(kVK_Return), modifiers == .command, shell.overlay == .none,
           let confirmation = shell.pendingConfirmation, confirmation.holds(in: store),
           let action = confirmation.action {
            let pinnedHistory = confirmation.history
            shell.cancelConfirmation()
            store.submit(action, history: pinnedHistory)
            return true
        }

        guard event.keyCode == UInt16(kVK_Escape), modifiers.isEmpty else { return false }

        if shell.overlay != .none || shell.pendingConfirmation != nil {
            shell.unwindEscape(in: store)
            return true
        }

        let responder = window.firstResponder
        let windowHoldsFocus = responder === window || responder === window.contentView
        guard windowHoldsFocus else { return false }

        let host = shell.currentDockHost(for: store)
        let hasDock = shell.dock(for: host) != nil
        let hasInspector = store.activeComputerId.map { id in
            shell.isInspectorOpen(computer: id, lens: store.lens(of: id))
        } ?? false
        let inReceipt = store.activeComputerId.map { !store.scope(of: $0).isLive } ?? false
        guard hasDock || hasInspector || inReceipt else { return false }

        shell.unwindEscape(in: store)
        return true
    }

    @MainActor
    static func hasVisiblePopoverOrSheet(on window: NSWindow) -> Bool {
        if window.attachedSheet != nil { return true }
        return window.childWindows?.contains { child in
            child.isVisible && (child is NSPanel || NSStringFromClass(type(of: child)).contains("Popover"))
        } == true
    }

    final class Host: NSView {
        fileprivate var handle: ((NSEvent, NSWindow) -> Bool)?
        nonisolated(unsafe) private var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, event.window === window,
                      self.handle?(event, window) == true
                else { return event }
                return nil
            }
        }

        fileprivate func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

private struct ShellEscapeKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable () -> Void = {}
}

extension EnvironmentValues {
    /// Escape that nothing inside the stage claimed: closes the top overlay or current dock,
    /// then returns a receipt to Live.
    var shellEscape: @MainActor @Sendable () -> Void {
        get { self[ShellEscapeKey.self] }
        set { self[ShellEscapeKey.self] = newValue }
    }
}

// MARK: - Top bar

private struct TopBar: View {
    let store: RavineStore
    let shell: ShellState
    let isFullScreen: Bool
    let leadingChromeInset: CGFloat
    let narrow: Bool
    let extraNarrow: Bool

    @State private var sshCopied = false
    @State private var sshCopyToken: UInt64 = 0
    @State private var sshPopoverOpen = false
    @Environment(\.palette) private var palette
    @Environment(\.fleet) private var fleetStore
    @Environment(\.fleetHost) private var fleetHost

    nonisolated static var defaultLeadingInset: CGFloat {
        if #available(macOS 26, *) { return 76 }
        return 72
    }

    var body: some View {
        let fleet = store.fleetSummary
        let activeId = store.activeComputerId
        let active = fleet.computers.first { $0.id == activeId }

        HStack(spacing: 6) {
            overviewButton

            if let active {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
                    .padding(.horizontal, -2)
                    .accessibilityHidden(true)

                ComputerSwitcher(store: store, shell: shell, computer: active)

                waitingPill(fleet, activeId: active.id)

                if let alias = active.sshAlias {
                    sshCopyButton(computer: active, alias: alias)
                }
            }

            Spacer(minLength: 6)

            trailingControls(fleet: fleet, active: active)
        }
        .padding(.leading, isFullScreen ? 14 : leadingChromeInset)
        .padding(.trailing, 10)
        .frame(height: DesignTokens.Layout.titlebarHeight)
        .background(WindowDragHandle())
        .background(palette.e2, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .ravineAnimation(Motion.select, value: isFullScreen)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.topBar)
        .accessibilityLabel("Top bar")
        .onChange(of: activeId) { _, _ in
            sshCopied = false
            sshPopoverOpen = false
        }
        .task(id: SshRead(computer: activeId, connected: store.connectionState.isLive)) {
            if let activeId, active?.sshAlias == nil, store.connectionState.isLive {
                await store.loadSshInfo(computer: activeId)
            }
        }
        .task(id: sshCopyToken) {
            guard sshCopied else { return }
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            sshCopied = false
        }
    }

    private struct SshRead: Equatable {
        let computer: UInt64?
        let connected: Bool
    }

    private var overviewButton: some View {
        Button(action: openOverview) {
            HStack(spacing: 7) {
                RavineLogoMark(size: 18)
                Text("Overview")
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
            }
        }
        .buttonStyle(TitlebarFlatButtonStyle(active: false, leadingPadding: 5, trailingPadding: 8))
        .help("Overview (⌘1)")
        .accessibilityIdentifier(RavineAccessibilityID.topBarOverview)
        .tracedTopBarFrame(RavineAccessibilityID.topBarOverview)
    }

    @ViewBuilder
    private func waitingPill(_ fleet: FleetSummary, activeId: UInt64) -> some View {
        let otherPeers = fleet.otherPeersWaitingCount(excluding: activeId)
        if otherPeers > 0 {
            let spoken = otherPeers == 1
                ? "1 other computer needs you"
                : "\(otherPeers) other computers need you"
            FleetWaitingPill(count: otherPeers, narrow: narrow, action: openOverview)
                .help(spoken)
                .accessibilityLabel(spoken)
                .accessibilityIdentifier(RavineAccessibilityID.topBarWaiting)
                .tracedTopBarFrame(RavineAccessibilityID.topBarWaiting)
        }
    }

    private func sshCopyButton(computer: FleetComputerSummary, alias: String) -> some View {
        // `ssh api` on this Mac, `ssh api.devbox` for a computer of a remote server.
        // Enabled, a click copies the short command; until then, a click opens SSH details.
        let shortCommand = "ssh \(fleetHost.host.qualifiedName(alias))"
        let sshEnabled = fleetStore?.localSshInclude.isEnabled ?? true
        let showsPopoverMode = fleetStore != nil && !sshEnabled
        let command = fleetStore?.sshCommandFor(host: fleetHost.host, bareAlias: alias) ?? shortCommand
        let copyDisabled = !showsPopoverMode && computer.state != .running

        return HStack(spacing: 0) {
            WidthLockedCopyButton(
                copied: !showsPopoverMode && sshCopied,
                help: showsPopoverMode
                    ? DesignCopy.Onboarding.enableSsh
                    : (copyDisabled ? "Computer is not running" : "Copy the SSH command"),
                accessibilityTitle: showsPopoverMode
                    ? "\(DesignCopy.Onboarding.sshDetails), \(shortCommand)"
                    : "Copy SSH command, \(command)",
                accessibilityID: RavineAccessibilityID.topBarSshCopy,
                isDisabled: copyDisabled,
                active: showsPopoverMode && sshPopoverOpen,
                style: .machined
            ) {
                if showsPopoverMode {
                    sshPopoverOpen.toggle()
                } else {
                    Clipboard.copy(command)
                    sshCopied = true
                    sshCopyToken &+= 1
                }
            } idleContent: {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.ink2)
                        .accessibilityHidden(true)
                    Text(verbatim: showsPopoverMode ? shortCommand : command)
                        .font(RavineFonts.monoFont(size: 12, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: showsPopoverMode ? "chevron.down" : "doc.on.doc")
                        .font(.system(size: showsPopoverMode ? 9.5 : 10.5, weight: showsPopoverMode ? .semibold : .medium))
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                }
            }
        }
        .id(computer.id)
        .tracedTopBarFrame(RavineAccessibilityID.topBarSshCopy)
        .popover(isPresented: $sshPopoverOpen, arrowEdge: .bottom) {
            if let fleetStore {
                TopBarSshPopover(
                    fleet: fleetStore,
                    computerName: computer.name,
                    shortCommand: shortCommand,
                    fallbackCommand: fleetStore.sshCommandFor(host: fleetHost.host, bareAlias: alias))
            }
        }
    }

    @ViewBuilder
    private func recorderBehindPill(_ fleet: FleetSummary) -> some View {
        if store.connectionState.isLive, fleet.recorderState == .behind, !fleet.computers.isEmpty {
            let lagText: String? = if !extraNarrow, let lag = fleet.recorderLag, lag > 0 {
                " · \(WorkbenchFormat.number(lag)) event\(lag == 1 ? "" : "s")"
            } else {
                nil
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(palette.amber)
                    .frame(width: 6, height: 6)
                Text(verbatim: "Recorder behind\(lagText ?? "")")
                    .font(RavineFonts.font(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.amber)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .frame(height: 20)
            .background(Capsule().fill(palette.amberWash))
            .overlay(Capsule().strokeBorder(palette.amber.opacity(0.35), lineWidth: 1))
            .fixedSize()
            .help("Newest events not yet written")
            .accessibilityElement(children: .combine)
        }
    }

    private func trailingControls(fleet: FleetSummary, active: FleetComputerSummary?) -> some View {
        let host = shell.currentDockHost(for: store)
        let count = fleet.secretCount
        let secretsOpen = shell.dock(for: host)?.isSecrets == true

        return HStack(spacing: 6) {
            recorderBehindPill(fleet)

            if active == nil {
                Button { shell.toggle(.newComputer) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .medium))
                            .accessibilityHidden(true)
                        Text("New computer")
                    }
                }
                .buttonStyle(TitlebarMachinedButtonStyle(active: shell.panel == .newComputer))
                .help("New computer (⌘N)")
                .accessibilityIdentifier(RavineAccessibilityID.topBarNewComputer)
                .tracedTopBarFrame(RavineAccessibilityID.topBarNewComputer)
            }

            Button { shell.toggle(.jumpTo) } label: {
                if narrow {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.ink2)
                            .accessibilityHidden(true)
                        Text("Jump to")
                        Keycap(text: DesignCopy.Shortcut.jumpTo)
                    }
                }
            }
            .buttonStyle(TitlebarMachinedButtonStyle(active: shell.panel == .jumpTo, iconOnly: narrow))
            .help("Jump to (⌘K)")
            .accessibilityLabel("Jump to")
            .accessibilityIdentifier(RavineAccessibilityID.topBarJumpTo)
            .tracedTopBarFrame(RavineAccessibilityID.topBarJumpTo)

            Button { shell.toggleSecrets(for: host) } label: {
                Image(systemName: "key.horizontal")
                    .font(.system(size: 12, weight: .medium))
                    .accessibilityHidden(true)
            }
            .buttonStyle(TitlebarMachinedButtonStyle(active: secretsOpen, iconOnly: true))
            .help("Secrets (⌘5)")
            .accessibilityLabel("Secrets")
            .accessibilityValue(Text(verbatim: "\(count)"))
            .accessibilityAddTraits(secretsOpen ? .isSelected : [])
            .accessibilityIdentifier(RavineAccessibilityID.topBarSecrets)
            .tracedTopBarFrame(RavineAccessibilityID.topBarSecrets)
        }
    }

    private func openOverview() {
        shell.close()
        store.showOverview()
    }
}

private struct TopBarSshPopover: View {
    let fleet: FleetStore
    let computerName: String
    let shortCommand: String
    let fallbackCommand: String

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(DesignCopy.Onboarding.sshTitle) · \(computerName)")
                .font(RavineFonts.font(size: 10, weight: .medium))
                .textCase(.uppercase)
                .tracking(0.9)
                .foregroundStyle(palette.ink3)
                .accessibilityAddTraits(.isHeader)

            SshEnableSection(
                fleet: fleet,
                enabledCommand: shortCommand,
                fallbackCommand: fallbackCommand)
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        .background(palette.e3)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.topBarSshPopover)
        .onAppear {
            fleet.refreshLocalSshInclude()
        }
    }
}

private struct FleetWaitingPill: View {
    let count: Int
    let narrow: Bool
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.amber)
                    .frame(width: 6, height: 6)
                Text(verbatim: narrow ? "\(count)" : "\(count) waiting")
                    .font(RavineFonts.font(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.amber)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule().fill(hovering ? palette.amber.opacity(0.18) : palette.amberWash))
            .overlay(Capsule().strokeBorder(palette.amber.opacity(0.35), lineWidth: 1))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

// MARK: - Confirmation strip

/// 40pt inline confirmation strip directly under the titlebar for Stop, Drop or Restore,
/// smoothly collapsing via `CollapsibleStrip` with zero mid-fold blanking.
private struct ShellConfirmationStrip: View {
    let store: RavineStore
    let shell: ShellState
    let narrow: Bool

    @State private var displayed: DestructiveConfirmation?
    @Environment(\.palette) private var palette

    private var active: DestructiveConfirmation? {
        guard let pending = shell.pendingConfirmation, pending.holds(in: store) else { return nil }
        return pending
    }

    var body: some View {
        CollapsibleStrip(isOpen: active != nil) {
            if let confirmation = active ?? displayed {
                stripContent(confirmation)
            }
        }
        .onChange(of: active, initial: true) { _, next in
            if let next {
                displayed = next
            } else if shell.pendingConfirmation != nil {
                shell.cancelConfirmation()
            }
        }
    }

    private func stripContent(_ confirmation: DestructiveConfirmation) -> some View {
        let isDanger = confirmation.kind == .drop
        let name = store.computerName(confirmation.computer) ?? "computer #\(confirmation.computer)"
        let verb = Self.verb(for: confirmation.kind)
        let question = Self.question(for: confirmation, name: name)
        let consequence = Self.consequence(for: confirmation.kind)

        return HStack(spacing: 10) {
            Text(verbatim: question)
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .fixedSize()

            Text(consequence)
                .font(.ravine(.body))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if confirmation.kind == .restoreCheckpoint, !narrow {
                Text("Takes a before-restore checkpoint first.")
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize()
            }

            Button {
                shell.cancelConfirmation()
            } label: {
                Text("Cancel")
            }
            .buttonStyle(TitlebarMachinedButtonStyle())

            ConfirmationActionButton(verb: verb, isDanger: isDanger) {
                confirm(confirmation)
            }
            .disabled(!confirmation.holds(in: store))
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 40)
        .background {
            ZStack {
                palette.e2
                if isDanger {
                    palette.carmine.opacity(0.07)
                }
            }
        }
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isDanger ? palette.carmine : palette.ink2)
                .frame(width: 2)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question)
    }

    private func confirm(_ confirmation: DestructiveConfirmation) {
        guard confirmation.holds(in: store), let action = confirmation.action else {
            shell.cancelConfirmation()
            return
        }
        let pinnedHistory = confirmation.history
        shell.cancelConfirmation()
        store.submit(action, history: pinnedHistory)
    }

    static func verb(for kind: UserAction.Kind) -> String {
        switch kind {
        case .stop: "Stop"
        case .drop: "Drop"
        case .restoreCheckpoint: "Restore"
        default: kind.title
        }
    }

    static func question(for confirmation: DestructiveConfirmation, name: String) -> String {
        if confirmation.kind == .restoreCheckpoint, let cp = confirmation.checkpoint {
            return "Restore \(name) to #\(cp)?"
        }
        return "\(verb(for: confirmation.kind)) \(name)?"
    }

    static func consequence(for kind: UserAction.Kind) -> String {
        switch kind {
        case .stop: DesignCopy.Consequence.stop
        case .drop: DesignCopy.Consequence.drop
        case .restoreCheckpoint: DesignCopy.Consequence.restore
        default: kind.consequence ?? ""
        }
    }
}

private struct ConfirmationActionButton: View {
    let verb: String
    let isDanger: Bool
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let fg: Color = isDanger ? .white : palette.invInk
        let bg: Color = isDanger ? palette.dangerBg : palette.inv
        let hoverOverlay: Color = isDanger
            ? .black.opacity(hovering ? 0.12 : 0)
            : (palette.isDark ? .black.opacity(hovering ? 0.10 : 0) : .white.opacity(hovering ? 0.14 : 0))

        Button(action: action) {
            HStack(spacing: 6) {
                Text(verb)
                Text("⌘↩")
                    .font(RavineFonts.monoFont(size: 10.5, weight: .medium))
                    .foregroundStyle(fg.opacity(0.65))
                    .padding(.horizontal, 4)
                    .frame(minHeight: 16)
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                            .strokeBorder(fg.opacity(0.65), lineWidth: 1)
                    )
            }
            .font(RavineFonts.font(size: 12.5, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background {
                MachinedBackground(fill: bg, layers: palette.shadow(.primaryLip), radius: Metrics.Radius.control)
                    .overlay(shape.fill(hoverOverlay))
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

// MARK: - Health strip

/// 28pt status rows under the confirmation strip: disconnected, recorder stopped, outcome
/// unknown, and failed record verification on the active computer.
private struct ShellHealthStrip: View {
    let store: RavineStore
    let shell: ShellState

    @State private var lastRows: [HealthRowModel] = []
    @Environment(\.palette) private var palette

    private var activeRows: [HealthRowModel] {
        guard store.projection != nil else { return [] }
        var rows: [HealthRowModel] = []
        let unknown = store.actions.underWay.filter(\.isUnknown)
        let unknownSaysIt = store.connectionState == .resyncing(reason: .outcomeUnknown) && !unknown.isEmpty

        if !store.connectionState.isLive, !unknownSaysIt {
            if !store.connectionState.isConnected {
                rows.append(.disconnected)
            } else {
                rows.append(.syncing(store.connectionState.userMessage))
            }
        } else if store.fleetSummary.recorderState == .stopped {
            rows.append(.recorderStopped(lastSeq: store.engineStatus.value?.recorderAckedSeq))
        }

        if let first = unknown.first {
            rows.append(.outcomeUnknown(Self.unknownSummary(first, more: unknown.count - 1, store: store)))
        }

        if let activeId = store.activeComputerId, let pin = store.feed(activeId).verifyFailure {
            rows.append(.verifyFailed(computer: activeId, seq: pin.seq))
        }

        return rows
    }

    var body: some View {
        let current = activeRows
        CollapsibleStrip(isOpen: !current.isEmpty) {
            VStack(spacing: 0) {
                ForEach(current.isEmpty ? lastRows : current) { row in
                    healthRow(row)
                }
            }
        }
        .onChange(of: current, initial: true) { _, next in
            if !next.isEmpty { lastRows = next }
        }
    }

    @ViewBuilder
    private func healthRow(_ row: HealthRowModel) -> some View {
        switch row {
        case .disconnected:
            HealthStripRow(tone: .neutral) {
                Circle().fill(palette.ink2).frame(width: 7, height: 7)
            } message: {
                let lead = Text("Not connected to Ravine's engine.").fontWeight(.semibold)
                Text("\(lead) Actions are off until it answers. Trying again.")
                    .foregroundStyle(palette.ink)
            } trailing: {
                Button("Reconnect now") { store.reconnectNow() }
                    .buttonStyle(TitlebarMachinedButtonStyle(compact: true))
            }

        case .syncing(let message):
            HealthStripRow(tone: .neutral) {
                BusySpinner(size: 11, color: palette.ink2)
            } message: {
                Text(message).foregroundStyle(palette.ink)
            } trailing: {
                EmptyView()
            }

        case .recorderStopped(let lastSeq):
            HealthStripRow(tone: .bad) {
                Circle().fill(palette.carmine).frame(width: 7, height: 7)
            } message: {
                let tail = lastSeq.map { " Last line written: event \(WorkbenchFormat.number($0))." } ?? ""
                let lead = Text("The recorder stopped.").fontWeight(.semibold)
                Text("\(lead) What computers do now is not recorded.\(tail)")
                    .foregroundStyle(palette.ink)
            } trailing: {
                EmptyView()
            }

        case .outcomeUnknown(let summary):
            HealthStripRow(tone: .neutral) {
                Text("?")
                    .font(RavineFonts.monoFont(size: 10, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 14, height: 14)
                    .overlay(Circle().strokeBorder(palette.ink2, lineWidth: 1))
            } message: {
                let lead = Text("Outcome unknown:").fontWeight(.semibold)
                Text("\(lead) \(summary)")
                    .foregroundStyle(palette.ink)
            } trailing: {
                EmptyView()
            }

        case .verifyFailed(let computer, let seq):
            HealthStripRow(tone: .bad) {
                Circle().fill(palette.carmine).frame(width: 7, height: 7)
            } message: {
                let heading = seq.map { "Verify failed at line \(WorkbenchFormat.number($0))" } ?? "Verify failed"
                Text(heading)
                    .fontWeight(.semibold)
                    .foregroundStyle(palette.ink)
            } trailing: {
                if let seq {
                    Button("Show") {
                        shell.requestRecordNavigation(computer: computer, action: .jump(seq))
                        store.selectLens(.record, computer: computer)
                    }
                    .buttonStyle(TitlebarMachinedButtonStyle(compact: true))
                }
            }
        }
    }

    static func unknownSummary(_ action: ActionUnderWay, more: Int, store: RavineStore) -> String {
        var what = action.kind.title
        if let subject = action.key.subject { what += " \(subject)" }
        if let computer = action.key.computer {
            what += " on \(store.computerName(computer) ?? "computer \(computer)")"
        }
        let rest = more > 0 ? " and \(more) more" : ""
        return "\(what)\(rest). It shows here once the engine's state says how it ended."
    }
}

private enum HealthRowModel: Equatable, Identifiable {
    case disconnected
    case syncing(String)
    case recorderStopped(lastSeq: UInt64?)
    case outcomeUnknown(String)
    case verifyFailed(computer: UInt64, seq: UInt64?)

    var id: String {
        switch self {
        case .disconnected: "disconnected"
        case .syncing: "syncing"
        case .recorderStopped: "recorderStopped"
        case .outcomeUnknown: "outcomeUnknown"
        case .verifyFailed(let computer, _): "verifyFailed-\(computer)"
        }
    }
}

private struct HealthStripRow<Leading: View, Message: View, Trailing: View>: View {
    enum Tone { case neutral, bad }

    let tone: Tone
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var message: () -> Message
    @ViewBuilder var trailing: () -> Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            leading()
            message()
                .font(RavineFonts.font(size: 12.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 28)
        .background(tone == .bad ? palette.carmineWash : palette.e2, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Waiting asks strip

/// What waits for the owner: requests a limited computer held for an answer, then browser
/// sign-in links. Global on Overview and scoped to the active computer in Workspace. Capped at
/// 3 visible rows with an expand row for the rest.
private struct ShellWaitingAsksStrip: View {
    let store: RavineStore
    let narrow: Bool

    @State private var showAll = false
    @State private var expandedIds: Set<UInt64> = []
    @State private var lastItems: [WaitingItem] = []
    @Environment(\.palette) private var palette

    private static let maxCollapsed = 3

    /// One row of the strip: a line of a computer's ask, or a sign-in link.
    enum WaitingItem: Hashable, Identifiable {
        case held(AskLineRow)
        case link(LinkRow)

        var id: String {
            switch self {
            case .held(let row): "ask:\(row.computer):\(row.line)"
            case .link(let row): "link:\(row.id)"
            }
        }
    }

    private var visibleItems: [WaitingItem] {
        guard let p = store.projection, !p.computers.isEmpty else { return [] }
        let scoped = { (computer: UInt64) in store.activeComputerId.map { $0 == computer } ?? true }
        let held = p.askLines.filter { scoped($0.computer) }
        return held.map(WaitingItem.held) + p.links.filter { scoped($0.computer) }.map(WaitingItem.link)
    }

    var body: some View {
        let current = visibleItems
        let rendered = current.isEmpty ? lastItems : current
        let shown = showAll ? rendered : Array(rendered.prefix(Self.maxCollapsed))
        let remaining = max(0, rendered.count - shown.count)

        CollapsibleStrip(isOpen: !current.isEmpty) {
            VStack(spacing: 0) {
                ForEach(shown) { item in
                    switch item {
                    case .held(let row):
                        HeldRequestRow(store: store, row: row, narrow: narrow)
                    case .link(let link):
                        WaitingAskRow(
                            store: store,
                            link: link,
                            narrow: narrow,
                            expanded: expandedIds.contains(link.id)
                        ) {
                            if expandedIds.contains(link.id) {
                                expandedIds.remove(link.id)
                            } else {
                                expandedIds.insert(link.id)
                            }
                        }
                    }
                }
                if remaining > 0 {
                    WaitingAsksMoreRow(remaining: remaining) {
                        showAll = true
                    }
                }
            }
            .background(palette.e1, ignoresSafeAreaEdges: [])
        }
        .onChange(of: current, initial: true) { _, next in
            if !next.isEmpty {
                lastItems = next
            } else {
                showAll = false
            }
        }
    }
}

/// A request a limited computer held for your answer: its host, what was held, how many copies
/// a burst grouped on its line, where it stands, and the four answers. An answer is given on the
/// ask as it is shown: one the computer's ask moved past since is refused, and the row says so.
private struct HeldRequestRow: View {
    let store: RavineStore
    let row: AskLineRow
    let narrow: Bool

    @State private var hovering = false
    @Environment(\.palette) private var palette

    private var computer: ComputerRow? { store.projection?.computer(row.computer) }

    private var status: String {
        switch row.status {
        case .held: DesignCopy.Asks.held
        case .notAnswered: DesignCopy.Asks.notAnswered
        case .answered: DesignCopy.Asks.answered
        }
    }

    var body: some View {
        let live = store.connectionState.isLive
        let key = ActionKey.askLine(computer: row.computer, line: row.line)
        let underWay = store.actions[key]
        // The ask as it is drawn: an answer is given on what you saw, and refused as expired
        // when the ask moved on before the tap.
        let shownRevision = computer?.askRevision ?? row.revision
        let problem = Self.problem(store, key)
        let name = computer?.name ?? "Computer #\(row.computer)"
        let history = store.projection?.history
        // A call to a service on this Mac names its port and the label you gave it, and no host.
        let heldHost: String = row.isServiceCall
            ? "127.0.0.1:\(row.service)" + (computer?.services.first { $0.port == row.service }.map { " (\($0.name))" } ?? "")
            : row.host

        HStack(alignment: .center, spacing: 12) {
            Text(verbatim: name)
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 104, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(verbatim: heldHost)
                        .font(RavineFonts.font(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Group {
                        if row.port != 0 {
                            Text(verbatim: "\(DesignCopy.Asks.connection) :\(row.port)")
                                .foregroundStyle(palette.ink3)
                        } else {
                            Text(verbatim: "\(row.method) \(row.path)")
                                .foregroundStyle(palette.ink2)
                        }
                    }
                    .font(RavineFonts.monoFont(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    if row.copies > 1 {
                        Text(verbatim: "×\(row.copies)")
                            .font(RavineFonts.monoFont(size: 11, weight: .semibold))
                            .foregroundStyle(palette.amberText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .overlay {
                                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                                    .strokeBorder(palette.amberText, lineWidth: 1)
                            }
                            .help("\(row.copies) copies of the same request")
                            .accessibilityLabel("\(row.copies) copies")
                    }
                    if !row.tool.isEmpty {
                        Text(verbatim: row.tool)
                            .font(RavineFonts.monoFont(size: 11, weight: .semibold))
                            .foregroundStyle(palette.amberText)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .overlay {
                                RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                                    .strokeBorder(palette.amberText, lineWidth: 1)
                            }
                            .fixedSize()
                            .help(DesignCopy.Asks.tool)
                            .accessibilityLabel("\(DesignCopy.Asks.tool) \(row.tool)")
                    }
                    if !row.rule.isEmpty {
                        Text(verbatim: "\(DesignCopy.Asks.rule) \(row.rule)")
                            .font(RavineFonts.monoFont(size: 11.5))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(DesignCopy.Asks.ruleWhy)
                    }
                }
                Text(status)
                    .font(RavineFonts.font(size: 11.5))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(2)
                if let problem {
                    Text(problem)
                        .font(RavineFonts.font(size: 11.5))
                        .foregroundStyle(palette.carmine)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let underWay {
                    HStack(spacing: 8) {
                        BusySpinner(size: 11, color: palette.ink2)
                        Text(underWay.kind.progressText)
                            .font(RavineFonts.font(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.ink2)
                            .lineLimit(1)
                    }
                    .frame(height: 26)
                } else {
                    if row.mayBeSetAside {
                        Button(DesignCopy.Asks.dismiss) {
                            store.submit(.dismissAsk(computer: row.computer, fingerprint: row.fingerprint, line: row.line), history: history)
                        }
                        .buttonStyle(TitlebarMachinedButtonStyle())
                        .disabled(!live)
                        .help(DesignCopy.Asks.dismissWhy)
                        .accessibilityIdentifier("ask.\(row.line).dismiss")
                    }
                    ForEach(AskAnswers.offered(for: row), id: \.action) { answer in
                        Button(answer.action.title) {
                            store.submit(
                                .answerAsk(
                                    computer: row.computer, fingerprint: row.fingerprint, line: row.line,
                                    action: answer.action, revision: shownRevision),
                                history: history)
                        }
                        .buttonStyle(TitlebarMachinedButtonStyle())
                        .disabled(!live || !row.awaitsAnswer)
                        .help(answer.why)
                        .accessibilityIdentifier("ask.\(row.line).\(answer.action.rawValue)")
                    }
                }
            }
            .fixedSize()
        }
        .padding(.vertical, 7)
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .background(hovering ? palette.e2.opacity(0.6) : palette.e1)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(DesignCopy.Asks.title): \(heldHost) from \(name)")
        .help(row.isServiceCall ? DesignCopy.Asks.serviceOnceOnly : "")
    }

    /// Why the last answer on this line was not taken. The engine refuses with `expired` an
    /// answer given on an ask that changed since it was shown, and says so in the ask's words.
    @MainActor
    static func problem(_ store: RavineStore, _ key: ActionKey) -> String? {
        guard store.actions[key] == nil, let end = store.actions.lastEnd(key)?.end else { return nil }
        if case .refused(let error) = end, error.code == .expired { return DesignCopy.Asks.expired }
        return end.text
    }

}

/// The answers a held line offers, in the order the row shows them, the narrowest first. A line a
/// rule holds offers no Allow & add: the engine refuses it there, since a hold beats an allow. On
/// a line a tool rule holds, Always deny refuses that tool on the host, not every request to it;
/// when the tool's kind is masked or one no rule can name, it refuses every tool on the host, and
/// says so (`AskDenyScope`).
enum AskAnswers {
    static func offered(for row: AskLineRow) -> [(action: AskAction, why: String)] {
        // A held call to a service is answered once: Allow once or Deny, never a rule.
        if row.isServiceCall {
            return [(.deny, DesignCopy.Asks.denyWhy), (.allowOnce, DesignCopy.Asks.allowOnceWhy)]
        }
        var out: [(action: AskAction, why: String)] = [
            (.deny, DesignCopy.Asks.denyWhy),
            (.alwaysDeny, alwaysDenyWhy(row.tool)),
        ]
        if row.rule.isEmpty { out.append((.allowAndAdd, DesignCopy.Asks.allowAndAddWhy)) }
        out.append((.allowOnce, DesignCopy.Asks.allowOnceWhy))
        return out
    }
    /// What Always deny says it refuses, as the rule it adds matches.
    static func alwaysDenyWhy(_ tool: String) -> String {
        switch AskDenyScope.toolMatch(of: tool) {
        case .none: DesignCopy.Asks.alwaysDenyWhy
        case .equals, .versionedPrefix: DesignCopy.Asks.toolAlwaysDenyWhy
        case .any: DesignCopy.Asks.anyToolAlwaysDenyWhy
        }
    }
}

private struct WaitingAskRow: View {
    let store: RavineStore
    let link: LinkRow
    let narrow: Bool
    let expanded: Bool
    let onToggleExpand: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    private var computerName: String {
        store.projection?.computer(link.computer)?.name ?? "Computer #\(link.computer)"
    }

    var body: some View {
        let live = store.connectionState.isLive
        let host = LinkHost.plain(of: link.url)
        let query = LinkHost.querySummary(of: link.url)
        let answer = LinkAnswer(store: store, link: link.id)
        let pinnedHistory = store.projection?.history
        let askedText = Self.askedClockText(for: link, in: store)

        HStack(alignment: .center, spacing: 12) {
            Text(verbatim: computerName)
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 104, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    if let host {
                        Text(verbatim: host)
                            .font(RavineFonts.font(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        WorkbenchInlineTag(text: DesignCopy.EpistemicBadge.noPlainHost, style: .noPlainHost)
                            .help("Link hides its host")
                    }
                    if let port = link.callbackPort {
                        Text(verbatim: "callback :\(port)")
                            .font(RavineFonts.monoFont(size: 12))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                    }
                    if let query {
                        Text(verbatim: "query · \(query.byteLength) B")
                            .font(RavineFonts.monoFont(size: 11.5))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                    }
                }

                if let query, !query.decoded.isEmpty {
                    Text(verbatim: query.decoded)
                        .font(RavineFonts.monoFont(size: 11.5))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(expanded || host == nil ? nil : 2)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .top, spacing: 4) {
                    Group {
                        if host == nil || expanded {
                            Text(verbatim: link.url)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(verbatim: link.url)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .font(RavineFonts.monoFont(size: 11.5))
                    .lineSpacing(2)
                    .foregroundStyle(palette.ink2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if host != nil {
                        Button(action: onToggleExpand) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.ink3)
                                .frame(width: 18, height: 17)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(AskExpandButtonStyle())
                        .accessibilityLabel(expanded ? "Hide the full link" : "Show the full link")
                    }
                }

                if let problem = answer.problem {
                    Text(problem)
                        .font(RavineFonts.font(size: 11.5))
                        .foregroundStyle(palette.carmine)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)

            if !narrow, let askedText {
                Text(verbatim: askedText)
                    .font(RavineFonts.monoFont(size: 11.5))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .fixedSize()
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if let underWay = answer.underWay {
                    HStack(spacing: 8) {
                        BusySpinner(size: 11, color: palette.ink2)
                        Text(underWay == .approveLink ? DesignCopy.Progress.approve : DesignCopy.Progress.deny)
                            .font(RavineFonts.font(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.ink2)
                            .lineLimit(1)
                    }
                    .frame(height: 26)
                } else {
                    Button("Deny") {
                        store.submit(.denyLink(link: link.id), history: pinnedHistory)
                    }
                    .buttonStyle(TitlebarMachinedButtonStyle())
                    .disabled(answer.isDisabled(live: live))

                    ActionButton(
                        title: "Open in browser",
                        symbol: "arrow.up.right.square",
                        role: host != nil ? .primary : .secondary
                    ) {
                        store.submit(.approveLink(link: link.id), history: pinnedHistory)
                    }
                    .disabled(answer.isDisabled(live: live))
                    .help(host != nil ? "Open in browser" : "Read the whole link first")
                }
            }
            .frame(minWidth: 214, alignment: .trailing)
        }
        .padding(.vertical, 7)
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .background(hovering ? palette.e2.opacity(0.6) : palette.e1)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Link from \(computerName)")
    }

    @MainActor
    private static var askedClockCache: [UInt64: (logVersion: UInt64, text: String?)] = [:]

    /// Formats `asked HH:MM:SS` from the record line or monotonic awake delta when valid,
    /// cached per `(link.id, feed.logVersion)` so hover state never rescans the log.
    @MainActor
    static func askedClockText(for link: LinkRow, in store: RavineStore) -> String? {
        if link.requestedAwakeNs >= 1_500_000_000_000_000_000 {
            return "asked \(WorkbenchFormat.clock(ns: Int64(bitPattern: link.requestedAwakeNs)))"
        }
        let feed = store.feed(link.computer)
        let version = feed.logVersion
        if let hit = askedClockCache[link.id], hit.logVersion == version {
            return hit.text
        }
        if askedClockCache.count > 128 { askedClockCache.removeAll(keepingCapacity: true) }
        var resolved: String?
        let lines = feed.log.lines
        for line in lines.reversed() {
            guard case .engineEvent = line.source,
                  line.kind == .event(.linkRequested),
                  let event = try? line.engineEvent(),
                  case .linkRequested(let row) = event,
                  row.id == link.id
            else { continue }
            resolved = "asked \(WorkbenchFormat.clock(ns: line.timeNs))"
            break
        }
        if resolved == nil {
            let nowAwake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if link.requestedAwakeNs > 1_000_000_000, nowAwake >= link.requestedAwakeNs {
                let delta = nowAwake - link.requestedAwakeNs
                if delta < 86_400_000_000_000 {
                    let wallNs = GrainBenchClock.nowNs() - Int64(delta)
                    resolved = "asked \(WorkbenchFormat.clock(ns: wallNs))"
                }
            }
        }
        askedClockCache[link.id] = (version, resolved)
        return resolved
    }
}

private struct AskExpandButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration)
    }

    private struct Content: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.palette) private var palette

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
                        .fill(hovering || configuration.isPressed ? palette.e3 : .clear)
                )
                .onHover { hovering = $0 }
        }
    }
}

private struct WaitingAsksMoreRow: View {
    let remaining: Int
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                Text(verbatim: "\(remaining) more waiting")
                    .font(.ravine(.small, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovering ? palette.ink : palette.ink2)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(hovering ? palette.e2 : palette.e1)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(palette.amber)
                    .frame(width: 2)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
    }
}

// MARK: - Connection details & engine wait

/// Connection diagnostics view retained for programmatic and test inspection.
struct ConnectionDetails: View {
    let store: RavineStore

    @Environment(\.palette) private var palette
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ConnectionDot(connection: store.connectionMark)
                Text(store.connectionMark.title)
                    .font(.ravine(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 0)
                if case .syncing = store.connectionState { BusySpinner(size: 10, color: palette.ink2) }
                if case .resyncing = store.connectionState { BusySpinner(size: 10, color: palette.ink2) }
            }
            Text(store.connectionState.userMessage)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if store.connectionState.isLive, let status = store.engineStatus.value {
                Hairline()
                VStack(alignment: .leading, spacing: 4) {
                    detailRow("Event", "#\(status.eventSeq)")
                    detailRow("Recorder", "\(status.recorderState.title) · #\(status.recorderAckedSeq)")
                    detailRow("Computers", "\(status.computersCount)")
                }
            }
            if case .disconnected = store.connectionState {
                HStack {
                    Spacer(minLength: 0)
                    ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", size: .compact) {
                        store.reconnectNow()
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
        .machinedPopover()
        .presentationBackground(palette.e3)
        .task(id: store.epoch) {
            if store.connectionState.isLive { await store.loadEngineStatus() }
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.ravine(.small))
                .foregroundStyle(palette.ink3)
            Spacer(minLength: 8)
            Text(value)
                .font(.ravineMono(.small))
                .foregroundStyle(palette.ink)
                .monospacedDigit()
        }
    }
}

extension RecorderState {
    var title: String {
        switch self {
        case .running: "Recording"
        case .behind: "Behind"
        case .stopped: "Stopped"
        }
    }
}

/// The stage before the engine's first state arrives.
private struct WaitingForEngineView: View {
    let store: RavineStore

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 14) {
            RavineLogoMark(size: 44, isEmpty: true)
            switch store.connectionState {
            case .disconnected(let error):
                VStack(spacing: 6) {
                    if Self.engineNotRunning(error) {
                        Text("Ravine is waiting for the engine.")
                            .font(.ravine(.title, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text("Start \(Text("ravine-engine").font(.ravineMono(.body))) to connect automatically.")
                            .font(.ravine(.body))
                            .foregroundStyle(palette.ink2)
                    } else if let error {
                        Text(error.userMessage)
                            .font(.ravine(.title, weight: .semibold))
                            .foregroundStyle(palette.ink)
                            .frame(maxWidth: 460)
                    }
                }
                .multilineTextAlignment(.center)
                ActionButton(title: "Reconnect now", symbol: "arrow.clockwise") {
                    store.reconnectNow()
                }
                .padding(.top, 4)
            case .syncing, .resyncing, .live:
                HStack(spacing: 8) {
                    BusySpinner(size: 12, color: palette.ink2)
                    Text(store.connectionState.userMessage)
                        .font(.ravine(.body))
                        .foregroundStyle(palette.ink2)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func engineNotRunning(_ error: RavineError?) -> Bool {
        guard let error else { return true }
        if case .failed(.engineUnreachable, _) = error { return true }
        return false
    }
}
