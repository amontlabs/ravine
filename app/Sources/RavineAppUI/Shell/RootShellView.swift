import AppKit
import Carbon.HIToolbox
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

/// The window: a 40pt top bar over the stage. Banners about the connection sit under the bar;
/// the list of computers, the floating panels and the notices float above everything, in that
/// order.
///
/// The stage is one of two slots: Overview, or the workspace of the computer the window shows.
struct RootShellView<OverviewContent: View, WorkspaceContent: View>: View {
    let store: RavineStore
    let shell: ShellState
    private let overview: (_ onOpenNewComputer: @escaping () -> Void) -> OverviewContent
    private let workspace: (_ computerId: UInt64, _ onOpenSecrets: @escaping () -> Void) -> WorkspaceContent

    @State private var isFullScreen = false
    /// Where the traffic lights end, as the window reports it.
    @State private var leadingChromeInset = TopBar.defaultLeadingInset
    @Environment(\.palette) private var palette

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

    var body: some View {
        VStack(spacing: 0) {
            TopBar(store: store, shell: shell, isFullScreen: isFullScreen, leadingChromeInset: leadingChromeInset)
                .zIndex(1)
            ShellBanners(store: store)
                .zIndex(0)
            stage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .zIndex(0)
        }
        // The bar stays at the top and the window keeps its size whatever the stage draws.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
        .coordinateSpace(name: ShellSpace.name)
        // Each layer animates only itself: an animation on the whole window would carry every
        // open and close through the stage and the top bar too.
        .overlay(alignment: .topLeading) {
            // The layer that fades out stays in the tree for a moment. `PanelFade` makes that
            // copy take no clicks from the moment the list closes, so the top bar answers at
            // once, even if the list opens again while the old copy is still going.
            ZStack(alignment: .topLeading) {
                if shell.showsSwitcher {
                    PeerSwitcherLayer(store: store, shell: shell)
                        .transition(PanelFade())
                }
            }
            .ravineAnimation(Motion.hover, value: shell.showsSwitcher)
        }
        .overlay {
            // The same for a panel: each one fades on its own, so its backdrop never catches a
            // click while it fades out, whatever opens next.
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
        .onExitCommand { handleEscape() }
        // Watches the keyboard from the window's first moment, so its first Tab shows the ring.
        .onAppear { KeyboardFocusTracker.shared.install() }
        // Keeps active computer feeds polling across both Overview and Workspace while visible.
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
        }
        .onChange(of: store.peerTabOrder) { _, order in
            shell.retainComputerDocks(in: Set(order))
            // A computer that is gone has no workspace to show.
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
        HStack(spacing: 0) {
            overview { shell.open(.newComputer) }
            if let content = shell.dock(for: .overview), content.isSecrets {
                DockColumn(host: .overview, content: content) {
                    SecretsDockContent(store: store, shell: shell, host: .overview)
                }
            }
        }
    }

    @ViewBuilder
    private var panelLayer: some View {
        switch shell.panel {
        case .newComputer:
            NewComputerPanel(store: store) { shell.close(.newComputer) }
                .transition(PanelFade())
        case .jumpTo:
            JumpToPalette(store: store, shell: shell)
                .transition(PanelFade())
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

/// Window-level Escape monitor so Escape always closes floating overlays even if a background
/// text field holds focus, and unwinds open docks or Receipt scope when the window itself holds
/// first responder and SwiftUI's `.onExitCommand` does not fire.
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
        guard event.keyCode == UInt16(kVK_Escape),
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              !hasVisiblePopoverOrSheet(on: window)
        else { return false }

        if shell.overlay != .none {
            shell.unwindEscape(in: store)
            return true
        }

        let responder = window.firstResponder
        let windowHoldsFocus = responder === window || responder === window.contentView
        guard windowHoldsFocus else { return false }

        let host = shell.currentDockHost(for: store)
        let hasDock = shell.dock(for: host) != nil
        let inReceipt = store.activeComputerId.map { !store.scope(of: $0).isLive } ?? false
        guard hasDock || inReceipt else { return false }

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

    @Environment(\.palette) private var palette

    nonisolated static var defaultLeadingInset: CGFloat {
        if #available(macOS 26, *) { return 76 }
        return 72
    }

    var body: some View {
        let fleet = store.fleetSummary
        let activeId = store.activeComputerId
        let active = fleet.computers.first { $0.id == activeId }

        HStack(spacing: 6) {
            overviewPill
            if let active {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
                ComputerSwitcher(store: store, shell: shell, computer: active)
            }
            waitingPill(fleet, activeId: activeId)
            recorderBehindPill(fleet)
            Spacer(minLength: 8)
            trailingControls(fleet: fleet, active: active)
        }
        .padding(.leading, isFullScreen ? 12 : leadingChromeInset)
        .padding(.trailing, 10)
        .frame(height: DesignTokens.Layout.titlebarHeight)
        .background(WindowDragHandle())
        .background(palette.e2, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
        .ravineAnimation(Motion.select, value: isFullScreen)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RavineAccessibilityID.topBar)
        .accessibilityLabel("Top bar")
        .task(id: SshRead(computer: activeId, connected: store.connectionState.isLive)) {
            if let activeId, active?.sshAlias == nil, store.connectionState.isLive {
                await store.loadSshInfo(computer: activeId)
            }
        }
    }

    private struct SshRead: Equatable {
        let computer: UInt64?
        let connected: Bool
    }

    private var overviewPill: some View {
        Button(action: openOverview) {
            HStack(spacing: 6) {
                RavineLogoMark(size: 18)
                Text("Overview")
            }
        }
        .buttonStyle(ShellPillStyle(active: store.activeView == .overview))
        .help("Overview (⌘1)")
        .accessibilityIdentifier(RavineAccessibilityID.topBarOverview)
        .tracedTopBarFrame(RavineAccessibilityID.topBarOverview)
    }

    @ViewBuilder
    private func waitingPill(_ fleet: FleetSummary, activeId: UInt64?) -> some View {
        if let activeId {
            let otherLinks = fleet.computers
                .filter { $0.id != activeId }
                .reduce(0) { $0 + $1.waitingLinkCount }
            let otherPeers = fleet.otherPeersWaitingCount(excluding: activeId)
            if otherLinks > 0 || otherPeers > 0 {
                let text = otherLinks > 0 ? "\(otherLinks) waiting" : "\(otherPeers) waiting"
                let spoken = otherLinks > 0
                    ? (otherLinks == 1 ? "1 link waiting on another computer" : "\(otherLinks) links waiting on other computers")
                    : (otherPeers == 1 ? "1 other computer needs attention" : "\(otherPeers) other computers need attention")
                Button(action: openOverview) {
                    AlertChip(tone: .amber, text: text)
                }
                .buttonStyle(.plain)
                .help("Open Overview")
                .accessibilityLabel(spoken)
                .accessibilityIdentifier(RavineAccessibilityID.topBarWaiting)
                .tracedTopBarFrame(RavineAccessibilityID.topBarWaiting)
            }
        }
    }

    @ViewBuilder
    private func recorderBehindPill(_ fleet: FleetSummary) -> some View {
        if fleet.recorderState == .behind {
            let text: String = if let lag = fleet.recorderLag, lag > 0 {
                "Recorder behind · \(lag)"
            } else {
                "Recorder behind"
            }
            AlertChip(tone: .amber, text: text)
                .help("The recorder is catching up with engine events.")
        }
    }

    private func trailingControls(fleet: FleetSummary, active: FleetComputerSummary?) -> some View {
        let host = shell.currentDockHost(for: store)
        let count = fleet.secretCount

        return HStack(spacing: 6) {
            if let active, let alias = active.sshAlias {
                let stopped = active.state == .stopped
                ShellCopyPill(
                    text: "ssh \(alias)", symbol: "terminal",
                    title: stopped ? "Computer is stopped" : "Copy SSH command")
                    .disabled(stopped)
                    .help(stopped ? "Computer is stopped" : "Copy SSH command")
                    .id(active.id)
                    .accessibilityIdentifier(RavineAccessibilityID.topBarSshCopy)
                    .tracedTopBarFrame(RavineAccessibilityID.topBarSshCopy)
            }

            Button { shell.toggle(.newComputer) } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(ShellPillStyle(active: shell.panel == .newComputer))
            .help("New computer (⌘N)")
            .accessibilityLabel("New computer")
            .accessibilityIdentifier(RavineAccessibilityID.topBarNewComputer)
            .tracedTopBarFrame(RavineAccessibilityID.topBarNewComputer)

            Button { shell.toggle(.jumpTo) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                    Text("Jump to")
                    Keycap(text: "⌘K")
                }
            }
            .buttonStyle(ShellPillStyle(active: shell.panel == .jumpTo, resting: .recess))
            .help("Jump to (⌘K)")
            .accessibilityIdentifier(RavineAccessibilityID.topBarJumpTo)
            .tracedTopBarFrame(RavineAccessibilityID.topBarJumpTo)

            Button { shell.toggleSecrets(for: host) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "key.horizontal")
                    if count > 0 { Text("\(count)").monospacedDigit() }
                    Keycap(text: "⌘5")
                }
            }
            .buttonStyle(ShellPillStyle(active: shell.dock(for: host)?.isSecrets == true))
            .help("Secrets (⌘5)")
            .accessibilityLabel("Secrets")
            .accessibilityValue(Text(verbatim: "\(count)"))
            .accessibilityAddTraits(shell.dock(for: host)?.isSecrets == true ? .isSelected : [])
            .accessibilityIdentifier(RavineAccessibilityID.topBarSecrets)
            .tracedTopBarFrame(RavineAccessibilityID.topBarSecrets)

            ConnectionButton(store: store)
                .tracedTopBarFrame(RavineAccessibilityID.topBarConnection)
        }
    }

    private func openOverview() {
        shell.close()
        store.showOverview()
    }
}

/// The connection's mark. A click shows where the connection stands, the engine's status
/// when it is read, and a way to connect again now.
private struct ConnectionButton: View {
    let store: RavineStore

    @State private var showsDetails = false

    var body: some View {
        Button {
            showsDetails.toggle()
        } label: {
            ConnectionDot(connection: store.connectionMark)
        }
        .buttonStyle(ShellPillStyle(active: showsDetails))
        .help(store.connectionMark.title)
        .accessibilityLabel("Engine \(store.connectionMark.title.lowercased())")
        .accessibilityIdentifier(RavineAccessibilityID.topBarConnection)
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            ConnectionDetails(store: store)
        }
    }
}

/// What the connection button shows.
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

// MARK: - Banners and the wait for the engine

/// Bands under the top bar that say what the app does not know yet: the connection is not
/// live, or an action's outcome is unknown. They never block the window.
private struct ShellBanners: View {
    let store: RavineStore

    var body: some View {
        let recorderStopped = store.projection != nil && store.fleetSummary.recorderState == .stopped

        VStack(spacing: 0) {
            if recorderStopped {
                ShellBanner(busy: false, alertSymbol: "exclamationmark.octagon.fill", tone: .carmine) {
                    Text("The recorder stopped. What computers do now is not recorded.")
                }
                .transition(.opacity)
            }
            if store.projection != nil, !store.connectionState.isLive, !unknownSaysIt {
                ConnectionBanner(store: store)
                    .transition(.opacity)
            }
            if let first = unknown.first {
                // While disconnected nothing is being read, so nothing turns.
                ShellBanner(busy: store.connectionState.isConnected) {
                    Text(Self.unknownText(first, more: unknown.count - 1, store: store))
                }
                .transition(.opacity)
            }
        }
        .ravineAnimation(Motion.select, value: recorderStopped)
        .ravineAnimation(Motion.select, value: store.connectionState)
        .ravineAnimation(Motion.select, value: unknown.isEmpty)
    }

    private var unknown: [ActionUnderWay] {
        store.actions.underWay.filter(\.isUnknown)
    }

    /// A resync for an unknown outcome is already said by the band that names the action, so
    /// the connection band stays hidden while that band shows.
    private var unknownSaysIt: Bool {
        store.connectionState == .resyncing(reason: .outcomeUnknown) && !unknown.isEmpty
    }

    /// `Outcome unknown: Start on dev-box.`, naming the oldest such action and how many more.
    static func unknownText(_ action: ActionUnderWay, more: Int, store: RavineStore) -> String {
        var what = action.kind.title
        if let subject = action.key.subject { what += " \(subject)" }
        if let computer = action.key.computer {
            what += " on \(store.computerName(computer) ?? "computer \(computer)")"
        }
        let rest = more > 0 ? " and \(more) more" : ""
        return "Outcome unknown: \(what)\(rest). It shows here once the engine's state says how it ended."
    }
}

private struct ConnectionBanner: View {
    let store: RavineStore

    var body: some View {
        let disconnected = !store.connectionState.isConnected

        ShellBanner(busy: !disconnected, connection: disconnected ? .disconnected : nil) {
            Text(store.connectionState.userMessage)
        } trailing: {
            if disconnected {
                ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", size: .compact) {
                    store.reconnectNow()
                }
            }
        }
    }
}

/// One band: a mark, one line of text, and an optional button.
private struct ShellBanner<Message: View, Trailing: View>: View {
    enum Tone { case neutral, carmine }

    var busy: Bool
    var connection: EngineConnection?
    var alertSymbol: String? = nil
    var tone: Tone = .neutral
    @ViewBuilder var message: Message
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Group {
                    if let alertSymbol {
                        Image(systemName: alertSymbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(tone == .carmine ? palette.carmine : palette.ink2)
                            .accessibilityHidden(true)
                    } else if let connection {
                        ConnectionDot(connection: connection)
                    } else if busy {
                        BusySpinner(size: 11, color: palette.ink2)
                    }
                }
                .frame(width: 12)
                message
                    .font(.ravine(.small, weight: tone == .carmine ? .medium : .regular))
                    .foregroundStyle(tone == .carmine ? palette.carmine : palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(tone == .carmine ? palette.carmineWash : palette.plane, ignoresSafeAreaEdges: [])
            Hairline(color: tone == .carmine ? palette.carmine.opacity(0.35) : nil)
        }
        .accessibilityElement(children: .contain)
    }
}

extension ShellBanner where Trailing == EmptyView {
    init(
        busy: Bool, connection: EngineConnection? = nil, alertSymbol: String? = nil, tone: Tone = .neutral,
        @ViewBuilder message: () -> Message
    ) {
        self.init(busy: busy, connection: connection, alertSymbol: alertSymbol, tone: tone, message: message) { EmptyView() }
    }
}

/// The stage before the engine's first state arrives.
private struct WaitingForEngineView: View {
    let store: RavineStore

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 14) {
            RavineLogoMark(size: 40)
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
                        // The engine is there but the connection cannot work as it is: what to do
                        // differs, so the reason is the headline.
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
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas, ignoresSafeAreaEdges: [])
    }

    /// No engine answered yet: nothing went wrong but its absence.
    static func engineNotRunning(_ error: RavineError?) -> Bool {
        guard let error else { return true }
        if case .failed(.engineUnreachable, _) = error { return true }
        return false
    }
}
