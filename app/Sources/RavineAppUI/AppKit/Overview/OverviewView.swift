import AppKit
import RavineAppCore
import RavineClient

/// The first screen: every computer on one axis of time, each with its card, and History under them. What
/// is picked in History is a crosshair on the timeline. The switch gives History the whole screen.
final class OverviewView: FollowingPane {
    let canvas = TimelineCanvas(), axis = TimelineAxisView()
    let history: HistoryPane
    let modes: OpticalSegments<OverviewMode>
    let divider = OverviewDivider()
    let newComputer = OpticalButton("New computer", symbol: "plus", style: .primary, id: RavineAccessibilityID.overviewNewComputer)
    /// What the timeline says of the checkpoints picked with Shift.
    let note = OpticalLabel("", .ink2, size: Plex.Size.small)
    var cards: [OverviewCard] { column.arrangedSubviews.compactMap { $0 as? OverviewCard } }

    private let bridge: PresenterBridge
    private let windowState: WindowState
    private let shell: ShellState
    private let host: HostID
    private let defaults: UserDefaults
    private let welcome = Pane(background: .e1), lanes = Pane(), column = Stack.column(spacing: 0)
    private lazy var scroll = OpticalScroll(over: lanes)
    private lazy var notePlate = Pane(note, on: .popover, x: 10, y: 6)
    private let rules = [OpticalDivider(), OpticalDivider(vertical: true)]
    private let restores = OverviewRestoreArcCache()
    private var model = OverviewWorkbenchModel(lanes: [], range: .fit(earliestNs: nil, latestNs: nil, nowNs: 0))
    /// The history the lanes were drawn in: their numbers name other computers in the next.
    private var drawnIn: String?
    private var nowNs = GrainBenchClock.nowNs() { didSet { needsUpdateConstraints = true } }
    private var clock: Task<Void, Never>?
    private var anchor = HistoryPick<TimelineNodeKey>()
    /// The checkpoint the arrow keys stopped at last.
    private var stop = HistoryPick<OverviewCheckpointStep.Stop>()
    private var drag: (from: Double, height: Double)?

    convenience init(_ model: ShellModel, defaults: UserDefaults = .standard) {
        self.init(bridge: model.bridge, window: model.window, shell: model.shell, host: model.host, defaults: defaults)
    }

    convenience init(model: ShellModel, defaults: UserDefaults = .standard) {
        self.init(model, defaults: defaults)
    }

    init(
        bridge: PresenterBridge,
        window windowState: WindowState,
        shell: ShellState,
        host: HostID? = nil,
        defaults: UserDefaults = .standard
    ) {
        let resolvedHost = host ?? windowState.host
        self.bridge = bridge
        self.windowState = windowState
        self.shell = shell
        self.host = resolvedHost
        self.defaults = defaults
        history = HistoryPane(bridge: bridge, window: windowState, shell: shell, host: resolvedHost)
        modes = OpticalSegments(
            OverviewMode.allCases, active: windowState.overviewMode, label: "Overview shows", id: RavineAccessibilityID.overviewMode, compact: true,
            title: \.title) { [windowState] in windowState.overviewMode = $0 }
        super.init(background: .e1)
        frame.size = NSSize(width: 1260, height: 720)
        [column, rules[1], canvas].forEach(lanes.addSubview)
        let none = OpticalLabel("No computers yet", size: 17, weight: .semibold)
        let start = Stack.column([BrandMarkView(side: 44, isEmpty: true), none, newComputer], spacing: 14, fills: false)
        start.alignment = .centerX
        welcome.center(start)
        [axis, rules[0], scroll, notePlate, divider, history, modes, welcome].forEach(addSubview)

        newComputer.onPress = { [shell] in shell.open(.newComputer) }
        canvas.onHoverLane = { [weak self] in self?.light($0) }
        canvas.onOpenComputer = { [weak self] id in
            guard let self, isDrawnNow else { return }
            windowState.openComputer(id, in: bridge.projection)
            try? windowState.syncView(to: bridge, host: resolvedHost)
        }
        canvas.onPickCheckpoint = { [weak self] in self?.pick($0, $1.id, joins: $2) }
        canvas.onSweepReceipt = { [weak self] computer, span in self?.sweep(computer, span) }
        canvas.onClear = { [weak self] in _ = self?.letGo() }
        history.isFolded = defaults.bool(forKey: Saved.isFolded)
        history.onFold = { [weak self] in self?.fold() }
        history.onSelect = { [weak self] in
            if self?.history.selected != nil { self?.stop.set(nil, in: nil) }
            self?.showCrosshair()
        }
        divider.onFold = { [weak self] in self?.fold() }
        divider.onDrag = { [weak self] in self?.dragged($0) }
        divider.onDrop = { [weak self] in self?.dropped() }
    }

    isolated deinit { clock?.cancel() }

    override func follow() -> [Task<Void, Never>] {
        followRecords(
            bridge: { [bridge] in bridge },
            window: { [windowState] in windowState },
            host: { [host] in host },
            isShown: { [weak self] in self?.window?.occlusionState.contains(.visible) == true })
    }

    // MARK: What it shows

    override func update() {
        let current = bridge.projection?.history
        drawnIn = current
        model = .build(bridge: bridge, window: windowState, nowNs: nowNs, host: host, restoreArcCache: restores)
        welcome.isHidden = !model.lanes.isEmpty
        for view in [axis, scroll, divider, history, modes] + rules { view.isHidden = model.lanes.isEmpty }
        modes.active = windowState.overviewMode
        axis.apply(
            model.range,
            recorderBehind: bridge.connectionState(on: host).isLive
                && (bridge.host(host)?.summary ?? bridge.fleetSummary).recorderState == .behind)
        canvas.apply(model, bridge: bridge, on: host)
        canvas.anchor = anchor.value(in: current)
        column.sync(model.lanes, make: { [bridge, windowState, shell, host] _ in
            OverviewCard(bridge: bridge, window: windowState, shell: shell, host: host)
        }, update: { card, lane in card.lane = lane })
        for (index, card) in cards.enumerated() { card.onHover = { [weak self] in self?.light($0 ? index : nil) } }
        showCrosshair()
        needsLayout = true
    }

    private var isDrawnNow: Bool { bridge.projection?.history == drawnIn }

    private func light(_ lane: Int?) {
        canvas.litLane = lane
        for (index, card) in cards.enumerated() { card.isLit = index == lane }
    }

    /// The moment picked in History, or the checkpoint the arrows stopped at, on the axis and every lane.
    private func showCrosshair() {
        let current = bridge.projection?.history, stop = stop.value(in: current)
        let cross = history.selectedEntry.flatMap { Self.crosshair(at: $0, in: current) } ?? stop.map { TimelineCrosshair(timeNs: $0.ns, computer: $0.computer) }
        let isNew = cross?.computer != canvas.crosshair?.computer
        canvas.crosshair = cross
        axis.crosshair = cross
        if isNew, let card = cards.first(where: { $0.lane?.computerId != nil && $0.lane?.computerId == cross?.computer }) {
            card.scrollToVisible(card.bounds)
        }
    }

    /// The moment of `entry`, on the lane of its computer when it is of `history`: in an earlier one the
    /// number of the computer was another's.
    static func crosshair(at entry: HistoryEntry, in history: String?) -> TimelineCrosshair? {
        let computer = HistoryRowOpen.matchesHistory(entry, current: history) ? entry.computer : nil
        return entry.time.map { TimelineCrosshair(timeNs: TimelineTime.ns($0), computer: computer) }
    }

    // MARK: Places

    private enum Saved {
        static let height = "ravine.overview.historyHeight", isAuto = "ravine.overview.historyAuto", isFolded = "ravine.overview.historyCollapsed"
    }

    /// How high the rows of History stand: as they were dragged, or what the lanes leave them.
    private var rowsHeight: Double {
        if let drag { return drag.height }
        guard defaults.object(forKey: Saved.isAuto) as? Bool == false else {
            return OverviewSplit.autoHeight(laneCount: model.lanes.count, total: bounds.height)
        }
        return OverviewSplit.height(defaults.double(forKey: Saved.height), total: bounds.height)
    }

    /// A dock lies over the trailing edge: everything stays beside it.
    override func layout() {
        super.layout()
        let room = NSSize(width: bounds.width - safeAreaInsets.right, height: bounds.height), bar = OverviewSplit.barHeight
        let isWhole = windowState.overviewMode == .history && !model.lanes.isEmpty
        let rail = bounds.width < Metrics.narrowBreakpoint ? TimelineLayout.narrowRail : TimelineLayout.wideRail
        let foot = isWhole ? room.height : bar + (history.isFolded ? 0 : rowsHeight)
        let top = isWhole ? 0 : max(0, room.height - foot - OverviewSplit.dividerHeight)

        welcome.frame = NSRect(origin: .zero, size: room)
        modes.frame = NSRect(x: 8, y: (bar - 26) / 2, width: rail - 16, height: 26)
        history.isWhole = isWhole
        history.switchWidth = rail
        history.frame = NSRect(x: 0, y: room.height - foot, width: room.width, height: foot)
        divider.isFolded = history.isFolded
        divider.frame = NSRect(x: 0, y: top, width: room.width, height: OverviewSplit.dividerHeight)

        rules[0].frame = NSRect(x: 0, y: bar - 1, width: room.width, height: 1 / pixelScale)
        let height = CGFloat(model.lanes.count) * TimelineLayout.laneHeight
        scroll.frame = NSRect(x: 0, y: bar, width: room.width, height: max(0, top - bar))
        lanes.setFrameSize(NSSize(width: room.width, height: height))
        column.frame = NSRect(x: 0, y: 0, width: rail, height: height)
        canvas.frame = NSRect(x: rail, y: 0, width: room.width - rail, height: height)
        axis.frame = NSRect(x: rail, y: 0, width: room.width - rail, height: bar)
        rules[1].frame = NSRect(x: rail, y: 0, width: 1 / pixelScale, height: height)
        let size = notePlate.fittingSize
        notePlate.isHidden = note.text.isEmpty || isWhole || model.lanes.isEmpty
        notePlate.frame = NSRect(x: room.width - size.width - 14, y: top - size.height - 10, width: size.width, height: size.height)
    }

    private func fold(_ isFolded: Bool? = nil) {
        history.isFolded = isFolded ?? !history.isFolded
        defaults.set(history.isFolded, forKey: Saved.isFolded)
        needsLayout = true
    }

    /// The divider was dragged `up` points from where it was taken: far enough, it unfolds History.
    private func dragged(_ up: CGFloat) {
        if history.isFolded {
            guard up > OverviewSplit.unfoldDistance else { return }
            fold(false)
            drag = (OverviewSplit.minHeight, 0)
        }
        let from = drag?.from ?? rowsHeight
        drag = (from, OverviewSplit.height(from + up, total: bounds.height))
        needsLayout = true
    }

    private func dropped() {
        guard let drag else { return }
        defaults.set(drag.height, forKey: Saved.height)
        defaults.set(false, forKey: Saved.isAuto)
        self.drag = nil
    }

    // MARK: Checkpoints

    /// Opens the receipt that ends at a checkpoint, or with Shift the one between it and the checkpoint
    /// picked with Shift before it.
    private func pick(_ computer: UInt64, _ checkpoint: UInt64, joins: Bool) {
        guard isDrawnNow else { return }
        let history = drawnIn, key = TimelineNodeKey(lane: computer, checkpoint: checkpoint)
        let first = anchor.value(in: history)
        anchor.set(joins && first == nil ? key : nil, in: history)
        canvas.anchor = anchor.value(in: history)
        note.text = ""
        if !joins {
            if windowState.openReceipt(computer: computer, span: ReceiptSpan(endingAt: checkpoint), in: bridge.projection) {
                try? windowState.syncView(to: bridge, host: host)
            }
        } else if let first, let span = model.causalSpan(between: first, and: key) {
            if windowState.openReceipt(computer: span.computer, span: span.span, in: bridge.projection) {
                try? windowState.syncView(to: bridge, host: host)
            }
        } else if let first {
            note.text = "#\(min(first.checkpoint, checkpoint)) is not on the way to #\(max(first.checkpoint, checkpoint))"
        } else {
            note.text = "#\(checkpoint) picked"
        }
        needsLayout = true
    }

    /// Opens the receipt swept out by dragging across two causally related checkpoints on the timeline.
    private func sweep(_ computer: UInt64, _ span: ReceiptSpan) {
        guard isDrawnNow else { return }
        anchor.set(nil, in: nil)
        canvas.anchor = nil
        note.text = ""
        if windowState.openReceipt(computer: computer, span: span, in: bridge.projection) {
            try? windowState.syncView(to: bridge, host: host)
        }
        needsLayout = true
    }

    /// Goes to the checkpoint before or after the last one, by time, and to its entry in History.
    private func step(_ delta: Int) {
        let current = bridge.projection?.history
        let stops = (bridge.host(host)?.summary ?? bridge.fleetSummary).computers.flatMap { computer in
            ((try? bridge.kept(.checkpoints(computer: computer.id), on: host).value) ?? []).map {
                OverviewCheckpointStep.Stop(computer: computer.id, checkpoint: $0.id, ns: $0.createdAtNs)
            }
        }
        guard let next = OverviewCheckpointStep.next(from: stop.value(in: current), delta: delta, in: stops) else { return }
        history.select(OverviewCheckpointStep.entry(for: next, in: history.visibleEntries, current: current)?.id)
        stop.set(next, in: current)
        showCrosshair()
    }

    /// Lets go of what is open or picked here, the last thing first. Whether there was one.
    @discardableResult
    private func letGo() -> Bool {
        if canvas.cancelSweepDrag() { return true }
        if cards.contains(where: { $0.aperture.closePreview() }) { return true }
        if history.asking != nil {
            history.ask(nil)
            return true
        }
        let current = bridge.projection?.history
        guard history.selected != nil || stop.value(in: current) != nil || canvas.anchor != nil || !note.text.isEmpty else { return false }
        history.select(nil)
        stop.set(nil, in: nil)
        anchor.set(nil, in: nil)
        canvas.anchor = nil
        note.text = ""
        showCrosshair()
        needsLayout = true
        return true
    }

    // MARK: Keys and time

    override var acceptsFirstResponder: Bool { true }

    /// Whether the keys are for what is here, and not for what floats over it.
    private var hasKeys: Bool { !model.lanes.isEmpty && shell.overlay == .none && shell.pendingConfirmation == nil }

    override func takeEscape() -> Bool { hasKeys && letGo() }
    override func keyDown(with event: NSEvent) { if !take(event) { super.keyDown(with: event) } }

    /// The window asks here for a key while nothing in it has the keyboard, and for every Command key.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard window?.isCovered != true else { return false }
        let isLeft = window?.firstResponder === window
        return Key.isEscape(event) ? isLeft && takeEscape() : (isLeft || event.held.contains(.command)) && take(event)
    }

    /// Up and Down, or J and K, go through History, and Left and Right, or H and L, through the checkpoints.
    /// Return opens what is picked, and Command-Return answers the question asked.
    private func take(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, hasKeys else { return false }
        let isReturn = Key.returns.contains(event.keyCode)
        guard event.isPlain else { return event.held == .command && isReturn && !event.isARepeat && history.answer() }
        switch (event.keyCode, event.charactersIgnoringModifiers?.lowercased()) {
        case (Key.down, _), (_, "j"): history.move(by: 1)
        case (Key.up, _), (_, "k"): history.move(by: -1)
        case (Key.right, _), (_, "l"): step(1)
        case (Key.left, _), (_, "h"): step(-1)
        case _ where isReturn: if !event.isARepeat { history.openSelected() }
        default: return false
        }
        return true
    }

    /// Now moves every few seconds, while the window is seen.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        clock?.cancel()
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(tick), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        nowNs = GrainBenchClock.nowNs()
        clock = Task { [weak self] in while (try? await Task.sleep(for: .seconds(15))) != nil { self?.tick() } }
    }

    @objc private func tick() { if window?.occlusionState.contains(.visible) == true { nowNs = GrainBenchClock.nowNs() } }
}

// MARK: - Card

/// A computer beside its lane: its aperture, its name, what it needs, and a menu of what can be done.
final class OverviewCard: Pane {
    /// An alert beside a name, or a state its aperture cannot tell in full.
    struct Mark: Identifiable, Equatable {
        let text: String
        let tone: OpticalBadge.Tone
        var id: String { text }
    }

    var lane: OverviewWorkbenchModel.Lane? { didSet { if lane != oldValue { needsUpdateConstraints = true } } }
    var onHover: ((Bool) -> Void)?
    var isLit = false { didSet { background = isLit ? .e2 : .e1 } }

    let aperture = ApertureView(side: DesignGeometry.Aperture.overviewLaneSize, opensPreview: true)
    /// The card itself, which opens the computer.
    let face = Pressable(label: "", id: nil)
    let more = OpticalButton(symbol: "ellipsis", style: .subtle, compact: true, label: "Actions")
    let forkName = OpticalField("Fork name", id: RavineAccessibilityID.overviewForkName, label: "New computer name", compact: true)
    private(set) var marks: [Mark] = []
    /// What the menu offers, each action with the history the card was drawn in.
    private(set) var offers: [MenuSurface.Item] = []

    private let bridge: PresenterBridge
    private let windowState: WindowState
    private let shell: ShellState
    private let host: HostID
    private let name = OpticalLabel(weight: .semibold), detail = OpticalLabel("", .ink3, size: Plex.Size.caption)
    private let badges = Stack.row(spacing: 4), spinner = Spinner(size: 14, .ink3)
    private let forkFrom = OpticalLabel("", .ink3, size: Plex.Size.caption)
    private lazy var words = Stack.column([name, detail, badges], spacing: 3, fills: false)
    private lazy var forkForm = Stack.column([forkName, forkFrom], spacing: 2)
    /// The checkpoint a fork is being named from.
    private var fork = HistoryPick<UInt64>() { didSet { needsUpdateConstraints = true } }
    /// The history the card was drawn in, in which its numbers name what it shows.
    private var drawnIn: String?
    private var isDrawnNow: Bool { bridge.projection?.history == drawnIn }

    init(bridge: PresenterBridge, window windowState: WindowState, shell: ShellState, host: HostID? = nil) {
        self.bridge = bridge
        self.windowState = windowState
        self.shell = shell
        self.host = host ?? windowState.host
        super.init(background: .e1)
        fix(height: TimelineLayout.laneHeight)
        let line = OpticalDivider()
        pin(face)
        for view in [words, forkForm, aperture, spinner, more, line] {
            view.translatesAutoresizingMaskIntoConstraints = false
            (view === words ? face : self).addSubview(view)
        }
        for form in [words, forkForm] {
            form.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 54).isActive = true
            form.trailingAnchor.constraint(equalTo: more.leadingAnchor, constant: -4).isActive = true
            form.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            aperture.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 26), aperture.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: aperture.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            more.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), more.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        followPointer()
        aperture.onJumpToLine = { [weak self] in self?.show(.jump($0)) }
        aperture.onFilterKind = { [weak self] in self?.show(.filter($0)) }
        forkName.onEscape = { [weak self] in
            self?.fork.set(nil, in: nil)
            return true
        }
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isLit = false
    }

    /// Opens the record of the computer, live, at a line or on one kind of line.
    private func show(_ action: PendingRecordAction) {
        guard let id = lane?.computerId, isDrawnNow else { return }
        shell.requestRecordNavigation(computer: id, action: action)
        windowState.openComputer(id, in: bridge.projection)
        windowState.selectLens(.record, computer: id, in: bridge.projection)
        try? windowState.syncView(to: bridge, host: host)
    }

    override func update() {
        drawnIn = bridge.projection?.history
        guard let lane else { return }
        let row = lane.computerId.flatMap { id in bridge.projection?.computer(id) }, history = drawnIn
        name.text = lane.name
        name.paint = lane.isGhost ? .ink2 : lane.state == .stopped ? .ink3 : .ink
        spinner.isHidden = row != nil
        aperture.isHidden = row == nil
        more.setShown(row != nil)
        // The image of a new computer is downloaded and unpacked first.
        let base = lane.state == .settingUp && lane.parentComputerId == nil ? bridge.fleet.baseImageStatus?.compactSubtitle : nil
        detail.text = base ?? lane.ghostSubtitle ?? (lane.state == .settingUp ? DesignCopy.StateWord.settingUp : "")
        detail.isHidden = detail.text.isEmpty
        marks = row.map { readMarks(of: $0, lane) } ?? []
        badges.sync(marks, make: { OpticalBadge($0.text, $0.tone, face: .sans, dot: $0.tone != .neutral) }, update: { $0.tone = $1.tone })
        badges.givesUpItsLast()
        badges.isHidden = marks.isEmpty || !detail.isHidden

        let state = detail.isHidden ? lane.state.workbenchWord(lane.pauseCause) : detail.text
        face.setAccessibilityLabel(([lane.name, state] + marks.map(\.text)).joined(separator: ", "))
        face.setAccessibilityHelp(row == nil ? nil : "Opens the computer live")
        face.onPress = { [weak self] in
            guard let self, let row, isDrawnNow else { return }
            windowState.openComputer(row.id, in: bridge.projection)
            try? windowState.syncView(to: bridge, host: host)
        }
        offers = row.map { actions(on: $0, history) } ?? []
        more.setAccessibilityLabel("Actions for \(lane.name)")
        more.onPress = { [weak self] in
            if let self { MenuSurface.open(offers, from: more, label: lane.name) }
        }
        ask(forkOf: row, history)
    }

    private func readMarks(of row: ComputerRow, _ lane: OverviewWorkbenchModel.Lane) -> [Mark] {
        let summary = (bridge.host(host)?.summary ?? bridge.fleetSummary).computers.first { $0.id == row.id }
        let meta = try? bridge.feedMeta(computer: row.id, on: host)
        if let summary {
            aperture.apply(
                ShellAperture.model(
                    summary,
                    waiting: lane.heldRequestCount + lane.waitingLinkCount,
                    in: bridge,
                    on: host),
                pulseToken: Int(meta?.pulses ?? 0),
                pulseStratum: meta?.pulseStratum,
                denialToken: Int(meta?.denials ?? 0))
        }
        let alerts = OverviewLaneAlerts(summary: summary, held: lane.heldRequestCount, links: lane.waitingLinkCount).alerts
        let shown = alerts.map { Mark(text: $0.text, tone: $0.tone) }
        // What is wrong with the record or what a program is refused comes first: the last ones give way.
        let state: [Mark] = if bridge.computerIsHeld(row.id) {
            [Mark(text: bridge.computerBusyTitle(row), tone: .neutral)]
        } else if row.state == .notObserved || row.pauseCause != nil {
            [Mark(text: row.stateWordBesideMark, tone: .attention)]
        } else {
            []
        }
        return shown.filter { $0.text == "damaged" } + state + shown.filter { $0.text != "damaged" }
    }

    // MARK: What can be done

    @discardableResult
    private func submit(_ action: UserAction, history: String?) -> Submission {
        if action.namesByNumber, let history, history != bridge.projection?.history {
            action.discard()
            windowState.pushToast(.warning, UserText.otherHistory)
            return .notStarted(.otherHistory)
        }
        guard bridge.connectionState(on: host).isLive, bridge.projection != nil else {
            action.discard()
            windowState.pushToast(.warning, UserText.notConnectedForAction)
            return .notStarted(.notConnected)
        }
        do {
            let result = try bridge.act(action, on: host, history: history)
            if case .notStarted(.otherHistory) = result {
                windowState.pushToast(.warning, UserText.otherHistory)
            } else if case .notStarted(.notConnected) = result {
                windowState.pushToast(.warning, UserText.notConnectedForAction)
            }
            return result
        } catch {
            windowState.pushToast(.error, host.placed(error.userMessage))
            return .notStarted(.notConnected)
        }
    }

    private func actions(on row: ComputerRow, _ history: String?) -> [MenuSurface.Item] {
        let id = row.id, isLive = bridge.connectionState(on: host).isLive, isFree = isLive && !bridge.computerIsHeld(id)
        func act(_ symbol: String, _ action: UserAction) -> MenuSurface.Item {
            .init(id: action.kind.rawValue, title: action.kind.title, symbol: symbol, isEnabled: isFree) { [weak self] in
                self?.submit(action, history: history)
            }
        }
        let held = (bridge.projection?.askLines ?? []).filter { $0.computer == id && $0.status == .held }
        var items = held.prefix(3).flatMap { answers(to: $0, revision: row.askRevision, isLive: isLive, history) }
        if !items.isEmpty { items = [.heading("Waiting for you")] + items + [.divider("asks")] }
        if let line = bridge.verifyFailure(of: id, on: host)?.seq {
            items.append(.init(id: "damage", title: "Show the damaged line", symbol: "exclamationmark.triangle", tone: .danger) { [weak self] in
                self?.show(.jump(line))
            })
        }
        switch row.state {
        case .stopped: items.append(act("play", .start(computer: id)))
        case .running: items.append(act("pause", .pause(computer: id)))
        case .paused: items.append(act("play", .resume(computer: id)))
        default: break
        }
        if row.state.canStop {
            items.append(.init(id: "stop", title: "Stop…", symbol: "stop", isEnabled: isFree) { [shell] in
                shell.askConfirmation(DestructiveConfirmation(kind: .stop, computer: id, history: history))
            })
        }
        let last = (try? bridge.kept(.checkpoints(computer: id), on: host).value)?.max { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
        items.append(.init(
            id: "fork", title: last.map { "Fork from #\($0.id)…" } ?? "Fork…", symbol: "arrow.triangle.branch", isEnabled: isLive && last != nil
        ) { [weak self] in
            self?.fork.set(last?.id, in: history)
            self?.updateConstraintsForSubtreeIfNeeded()
            // One offered in another history asks for no name.
            if self?.forkForm.isHidden == false { self?.forkName.focus() }
        })
        return items
    }

    /// The answers for one request alone. One too long to read here is allowed only where it is read whole.
    private func answers(to ask: AskLineRow, revision: UInt64, isLive: Bool, _ history: String?) -> [MenuSurface.Item] {
        let whole = AskAnswers.whole(ask, from: ask.isServiceCall ? "127.0.0.1:\(ask.service)" : ask.destination)
        let isFree = isLive && bridge.actions[.askLine(computer: ask.computer, line: ask.line)] == nil
        let actions: [AskAction] = whole.count <= 80 ? [.deny, .allowOnce] : [.deny]
        return actions.map { action in
            let answer = UserAction.answerAsk(
                computer: ask.computer, fingerprint: ask.fingerprint, line: ask.line, action: action, revision: revision)
            return MenuSurface.Item(id: "ask.\(ask.line).\(action.rawValue)", title: action.title, detail: whole, isEnabled: isFree) { [weak self] in
                self?.submit(answer, history: history)
            }
        }
    }

    /// The field that names a fork, in the place of the words, until it is sent or let go.
    private func ask(forkOf row: ComputerRow?, _ history: String?) {
        let from = fork.value(in: history)
        words.isHidden = from != nil
        forkForm.setShown(from != nil)
        guard let row, let from else {
            forkName.text = ""
            return forkName.onSubmit = nil
        }
        forkFrom.text = "Starts \(row.networkMode == .closed ? "closed" : "limited"), from #\(from)"
        forkName.onSubmit = { [weak self] in
            guard let self, case let name = forkName.text.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return }
            if case .started = submit(.fork(computer: row.id, checkpoint: from, name: name), history: history) {
                fork.set(nil, in: nil)
            }
        }
    }
}

// MARK: - Divider

/// The line between the timeline and History: dragged it makes room for either, pressed twice it folds
/// History away.
final class OverviewDivider: Pane {
    /// How far up it was dragged from where it was taken.
    var onDrag: ((CGFloat) -> Void)?
    var onDrop: (() -> Void)?
    var onFold: (() -> Void)?
    var isFolded = false { didSet { setAccessibilityValue(isFolded ? "Hidden" : "Shown") } }

    private let line = OpticalDivider(.line2)
    private var from: CGFloat = 0

    init() {
        super.init(background: .e1)
        frame.size = NSSize(width: 960, height: OverviewSplit.dividerHeight)
        pin(line, y: 3)
        followPointer()
        toolTip = "Drag to resize · double-click to fold"
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("History divider")
    }

    override func mouseEntered(with event: NSEvent) { line.background = .ink3 }
    override func mouseExited(with event: NSEvent) { line.background = .line2 }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        line.background = .line2
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        from = event.locationInWindow.y
        if event.clickCount == 2 { onFold?() }
    }
    override func mouseDragged(with event: NSEvent) { onDrag?(event.locationInWindow.y - from) }
    override func mouseUp(with event: NSEvent) { onDrop?() }

    override func accessibilityPerformPress() -> Bool {
        onFold?()
        return true
    }
}
