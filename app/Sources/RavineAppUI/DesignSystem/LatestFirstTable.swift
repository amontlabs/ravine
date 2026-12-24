import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

/// A receipt can contain several records whose sequence numbers each start at one.
struct LatestFirstRecordIndex: Sendable {
    private let slices: [RecordScope: Range<Int>]
    private let newestScopes: [RecordScope]

    init<C: RandomAccessCollection>(lines: C) where C.Element == RecordLine, C.Index == Int {
        var slices: [RecordScope: Range<Int>] = [:]
        var scopes: [RecordScope] = []
        var start = lines.startIndex
        while start < lines.endIndex {
            let scope = lines[start].computer
            var end = start + 1
            while end < lines.endIndex, lines[end].computer == scope { end += 1 }
            slices[scope] = start..<end
            scopes.append(scope)
            start = end
        }
        self.slices = slices
        newestScopes = scopes.reversed()
    }

    func displayRow<C: RandomAccessCollection>(_ id: RecordLineID, in lines: C) -> Int?
    where C.Element == RecordLine, C.Index == Int {
        guard let slice = slices[id.scope],
              let row = LatestFirstIndex.binarySearchDisplayRow(seq: id.seq, in: lines[slice])
        else { return nil }
        return LatestFirstIndex.displayIndex(
            forStorageIndex: slice.upperBound - 1 - row, count: lines.endIndex, base: lines.startIndex)
    }

    func displayRow<C: RandomAccessCollection>(seq: UInt64, preferredScope: RecordScope, in lines: C) -> Int?
    where C.Element == RecordLine, C.Index == Int {
        if let row = displayRow(RecordLineID(scope: preferredScope, seq: seq), in: lines) { return row }
        for scope in newestScopes where scope != preferredScope {
            if let row = displayRow(RecordLineID(scope: scope, seq: seq), in: lines) { return row }
        }
        return nil
    }
}

/// Positions in one append-only run let the table compare snapshots even when the middle
/// snapshots arrived during a scroll and were never displayed.
struct LatestFirstRevision: Sendable {
    let generation: Int
    let end: Int

    func delta(from old: Self, oldCount: Int, newCount: Int) -> PrependDelta {
        guard generation == old.generation else { return .fullReload }
        let inserted = end - old.end
        let removed = oldCount + inserted - newCount
        guard inserted >= 0, removed >= 0, removed <= oldCount else { return .fullReload }
        if inserted == 0, removed == 0 { return .none }
        return .prepend(newCount: inserted, evictedFromEnd: removed)
    }
}

struct LatestFirstViewport: Equatable {
    private(set) var pendingNewCount = 0

    static func isAtTop(originY: CGFloat, inset: CGFloat) -> Bool {
        originY + inset <= 4
    }

    mutating func prepend(_ count: Int, originY: CGFloat, inset: CGFloat) -> CGFloat {
        if Self.isAtTop(originY: originY, inset: inset) {
            clear()
            return -inset
        }
        pendingNewCount += count
        return originY + CGFloat(count) * DesignTokens.Layout.rowHeight
    }

    mutating func clear() { pendingNewCount = 0 }
}

struct LatestFirstUpdates<Value> {
    private(set) var isLiveScrolling = false
    private var pending: Value?

    mutating func beginScroll() { isLiveScrolling = true }

    mutating func receive(_ value: Value) -> Value? {
        guard isLiveScrolling else { return value }
        pending = value
        return nil
    }

    mutating func endScroll() -> Value? {
        isLiveScrolling = false
        defer { pending = nil }
        return pending
    }
}

struct LatestFirstTable: View {
    let model: RecorderModel
    @Binding var selection: RecordLineID?
    let reveal: UUID?
    let palette: Palette
    let failedFrom: UInt64?
    let computerId: UInt64
    let isActive: Bool
    var escapeToShellFirst: Bool = false
    let onEscape: @MainActor @Sendable () -> Void
    var onToggleFold: (@MainActor (String, RecordLineID) -> Void)? = nil
    var onDoubleClick: (@MainActor (RecordLineID) -> Void)? = nil
    var onNearBottom: (@MainActor () -> Void)? = nil

    @State private var newCount = 0
    @State private var topRequest: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Table(
            model: model, selection: $selection, newCount: $newCount, reveal: reveal, topRequest: topRequest,
            palette: palette, failedFrom: failedFrom, computerId: computerId, isActive: isActive,
            escapeToShellFirst: escapeToShellFirst, reduceMotion: reduceMotion,
            onEscape: onEscape, onToggleFold: onToggleFold, onDoubleClick: onDoubleClick,
            onNearBottom: onNearBottom)
            .overlay(alignment: .top) {
                if newCount > 0 {
                    Button {
                        topRequest = UUID()
                    } label: {
                        Text("\(WorkbenchFormat.number(newCount)) new ↑")
                            .font(.ravineMono(.small, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .machinedButton()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 5)
                    .accessibilityLabel("Show \(newCount.formatted()) new lines")
                }
            }
    }
}

private struct Table: NSViewRepresentable {
    let model: RecorderModel
    @Binding var selection: RecordLineID?
    @Binding var newCount: Int
    let reveal: UUID?
    let topRequest: UUID?
    let palette: Palette
    let failedFrom: UInt64?
    let computerId: UInt64
    let isActive: Bool
    let escapeToShellFirst: Bool
    let reduceMotion: Bool
    let onEscape: @MainActor @Sendable () -> Void
    let onToggleFold: (@MainActor (String, RecordLineID) -> Void)?
    let onDoubleClick: (@MainActor (RecordLineID) -> Void)?
    let onNearBottom: (@MainActor () -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = RecorderTableView()
        table.style = .plain
        table.headerView = nil
        table.rowSizeStyle = .custom
        table.rowHeight = DesignTokens.Layout.rowHeight
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.allowsTypeSelect = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityLabel("Record")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("record"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.horizontalScrollElasticity = .none
        scroll.scrollerStyle = .overlay
        table.sizeLastColumnToFit()
        context.coordinator.attach(table: table, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var configuration: Table?
        private var shown = RecorderModel.empty
        private var updates = LatestFirstUpdates<RecorderModel>()
        private var viewport = LatestFirstViewport()
        private var publishedCount = 0
        private var isSyncing = false
        private var revealPending = false
        private var nearBottomArmed = true
        private weak var table: RecorderTableView?
        private weak var scroll: NSScrollView?

        fileprivate func attach(table: RecorderTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.doubleAction = #selector(rowDoubleClicked)
            table.onToggleFoldRow = { [weak self] row in
                self?.toggleFold(at: row) ?? false
            }
            table.observeScrolling(of: scroll)
            scroll.contentView.postsBoundsChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            scroll.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(boundsChanged),
                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(frameChanged),
                               name: NSView.frameDidChangeNotification, object: scroll)
            center.addObserver(self, selector: #selector(frameChanged),
                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(liveScrollStarted),
                               name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(liveScrollEnded),
                               name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        fileprivate func update(_ next: Table) {
            guard let table, let scroll else { return }
            let before = configuration
            configuration = next
            table.onEscape = next.onEscape
            table.escapeToShellFirst = next.escapeToShellFirst
            table.isInteractive = next.isActive
            if before?.palette != next.palette {
                scroll.backgroundColor = next.palette.nsE1
                scroll.appearance = NSAppearance(named: next.palette.isDark ? .darkAqua : .aqua)
                table.backgroundColor = next.palette.nsE1
                table.focusColor = next.palette.nsFocusRing
            }
            // The selection can be any line of a run: it is another one only when it is in another row.
            let isElsewhere = next.selection.map { shown.entryIndex(for: $0) != table.selectedRow } ?? false
            if before?.reveal != next.reveal || (before != nil && isElsewhere) {
                revealPending = true
            }
            var flushedDuringDeactivation = false
            if !next.isActive && updates.isLiveScrolling {
                if let incoming = updates.endScroll(), before?.model.version == next.model.version {
                    apply(incoming)
                    flushedDuringDeactivation = true
                }
            }
            if before?.model.version != next.model.version, let incoming = updates.receive(next.model) {
                apply(incoming)
            } else if !flushedDuringDeactivation, !updates.isLiveScrolling {
                syncing { syncSelection() }
            }
            if before?.palette != next.palette || before?.failedFrom != next.failedFrom {
                refreshVisibleRows()
            }
            if let request = next.topRequest, before?.topRequest != request {
                viewport.clear()
                publishCount()
                scrollToTop(animated: !next.reduceMotion)
            }
            scheduleReveal()
        }

        private func toggleFold(at row: Int) -> Bool {
            guard shown.entries.indices.contains(row), let configuration else { return false }
            switch shown.entries[row] {
            case .folded(let run):
                configuration.onToggleFold?(run.foldKey, run.newest.id)
                return true
            case .line(_, _, let foldKey?, _):
                let target = shown.newestLineID(inFoldKey: foldKey) ?? shown.entries[row].primaryLineID
                if let target {
                    configuration.onToggleFold?(foldKey, target)
                    return true
                }
                return false
            case .segment, .day, .line:
                return false
            }
        }

        @objc private func rowDoubleClicked() {
            guard let table, let configuration else { return }
            let row = table.clickedRow
            guard shown.entries.indices.contains(row),
                  let lineId = shown.entries[row].primaryLineID
            else { return }
            if table.selectedRow != row {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            configuration.selection = lineId
            configuration.onDoubleClick?(lineId)
        }

        @objc private func boundsChanged() {
            guard !isSyncing else { return }
            updateViewportAtTop()
            guard let scroll, let table, !shown.entries.isEmpty else { return }
            let maxY = scroll.documentVisibleRect.maxY
            if maxY < table.bounds.height - table.rowHeight * 8 {
                nearBottomArmed = true
            } else if nearBottomArmed, maxY >= table.bounds.height - table.rowHeight * 6 {
                nearBottomArmed = false
                configuration?.onNearBottom?()
            }
        }

        private func updateViewportAtTop() {
            guard let scroll else { return }
            if LatestFirstViewport.isAtTop(originY: scroll.contentView.bounds.minY, inset: scroll.contentInsets.top) {
                viewport.clear()
                publishCount()
            }
        }

        @objc private func frameChanged() {
            syncColumnWidth()
            refreshVisibleRows()
            scheduleReveal()
        }

        private func syncColumnWidth() {
            guard let table, let scroll else { return }
            let width = max(1, scroll.contentSize.width)
            if let column = table.tableColumns.first, abs(column.width - width) > 0.5 {
                column.width = width
            }
            table.sizeLastColumnToFit()
        }

        @objc private func liveScrollStarted() {
            updates.beginScroll()
            nearBottomArmed = true
        }

        @objc private func liveScrollEnded() {
            if let incoming = updates.endScroll() { apply(incoming) }
            else { syncing { syncSelection() } }
            scheduleReveal()
        }

        private func scheduleReveal() {
            guard revealPending, !updates.isLiveScrolling else { return }
            Task { @MainActor [weak self] in
                guard let self, revealPending, !updates.isLiveScrolling,
                      configuration?.isActive == true, let table, table.selectedRow >= 0
                else { return }
                revealPending = false
                table.scrollRowToVisible(table.selectedRow)
            }
        }

        private func apply(_ incoming: RecorderModel) {
            guard let table, let scroll else { return }
            let sameContext = shown.key?.context == incoming.key?.context
            let oldCount = shown.entries.count
            let delta = incoming.entriesRevision.delta(
                from: shown.entriesRevision, oldCount: oldCount, newCount: incoming.entries.count)
            let origin = scroll.contentView.bounds.origin
            let inset = scroll.contentInsets.top
            let anchor = topAnchor()
            table.clearHover()
            syncing {
                NSAnimationContext.runAnimationGroup { animation in
                    animation.duration = 0
                    switch delta {
                    case .none:
                        shown = incoming
                        syncSelection()
                    case .prepend(let inserted, let evicted):
                        table.beginUpdates()
                        shown = incoming
                        if evicted > 0 {
                            table.removeRows(at: IndexSet(integersIn: (oldCount - evicted)..<oldCount), withAnimation: [])
                        }
                        if inserted > 0 {
                            table.insertRows(at: IndexSet(integersIn: 0..<inserted), withAnimation: [])
                        }
                        table.endUpdates()
                        table.tile()
                        syncSelection()
                        let y = viewport.prepend(inserted, originY: origin.y, inset: inset)
                        scrollClip(to: NSPoint(x: origin.x, y: y))
                    case .fullReload:
                        shown = incoming
                        table.reloadData()
                        syncSelection()
                        if !sameContext || anchor == nil || LatestFirstViewport.isAtTop(originY: origin.y, inset: inset) {
                            viewport.clear()
                            scrollToTop(animated: false)
                        } else if let anchor {
                            let row = shown.entryIndex(for: anchor.line) ?? max(0, incoming.entries.count - 1)
                            let y = incoming.entries.isEmpty ? -inset : table.rect(ofRow: row).minY + anchor.offset
                            scrollClip(to: NSPoint(x: origin.x, y: y))
                        }
                    }
                }
            }
            if !sameContext { nearBottomArmed = true }
            updateViewportAtTop()
            syncColumnWidth()
            publishCount()
            refreshVisibleRows()
            table.refreshHover()
        }

        private func topAnchor() -> (line: RecordLineID, offset: CGFloat)? {
            guard let table, let scroll else { return nil }
            let top = scroll.contentView.bounds.minY
            var row = table.row(at: NSPoint(x: 0, y: max(0, top)))
            while shown.entries.indices.contains(row) {
                if let id = shown.entries[row].primaryLineID {
                    return (id, top - table.rect(ofRow: row).minY)
                }
                row += 1
            }
            return nil
        }

        private func scrollToTop(animated: Bool) {
            guard let scroll else { return }
            let clip = scroll.contentView
            let origin = NSPoint(x: clip.bounds.minX, y: -scroll.contentInsets.top)
            if animated {
                NSAnimationContext.runAnimationGroup { animation in
                    animation.duration = DesignTokens.Motion.selectSeconds
                    animation.allowsImplicitAnimation = true
                    clip.animator().setBoundsOrigin(origin)
                }
            } else {
                scrollClip(to: origin)
            }
        }

        private func scrollClip(to origin: NSPoint) {
            guard let scroll else { return }
            let clip = scroll.contentView
            let proposed = NSRect(origin: origin, size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func publishCount() {
            guard publishedCount != viewport.pendingNewCount else { return }
            publishedCount = viewport.pendingNewCount
            let count = publishedCount
            Task { @MainActor [weak self] in
                guard let self, publishedCount == count, let configuration else { return }
                configuration.newCount = count
            }
        }

        private func syncing(_ work: () -> Void) {
            isSyncing = true
            defer { isSyncing = false }
            work()
        }

        private var selectedLine: RecordLineID? {
            guard let table, shown.entries.indices.contains(table.selectedRow) else { return nil }
            return shown.entries[table.selectedRow].primaryLineID
        }

        private func syncSelection() {
            guard let table, let configuration else { return }
            guard let wanted = configuration.selection else {
                if table.selectedRow >= 0 { table.deselectAll(nil) }
                return
            }
            if let row = shown.entryIndex(for: wanted) {
                if table.selectedRow != row {
                    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                }
            } else {
                table.deselectAll(nil)
                Task { @MainActor [weak self] in
                    guard let self, let configuration = self.configuration, configuration.selection == wanted,
                          shown.version == configuration.model.version, shown.entryIndex(for: wanted) == nil
                    else { return }
                    configuration.selection = nil
                    revealPending = false
                }
            }
        }

        private func refreshVisibleRows() {
            table?.enumerateAvailableRowViews { rowView, row in
                guard shown.entries.indices.contains(row), let configuration else { return }
                let entry = shown.entries[row]
                if let rowView = rowView as? RecorderRowView {
                    let changed = rowView.palette != configuration.palette
                        || rowView.isSegment != entry.isSegment || rowView.isDay != entry.isDay
                        || rowView.isGap
                    rowView.palette = configuration.palette
                    rowView.isSegment = entry.isSegment
                    rowView.isDay = entry.isDay
                    rowView.isGap = false
                    if changed { rowView.needsDisplay = true }
                }
                if let cell = rowView.view(atColumn: 0) as? FlightRecorderRowView {
                    configure(cell, at: row, with: configuration)
                }
            }
        }

        private func configure(_ cell: FlightRecorderRowView, at row: Int, with configuration: Table) {
            let entry = shown.entries[row]
            cell.configure(
                entry, palette: configuration.palette, phase: CGFloat(row) * DesignTokens.Layout.rowHeight,
                failedFrom: configuration.failedFrom, computerId: configuration.computerId)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { shown.entries.count }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            guard shown.entries.indices.contains(row) else { return false }
            return shown.entries[row].holdsLine
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard shown.entries.indices.contains(row), let configuration else { return nil }
            let cell = tableView.makeView(withIdentifier: FlightRecorderRowView.reuseIdentifier, owner: nil)
                as? FlightRecorderRowView ?? FlightRecorderRowView()
            configure(cell, at: row, with: configuration)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = tableView.makeView(withIdentifier: RecorderRowView.reuseIdentifier, owner: nil)
                as? RecorderRowView ?? RecorderRowView()
            if let configuration { view.palette = configuration.palette }
            let isSeg = shown.entries.indices.contains(row) && shown.entries[row].isSegment
            view.isSegment = isSeg
            view.isDay = shown.entries.indices.contains(row) && shown.entries[row].isDay
            view.isGap = false
            view.isHovered = !isSeg && (tableView as? RecorderTableView)?.hoveredRow == row
            return view
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing, let configuration else { return }
            let next = selectedLine
            guard configuration.selection != next else { return }
            revealPending = false
            configuration.selection = next
        }
    }
}
