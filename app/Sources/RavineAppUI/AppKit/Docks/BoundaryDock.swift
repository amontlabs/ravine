import AppKit
import RavineAppCore
import RavineClient

/// Coordinates `PresenterView.docks` across every mounted dock or floating panel sharing a host,
/// so opening e.g. Extensions alongside Boundary never drops Boundary's kept asks.
@MainActor
enum PresenterDockAsks {
    private struct Entry {
        let id: ObjectIdentifier
        weak var owner: AnyObject?
        var asks: [PresenterAsk]
    }

    private static var scopes: [ObjectIdentifier: [Entry]] = [:]

    static func set(
        _ asks: [PresenterAsk],
        owner: AnyObject,
        bridge: PresenterBridge,
        window: WindowState?,
        host: HostID
    ) {
        let scopeKey = ObjectIdentifier((window as AnyObject?) ?? bridge)
        var list = (scopes[scopeKey] ?? []).filter { $0.owner != nil }
        let ownerId = ObjectIdentifier(owner)
        if asks.isEmpty {
            list.removeAll { $0.id == ownerId }
        } else if let idx = list.firstIndex(where: { $0.id == ownerId }) {
            list[idx].asks = asks
        } else {
            list.append(Entry(id: ownerId, owner: owner, asks: asks))
        }
        if list.isEmpty {
            scopes.removeValue(forKey: scopeKey)
        } else {
            scopes[scopeKey] = list
        }
        sync(list: list, bridge: bridge, window: window, host: host)
    }

    static func clear(
        owner: AnyObject,
        bridge: PresenterBridge,
        window: WindowState?,
        host: HostID
    ) {
        set([], owner: owner, bridge: bridge, window: window, host: host)
    }

    private static func sync(
        list: [Entry],
        bridge: PresenterBridge,
        window: WindowState?,
        host: HostID
    ) {
        var merged: [PresenterAsk] = []
        var seen: Set<PresenterAsk> = []
        for entry in list where entry.owner != nil {
            for ask in entry.asks where seen.insert(ask).inserted {
                merged.append(ask)
            }
        }
        guard !bridge.isClosed, bridge.hosts.contains(host) else { return }
        if let window {
            if window.activeDocks != merged || (bridge.shownHost == host && bridge.view.docks != merged) {
                try? window.syncView(to: bridge, host: host, docks: merged)
            }
        } else if bridge.shownHost == host || bridge.shownHost == nil {
            var view = bridge.view
            if view.docks != merged {
                view.docks = merged
                try? bridge.show(view, on: host)
            }
        }
    }
}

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
    private var pointedAt = DockLast<String?>()
    /// The host to scroll to once its row has its place.
    private var reveals: String?

    init(
        bridge: PresenterBridge, window: WindowState? = nil, shell: ShellState, computer: UInt64,
        host: HostID? = nil,
        previews: PreviewRequests = PreviewRequests(windows: PreviewWindows.shared)
    ) {
        source = BoundarySource(bridge: bridge, window: window, shell: shell, id: computer, host: host)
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

    convenience init(
        _ model: ShellModel, computer: UInt64,
        previews: PreviewRequests = PreviewRequests(windows: PreviewWindows.shared)
    ) {
        self.init(
            bridge: model.bridge, window: model.window, shell: model.shell, computer: computer,
            host: model.host, previews: previews)
    }

    isolated deinit {
        PresenterDockAsks.clear(owner: self, bridge: source.bridge, window: source.window, host: source.host)
    }

    override func update() {
        guard let computer = source.computer else { return }
        let bridge = source.bridge
        name.text = computer.name
        offline.text = source.isLive ? nil : bridge.connectionState(on: source.host).userMessage
        held.text = source.isLive && bridge.computerIsHeld(computer.id) ? bridge.computerBusyTitle(computer) : nil
        notices.isHidden = offline.text == nil && held.text == nil
        // Open reaches every host and closed none: only limited has a host to ask about.
        ask.setShown(computer.networkMode == .limited)

        let host = source.shell.highlightedBoundaryHost(for: computer.id)
        if pointedAt.isNew(host) {
            reveals = host
            needsLayout = true
        }
        if window != nil {
            PresenterDockAsks.set(
                [.hosts(computer: source.id), .extensions], owner: self,
                bridge: bridge, window: source.window, host: source.host)
            KeyViewLoop.refresh(in: window)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsUpdateConstraints = true
        if window == nil {
            PresenterDockAsks.clear(owner: self, bridge: source.bridge, window: source.window, host: source.host)
        } else {
            PresenterDockAsks.set(
                [.hosts(computer: source.id), .extensions], owner: self,
                bridge: source.bridge, window: source.window, host: source.host)
        }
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
    let bridge: PresenterBridge
    let window: WindowState?
    let shell: ShellState
    let id: UInt64
    private let explicitHost: HostID?
    private var last = HistoryPick<ComputerRow>()
    private lazy var fallbackWindow = WindowState(host: host)

    init(bridge: PresenterBridge, window: WindowState? = nil, shell: ShellState, id: UInt64, host: HostID? = nil) {
        self.bridge = bridge
        self.window = window
        self.shell = shell
        self.id = id
        self.explicitHost = host
    }

    var host: HostID { explicitHost ?? window?.host ?? bridge.shownHost ?? .local }
    var previewWindow: WindowState { window ?? fallbackWindow }

    /// The computer as the engine has it now. The dock stays open while it changes, so one the engine
    /// lists no more is the one last listed, in the same history: another gives its number to another.
    var computer: ComputerRow? {
        let history = bridge.projection?.history
        if let now = bridge.projection?.computer(id) { last.set(now, in: history) }
        return last.value(in: history)
    }

    var isLive: Bool { bridge.connectionState(on: host).isLive }

    func ports(of computer: ComputerRow) -> [PortRow] {
        (bridge.projection?.ports ?? []).filter { $0.computer == computer.id }.sorted { $0.guestPort < $1.guestPort }
    }

    /// What was sent for the computer and is not done.
    func ghosts(of computer: ComputerRow) -> BoundaryGhosts {
        BoundaryGhosts(
            actions: bridge.actions.underWay, computer: computer.id, ports: ports(of: computer),
            operations: bridge.projection?.operations ?? [])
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
        if let computer = source.computer { show(computer, source.bridge.projection?.history) }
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
        let bridge = source.bridge, host = source.host, window = source.window
        let key = ActionKey.networkMode(computer: computer.id), ghosts = source.ghosts(of: computer)
        modes.active = computer.networkMode
        modes.pending = ghosts.pendingMode(on: computer.networkMode)
        modes.isEnabled = source.isLive && !bridge.computerIsHeld(computer.id)
        for (mode, segment) in zip([NetworkMode.closed, .limited, .open], modes.segments) where mode == modes.pending {
            segment.setAccessibilityValueDescription(ghosts.modeIsUnknown ? "Outcome unknown" : DesignCopy.Progress.mode)
        }
        let means = ServiceCopy.on(host, computer.networkMode.summary(services: computer.services.count))
        modes.toolTip = means
        modes.setAccessibilityHelp(means)
        modes.onSelect = { mode in
            guard bridge.actions[key] == nil else { return }
            bridge.send(.setNetworkMode(computer: computer.id, mode: mode), on: host, window: window, history: history)
        }
        notice.text = bridge.lastProblem(key, on: host)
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
        let bridge = source.bridge, host = source.host, window = source.window
        let key = ActionKey.askUnlisted(computer: computer.id), isOn = computer.askUnlisted
        toggle.isOn = isOn
        toggle.pending = bridge.actions[key] == nil ? nil : !isOn
        toggle.isEnabled = source.isLive
        toggle.onPress = { bridge.send(.setAskUnlisted(computer: computer.id, on: !isOn), on: host, window: window, history: history) }
        notice.text = bridge.lastProblem(key, on: host)
    }
}
