import RavineAppCore
import RavineClient
import SwiftUI

// MARK: - History

/// Every checkpoint, fork, restore and change the owner made, newest first, across all
/// computers. An entry that can be taken back offers it on its row, under the pointer or once
/// picked, and asks before it acts. Picking a row drops the timeline's crosshair on its moment.
struct OverviewHistoryView: View {
    let store: RavineStore
    /// Only entries of these kinds, when any is picked.
    let categories: Set<HistoryCategory>
    /// Only entries of these computers, when any is picked.
    let computers: Set<UInt64>
    /// The entry picked, which the timeline's crosshair follows.
    var selectedEntryId: Binding<HistoryEntry.ID?> = .constant(nil)

    @Environment(\.palette) private var palette

    var body: some View {
        let entries = store.visibleHistory.filter { entry in
            (categories.isEmpty || categories.contains(entry.category))
                && (computers.isEmpty || entry.computer.map(computers.contains) == true)
        }

        Group {
            if entries.isEmpty {
                empty(filtered: !categories.isEmpty || !computers.isEmpty || store.historyFilter != nil)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            HistoryRow(
                                store: store, entry: entry, selected: selectedEntryId.wrappedValue == entry.id
                            ) {
                                selectedEntryId.wrappedValue = selectedEntryId.wrappedValue == entry.id ? nil : entry.id
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .overviewHardTopEdge()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
    }

    /// Nothing to list: the records are still being read, the filters leave nothing, records are
    /// missing, or there is nothing yet.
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
        .font(.ravine(.body))
        .foregroundStyle(palette.ink2)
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

extension View {
    /// On macOS 26 a scroll view softens what scrolls under its top edge. History's top edge is
    /// the opaque bar and its hairline, where a soft edge reads as a blur over the first row, so
    /// it is kept hard.
    @ViewBuilder
    func overviewHardTopEdge() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }
}

// MARK: - Layout

private enum HistoryLayout {
    static let rowHeight: CGFloat = DesignTokens.Layout.rowHeight
    static let railWidth = EpistemicRailGeometry.width
    static let timeWidth: CGFloat = 72
    static let categoryWidth: CGFloat = 132
    static let computerWidth: CGFloat = 124
}

// MARK: - Row

/// One entry: its kind on the rail, when, which kind of change, which computer, what happened,
/// and the way back when the engine still offers one.
private struct HistoryRow: View {
    let store: RavineStore
    let entry: HistoryEntry
    let selected: Bool
    let pick: @MainActor () -> Void

    @State private var hovering = false

    @Environment(\.palette) private var palette

    private var spec: EpistemicVisualSpec { .of(entry.kind) }

    var body: some View {
        HStack(spacing: 12) {
            EpistemicRail(kind: entry.kind)
                .frame(maxHeight: .infinity)

            Text(verbatim: timeText)
                .font(.ravineMono(.small))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .frame(width: HistoryLayout.timeWidth, alignment: .leading)
                .help(entry.time.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "Not yet in the record")

            StatusBadge(text: entry.category.title, mono: false)
                .frame(width: HistoryLayout.categoryWidth, alignment: .leading)

            computerName
                .frame(width: HistoryLayout.computerWidth, alignment: .leading)

            HStack(spacing: 6) {
                Text(verbatim: entry.title)
                    .font(HistoryRowText.titleFont(spec))
                    .foregroundStyle(spec.isVerifiedFact ? palette.ink : palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(entry.title)
                if let badge = spec.badgeText {
                    StatusBadge(text: badge, tone: badgeTone, mono: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let revert = entry.revert {
                // Quiet until the row is pointed at or picked; it keeps its place meanwhile.
                RevertButton(store: store, revert: revert)
                    .opacity(hovering || selected ? 1 : 0)
                    .allowsHitTesting(hovering || selected)
            }
        }
        .padding(.leading, OverviewLayout.gutter - HistoryLayout.railWidth / 2)
        .padding(.trailing, OverviewLayout.gutter)
        .frame(height: HistoryLayout.rowHeight)
        .background(selected ? palette.activeFill : hovering ? palette.hover : .clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { HistoryRowOpen.open(entry, in: store) }
        .onTapGesture { pick() }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .overlay(alignment: .bottom) {
            Hairline(color: palette.line.opacity(0.6))
        }
        .onHover { hovering = $0 }
        .ravineAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.accessibilityText(entry.title))
    }

    private var badgeTone: StatusBadge.Tone {
        switch entry.kind {
        case .fact, .report: .neutral
        case .opinion: .opinion
        case .gap: .attention
        case .unreadable: .neutral
        }
    }

    /// An event `follow` delivered that no record line holds yet has no time of its own.
    private var timeText: String {
        guard entry.source != .liveEvent, let time = entry.time else { return "Recent" }
        if Calendar.current.isDateInToday(time) {
            return time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
        }
        return time.formatted(.dateTime.month(.abbreviated).day())
    }

    @ViewBuilder private var computerName: some View {
        if let id = entry.computer {
            let present = store.projection?.computer(id)
            let name = present?.name ?? store.observedComputerNames[id] ?? "Computer #\(id)"
            if present != nil {
                Button {
                    store.openComputer(id)
                } label: {
                    Text(verbatim: name)
                        .font(.ravine(.small, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                }
                .buttonStyle(OverviewRowButtonStyle(radius: Metrics.Radius.control))
                .focusEffectDisabled()
                .help("Open \(name)")
            } else {
                Text(verbatim: name)
                    .font(.ravine(.small))
                    .foregroundStyle(palette.ink2)
                    .strikethrough(true, color: palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .help("\(name), dropped")
            }
        } else {
            Color.clear.frame(height: 1)
        }
    }
}

// MARK: - Open on double-click

/// Opens a History entry's computer, or the receipt ending at its checkpoint when the entry carries
/// one in the current history.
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

    /// True unless `entry.id` names a different history than `current`.
    static func matchesHistory(_ entry: HistoryEntry, current: String?) -> Bool {
        guard let current, let colon = entry.id.firstIndex(of: ":") else { return true }
        let prefix = entry.id[..<colon]
        if prefix == "line" || prefix == "event" { return true }
        return prefix == current
    }

    @MainActor
    static func open(_ entry: HistoryEntry, in store: RavineStore) {
        guard let computer = entry.computer, store.projection?.computer(computer) != nil else { return }
        if matchesHistory(entry, current: store.projection?.history), let checkpoint = checkpointId(of: entry) {
            _ = store.openReceipt(computer: computer, span: ReceiptSpan(endingAt: checkpoint))
        } else {
            store.openComputer(computer)
        }
    }
}

// MARK: - Title

/// How a History title is set. Plex is bundled without an italic face, so SwiftUI's `.italic()`
/// would change nothing: a report's slant comes from `Font.ravine(…, italic:)`.
enum HistoryRowText {
    static func titleUsesItalic(_ spec: EpistemicVisualSpec) -> Bool { spec.usesItalicText }

    static func titleWeight(_ spec: EpistemicVisualSpec) -> Font.Weight { spec.isVerifiedFact ? .medium : .regular }

    static func titleFont(_ spec: EpistemicVisualSpec) -> Font {
        .ravine(.body, weight: titleWeight(spec), italic: titleUsesItalic(spec))
    }
}

// MARK: - Revert

/// The way back for one entry. It says exactly what it will ask the engine before it asks, and
/// is busy while the store holds an action under way on the key it acts on, whoever sent it:
/// the workspace's controls of the same key show the same. What changed shows only once the
/// engine's state does.
private struct RevertButton: View {
    let store: RavineStore
    let revert: HistoryRevertAction

    @State private var confirming = false
    /// The revert this button sent, while its confirmation is open.
    @State private var mine: Submission?

    @Environment(\.palette) private var palette

    var body: some View {
        let kind = revert.action.kind
        let busy = store.actions[revert.action.key] != nil
        // A restore, like every change of the computer's state, waits while the computer is held.
        let held: Bool = if case .computer(let c) = revert.action.key { store.computerIsHeld(c) } else { false }
        let sent = store.sent(mine)
        ActionButton(title: revert.title, role: .secondary, size: .compact, isBusy: busy) {
            mine = nil
            confirming = true
        }
        .disabled(!store.connectionState.isLive && !busy)
        .popover(isPresented: $confirming, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: question)
                    .font(.ravine(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let consequence = kind.consequence {
                    Text(consequence)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let text = sent?.text {
                    Text(text)
                        .font(.ravine(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                        confirming = false
                    }
                    .keyboardShortcut(.cancelAction)
                    ActionButton(title: revert.title, role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: busy) {
                        guard !busy, !held else { return }
                        mine.record(store.submitRevert(revert))
                    }
                    .disabled(!busy && (!store.connectionState.isLive || held))
                }
            }
            .padding(12)
            .frame(width: 300)
            .overviewPopoverSurface()
        }
        // The popover closes once the revert is done; anything else leaves it open and says why.
        .onChange(of: sent?.isDone == true) { _, done in
            if done { confirming = false }
        }
    }

    private func name(_ c: UInt64) -> String {
        store.projection?.computer(c)?.name ?? store.observedComputerNames[c] ?? "computer #\(c)"
    }

    /// The change, in the words of the call it makes.
    private var question: String {
        switch revert.call {
        case .restoreCheckpoint(let c, let cp):
            "Restore \(name(c)) to checkpoint #\(cp)?"
        case .revokeHost(let c, let host):
            "Revoke \(host) on \(name(c))?"
        case .setNetworkMode(let c, let mode):
            "Set the network of \(name(c)) back to \(mode.title.lowercased())?"
        case .detachSecret(let s, let c):
            "Detach secret \(store.projection?.secrets.first { $0.id == s }?.name ?? "#\(s)") from \(name(c))?"
        }
    }
}
