import AppKit
import SwiftUI

// MARK: - Overview History View

/// Chronological fleet ledger of recorded engine events. Every row sits on the 30pt
/// structured grid (`5 × 6pt` dot-pitch multiple) with a flush-leading `EpistemicRail`,
/// tabular timestamps, quiet plain category text, clickable peer links, and hover-revealed
/// revert actions pinned to the engine's live connection.
public struct OverviewHistoryView: View {
    private let store: StudioStore
    private let coordinator: PresentationCoordinator

    @State private var contextMenuEntryId: String?
    @State private var busyRevertEntryIds: Set<String> = []
    @State private var referenceDate = Date()

    @FocusState private var listFocused: Bool
    @Environment(\.palette) private var palette

    public init(store: StudioStore, coordinator: PresentationCoordinator) {
        self.store = store
        self.coordinator = coordinator
    }

    private var filteredEntries: [HistoryEntry] {
        let categories = store.historyCategories
        let computers = store.historyComputers
        let query = store.historySearch
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        return store.history.filter { entry in
            if !categories.isEmpty, !categories.contains(entry.category) {
                return false
            }
            if !computers.isEmpty {
                guard let cid = entry.computerId, computers.contains(cid) else {
                    return false
                }
            }
            if !query.isEmpty {
                let matchesShort = entry.shortTitle.lowercased().contains(query)
                let matchesFull = entry.title.lowercased().contains(query)
                let matchesComputer = entry.computerName?.lowercased().contains(query) ?? false
                let matchesCategory = entry.category.title.lowercased().contains(query)
                    || categoryColumnTitle(for: entry).lowercased().contains(query)
                let matchesCheckpoint = entry.checkpointId.map { "#\($0)".contains(query) } ?? false
                if !(matchesShort || matchesFull || matchesComputer || matchesCategory || matchesCheckpoint) {
                    return false
                }
            }
            return true
        }
    }

    private var hasActiveFilters: Bool {
        !store.historyCategories.isEmpty
            || !store.historyComputers.isEmpty
            || !store.historySearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        let rows = filteredEntries

        VStack(spacing: Space.none) {
            columnHeader
            Hairline()

            if store.history.isEmpty {
                StatePlaceholder(
                    symbol: "clock.arrow.circlepath",
                    title: store.historyIsPartial ? "No entries in loaded history." : "No history yet.",
                    detail: "Checkpoints, forks, restores, and network changes appear here."
                )
            } else if rows.isEmpty {
                StatePlaceholder(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: store.historyIsPartial
                        ? "No matching entries in loaded history."
                        : "No matching history entries.",
                    detail: "Clear active filters or try a different search term.",
                    actionTitle: hasActiveFilters ? "Clear filters" : nil,
                    action: hasActiveFilters ? { @MainActor in clearFilters() } : nil
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: Space.none) {
                            ForEach(rows) { entry in
                                historyRow(entry)
                                    .id(entry.id)
                            }
                        }
                        .padding(.bottom, Space.lg)
                    }
                    .focusable()
                    .focusEffectDisabled()
                    .focused($listFocused)
                    .onAppear {
                        focusListIfInteractive()
                    }
                    .onKeyPress(keys: [.upArrow, .downArrow, .return, KeyEquivalent("j"), KeyEquivalent("k")], phases: .down) { press in
                        handleKeyPress(press, rows: rows, proxy: proxy)
                    }
                }
            }

            if store.historyIsPartial {
                Hairline()
                partialHistoryNotice
            }
        }
        .background(palette.canvas)
        .onAppear {
            referenceDate = latestReferenceDate()
            focusListIfInteractive()
        }
        .onChange(of: coordinator.searchBarActive) { _, isActive in
            if !isActive {
                focusListIfInteractive()
            }
        }
        .onChange(of: store.history.first?.id) { _, _ in
            referenceDate = latestReferenceDate()
        }
        .onChange(of: store.preset) { _, _ in
            store.selectedHistoryId = nil
            contextMenuEntryId = nil
            busyRevertEntryIds = []
            referenceDate = latestReferenceDate()
            focusListIfInteractive()
        }
    }

    private func focusListIfInteractive() {
        guard coordinator.isStageInteractive, !coordinator.searchBarActive else { return }
        listFocused = true
        Task { @MainActor in
            await Task.yield()
            guard coordinator.isStageInteractive, !coordinator.searchBarActive else { return }
            listFocused = true
        }
    }

    // MARK: - Column Header

    private var columnHeader: some View {
        HStack(spacing: Space.md) {
            Text("Time")
                .frame(width: HistoryColumn.timeWidth, alignment: .leading)
            Text("Kind")
                .frame(width: HistoryColumn.kindWidth, alignment: .leading)
            Text("Computer")
                .frame(width: HistoryColumn.computerWidth, alignment: .leading)
            Text("Event")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .studioFont(.section)
        .foregroundStyle(palette.ink3)
        .padding(.leading, HistoryColumn.leadingRailInset)
        .padding(.trailing, Space.lg)
        .frame(height: HistoryColumn.headerHeight)
        .background(palette.canvas)
    }

    // MARK: - Row

    private func historyRow(_ entry: HistoryEntry) -> some View {
        let isSelected = store.selectedHistoryId == entry.id || contextMenuEntryId == entry.id
        let isReverting = busyRevertEntryIds.contains(entry.id)
        let revert = applicableRevert(for: entry)

        return SiloListRow(
            isSelected: isSelected,
            height: StudioMetrics.structuredRowHeight,
            horizontalPadding: Space.none,
            cornerRadius: 0
        ) {
            HistoryRowContent(
                entry: entry,
                categoryText: categoryColumnTitle(for: entry),
                relativeTime: formatRelativeTime(entry.timestamp, relativeTo: referenceDate),
                clockTime: formatClockTime(entry.timestamp),
                computerIsLivePeer: isLivePeer(entry),
                revert: revert,
                isReverting: isReverting,
                isConnected: store.connection.isLive,
                isMenuOpen: contextMenuEntryId == entry.id,
                onSelectComputer: { compId in
                    store.selectComputer(compId)
                },
                onRevert: { call in
                    triggerRevert(call, entryId: entry.id)
                }
            )
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard coordinator.isStageInteractive else { return }
            store.selectedHistoryId = entry.id
            listFocused = true
            if NSApp.currentEvent?.clickCount == 2 {
                openPrimaryTarget(for: entry)
            }
        }
        .studioContextMenu(onOpenChange: { isOpen in
            contextMenuEntryId = isOpen ? entry.id : nil
            if isOpen { store.selectedHistoryId = entry.id }
        }) {
            contextMenuItems(for: entry)
        }
    }

    private var partialHistoryNotice: some View {
        HStack(spacing: Space.sm) {
            StudioIcon("clock.badge.exclamationmark", size: .xs)
                .foregroundStyle(palette.ink3)
            Text("Showing the recent slice of history.")
                .studioFont(.meta)
                .foregroundStyle(palette.ink3)
            Spacer()
        }
        .padding(.horizontal, Space.lg)
        .frame(height: 26)
        .background(palette.canvas)
    }

    // MARK: - Actions & Context Menu

    private func isLivePeer(_ entry: HistoryEntry) -> Bool {
        guard !entry.isDroppedComputer, let cid = entry.computerId else { return false }
        return store.computer(cid) != nil
    }

    private func applicableRevert(for entry: HistoryEntry) -> HistoryRevertCall? {
        guard let revert = entry.revert else { return nil }
        switch revert {
        case .restoreCheckpoint(let compId, _),
             .revokeHost(let compId, _),
             .setNetworkMode(let compId, _):
            return store.computer(compId) != nil ? revert : nil
        case .detachSecret(let secretId, let compId):
            let exists = store.secrets.contains { secret in
                secret.id == secretId && secret.attachments.contains { $0.computerId == compId }
            }
            return exists ? revert : nil
        }
    }

    private func triggerRevert(_ call: HistoryRevertCall, entryId: String) {
        guard store.connection.isLive else { return }
        switch call {
        case .restoreCheckpoint(let computerId, let checkpoint):
            coordinator.requestDestructive(
                .restoreCheckpoint(
                    computerId: computerId,
                    computerName: store.computerName(computerId),
                    checkpoint: checkpoint
                ),
                store: store
            )
        case .revokeHost, .setNetworkMode, .detachSecret:
            guard !busyRevertEntryIds.contains(entryId) else { return }
            busyRevertEntryIds.insert(entryId)
            Task {
                await store.runNonDestructiveRevert(call)
                busyRevertEntryIds.remove(entryId)
            }
        }
    }

    private func openPrimaryTarget(for entry: HistoryEntry) {
        if let compId = entry.computerId, store.computer(compId) != nil {
            if let cpId = entry.checkpointId {
                store.openReceipt(computer: compId, span: ReceiptSpan(endingAt: cpId))
            } else {
                store.selectComputer(compId)
            }
        } else if entry.computerId == nil && entry.category == .boundary {
            store.showSecrets()
        }
    }

    private func contextMenuItems(for entry: HistoryEntry) -> [StudioMenuItem] {
        var items: [StudioMenuItem] = []

        if let compId = entry.computerId, store.computer(compId) != nil {
            let name = store.computerName(compId)
            items.append(.action(
                title: "Open \(name)",
                symbol: "macwindow"
            ) {
                store.selectComputer(compId)
            })
            if let cpId = entry.checkpointId {
                items.append(.action(
                    title: "Open receipt #\(cpId)",
                    symbol: "doc.text.magnifyingglass"
                ) {
                    store.openReceipt(computer: compId, span: ReceiptSpan(endingAt: cpId))
                })
            }
        }

        if let revert = applicableRevert(for: entry) {
            items.append(.separator)
            items.append(.action(
                title: revert.title,
                symbol: "arrow.uturn.backward",
                destructive: revert.isDestructive,
                disabled: !store.connection.isLive || busyRevertEntryIds.contains(entry.id)
            ) {
                triggerRevert(revert, entryId: entry.id)
            })
        }

        items.append(.separator)
        items.append(.action(
            title: "Copy summary",
            symbol: "doc.on.doc"
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.title, forType: .string)
            store.pushToast(.info, "Copied history summary.")
        })

        return items
    }

    private func clearFilters() {
        store.historyCategories = []
        store.historyComputers = []
        store.historySearch = ""
        coordinator.searchBarActive = false
    }

    // MARK: - Keyboard Navigation

    private func handleKeyPress(
        _ press: KeyPress,
        rows: [HistoryEntry],
        proxy: ScrollViewProxy
    ) -> KeyPress.Result {
        guard coordinator.isStageInteractive, !rows.isEmpty else { return .ignored }
        let mods = press.modifiers.intersection([.command, .option, .control, .shift])
        guard mods.isEmpty else { return .ignored }

        switch press.key {
        case .downArrow, KeyEquivalent("j"):
            let nextIndex: Int
            if let current = store.selectedHistoryId, let idx = rows.firstIndex(where: { $0.id == current }) {
                nextIndex = min(idx + 1, rows.count - 1)
            } else {
                nextIndex = 0
            }
            let target = rows[nextIndex].id
            store.selectedHistoryId = target
            proxy.scrollTo(target)
            return .handled

        case .upArrow, KeyEquivalent("k"):
            let prevIndex: Int
            if let current = store.selectedHistoryId, let idx = rows.firstIndex(where: { $0.id == current }) {
                prevIndex = max(idx - 1, 0)
            } else {
                prevIndex = rows.count - 1
            }
            let target = rows[prevIndex].id
            store.selectedHistoryId = target
            proxy.scrollTo(target)
            return .handled

        case .return:
            if let current = store.selectedHistoryId, let entry = rows.first(where: { $0.id == current }) {
                openPrimaryTarget(for: entry)
                return .handled
            }
            return .ignored

        default:
            return .ignored
        }
    }

    // MARK: - Formatting

    private func isSecretEntry(_ entry: HistoryEntry) -> Bool {
        guard entry.category == .boundary else { return false }
        if case .detachSecret = entry.revert { return true }
        let title = entry.title.lowercased()
        let short = entry.shortTitle.lowercased()
        let prefixes = [
            "added secret",
            "deleted secret",
            "gave secret",
            "took secret",
            "attached",
            "detached",
        ]
        return prefixes.contains { prefix in
            title.hasPrefix(prefix) || short.hasPrefix(prefix)
        }
    }

    private func categoryColumnTitle(for entry: HistoryEntry) -> String {
        switch entry.category {
        case .checkpoint: "Checkpoint"
        case .fork: "Fork"
        case .restore: "Restore"
        case .boundary: isSecretEntry(entry) ? "Secret" : "Network"
        case .lifecycle: "Lifecycle"
        }
    }

    private func latestReferenceDate() -> Date {
        let newest = store.history.map(\.timestamp).max() ?? Date()
        return max(newest, Date())
    }

    private func formatRelativeTime(_ date: Date, relativeTo now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date).rounded()))
        if seconds < 45 { return "Just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return formatClockTime(date)
    }

    private func formatClockTime(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

// MARK: - Layout Constants

private enum HistoryColumn {
    static let headerHeight: CGFloat = 26
    static let railLeading: CGFloat = Space.xs
    static let railTrailingGap: CGFloat = Space.sm
    static let leadingRailInset: CGFloat = railLeading + EpistemicRailGeometry.width + railTrailingGap
    static let timeWidth: CGFloat = 72
    static let kindWidth: CGFloat = 108
    static let computerWidth: CGFloat = 112
}

// MARK: - History Row Content

private struct HistoryRowContent: View {
    let entry: HistoryEntry
    let categoryText: String
    let relativeTime: String
    let clockTime: String
    let computerIsLivePeer: Bool
    let revert: HistoryRevertCall?
    let isReverting: Bool
    let isConnected: Bool
    let isMenuOpen: Bool
    let onSelectComputer: @MainActor (UInt64) -> Void
    let onRevert: @MainActor (HistoryRevertCall) -> Void

    @Environment(\.isSiloRowHovered) private var isHovered
    @Environment(\.isSiloRowSelected) private var isSelected
    @Environment(\.palette) private var palette

    private var rowActive: Bool { isHovered || isSelected || isMenuOpen }
    private var showRevert: Bool { revert != nil && (rowActive || isReverting) }

    var body: some View {
        HStack(spacing: Space.none) {
            EpistemicRail(kind: entry.kind)
                .frame(maxHeight: .infinity)
                .padding(.leading, HistoryColumn.railLeading)
                .padding(.trailing, HistoryColumn.railTrailingGap)

            HStack(spacing: Space.md) {
                Text(relativeTime)
                    .studioFont(.monoMeta, weight: .regular)
                    .foregroundStyle(rowActive ? palette.ink2 : palette.ink3)
                    .lineLimit(1)
                    .frame(width: HistoryColumn.timeWidth, alignment: .leading)
                    .help(clockTime)

                Text(categoryText)
                    .studioFont(.meta)
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .frame(width: HistoryColumn.kindWidth, alignment: .leading)

                computerCell
                    .frame(width: HistoryColumn.computerWidth, alignment: .leading)

                Text(entry.shortTitle)
                    .studioFont(.body)
                    .italic(entry.kind.usesItalic)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let revert {
                    SiloButton(
                        title: revert.title,
                        role: .secondary,
                        size: .compact,
                        isBusy: isReverting
                    ) {
                        onRevert(revert)
                    }
                    .disabled(!isConnected)
                    .help(isConnected ? revert.title : "Not connected to Silo's engine")
                    .opacity(showRevert ? 1 : 0)
                    .allowsHitTesting(showRevert)
                    .studioAnimation(.hover, value: showRevert)
                }
            }
            .padding(.trailing, Space.lg)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.kind.accessibilityLabel(for: "\(entry.title), \(relativeTime)"))
    }

    @ViewBuilder
    private var computerCell: some View {
        if let name = entry.computerName {
            if computerIsLivePeer, let compId = entry.computerId {
                HistoryComputerLink(name: name) {
                    onSelectComputer(compId)
                }
            } else {
                Text(name)
                    .studioFont(.mono)
                    .strikethrough(true)
                    .foregroundStyle(rowActive ? palette.ink2 : palette.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("Dropped computer")
            }
        } else {
            Text("—")
                .studioFont(.mono)
                .foregroundStyle(rowActive ? palette.ink2 : palette.ink3)
                .accessibilityHidden(true)
        }
    }
}

private struct HistoryComputerLink: View {
    let name: String
    let action: @MainActor () -> Void

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            Text(name)
                .studioFont(.mono)
                .underline(hovering)
                .foregroundStyle(hovering ? palette.ink : palette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .studioAnimation(.hover, value: hovering)
        .help("Open \(name)")
    }
}
