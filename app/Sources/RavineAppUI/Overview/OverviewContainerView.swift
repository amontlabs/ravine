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

    @State private var selectedEntryId: HistoryEntry.ID?
    @State private var confirmingEntryId: HistoryEntry.ID?
    /// The restore sent from the question asked. Kept here: its row offers none while the restore runs, and
    /// may offer it again long after.
    @State private var restoreSent: Submission?
    /// The entry whose question to restore can be seen.
    @State private var seenQuestion: HistoryEntry.ID?
    @State private var sightRequest: HistorySightRequest?
    @State private var crosshairOverride: (ns: Int64, computer: UInt64)?
    /// The checkpoint the arrow keys stopped at last.
    @State private var steppedCheckpoint: OverviewCheckpointStep.Stop?
    @State private var displayKinds: Set<HistoryDisplayKind> = []
    @State private var chipOrder: [HistoryFilterChip] = []
    @State private var searchQuery = ""
    @State private var searchSuggestionsOpen = false
    @FocusState private var searchFieldFocused: Bool

    @AppStorage("ravine.overview.historyHeight") private var historyHeight: Double = OverviewSplit.defaultHeight
    @AppStorage("ravine.overview.historyAuto") private var historyAuto = true
    @AppStorage("ravine.overview.historyCollapsed") private var historyCollapsed = false

    @Environment(\.palette) private var palette
    @Environment(\.shellEscape) private var shellEscape
    @Environment(\.shellState) private var shell

    var body: some View {
        let computers = store.projection?.computers ?? []
        @Bindable var bindableStore = store

        Group {
            if computers.isEmpty {
                emptyState
            } else {
                populatedOverview(categories: $bindableStore.historyCategories, computers: $bindableStore.historyComputers)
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
            steppedCheckpoint = nil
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
            computerName: store.historyName(_:)
        )
        let isFiltered = !displayKinds.isEmpty || !categories.wrappedValue.isEmpty || !computers.wrappedValue.isEmpty
            || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.historyFilter != nil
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

        let timelinePane = OverviewTimelineView(
            store: store,
            onOpenNewComputer: onOpenNewComputer,
            crosshairNs: crossNs,
            crosshairComputer: crossComp,
            onClearCrosshair: {
                selectedEntryId = nil
                confirmingEntryId = nil
                crosshairOverride = nil
                steppedCheckpoint = nil
            }
        )

        let historyPane = VStack(spacing: 0) {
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
                computerName: store.historyName(_:)
            )

            if !historyCollapsed {
                OverviewHistoryView(
                    store: store,
                    entries: shownEntries,
                    isFiltered: isFiltered,
                    selectedEntryId: Binding(
                        get: { selectedEntryId },
                        set: { next in
                            selectedEntryId = next
                            if next != nil { crosshairOverride = nil }
                        }
                    ),
                    confirmingEntryId: $confirmingEntryId,
                    restoreSent: $restoreSent,
                    seenQuestion: $seenQuestion,
                    sightRequest: sightRequest
                )
                .frame(maxHeight: .infinity)
            }
        }

        let monitorEnabled = (shell.map { $0.overlay == .none } ?? true) && shell?.pendingConfirmation == nil
        let canHandleEscape = searchSuggestionsOpen || confirmingEntryId != nil || selectedEntryId != nil || crosshairOverride != nil
        let canConfirmRestore = confirmingEntryId != nil

        return OverviewSplitStage(
            laneCount: laneCount,
            historyHeight: $historyHeight,
            historyAuto: $historyAuto,
            historyCollapsed: $historyCollapsed,
            suggestions: showsSuggestions ? suggestions : [],
            onApplySuggestion: applySuggestion(_:),
            top: timelinePane,
            bottom: historyPane
        )
        .background(
            WindowKeyEventMonitor(isEnabled: monitorEnabled) { event, window in
                guard !WindowKeyEventMonitor.hasVisiblePopoverOrSheet(on: window) else { return false }
                let mods = event.modifierFlags.intersection([.command, .option, .control])
                if event.keyCode == UInt16(kVK_Return), mods == .command, canConfirmRestore {
                    answerInlineRestore(all: allEntries, shown: shownEntries)
                    return true
                }
                guard !WindowKeyEventMonitor.isTypingInField(window), mods.isEmpty else { return false }
                switch event.keyCode {
                case UInt16(kVK_Escape):
                    guard canHandleEscape else { return false }
                    handleOverviewEscape(); return true
                case UInt16(kVK_DownArrow):
                    moveHistory(delta: 1, shown: shownEntries); return true
                case UInt16(kVK_UpArrow):
                    moveHistory(delta: -1, shown: shownEntries); return true
                case UInt16(kVK_RightArrow):
                    stepCheckpoints(delta: 1, allHistory: allEntries); return true
                case UInt16(kVK_LeftArrow):
                    stepCheckpoints(delta: -1, allHistory: allEntries); return true
                case UInt16(kVK_Return):
                    if let selected { HistoryRowOpen.open(selected, in: store, shell: shell) }
                    return true
                default:
                    break
                }
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "j": moveHistory(delta: 1, shown: shownEntries); return true
                case "k": moveHistory(delta: -1, shown: shownEntries); return true
                case "l": stepCheckpoints(delta: 1, allHistory: allEntries); return true
                case "h": stepCheckpoints(delta: -1, allHistory: allEntries); return true
                default: return false
                }
            }
        )
        .onChange(of: searchFieldFocused) { _, focused in
            searchSuggestionsOpen = focused
        }
        .onChange(of: searchQuery) { _, _ in
            if searchFieldFocused { searchSuggestionsOpen = true }
        }
        .onChange(of: OverviewInlineRestore.isAnswered(store.sent(restoreSent))) { _, answered in
            if answered { confirmingEntryId = nil }
        }
        .onChange(of: confirmingEntryId) { restoreSent = nil }
        .onChange(of: selected == nil) { _, gone in
            if gone, selectedEntryId != nil { selectedEntryId = nil }
        }
    }

    // MARK: - Tag filter state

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
        let stops = store.fleetSummary.computers.flatMap { computer in
            (store.checkpointsByComputer[computer.id]?.value ?? []).map {
                OverviewCheckpointStep.Stop(computer: computer.id, checkpoint: $0.id, ns: $0.createdAtNs)
            }
        }
        guard let next = OverviewCheckpointStep.next(from: steppedCheckpoint, delta: delta, in: stops) else { return }
        steppedCheckpoint = next
        if let match = OverviewCheckpointStep.entry(for: next, in: allHistory, current: store.projection?.history) {
            selectedEntryId = match.id
            crosshairOverride = nil
        } else {
            selectedEntryId = nil
            crosshairOverride = (next.ns, next.computer)
        }
    }

    /// Restores the checkpoint whose confirmation is on screen.
    private func answerInlineRestore(all: [HistoryEntry], shown: [HistoryEntry]) {
        switch OverviewInlineRestore.answer(confirmingEntryId, in: all, shown: shown, seen: historyCollapsed ? nil : seenQuestion) {
        case .restore(let computerId, let checkpointId, let revert):
            guard store.connectionState.isLive, store.actions[revert.action.key] == nil, !store.computerIsHeld(computerId)
            else { return }
            confirmingEntryId = nil
            _ = store.submit(.restoreCheckpoint(computer: computerId, checkpoint: checkpointId), history: revert.history)
        case .bringIntoSight(let id):
            if !shown.contains(where: { $0.id == id }) { clearFilters() }
            historyCollapsed = false
            sightRequest = HistorySightRequest(entry: id)
        case .nothing:
            break
        }
    }

    private func clearFilters() {
        searchQuery = ""
        displayKinds = []
        store.historyCategories = []
        store.historyComputers = []
        chipOrder = []
    }

    private func handleOverviewEscape() {
        if searchSuggestionsOpen {
            searchSuggestionsOpen = false
        } else if confirmingEntryId != nil {
            confirmingEntryId = nil
        } else if selectedEntryId != nil || crosshairOverride != nil {
            selectedEntryId = nil
            crosshairOverride = nil
            steppedCheckpoint = nil
        } else {
            shellEscape()
        }
    }
}

/// Asks History to scroll to an entry. Each asking is its own, for an entry scrolled away again.
struct HistorySightRequest: Equatable {
    let entry: HistoryEntry.ID
    private let asking = UUID()

    init(entry: HistoryEntry.ID) { self.entry = entry }
}

/// The restore a row of History asks to confirm.
enum OverviewInlineRestore {
    /// Whether the restore sent from a question ended done: the question is then answered for good. One
    /// that failed is asked again, with why.
    static func isAnswered(_ sent: SentAction?) -> Bool { sent?.isDone == true }

    /// The restore the entry `id` can ask to confirm.
    private static func asked(
        _ id: HistoryEntry.ID, in all: [HistoryEntry]
    ) -> (computer: UInt64, checkpoint: UInt64, revert: HistoryRevertAction)? {
        guard let revert = all.first(where: { $0.id == id })?.revert,
              case .restoreCheckpoint(let computer, let checkpoint) = revert.call
        else { return nil }
        return (computer, checkpoint, revert)
    }

    /// What ⌘↩ does about the question asked: it answers one that can be seen, since the question
    /// names the checkpoint and the computer, and brings any other into sight.
    enum Answer: Equatable {
        case restore(computer: UInt64, checkpoint: UInt64, HistoryRevertAction)
        case bringIntoSight(HistoryEntry.ID)
        case nothing
    }

    /// `shown` are the entries the search and the filters let through, `seen` the one whose question
    /// is on screen.
    static func answer(_ id: HistoryEntry.ID?, in all: [HistoryEntry], shown: [HistoryEntry], seen: HistoryEntry.ID?) -> Answer {
        guard let id, let question = asked(id, in: all) else { return .nothing }
        guard seen == id, shown.contains(where: { $0.id == id }) else { return .bringIntoSight(id) }
        return .restore(computer: question.computer, checkpoint: question.checkpoint, question.revert)
    }
}

// MARK: - Stepping through checkpoints

/// The checkpoints of every computer on Overview, stepped through from the keyboard by time.
enum OverviewCheckpointStep {
    struct Stop: Equatable {
        let computer: UInt64
        let checkpoint: UInt64
        let ns: Int64

        fileprivate var order: (Int64, UInt64, UInt64) { (ns, checkpoint, computer) }
    }

    /// The stop `delta` after `current`, or before it, held at both ends. With no current stop it
    /// is the first or the last; from one that is gone, the nearest on that side of its moment.
    static func next(from current: Stop?, delta: Int, in stops: [Stop]) -> Stop? {
        let stops = stops.sorted { $0.order < $1.order }
        guard let current else { return delta > 0 ? stops.first : stops.last }
        if let at = stops.firstIndex(where: { $0.computer == current.computer && $0.checkpoint == current.checkpoint }) {
            return stops[min(max(at + delta, 0), stops.count - 1)]
        }
        return delta > 0
            ? stops.first { $0.order > current.order } ?? stops.last
            : stops.last { $0.order < current.order } ?? stops.first
    }

    /// The entry of the history shown in which this checkpoint was taken. Later restores to it name
    /// it too, and an earlier history may hold a checkpoint of the same number.
    static func entry(for stop: Stop, in history: [HistoryEntry], current: String?) -> HistoryEntry? {
        history.first {
            $0.category == .checkpoint && $0.computer == stop.computer
                && HistoryRowOpen.matchesHistory($0, current: current) && HistoryRowOpen.checkpointId(of: $0) == stop.checkpoint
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

struct OverviewHistoryHeaderBar: View {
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
                .fixedSize()

            Text(verbatim: countText)
                .font(RavineFonts.monoFont(size: 12))
                .monospacedDigit()
                .foregroundStyle(palette.ink3)
                .fixedSize()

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
                    // Any number of them in the room there is: the last picked stays in sight.
                    ViewThatFits(in: .horizontal) {
                        chipRow
                        ScrollView(.horizontal) { chipRow }
                            .scrollIndicators(.never)
                            .defaultScrollAnchor(.trailing)
                    }
                    .layoutPriority(1)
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
        // As wide as the pane, whatever it holds: a wider bar would widen the timeline above it too.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: OverviewSplit.barHeight)
        .background(palette.e1, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Hairline().allowsHitTesting(false) }
    }

    private var chipRow: some View {
        HStack(spacing: 4) {
            ForEach(chips) { chip in
                HistoryFilterChipPill(chip: chip, computerName: computerName) { onRemoveChip(chip) }
            }
        }
    }

    private var foldedSummary: String? {
        guard let last = latestEntry else { return nil }
        let timeStr: String = if let t = last.time {
            WorkbenchFormat.moment(ns: TimelineTime.ns(t))
        } else {
            "recent"
        }
        if let cid = last.computer {
            return "· last \(timeStr) · \(store.historyName(cid)) · \(last.title)"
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

    var body: some View {
        RavineTextField(
            placeholder: "Filter by kind, computer or text",
            text: $query,
            compact: true,
            height: 24,
            symbol: "magnifyingglass",
            showsClearButton: true,
            externalFocus: focused,
            onDeleteWhenEmpty: onBackspaceEmpty,
            onEscape: { onEscape(); return true },
            onSubmit: onSubmit
        )
        .frame(minWidth: 120, idealWidth: 220, maxWidth: 220)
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

// MARK: - Split & Divider

/// Isolates 120fps divider drag state from `OverviewContainerView` so dragging never re-runs
/// `HistoryQueryFilter.filter` or rebuilds `OverviewTimelineView` / `OverviewHistoryView`.
private struct OverviewSplitStage<Top: View, Bottom: View>: View {
    let laneCount: Int
    @Binding var historyHeight: Double
    @Binding var historyAuto: Bool
    @Binding var historyCollapsed: Bool
    let suggestions: [HistoryTagSuggestion]
    let onApplySuggestion: @MainActor (HistoryTagSuggestion) -> Void
    let top: Top
    let bottom: Bottom

    @State private var dragStartHeight: Double?
    @State private var liveDragHeight: Double?
    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { geometry in
            let wantedHeight = liveDragHeight ?? (historyAuto
                ? OverviewSplit.autoHeight(laneCount: laneCount, total: geometry.size.height)
                : historyHeight)
            let shownHeight = OverviewSplit.height(wantedHeight, total: geometry.size.height)
            let paneHeight = historyCollapsed ? OverviewSplit.barHeight : (CGFloat(shownHeight) + OverviewSplit.barHeight)

            VStack(spacing: 0) {
                top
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

                bottom
                    .frame(height: paneHeight, alignment: .top)
                    .clipped()
                    .background(palette.e1, ignoresSafeAreaEdges: [])
                    .ravineAnimation(Motion.dock, value: historyCollapsed)
                    .overlay(alignment: .topTrailing) {
                        if !suggestions.isEmpty {
                            let estimatedHeight = CGFloat(suggestions.count) * DesignTokens.Layout.rowHeight + 10
                            let openUpward = CGFloat(shownHeight) < estimatedHeight + 12
                            HistoryTagSuggestionsOverlay(suggestions: suggestions) { item in
                                onApplySuggestion(item)
                            }
                            .padding(.trailing, 10)
                            .offset(y: openUpward ? -(estimatedHeight + 4) : (OverviewSplit.barHeight + 2))
                            .transition(PanelFade())
                            .zIndex(10)
                        }
                    }
            }
        }
    }
}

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
        .onDisappear {
            if hovering {
                hovering = false
                NSCursor.arrow.set()
            }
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

// MARK: - Shared Types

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
    /// The name History gives a computer, one dropped too.
    func historyName(_ id: UInt64) -> String {
        computerName(id) ?? "Computer #\(id)"
    }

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
            HistoryFilterComputer(id: id, name: historyName(id), state: nil)
        }
        return list
    }
}
