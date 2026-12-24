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
    static let listenersShown = BoundaryPortsSection.listenersShown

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
        DesignCopy.Ports.rangePlaceholder, id: RavineAccessibilityID.boundaryPortsGrantField, face: .mono).leavingOnEscape()
    private let grant = OpticalButton(DesignCopy.Ports.preGrant, tip: DesignCopy.Ports.preGrantWhy)
    private let notice = DockNotice()

    private let previews: PreviewRequests
    private var awaited = DockLast<PreviewRequests.Awaited>()
    private var showsAll = false { didSet { needsUpdateConstraints = true } }

    init(_ source: BoundarySource, previews: PreviewRequests) {
        self.previews = previews
        let unverified = OpticalBadge(DesignCopy.Ports.unverified.uppercased())
        unverified.toolTip = DesignCopy.Ports.unverifiedWhy
        listening = DockTitle(DesignCopy.Ports.listening, mark: unverified)
        reported = Stack.column([listening, silent, listeners, Stack.row([more])], spacing: 6)
        super.init(source)
        content.spacing = 16
        [
            Stack.column([title, standing, lines, opening], spacing: 6), reported,
            Stack.column([grantedTitle, grants, granting, Stack.filled([range, grant]), notice], spacing: 6),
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
        let store = source.store, isLive = source.isLive, underWay = source.ghosts(of: computer)
        let open = source.ports(of: computer), heard = store.projection?.listeners(of: computer.id) ?? []
        let isStopped = computer.state == .stopped, isPaused = computer.state == .paused

        title.count = isStopped ? 0 : open.count
        lines.sync(isStopped ? [] : BoundaryPortsSection.order(open).map(Port.init), make: { _ in PortLine() }, update: { line, item in
            let port = item.row
            line.show(
                port, on: store.host, isHeard: heard.contains { $0.port == port.guestPort }, isPaused: isPaused, isLive: isLive,
                isClosing: store.actions[.port(port.id)] != nil, problem: store.lastProblem(.port(port.id)), preview: { button in
                    preview(port.guestPort, with: button, of: computer, history)
                }
            ) { store.submit(.closePort(port: port.id), history: history) }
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
        reported.isHidden = isStopped
        showGrants(underWay, of: computer, history)

        // Carried out after the section is written: it sends what the preview needs.
        if awaited.isNew(previews.awaited(in: store)) { Task { [previews] in previews.advance(in: store) } }
    }

    private func showListeners(_ unopened: [ListenerRow], of computer: ComputerRow, _ history: String?) {
        let store = source.store
        listening.count = unopened.count
        silent.isHidden = !unopened.isEmpty
        let shown = showsAll ? unopened : Array(unopened.prefix(Self.listenersShown))
        listeners.sync(shown.map(Listener.init), make: { _ in ListenerLine() }, update: { line, item in
            let port = item.row.port, key = ActionKey.newPort(computer: computer.id, guestPort: port)
            line.show(
                item.row, on: store.host, isLive: source.isLive, isOpening: store.actions[key] != nil, problem: store.lastProblem(key),
                preview: { preview(port, with: $0, of: computer, history, why: DesignCopy.Ports.previewWhy) }
            ) { store.submit(.openPort(computer: computer.id, guestPort: port, kind: .forward), history: history) }
        })
        more.superview?.isHidden = unopened.count <= Self.listenersShown
        more.title = showsAll ? DesignCopy.Ports.fewer : "\(unopened.count - Self.listenersShown) \(DesignCopy.Ports.more)"
        more.setAccessibilityLabel(more.title)
    }

    private func showGrants(_ underWay: BoundaryGhosts, of computer: ComputerRow, _ history: String?) {
        let store = source.store, isLive = source.isLive, held = store.projection?.portGrants(of: computer.id) ?? []
        grantedTitle.count = held.count
        grants.sync(held.map(Grant.init), make: { _ in GrantLine() }, update: { line, item in
            let range = item.range, key = ActionKey.portGrant(computer: computer.id, first: range.first, last: range.last)
            line.show(
                BoundaryPortsSection.rangeText(range.first, range.last), isBusy: store.actions[key] != nil, isLive: isLive,
                problem: store.lastProblem(key)
            ) { store.submit(.revokePorts(computer: computer.id, first: range.first, last: range.last), history: history) }
        })
        granting.ghosts = underWay.preGranting.filter { asked in
            !held.contains { $0.first == asked.lowerBound && $0.last == asked.upperBound }
        }.map { .init(progress: DesignCopy.Progress.grantPorts, subject: BoundaryPortsSection.rangeText($0.lowerBound, $0.upperBound)) }
        grant.isEnabled = isLive && !range.text.trimmingCharacters(in: .whitespaces).isEmpty
        let ask: @MainActor () -> Void = { [weak self] in
            guard let self, grant.isEnabled else { return }
            switch PortGrantInput.parse(range.text, grants: held) {
            case .failure(.notPorts): notice.text = DesignCopy.Ports.refused
            case .failure(.overlaps): notice.text = DesignCopy.Ports.overlap
            case .success(let ports):
                notice.text = nil
                range.text = ""
                store.submit(.grantPorts(computer: computer.id, first: ports.lowerBound, last: ports.upperBound), history: history)
                needsUpdateConstraints = true
            }
        }
        grant.onPress = ask
        range.onSubmit = ask
    }

    /// Writes the preview's button of `port`: under way, and pressed by nobody, while what it needs is
    /// opening or closing or a preview asked for here does not show yet.
    private func preview(_ port: UInt16, with button: OpticalButton, of computer: ComputerRow, _ history: String?, why: String? = nil) {
        let store = source.store, isPaused = computer.state == .paused
        let isBusy = previews.isBusy(port) || store.previewIsBusy(computer: computer.id, guestPort: port)
        button.isBusy = isBusy
        button.isEnabled = isBusy || (source.isLive && !isPaused)
        button.tip = isPaused ? DesignCopy.Ports.paused : isBusy ? DesignCopy.Ports.previewBusy : why ?? DesignCopy.Ports.preview
        button.setAccessibilityLabel("\(DesignCopy.Ports.preview) \(port)")
        button.onPress = { [previews] in previews.ask(port, of: computer.id, history: history, in: store) }
    }
}

// MARK: - Its rows

private extension OpticalLabel {
    static func port() -> OpticalLabel {
        let label = OpticalLabel("", face: .mono, size: Plex.Size.small + 0.5, weight: .medium)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    static func mark() -> OpticalLabel { OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small - 1) }

    /// A word on a port, and why under the pointer. Nil takes it away.
    func mark(_ said: (text: String, why: String)?, _ ink: Paint = .ink3) {
        isHidden = said == nil
        text = said?.text ?? ""
        toolTip = said?.why
        setAccessibilityLabel(said?.why)
        paint = ink
    }
}

private final class PortLine: NSView {
    private let number = OpticalLabel.port(), kind = OpticalLabel.mark(), gone = OpticalLabel.mark()
    private let address = OpticalLabel("", .ink3, face: .mono, size: Plex.Size.small - 1, cut: .byTruncatingMiddle)
    private let progress = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let copy = OpticalButton(symbol: "doc.on.doc", style: .subtle, compact: true, tip: DesignCopy.Ports.copy)
    private let copied = Glyph("checkmark", size: 11, .ink)
    private let browser = OpticalButton(symbol: "arrow.up.right.square", style: .subtle, compact: true, tip: DesignCopy.Ports.browser)
    private let preview = OpticalButton(symbol: "eye", style: .subtle, compact: true, tip: DesignCopy.Ports.preview)
    private let close = DockRow.remove(tip: DesignCopy.Ports.close)
    private let notice = DockNotice()

    init() {
        super.init(frame: .zero)
        address.isSelectable = true
        progress.setContentCompressionResistancePriority(.required, for: .horizontal)
        copied.fix(width: 22)
        copied.isHidden = true
        let words = Stack.column([Stack.row([number, kind, gone]), address], spacing: 1, fills: false)
        let tools = Stack.row([progress, copy, copied, browser, preview, close], spacing: 0)
        tools.setCustomSpacing(6, after: progress)
        pin(Stack.column([DockRow([words], [tools], high: true), notice], spacing: 0))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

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
        address.text = isForward ? BoundaryPortsSection.place(port, on: host) : ""
        address.toolTip = host.isRemote ? CopyTemplate.fill(DesignCopy.Ports.onServerWhy, ["host": host.displayName]) : port.address
        alphaValue = port.state == .open ? 1 : 0.75

        let offers = isBusy ? [] : BoundaryPortsSection.offers(port, on: host)
        progress.isHidden = !isBusy
        progress.text = port.state == .opening ? DesignCopy.Progress.openPort : DesignCopy.Progress.closePort
        copy.isHidden = !offers.contains(.copy) || !copied.isHidden
        copy.setAccessibilityLabel("\(DesignCopy.Ports.copy) \(port.guestPort)")
        copy.onPress = { [weak self] in
            Clipboard.copy(port.address)
            self?.flash()
        }
        browser.isHidden = !offers.contains(.browser)
        browser.isEnabled = !isPaused
        browser.tip = isPaused ? DesignCopy.Ports.paused : DesignCopy.Ports.browser
        browser.setAccessibilityLabel("\(DesignCopy.Ports.browser) \(port.guestPort)")
        browser.onPress = { if let url = URL(string: port.address) { NSWorkspace.shared.open(url) } }
        preview.isHidden = !offers.contains(.preview)
        write(preview)
        close.isBusy = isBusy
        close.isEnabled = isLive || isBusy
        close.setAccessibilityLabel(
            "\(DesignCopy.Ports.close) \(port.kind == .preview ? DesignCopy.PortKindLabel.preview : "\(port.guestPort)")")
        close.onPress = onClose
        notice.text = problem
    }

    /// Says for a moment that the address was copied, in the place of the button.
    private func flash() {
        (copy.isHidden, copied.isHidden) = (true, false)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard let self else { return }
            (copy.isHidden, copied.isHidden) = (browser.isHidden, true)
        }
    }
}

/// A port a program of the computer reports it listens on, on a report's dotted rail.
private final class ListenerLine: NSView {
    private let number = OpticalLabel.port(), loopback = OpticalLabel.mark()
    private let open = OpticalButton(DesignCopy.Ports.open, compact: true, tip: DesignCopy.Ports.openWhy)
    private let preview = OpticalButton(symbol: "eye", style: .subtle, compact: true, tip: DesignCopy.Ports.previewWhy)
    private let notice = DockNotice()

    init() {
        super.init(frame: .zero)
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

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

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
        preview.isHidden = host.isRemote
        write(preview)
        notice.text = problem
    }
}

private final class GrantLine: NSView {
    private let ports = OpticalLabel("", face: .mono, size: Plex.Size.small)
    private let remove = DockRow.remove(tip: DesignCopy.Ports.preGrantRemove)
    private let notice = DockNotice()

    init() {
        super.init(frame: .zero)
        pin(Stack.column([DockRow([ports], [remove]), notice], spacing: 0))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, isBusy: Bool, isLive: Bool, problem: String?, onRemove: @escaping @MainActor () -> Void) {
        ports.text = text
        remove.isBusy = isBusy
        remove.isEnabled = isLive || isBusy
        remove.setAccessibilityLabel("\(DesignCopy.Ports.preGrantRemove) \(text)")
        remove.onPress = onRemove
        notice.text = problem
    }
}
