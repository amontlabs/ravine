import AppKit
import RavineAppCore
import RavineClient

/// Ravine in the menu bar: its mark, how many requests and links wait for the owner, and the deck a
/// click opens.
@MainActor
final class StatusItem: NSObject {
    private let model: ShellModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let deck: DeckPanel
    private var follows: [Task<Void, Never>] = []

    init(_ model: ShellModel, showWindow: @escaping @MainActor () -> Void, quit: @escaping @MainActor () -> Void) {
        self.model = model
        deck = DeckPanel { [model] close in
            Deck(model, showWindow: { close(); showWindow() }, quit: quit)
        }
        super.init()
        item.button?.image = RavineIconRenderer.menuBarTemplateImage(side: 18)
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(press)
        item.button?.sendAction(on: .leftMouseDown)
        follows = [
            followValue { MenuBarWaiting(fleet: model.fleet) } _: { [weak self] _, waiting in
                self?.item.button?.title = waiting.badge ?? ""
                self?.item.button?.setAccessibilityLabel(waiting.accessibilityLabel)
            },
            // The item lives as long as the app: the preview windows follow every server from here.
            followValue {
                model.fleet.hosts.map { PreviewKeep(host: $0, bridge: model.bridge) }
            } _: { _, _ in PreviewWindows.shared.sync(fleet: model.fleet) },
        ]
    }

    isolated deinit {
        for task in follows { task.cancel() }
        NSStatusBar.system.removeStatusItem(item)
    }

    @objc private func press() {
        guard let button = item.button, let window = button.window else { return }
        deck.toggle(under: window.convertToScreen(button.convert(button.bounds, to: nil)))
    }
}

/// The panel under the menu bar item. It takes the keyboard without making Ravine the active app. It
/// holds its content only while it is on screen: closed, nothing of it reads or follows anything.
final class DeckPanel: NSPanel {
    private let make: @MainActor (_ close: @escaping @MainActor () -> Void) -> NSView
    private var outside: Any?

    init(_ make: @escaping @MainActor (_ close: @escaping @MainActor () -> Void) -> NSView) {
        self.make = make
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        isReleasedWhenClosed = false
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = nil
    }

    isolated deinit { stopWatching() }

    override var canBecomeKey: Bool { true }

    func toggle(under button: NSRect) {
        if isVisible { return close() }
        let content = make { [weak self] in self?.close() }
        content.wantsLayer = true
        content.layer?.cornerRadius = DesignTokens.Radius.popover
        content.layer?.masksToBounds = true
        contentView = content
        let size = content.fittingSize, screen = NSScreen.screens.first { $0.frame.intersects(button) }?.visibleFrame ?? button
        let left = max(min(button.midX - size.width / 2, screen.maxX - size.width - 8), screen.minX + 8)
        top = button.minY - 4
        setFrame(NSRect(x: left, y: top - size.height, width: size.width, height: size.height), display: false)
        makeKeyAndOrderFront(nil)
        KeyViewLoop.refresh(in: self)
        stopWatching()
        outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    private func stopWatching() {
        outside.map(NSEvent.removeMonitor)
        outside = nil
    }

    /// The deck hangs from here whatever height it takes.
    private var top: CGFloat = 0

    /// The window server draws the new frame with the next display: one asked for here would draw what is not
    /// laid out yet.
    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        if let height = contentView?.fittingSize.height, abs(height - frame.height) > 0.5 {
            setFrame(NSRect(x: frame.minX, y: top - height, width: frame.width, height: height), display: false)
        }
        KeyViewLoop.refresh(in: self)
    }

    override func close() {
        stopWatching()
        super.close()
        contentView = nil
    }

    override func resignKey() {
        super.resignKey()
        if isVisible { close() }
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

/// What the panel shows of this Mac: the connection, what waits for the owner, every computer with what
/// can be done to it without the window, and the way to the window.
final class Deck: ModelPane {
    private static let fewLinks = 4, fewComputers = 8

    private let dot = StatusDot(.turning, label: ""), title = OpticalLabel("", weight: .semibold)
    private let why = OpticalLabel("", .ink2, size: Plex.Size.small, lines: 0)
    private let links = Stack.column(spacing: 10), places = Stack.column(spacing: 2), computers = Stack.column(spacing: 4)
    private let none = OpticalLabel("", .ink2, size: Plex.Size.small)
    private let reconnect = OpticalButton("Reconnect now", compact: true), new = OpticalButton("New computer", symbol: "plus", compact: true)
    private let more = PlaceRow()
    private lazy var waiting = Stack.column([Self.section([
        OpticalLabel("Waiting for you", .amberText, size: Plex.Size.small, weight: .semibold), OpticalScroll(links, cap: 300), places,
    ]), OpticalDivider()], spacing: 0)
    private let showWindow: @MainActor () -> Void

    init(_ model: ShellModel, showWindow: @escaping @MainActor () -> Void, quit: @escaping @MainActor () -> Void) {
        self.showWindow = showWindow
        super.init(model, background: .e2)
        setGroup(RavineAccessibilityID.menuBarDeck, label: "Ravine")
        new.onPress = { [weak self] in self?.open { $0.shell.open(.newComputer) } }
        reconnect.onPress = { model.fleet.reconnect(.local) }
        let foot = Stack.bar(
            [OpticalButton("Overview", style: .subtle) { [weak self] in self?.showOverview(on: .local) }],
            [OpticalButton("Open Ravine", style: .subtle) { showWindow() }, OpticalButton("Quit Ravine", style: .subtle, onPress: quit)], spacing: 4)
        foot.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        pin(Stack.column([
            Self.section([Stack.bar([dot, title], [reconnect]), why]), OpticalDivider(), waiting,
            Self.section([Stack.bar([none], [new]), computers, more]), OpticalDivider(), foot,
        ], spacing: 0))
        fix(width: 340)
    }

    private static func section(_ views: [NSView]) -> Stack {
        let section = Stack.column(views, spacing: 6)
        section.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        return section
    }

    private struct Link: Identifiable {
        let row: LinkRow
        var id: LinkRow { row }
    }

    private struct Place: Identifiable {
        let text: String, host: HostID
        var id: String { "\(host) \(text)" }
    }

    override func update() {
        let bridge = model.bridge, hostState = bridge.host(.local)
        let state = bridge.connectionState(on: .local), asked = MenuBarWaiting(fleet: model.fleet)
        let all = hostState?.summary.computers ?? []
        let history = hostState?.history ?? (bridge.shownHost == .local ? bridge.projection?.history : nil)
        let mark = bridge.connectionMark(on: .local)
        let hasState = history != nil
        dot.show(.init(mark), label: mark.title)
        title.text = mark.title
        why.say(state.isLive ? nil : state.userMessage)
        reconnect.setShown(!state.isConnected)

        waiting.setShown(!asked.links.isEmpty || !asked.places.isEmpty)
        let shownLinks = asked.links.prefix(Self.fewLinks), hidden = asked.links.count - shownLinks.count
        links.sync(shownLinks.map(Link.init), make: { [model] in DeckLink(model, $0.row) }, update: { _, _ in })
        places.sync(
            (hidden > 0 ? [Place(text: "\(hidden) more in Overview", host: .local)] : []) + asked.places.map { Place(text: $0.text, host: $0.host) },
            make: { _ in PlaceRow(waiting: true) }, update: { row, place in row.show(place.text) { [weak self] in self?.showOverview(on: place.host) } })

        computers.sync(Deck.ordered(all, held: asked.held).prefix(Self.fewComputers).map { computer in
            DeckComputer.Shown(
                computer: computer, held: asked.held[computer.id, default: 0], links: asked.links.count { $0.computer == computer.id }, history: history)
        }, make: { [model] _ in
            DeckComputer(model) { [weak self] id in
                self?.open { m in m.fleet.open(FleetComputerRef(host: .local, computer: id)) }
            }
        }, update: { $0.shown = $1 })
        none.say(!all.isEmpty ? nil : !hasState ? "Ravine is waiting for the engine." : "No computers yet.")
        new.setShown(all.isEmpty && hasState)
        more.setShown(all.count > Self.fewComputers)
        more.show("\(all.count - Self.fewComputers) more in Overview") { [weak self] in self?.showOverview(on: .local) }
    }

    /// Shows the window on this Mac, then does `act` there.
    private func open(_ act: (ShellModel) -> Void) {
        model.shell.close()
        model.fleet.select(host: .local)
        act(model)
        showWindow()
    }

    private func showOverview(on host: HostID) {
        model.shell.close()
        model.fleet.select(host: host)
        let win = model.fleet.window(for: host)
        win.showOverview()
        try? win.syncView(to: model.bridge, host: host)
        showWindow()
    }

    /// The window reads the records of the server it shows, and only while it is on screen: what the
    /// deck says of this Mac's computers is read, and ages, from here.
    override func follow() -> [Task<Void, Never>] {
        followRecords(
            bridge: { [model] in model.bridge },
            host: { .local },
            isShown: { true })
    }
}

/// A row that leads to Overview.
private final class PlaceRow: RowButton {
    private let words = OpticalLabel("", size: Plex.Size.small, cut: .byTruncatingMiddle)

    init(waiting: Bool = false) {
        let views: [NSView?] = [waiting ? Dot(.amber) : nil, words, Stack.gap(), Glyph("chevron.right", size: 9, waiting ? .ink2 : .ink3)]
        super.init(views)
        tip = "Answer in Overview"
    }

    func show(_ text: String, _ press: @escaping @MainActor () -> Void) {
        words.text = text
        setAccessibilityLabel(text)
        onPress = press
    }
}

/// A link with its two answers. Why the last answer was not done is said here too: the window may be
/// closed.
private final class DeckLink: ModelPane {
    private let link: LinkRow
    private let problem = OpticalLabel("", .carmine, size: Plex.Size.small, lines: 0)
    private let deny = OpticalButton("Deny", compact: true), open = OpticalButton("Open in browser", compact: true)

    init(_ model: ShellModel, _ link: LinkRow) {
        self.link = link
        super.init(model)
        let plain = LinkHost.plain(of: link.url), query = LinkHost.querySummary(of: link.url), small = Plex.Size.small - 1
        let head: [NSView?] = [
            OpticalBadge(model.bridge.computerName(link.computer, on: .local) ?? "Computer \(link.computer)"),
            plain.map { OpticalLabel($0, face: .mono, size: small, weight: .medium, cut: .byTruncatingMiddle) }
                ?? OpticalBadge(DesignCopy.EpistemicBadge.noPlainHost, .attention),
            query.map { OpticalLabel("\($0.byteLength) B", .ink3, face: .mono, size: Plex.Size.micro - 1).holding() },
        ]
        let decoded = OpticalLabel(query?.decoded ?? "", .ink2, face: .mono, size: small, lines: 2)
        decoded.isHidden = query?.decoded.isEmpty != false
        decoded.toolTip = query?.decoded
        // A link that hides its host is read whole before it is opened.
        let url = OpticalLabel(link.url, plain == nil ? .ink : .ink2, face: .mono, size: small, lines: plain == nil ? 0 : 2)
        url.toolTip = link.url
        pin(Stack.column([
            Stack.bar(head.compactMap { $0 }, spacing: 6), decoded, OpticalScroll(url, cap: 120), problem, Stack.bar([], [StandingControls([deny, open])]),
        ], spacing: 4), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 0))
        edgeBar(.amber)
    }

    override func update() {
        let bridge = model.bridge
        let history = bridge.projection(of: .local)?.history, window = model.fleet.window(for: .local)
        let answer = LinkAnswer(bridge: bridge, link: link.id, on: .local)
        deny.onPress = { [link] in bridge.send(.denyLink(link: link.id), on: .local, window: window, history: history) }
        open.onPress = { [link] in bridge.send(.approveLink(link: link.id), on: .local, window: window, history: history) }
        for button in [deny, open] { button.isEnabled = !answer.isDisabled(live: bridge.connectionState(on: .local).isLive) }
        problem.say(answer.problem)
    }
}

/// A computer: its state, what needs the owner, and what its state lets be done. One that cannot be
/// undone is asked again in the row.
private final class DeckComputer: ModelPane {
    /// `history` is the one the row is drawn in: what a press does is sent in it.
    struct Shown: Equatable, Identifiable {
        let computer: FleetComputerSummary, held: Int, links: Int, history: String?
        var id: UInt64 { computer.id }
    }

    var shown: Shown? {
        didSet {
            guard shown != oldValue else { return }
            // A question the computer can no longer take is not asked again once it can.
            if let asked = confirming, !asked.holds(in: model.bridge, on: .local) { confirming = nil }
            needsUpdateConstraints = true
        }
    }
    private var confirming: DestructiveConfirmation? { didSet { needsUpdateConstraints = true } }
    private let aperture = ApertureView(side: DesignGeometry.Aperture.titlebarSize)
    private let name = OpticalLabel("", weight: .medium, cut: .byTruncatingMiddle), alerts = Stack.row(spacing: 4), busy = Spinner(size: 11)
    private let says = OpticalLabel("", .ink2, size: Plex.Size.small, lines: 0)
    private let run = OpticalButton(symbol: "play", style: .raised, compact: true)
    private let stop = OpticalButton(symbol: "stop", style: .raised, compact: true)
    private let show = OpticalButton(symbol: "macwindow", style: .raised, compact: true, tip: "Open in window")
    private let cancel = OpticalButton("Cancel", compact: true), confirm = OpticalButton("Stop", style: .carmine, compact: true)
    private lazy var answers = Stack.bar([], [StandingControls([cancel, confirm])])
    private let open: @MainActor (UInt64) -> Void

    private struct Alert: Identifiable {
        let id: String, tone: OpticalBadge.Tone
    }

    init(_ model: ShellModel, open: @escaping @MainActor (UInt64) -> Void) {
        self.open = open
        super.init(model)
        name.widthAnchor.constraint(lessThanOrEqualToConstant: 130).isActive = true
        pin(Stack.column([
            Stack.bar([aperture, name, alerts], [StandingControls([busy, run, stop, show], spacing: 4)]), says, answers,
        ], spacing: 4))
        cancel.onPress = { [weak self] in self?.confirming = nil }
    }

    override func update() {
        guard let shown else { return }
        let bridge = model.bridge, computer = shown.computer
        let asked = confirming.flatMap { $0.holds(in: bridge, on: .local) ? $0 : nil }
        let isBusy = bridge.computerIsHeld(computer.id, on: .local)
        let acts = !isBusy && asked == nil && bridge.connectionState(on: .local).isLive
        aperture.apply(ShellAperture.model(computer, waiting: shown.held + shown.links, in: bridge, on: .local))
        name.text = computer.name
        alerts.sync(OverviewLaneAlerts(summary: computer, held: shown.held, links: shown.links).alerts.map { alert in
            Alert(id: alert.text, tone: alert.tone)
        }, make: { OpticalBadge($0.id, $0.tone) }, update: { $0.tone = $1.tone })
        busy.isHidden = !isBusy
        busy.toolTip = bridge.projection(of: .local)?.computer(computer.id).map { bridge.computerBusyTitle($0, on: .local) }
        for (button, action, symbol) in [(run, computer.runs, computer.state == .running ? "pause" : "play"), (stop, computer.stops, "stop")] {
            button.setShown(acts && action != nil)
            guard let action else { continue }
            button.glyph?.symbol = symbol
            button.toolTip = "\(action.kind.title) \(computer.name)"
            button.setAccessibilityLabel("\(action.kind.title) \(computer.name)")
            button.onPress = { [weak self] in self?.act(action, on: computer.id, shown.history) }
        }
        show.onPress = { [open] in open(computer.id) }
        answers.setShown(asked != nil)
        if let asked {
            confirm.title = asked.kind.title
            confirm.onPress = { [weak self, window = model.fleet.window(for: .local)] in
                self?.confirming = nil
                if asked.holds(in: bridge, on: .local) { asked.send(in: bridge, on: .local, window: window) }
            }
        }
        // The window, which shows these too, may be closed.
        let problem = bridge.lastProblem(.computer(computer.id), on: .local)
        says.say(asked?.kind.consequence ?? problem ?? (computer.pauseCause == nil ? nil : computer.stateWord))
        says.paint = asked == nil && problem == nil ? .ink2 : .carmine
    }

    private func act(_ action: UserAction, on computer: UInt64, _ history: String?) {
        guard action.kind.isDestructive else {
            model.bridge.send(action, on: .local, window: model.fleet.window(for: .local), history: history)
            return
        }
        confirming = DestructiveConfirmation(kind: action.kind, computer: computer, history: history)
    }
}

private extension FleetComputerSummary {
    /// Starts, pauses or resumes it, as its state allows.
    var runs: UserAction? {
        switch state {
        case .stopped: .start(computer: id)
        case .running: .pause(computer: id)
        case .paused: .resume(computer: id)
        default: nil
        }
    }

    var stops: UserAction? { state.canStop ? .stop(computer: id) : nil }
}

// MARK: - What it lists

extension Deck {
    /// Those that need you first, each group in its own order: the panel lists only the first few,
    /// and may be all that is open.
    static func ordered(_ peers: [FleetComputerSummary], held: [UInt64: Int]) -> [FleetComputerSummary] {
        func needsYou(_ c: FleetComputerSummary) -> Bool {
            held[c.id, default: 0] > 0 || c.waitingLinkCount > 0 || c.pauseCause != nil
        }
        return peers.filter(needsYou) + peers.filter { !needsYou($0) }
    }
}
