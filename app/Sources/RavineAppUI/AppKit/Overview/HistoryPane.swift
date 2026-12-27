import AppKit
import RavineAppCore
import RavineClient

/// Every checkpoint, fork, restore and change of a computer or its boundary, the newest first, with what
/// narrows them and a way to undo each one that can be undone.
final class HistoryPane: Pane, NSTableViewDataSource, NSTableViewDelegate {
    enum Row: Equatable {
        case entry(HistoryEntry)
        /// The heading over what the record holds of earlier histories of the engine.
        case earlier

        var id: String { if case .entry(let entry) = self { entry.id } else { "earlier" } }
    }

    /// Another entry is picked, or none.
    var onSelect: (() -> Void)?
    var onFold: (() -> Void)?
    /// Shows the bar alone.
    var isFolded = false { didSet { if isFolded != oldValue { fold() } } }
    /// Whether it has the whole of Overview, whose switch then stands at the start of its bar.
    var isWhole = false { didSet { if isWhole != oldValue { fold() } } }
    var switchWidth: CGFloat = 0 { didSet { if switchWidth != oldValue { fold() } } }

    let table = HistoryTable()
    let search = OpticalField("Filter by kind, computer or text", id: RavineAccessibilityID.overviewHistorySearch, compact: true, symbol: "magnifyingglass").leavingOnEscape()
    let filter = OpticalButton("Filter", symbol: "line.3.horizontal.decrease", style: .subtle, compact: true, id: RavineAccessibilityID.overviewHistoryFilter)
    let pills = Stack.row(spacing: 4)
    let partial = OpticalBadge("May be incomplete", .attention, face: .sans)
    let damaged = OpticalBadge("Record damaged", .alert, face: .sans, dot: true)
    private(set) var rows: [Row] = []
    private(set) var selected: HistoryEntry.ID?
    /// The entry whose row asks whether to restore its checkpoint, and the restore sent from there.
    private(set) var asking: HistoryEntry.ID? { didSet { if asking != oldValue { sent = nil } } }
    private(set) var sent: Submission?
    private(set) var empty: (state: HistoryEmptyState, view: EmptyStateView)?
    /// Where the list reads the time.
    var now: () -> ContinuousClock.Instant = { .now }

    private static let pageStep: UInt32 = 500
    private static let maxLoadedCount: UInt32 = 50_000

    private let bridge: PresenterBridge
    private let windowState: WindowState
    private let shell: ShellState
    private let host: HostID
    private let bar = Pane()
    private lazy var scroll = OpticalScroll(over: table)
    private let folds = [("chevron.down", "Fold History"), ("chevron.right", "Show History")].map { symbol, label in
        OpticalButton(symbol: symbol, style: .subtle, compact: true, id: RavineAccessibilityID.overviewHistoryFold, label: label)
    }
    private let title = OpticalLabel("History", weight: .semibold).holding()
    private let count = OpticalLabel("", .ink3, face: .mono, size: 12).holding()
    private let summary = OpticalLabel("", .ink3, size: Plex.Size.small)
    private let line = Stack.row(), rule = OpticalDivider()
    private lazy var start = line.leadingAnchor.constraint(equalTo: bar.leadingAnchor)
    private var next: [Row] = []
    private var loadedCount: UInt32 = HistoryPane.pageStep
    private var lastHistory: String?
    private var page = PresenterHistoryPage(rows: [], hasMore: false, isPartial: false, computerNames: [:])
    private(set) var visibleEntries: [HistoryEntry] = []
    /// Since when the rows in view stand where they are.
    private var standing = RowStanding(now: .now - RowStanding.wait)
    private var isSyncing = false, isLiveScrolling = false
    /// The entry whose row has room for its question.
    private var roomy: HistoryEntry.ID?

    convenience init(_ model: ShellModel) {
        self.init(bridge: model.bridge, window: model.window, shell: model.shell, host: model.host)
    }

    init(bridge: PresenterBridge, window windowState: WindowState, shell: ShellState, host: HostID? = nil) {
        self.bridge = bridge
        self.windowState = windowState
        self.shell = shell
        self.host = host ?? windowState.host
        super.init(background: .e1)
        frame.size = NSSize(width: 960, height: 320)
        (folds + [title, count, damaged, partial, summary, Stack.gap(), pills, filter, search]).forEach(line.addArrangedSubview)
        line.distribution = .fill
        line.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(line)
        bar.addSubview(rule)
        let wide = search.widthAnchor.constraint(equalToConstant: 220)
        // Without room for all of the bar the field narrows first, then pills go, then words are cut.
        wide.priority = .init(50)
        NSLayoutConstraint.activate([
            start, line.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            line.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            wide, search.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        partial.toolTip = "History may be missing some entries"

        let column = NSTableColumn(identifier: .init("entry"))
        table.addTableColumn(column)
        table.style = .plain
        table.headerView = nil
        table.rowSizeStyle = .custom
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.allowsTypeSelect = false
        table.backgroundColor = Paint.e1.color
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.setAccessibilityLabel("History")
        table.setAccessibilityIdentifier(RavineAccessibilityID.overviewHistory)
        addSubview(scroll)
        addSubview(bar)

        for button in folds { button.onPress = { [weak self] in self?.onFold?() } }
        filter.onPress = { [weak self] in
            guard let self else { return }
            MenuSurface.open(filters(), from: filter, label: "Filter History")
        }
        search.onChange = { [windowState] in windowState.historySearch = $0 }
        search.onSubmit = { [weak self] in self?.openSelected() }
        search.onArrow = { [weak self] in self?.move(by: $0) }
        search.onDeleteWhenEmpty = { [weak self] in
            if let self, let last = chips.last { remove(last) }
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipScrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        for (name, change) in [
            (NSScrollView.willStartLiveScrollNotification, #selector(liveScrollStarted)), (NSScrollView.didEndLiveScrollNotification, #selector(liveScrollEnded)),
        ] { NotificationCenter.default.addObserver(self, selector: change, name: name, object: scroll) }
        fold()
    }

    // MARK: What it shows

    /// The filters in force, as their pills show them.
    private var chips: [HistoryFilterChip] {
        HistoryDisplayKind.allCases.filter(windowState.historyDisplayKinds.contains).map(HistoryFilterChip.kind)
            + windowState.historyComputers.sorted().map(HistoryFilterChip.computer)
    }

    fileprivate func computerName(_ id: UInt64) -> String {
        bridge.historyName(id, computerNames: page.computerNames, on: host)
    }

    override func update() {
        let currentHistory = bridge.projection?.history
        if lastHistory != currentHistory {
            lastHistory = currentHistory
            loadedCount = Self.pageStep
        }
        let fetched = (try? bridge.historyRows(first: 0, count: loadedCount, on: host))
            ?? PresenterHistoryPage(rows: [], hasMore: false, isPartial: false, computerNames: [:])
        page = fetched

        let allUnfiltered = HistoryQueryFilter.entries(from: fetched, in: currentHistory)
        let all = windowState.historyFilter.map { id in allUnfiltered.filter { $0.computer == id } } ?? allUnfiltered
        visibleEntries = all

        let displayKinds = windowState.historyDisplayKinds
        let computers = windowState.historyComputers
        let query = windowState.historySearch
        let chips = chips
        let nameOf: (UInt64) -> String = { [bridge, host] id in
            bridge.historyName(id, computerNames: fetched.computerNames, on: host)
        }
        var shown = HistoryQueryFilter.filter(
            entries: all, displayKinds: displayKinds, computers: computers, query: query,
            computerName: nameOf)
        let isFiltered = !chips.isEmpty || windowState.historyFilter != nil || !query.allSatisfy(\.isWhitespace)

        // When filtered and older pages exist, query with narrowed computer/category sets so matches
        // past the current page boundary are not missed.
        if isFiltered, fetched.hasMore {
            let targetComputers: Set<UInt64> = if let single = windowState.historyFilter {
                computers.isEmpty ? [single] : computers.intersection([single])
            } else {
                computers
            }
            if windowState.historyFilter == nil || !targetComputers.isEmpty {
                let categories = HistoryDisplayKind.categories(for: displayKinds)
                if let narrowed = try? bridge.historyRows(
                    first: 0, count: loadedCount, computers: targetComputers, categories: categories, search: "", on: host)
                {
                    let narrowedEntries = HistoryQueryFilter.entries(from: narrowed, in: currentHistory)
                    let names = narrowed.computerNames.isEmpty ? fetched.computerNames : narrowed.computerNames
                    shown = HistoryQueryFilter.filter(
                        entries: narrowedEntries, displayKinds: displayKinds, computers: targetComputers, query: query,
                        computerName: { [bridge, host] id in bridge.historyName(id, computerNames: names, on: host) })
                }
            }
        }

        next = Self.rows(shown, in: currentHistory)
        if let selected, !all.contains(where: { $0.id == selected }) { select(nil) }
        // A restore that is done answers its question; one that failed is asked again, with why.
        if OverviewInlineRestore.isAnswered(bridge.sent(sent, on: host)) || !all.contains(where: { $0.id == asking }) { asking = nil }

        count.text = shown.count == all.count ? "\(all.count)" : "\(shown.count) of \(all.count)"
        partial.isHidden = !fetched.isPartial || hidesRows
        damaged.isHidden = bridge.engineIntegrityFailure(on: host).map(\.couldNotCheck) ?? true
        summary.text = all.first.map(said) ?? ""
        search.text = query
        pills.sync(chips, make: { chip in
            let name = switch chip {
            case .kind(let kind): kind.rawValue
            case .computer(let id): nameOf(id)
            }
            return OpticalPill(name, removeLabel: "Remove \(name)") { [weak self] in self?.remove(chip) }
        }, update: { _, _ in })
        pills.givesUpItsLast()
        filter.title = chips.isEmpty ? "Filter" : "Filter · \(chips.count)"
        say(shown.isEmpty ? HistoryEmptyState(reading: isReading, filtered: isFiltered, partial: fetched.isPartial) : nil)
        needsLayout = true
    }

    /// The entries of `history` come first: the first one that is not of it opens the earlier histories.
    static func rows(_ entries: [HistoryEntry], in history: String?) -> [Row] {
        let first = entries.firstIndex { $0.source != .liveEvent && !$0.id.hasPrefix("\(history ?? ""):") }
        var rows = entries.map(Row.entry)
        if let first { rows.insert(.earlier, at: first) }
        return rows
    }

    private var isReading: Bool {
        guard bridge.connectionState(on: host).isLive else { return false }
        return (bridge.projection?.computers ?? []).contains { computer in
            guard let record = try? bridge.recordRows(PresenterRecordWindow(computer: computer.id, count: 0), on: host) else {
                return false
            }
            return !record.isRead && record.code == nil
        }
    }

    /// The newest entry in a line, for the bar of a folded History.
    private func said(_ entry: HistoryEntry) -> String {
        let time = entry.time.map { "last \(WorkbenchFormat.moment(ns: TimelineTime.ns($0)))" } ?? "recent"
        return ([time] + [entry.computer.map(computerName), entry.title].compactMap { $0 }).joined(separator: " · ")
    }

    private func say(_ state: HistoryEmptyState?) {
        guard state != empty?.state else { return }
        empty?.view.removeFromSuperview()
        empty = state.map { state in
            let clears = state == .noMatch || state == .filteredPartial
            let clear = OpticalButton("Clear filters", compact: true) { [weak self] in self?.clearFilters() }
            return (state, EmptyStateView(state.text, isReading: state == .reading, actions: clears ? [clear] : []))
        }
        guard let view = empty?.view else { return }
        view.frame = scroll.frame
        addSubview(view, positioned: .below, relativeTo: bar)
    }

    private var hidesRows: Bool { isFolded && !isWhole }

    private func fold() {
        for view in [scroll, pills, filter, search] { view.setShown(!hidesRows) }
        folds[0].setShown(!isWhole && !hidesRows)
        folds[1].setShown(hidesRows)
        title.isHidden = isWhole
        summary.isHidden = !hidesRows
        start.constant = isWhole ? switchWidth : 6
        needsUpdateConstraints = true
    }

    override func layout() {
        super.layout()
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: OverviewSplit.barHeight)
        let list = NSRect(x: 0, y: bar.frame.maxY, width: bounds.width, height: max(0, bounds.height - bar.frame.maxY))
        scroll.frame = list
        empty?.view.frame = list
        empty?.view.isHidden = scroll.isHidden
        rule.frame = NSRect(x: 0, y: bar.bounds.maxY - 1 / pixelScale, width: bounds.width, height: 1 / pixelScale)
        showRows()
        table.sizeLastColumnToFit()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsLayout = true
    }

    /// A list taken off the screen while it scrolls is never told that the scroll ended.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { liveScrollEnded() }
    }

    @objc private func clipScrolled() {
        guard page.hasMore, !hidesRows, loadedCount < Self.maxLoadedCount else { return }
        let bottom = scroll.contentView.bounds.maxY
        if table.bounds.height > 0, bottom >= table.bounds.height - 120 {
            loadedCount = min(Self.maxLoadedCount, loadedCount + Self.pageStep)
            needsUpdateConstraints = true
        }
    }

    @objc private func liveScrollStarted() { isLiveScrolling = true }

    @objc private func liveScrollEnded() {
        isLiveScrolling = false
        needsLayout = true
    }

    // MARK: Filters

    private func filters() -> [MenuSurface.Item] {
        let kinds = windowState.historyDisplayKinds, computers = windowState.historyComputers
        return [.heading("Kind")] + HistoryDisplayKind.allCases.map { kind in
            .init(id: "kind.\(kind.rawValue)", title: kind.rawValue, isChecked: kinds.contains(kind)) { [windowState] in
                windowState.historyDisplayKinds.formSymmetricDifference([kind])
            }
        } + [.heading("Computer")] + bridge.historyFilterComputers(window: windowState, page: page, on: host).map { computer in
            .init(
                id: "computer.\(computer.id)", title: computer.name, detail: computer.state == nil ? "dropped" : nil,
                isChecked: computers.contains(computer.id)
            ) { [windowState] in windowState.historyComputers.formSymmetricDifference([computer.id]) }
        }
    }

    private func remove(_ chip: HistoryFilterChip) {
        switch chip {
        case .kind(let kind): windowState.historyDisplayKinds.remove(kind)
        case .computer(let id): windowState.historyComputers.remove(id)
        }
    }

    func clearFilters() {
        windowState.historyDisplayKinds = []
        windowState.historyComputers = []
        windowState.historySearch = ""
        windowState.historyFilter = nil
    }

    // MARK: Rows

    /// Puts the rows read last in the table, once the person is done scrolling or sizing the window. The newest
    /// stays in view while it is; once the person has scrolled away, the rows in view stay where they are.
    private func showRows() {
        guard next != rows || roomy != asking, rows.isEmpty || !isLiveScrolling && !inLiveResize else { return }
        let clip = scroll.contentView, y = clip.bounds.minY, top = table.row(at: NSPoint(x: 0, y: y)), before = places
        let kept = rows.indices.contains(top) ? (id: rows[top].id, past: y - table.rect(ofRow: top).minY) : nil
        rows = next
        roomy = asking
        syncing {
            table.reloadData()
            table.tile()
            let at = kept.flatMap { kept in rows.firstIndex { $0.id == kept.id }.map { table.rect(ofRow: $0).minY + kept.past } }
            // A list that got shorter ends where it ends.
            let wanted = NSRect(origin: NSPoint(x: 0, y: y <= 4 ? 0 : at ?? y), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(wanted).origin)
            scroll.reflectScrolledClipView(clip)
            table.selectRowIndexes(selectedIndex, byExtendingSelection: false)
        }
        if places.contains(where: { id, y in before[id].map { abs($0 - y) >= 0.5 } ?? true }) { standing = RowStanding(now: now()) }
    }

    /// How far under the top of the view each row in view stands.
    private var places: [String: CGFloat] {
        let seen = table.rows(in: table.visibleRect), top = scroll.contentView.bounds.minY
        return Dictionary((seen.lowerBound..<seen.upperBound).filter(rows.indices.contains).map { (rows[$0].id, table.rect(ofRow: $0).minY - top) }) { $1 }
    }

    /// Whether a press on a row was aimed at it: not a click in the moment after the rows moved. The
    /// keyboard and VoiceOver act on the row they are on, wherever it moved.
    fileprivate var takesPress: Bool {
        let type = CurrentEvent.read()?.type
        return (type != .leftMouseUp && type != .leftMouseDown) || standing.takesClicks(now: now())
    }

    private var selectedIndex: IndexSet { IndexSet(rows.indices.filter { rows[$0].id == selected }) }

    private func syncing(_ work: () -> Void) {
        isSyncing = true
        work()
        isSyncing = false
    }

    /// The entry picked, also while a filter hides its row.
    var selectedEntry: HistoryEntry? { selected.flatMap { id in visibleEntries.first { $0.id == id } } }

    func select(_ id: HistoryEntry.ID?) {
        guard id != selected else { return }
        selected = id
        syncing { table.selectRowIndexes(selectedIndex, byExtendingSelection: false) }
        if table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
        onSelect?()
    }

    /// Picks the entry `step` rows further down, held at both ends.
    func move(by step: Int) {
        let entries = rows.filter { $0 != .earlier }
        guard let last = entries.indices.last else { return }
        let at = entries.firstIndex { $0.id == selected }.map { min(max($0 + step, 0), last) }
        select(entries[at ?? (step > 0 ? 0 : last)].id)
    }

    // MARK: Restoring

    /// Asks in the entry's row whether to restore, or no longer asks.
    func ask(_ id: HistoryEntry.ID?) {
        asking = id
        if let id { select(id) }
        needsLayout = true
        table.enumerateAvailableRowViews { row, _ in (row as? HistoryEntryRow)?.needsUpdateConstraints = true }
    }

    @discardableResult
    fileprivate func submit(_ action: UserAction, history: String?) -> Submission {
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
            return .notStarted(.refused(error))
        }
    }

    fileprivate func restore(_ revert: HistoryRevertAction, history: String) {
        guard bridge.actions[revert.action.key] == nil else { return }
        sent.record(submit(revert.action, history: history))
        needsUpdateConstraints = true
    }

    /// Answers the question asked when its row is in view, since the row names what is restored, and else
    /// brings it there. Whether there was one.
    func answer() -> Bool {
        let all = visibleEntries, shown = rows.compactMap { if case .entry(let entry) = $0 { entry } else { nil } }
        let row = rows.firstIndex { $0.id == asking }
        let isSeen = !scroll.isHidden && row.map { table.visibleRect.contains(table.rect(ofRow: $0)) } == true
        switch OverviewInlineRestore.answer(asking, in: all, shown: shown, seen: isSeen ? asking : nil) {
        case .nothing: return false
        case .restore(let computer, _, let revert):
            if bridge.connectionState(on: host).isLive, !bridge.computerIsHeld(computer) { restore(revert, history: revert.history) }
        case .bringIntoSight:
            if row == nil { clearFilters() }
            if isFolded { onFold?() }
            // The place of the list is Overview's to give.
            (superview ?? self).layoutSubtreeIfNeeded()
            rows.firstIndex { $0.id == asking }.map(table.scrollRowToVisible)
        }
        return true
    }

    /// Opens the receipt that ends at the entry's checkpoint, or its line in the record.
    func openSelected() { selectedEntry.map { HistoryRowOpen.open($0, bridge: bridge, window: windowState, shell: shell) } }

    @objc private func openClicked() { if takesPress, rows.indices.contains(table.clickedRow) { openSelected() } }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows[row].id == asking ? HistoryEntryRow.height + HistoryEntryRow.questionHeight : HistoryEntryRow.height
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row] != .earlier && takesPress }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard case .entry(let entry) = rows[row] else { return HistoryHeading() }
        let view = table.makeView(withIdentifier: HistoryEntryRow.reuse, owner: nil) as? HistoryEntryRow
            ?? HistoryEntryRow(self, bridge: bridge, host: host)
        view.entry = entry
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing else { return }
        selected = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
        onSelect?()
    }
}

/// The keys of the list are Overview's, which moves through History and the timeline alike.
final class HistoryTable: NSTableView {
    override func keyDown(with event: NSEvent) { nextResponder?.keyDown(with: event) }
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { responder is Pressable }
}

private final class HistoryHeading: NSTableRowView {
    init() {
        super.init(frame: .zero)
        center(OpticalLabel.heading("Earlier histories of the engine"))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func drawBackground(in dirtyRect: NSRect) {
        Paint.e2.color.setFill()
        bounds.fill()
    }
}

/// One entry: when, on which computer, of which kind, what changed and what undoes it.
final class HistoryEntryRow: NSTableRowView {
    static let reuse = NSUserInterfaceItemIdentifier("history.entry")
    static let height: CGFloat = 30, questionHeight: CGFloat = 46

    var entry: HistoryEntry? { didSet { if entry != oldValue { needsUpdateConstraints = true } } }
    let undo = OpticalButton("Undo", style: .subtle, compact: true)
    private(set) var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }

    private weak var pane: HistoryPane?
    private let bridge: PresenterBridge
    private let host: HostID
    private let time = OpticalLabel("", .ink2, face: .mono, size: 12)
    private let computer = OpticalLabel("", size: Plex.Size.small, weight: .medium)
    private let kind = OpticalLabel()
    private let title = OpticalLabel()
    private let badge = OpticalBadge("", face: .sans)
    private let question = OpticalLabel("", .ink2, size: Plex.Size.small, lines: 3).spreading(1)
    let cancel = OpticalButton("Cancel", compact: true), restore = OpticalButton("Restore", style: .primary, compact: true)
    private lazy var ask = Stack.filled([question, cancel, restore], spacing: 8)

    init(_ pane: HistoryPane, bridge: PresenterBridge, host: HostID = .local) {
        self.pane = pane
        self.bridge = bridge
        self.host = host
        super.init(frame: NSRect(x: 0, y: 0, width: 960, height: Self.height))
        identifier = Self.reuse
        time.fix(width: 76)
        computer.fix(width: 96)
        kind.fix(width: 84)
        let line = Stack.bar([time, computer, kind, title, badge], [undo], spacing: 6)
        for part in [line, ask] {
            part.translatesAutoresizingMaskIntoConstraints = false
            addSubview(part)
        }
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            line.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.height / 2),
            ask.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 96), ask.trailingAnchor.constraint(equalTo: line.trailingAnchor),
            ask.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.height + Self.questionHeight / 2 - 3),
        ])
        followPointer()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override class var requiresConstraintBasedLayout: Bool { true }

    override func updateConstraints() {
        update()
        super.updateConstraints()
    }

    private func update() {
        guard let entry else { return }
        let spec = EpistemicVisualSpec.of(entry.kind)
        let ns = entry.source == .liveEvent ? nil : entry.time.map(TimelineTime.ns)
        let isToday = entry.time.map(WorkbenchFormat.calendar().isDateInToday) ?? false
        time.text = ns.map { isToday ? WorkbenchFormat.clock(ns: $0) : WorkbenchFormat.date(ns: $0) } ?? "Recent"
        time.toolTip = ns.map { WorkbenchFormat.fullMoment(ns: $0) } ?? "Not yet in the record"

        let name = entry.computer.map { pane?.computerName($0) ?? bridge.historyName($0, on: host) } ?? ""
        let isGone = entry.computer.map { bridge.projection?.computer($0) == nil } ?? false
        computer.attributedStringValue = NSAttributedString(string: name, attributes: [
            .font: Plex.sans(Plex.Size.small, isGone ? .regular : .medium), .foregroundColor: (isGone ? Paint.ink3 : .ink).color,
            .strikethroughStyle: isGone ? NSUnderlineStyle.single.rawValue : 0,
        ])
        computer.toolTip = isGone ? "\(name), dropped" : name
        kind.attributedStringValue = OpticalLabel.capitals(HistoryDisplayKind.of(entry).rawValue)
        kind.isHidden = isNarrow

        title.text = entry.title
        title.toolTip = entry.title
        title.font = Plex.sans(italic: spec.usesItalicText)
        title.paint = spec.isVerifiedFact ? .ink : .ink2
        badge.isHidden = spec.badgeText == nil
        badge.text = spec.badgeText ?? ""
        badge.tone = switch entry.kind {
        case .fact, .report: .neutral
        case .opinion: .opinion
        case .gap: .attention
        case .unreadable: .alert
        }
        setAccessibilityLabel(spec.accessibilityText(entry.title))
        offer(entry.revert)
    }

    /// What undoes the entry, sent in the history the entry was read in. A restore asks first, in the row.
    private func offer(_ revert: HistoryRevertAction?) {
        let isAsked = pane?.asking == entry?.id
        undo.setShown(revert != nil && !isAsked)
        ask.setShown(revert != nil && isAsked)
        // While a restore runs its entry offers none, and the question shows how the one sent stands.
        let key = revert?.action.key, isSent = isAsked && bridge.sent(pane?.sent, on: host)?.isBusy == true
        let isBusy = isSent || key.map { bridge.actions[$0] != nil } == true
        let isHeld = if case .computer(let id)? = key { bridge.computerIsHeld(id) } else { key == nil }
        for button in [undo, restore] {
            button.isBusy = isBusy
            button.isEnabled = isBusy || (bridge.connectionState(on: host).isLive && !isHeld)
        }
        guard let revert, let id = entry?.id else { return }
        let history = revert.history
        guard case .restoreCheckpoint(let computer, let checkpoint) = revert.call else {
            undo.title = revert.title
            return undo.onPress = { [weak self] in
                if let self, pane?.takesPress == true { _ = pane?.submit(revert.action, history: history) }
            }
        }
        undo.title = "\(revert.title)…"
        undo.onPress = { [weak self] in if self?.pane?.takesPress == true { self?.pane?.ask(id) } }
        cancel.onPress = { [weak self] in self?.pane?.ask(nil) }
        restore.onPress = { [weak self] in if self?.pane?.takesPress == true { self?.pane?.restore(revert, history: history) } }

        let targetName = pane?.computerName(computer) ?? bridge.historyName(computer, on: host)
        let words = NSMutableAttributedString(
            string: "Restore \(targetName) to #\(checkpoint)? ",
            attributes: [.font: Plex.sans(Plex.Size.small, .semibold), .foregroundColor: Paint.ink.color])
        words.append(NSAttributedString(
            string: "\(DesignCopy.Consequence.restore) Ravine takes a before-restore checkpoint first.",
            attributes: [.font: Plex.sans(Plex.Size.small), .foregroundColor: Paint.ink2.color]))
        if isAsked, let problem = bridge.sent(pane?.sent, on: host)?.text {
            words.append(NSAttributedString(
                string: "\n\(problem)", attributes: [.font: Plex.sans(Plex.Size.small), .foregroundColor: Paint.carmine.color]))
        }
        question.attributedStringValue = words
    }

    /// Without room for every column, the kind goes: the title says it too.
    private var isNarrow = false { didSet { if isNarrow != oldValue { needsUpdateConstraints = true } } }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        isNarrow = size.width < 760
    }

    // MARK: Pointer and background

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovered = false
    }

    override var isSelected: Bool { didSet { needsDisplay = true } }
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawBackground(in dirtyRect: NSRect) {
        (isSelected ? Paint.e3 : isHovered ? .e2 : .e1).color.setFill()
        bounds.fill()
        Paint.line.color.setFill()
        NSRect(x: 0, y: bounds.height - 1 / pixelScale, width: bounds.width, height: 1 / pixelScale).fill(using: .sourceOver)
    }
}
