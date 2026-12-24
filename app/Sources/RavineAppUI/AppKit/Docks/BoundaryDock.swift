import AppKit
import RavineAppCore
import RavineClient

/// The boundary of one computer in the dock at the right of the window, as the engine has it now
/// whatever span the workspace shows: its network mode, its hosts, the services of your Mac it is
/// granted, the hosts it was seen reaching or refused, its ports, its secrets and its extensions.
///
/// A change that was sent and is not done shows as a dashed knob or a dashed row. What the engine holds
/// moves only when the engine says so.
final class BoundaryDock: Pane {
    private let source: BoundarySource
    private let name = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small, cut: .byTruncatingMiddle)
    private let offline = OpticalNotice(nil, .neutral, symbol: "bolt.horizontal")
    private let held = OpticalNotice(nil, .attention, symbol: "hourglass")
    private let notices: Stack
    private let ask: BoundaryAsk
    private let hosts: BoundaryHosts
    private let seen: BoundarySeen
    private var reads = DockLast<WorkspaceReload<UInt64>>()
    private var reading: Task<Void, Never>?
    private var pointedAt = DockLast<String?>()
    /// The host to scroll to once its row has its place.
    private var reveals: String?

    init(
        store: RavineStore, shell: ShellState, computer: UInt64,
        previews: PreviewRequests = PreviewRequests(windows: PreviewWindows.shared)
    ) {
        source = BoundarySource(store: store, shell: shell, id: computer)
        ask = BoundaryAsk(source)
        hosts = BoundaryHosts(source)
        seen = BoundarySeen(source)
        notices = Stack.column([offline, held], spacing: 0)
        super.init(background: .e2)
        setGroup(RavineAccessibilityID.dockBoundary, label: "Boundary")

        let title = OpticalLabel("Boundary", weight: .semibold).holding()
        let close = OpticalButton(symbol: "xmark", style: .subtle, compact: true, tip: "Close (B)") {
            shell.closeDock(for: .computer(computer))
        }
        let content = Stack.column([
            notices, BoundaryMode(source), ask, hosts, BoundaryServices(source), seen,
            BoundaryPorts(source, previews: previews), BoundarySecrets(source), BoundaryExtensions(source),
        ], spacing: 16)
        layOut(header: Stack.bar([Stack.row([title, name], spacing: 6)], [close]), body: content)
    }

    override func update() {
        guard let computer = source.computer else { return }
        let store = source.store
        name.text = computer.name
        offline.text = source.isLive ? nil : store.connectionState.userMessage
        held.text = source.isLive && store.computerIsHeld(computer.id) ? store.computerBusyTitle(computer) : nil
        notices.isHidden = offline.text == nil && held.text == nil
        // Open reaches every host and closed none: only limited has a host to ask about.
        ask.setShown(computer.networkMode == .limited)

        let host = source.shell.highlightedBoundaryHost(for: computer.id)
        if pointedAt.isNew(host) {
            reveals = host
            needsLayout = true
        }
        if window != nil, reads.isNew(WorkspaceReload(id: computer.id, store: store)) { read() }
    }

    /// Reads what the dock shows and the engine does not push, on each connection.
    private func read() {
        guard source.isLive else { return }
        reading?.cancel()
        reading = Task { [source] in
            await source.store.loadHosts(computer: source.id)
            // The presets and the extensions come from the engine's list. One read before shows at once and
            // its events keep it fresh.
            if !Task.isCancelled, source.store.extensionList.answer == nil { await source.store.loadExtensions() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsUpdateConstraints = true
        if window == nil { reading?.cancel() }
    }

    override func layout() {
        super.layout()
        guard let host = reveals, let row = hosts.row(of: host) ?? seen.row(of: host), row.window != nil else { return }
        reveals = nil
        // The rows are placed by the stacks inside, which are laid out after this view.
        Task { [weak row] in
            guard let row else { return }
            row.scrollToVisible(row.bounds)
        }
    }
}

extension Pane {
    /// Lays the pane out as a dock: a bar over `body`, which scrolls. `pinned` stays under the bar.
    func layOut(header: NSView, pinned: [NSView] = [], body: Stack) {
        let bar = NSView()
        bar.fix(height: DesignTokens.Layout.lensbarHeight)
        header.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            header.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        // A pane runs from its top, so the dock opens on its first section.
        let inset = Pane()
        inset.pin(body, x: 14, y: 12)
        let whole = Stack.column([bar, OpticalDivider()] + pinned + [OpticalScroll(inset, fills: true)], spacing: 0)
        whole.distribution = .fill
        pin(whole)
        let width = widthAnchor.constraint(equalToConstant: DesignTokens.Layout.dockWidth)
        // The window holds the dock at the same width.
        width.priority = .defaultHigh
        width.isActive = true
    }
}

// MARK: - What the sections read

/// The computer a boundary dock is about.
@MainActor
final class BoundarySource {
    let store: RavineStore
    let shell: ShellState
    let id: UInt64
    private var last = HistoryPick<ComputerRow>()

    init(store: RavineStore, shell: ShellState, id: UInt64) {
        self.store = store
        self.shell = shell
        self.id = id
    }

    /// The computer as the engine has it now. The dock stays open while it changes, so one the engine
    /// lists no more is the one last listed, in the same history: another gives its number to another.
    var computer: ComputerRow? {
        let history = store.projection?.history
        if let now = store.projection?.computer(id) { last.set(now, in: history) }
        return last.value(in: history)
    }

    var isLive: Bool { store.connectionState.isLive }

    func ports(of computer: ComputerRow) -> [PortRow] {
        (store.projection?.ports ?? []).filter { $0.computer == computer.id }.sorted { $0.guestPort < $1.guestPort }
    }

    /// What was sent for the computer and is not done.
    func ghosts(of computer: ComputerRow) -> BoundaryGhosts {
        BoundaryGhosts(
            actions: store.actions.underWay, computer: computer.id, ports: ports(of: computer),
            operations: store.projection?.operations ?? [])
    }
}

/// A part of the boundary dock.
class BoundarySection: Pane {
    let source: BoundarySource
    let content = Stack.column(spacing: 6)

    init(_ source: BoundarySource) {
        self.source = source
        super.init()
        pin(content)
    }

    final override func update() {
        if let computer = source.computer { show(computer, source.store.projection?.history) }
    }

    /// Writes the section for `computer`. `history` is the one it was read in: a button sends what it
    /// does in that history, and never in the one that holds when it is pressed, whose computers are
    /// others with the same numbers.
    func show(_ computer: ComputerRow, _ history: String?) {}
}

// MARK: - Network mode

/// The computer's network mode. The knob is the mode in force, and a dashed one the mode asked.
final class BoundaryMode: BoundarySection {
    private let modes = OpticalSegments<NetworkMode>(
        [.closed, .limited, .open], active: nil, label: "Network mode", pendingLabel: DesignCopy.Progress.mode, title: \.rawValue)
    private let notice = OpticalNotice()

    override init(_ source: BoundarySource) {
        super.init(source)
        [DockTitle("Network mode"), modes, notice].forEach(content.addArrangedSubview)
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, key = ActionKey.networkMode(computer: computer.id), ghosts = source.ghosts(of: computer)
        modes.active = computer.networkMode
        modes.pending = ghosts.pendingMode(on: computer.networkMode)
        modes.isEnabled = source.isLive && !store.computerIsHeld(computer.id)
        for (mode, segment) in zip([NetworkMode.closed, .limited, .open], modes.segments) where mode == modes.pending {
            segment.setAccessibilityValueDescription(ghosts.modeIsUnknown ? "Outcome unknown" : DesignCopy.Progress.mode)
        }
        let means = ServiceCopy.on(store.host, computer.networkMode.summary(services: computer.services.count))
        modes.toolTip = means
        modes.setAccessibilityHelp(means)
        modes.onSelect = { mode in
            guard store.actions[key] == nil else { return }
            store.submit(.setNetworkMode(computer: computer.id, mode: mode), history: history)
        }
        notice.text = store.lastProblem(key)
    }
}

/// Whether a limited computer holds a request to a host off its list for your answer, rather than
/// refusing it at once.
final class BoundaryAsk: BoundarySection {
    private let toggle = OpticalSwitch(label: DesignCopy.Asks.toggle, id: "boundary.askUnlisted")
    private let notice = OpticalNotice()

    override init(_ source: BoundarySource) {
        super.init(source)
        toggle.setAccessibilityHelp(DesignCopy.Asks.toggleLimitedOnly)
        let words = Stack.column([
            OpticalLabel(DesignCopy.Asks.toggle, size: Plex.Size.small),
            OpticalLabel(DesignCopy.Asks.toggleWhy, .ink3, size: Plex.Size.caption, lines: 0),
        ], spacing: 2)
        let width = words.widthAnchor.constraint(equalToConstant: 280)
        width.priority = .defaultHigh
        width.isActive = true
        [DockRow([words], [toggle], high: true), notice].forEach(content.addArrangedSubview)
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let store = source.store, key = ActionKey.askUnlisted(computer: computer.id), isOn = computer.askUnlisted
        toggle.isOn = isOn
        toggle.pending = store.actions[key] == nil ? nil : !isOn
        toggle.isEnabled = source.isLive
        toggle.onPress = { store.submit(.setAskUnlisted(computer: computer.id, on: !isOn), history: history) }
        notice.text = store.lastProblem(key)
    }
}
