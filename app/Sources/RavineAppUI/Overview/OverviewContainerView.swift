import AppKit
import Carbon.HIToolbox
import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Overview

/// The Overview screen (`design/workbench/index.html` 1:1):
/// - Empty state: centered 44pt brand mark, "No computers yet", primary "+ New computer" on `e1`.
/// - Non-empty: branching peer timeline above, 7pt draggable/double-clickable divider, and
///   searchable, filterable History below, linked by a Clay crosshair and keyboard navigation.
struct OverviewContainerView: View {
    let store: RavineStore
    let onOpenNewComputer: () -> Void

    @State private var gaps = OverviewGapIndex()
    @State private var selectedEntryId: HistoryEntry.ID?
    @State private var confirmingEntryId: HistoryEntry.ID?
    @State private var crosshairOverride: (ns: Int64, computer: UInt64)?
    @State private var checkpointStepIndex: Int = -1
    @State private var displayKinds: Set<HistoryDisplayKind> = []
    @State private var chipOrder: [HistoryFilterChip] = []
    @State private var searchQuery = ""
    @State private var searchSuggestionsOpen = false
    @State private var dragStartHeight: Double?
    @State private var liveDragHeight: Double?
    @FocusState private var searchFieldFocused: Bool

    @AppStorage("ravine.overview.historyHeight") private var historyHeight: Double = OverviewSplit.defaultHeight
    @AppStorage("ravine.overview.historyAuto") private var historyAuto = true
    @AppStorage("ravine.overview.historyCollapsed") private var historyCollapsed = false

    @Environment(\.palette) private var palette
    @Environment(\.shellEscape) private var shellEscape
    @Environment(\.shellState) private var shell

    var body: some View {
        let computers = store.projection?.computers ?? []
        let flags = OverviewFlags(store: store, gaps: gaps)
        @Bindable var bindableStore = store

        Group {
            if computers.isEmpty {
                emptyState
            } else {
                populatedOverview(flags: flags, categories: $bindableStore.historyCategories, computers: $bindableStore.historyComputers)
            }
        }
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .onChange(of: store.historyFilter, initial: true) { _, id in
            guard let id else { return }
            addComputerFilter(id)
            store.historyFilter = nil
        }
        .onChange(of: store.projection?.history) { _, _ in
            selectedEntryId = nil
            confirmingEntryId = nil
            crosshairOverride = nil
            checkpointStepIndex = -1
            chipOrder.removeAll { if case .computer = $0 { return true }; return false }
        }
        .onExitCommand { handleOverviewEscape() }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            RavineLogoMark(size: 44, isEmpty: true)
            Text("No computers yet")
                .font(RavineFonts.font(size: 17, weight: .semibold))
                .foregroundStyle(palette.ink)
            ActionButton(title: "New computer", symbol: "plus", role: .primary) {
                onOpenNewComputer()
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.e1, ignoresSafeAreaEdges: [])
    }

    private func populatedOverview(
        flags: OverviewFlags,
        categories: Binding<Set<HistoryCategory>>,
        computers: Binding<Set<UInt64>>
    ) -> some View {
        let allEntries = store.visibleHistory
        let shownEntries = HistoryQueryFilter.filter(
            entries: allEntries,
            displayKinds: displayKinds,
            categories: categories.wrappedValue,
            computers: computers.wrappedValue,
            query: searchQuery,
            computerName: computerName(_:)
        )
        let selected = selectedEntryId.flatMap { id in allEntries.first { $0.id == id } }
        let crossNs: Int64? = selected?.time.map(TimelineTime.ns) ?? crosshairOverride?.ns
        let crossComp: UInt64? = selected?.computer ?? crosshairOverride?.computer
        let suggestions = tagSuggestions(selectedComputers: computers.wrappedValue)
        let showsSuggestions = !historyCollapsed && searchFieldFocused && searchSuggestionsOpen && !suggestions.isEmpty

        let laneCount = (store.projection?.computers.count ?? 0) + store.actions.underWay.filter {
            switch $0.intent {
            case .setUpComputer, .forkComputer: true
            default: false
            }
        }.count

        return GeometryReader { geometry in
            let wantedHeight = liveDragHeight ?? (historyAuto
                ? OverviewSplit.autoHeight(laneCount: laneCount, total: geometry.size.height)
                : historyHeight)
            let shownHeight = OverviewSplit.height(wantedHeight, total: geometry.size.height)
            let paneHeight = historyCollapsed ? OverviewSplit.barHeight : (CGFloat(shownHeight) + OverviewSplit.barHeight)

            VStack(spacing: 0) {
                OverviewTimelineView(
                    store: store,
                    flags: flags,
                    gaps: gaps,
                    onOpenNewComputer: onOpenNewComputer,
                    crosshairNs: crossNs,
                    crosshairComputer: crossComp,
                    onClearCrosshair: {
                        selectedEntryId = nil
                        confirmingEntryId = nil
                        crosshairOverride = nil
                        checkpointStepIndex = -1
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                OverviewSplitDivider(collapsed: historyCollapsed) { translation in
                    let start = dragStartHeight ?? (historyCollapsed ? OverviewSplit.minHeight : shownHeight)
                    if dragStartHeight == nil { dragStartHeight = start }
                    let next = OverviewSplit.height(start - Double(translation), total: geometry.size.height)
                    if historyCollapsed, translation < -OverviewSplit.unfoldDistance { historyCollapsed = false }
                    if !historyCollapsed {
                        liveDragHeight = next
                    }
                } onEnd: {
                    if let committed = liveDragHeight {
                        historyAuto = false
                        historyHeight = committed
                    }
                    liveDragHeight = nil
                    dragStartHeight = nil
                } onToggle: {
                    historyCollapsed.toggle()
                }

                VStack(spacing: 0) {
                    OverviewHistoryHeaderBar(
                        store: store,
                        totalCount: allEntries.count,
                        shownCount: shownEntries.count,
                        latestEntry: allEntries.first,
                        collapsed: $historyCollapsed,
                        chips: activeChips(categories: categories.wrappedValue, computers: computers.wrappedValue),
                        searchQuery: $searchQuery,
                        searchFocused: $searchFieldFocused,
                        onRemoveChip: removeChip(_:),
                        onBackspaceEmpty: removeLastChip,
                        onSubmitSearch: {
                            if let first = suggestions.first {
                                applySuggestion(first)
                            }
                        },
                        onEscapeSearch: {
                            searchSuggestionsOpen = false
                            searchFieldFocused = false
                        },
                        computerName: computerName(_:)
                    )

                    if !historyCollapsed {
                        OverviewHistoryView(
                            store: store,
                            categories: categories.wrappedValue,
                            computers: computers.wrappedValue,
                            displayKinds: displayKinds,
                            searchQuery: searchQuery,
                            selectedEntryId: Binding(
                                get: { selectedEntryId },
                                set: { next in
                                    selectedEntryId = next
                                    if next != nil { crosshairOverride = nil }
                                }
                            ),
                            confirmingEntryId: $confirmingEntryId
                        )
                        .frame(maxHeight: .infinity)
                    }
                }
                .frame(height: paneHeight, alignment: .top)
                .clipped()
                .background(palette.e1, ignoresSafeAreaEdges: [])
                .ravineAnimation(Motion.dock, value: historyCollapsed)
                .overlay(alignment: .topTrailing) {
                    if showsSuggestions {
                        let estimatedHeight = CGFloat(suggestions.count) * DesignTokens.Layout.rowHeight + 10
                        let openUpward = CGFloat(shownHeight) < estimatedHeight + 12
                        HistoryTagSuggestionsOverlay(suggestions: suggestions) { item in
                            applySuggestion(item)
                        }
                        .padding(.trailing, 10)
                        .offset(y: openUpward ? -(estimatedHeight + 4) : (OverviewSplit.barHeight + 2))
                        .transition(PanelFade())
                        .zIndex(10)
                    }
                }
            }
        }
        .background(
            OverviewKeyboardMonitor(
                isEnabled: (shell.map { $0.overlay == .none } ?? true) && shell?.pendingConfirmation == nil,
                canHandleEscape: searchSuggestionsOpen || confirmingEntryId != nil || selectedEntryId != nil || crosshairOverride != nil,
                canConfirmRestore: confirmingEntryId != nil,
                onMoveHistory: { delta in moveHistory(delta: delta, shown: shownEntries) },
                onStepCheckpoints: { delta in stepCheckpoints(delta: delta, allHistory: allEntries) },
                onOpenSelected: {
                    if let selected { HistoryRowOpen.open(selected, in: store, shell: shell) }
                },
                onConfirmRestore: {
                    confirmInlineRestore(in: allEntries)
                },
                onEscape: { handleOverviewEscape() }
            )
        )
        .onChange(of: searchFieldFocused) { _, focused in
            searchSuggestionsOpen = focused
        }
        .onChange(of: searchQuery) { _, _ in
            if searchFieldFocused { searchSuggestionsOpen = true }
        }
        .onChange(of: selected == nil) { _, gone in
            if gone, selectedEntryId != nil { selectedEntryId = nil }
        }
    }

    // MARK: - Tag filter state

    private func computerName(_ id: UInt64) -> String {
        store.projection?.computer(id)?.name
            ?? store.observedComputerNames[id]
            ?? store.historyComputerNames[id]
            ?? "Computer #\(id)"
    }

    private func activeChips(categories: Set<HistoryCategory>, computers: Set<UInt64>) -> [HistoryFilterChip] {
        var result: [HistoryFilterChip] = []
        var seen = Set<HistoryFilterChip>()
        for chip in chipOrder {
            switch chip {
            case .kind(let k) where displayKinds.contains(k):
                if seen.insert(chip).inserted { result.append(chip) }
            case .category(let cat) where categories.contains(cat):
                if seen.insert(chip).inserted { result.append(chip) }
            case .computer(let id) where computers.contains(id):
                if seen.insert(chip).inserted { result.append(chip) }
            default:
                break
            }
        }
        for k in HistoryDisplayKind.allCases where displayKinds.contains(k) {
            let chip = HistoryFilterChip.kind(k)
            if seen.insert(chip).inserted { result.append(chip) }
        }
        for cat in HistoryCategory.allCases where categories.contains(cat) {
            let chip = HistoryFilterChip.category(cat)
            if seen.insert(chip).inserted { result.append(chip) }
        }
        for id in computers.sorted() {
            let chip = HistoryFilterChip.computer(id)
            if seen.insert(chip).inserted { result.append(chip) }
        }
        return result
    }

    private func tagSuggestions(selectedComputers: Set<UInt64>) -> [HistoryTagSuggestion] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var items: [HistoryTagSuggestion] = []
        for kind in HistoryDisplayKind.allCases where !displayKinds.contains(kind) {
            if needle.isEmpty || kind.rawValue.lowercased().contains(needle) {
                items.append(.kind(kind))
            }
        }
        for comp in store.historyFilterComputers where !selectedComputers.contains(comp.id) {
            if needle.isEmpty || comp.name.lowercased().contains(needle) {
                items.append(.computer(id: comp.id, name: comp.name))
            }
        }
        return Array(items.prefix(8))
    }

    private func applySuggestion(_ suggestion: HistoryTagSuggestion) {
        switch suggestion {
        case .kind(let kind):
            displayKinds.insert(kind)
            chipOrder.removeAll { $0 == .kind(kind) }
            chipOrder.append(.kind(kind))
        case .computer(let id, _):
            addComputerFilter(id)
        }
        searchQuery = ""
        searchSuggestionsOpen = false
        searchFieldFocused = true
    }

    private func addComputerFilter(_ id: UInt64) {
        store.historyComputers.insert(id)
        chipOrder.removeAll { $0 == .computer(id) }
        chipOrder.append(.computer(id))
    }

    private func removeChip(_ chip: HistoryFilterChip) {
        switch chip {
        case .kind(let k): displayKinds.remove(k)
        case .category(let cat): store.historyCategories.remove(cat)
        case .computer(let id): store.historyComputers.remove(id)
        }
        chipOrder.removeAll { $0 == chip }
    }

    private func removeLastChip() {
        let chips = activeChips(categories: store.historyCategories, computers: store.historyComputers)
        guard let last = chips.last else { return }
        removeChip(last)
    }

    // MARK: - Keyboard navigation

    private func moveHistory(delta: Int, shown: [HistoryEntry]) {
        guard !shown.isEmpty else { return }
        let idx = shown.firstIndex { $0.id == selectedEntryId }
        let nextIndex: Int
        if let idx {
            nextIndex = min(max(idx + delta, 0), shown.count - 1)
        } else {
            nextIndex = delta > 0 ? 0 : shown.count - 1
        }
        selectedEntryId = shown[nextIndex].id
        crosshairOverride = nil
    }

    private func stepCheckpoints(delta: Int, allHistory: [HistoryEntry]) {
        var all: [(computerId: UInt64, row: CheckpointRow)] = []
        for comp in store.fleetSummary.computers {
            for cp in store.checkpointsByComputer[comp.id]?.value ?? [] {
                all.append((comp.id, cp))
            }
        }
        all.sort { ($0.row.createdAtNs, $0.row.id) < ($1.row.createdAtNs, $1.row.id) }
        guard !all.isEmpty else { return }
        let next: Int = if checkpointStepIndex < 0 {
            delta > 0 ? 0 : all.count - 1
        } else {
            min(max(checkpointStepIndex + delta, 0), all.count - 1)
        }
        checkpointStepIndex = next
        let picked = all[next]
        if let match = allHistory.first(where: {
            $0.computer == picked.computerId && HistoryRowOpen.checkpointId(of: $0) == picked.row.id
        }) {
            selectedEntryId = match.id
            crosshairOverride = nil
        } else {
            selectedEntryId = nil
            crosshairOverride = (picked.row.createdAtNs, picked.computerId)
        }
    }

    private func confirmInlineRestore(in allEntries: [HistoryEntry]) {
        guard let id = confirmingEntryId,
              let entry = allEntries.first(where: { $0.id == id }),
              let revert = entry.revert,
              case .restoreCheckpoint(let computerId, let checkpointId) = revert.call,
              store.connectionState.isLive,
              store.actions[revert.action.key] == nil,
              !store.computerIsHeld(computerId)
        else { return }
        let pinnedHistory = revert.history
        confirmingEntryId = nil
        _ = store.submit(.restoreCheckpoint(computer: computerId, checkpoint: checkpointId), history: pinnedHistory)
    }

    private func handleOverviewEscape() {
        if searchSuggestionsOpen {
            searchSuggestionsOpen = false
        } else if confirmingEntryId != nil {
            confirmingEntryId = nil
        } else if selectedEntryId != nil || crosshairOverride != nil {
            selectedEntryId = nil
            crosshairOverride = nil
            checkpointStepIndex = -1
        } else {
            shellEscape()
        }
    }
}

// MARK: - 32pt History Header Bar & Tag Suggestions

private enum HistoryTagSuggestion: Hashable, Identifiable {
    case kind(HistoryDisplayKind)
    case computer(id: UInt64, name: String)

    var id: String {
        switch self {
        case .kind(let k): "sug-k-\(k.rawValue)"
        case .computer(let id, _): "sug-c-\(id)"
        }
    }

    var prefix: String {
        switch self {
        case .kind: "kind"
        case .computer: "computer"
        }
    }

    var value: String {
        switch self {
        case .kind(let k): k.rawValue
        case .computer(_, let name): name
        }
    }
}

private struct OverviewHistoryHeaderBar: View {
    let store: RavineStore
    let totalCount: Int
    let shownCount: Int
    let latestEntry: HistoryEntry?
    @Binding var collapsed: Bool
    let chips: [HistoryFilterChip]
    @Binding var searchQuery: String
    var searchFocused: FocusState<Bool>.Binding
    let onRemoveChip: @MainActor (HistoryFilterChip) -> Void
    let onBackspaceEmpty: @MainActor () -> Void
    let onSubmitSearch: @MainActor () -> Void
    let onEscapeSearch: @MainActor () -> Void
    let computerName: (UInt64) -> String

    @State private var chevHovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        let countText = shownCount == totalCount ? "\(totalCount)" : "\(shownCount) of \(totalCount)"

        HStack(spacing: 8) {
            Button {
                collapsed.toggle()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
                    .ravineAnimation(Motion.select, value: collapsed)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous).fill(chevHovered ? palette.e3 : .clear))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { chevHovered = $0 }
            .help(collapsed ? "Show History" : "Fold History")
            .accessibilityLabel(collapsed ? "Show History" : "Fold History")

            Text("History")
                .font(.ravine(.body, weight: .semibold))
                .foregroundStyle(palette.ink)

            Text(verbatim: countText)
                .font(RavineFonts.monoFont(size: 12))
                .monospacedDigit()
                .foregroundStyle(palette.ink3)

            if collapsed {
                if let summary = foldedSummary {
                    Text(verbatim: summary)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            } else {
                if store.historyIsPartial {
                    StatusBadge(text: "May be incomplete", mono: false)
                        .help("History may be missing some entries")
                }

                Spacer(minLength: 8)

                if !chips.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(chips) { chip in
                            HistoryFilterChipPill(
                                chip: chip,
                                computerName: computerName
                            ) {
                                onRemoveChip(chip)
                            }
                        }
                    }
                }

                HistorySearchBox(
                    query: $searchQuery,
                    focused: searchFocused,
                    onBackspaceEmpty: onBackspaceEmpty,
                    onSubmit: onSubmitSearch,
                    onEscape: onEscapeSearch
                )
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .frame(height: OverviewSplit.barHeight)
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
    }

    private var foldedSummary: String? {
        guard let last = latestEntry else { return nil }
        let timeStr: String = if let t = last.time {
            WorkbenchFormat.clock(ns: TimelineTime.ns(t))
        } else {
            "recent"
        }
        if let cid = last.computer {
            return "· last \(timeStr) · \(computerName(cid)) · \(last.title)"
        }
        return "· last \(timeStr) · \(last.title)"
    }
}

private struct HistoryFilterChipPill: View {
    let chip: HistoryFilterChip
    let computerName: (UInt64) -> String
    let onRemove: @MainActor () -> Void

    @State private var xHovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        let key: String
        let val: String
        switch chip {
        case .kind(let k):
            key = "kind"
            val = k.rawValue
        case .category(let cat):
            key = "kind"
            val = cat.title
        case .computer(let id):
            key = "computer"
            val = computerName(id)
        }

        return HStack(spacing: 4) {
            Text(verbatim: key)
                .font(RavineFonts.font(size: 11.5))
                .foregroundStyle(palette.ink3)
            Text(verbatim: val)
                .font(RavineFonts.font(size: 11.5, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(xHovered ? palette.ink : palette.ink3)
                    .frame(width: 14, height: 14)
                    .background(Circle().fill(xHovered ? palette.e4 : .clear))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { xHovered = $0 }
            .accessibilityLabel("Remove \(val)")
        }
        .padding(.leading, 7)
        .padding(.trailing, 4)
        .frame(height: 20)
        .background {
            MachinedBackground(fill: palette.e3, layers: palette.shadow(.lip), radius: 10)
        }
        .fixedSize()
    }
}

private struct HistorySearchBox: View {
    @Binding var query: String
    var focused: FocusState<Bool>.Binding
    let onBackspaceEmpty: @MainActor () -> Void
    let onSubmit: @MainActor () -> Void
    let onEscape: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Filter by kind, computer or text")
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $query)
                    .textFieldStyle(.plain)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused(focused)
                    .onSubmit { onSubmit() }
                    .onKeyPress(.delete) {
                        guard query.isEmpty else { return .ignored }
                        onBackspaceEmpty()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        onEscape()
                        return .handled
                    }
                    .accessibilityLabel("Filter by kind, computer or text")
            }
        }
        .padding(.horizontal, 8)
        .frame(width: 220, height: 24)
        .background {
            MachinedBackground(fill: palette.e0, layers: palette.shadow(.recess), radius: Metrics.Radius.control)
        }
        .overlay {
            if focused.wrappedValue {
                shape.strokeBorder(palette.clay, lineWidth: 1.5)
            }
        }
        .contentShape(shape)
        .onTapGesture { focused.wrappedValue = true }
    }
}

private struct HistoryTagSuggestionsOverlay: View {
    let suggestions: [HistoryTagSuggestion]
    let onPick: @MainActor (HistoryTagSuggestion) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        MachinedMenuSurface(minWidth: 220) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, item in
                ShellRow(highlighted: index == 0, radius: Metrics.Radius.badge, horizontalPadding: 9) {
                    onPick(item)
                } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: item.prefix)
                            .font(RavineFonts.monoFont(size: 11.5))
                            .foregroundStyle(palette.ink3)
                            .frame(width: 62, alignment: .leading)
                        Text(verbatim: item.value)
                            .font(RavineFonts.font(size: 12.5))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(height: DesignTokens.Layout.rowHeight)
                }
            }
        }
        .frame(width: 220)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.Radius.popover, style: .continuous))
        .machinedPopover()
    }
}

// MARK: - Overview Keyboard Monitor

/// Window-local keyboard navigation for Overview when no text field or overlay holds focus:
/// `↑/↓` & `j/k` step History + Clay crosshair, `←/→` & `h/l` step checkpoints, `↩` opens
/// selected History entry, `Esc` clears crosshair/selection.
private struct OverviewKeyboardMonitor: NSViewRepresentable {
    let isEnabled: Bool
    let canHandleEscape: Bool
    let canConfirmRestore: Bool
    let onMoveHistory: @MainActor (Int) -> Void
    let onStepCheckpoints: @MainActor (Int) -> Void
    let onOpenSelected: @MainActor () -> Void
    let onConfirmRestore: @MainActor () -> Void
    let onEscape: @MainActor () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        update(view)
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        update(view)
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.removeMonitor()
    }

    private func update(_ view: MonitorView) {
        view.isActive = isEnabled
        view.canHandleEscape = canHandleEscape
        view.canConfirmRestore = canConfirmRestore
        view.onMoveHistory = onMoveHistory
        view.onStepCheckpoints = onStepCheckpoints
        view.onOpenSelected = onOpenSelected
        view.onConfirmRestore = onConfirmRestore
        view.onEscape = onEscape
    }

    final class MonitorView: NSView {
        var isActive = true
        var canHandleEscape = false
        var canConfirmRestore = false
        var onMoveHistory: (@MainActor (Int) -> Void)?
        var onStepCheckpoints: (@MainActor (Int) -> Void)?
        var onOpenSelected: (@MainActor () -> Void)?
        var onConfirmRestore: (@MainActor () -> Void)?
        var onEscape: (@MainActor () -> Void)?
        nonisolated(unsafe) private var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive, let window = self.window, window.isKeyWindow, event.window === window,
                      !ShellEscapeMonitor.hasVisiblePopoverOrSheet(on: window)
                else { return event }

                let mods = event.modifierFlags.intersection([.command, .option, .control])
                if event.keyCode == UInt16(kVK_Return), mods == .command, self.canConfirmRestore {
                    self.onConfirmRestore?()
                    return nil
                }

                guard !Self.isTypingInField(window), mods.isEmpty else { return event }

                switch event.keyCode {
                case UInt16(kVK_Escape):
                    guard self.canHandleEscape else { return event }
                    self.onEscape?(); return nil
                case UInt16(kVK_DownArrow):
                    self.onMoveHistory?(1); return nil
                case UInt16(kVK_UpArrow):
                    self.onMoveHistory?(-1); return nil
                case UInt16(kVK_RightArrow):
                    self.onStepCheckpoints?(1); return nil
                case UInt16(kVK_LeftArrow):
                    self.onStepCheckpoints?(-1); return nil
                case UInt16(kVK_Return):
                    self.onOpenSelected?(); return nil
                default:
                    break
                }

                switch event.charactersIgnoringModifiers?.lowercased() {
                case "j":
                    self.onMoveHistory?(1); return nil
                case "k":
                    self.onMoveHistory?(-1); return nil
                case "l":
                    self.onStepCheckpoints?(1); return nil
                case "h":
                    self.onStepCheckpoints?(-1); return nil
                default:
                    return event
                }
            }
        }

        private static func isTypingInField(_ window: NSWindow) -> Bool {
            let responder = window.firstResponder
            return responder is NSTextView || responder is NSTextField
        }

        fileprivate func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

// MARK: - Split & Divider

/// How tall History is below the timeline: as the owner left it, held so the timeline keeps
/// room for lanes and History for several rows.
enum OverviewSplit {
    static let defaultHeight: Double = 260
    static let minHeight: Double = 120
    static let minTimeline: Double = 160
    static let barHeight: CGFloat = 32
    static let dividerHeight: CGFloat = 7
    static let unfoldDistance: CGFloat = 24

    static func height(_ wanted: Double, total: CGFloat) -> Double {
        let room = Double(total) - minTimeline - Double(barHeight + dividerHeight)
        let high = max(minHeight, room)
        return min(max(wanted.isFinite ? wanted : defaultHeight, minHeight), high)
    }

    /// Initial workbench `sizeHist()` height so History fills the slack below a small fleet
    /// (32%..62% of Overview height) until the user drags the divider manually.
    static func autoHeight(laneCount: Int, total: CGFloat) -> Double {
        let lanesH = Double(max(laneCount, 1)) * Double(TimelineLayout.laneHeight)
            + Double(TimelineLayout.axisBarHeight) + 16
        let totalHist = Double(total) - lanesH - Double(dividerHeight)
        let minTotal = max(140.0, Double(total) * 0.32)
        let maxTotal = max(minTotal, Double(total) * 0.62)
        let clampedTotal = min(max(totalHist, minTotal), maxTotal)
        return height(clampedTotal - Double(barHeight), total: total)
    }
}

/// 7pt draggable divider matching `.divider` in `design/workbench/index.html`:
/// centered 1px `line2` hairline brightening to `ink3` on hover, `row-resize` cursor,
/// double-click toggles History fold.
private struct OverviewSplitDivider: View {
    let collapsed: Bool
    let onDrag: @MainActor (CGFloat) -> Void
    let onEnd: @MainActor () -> Void
    let onToggle: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        ZStack {
            palette.e1
            Rectangle()
                .fill(hovering ? palette.ink3 : palette.line2)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
        .frame(height: OverviewSplit.dividerHeight)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { onDrag($0.translation.height) }
                .onEnded { _ in onEnd() })
        .onTapGesture(count: 2) { onToggle() }
        .ravineAnimation(Motion.hover, value: hovering)
        .help("Drag to resize · double-click to fold")
        .accessibilityElement()
        .accessibilityLabel("History divider")
        .accessibilityValue(collapsed ? "Hidden" : "Shown")
        .accessibilityAction(named: collapsed ? "Show History" : "Hide History") { onToggle() }
    }
}

// MARK: - Layout, Gaps, Flags & Shared Types

enum OverviewLayout {
    static let barHeight: CGFloat = 36
    static let gutter: CGFloat = 14
    static let askRowHeight: CGFloat = 40
    static let visibleAsks = 3
}

@MainActor
final class OverviewGapIndex {
    private struct Key: Equatable {
        let feed: ObjectIdentifier
        let version: UInt64
    }

    private var cache: [UInt64: (key: Key, times: [Int64])] = [:]

    func gaps(_ computer: UInt64, in store: RavineStore) -> [Int64] {
        let feed = store.feed(computer)
        let key = Key(feed: ObjectIdentifier(feed), version: feed.logVersion)
        if let hit = cache[computer], hit.key == key { return hit.times }
        let times = feed.log.lines.filter { EpistemicClassifier.classify(recordLine: $0) == .gap }.map(\.timeNs)
        cache[computer] = (key, times)
        return times
    }
}

struct OverviewFlags: Equatable {
    private(set) var reasons: [UInt64: String] = [:]

    @MainActor
    init(store: RavineStore, gaps: OverviewGapIndex) {
        guard let p = store.projection else { return }
        let waiting = Set(p.links.map(\.computer))
        let unknown = Set(store.actions.underWay.filter(\.isUnknown).compactMap(\.key.computer))
        for c in p.computers {
            if waiting.contains(c.id) {
                reasons[c.id] = "A link waits"
            } else if store.recordVerifyByComputer[c.id]?.value?.ok == false {
                reasons[c.id] = "The record did not check"
            } else if !gaps.gaps(c.id, in: store).isEmpty {
                reasons[c.id] = "Gap in the record"
            } else if unknown.contains(c.id) {
                reasons[c.id] = "An action's outcome is unknown"
            }
        }
    }

    var isEmpty: Bool { reasons.isEmpty }
    var count: Int { reasons.count }

    func reason(_ computer: UInt64) -> String? { reasons[computer] }
}

/// The answer to one link as every view of it shows it, read from the store. Shared by the
/// window's waiting asks strip and the menu bar panel.
struct LinkAnswer: Equatable {
    let underWay: UserAction.Kind?
    let problem: String?

    @MainActor
    init(store: RavineStore, link: UInt64) {
        underWay = store.actions[.link(link)]?.kind
        problem = store.lastProblem(.link(link))
    }

    func isDisabled(live: Bool) -> Bool { underWay != nil || !live }
}

/// A computer History can be narrowed to. `state` is nil for a computer that was dropped.
struct HistoryFilterComputer: Identifiable, Hashable {
    let id: UInt64
    let name: String
    let state: ComputerState?
}

extension RavineStore {
    /// The computers History can be narrowed to: those there are, in the order of their tabs,
    /// then each dropped one History still names, those dropped before the app started too.
    var historyFilterComputers: [HistoryFilterComputer] {
        let byId = Dictionary((projection?.computers ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var list = peerTabOrder.compactMap { id in
            byId[id].map { HistoryFilterComputer(id: id, name: $0.name, state: $0.state) }
        }
        let listed = Set(list.map(\.id))
        var gone = Set(observedComputerNames.keys)
        gone.formUnion(historyEntries.compactMap(\.computer))
        list += gone.filter { byId[$0] == nil && !listed.contains($0) }.sorted().map { id in
            HistoryFilterComputer(
                id: id, name: observedComputerNames[id] ?? historyComputerNames[id] ?? "Computer #\(id)", state: nil)
        }
        return list
    }
}

struct OverviewRowButtonStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 0
    var concentric = false

    func makeBody(configuration: Configuration) -> some View {
        OverviewRowButtonBody(configuration: configuration, selected: selected, radius: radius, concentric: concentric)
    }
}

private struct OverviewRowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    let radius: CGFloat
    let concentric: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        if concentric {
            if #available(macOS 26, *) {
                let shape = ConcentricRectangle(corners: .concentric(minimum: .fixed(radius)), isUniform: true)
                row(shape) {
                    shape
                        .stroke(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                        .padding(Metrics.focusRingWidth / 2)
                }
            } else {
                rounded
            }
        } else {
            rounded
        }
    }

    private var rounded: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return row(shape) {
            shape.strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
        }
    }

    private func row<S: Shape, Ring: View>(_ shape: S, @ViewBuilder ring: () -> Ring) -> some View {
        configuration.label
            .background(shape.fill(fill))
            .overlay {
                ring()
                    .opacity(isEnabled && isFocused && KeyboardFocusTracker.shared.isKeyboardNavigating ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .ravineAnimation(Motion.hover, value: hovering)
    }

    private var fill: Color {
        if configuration.isPressed || selected { return palette.activeFill }
        return isEnabled && hovering ? palette.hover : .clear
    }
}

struct OverviewPopoverSurface: ViewModifier {
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.background(palette.e3.padding(-40))
    }
}

extension View {
    func overviewPopoverSurface() -> some View {
        modifier(OverviewPopoverSurface())
    }
}
