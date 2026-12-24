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
            followShell { MenuBarWaiting(fleet: model.fleet).count } _: { [weak self] _, count in
                self?.item.button?.title = count > 0 ? "\(count)" : ""
                self?.item.button?.setAccessibilityLabel(count > 0 ? "Ravine, \(count) waiting" : "Ravine")
            },
            // The item lives as long as the app: the preview windows follow every server from here.
            followShell {
                model.fleet.hosts.map { PreviewKeep(host: $0, projection: model.fleet.store(for: $0)?.projection) }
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
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = nil
    }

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
        outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    /// The deck hangs from here whatever height it takes.
    private var top: CGFloat = 0

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        guard let height = contentView?.fittingSize.height, abs(height - frame.height) > 0.5 else { return }
        setFrame(NSRect(x: frame.minX, y: top - height, width: frame.width, height: height), display: true)
    }

    override func close() {
        if let outside { NSEvent.removeMonitor(outside) }
        outside = nil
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
final class Deck: ShellPane {
    private static let fewLinks = 4, fewComputers = 8

    private let dot = ShellTag(), title = NSTextField.shell(.ravine(.body, weight: .semibold))
    private let why = NSTextField.shell(.ravine(.small), .ink2, lines: 0)
    private let waitingTitle = NSTextField.shell(.ravine(.small, weight: .semibold), .amberText)
    private let links = NSStackView(down: [], spacing: 10)
    private let places = NSStackView(down: [], spacing: 2)
    private let computers = NSStackView(down: [], spacing: 4)
    private let none = NSTextField.shell(.ravine(.small), .ink2)
    private let reconnect = ShellButton(.compact, "Reconnect now")
    private let new = ShellButton(.compact)
    private let more = ShellButton(.row)
    private lazy var waiting = section([waitingTitle, ShellScroll(links, cap: 300), places])
    private let underWaiting = ShellBlock(.line, height: 1)
    private var linkRows = ShellRows<LinkRow, DeckLink>()
    private var computerRows = ShellRows<UInt64, DeckComputer>()
    private let showWindow: @MainActor () -> Void
    private var store: RavineStore { model.fleet.local }

    init(_ model: ShellModel, showWindow: @escaping @MainActor () -> Void, quit: @escaping @MainActor () -> Void) {
        self.showWindow = showWindow
        super.init(model, fill: .e2)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(RavineAccessibilityID.menuBarDeck)
        setAccessibilityLabel("Ravine")
        waitingTitle.say("Waiting for you")
        new.say("New computer", symbol: "plus")
        new.onPress = { [weak self] in self?.open { $0.shell.open(.newComputer) } }
        reconnect.onPress = { [store] in store.reconnectNow() }
        more.onPress = { [weak self] in self?.showOverview(on: .local) }
        let head = NSStackView(across: [dot, title, NSView(), reconnect], spacing: 8)
        let foot = NSStackView(across: [
            ShellButton(.flat, "Overview") { [weak self] in self?.showOverview(on: .local) }, NSView(),
            ShellButton(.flat, "Open Ravine") { showWindow() }, ShellButton(.flat, "Quit Ravine", quit),
        ], spacing: 4)
        foot.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        let empty = NSStackView(across: [none, NSView(), new], spacing: 8)
        NSStackView(down: [
            section([head, why]), ShellBlock(.line, height: 1), waiting, underWaiting,
            section([empty, computers, more]), ShellBlock(.line, height: 1), foot,
        ], spacing: 0).pinShell(in: self)
        widthAnchor.constraint(equalToConstant: 340).isActive = true
    }

    private func section(_ views: [NSView]) -> NSStackView {
        NSStackView(down: views, spacing: 6, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    }

    override func refresh() {
        let state = store.connectionState, asked = MenuBarWaiting(fleet: model.fleet), all = store.fleetSummary.computers
        dot.pieces = [.connection(store.connectionMark)]
        title.say(store.connectionMark.title)
        why.say(state.isLive ? nil : state.userMessage)
        reconnect.isHidden = state.isConnected

        for view in [waiting, underWaiting] { view.isHidden = asked.links.isEmpty && asked.places.isEmpty }
        let shownLinks = asked.links.prefix(Self.fewLinks)
        links.arrange(linkRows.keep(shownLinks) { DeckLink(model, $0) })
        let hidden = asked.links.count - shownLinks.count
        places.arrange((hidden > 0 ? [place("\(hidden) more in Overview", .local)] : []) + asked.places.map { place($0.text, $0.host) })

        let shown = MenuBarDeck.ordered(all, held: asked.held).prefix(Self.fewComputers)
        computers.arrange(computerRows.keep(shown.map(\.id)) { _ in
            DeckComputer(model) { [weak self] id in self?.open { $0.fleet.local.openComputer(id) } }
        })
        for computer in shown {
            computerRows[computer.id]?.shown = DeckComputer.Shown(
                computer: computer, held: asked.held[computer.id, default: 0], links: asked.links.count { $0.computer == computer.id })
        }
        none.say(!all.isEmpty ? nil : store.projection == nil ? "Ravine is waiting for the engine." : "No computers yet.")
        new.isHidden = !all.isEmpty || store.projection == nil
        more.isHidden = all.count <= Self.fewComputers
        more.say("\(all.count - Self.fewComputers) more in Overview")
    }

    private func place(_ text: String, _ host: HostID) -> ShellButton {
        let button = ShellButton(.row) { [weak self] in self?.showOverview(on: host) }
        button.pieces = [
            .text(text, .ravine(.small), .shell(.ink), cut: .byTruncatingMiddle), .gap, .symbol("chevron.right", 9, .shell(.ink3)),
        ]
        button.setAccessibilityLabel(text)
        button.toolTip = "Answer in Overview"
        return button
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
        model.fleet.store(for: host)?.showOverview()
        showWindow()
    }

    /// The window reads the records of the server it shows, and only while it is on screen: what the
    /// deck says of this Mac's computers is read, and ages, from here.
    override func startFollowing() -> [Task<Void, Never>] { followRecords { [store] in store } isShown: { true } }
}

/// A link with its two answers. Why the last answer was not done is said here too: the window may be
/// closed.
private final class DeckLink: ShellPane {
    private let link: LinkRow
    private let problem = NSTextField.shell(.ravine(.small), .crimsonText, lines: 0)
    private let deny = ShellButton(.compact, "Deny"), open = ShellButton(.compact, "Open in browser")

    init(_ model: ShellModel, _ link: LinkRow) {
        self.link = link
        super.init(model)
        let store = model.fleet.local, history = store.projection?.history
        let plain = LinkHost.plain(of: link.url), query = LinkHost.querySummary(of: link.url)
        let head = ShellTag([.tag(store.computerName(link.computer) ?? "Computer \(link.computer)", .shell(.ink2))]
            + (plain.map { [.text($0, .ravineMono(.small, weight: .medium), .shell(.ink), limit: 170, cut: .byTruncatingMiddle)] }
                ?? [.tag(DesignCopy.EpistemicBadge.noPlainHost, .shell(.amberText))])
            + (query.map { [.text("\($0.byteLength) B", .ravineMono(.micro), .shell(.ink3))] } ?? []))
        let decoded = NSTextField.shell(.ravineMono(.small), .ink2, lines: 2)
        decoded.say(query.flatMap { $0.decoded.isEmpty ? nil : $0.decoded })
        decoded.toolTip = query?.decoded
        // A link that hides its host is read whole before it is opened.
        let url = NSTextField.shell(.ravineMono(.small), plain == nil ? .ink : .ink2, lines: plain == nil ? 0 : 2)
        url.say(link.url)
        url.toolTip = link.url
        deny.onPress = { store.submit(.denyLink(link: link.id), history: history) }
        open.onPress = { store.submit(.approveLink(link: link.id), history: history) }
        let answers = StandingControls(across: [deny, open], spacing: 6)
        let said = NSStackView(
            down: [head, decoded, ShellScroll(url, cap: 120), problem, NSStackView(across: [NSView(), answers], spacing: 0)], spacing: 4)
        let row = NSStackView(across: [ShellBlock(.amber, width: 2), said], spacing: 10, align: .top)
        row.pinShell(in: self)
        row.arrangedSubviews[0].heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
    }

    override func refresh() {
        let answer = LinkAnswer(store: model.fleet.local, link: link.id)
        for button in [deny, open] { button.isEnabled = !answer.isDisabled(live: model.fleet.local.connectionState.isLive) }
        problem.say(answer.problem)
    }
}

/// A computer: its state, what needs the owner, and what its state lets be done. One that cannot be
/// undone is asked again in the row.
private final class DeckComputer: ShellPane {
    struct Shown: Equatable { let computer: FleetComputerSummary, held: Int, links: Int }

    var shown: Shown? { didSet { if shown != oldValue { needsUpdateConstraints = true } } }
    private var confirming: DestructiveConfirmation? { didSet { needsUpdateConstraints = true } }
    private let head = ShellTag(), busy = ShellSpinner()
    private let says = NSTextField.shell(.ravine(.small), .ink2, lines: 0)
    private lazy var run = ShellButton(.flat) { [weak self] in self?.act(\.runs) }
    private lazy var stop = ShellButton(.flat) { [weak self] in self?.act(\.stops) }
    private lazy var show = ShellButton(.flat) { [weak self] in self?.shown.map { self?.open($0.computer.id) } }
    private lazy var answers = StandingControls(across: [
        NSView(), ShellButton(.compact, "Cancel") { [weak self] in self?.confirming = nil }, confirm,
    ], spacing: 6)
    private lazy var confirm = ShellButton(.danger) { [weak self] in
        guard let self, let asked = confirming else { return }
        confirming = nil
        if asked.holds(in: store) { asked.send(in: store) }
    }
    private let open: @MainActor (UInt64) -> Void
    private var store: RavineStore { model.fleet.local }

    init(_ model: ShellModel, open: @escaping @MainActor (UInt64) -> Void) {
        self.open = open
        super.init(model)
        head.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let controls = StandingControls(across: [busy, run, stop, show], spacing: 2)
        NSStackView(down: [NSStackView(across: [head, NSView(), controls], spacing: 8), says, answers], spacing: 4).pinShell(in: self)
    }

    override func refresh() {
        guard let shown else { return }
        let computer = shown.computer, asked = confirming.flatMap { $0.holds(in: store) ? $0 : nil }
        let isBusy = store.computerIsHeld(computer.id), acts = !isBusy && asked == nil && store.connectionState.isLive
        head.pieces = [
            .aperture(ShellAperture.model(computer, waiting: shown.held + shown.links, in: store)),
            .text(computer.name, .ravine(.body, weight: .medium), .shell(.ink), limit: 130, cut: .byTruncatingMiddle),
        ] + OverviewLaneAlerts(summary: computer, held: shown.held, links: shown.links).alerts.map { alert in
            alert.tone == .amber
                ? .tag(alert.text, .shell(.amber), wash: .shell(.amberWash)) : .tag(alert.text, .shell(.carmine), wash: .shell(.carmineWash))
        }
        busy.isHidden = !isBusy
        busy.toolTip = store.projection?.computer(computer.id).map(store.computerBusyTitle)
        for (button, action, symbol) in [(run, computer.runs, computer.state == .running ? "pause" : "play"), (stop, computer.stops, "stop")] {
            button.isHidden = !acts || action == nil
            if let action { button.show(symbol: symbol, words: "\(action.kind.title) \(computer.name)") }
        }
        show.show(symbol: "macwindow", words: "Open in window")
        answers.isHidden = asked == nil
        asked.map { confirm.say($0.kind.title) }
        // The window, which shows these too, may be closed.
        let problem = store.lastProblem(.computer(computer.id))
        says.say(asked?.kind.consequence ?? problem ?? (computer.pauseCause == nil ? nil : computer.stateWord))
        says.textColor = .shell(asked == nil && problem == nil ? .ink2 : .crimsonText)
    }

    private func act(_ which: KeyPath<FleetComputerSummary, UserAction?>) {
        guard let computer = shown?.computer, let action = computer[keyPath: which] else { return }
        let history = store.projection?.history
        guard action.kind.isDestructive else { return _ = store.submit(action, history: history) }
        confirming = DestructiveConfirmation(kind: action.kind, computer: computer.id, history: history)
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
