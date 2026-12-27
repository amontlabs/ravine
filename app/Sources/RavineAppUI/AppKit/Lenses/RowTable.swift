import AppKit
import RavineAppCore

/// What names one row of a lens apart from its other rows: a line of a record, a path, a host.
struct RowID: Hashable, @unchecked Sendable {
    // Only a `Sendable` value gets in, so the box holds nothing that cannot be sent.
    private let base: AnyHashable

    init(_ value: some Hashable & Sendable) {
        base = AnyHashable(value)
    }

    /// The value the name was made from, when it is of that type.
    func value<Value: Hashable>(as type: Value.Type = Value.self) -> Value? {
        base.base as? Value
    }
}

/// Where one snapshot of a lens's rows stands in the run it belongs to. Two snapshots of one
/// `generation` hold the same rows, but for those that arrived at the newest end and those that
/// left at the oldest. So a table goes from one to the other without loading its rows again, even
/// when the snapshots between them were never shown.
struct RowRevision: Equatable, Sendable {
    /// Changes when the rows are other rows: another span, another filter, a row changed in place.
    var generation: Int
    /// How many rows the run has held in all, up to the newest of this snapshot.
    var end: Int

    func delta(from old: RowRevision, oldCount: Int, newCount: Int) -> PrependDelta {
        guard generation == old.generation else { return .fullReload }
        let arrived = end - old.end
        let left = oldCount + arrived - newCount
        guard arrived >= 0, left >= 0, left <= oldCount else { return .fullReload }
        if arrived == 0, left == 0 { return .none }
        return .prepend(newCount: arrived, evictedFromEnd: left)
    }
}

/// One snapshot of the rows of a lens, the newest first.
protocol RowPage: Sendable {
    var revision: RowRevision { get }
    var count: Int { get }
    func row(at index: Int) -> RowContent
    func id(at index: Int) -> RowID
    func index(of id: RowID) -> Int?
}

/// Newest-first rows over rows kept oldest first, as a record keeps its lines.
struct LatestFirstPage: RowPage {
    let revision: RowRevision
    private let ids: [RowID]
    private let rows: [RowContent]
    private let places: [RowID: Int]

    /// `rows` are oldest first. `dropped` is how many older rows the run no longer holds.
    init(generation: Int = 0, dropped: Int = 0, oldestFirst rows: [(id: RowID, row: RowContent)]) {
        revision = RowRevision(generation: generation, end: dropped + rows.count)
        ids = rows.map(\.id)
        self.rows = rows.map(\.row)
        places = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var count: Int { rows.count }
    func row(at index: Int) -> RowContent { rows[stored(index)] }
    func id(at index: Int) -> RowID { ids[stored(index)] }

    func index(of id: RowID) -> Int? {
        places[id].map { LatestFirstIndex.displayIndex(forStorageIndex: $0, count: rows.count, base: 0) }
    }

    private func stored(_ row: Int) -> Int {
        LatestFirstIndex.storageIndex(forDisplayRow: row, count: rows.count, base: 0)
    }
}

/// The list of a lens: one `RowView` a row, the newest at the top.
///
/// Rows that arrive while the newest is in view come in at the top. Once the person has scrolled
/// away, the rows in view stay where they are and `newAbove` counts what arrived above them. The
/// selection follows its row by name, wherever the row goes.
final class RowTable: OpticalScroll, NSTableViewDataSource, NSTableViewDelegate, NSUserInterfaceValidations {
    /// Where a key takes the selection.
    enum Step { case up, down, pageUp, pageDown, newest, oldest }

    /// The person chose a row, with a click or a key, or the selected row left the list.
    var onSelect: ((RowID?) -> Void)?
    /// Return, or a double click, on a row.
    var onActivate: ((RowID) -> Void)?
    var onNewAbove: ((Int) -> Void)?
    /// The rows in view come within a few rows of the oldest one held.
    var onNearOldest: (() -> Void)?
    /// Where the list reads the time.
    var now: () -> ContinuousClock.Instant = { .now }
    /// Whether the person sees the list move.
    lazy var isInFront: () -> Bool = { [weak self] in self?.window?.isVisible == true && NSApp.isActive }
    /// Moves the view to a place over a moment, then says it is over.
    var glide: (_ view: NSClipView, _ place: NSPoint, _ over: @escaping @MainActor () -> Void) -> Void = { view, place, over in
        NSAnimationContext.runAnimationGroup({ animation in
            animation.duration = DesignTokens.Motion.selectSeconds
            animation.allowsImplicitAnimation = true
            view.animator().setBoundsOrigin(place)
        }, completionHandler: { MainActor.assumeIsolated(over) })
    }
    var pasteboard = NSPasteboard.general

    let table = RowTableView()
    private(set) var page: any RowPage = LatestFirstPage(oldestFirst: [])
    private(set) var selection: RowID? { didSet { showRing() } }
    /// How many rows arrived above the rows in view since the newest one left it.
    private(set) var newAbove = 0 {
        didSet { if newAbove != oldValue { onNewAbove?(newAbove) } }
    }
    fileprivate private(set) var isLiveScrolling = false

    private var held: (any RowPage)?
    private var isSyncing = false
    /// Counts the ways to the newest row, and what the person did to go elsewhere. Only the last of them ends where
    /// it was going.
    private var glides = 0
    private var nearOldestArmed = true
    /// Since when the rows in view stand where they are. Rows that arrive move them, and a click
    /// in the moment after would land on a row it was not aimed at (`RowStanding`).
    private var standing = RowStanding(now: .now - RowStanding.wait)

    /// Whether a click on a row counts. The keyboard and VoiceOver act on the row they are on,
    /// wherever it moved, so they never wait.
    var takesClicks: Bool { standing.takesClicks(now: now()) }

    var isAtNewest: Bool { contentView.bounds.minY + contentInsets.top <= 4 }
    private let focusTracker: KeyboardFocusTracker

    init(label: String, identifier: String? = nil, focusTracker: KeyboardFocusTracker = .shared) {
        self.focusTracker = focusTracker
        super.init(over: table)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.style = .plain
        table.headerView = nil
        table.rowSizeStyle = .custom
        table.rowHeight = RowView.height
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.allowsTypeSelect = false
        table.focusRingType = .none
        table.backgroundColor = Paint.e1.color
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(label)
        table.setAccessibilityIdentifier(identifier)

        drawsBackground = true
        backgroundColor = Paint.e1.color
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: self)
        center.addObserver(
            self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: self)
        wantsLayer = true
        center.addObserver(
            self, selector: #selector(focusMayHaveMoved), name: KeyboardFocusTracker.didChangeNotification, object: focusTracker)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(viewDidChangeEffectiveAppearance),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    isolated deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Focus ring

    /// A selected row says where the keyboard is. With none selected the list itself does, while the person
    /// moves by the keyboard.
    private(set) var isRinged = false {
        didSet {
            layer?.borderColor = look.cgColor(.focusRing)
            layer?.borderWidth = isRinged ? Metrics.focusRingWidth : 0
        }
    }

    /// `hasKeyboard` is given while AppKit moves the keyboard: the window says who has it only after.
    fileprivate func showRing(hasKeyboard: Bool? = nil) {
        isRinged = selection == nil && window?.isKeyWindow == true && focusTracker.isKeyboardNavigating
            && hasKeyboard ?? (window?.firstResponder === table)
    }

    @objc private func focusMayHaveMoved() { showRing() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.borderColor = look.cgColor(.focusRing)
        showRing()
    }

    // MARK: Rows

    /// Shows `next`. While the person scrolls, the rows stay as they are and the latest snapshot
    /// is shown once the scroll ends.
    func show(_ next: any RowPage) {
        if isLiveScrolling { held = next } else { apply(next) }
    }

    /// Selects the row named `id`, or none, and brings it into view. The choice is the caller's,
    /// so `onSelect` is not called.
    func select(_ id: RowID?, reveal: Bool = true) {
        selection = id
        syncing { syncSelection() }
        guard reveal, table.selectedRow >= 0 else { return }
        glides += 1
        table.scrollRowToVisible(table.selectedRow)
    }

    func scrollToNewest(animated: Bool = false) {
        newAbove = 0
        let origin = NSPoint(x: contentView.bounds.minX, y: -contentInsets.top)
        glides += 1
        guard animated, isInFront() else { return scroll(toY: origin.y) }
        let mine = glides
        glide(contentView, origin) { [weak self] in
            if let self, glides == mine { scroll(toY: origin.y) }
        }
    }

    private func apply(_ next: any RowPage) {
        let old = page
        let delta = next.revision.delta(from: old.revision, oldCount: old.count, newCount: next.count)
        guard delta != .none else {
            page = next
            return
        }
        // The table counts its rows the first time it is asked: it must have counted the rows
        // it shows before any is put in or taken out.
        _ = table.numberOfRows
        let before = anchor()
        let wasAtNewest = isAtNewest
        let top = contentInsets.top
        let originY = contentView.bounds.minY
        var keptSelection = true
        table.hover(-1)
        syncing {
            NSAnimationContext.runAnimationGroup { animation in
                animation.duration = 0
                page = next
                switch delta {
                case .none:
                    break
                case .prepend(let arrived, let left):
                    table.beginUpdates()
                    if left > 0 {
                        table.removeRows(at: IndexSet(integersIn: (old.count - left)..<old.count), withAnimation: [])
                    }
                    if arrived > 0 { table.insertRows(at: IndexSet(integersIn: 0..<arrived), withAnimation: []) }
                    table.endUpdates()
                    table.tile()
                    if wasAtNewest {
                        newAbove = 0
                        scroll(toY: -top)
                    } else {
                        newAbove += arrived
                        scroll(toY: originY + CGFloat(arrived) * RowView.height)
                    }
                case .fullReload:
                    table.reloadData()
                    table.tile()
                    if !wasAtNewest, let before, let row = next.index(of: before.id) {
                        scroll(toY: table.rect(ofRow: row).minY + before.offset)
                    } else {
                        newAbove = 0
                        scroll(toY: -top)
                    }
                }
                keptSelection = syncSelection()
            }
        }
        if !keptSelection { onSelect?(nil) }
        if let before, anchor().map({ $0.id != before.id || abs($0.offset - before.offset) >= 0.5 }) ?? true {
            standing = RowStanding(now: now())
        }
        // Rows read at the oldest end put it out of reach again.
        if toOldest > Self.nearOldest || (delta == .fullReload && next.count > old.count) { nearOldestArmed = true }
        table.hoverUnderPointer()
    }

    private static let nearOldest = 8 * RowView.height
    /// How far the oldest row stands under the rows in view.
    private var toOldest: CGFloat { table.bounds.height - documentVisibleRect.maxY }

    /// The first row in view, and how far its top stands above the top of the view.
    private func anchor() -> (id: RowID, offset: CGFloat)? {
        let top = contentView.bounds.minY
        let row = table.row(at: NSPoint(x: 0, y: max(0, top)))
        guard row >= 0, row < page.count else { return nil }
        return (page.id(at: row), top - table.rect(ofRow: row).minY)
    }

    /// Puts the table's selected row on the row `selection` names. False when no row has that
    /// name any more: the selection is then dropped.
    @discardableResult
    private func syncSelection() -> Bool {
        guard let id = selection else {
            if table.selectedRow >= 0 { table.deselectAll(nil) }
            return true
        }
        guard let row = page.index(of: id) else {
            table.deselectAll(nil)
            selection = nil
            return false
        }
        if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return true
    }

    private func syncing(_ work: () -> Void) {
        let was = isSyncing
        isSyncing = true
        defer { isSyncing = was }
        work()
    }

    private func scroll(toY y: CGFloat) {
        let clip = contentView
        let asked = NSRect(origin: NSPoint(x: clip.bounds.minX, y: y), size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(asked).origin)
        reflectScrolledClipView(clip)
    }

    private func configure(_ view: RowView, _ row: Int) {
        view.content = page.row(at: row)
        // Counted from the first row the run ever held, so the rails of the rows in view keep their pattern
        // when newer rows arrive above them and when the oldest ones leave.
        view.phase = -CGFloat(page.revision.end - row) * RowView.height
        view.isHovered = table.hovered == row
    }

    // MARK: Scrolling and size

    override func tile() {
        super.tile()
        // The one column is as wide as the view, set as the view is sized: a live resize lays
        // out and redraws the rows in view and loads nothing again.
        if let column = table.tableColumns.first, abs(column.width - contentSize.width) > 0.5 {
            column.width = max(1, contentSize.width)
        }
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        guard !isSyncing else { return }
        if isAtNewest { newAbove = 0 }
        if toOldest > Self.nearOldest {
            nearOldestArmed = true
        } else if nearOldestArmed, toOldest <= 6 * RowView.height, page.count > 0 {
            nearOldestArmed = false
            onNearOldest?()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A list taken off the screen while it scrolls is never told that the scroll ended.
        if window == nil, isLiveScrolling { liveScrollEnded() }
    }

    /// A mouse wheel that clicks starts no live scroll.
    override func scrollWheel(with event: NSEvent) {
        glides += 1
        super.scrollWheel(with: event)
    }

    @objc private func liveScrollStarted() {
        glides += 1
        isLiveScrolling = true
        // No row is lit while the rows fly by: it would redraw two rows on every frame.
        table.hover(-1)
    }

    @objc private func liveScrollEnded() {
        isLiveScrolling = false
        if let held {
            self.held = nil
            apply(held)
        }
        table.hoverUnderPointer()
    }

    // MARK: Keys, clicks and Copy

    /// Takes a key the list answers: the arrows, Page Up and Down, Home and End move the
    /// selection, Return activates the selected row and Command-C copies it. False for any other
    /// key, which goes on up the responder chain.
    func takes(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if held == .command, event.charactersIgnoringModifiers == "c", selection != nil {
            if !event.isARepeat { copy(nil) }
            return true
        }
        guard held.isEmpty, let key = event.specialKey else { return false }
        switch key {
        case .upArrow: move(.up)
        case .downArrow: move(.down)
        case .pageUp: move(.pageUp)
        case .pageDown: move(.pageDown)
        case .home: move(.newest)
        case .end: move(.oldest)
        case .carriageReturn, .enter:
            guard let selection else { return false }
            if !event.isARepeat { onActivate?(selection) }
        default: return false
        }
        return true
    }

    func move(_ step: Step) {
        let count = page.count
        guard count > 0 else { return }
        let current = table.selectedRow
        let pageRows = max(1, Int(contentView.bounds.height / RowView.height) - 1)
        var target: Int
        var forward: Bool
        switch step {
        case .up: (target, forward) = (current - 1, false)
        case .down: (target, forward) = (current + 1, true)
        case .pageUp: (target, forward) = (current - pageRows, false)
        case .pageDown: (target, forward) = (current + pageRows, true)
        case .newest: (target, forward) = (0, true)
        case .oldest: (target, forward) = (count - 1, false)
        }
        // With no row selected, a key that moves by rows starts from the first row in view.
        if current < 0, step != .newest, step != .oldest {
            (target, forward) = (table.row(at: NSPoint(x: 0, y: max(0, contentView.bounds.minY))), true)
        }
        target = min(max(target, 0), count - 1)
        // A heading takes no selection: the nearest row past it does, or at an end of the list
        // the nearest before it.
        guard let row = selectable(from: target, forward: forward) ?? selectable(from: target, forward: !forward),
            row != current
        else { return }
        glides += 1
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        // On the way to the newest, the headings right above the row come into view with it.
        if !forward || step == .newest {
            var heading = row
            while heading > 0, page.row(at: heading - 1).isSection { heading -= 1 }
            table.scrollRowToVisible(heading)
        }
        table.scrollRowToVisible(row)
    }

    private func selectable(from start: Int, forward: Bool) -> Int? {
        var row = start
        while row >= 0, row < page.count {
            if !page.row(at: row).isSection { return row }
            row += forward ? 1 : -1
        }
        return nil
    }

    /// Puts the selected row on the pasteboard, as text.
    @objc func copy(_ sender: Any?) {
        guard let selection, let row = page.index(of: selection) else { return }
        pasteboard.clearContents()
        pasteboard.setString(page.row(at: row).copied, forType: .string)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action != #selector(copy(_:)) || selection != nil
    }

    /// A click on the row at `row`, or under the last row when `row` is negative. The first click
    /// selects, the second of a double click activates, and a Command-click on the selected row
    /// lets it go.
    fileprivate func clicked(_ row: Int, count: Int, command: Bool) {
        guard row >= 0, row < page.count else { return table.deselectAll(nil) }
        guard !page.row(at: row).isSection else { return }
        if command, table.selectedRow == row {
            table.deselectAll(nil)
        } else {
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            if count == 2 { onActivate?(page.id(at: row)) }
        }
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { page.count }

    /// Each row is one `RowView` and holds no cell.
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: RowView.reuseIdentifier, owner: nil) as? RowView ?? RowView()
        if row < page.count { configure(view, row) }
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        row < page.count && !page.row(at: row).isSection
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing else { return }
        let row = table.selectedRow
        let chosen = row >= 0 && row < page.count ? page.id(at: row) : nil
        guard chosen != selection else { return }
        selection = chosen
        onSelect?(chosen)
    }
}

/// The table inside a `RowTable`. It adds what an AppKit table lacks: the row under the pointer,
/// the keys of the list, a click that waits for a row that just moved, and a redraw of the
/// selected row when the table takes or loses the keyboard.
final class RowTableView: NSTableView {
    private(set) var hovered = -1
    private var hoverArea: NSTrackingArea?
    private var owner: RowTable? { enclosingScrollView as? RowTable }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        if owner?.takes(event) != true { super.keyDown(with: event) }
    }

    /// The list answers the press itself and does not follow the mouse until it is let go, as
    /// an AppKit table does: rows keep arriving while the button is held.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // A click on rows that moved a moment ago was aimed at the row that stood there before:
        // it lands on no row.
        guard let owner, owner.takesClicks else { return }
        owner.clicked(
            row(at: convert(event.locationInWindow, from: nil)), count: event.clickCount,
            command: event.modifierFlags.contains(.command))
    }

    override func becomeFirstResponder() -> Bool {
        redrawSelected()
        owner?.showRing(hasKeyboard: true)
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        redrawSelected()
        owner?.showRing(hasKeyboard: false)
        return super.resignFirstResponder()
    }

    @objc private func redrawSelected() {
        if selectedRow >= 0 { rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return hover(-1) }
        center.addObserver(
            self, selector: #selector(redrawSelected), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(
            self, selector: #selector(redrawSelected), name: NSWindow.didResignKeyNotification, object: window)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hover(under: event) }
    override func mouseMoved(with event: NSEvent) { hover(under: event) }
    override func mouseExited(with event: NSEvent) { hover(-1) }

    private func hover(under event: NSEvent) {
        guard owner?.isLiveScrolling != true else { return }
        hover(row(at: convert(event.locationInWindow, from: nil)))
    }

    func hover(_ row: Int) {
        guard row != hovered else { return }
        for (index, lit) in [(hovered, false), (row, true)] where index >= 0 && index < numberOfRows {
            (rowView(atRow: index, makeIfNecessary: false) as? RowView)?.isHovered = lit
        }
        hovered = row
    }

    /// Finds the row under a pointer that stood still while the rows moved.
    func hoverUnderPointer() {
        guard let window, owner?.isLiveScrolling != true else { return hover(-1) }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hover(visibleRect.contains(point) ? row(at: point) : -1)
    }
}
