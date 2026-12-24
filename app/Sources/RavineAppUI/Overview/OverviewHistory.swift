import Foundation
import RavineAppCore
import RavineClient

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
    case computer(UInt64)

    var id: String {
        switch self {
        case .kind(let k): "kind-\(k.rawValue)"
        case .computer(let c): "comp-\(c)"
        }
    }
}

/// Pure History filter matching `historyShown()` in `design/workbench/index.html`.
enum HistoryQueryFilter {
    static func filter(
        entries: [HistoryEntry],
        displayKinds: Set<HistoryDisplayKind>,
        computers: Set<UInt64>,
        query: String,
        computerName: (UInt64) -> String
    ) -> [HistoryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            if !displayKinds.isEmpty, !displayKinds.contains(HistoryDisplayKind.of(entry)) {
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

/// A computer History can be narrowed to. `state` is nil for a computer that was dropped.
struct HistoryFilterComputer: Identifiable, Hashable {
    let id: UInt64
    let name: String
    let state: ComputerState?
}

extension RavineStore {
    /// The kinds of change History is narrowed to.
    var historyDisplayKinds: Set<HistoryDisplayKind> {
        get { Set(historyKinds.compactMap(HistoryDisplayKind.init(rawValue:))) }
        set { historyKinds = Set(newValue.map(\.rawValue)) }
    }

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
            // A line of the engine's own record has another number in the computer's.
            if case .record(let lineSeq, computer) = entry.source {
                shell?.requestRecordNavigation(computer: computer, action: .jump(lineSeq))
            }
            store.openComputer(computer)
            store.selectLens(.record, computer: computer)
        }
    }
}
