import AppKit
import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - Workbench History display kinds & filtering

/// The five concise uppercase category columns shown in Overview's History rows
/// (`CHECKPOINT`, `NETWORK`, `SECRET`, `LINK`, `LIFECYCLE`), matching `design/workbench/index.html`.
enum HistoryDisplayKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case checkpoint = "Checkpoint"
    case network = "Network"
    case secret = "Secret"
    case link = "Link"
    case lifecycle = "Lifecycle"

    var id: String { rawValue }

    static func of(_ entry: HistoryEntry) -> HistoryDisplayKind {
        switch entry.category {
        case .checkpoint, .restore:
            return .checkpoint
        case .fork, .lifecycle:
            return .lifecycle
        case .boundary:
            if case .detachSecret = entry.revert?.call { return .secret }
            if secretOpenings.contains(where: entry.title.hasPrefix) { return .secret }
            if linkTitles.contains(entry.title) { return .link }
            return .network
        }
    }

    /// How `HistoryBuilder` opens the title of a change of a secret and says a link was answered.
    /// Only these words are read: the rest of a title holds names of hosts, computers and rules,
    /// which may be any word.
    private static let secretOpenings = ["Added secret ", "Deleted secret ", "Gave secret ", "Took secret "]
    private static let linkTitles = ["Approved a browser sign-in link", "Denied a browser sign-in link"]
}

/// One active filter chip in History's 32pt bar.
enum HistoryFilterChip: Hashable, Identifiable, Sendable {
    case kind(HistoryDisplayKind)
    case category(HistoryCategory)
    case computer(UInt64)

    var id: String {
        switch self {
        case .kind(let k): "kind-\(k.rawValue)"
        case .category(let cat): "cat-\(cat.rawValue)"
        case .computer(let c): "comp-\(c)"
        }
    }
}

/// Pure History filter matching `historyShown()` in `design/workbench/index.html`.
enum HistoryQueryFilter {
    static func filter(
        entries: [HistoryEntry],
        displayKinds: Set<HistoryDisplayKind>,
        categories: Set<HistoryCategory>,
        computers: Set<UInt64>,
        query: String,
        computerName: (UInt64) -> String
    ) -> [HistoryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            if !displayKinds.isEmpty, !displayKinds.contains(HistoryDisplayKind.of(entry)) {
                return false
            }
            if !categories.isEmpty, !categories.contains(entry.category) {
                return false
            }
            if !computers.isEmpty, !(entry.computer.map(computers.contains) ?? false) {
                return false
            }
            if !needle.isEmpty {
                let comp = entry.computer.map(computerName) ?? ""
                let kind = HistoryDisplayKind.of(entry).rawValue
                let hay = "\(entry.title) \(comp) \(kind) \(entry.category.title)".lowercased()
                return hay.contains(needle)
            }
            return true
        }
    }
}

// MARK: - History Pane

/// Every checkpoint, fork, restore and boundary/lifecycle change, newest first, across all
/// computers. Picking a row drops the timeline's Clay crosshair on its moment; double-clicking
/// opens its Receipt or jumps to its Record line.
struct OverviewHistoryView: View {
    let store: RavineStore
    /// The entries the filters let through, newest first.
    let entries: [HistoryEntry]
    /// Whether a filter or a search narrows `entries`.
    let isFiltered: Bool
    let selectedEntryId: Binding<HistoryEntry.ID?>
    let confirmingEntryId: Binding<HistoryEntry.ID?>
    /// The entry whose question to restore can be seen, as the list scrolls.
    let seenQuestion: Binding<HistoryEntry.ID?>
    let sightRequest: HistorySightRequest?

    @State private var listHasMore = false
    @Environment(\.palette) private var palette
    @Environment(\.shellState) private var shell
    @Environment(\.shellWindowWidth) private var windowWidth

    private var narrow: Bool { windowWidth < Metrics.narrowBreakpoint }
    private var extraNarrow: Bool { windowWidth < Metrics.extraNarrowBreakpoint }

    var body: some View {
        Group {
            if entries.isEmpty {
                empty(filtered: isFiltered)
            } else {
                ScrollViewReader { scroller in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0) {
                            ForEach(entries) { entry in
                                HistoryRow(
                                    store: store,
                                    entry: entry,
                                    selected: selectedEntryId.wrappedValue == entry.id,
                                    confirmingRestore: confirmingEntryId.wrappedValue == entry.id,
                                    narrow: narrow,
                                    extraNarrow: extraNarrow,
                                    onSelect: {
                                        selectedEntryId.wrappedValue = entry.id
                                    },
                                    onOpen: {
                                        HistoryRowOpen.open(entry, in: store, shell: shell)
                                    },
                                    onAskRestore: {
                                        selectedEntryId.wrappedValue = entry.id
                                        confirmingEntryId.wrappedValue = entry.id
                                    },
                                    onCancelRestore: {
                                        if confirmingEntryId.wrappedValue == entry.id {
                                            confirmingEntryId.wrappedValue = nil
                                        }
                                    },
                                    onQuestionSeen: { seen in
                                        if seen {
                                            seenQuestion.wrappedValue = entry.id
                                        } else if seenQuestion.wrappedValue == entry.id {
                                            seenQuestion.wrappedValue = nil
                                        }
                                    }
                                )
                                .id(entry.id)
                            }
                        }
                        .padding(.bottom, 16)
                    }
                    .scrollBottomFade(listHasMore)
                    .workspaceHardScrollTop()
                    .onScrollGeometryChange(for: Bool.self) { geo in
                        geo.contentSize.height - geo.contentOffset.y - geo.containerSize.height > 2
                    } action: { _, hasMore in
                        if listHasMore != hasMore { listHasMore = hasMore }
                    }
                    .onChange(of: selectedEntryId.wrappedValue) { _, id in
                        guard let id else { return }
                        withAnimation(Motion.hover) {
                            scroller.scrollTo(id)
                        }
                    }
                    .onChange(of: sightRequest, initial: true) { _, request in
                        guard let request, request.entry == confirmingEntryId.wrappedValue else { return }
                        scroller.scrollTo(request.entry, anchor: .center)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.e1, ignoresSafeAreaEdges: [])
    }

    @ViewBuilder private func empty(filtered: Bool) -> some View {
        let reading = store.connectionState.isLive && (store.projection?.computers ?? []).contains { c in
            let state = store.recordsByComputer[c.id]
            return state?.value == nil && state?.error == nil && state?.unsupportedReason == nil
        }
        let state = HistoryEmptyState(reading: reading, filtered: filtered, partial: store.historyIsPartial)
        Group {
            if state == .reading {
                HStack(spacing: 8) {
                    BusySpinner(size: 12, color: palette.ink2)
                    Text(state.text)
                }
            } else {
                Text(state.text)
            }
        }
        .font(.ravine(.small))
        .foregroundStyle(palette.ink3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What History says when it lists nothing. It says there is nothing only when nothing can be
/// missing: while a record is not read, failed or was cut, it says so instead.
enum HistoryEmptyState: Equatable {
    case reading, filteredPartial, noMatch, partial, none

    init(reading: Bool, filtered: Bool, partial: Bool) {
        if reading {
            self = .reading
        } else if filtered {
            self = partial ? .filteredPartial : .noMatch
        } else if partial {
            self = .partial
        } else {
            self = .none
        }
    }

    var text: String {
        switch self {
        case .reading: "Reading history…"
        case .filteredPartial: "No matching entries read. History may be incomplete."
        case .noMatch: "No entries match these filters."
        case .partial: "No entries read. History may be incomplete."
        case .none: "No history entries yet."
        }
    }
}

// MARK: - Row

private struct HistoryRow: View {
    let store: RavineStore
    let entry: HistoryEntry
    let selected: Bool
    let confirmingRestore: Bool
    let narrow: Bool
    let extraNarrow: Bool
    let onSelect: @MainActor () -> Void
    let onOpen: @MainActor () -> Void
    let onAskRestore: @MainActor () -> Void
    let onCancelRestore: @MainActor () -> Void
    let onQuestionSeen: @MainActor (Bool) -> Void

    @State private var hovering = false
    @State private var restoreMine: Submission?
    @State private var lastTapTime: TimeInterval = 0
    @Environment(\.palette) private var palette

    private var spec: EpistemicVisualSpec { .of(entry.kind) }

    private var timeWidth: CGFloat { narrow ? 64 : 72 }
    private var computerWidth: CGFloat { narrow ? 76 : 92 }
    private var categoryWidth: CGFloat { narrow ? 72 : 84 }

    var body: some View {
        let isConf = confirmingRestore && restoreCall != nil
        let bg: Color = (selected || isConf) ? palette.e3 : (hovering ? palette.e2 : palette.e1)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(verbatim: timeText)
                    .font(RavineFonts.monoFont(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .frame(width: timeWidth, alignment: .leading)
                    .help(entry.time.map { WorkbenchFormat.fullMoment(ns: TimelineTime.ns($0)) } ?? "Not yet in the record")

                computerColumn
                    .frame(width: computerWidth, alignment: .leading)

                if !extraNarrow {
                    Text(verbatim: HistoryDisplayKind.of(entry).rawValue)
                        .font(RavineFonts.font(size: 10, weight: .medium))
                        .textCase(.uppercase)
                        .tracking(0.8)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .frame(width: categoryWidth, alignment: .leading)
                }

                HStack(spacing: 6) {
                    Text(verbatim: entry.title)
                        .font(HistoryRowText.titleFont(spec))
                        .foregroundStyle(spec.isVerifiedFact ? palette.ink : palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(entry.title)
                    if let badge = spec.badgeText {
                        inlineEpistemicTag(badge)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !isConf, let revert = entry.revert {
                    HistoryRevertControl(
                        store: store,
                        revert: revert,
                        rowHighlighted: hovering || selected,
                        onAskRestore: onAskRestore
                    )
                    .padding(.leading, 10)
                }
            }
            .frame(minHeight: isConf ? 24 : 30)

            if isConf, let (computerId, checkpointId, revert) = restoreCall {
                inlineRestoreConfirm(computerId: computerId, checkpointId: checkpointId, revert: revert)
                    .onScrollVisibilityChange(threshold: 0.9) { onQuestionSeen($0) }
                    .onDisappear { onQuestionSeen(false) }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, isConf ? 6 : 0)
        .background(bg)
        .overlay(alignment: .bottom) { Hairline(color: palette.line.opacity(0.5)) }
        .contentShape(Rectangle())
        .onTapGesture {
            let now = CACurrentMediaTime()
            if now - lastTapTime <= NSEvent.doubleClickInterval {
                lastTapTime = 0
                onOpen()
            } else {
                lastTapTime = now
                onSelect()
            }
        }
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.accessibilityText(entry.title))
    }

    private var restoreCall: (UInt64, UInt64, HistoryRevertAction)? {
        guard let revert = entry.revert,
              case .restoreCheckpoint(let computer, let checkpoint) = revert.call
        else { return nil }
        return (computer, checkpoint, revert)
    }

    private func inlineRestoreConfirm(computerId: UInt64, checkpointId: UInt64, revert: HistoryRevertAction) -> some View {
        let name = store.projection?.computer(computerId)?.name
            ?? store.observedComputerNames[computerId]
            ?? "computer #\(computerId)"
        let busy = store.actions[revert.action.key] != nil
        let held = store.computerIsHeld(computerId)
        let sent = store.sent(restoreMine)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                let lead = Text(verbatim: "Restore \(name) to #\(checkpointId)?")
                    .fontWeight(.semibold)
                    .foregroundStyle(palette.ink)
                let body = Text(verbatim: "\(DesignCopy.Consequence.restore) Ravine takes a before-restore checkpoint first.")
                    .foregroundStyle(palette.ink2)
                Text("\(lead) \(body)")
                    .font(.ravine(.small))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button("Cancel") {
                    restoreMine = nil
                    onCancelRestore()
                }
                .buttonStyle(TitlebarMachinedButtonStyle(compact: true))

                ActionButton(title: "Restore", role: .primary, size: .compact, isBusy: busy) {
                    guard !busy, !held else { return }
                    let pinnedHistory = revert.history
                    restoreMine.record(store.submit(.restoreCheckpoint(computer: computerId, checkpoint: checkpointId), history: pinnedHistory))
                }
                .disabled(!busy && (!store.connectionState.isLive || held))
            }
            if let text = sent?.text {
                Text(text)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.carmine)
            }
        }
        .padding(.top, 6)
        .padding(.leading, timeWidth)
        .onChange(of: sent?.isDone == true) { _, done in
            if done {
                restoreMine = nil
                onCancelRestore()
            }
        }
    }

    @ViewBuilder
    private func inlineEpistemicTag(_ text: String) -> some View {
        switch entry.kind {
        case .report:
            WorkbenchInlineTag(text: text, style: .report)
        case .gap:
            WorkbenchInlineTag(text: text, style: .gap)
        case .unreadable:
            WorkbenchInlineTag(text: text, style: .unreadable)
        case .opinion:
            StatusBadge(text: text, tone: .opinion, mono: false)
        case .fact:
            EmptyView()
        }
    }

    private var timeText: String {
        guard entry.source != .liveEvent, let time = entry.time else { return "Recent" }
        let ns = TimelineTime.ns(time)
        return WorkbenchFormat.calendar().isDateInToday(time) ? WorkbenchFormat.clock(ns: ns) : WorkbenchFormat.date(ns: ns)
    }

    @ViewBuilder private var computerColumn: some View {
        if let id = entry.computer {
            let present = store.projection?.computer(id)
            let name = present?.name ?? store.observedComputerNames[id] ?? store.historyComputerNames[id] ?? "Computer #\(id)"
            if present != nil {
                Text(verbatim: name)
                    .font(RavineFonts.font(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(verbatim: name)
                    .font(RavineFonts.font(size: 12.5, weight: .regular))
                    .foregroundStyle(palette.ink3)
                    .strikethrough(true, color: palette.ink3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("\(name), dropped")
            }
        } else {
            Color.clear.frame(height: 1)
        }
    }
}

// MARK: - Quiet right-aligned revert control

private struct HistoryRevertControl: View {
    let store: RavineStore
    let revert: HistoryRevertAction
    let rowHighlighted: Bool
    let onAskRestore: @MainActor () -> Void

    @State private var buttonHovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        let busy = store.actions[revert.action.key] != nil
        let live = store.connectionState.isLive
        let held: Bool = if case .computer(let c) = revert.action.key { store.computerIsHeld(c) } else { false }

        if busy {
            HStack(spacing: 6) {
                BusySpinner(size: 10, color: palette.ink2)
                Text(revert.action.kind.progressText)
                    .font(.ravine(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            .frame(height: 22)
        } else {
            let isRestore: Bool = if case .restoreCheckpoint = revert.call { true } else { false }
            let title: String = switch revert.call {
            case .restoreCheckpoint(_, let cp): "Restore #\(cp)…"
            case .revokeHost: "Revoke"
            case .readHost: "Turn reading on"
            case .unreadHost: "Turn reading off"
            case .setNetworkMode(_, let mode): "Set back to \(mode.rawValue)"
            case .detachSecret: "Detach"
            case .revokeService: "Revoke"
            }

            Button {
                guard live, !held else { return }
                if isRestore {
                    onAskRestore()
                } else {
                    _ = store.submitRevert(revert)
                }
            } label: {
                HStack(spacing: 5) {
                    if isRestore {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: title)
                        .lineLimit(1)
                }
                .font(.ravine(.small, weight: .medium))
                .foregroundStyle(rowHighlighted || buttonHovered ? palette.ink : palette.ink2)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background {
                    if rowHighlighted || buttonHovered {
                        MachinedBackground(
                            fill: buttonHovered ? palette.e4 : palette.e3,
                            layers: palette.shadow(.spec) + palette.shadow(.lip) + palette.shadow(.contact),
                            radius: Metrics.Radius.badge
                        )
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous))
                .opacity(live && !held ? 1 : Metrics.disabledOpacity)
            }
            .buttonStyle(.plain)
            .disabled(!live || held)
            .onHover { buttonHovered = $0 }
            .ravineAnimation(Motion.hover, value: rowHighlighted || buttonHovered)
        }
    }
}

// MARK: - Open on double-click / Return

/// Opens a History entry's Receipt ending at its checkpoint, or jumps to its Record line.
enum HistoryRowOpen {
    static func checkpointId(of entry: HistoryEntry) -> UInt64? {
        switch entry.category {
        case .checkpoint:
            guard entry.title.hasPrefix("Checkpoint #") else { return nil }
            let digits = entry.title.dropFirst("Checkpoint #".count).prefix(while: \.isNumber)
            return UInt64(digits)
        case .restore:
            guard let range = entry.title.range(of: " to checkpoint #", options: .backwards) else { return nil }
            let digits = entry.title[range.upperBound...].prefix(while: \.isNumber)
            return UInt64(digits)
        case .fork, .boundary, .lifecycle:
            return nil
        }
    }

    static func matchesHistory(_ entry: HistoryEntry, current: String?) -> Bool {
        guard let current, let colon = entry.id.firstIndex(of: ":") else { return true }
        let prefix = entry.id[..<colon]
        if prefix == "line" || prefix == "event" { return true }
        return prefix == current
    }

    @MainActor
    static func open(_ entry: HistoryEntry, in store: RavineStore, shell: ShellState? = nil) {
        guard let computer = entry.computer, store.projection?.computer(computer) != nil else { return }
        if matchesHistory(entry, current: store.projection?.history), let checkpoint = checkpointId(of: entry) {
            _ = store.openReceipt(computer: computer, span: ReceiptSpan(endingAt: checkpoint))
        } else {
            if case .record(let lineSeq) = entry.source {
                shell?.requestRecordNavigation(computer: computer, action: .jump(lineSeq))
            }
            store.openComputer(computer)
            store.selectLens(.record, computer: computer)
        }
    }
}

// MARK: - Title

/// How a History title is set. Plex is bundled without an italic face, so SwiftUI's slant comes
/// from `Font.ravine(…, italic:)`.
enum HistoryRowText {
    static func titleUsesItalic(_ spec: EpistemicVisualSpec) -> Bool { spec.usesItalicText }

    static func titleWeight(_ spec: EpistemicVisualSpec) -> Font.Weight { spec.isVerifiedFact ? .regular : .regular }

    static func titleFont(_ spec: EpistemicVisualSpec) -> Font {
        .ravine(.body, weight: titleWeight(spec), italic: titleUsesItalic(spec))
    }
}
