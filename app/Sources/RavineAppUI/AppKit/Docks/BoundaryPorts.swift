import AppKit
import RavineAppCore
import RavineClient

/// The computer's ports: those open to your Mac with their address, those its programs report they
/// listen on, and the ones you granted ahead.
///
/// A port of a server's computer is open on that server, and nothing carries it to this Mac, where its
/// number is another program's: its row names the server and offers no address, browser or preview.
final class BoundaryPorts: BoundarySection {
    /// How many listeners show before "more".
    static let listenersShown = 5

    private let title = DockTitle(DesignCopy.Ports.title)
    private let standing = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let lines = Stack.column(spacing: 0)
    private let opening = DockGhosts()
    private let listening: DockTitle
    private let silent = OpticalLabel(DesignCopy.Ports.noneListening, .ink3, size: Plex.Size.small)
    private let listeners = Stack.column(spacing: 0)
    private let more = OpticalButton(DesignCopy.Ports.more, style: .subtle, compact: true)
    private let reported: Stack
    private let grantedTitle = DockTitle(DesignCopy.Ports.preGranted)
    private let grants = Stack.column(spacing: 0)
    private let granting = DockGhosts()
    private let range = OpticalField(
        DesignCopy.Ports.rangePlaceholder, id: RavineAccessibilityID.boundaryPortsGrantField, face: .mono, compact: true).leavingOnEscape()
    private let grant = OpticalButton(DesignCopy.Ports.preGrant, compact: true, tip: DesignCopy.Ports.preGrantWhy)
    private let notice = OpticalNotice()

    private let previews: PreviewRequests
    private var awaited = DockLast<PreviewRequests.Awaited>()
    private var showsAll = false { didSet { needsUpdateConstraints = true } }

    init(_ source: BoundarySource, previews: PreviewRequests) {
        self.previews = previews
        let unverified = OpticalBadge(DesignCopy.Ports.unverified.uppercased())
        unverified.toolTip = DesignCopy.Ports.unverifiedWhy
        listening = DockTitle(DesignCopy.Ports.listening, mark: unverified)
        reported = Stack.column([listening, silent, listeners, Stack.row([more])], spacing: 5)
        super.init(source)
        content.spacing = 10
        [
            Stack.column([title, standing, lines, opening], spacing: 5), reported,
            Stack.column([grantedTitle, grants, granting, Stack.filled([range, grant]), notice], spacing: 5),
        ].forEach(content.addArrangedSubview)
        more.onPress = { [weak self] in self?.showsAll.toggle() }
        range.onChange = { [weak self] _ in
            self?.notice.text = nil
            self?.needsUpdateConstraints = true
        }
    }

    private struct Port: Identifiable {
        let row: PortRow
        var id: UInt64 { row.id }
    }

    private struct Listener: Identifiable {
        let row: ListenerRow
        var id: UInt16 { row.port }
    }

    private struct Grant: Identifiable {
        let range: PortRange
        var id: UInt32 { UInt32(range.first) << 16 | UInt32(range.last) }
    }

    override func show(_ computer: ComputerRow, _ history: String?) {
        let bridge = source.bridge, host = source.host, window = source.window, isLive = source.isLive, underWay = source.ghosts(of: computer)
        let open = source.ports(of: computer), heard = bridge.projection?.listeners(of: computer.id) ?? []
        let isStopped = computer.state == .stopped, isPaused = computer.state == .paused

        title.count = isStopped ? 0 : open.count
        lines.sync(isStopped ? [] : BoundaryPorts.order(open).map(Port.init), make: { _ in PortLine() }, update: { line, item in
            let port = item.row
            line.show(
                port, on: host, isHeard: heard.contains { $0.port == port.guestPort }, isPaused: isPaused, isLive: isLive,
                isClosing: bridge.actions[.port(port.id)] != nil, problem: bridge.lastProblem(.port(port.id), on: host), preview: { button in
                    preview(port.guestPort, with: button, of: computer, history)
                }
            ) { bridge.send(.closePort(port: port.id), on: host, window: window, history: history) }
        })
        opening.ghosts = isStopped ? [] : underWay.opening.filter { ask in
            !open.contains { $0.guestPort == ask.guestPort && $0.kind == ask.kind }
        }.map {
            .init(
                progress: DesignCopy.Progress.openPort,
                subject: $0.kind == .preview ? DesignCopy.PortKindLabel.preview : "\($0.guestPort)")
        }
        let isEmpty = open.isEmpty && opening.ghosts.isEmpty
        standing.text = isStopped ? DesignCopy.Ports.stopped : isPaused ? DesignCopy.Ports.paused : DesignCopy.Ports.none
        standing.paint = isPaused ? .amberText : .ink3
        standing.isHidden = !isStopped && !isPaused && !isEmpty

        showListeners(heard.filter { l in !open.contains { $0.kind == .forward && $0.guestPort == l.port } }, of: computer, history)
        reported.setShown(!isStopped)
        showGrants(underWay, of: computer, history)

        // Carried out after the section is written: it sends what the preview needs.
        let previewWindow = source.previewWindow
        if awaited.isNew(previews.awaited(in: bridge, window: previewWindow)) {
            Task { [previews, bridge, previewWindow] in previews.advance(in: bridge, window: previewWindow) }
        }
    }

    private func showListeners(_ unopened: [ListenerRow], of computer: ComputerRow, _ history: String?) {
        let bridge = source.bridge, host = source.host, window = source.window
        listening.count = unopened.count
        silent.isHidden = !unopened.isEmpty
        let shown = showsAll ? unopened : Array(unopened.prefix(Self.listenersShown))
        listeners.sync(shown.map(Listener.init), make: { _ in ListenerLine() }, update: { line, item in
            let port = item.row.port, key = ActionKey.newPort(computer: computer.id, guestPort: port)
            line.show(
                item.row, on: host, isLive: source.isLive, isOpening: bridge.actions[key] != nil, problem: bridge.lastProblem(key, on: host),
                preview: { preview(port, with: $0, of: computer, history, why: DesignCopy.Ports.previewWhy) }
            ) { bridge.send(.openPort(computer: computer.id, guestPort: port, kind: .forward), on: host, window: window, history: history) }
        })
        more.superview?.setShown(unopened.count > Self.listenersShown)
        more.title = showsAll ? DesignCopy.Ports.fewer : "\(unopened.count - Self.listenersShown) \(DesignCopy.Ports.more)"
    }

    private func showGrants(_ underWay: BoundaryGhosts, of computer: ComputerRow, _ history: String?) {
        let bridge = source.bridge, host = source.host, window = source.window, isLive = source.isLive
        let held = bridge.projection?.portGrants(of: computer.id) ?? []
        grantedTitle.count = held.count
        grants.sync(held.map(Grant.init), make: { _ in GrantLine() }, update: { line, item in
            let range = item.range, key = ActionKey.portGrant(computer: computer.id, first: range.first, last: range.last)
            line.show(
                BoundaryPorts.rangeText(range.first, range.last), isBusy: bridge.actions[key] != nil, isLive: isLive,
                problem: bridge.lastProblem(key, on: host)
            ) { bridge.send(.revokePorts(computer: computer.id, first: range.first, last: range.last), on: host, window: window, history: history) }
        })
        granting.ghosts = underWay.preGranting.filter { asked in
            !held.contains { $0.first == asked.lowerBound && $0.last == asked.upperBound }
        }.map { .init(progress: DesignCopy.Progress.grantPorts, subject: BoundaryPorts.rangeText($0.lowerBound, $0.upperBound)) }
        grant.isEnabled = isLive && !range.text.trimmingCharacters(in: .whitespaces).isEmpty
        let ask: @MainActor () -> Void = { [weak self] in
            guard let self, grant.isEnabled else { return }
            switch PortGrantInput.parse(range.text, grants: held) {
            case .failure(.notPorts): notice.text = DesignCopy.Ports.refused
            case .failure(.overlaps): notice.text = DesignCopy.Ports.overlap
            case .success(let ports):
                notice.text = nil
                range.text = ""
                bridge.send(.grantPorts(computer: computer.id, first: ports.lowerBound, last: ports.upperBound), on: host, window: window, history: history)
                needsUpdateConstraints = true
            }
        }
        grant.onPress = ask
        range.onSubmit = ask
    }

    /// Writes the preview's button of `port`: under way, and pressed by nobody, while what it needs is
    /// opening or closing or a preview asked for here does not show yet.
    private func preview(_ port: UInt16, with button: OpticalButton, of computer: ComputerRow, _ history: String?, why: String? = nil) {
        let bridge = source.bridge, previewWindow = source.previewWindow, isPaused = computer.state == .paused
        let isBusy = previews.isBusy(port) || bridge.previewIsBusy(computer: computer.id, guestPort: port)
        button.isBusy = isBusy
        button.isEnabled = isBusy || (source.isLive && !isPaused)
        button.tip = isPaused ? DesignCopy.Ports.paused : isBusy ? DesignCopy.Ports.previewBusy : why ?? DesignCopy.Ports.preview
        button.setAccessibilityLabel("\(DesignCopy.Ports.preview) \(port)")
        button.onPress = { [previews, bridge, previewWindow] in previews.ask(port, of: computer.id, history: history, in: bridge, window: previewWindow) }
    }
}

// MARK: - Its rows

private extension OpticalLabel {
    static func port() -> OpticalLabel {
        OpticalLabel("", face: .mono, size: Plex.Size.small + 0.5, weight: .medium).holding()
    }

    static func mark() -> OpticalLabel { OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small - 1) }

    /// A word on a port, and why under the pointer. Nil takes it away.
    func mark(_ said: (text: String, why: String)?, _ ink: Paint = .ink3) {
        say(said?.text)
        toolTip = said?.why
        setAccessibilityLabel(said?.why)
        paint = ink
    }
}

private final class PortLine: Pane {
    private let number = OpticalLabel.port(), kind = OpticalLabel.mark(), gone = OpticalLabel.mark()
    private let address = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)
    private let progress = OpticalLabel("", .ink3, size: Plex.Size.small).holding()
    private let copy = OpticalButton(symbol: "doc.on.doc", style: .subtle, compact: true, tip: DesignCopy.Ports.copy)
    private let copied = Moment()
    private let browser = OpticalButton(symbol: "arrow.up.right.square", style: .subtle, compact: true, tip: DesignCopy.Ports.browser)
    private let preview = OpticalButton(symbol: "eye", style: .subtle, compact: true, tip: DesignCopy.Ports.preview)
    private let close = DockRow.remove(tip: DesignCopy.Ports.close)
    private let notice = OpticalNotice()

    init() {
        super.init()
        address.isSelectable = true
        let words = Stack.column([Stack.row([number, kind, gone]), address], spacing: 1, fills: false)
        let tools = Stack.row([progress, copy, browser, preview, close], spacing: 0)
        tools.setCustomSpacing(6, after: progress)
        pin(Stack.column([DockRow([words], [tools], high: true), notice], spacing: 0))
    }

    func show(
        _ port: PortRow, on host: HostID, isHeard: Bool, isPaused: Bool, isLive: Bool, isClosing: Bool, problem: String?,
        preview write: (OpticalButton) -> Void, onClose: @escaping @MainActor () -> Void
    ) {
        let isForward = port.kind == .forward, isBusy = isClosing || port.state != .open
        setGroup(RavineAccessibilityID.boundaryPort(port.kind == .preview ? 0 : port.guestPort))
        number.text = "\(port.guestPort)"
        number.isHidden = port.kind == .preview
        let named: (String, String)? = switch (port.kind, port.grantedBy) {
        case (.preview, _): (DesignCopy.PortKindLabel.preview, DesignCopy.Ports.proxyWhy)
        case (.oneshotCallback, _): (DesignCopy.PortKindLabel.oneshot_callback, DesignCopy.Ports.callbackWhy)
        case (.forward, .preGrant): (DesignCopy.Ports.byPreGrant, DesignCopy.Ports.byPreGrantWhy)
        case (.forward, .link): (DesignCopy.Ports.byLink, DesignCopy.Ports.byLinkWhy)
        case (.forward, .you): nil
        }
        kind.mark(named, port.kind == .preview ? .ink : .ink3)
        gone.mark(isForward && port.state == .open && !isHeard ? (DesignCopy.Ports.gone, DesignCopy.Ports.goneWhy) : nil, .amberText)
        address.isHidden = !isForward
        address.text = isForward ? BoundaryPorts.place(port, on: host) : ""
        address.toolTip = host.isRemote ? CopyTemplate.fill(DesignCopy.Ports.onServerWhy, ["host": host.displayName]) : port.address
        alphaValue = port.state == .open ? 1 : 0.75

        let offers = isBusy ? [] : BoundaryPorts.offers(port, on: host)
        progress.say(!isBusy ? nil : port.state == .opening ? DesignCopy.Progress.openPort : DesignCopy.Progress.closePort)
        copy.setShown(offers.contains(.copy))
        copy.setAccessibilityLabel("\(DesignCopy.Ports.copy) \(port.guestPort)")
        copy.onPress = { [copied, weak copy] in
            Clipboard.copy(port.address)
            copied.show { copy?.glyph?.symbol = "checkmark" } then: { copy?.glyph?.symbol = "doc.on.doc" }
        }
        browser.setShown(offers.contains(.browser))
        browser.isEnabled = !isPaused
        browser.tip = isPaused ? DesignCopy.Ports.paused : DesignCopy.Ports.browser
        browser.setAccessibilityLabel("\(DesignCopy.Ports.browser) \(port.guestPort)")
        browser.onPress = { if let url = URL(string: port.address) { NSWorkspace.shared.open(url) } }
        preview.setShown(offers.contains(.preview))
        write(preview)
        close.isBusy = isBusy
        close.isEnabled = isLive || isBusy
        close.setAccessibilityLabel(
            "\(DesignCopy.Ports.close) \(port.kind == .preview ? DesignCopy.PortKindLabel.preview : "\(port.guestPort)")")
        close.onPress = onClose
        notice.text = problem
    }
}

/// A port a program of the computer reports it listens on, on a report's dotted rail.
private final class ListenerLine: Pane {
    private let number = OpticalLabel.port(), loopback = OpticalLabel.mark()
    private let open = OpticalButton(DesignCopy.Ports.open, compact: true, tip: DesignCopy.Ports.openWhy)
    private let preview = OpticalButton(symbol: "eye", style: .subtle, compact: true, tip: DesignCopy.Ports.previewWhy)
    private let notice = OpticalNotice()

    init() {
        super.init()
        let row = DockRow([number, loopback], [Stack.row([open, preview], spacing: 2)])
        pin(Stack.column([row, notice], spacing: 0))
        let rail = RailView(.dotted)
        rail.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rail)
        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -8),
            rail.topAnchor.constraint(equalTo: row.topAnchor, constant: 4), rail.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -4),
        ])
    }

    func show(
        _ listener: ListenerRow, on host: HostID, isLive: Bool, isOpening: Bool, problem: String?, preview write: (OpticalButton) -> Void,
        onOpen: @escaping @MainActor () -> Void
    ) {
        setGroup(RavineAccessibilityID.boundaryListener(listener.port))
        number.text = "\(listener.port)"
        loopback.mark(listener.loopbackOnly ? (DesignCopy.Ports.loopback, DesignCopy.Ports.loopbackWhy) : nil)
        open.isBusy = isOpening
        open.isEnabled = isLive || isOpening
        // A server's name may take the sentence past what a tooltip holds.
        if host.isRemote { open.toolTip = CopyTemplate.fill(DesignCopy.Ports.openOnServerWhy, ["host": host.displayName]) }
        open.onPress = onOpen
        preview.setShown(!host.isRemote)
        write(preview)
        notice.text = problem
    }
}

private final class GrantLine: Pane {
    private let ports = OpticalLabel("", face: .mono, size: Plex.Size.small)
    private let remove = DockRow.remove(tip: DesignCopy.Ports.preGrantRemove)
    private let notice = OpticalNotice()

    init() {
        super.init()
        pin(Stack.column([DockRow([ports], [remove]), notice], spacing: 0))
    }

    func show(_ text: String, isBusy: Bool, isLive: Bool, problem: String?, onRemove: @escaping @MainActor () -> Void) {
        ports.text = text
        remove.isBusy = isBusy
        remove.isEnabled = isLive || isBusy
        remove.setAccessibilityLabel("\(DesignCopy.Ports.preGrantRemove) \(text)")
        remove.onPress = onRemove
        notice.text = problem
    }
}

// MARK: - What a port says and offers

extension BoundaryPorts {
    /// What the row of a port offers besides closing it.
    enum Offer: CaseIterable { case copy, browser, preview }

    nonisolated static func offers(_ port: PortRow, on host: HostID) -> [Offer] {
        port.kind == .forward && !host.isRemote ? Offer.allCases : []
    }

    /// Where a forward is open: its address on this Mac, or the server it is open on.
    nonisolated static func place(_ port: PortRow, on host: HostID) -> String {
        guard host.isRemote else { return shortAddress(port) }
        return CopyTemplate.fill(DesignCopy.Ports.onServer, ["host": host.displayName, "port": String(port.hostPort)])
    }

    /// The forwards first by port, the preview proxy next, the sign-in callbacks last.
    nonisolated static func order(_ ports: [PortRow]) -> [PortRow] {
        func rank(_ k: PortKind) -> Int {
            switch k {
            case .forward: 0
            case .preview: 1
            case .oneshotCallback: 2
            }
        }
        return ports.sorted { (rank($0.kind), $0.guestPort, $0.id) < (rank($1.kind), $1.guestPort, $1.id) }
    }

    /// `3000.c7.localhost:49152`: the address without its scheme, as the dock shows it.
    nonisolated static func shortAddress(_ port: PortRow) -> String {
        "\(port.guestPort).c\(port.computer).localhost:\(port.hostPort)"
    }

    nonisolated static func rangeText(_ first: UInt16, _ last: UInt16) -> String {
        first == last ? "\(first)" : "\(first)–\(last)"
    }
}
