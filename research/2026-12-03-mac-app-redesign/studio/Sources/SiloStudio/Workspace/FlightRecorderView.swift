import AppKit
import SwiftUI

// MARK: - Flight Recorder View (120fps AppKit NSTableView + Sticky RecordInspector)

/// The Record lens: a virtualized AppKit `NSTableView` beside a sticky resizable `RecordInspector`.
public struct FlightRecorderView: View {
    private let computerId: UInt64
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @Environment(\.palette) private var palette

    public init(computerId: UInt64, store: StudioStore, coordinator: PresentationCoordinator) {
        self.computerId = computerId
        self.store = store
        self.coordinator = coordinator
    }

    public var body: some View {
        let peer = store.computer(computerId)
        let scope = store.scope(of: computerId)
        let scoped = store.scopedRecords(for: computerId)
        let filtered = store.filteredRecords(for: computerId)
        let selectedId = store.selectedRecordIdByComputer[computerId]
        let selectedEntry = selectedId.flatMap { id in
            filtered.first(where: { $0.id == id }) ?? scoped.first(where: { $0.id == id })
        }

        SiloSplitPane(
            secondaryWidth: Binding(
                get: { coordinator.recordInspectorWidth },
                set: { coordinator.recordInspectorWidth = $0 }
            ),
            minWidth: StudioMetrics.inspectorMin,
            maxWidth: StudioMetrics.inspectorMax,
            secondaryEdge: .trailing,
            isSecondaryVisible: coordinator.recordInspectorVisible,
            minPrimaryWidth: 360,
            defaultWidth: 376,
            onDragChange: { dragging in
                if !dragging {
                    coordinator.activeDragCancel = nil
                }
            }
        ) {
            primaryPane(
                peer: peer,
                scope: scope,
                scoped: scoped,
                filtered: filtered,
                selectedId: selectedId
            )
            .background(palette.canvas)
        } secondary: {
            RecordInspectorView(
                computerId: computerId,
                peer: peer,
                scope: scope,
                scoped: scoped,
                filtered: filtered,
                entry: selectedEntry,
                store: store,
                coordinator: coordinator
            )
        }
    }

    @ViewBuilder
    private func primaryPane(
        peer: PeerComputer?,
        scope: ComputerScope,
        scoped: [RecordLineEntry],
        filtered: [RecordLineEntry],
        selectedId: String?
    ) -> some View {
        if filtered.isEmpty {
            let hasFilters = !(store.recordDomainsByComputer[computerId] ?? []).isEmpty
                || !(store.recordTrustByComputer[computerId] ?? []).isEmpty
                || !(store.recordSearchByComputer[computerId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            if hasFilters && !scoped.isEmpty {
                StatePlaceholder(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: "No matching lines",
                    detail: "Nothing in this span matches the active search or filters.",
                    actionTitle: "Clear filters"
                ) {
                    store.recordDomainsByComputer[computerId] = []
                    store.recordTrustByComputer[computerId] = []
                    store.recordSearchByComputer[computerId] = ""
                    coordinator.searchBarActive = false
                }
            } else if !scope.isLive {
                StatePlaceholder(
                    symbol: "doc.text",
                    title: "No lines in this span",
                    detail: "Widen the span on the checkpoint spine or return to Live.",
                    actionTitle: "Return to Live"
                ) {
                    store.returnToLive(computer: computerId)
                }
            } else {
                StatePlaceholder(
                    symbol: "waveform.path.ecg",
                    title: "Nothing recorded yet",
                    detail: "Lines appear here as Silo observes activity on \(peer?.name ?? store.computerName(computerId))."
                )
            }
        } else {
            FlightRecorderTableRepresentable(
                computerId: computerId,
                rows: filtered,
                selectedId: selectedId,
                scrollTrigger: store.scrollToRecordTrigger,
                isStageInteractive: coordinator.isStageInteractive,
                palette: palette,
                onSelect: { newId in
                    store.selectedRecordIdByComputer[computerId] = newId
                },
                menuItemsForRow: { entry in
                    contextMenuItems(for: entry)
                }
            )
        }
    }

    // MARK: - Row Context Menu (Native NSMenu)

    private func contextMenuItems(for entry: RecordLineEntry) -> [StudioMenuItem] {
        var items: [StudioMenuItem] = []

        if !coordinator.recordInspectorVisible {
            items.append(.action(
                title: "Show Inspector",
                symbol: "sidebar.right",
                shortcut: "⌘I"
            ) {
                store.selectedRecordIdByComputer[computerId] = entry.id
                coordinator.toggleRecordInspector()
            })
        } else {
            if store.selectedRecordIdByComputer[computerId] != entry.id {
                items.append(.action(
                    title: "Inspect \(entry.displayInspectorHeading)",
                    symbol: "sidebar.right"
                ) {
                    store.selectedRecordIdByComputer[computerId] = entry.id
                })
            }
            items.append(.action(
                title: "Hide Inspector",
                symbol: "sidebar.right",
                shortcut: "⌘I"
            ) {
                coordinator.toggleRecordInspector()
            })
        }

        items.append(.separator)
        items.append(.action(
            title: "Copy summary",
            symbol: "doc.on.doc"
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.summary, forType: .string)
            store.pushToast(.success, "Summary copied.")
        })
        if entry.kind != .gap {
            items.append(.action(
                title: "Copy line as recorded",
                symbol: "curlybraces"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.rawJSON, forType: .string)
                store.pushToast(.success, "Line copied as recorded.")
            })
        }

        // In-place boundary tuning for host_reached / model host rows
        if let host = entry.host, let targetPeer = resolveRecordTargetPeer(for: entry, in: store, fallbackComputerId: computerId) {
            let busyKey = "\(targetPeer.id):\(host)"
            let hostBusy = store.busyHostKeys.contains(busyKey)
            let isAllowed = targetPeer.allowedHosts.contains(host)
            items.append(.separator)
            if isAllowed {
                items.append(.action(
                    title: "Revoke \(host) on \(targetPeer.name)",
                    symbol: "shield.slash",
                    disabled: !store.connection.isLive || hostBusy
                ) {
                    Task { await store.revokeHost(computer: targetPeer.id, host: host) }
                })
            } else {
                let canAllow = targetPeer.networkMode == .limited && store.connection.isLive && !hostBusy
                let subtitle: String? = targetPeer.networkMode == .limited
                    ? nil
                    : "Network mode is \(targetPeer.networkMode.title.lowercased())"
                items.append(.action(
                    title: "Allow \(host) on \(targetPeer.name) now",
                    subtitle: subtitle,
                    symbol: "checkmark.shield",
                    disabled: !canAllow
                ) {
                    Task { await store.allowHost(computer: targetPeer.id, host: host) }
                })
            }
        }

        items.append(.separator)
        items.append(.action(
            title: "Filter to \(entry.domain.title)",
            symbol: "line.3.horizontal.decrease"
        ) {
            var domains = store.recordDomainsByComputer[computerId] ?? []
            domains.insert(entry.domain)
            store.recordDomainsByComputer[computerId] = domains
        })

        if let trustFilter = trustFilter(for: entry.kind) {
            items.append(.action(
                title: "Filter to \(trustFilter.title)",
                symbol: "line.3.horizontal.decrease"
            ) {
                var trusts = store.recordTrustByComputer[computerId] ?? []
                trusts.insert(trustFilter)
                store.recordTrustByComputer[computerId] = trusts
            })
        }

        if let cp = entry.checkpointId {
            items.append(.separator)
            items.append(.action(
                title: "Open receipt #\(cp)",
                symbol: "doc.text"
            ) {
                StudioHaptics.alignment()
                store.openReceipt(computer: computerId, span: ReceiptSpan(endingAt: cp))
            })
        }

        if let path = entry.path {
            items.append(.action(
                title: "Open in Diff",
                symbol: "doc.text.magnifyingglass"
            ) {
                store.selectedDiffPathByComputer[computerId] = path
                store.selectLens(.diff, computer: computerId)
            })
        }

        return items
    }

    private func trustFilter(for kind: EpistemicKind) -> RecordTrustFilter? {
        switch kind {
        case .fact: .facts
        case .report: .reports
        case .gap: .gaps
        case .unreadable: .unreadable
        case .opinion: nil
        }
    }
}

@MainActor
private func resolveRecordTargetPeer(
    for entry: RecordLineEntry,
    in store: StudioStore,
    fallbackComputerId: UInt64
) -> PeerComputer? {
    if let ancestorId = entry.ancestorComputerId {
        if let matched = store.computer(ancestorId) {
            return matched
        }
        if store.droppedComputerNames[ancestorId] != nil {
            return nil
        }
    }
    if let ancestorName = entry.ancestorComputerName,
       let matched = store.computers.first(where: { $0.name == ancestorName }) {
        return matched
    }
    return store.computer(fallbackComputerId)
}

// MARK: - AppKit NSTableView Bridge (120fps Virtualized Flight Recorder)

@MainActor
private enum RecorderFonts {
    static let mono: NSFont = .studio(.mono)
    static let monoItalic: NSFont = {
        let base = NSFont.studio(.mono)
        let converted = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        if NSFontManager.shared.traits(of: converted).contains(.italicFontMask) {
            return converted
        }
        let oblique = AffineTransform(m11: 1, m12: 0, m21: 0.2, m22: 1, tX: 0, tY: 0)
        let descriptor = base.fontDescriptor.withMatrix(oblique)
        return NSFont(descriptor: descriptor, size: base.pointSize) ?? converted
    }()
    static let monoMeta: NSFont = .studio(.monoMeta)
    static let metaMedium: NSFont = .studio(.meta, weight: .medium)
    static let badgeFont: NSFont = .studio(.section, weight: .medium)
}

@MainActor
private enum RecorderTimeFormat {
    static let hm: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static let hms: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static let hmsMillis: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static let inspectorFull: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}

private struct FlightRecorderTableRepresentable: NSViewRepresentable {
    let computerId: UInt64
    let rows: [RecordLineEntry]
    let selectedId: String?
    let scrollTrigger: Int
    let isStageInteractive: Bool
    let palette: StudioPalette
    let onSelect: @MainActor (String?) -> Void
    let menuItemsForRow: @MainActor (RecordLineEntry) -> [StudioMenuItem]

    func makeCoordinator() -> Coordinator {
        Coordinator(
            computerId: computerId,
            rows: rows,
            palette: palette,
            lastScrollTrigger: scrollTrigger,
            onSelect: onSelect,
            menuItemsForRow: menuItemsForRow
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let table = RecorderTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("record"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = StudioMetrics.recordRowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsTypeSelect = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.gridStyleMask = []

        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.palette = palette
        table.isStageInteractive = isStageInteractive
        table.onMoveSelection = { [weak coordinator = context.coordinator] delta in
            coordinator?.moveSelection(by: delta)
        }
        table.onClearSelection = { [weak coordinator = context.coordinator] in
            coordinator?.clearSelection()
        }
        table.menuProvider = { [weak coordinator = context.coordinator] row in
            coordinator?.buildContextMenu(forRow: row)
        }

        context.coordinator.tableView = table
        scrollView.documentView = table
        context.coordinator.observeScrolling(of: scrollView.contentView)

        context.coordinator.syncSelection(to: selectedId, forceScroll: selectedId != nil)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.onSelect = onSelect
        coord.menuItemsForRow = menuItemsForRow

        let paletteChanged = coord.palette != palette
        let computerChanged = coord.computerId != computerId
        let rowsChanged = coord.rows != rows
        let triggerChanged = coord.lastScrollTrigger != scrollTrigger

        coord.palette = palette
        coord.computerId = computerId
        coord.lastScrollTrigger = scrollTrigger
        coord.tableView?.palette = palette
        coord.tableView?.isStageInteractive = isStageInteractive

        if rowsChanged || computerChanged {
            coord.rows = rows
            coord.tableView?.reloadData()
            coord.syncSelection(to: selectedId, forceScroll: triggerChanged || computerChanged)
        } else {
            if paletteChanged {
                coord.refreshVisibleAppearance()
            }
            coord.syncSelection(to: selectedId, forceScroll: triggerChanged)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObservingScrolling()
        coordinator.tableView?.setHoveredRow(-1)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var computerId: UInt64
        var rows: [RecordLineEntry]
        var palette: StudioPalette
        var onSelect: @MainActor (String?) -> Void
        var menuItemsForRow: @MainActor (RecordLineEntry) -> [StudioMenuItem]
        var lastScrollTrigger: Int
        weak var tableView: RecorderTableView?

        private var isSyncingSelection = false
        private var boundsObserver: NSObjectProtocol?

        init(
            computerId: UInt64,
            rows: [RecordLineEntry],
            palette: StudioPalette,
            lastScrollTrigger: Int,
            onSelect: @escaping @MainActor (String?) -> Void,
            menuItemsForRow: @escaping @MainActor (RecordLineEntry) -> [StudioMenuItem]
        ) {
            self.computerId = computerId
            self.rows = rows
            self.palette = palette
            self.lastScrollTrigger = lastScrollTrigger
            self.onSelect = onSelect
            self.menuItemsForRow = menuItemsForRow
        }

        func observeScrolling(of clipView: NSClipView) {
            stopObservingScrolling()
            clipView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak tableView] _ in
                MainActor.assumeIsolated {
                    tableView?.setHoveredRow(-1)
                }
            }
        }

        func stopObservingScrolling() {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("RecorderRowView")
            let rowView = (tableView.makeView(withIdentifier: identifier, owner: self) as? RecorderRowView)
                ?? RecorderRowView()
            rowView.identifier = identifier
            rowView.palette = palette
            if rows.indices.contains(row) {
                rowView.entryKind = rows[row].kind
                rowView.isAlert = rows[row].isAlert
            }
            if let recorderTable = tableView as? RecorderTableView {
                rowView.isHovered = recorderTable.hoveredRow == row
                rowView.isContextTarget = recorderTable.contextMenuRow == row
            }
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("RecorderCellView")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? RecorderCellView)
                ?? RecorderCellView()
            cell.identifier = identifier
            let isRowSelected = tableView.selectedRow == row
            let isRowHovered = (tableView as? RecorderTableView)?.hoveredRow == row
            cell.configure(
                entry: rows[row],
                palette: palette,
                isHighlighted: isRowSelected || isRowHovered
            )
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let table = tableView else { return }
            let idx = table.selectedRow
            refreshRowHighlights(in: table)
            if idx >= 0, rows.indices.contains(idx) {
                onSelect(rows[idx].id)
            } else {
                onSelect(nil)
            }
        }

        func syncSelection(to selectedId: String?, forceScroll: Bool) {
            guard let table = tableView else { return }
            let targetIndex = selectedId.flatMap { id in rows.firstIndex { $0.id == id } }
            let current = table.selectedRow

            isSyncingSelection = true
            if let targetIndex {
                if current != targetIndex {
                    table.selectRowIndexes(IndexSet(integer: targetIndex), byExtendingSelection: false)
                }
            } else if current != -1 {
                table.deselectAll(nil)
            }
            isSyncingSelection = false

            refreshRowHighlights(in: table)

            if forceScroll, let targetIndex {
                scrollRowToCenter(targetIndex, in: table)
            }
        }

        func moveSelection(by delta: Int) {
            guard let table = tableView, !rows.isEmpty else { return }
            let current = table.selectedRow
            let next: Int
            if current == -1 {
                next = delta > 0 ? 0 : rows.count - 1
            } else {
                next = min(max(current + delta, 0), rows.count - 1)
            }
            if next != current {
                table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                table.scrollRowToVisible(next)
            }
        }

        func clearSelection() {
            guard let table = tableView, table.selectedRow != -1 else { return }
            table.deselectAll(nil)
        }

        func refreshVisibleAppearance() {
            guard let table = tableView else { return }
            table.enumerateAvailableRowViews { rowView, row in
                guard let recorderRow = rowView as? RecorderRowView else { return }
                recorderRow.palette = palette
                recorderRow.needsDisplay = true
                if recorderRow.numberOfColumns > 0,
                   let cell = recorderRow.view(atColumn: 0) as? RecorderCellView,
                   rows.indices.contains(row) {
                    let isHighlighted = recorderRow.isSelected || recorderRow.isHovered || recorderRow.isContextTarget
                    cell.configure(entry: rows[row], palette: palette, isHighlighted: isHighlighted)
                }
            }
        }

        func buildContextMenu(forRow row: Int) -> NSMenu? {
            guard rows.indices.contains(row) else { return nil }
            let items = menuItemsForRow(rows[row])
            guard !items.isEmpty else { return nil }
            let menu = StudioMenuBuilder.build(items)
            if let studioMenu = menu as? StudioMenu {
                studioMenu.onOpen = { [weak tableView] in
                    tableView?.setContextMenuRow(row)
                }
                studioMenu.onClose = { [weak tableView] in
                    tableView?.setContextMenuRow(-1)
                }
            }
            return menu
        }

        private func refreshRowHighlights(in table: RecorderTableView) {
            table.enumerateAvailableRowViews { rowView, row in
                guard let recorderRow = rowView as? RecorderRowView,
                      recorderRow.numberOfColumns > 0,
                      let cell = recorderRow.view(atColumn: 0) as? RecorderCellView,
                      rows.indices.contains(row) else { return }
                let isHighlighted = recorderRow.isSelected || recorderRow.isHovered || recorderRow.isContextTarget
                cell.setHighlighted(isHighlighted)
            }
        }

        private func scrollRowToCenter(_ row: Int, in table: NSTableView) {
            guard let clipView = table.superview as? NSClipView else {
                table.scrollRowToVisible(row)
                return
            }
            let rowRect = table.rect(ofRow: row)
            let visibleHeight = clipView.bounds.height
            let targetY = max(0, min(rowRect.midY - visibleHeight / 2, max(0, table.bounds.height - visibleHeight)))
            clipView.scroll(to: NSPoint(x: 0, y: targetY))
            table.enclosingScrollView?.reflectScrolledClipView(clipView)
        }
    }
}

// MARK: - RecorderTableView (Zero-Beep J/K + Native Right-Click + Hover)

private final class RecorderTableView: NSTableView {
    var palette: StudioPalette = StudioPalette(scheme: .dark)
    var isStageInteractive: Bool = true {
        didSet {
            if !isStageInteractive {
                setHoveredRow(-1)
            }
        }
    }
    var onMoveSelection: (@MainActor (Int) -> Void)?
    var onClearSelection: (@MainActor () -> Void)?
    var menuProvider: (@MainActor (Int) -> NSMenu?)?

    private(set) var hoveredRow: Int = -1
    private(set) var contextMenuRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            setHoveredRow(-1)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard isStageInteractive else {
            setHoveredRow(-1)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        setHoveredRow(row(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredRow(-1)
    }

    func setHoveredRow(_ next: Int) {
        guard next != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = next
        updateRowHighlight(previous)
        updateRowHighlight(next)
    }

    func setContextMenuRow(_ next: Int) {
        guard next != contextMenuRow else { return }
        let previous = contextMenuRow
        contextMenuRow = next
        updateRowHighlight(previous)
        updateRowHighlight(next)
    }

    private func updateRowHighlight(_ row: Int) {
        guard row >= 0, row < numberOfRows,
              let rowView = rowView(atRow: row, makeIfNecessary: false) as? RecorderRowView else { return }
        rowView.isHovered = (row == hoveredRow)
        rowView.isContextTarget = (row == contextMenuRow)
        rowView.needsDisplay = true
        if rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? RecorderCellView {
            cell.setHighlighted(rowView.isSelected || rowView.isHovered || rowView.isContextTarget)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard row >= 0 else { return nil }
        return menuProvider?(row)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "j":
                onMoveSelection?(1)
                return
            case "k":
                onMoveSelection?(-1)
                return
            case "g", "f":
                // Swallow without system beep; global coordinator handles chords/filter.
                return
            default:
                break
            }
        }
        if event.keyCode == 53 && mods.isEmpty {
            onClearSelection?()
            return
        }
        super.keyDown(with: event)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        if let col = tableColumns.first {
            col.width = bounds.width
        }
        enumerateAvailableRowViews { rowView, _ in
            if rowView.numberOfColumns > 0 {
                (rowView.view(atColumn: 0) as? NSView)?.needsDisplay = true
            }
        }
    }
}

// MARK: - RecorderRowView (Palette-Matched Selection, Hover & Epistemic Washes)

private final class RecorderRowView: NSTableRowView {
    var palette: StudioPalette = StudioPalette(scheme: .dark)
    var entryKind: EpistemicKind = .fact
    var isAlert: Bool = false
    var isHovered: Bool = false
    var isContextTarget: Bool = false

    override var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            needsDisplay = true
            if numberOfColumns > 0 {
                (view(atColumn: 0) as? RecorderCellView)?
                    .setHighlighted(isSelected || isHovered || isContextTarget)
            }
        }
    }

    override var isEmphasized: Bool {
        didSet {
            if isEmphasized != oldValue { needsDisplay = true }
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let fill = isEmphasized ? palette.nsActiveFill : palette.nsInactiveActiveFill
        fill.setFill()
        bounds.fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if isSelected {
            drawSelection(in: dirtyRect)
            return
        }
        if isContextTarget {
            palette.nsActiveFill.setFill()
            bounds.fill()
            return
        }
        if isHovered {
            palette.nsHover.setFill()
            bounds.fill()
            return
        }
        if isAlert {
            palette.nsCrimsonWash.withAlphaComponent(palette.isDark ? 0.08 : 0.055).setFill()
            bounds.fill()
        } else if entryKind == .gap {
            palette.nsAmberWash.withAlphaComponent(palette.isDark ? 0.09 : 0.07).setFill()
            bounds.fill()
        }
    }
}

// MARK: - RecorderCellView (Direct CoreGraphics 24pt Row Renderer)

private final class RecorderCellView: NSTableCellView {
    private var entry: RecordLineEntry?
    private var palette: StudioPalette = StudioPalette(scheme: .dark)
    private var isHighlighted: Bool = false

    override var isFlipped: Bool { true }

    func configure(entry: RecordLineEntry, palette: StudioPalette, isHighlighted: Bool) {
        self.entry = entry
        self.palette = palette
        self.isHighlighted = isHighlighted
        needsDisplay = true
    }

    func setHighlighted(_ highlighted: Bool) {
        guard highlighted != isHighlighted else { return }
        isHighlighted = highlighted
        needsDisplay = true
    }

    override func accessibilityLabel() -> String? {
        guard let entry else { return nil }
        if entry.kind == .gap || entry.kind == .unreadable {
            return entry.kind.accessibilityLabel(for: entry.summary)
        }
        return entry.kind.accessibilityLabel(for: "\(entry.tag), \(entry.summary)")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let entry, bounds.width > 40, bounds.height > 8 else { return }

        let h = bounds.height
        let isWide = bounds.width >= 540
        let showMillis = bounds.width >= 760

        // 1. Flush 12pt epistemic rail (exact full row height — zero 1px gaps between rows!)
        let railRect = NSRect(x: 4, y: 0, width: EpistemicRailGeometry.width, height: h)
        EpistemicRailGeometry.draw(entry.kind, alert: entry.isAlert, palette: palette, in: railRect)

        var x: CGFloat = railRect.maxX + Space.sm
        var rightEdge: CGFloat = bounds.width - Space.md

        // On hovered or selected rows, elevate quiet metadata from ink3 to ink2 (WCAG >= 4.5:1)
        let metaColor = isHighlighted ? palette.nsInk2 : palette.nsInk3

        // 2. Trailing inline EpistemicTag pill (ONLY for non-facts!)
        if let tagText = entry.kind.tagText {
            let (pillFill, pillTextColor): (NSColor, NSColor) = {
                switch entry.kind {
                case .gap:
                    return (palette.nsAmberWash, palette.nsAmberText)
                case .opinion:
                    return (palette.nsOpinionWash, palette.nsOpinionText)
                case .report, .unreadable, .fact:
                    return (palette.nsBadgeFill, palette.nsInk2)
                }
            }()
            let tagAttr = NSAttributedString(
                string: tagText,
                attributes: [
                    .font: RecorderFonts.badgeFont,
                    .foregroundColor: pillTextColor,
                ]
            )
            let tagSize = tagAttr.size()
            let pillW = ceil(tagSize.width) + 12
            let pillH: CGFloat = 16
            let pillX = rightEdge - pillW
            if pillX > x + 120 {
                let pillRect = NSRect(x: pillX, y: (h - pillH) / 2, width: pillW, height: pillH)
                pillFill.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: Radius.badge, yRadius: Radius.badge).fill()
                tagAttr.draw(at: NSPoint(x: pillRect.minX + 6, y: pillRect.minY + (pillH - tagSize.height) / 2 - 0.5))
                rightEdge = pillX - Space.sm
            }
        }

        // 3. Optional Sequence column (#107 / After 109 / blank for gap — 70pt, hidden below 540pt)
        if isWide {
            let seqWidth: CGFloat = 70
            if let lineColumn = entry.displayLineColumn {
                let seqParagraph = NSMutableParagraphStyle()
                seqParagraph.lineBreakMode = .byTruncatingTail
                let seqStr = NSAttributedString(
                    string: lineColumn,
                    attributes: [
                        .font: RecorderFonts.monoMeta,
                        .foregroundColor: metaColor,
                        .paragraphStyle: seqParagraph,
                    ]
                )
                let seqSize = seqStr.size()
                let drawRect = NSRect(
                    x: x,
                    y: (h - seqSize.height) / 2 - 0.5,
                    width: seqWidth,
                    height: seqSize.height
                )
                seqStr.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            x += seqWidth + Space.sm
        }

        // 4. Timestamp column (68pt for HH:mm:ss; .SSS only when wide, hidden below 540pt)
        let timeString = showMillis
            ? RecorderTimeFormat.hmsMillis.string(from: entry.timestamp)
            : RecorderTimeFormat.hms.string(from: entry.timestamp)
        let timeWidth: CGFloat = showMillis ? 90 : 68
        let timeStr = NSAttributedString(
            string: timeString,
            attributes: [
                .font: RecorderFonts.monoMeta,
                .foregroundColor: metaColor,
            ]
        )
        let timeSize = timeStr.size()
        timeStr.draw(at: NSPoint(x: x, y: (h - timeSize.height) / 2 - 0.5))
        x += timeWidth + Space.sm

        // 5. Quiet domain/tag column (56pt — left blank for .gap and .unreadable, which carry trailing epistemic pills)
        let tagWidth: CGFloat = 56
        if entry.kind != .gap && entry.kind != .unreadable {
            let domainColor: NSColor = entry.isAlert ? palette.nsCrimsonText : palette.nsInk2
            let domainParagraph = NSMutableParagraphStyle()
            domainParagraph.lineBreakMode = .byTruncatingTail
            let domainStr = NSAttributedString(
                string: entry.tag,
                attributes: [
                    .font: RecorderFonts.metaMedium,
                    .foregroundColor: domainColor,
                    .paragraphStyle: domainParagraph,
                ]
            )
            let domainSize = domainStr.size()
            domainStr.draw(
                with: NSRect(x: x, y: (h - domainSize.height) / 2 - 0.5, width: tagWidth, height: domainSize.height),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
        }
        x += tagWidth + Space.sm

        // 6. Optional Ancestor badge ([dev-box]) for cross-fork history lines
        if let ancestor = entry.ancestorComputerName, !ancestor.isEmpty {
            let badgeText = "[\(ancestor)]"
            let ancAttr = NSAttributedString(
                string: badgeText,
                attributes: [
                    .font: RecorderFonts.monoMeta,
                    .foregroundColor: palette.nsInk2,
                ]
            )
            let ancSize = ancAttr.size()
            let pillW = ceil(ancSize.width) + 10
            let pillH: CGFloat = 16
            if x + pillW + 40 < rightEdge {
                let pillRect = NSRect(x: x, y: (h - pillH) / 2, width: pillW, height: pillH)
                palette.nsBadgeFill.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: Radius.badge, yRadius: Radius.badge).fill()
                ancAttr.draw(at: NSPoint(x: pillRect.minX + 5, y: pillRect.minY + (pillH - ancSize.height) / 2 - 0.5))
                x += pillW + Space.sm
            }
        }

        // 7. Summary column (13pt SF Mono, italic for .report, crimson for isAlert)
        let summaryWidth = max(0, rightEdge - x)
        guard summaryWidth > 16 else { return }

        let summaryFont = entry.kind.usesItalic ? RecorderFonts.monoItalic : RecorderFonts.mono
        let summaryColor: NSColor = {
            if entry.isAlert { return palette.nsCrimsonText }
            switch entry.kind {
            case .fact: return palette.nsInk
            case .report: return palette.nsInk2
            case .opinion: return palette.nsOpinionText
            case .gap: return palette.nsAmberText
            case .unreadable: return palette.nsInk3
            }
        }()

        let summaryParagraph = NSMutableParagraphStyle()
        summaryParagraph.lineBreakMode = .byTruncatingTail
        let summaryStr = NSAttributedString(
            string: entry.summary,
            attributes: [
                .font: summaryFont,
                .foregroundColor: summaryColor,
                .paragraphStyle: summaryParagraph,
            ]
        )
        let summaryHeight = ceil(summaryFont.ascender - summaryFont.descender + 2)
        summaryStr.draw(
            with: NSRect(
                x: x,
                y: (h - summaryHeight) / 2 - 0.5,
                width: summaryWidth,
                height: summaryHeight
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
    }
}

// MARK: - Sticky Record Inspector (⌘I)

private struct RecordInspectorView: View {
    let computerId: UInt64
    let peer: PeerComputer?
    let scope: ComputerScope
    let scoped: [RecordLineEntry]
    let filtered: [RecordLineEntry]
    let entry: RecordLineEntry?
    let store: StudioStore
    let coordinator: PresentationCoordinator

    @State private var copiedRaw = false
    @State private var rawContentWidth: CGFloat = 0
    @State private var rawViewportWidth: CGFloat = 0
    @Environment(\.palette) private var palette
    @Environment(\.pixel) private var pixel

    private static func formatCount(_ count: Int) -> String {
        count.formatted(.number.locale(Locale(identifier: "en_US_POSIX")))
    }

    private static func softWrappable(_ value: String) -> String {
        guard value.count >= 16 else { return value }
        return value
            .replacingOccurrences(of: "::", with: "::\u{200B}")
            .replacingOccurrences(of: "_", with: "_\u{200B}")
            .replacingOccurrences(of: "/", with: "/\u{200B}")
    }

    var body: some View {
        VStack(spacing: Space.none) {
            if let entry {
                selectedHeader(entry)
                Hairline()
                ScrollView(.vertical, showsIndicators: true) {
                    selectedBody(entry)
                        .padding(Space.lg)
                }
            } else {
                overviewHeader
                Hairline()
                ScrollView(.vertical, showsIndicators: true) {
                    overviewBody
                        .padding(Space.lg)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.plane)
        .onChange(of: entry?.id) { _, _ in
            copiedRaw = false
        }
    }

    // MARK: - Selected Line Inspector

    private func selectedHeader(_ entry: RecordLineEntry) -> some View {
        HStack(spacing: Space.sm) {
            EpistemicRail(kind: entry.kind, alert: entry.isAlert)
                .frame(height: 28)

            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    Text(entry.displayInspectorHeading)
                        .studioFont(.headerTitle)
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                    EpistemicTag(kind: entry.kind)
                    if entry.isAlert {
                        SiloBadge(text: "Alert", tone: .alert, mono: false)
                    }
                }
                Text(entry.source)
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SiloIconButton(
                symbol: "xmark",
                title: "Hide Inspector",
                compact: true
            ) {
                coordinator.toggleRecordInspector()
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }

    private func selectedBody(_ entry: RecordLineEntry) -> some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            summaryCallout(entry)

            if entry.kind == .unreadable {
                unreadableBlock(entry)
            }

            contextualActionBar(entry)

            if !entry.fields.isEmpty {
                recordedFieldsSection(entry)
            }

            if entry.kind != .gap {
                rawRecordedSection(entry)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryCallout(_ entry: RecordLineEntry) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        let (fill, rim, textColor): (Color, Color, Color) = {
            if entry.isAlert {
                return (palette.crimsonWash, palette.crimson.opacity(0.30), palette.crimsonText)
            }
            if entry.kind == .gap {
                return (palette.amberWash, palette.amber.opacity(0.30), palette.amberText)
            }
            return (palette.surfaceSubtle, palette.line, entry.kind == .unreadable ? palette.ink2 : palette.ink)
        }()
        let metaHeaderColor: Color = entry.isAlert ? palette.crimsonText.opacity(0.85) : palette.ink3

        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                Text(entry.tag)
                    .studioFont(.section)
                    .foregroundStyle(metaHeaderColor)
                Text(RecorderTimeFormat.inspectorFull.string(from: entry.timestamp))
                    .studioFont(.monoMeta)
                    .foregroundStyle(metaHeaderColor)
                Spacer(minLength: Space.xs)
                if let ancestor = entry.ancestorComputerName {
                    SiloBadge(text: ancestor, tone: .neutral, mono: true)
                }
            }

            Text(entry.summary)
                .studioFont(.mono)
                .italic(entry.kind.usesItalic)
                .foregroundStyle(textColor)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape.fill(fill))
        .overlay(cardShape.strokeBorder(rim, lineWidth: pixel))
    }

    private func unreadableBlock(_ entry: RecordLineEntry) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("A line this app cannot read")
                .studioFont(.body, weight: .semibold)
                .foregroundStyle(palette.ink)

            Text("Silo kept the raw bytes in the record. This version of the app does not recognize their schema.")
                .studioFont(.meta)
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(entry.rawJSON)
                    .studioFont(.monoMeta)
                    .foregroundStyle(palette.ink2)
                    .textSelection(.enabled)
                    .padding(Space.sm)
            }
            .background(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(palette.field)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(palette.line, lineWidth: pixel)
            )

            SiloButton(
                title: "Copy raw bytes",
                symbol: "doc.on.doc",
                role: .secondary,
                size: .compact
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.rawJSON, forType: .string)
                store.pushToast(.success, "Raw bytes copied.")
            }
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape.fill(palette.surfaceSubtle))
        .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
    }

    @ViewBuilder
    private func contextualActionBar(_ entry: RecordLineEntry) -> some View {
        let targetPeer = resolveRecordTargetPeer(for: entry, in: store, fallbackComputerId: computerId)
        let allowTarget: (host: String, target: PeerComputer)? = {
            guard let host = entry.host, let target = targetPeer,
                  target.networkMode == .limited, !target.allowedHosts.contains(host) else {
                return nil
            }
            return (host, target)
        }()

        if allowTarget != nil || entry.path != nil {
            HStack(spacing: Space.sm) {
                if let allowTarget {
                    let busy = store.busyHostKeys.contains("\(allowTarget.target.id):\(allowTarget.host)")
                    SiloButton(
                        title: "Allow \(allowTarget.host) on \(allowTarget.target.name) now",
                        symbol: "checkmark.shield",
                        role: .secondary,
                        size: .compact,
                        isBusy: busy
                    ) {
                        Task { await store.allowHost(computer: allowTarget.target.id, host: allowTarget.host) }
                    }
                    .disabled(!store.connection.isLive)
                }

                if let path = entry.path {
                    SiloButton(
                        title: "Open in Diff",
                        symbol: "doc.text.magnifyingglass",
                        role: .secondary,
                        size: .compact
                    ) {
                        store.selectedDiffPathByComputer[computerId] = path
                        store.selectLens(.diff, computer: computerId)
                    }
                }

                Spacer(minLength: Space.none)
            }
        }
    }

    private func recordedFieldsSection(_ entry: RecordLineEntry) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("Recorded fields")
                .studioFont(.section)
                .foregroundStyle(palette.ink3)

            VStack(spacing: Space.none) {
                ForEach(Array(entry.fields.enumerated()), id: \.offset) { index, pair in
                    if index > 0 {
                        Hairline()
                    }
                    HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                        Text(pair.0)
                            .studioFont(.monoMeta)
                            .foregroundStyle(palette.ink3)
                            .frame(width: 108, alignment: .leading)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(Self.softWrappable(pair.1))
                            .studioFont(.mono)
                            .foregroundStyle(palette.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, Space.sm)
                }
            }
            .background(cardShape.fill(palette.surfaceSubtle))
            .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
        }
    }

    private func rawRecordedSection(_ entry: RecordLineEntry) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        let showsRightFade: Bool = {
            if rawViewportWidth > 0 {
                return rawContentWidth > rawViewportWidth + 2
            }
            return entry.rawJSON.split(separator: "\n").contains { $0.count > 28 }
        }()
        return VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                Text("Line as recorded")
                    .studioFont(.section)
                    .foregroundStyle(palette.ink3)
                Spacer(minLength: Space.xs)
                SiloButton(
                    title: copiedRaw ? "Copied" : "Copy",
                    symbol: copiedRaw ? "checkmark" : "doc.on.doc",
                    role: .ghost,
                    size: .compact
                ) {
                    copyRawToPasteboard(entry.rawJSON)
                }
                .studioAnimation(.tactile, value: copiedRaw)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(StudioCodeSyntax.json(entry.rawJSON, palette: palette))
                    .studioFont(.mono)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(Space.md)
                    .padding(.trailing, Space.md)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                        rawContentWidth = newWidth
                    }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                rawViewportWidth = newWidth
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardShape.fill(palette.surfaceSubtle))
            .overlay(alignment: .trailing) {
                if showsRightFade {
                    LinearGradient(
                        colors: [palette.surfaceSubtle.opacity(0), palette.surfaceSubtle],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 28)
                    .allowsHitTesting(false)
                }
            }
            .clipShape(cardShape)
            .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
        }
    }

    private func copyRawToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedRaw = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copiedRaw = false
        }
    }

    // MARK: - No-Selection Inspector ("What Silo saw" in Receipt / Live summary in Live)

    private var overviewHeader: some View {
        HStack(spacing: Space.sm) {
            switch scope {
            case .receipt(let span):
                Text("What Silo saw")
                    .studioFont(.headerTitle)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                SiloBadge(text: span.spanText, tone: .neutral, mono: true)
            case .live:
                Text("Live record")
                    .studioFont(.headerTitle)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                if let peer {
                    ComputerStatusMark(state: peer.state, showsTitle: true)
                }
            }

            Spacer(minLength: Space.xs)

            SiloIconButton(
                symbol: "xmark",
                title: "Hide Inspector",
                compact: true
            ) {
                coordinator.toggleRecordInspector()
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }

    @ViewBuilder
    private var overviewBody: some View {
        switch scope {
        case .receipt(let span):
            receiptOverviewBody(span: span)
        case .live:
            liveOverviewBody
        }
    }

    private func receiptOverviewBody(span: ReceiptSpan) -> some View {
        let facts = scoped.filter { $0.kind == .fact }.count
        let reports = scoped.filter { $0.kind == .report }.count
        let gaps = scoped.filter { $0.kind == .gap }.count
        let unreadable = scoped.filter { $0.kind == .unreadable }.count
        let omitted = store.receiptOmittedFacts[computerId] ?? 0
        let hostsCount = store.hostTallies(for: computerId).count
        let filePaths = Set(scoped.compactMap { $0.domain == .files ? $0.path : nil })
        let filesCount = filePaths.count
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        return VStack(alignment: .leading, spacing: Space.lg) {
            // Epistemic breakdown with miniature rails
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: Space.xs) {
                    Text("Breakdown")
                        .studioFont(.section)
                        .foregroundStyle(palette.ink3)
                    Spacer()
                    Text(span.spanText)
                        .studioFont(.monoMeta)
                        .foregroundStyle(palette.ink3)
                }

                VStack(spacing: Space.none) {
                    tallyRow(
                        kind: .fact,
                        title: "Observed facts",
                        countText: omitted > 0 ? "\(Self.formatCount(facts)) (+\(Self.formatCount(omitted)) omitted)" : Self.formatCount(facts),
                        toneColor: palette.ink
                    )
                    Hairline()
                    tallyRow(
                        kind: .report,
                        title: "Unverified reports",
                        countText: Self.formatCount(reports),
                        toneColor: reports > 0 ? palette.ink2 : palette.ink3
                    )
                    Hairline()
                    tallyRow(
                        kind: .gap,
                        title: "Gaps in the record",
                        countText: Self.formatCount(gaps),
                        toneColor: gaps > 0 ? palette.amberText : palette.ink3,
                        mutedRail: gaps == 0
                    )
                    Hairline()
                    tallyRow(
                        kind: .unreadable,
                        title: "Unreadable lines",
                        countText: Self.formatCount(unreadable),
                        toneColor: unreadable > 0 ? palette.ink2 : palette.ink3
                    )
                }
                .background(cardShape.fill(palette.surfaceSubtle))
                .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
            }

            // Span surface summary
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("Span summary")
                    .studioFont(.section)
                    .foregroundStyle(palette.ink3)

                VStack(spacing: Space.none) {
                    SiloListRow(height: StudioMetrics.structuredRowHeight, horizontalPadding: Space.md, cornerRadius: 0) {
                        store.selectLens(.network, computer: computerId)
                    } content: {
                        HStack(spacing: Space.sm) {
                            Text("Hosts reached")
                                .studioFont(.body)
                                .foregroundStyle(palette.ink2)
                            Spacer()
                            Text(Self.formatCount(hostsCount))
                                .studioFont(.monoMeta)
                                .foregroundStyle(palette.ink)
                            StudioIcon("chevron.right", size: .xs)
                                .foregroundStyle(palette.ink3)
                        }
                    }

                    Hairline()

                    SiloListRow(height: StudioMetrics.structuredRowHeight, horizontalPadding: Space.md, cornerRadius: 0) {
                        store.selectLens(.diff, computer: computerId)
                    } content: {
                        HStack(spacing: Space.sm) {
                            Text("Files touched")
                                .studioFont(.body)
                                .foregroundStyle(palette.ink2)
                            Spacer()
                            Text(Self.formatCount(filesCount))
                                .studioFont(.monoMeta)
                                .foregroundStyle(palette.ink)
                            StudioIcon("chevron.right", size: .xs)
                                .foregroundStyle(palette.ink3)
                        }
                    }

                    Hairline()

                    integrityRow
                }
                .clipShape(cardShape)
                .background(cardShape.fill(palette.surfaceSubtle))
                .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
            }

            Text("Select any line to inspect its recorded fields.")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var liveOverviewBody: some View {
        let activeFilterCount = (store.recordDomainsByComputer[computerId]?.count ?? 0)
            + (store.recordTrustByComputer[computerId]?.count ?? 0)
            + ((store.recordSearchByComputer[computerId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1)
        let cardShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)

        return VStack(alignment: .leading, spacing: Space.lg) {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("Current span")
                    .studioFont(.section)
                    .foregroundStyle(palette.ink3)

                VStack(spacing: Space.none) {
                    summaryMetricRow(
                        title: "Computer state",
                        value: peer?.state.title ?? "Unknown",
                        mono: false
                    )
                    Hairline()
                    summaryMetricRow(
                        title: "Last checkpoint",
                        value: peer?.lastCheckpoint.map { "#\($0)" } ?? "None yet",
                        mono: true
                    )
                    Hairline()
                    summaryMetricRow(
                        title: "Lines in view",
                        value: filtered.count == scoped.count
                            ? Self.formatCount(scoped.count)
                            : "\(Self.formatCount(filtered.count)) of \(Self.formatCount(scoped.count))",
                        mono: true
                    )
                    Hairline()
                    summaryMetricRow(
                        title: "Active filters",
                        value: activeFilterCount == 0 ? "None" : "\(activeFilterCount) active",
                        mono: false
                    )
                    Hairline()
                    integrityRow
                }
                .background(cardShape.fill(palette.surfaceSubtle))
                .overlay(cardShape.strokeBorder(palette.line, lineWidth: pixel))
            }

            Text("Select any line to inspect what Silo recorded.")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tallyRow(
        kind: EpistemicKind,
        title: String,
        countText: String,
        toneColor: Color,
        mutedRail: Bool = false
    ) -> some View {
        HStack(spacing: Space.sm) {
            if mutedRail {
                Canvas { context, size in
                    let shapes = EpistemicRailGeometry.shapes(kind, height: size.height)
                    for rect in shapes.fills {
                        context.fill(Path(rect), with: .color(palette.ink3))
                    }
                }
                .frame(width: EpistemicRailGeometry.width, height: 18)
                .accessibilityHidden(true)
            } else {
                EpistemicRail(kind: kind)
                    .frame(height: 18)
            }
            Text(title)
                .studioFont(.body)
                .italic(kind.usesItalic)
                .foregroundStyle(palette.ink2)
            Spacer(minLength: Space.xs)
            Text(countText)
                .studioFont(.monoMeta)
                .foregroundStyle(toneColor)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }

    private func summaryMetricRow(title: String, value: String, mono: Bool) -> some View {
        HStack(spacing: Space.sm) {
            Text(title)
                .studioFont(.body)
                .foregroundStyle(palette.ink2)
            Spacer(minLength: Space.xs)
            Text(value)
                .studioFont(mono ? .monoMeta : .meta, weight: .medium)
                .foregroundStyle(palette.ink)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }

    private var integrityRow: some View {
        let isVerifying = store.verifyingComputerIds.contains(computerId)
        return HStack(spacing: Space.sm) {
            Text("Integrity")
                .studioFont(.body)
                .foregroundStyle(palette.ink2)
            Spacer(minLength: Space.xs)
            if isVerifying {
                EngineBusyMark(connected: store.connection.isConnected, size: 11, color: palette.ink2)
                Text("Checking…")
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
            } else {
                switch peer?.verifyResult {
                case .intact(let checkedLines, _):
                    let countStr = Self.formatCount(checkedLines)
                    let checkedText: String = {
                        if let checkedAt = store.verifyCheckedAtByComputer[computerId] {
                            return "\(countStr) lines checked at \(RecorderTimeFormat.hm.string(from: checkedAt))"
                        }
                        return "\(countStr) lines checked"
                    }()
                    StudioIcon("checkmark.circle.fill", size: .xs)
                        .foregroundStyle(palette.emerald)
                    Text(checkedText)
                        .studioFont(.monoMeta)
                        .foregroundStyle(palette.emeraldText)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                case .failed(let badLine):
                    Text("Failed · #\(badLine)")
                        .studioFont(.monoMeta)
                        .foregroundStyle(palette.crimsonText)
                case nil:
                    SiloButton(title: "Verify", role: .ghost, size: .compact) {
                        Task { await store.verifyRecord(computer: computerId) }
                    }
                }
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }
}
