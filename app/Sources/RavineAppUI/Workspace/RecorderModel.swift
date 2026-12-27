import Foundation
import RavineAppCore
import RavineClient

/// Escape unwind order inside the Record lens: floating overlays and open docks always unwind through the shell first, then Inspector selection, then search text, then Receipt → Live.
enum RecorderEscapeAction: Equatable, Sendable {
    case shell
    case clearSelection
    case clearSearch

    static func resolve(
        overlay: ShellOverlay?, dockOpen: Bool, hasSelection: Bool, hasSearch: Bool
    ) -> Self {
        if let overlay, overlay != .none { return .shell }
        if dockOpen { return .shell }
        if hasSelection { return .clearSelection }
        if hasSearch { return .clearSearch }
        return .shell
    }
}

/// Segment header description passed into `RecorderModel.build` for cross-fork receipts.
struct RecorderSegmentMeta: Hashable, Sendable {
    let scope: RecordScope
    let computerName: String
    let spanDetail: String

    /// The headers of a receipt cut in `cut`, oldest first, one for each computer. `from` is the checkpoint
    /// the receipt begins at, whose line can be older than those held; `checkpoint` is the checkpoint a
    /// line of a computer says was taken or restored.
    static func of(
        _ cut: [PresenterReceiptSegment],
        from: UInt64? = nil,
        name: ((UInt64) -> String)? = nil,
        checkpoint: (UInt64, UInt64) -> UInt64? = { _, _ in nil },
        forkedAt: ((UInt64) -> UInt64?)? = nil
    ) -> [RecorderSegmentMeta] {
        var stretches: [PresenterReceiptSegment] = []
        for segment in cut {
            // A restore cuts a computer's lines in stretches that follow one another.
            if let last = stretches.last, last.computer == segment.computer {
                stretches[stretches.count - 1] = PresenterReceiptSegment(
                    computer: last.computer,
                    name: last.name.isEmpty ? segment.name : last.name,
                    after: last.after,
                    through: segment.through,
                    isCut: last.isCut || segment.isCut,
                    forkedAt: last.forkedAt ?? segment.forkedAt)
            } else {
                stretches.append(segment)
            }
        }
        func resolvedName(_ segment: PresenterReceiptSegment) -> String {
            if let name { return name(segment.computer) }
            return segment.name.isEmpty ? "computer #\(segment.computer)" : segment.name
        }
        func resolvedForkedAt(_ segment: PresenterReceiptSegment) -> UInt64? {
            forkedAt?(segment.computer) ?? segment.forkedAt
        }
        return stretches.enumerated().map { at, segment in
            // A stretch begins after a checkpoint, or at the line that says one was restored.
            let start = if let after = segment.afterSeq,
                let cp = checkpoint(segment.computer, after) ?? checkpoint(segment.computer, after + 1)
            {
                "after #\(cp)"
            } else if at == 0, let from, from != resolvedForkedAt(segment) {
                "after #\(from)"
            } else if let fork = resolvedForkedAt(segment) {
                "from fork at #\(fork)"
            } else {
                "from start"
            }
            let end = checkpoint(segment.computer, segment.through).map { "#\($0)" }
                ?? (segment.through > 0 ? "seq \(WorkbenchFormat.number(segment.through))" : "now")
            let next = at + 1 < stretches.count ? " · forked to \(resolvedName(stretches[at + 1]))" : ""
            return RecorderSegmentMeta(
                scope: .computer(segment.computer),
                computerName: resolvedName(segment),
                spanDetail: "\(start) → \(end)\(next)")
        }
    }
}

/// A port of a computer, as the line that opened it says.
struct OpenedPort: Equatable, Sendable {
    let number: UInt64
    let isPreview: Bool

    var text: String { isPreview ? "the preview" : "port \(number)" }
}

/// The ports the records held say were opened, by the number of their row: a line that closes one
/// names it by that number alone.
struct OpenedPorts: Sendable {
    private struct Row: Hashable {
        let scope: RecordScope
        let id: UInt64
    }

    private var ports: [Row: OpenedPort] = [:]

    init(_ records: [[RecordLine]]) {
        for line in records.joined() where line.is == .fact && line.kind == .event(.portOpening) {
            guard let id = line.fields["id"]?.uint64Value, let number = line.fields["guest_port"]?.uint64Value else { continue }
            ports[Row(scope: line.computer, id: id)] = OpenedPort(number: number, isPreview: line.portKind == .preview)
        }
    }

    static func names(_ line: RecordLine) -> Bool {
        line.is == .fact && (line.kind == .event(.portClosed) || line.kind == .event(.portState))
    }

    func port(of line: RecordLine) -> OpenedPort? {
        line.fields["port"]?.uint64Value.flatMap { ports[Row(scope: line.computer, id: $0)] }
    }
}

/// The lines of the records held whose Deny takes back a yes, by the yes: to use up one that no request
/// came for, the engine puts a Deny in its line of the ask. It takes no second answer of a person's on a
/// line unless a request was held on it in between.
struct AnswersTakenBack: Sendable {
    private struct Asked: Hashable {
        let scope: RecordScope
        let line: UInt64
    }

    private var answers: [RecordLineID: AskAction] = [:]

    init(_ records: [[RecordLine]]) {
        var yeses: [Asked: AskAction] = [:]
        for line in records.joined() where line.is == .fact && line.kind == .event(.askLine) {
            guard let number = line.fields["line"]?.uint64Value else { continue }
            let asked = Asked(scope: line.computer, line: number)
            let yes = yeses.removeValue(forKey: asked)
            guard let answer = Self.answer(of: line) else { continue }
            if answer == .deny { answers[line.lineID] = yes }
            if answer == .allowOnce || answer == .allowAndAdd { yeses[asked] = answer }
        }
    }

    private static func answer(of line: RecordLine) -> AskAction? {
        guard line.fields["status"]?.stringValue == AskLineStatus.answered.rawValue else { return nil }
        return line.fields["answer"]?.stringValue.flatMap(AskAction.init(rawValue:))
    }

    static func mayTakeBack(_ line: RecordLine) -> Bool {
        line.is == .fact && line.kind == .event(.askLine) && answer(of: line) == .deny
    }

    func yes(takenBackBy line: RecordLine) -> AskAction? { answers[line.lineID] }
}

/// What the rows on show were worked out from.
struct RecorderKey: Hashable, Sendable {
    let count: Int
    let firstSeq: UInt64?
    let lastSeq: UInt64?
    /// How many lines the span holds, those of the computers above this one too.
    let shown: Int
    /// The versions of the records the span reads (`WorkspaceScoping.recordVersions`), so a line read again with other content at the same number counts as a change without the main actor reading every line.
    let versions: [UInt64]
    /// Changes with what the page of lines the filter leaves holds, which older lines and search matches from
    /// the disk are part of.
    let extraVersion: UInt64
    /// The engine's history the lines are of: another gives other lines the same numbers. A connection
    /// that drops and comes back changes none of them.
    let history: String?
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String
    let allowedKinds: Set<RecordKindFilter>?
    let unfoldedKeys: Set<String>
    let foldEnabled: Bool
    let segments: [RecorderSegmentMeta]
    let host: HostID

    init(
        count: Int, firstSeq: UInt64?, lastSeq: UInt64?, shown: Int,
        versions: [UInt64], extraVersion: UInt64 = 0, history: String? = nil, window: WorkspaceWindow,
        pill: RecordPill, search: String,
        allowedKinds: Set<RecordKindFilter>? = nil,
        unfoldedKeys: Set<String> = [],
        foldEnabled: Bool = true,
        segments: [RecorderSegmentMeta] = [],
        host: HostID = .local
    ) {
        self.count = count
        self.firstSeq = firstSeq
        self.lastSeq = lastSeq
        self.shown = shown
        self.versions = versions
        self.extraVersion = extraVersion
        self.history = history
        self.window = window
        self.pill = pill
        self.search = search
        self.allowedKinds = allowedKinds
        self.unfoldedKeys = unfoldedKeys
        self.foldEnabled = foldEnabled
        self.segments = segments
        self.host = host
    }

    /// What the rows are chosen by, apart from the lines: rows added at the end under the same context are only more of the same list.
    var context: RecorderContext {
        RecorderContext(history: history, window: window, pill: pill, search: search, allowedKinds: allowedKinds)
    }
}

/// The span, filter and search the table's rows are chosen by.
struct RecorderContext: Hashable, Sendable {
    let history: String?
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String
    var allowedKinds: Set<RecordKindFilter>? = nil
}

struct RecorderModel: Sendable {
    enum FoldBracket: Equatable, Sendable {
        case top, mid, bot
    }

    /// The table formats only rows it draws.
    struct DisplayRow: Sendable, Identifiable, Equatable {
        let row: PresentedRecordLine
        /// Where its computer runs, which its words name.
        let host: HostID
        /// The port the line is about, when it names one by its row alone.
        let port: OpenedPort?
        /// The yes its Deny takes back.
        let takenBack: AskAction?

        var id: RecordLineID { row.id }
        var kind: EpistemicKind { row.kind }
        var line: RecordLine { row.line }
        /// Its words, which the filter looks in.
        var phrase: RecordPhrase { WorkbenchRecordFormatter.phrase(row, on: host, port: port, takenBack: takenBack) }
        /// The same as VoiceOver reads them.
        var plainText: String { phrase.text }

        nonisolated init(_ row: PresentedRecordLine, on host: HostID = .local, port: OpenedPort? = nil, takenBack: AskAction? = nil) {
            self.row = row
            self.host = host
            self.port = port
            self.takenBack = takenBack
        }

        static func == (lhs: DisplayRow, rhs: DisplayRow) -> Bool {
            lhs.id == rhs.id && lhs.port == rhs.port && lhs.takenBack == rhs.takenBack && RecorderModel.sameBytes(lhs.line.raw, rhs.line.raw)
        }
    }

    /// ≥3 consecutive filtered lines sharing a `WorkbenchFormat.foldKey`, kept oldest-first.
    struct FoldedRun: Sendable, Equatable {
        let foldKey: String
        let rows: [DisplayRow]
        /// Precomputed once off the main actor so `draw(_:)` never sums bytes across the run.
        let aggregatedMetric: String
        /// Factual summary for the collapsed row (equals `newest.plainText` when all rows are identical).
        let summaryText: String
        /// True when all rows represent the same repeated line (host, tool, or single file path).
        let isUniform: Bool

        nonisolated init(foldKey: String, rows: [DisplayRow]) {
            self.foldKey = foldKey
            self.rows = rows
            let computed = Self.computeSummaryAndMetric(for: rows)
            self.summaryText = computed.summary
            self.isUniform = computed.isUniform
            self.aggregatedMetric = computed.metric
        }

        var newest: DisplayRow { rows[rows.count - 1] }
        var oldest: DisplayRow { rows[0] }
        var count: Int { rows.count }
        var id: RecordLineID { newest.id }

        /// O(1) identity check so cell reuse during Inspector/Dock slides never walks every row.
        static func == (lhs: FoldedRun, rhs: FoldedRun) -> Bool {
            lhs.foldKey == rhs.foldKey
                && lhs.rows.count == rhs.rows.count
                && lhs.rows.first?.id == rhs.rows.first?.id
                && lhs.rows.last?.id == rhs.rows.last?.id
                && lhs.aggregatedMetric == rhs.aggregatedMetric
                && lhs.summaryText == rhs.summaryText
        }

        private nonisolated static func opBreakdown(of rows: [DisplayRow], limit: Int = 4) -> String {
            var counts: [String: Int] = [:]
            for item in rows {
                let op = item.line.fields["op"]?.stringValue ?? item.line.kind.rawValue
                counts[op, default: 0] += 1
            }
            let ranked = counts.sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            let shown = ranked.prefix(limit).map { "\(WorkbenchFormat.number($0.value)) \($0.key)" }
            if ranked.count > limit {
                return (shown + ["+\(ranked.count - limit) more"]).joined(separator: ", ")
            }
            return shown.joined(separator: ", ")
        }

        private nonisolated static func computeSummaryAndMetric(for rows: [DisplayRow]) -> (summary: String, isUniform: Bool, metric: String) {
            guard let newest = rows.last else { return ("", true, "") }
            let line = newest.line
            if newest.kind == .report {
                let ops = opBreakdown(of: rows)
                let summary = ops.isEmpty
                    ? "\(WorkbenchFormat.number(rows.count)) reports"
                    : "\(WorkbenchFormat.number(rows.count)) reports · \(ops)"
                return (summary, false, "")
            }
            switch line.kind {
            case .hostReached:
                if line.fields["denied"]?.boolValue == true { return (newest.plainText, true, "") }
                var bytesOut: UInt64 = 0
                var bytesIn: UInt64 = 0
                // A connection that only began has no count of bytes yet, which is not zero.
                guard rows.contains(where: { $0.line.fields["bytes_out"] != nil || $0.line.fields["bytes_in"] != nil }) else {
                    return (newest.plainText, true, "")
                }
                for item in rows {
                    bytesOut &+= item.line.fields["bytes_out"]?.uint64Value ?? 0
                    bytesIn &+= item.line.fields["bytes_in"]?.uint64Value ?? 0
                }
                return (newest.plainText, true, "↑ \(WorkbenchFormat.bytes(bytesOut)) ↓ \(WorkbenchFormat.bytes(bytesIn))")
            case .fileChange:
                let paths = rows.compactMap { $0.line.fields["path"]?.stringValue }.filter { !$0.isEmpty }
                let opsSet = Set(rows.compactMap { $0.line.fields["op"]?.stringValue }.filter { !$0.isEmpty })
                if let common = WorkbenchFormat.commonFilePrefix(of: paths) {
                    if !common.isSingleFile {
                        let uniqueFiles = Set(paths).count
                        let ops = opBreakdown(of: rows, limit: 3)
                        let summary = ops.isEmpty ? common.text : "\(common.text) · \(ops)"
                        return (summary, false, "\(WorkbenchFormat.number(uniqueFiles)) files")
                    } else if opsSet.count > 1 {
                        let ops = opBreakdown(of: rows, limit: 3)
                        let summary = ops.isEmpty ? common.text : "\(common.text) · \(ops)"
                        return (summary, false, WorkbenchFormat.recordMetric(for: line))
                    }
                }
                return (newest.plainText, true, WorkbenchFormat.recordMetric(for: line))
            default:
                return (newest.plainText, true, WorkbenchFormat.recordMetric(for: line))
            }
        }
    }

    /// One visual row in the Record virtual table, ordered newest-first.
    enum DisplayEntry: Sendable, Equatable {
        case segment(id: String, computerName: String, spanDetail: String)
        case folded(FoldedRun)
        case line(DisplayRow, bracket: FoldBracket?, foldKey: String?, foldCount: Int?)
        /// The date of the lines under it, where the one above is of another day: `ns` is the time of the
        /// line right under it.
        case day(id: String, ns: Int64)
    }

    /// Oldest first: by `seq` within each record, the records of the computers above this one first.
    let rows: [DisplayRow]
    /// Newest first display rows with ≥3 consecutive-run folding and cross-fork segment headers.
    let entries: [DisplayEntry]
    /// O(1) lookup from any contained line ID (including inside folded runs) to its entry index.
    let entryIndexByID: [RecordLineID: Int]
    private let index: LatestFirstRecordIndex
    private(set) var revision: LatestFirstRevision
    private(set) var entriesRevision: LatestFirstRevision
    let counts: [RecordPill: Int]
    /// Lines in the window before any pill or search.
    let totalInWindow: Int
    let version: Int
    let key: RecorderKey?
    /// Every row worked out for the lines of the last build, by its line, whether or not the pill and search show it: the next build takes a line whose text has not changed from here instead of working it out again.
    let built: [RecordLineID: DisplayRow]
    /// Which run of the helper wrote each line of the window, whether or not it shows.
    let helperRuns: HelperRuns

    static let empty = RecorderModel(
        rows: [], entries: [], entryIndexByID: [:], index: LatestFirstRecordIndex(lines: []),
        revision: LatestFirstRevision(generation: 0, end: 0),
        entriesRevision: LatestFirstRevision(generation: 0, end: 0),
        counts: [:], totalInWindow: 0, version: 0, key: nil, built: [:], helperRuns: HelperRuns([]))

    func displayRow(_ id: RecordLineID) -> Int? { index.displayRow(id, in: rows.lazy.map(\.line)) }

    func entryIndex(for id: RecordLineID) -> Int? {
        entryIndexByID[id]
    }

    /// The line a jump to `seq` means: that of `computer` when it is named, else this computer's,
    /// else, when `lines` hold no such line of it, that of the nearest computer it was forked from.
    static func wanted(_ seq: UInt64, of computer: UInt64?, own: UInt64, in lines: [RecordLine]) -> RecordLineID {
        let mine = RecordLineID(scope: .computer(computer ?? own), seq: seq)
        guard computer == nil, !lines.contains(where: { $0.seq == seq && $0.computer == mine.scope }),
              let other = lines.last(where: { $0.seq == seq })
        else { return mine }
        return RecordLineID(scope: other.computer, seq: seq)
    }

    /// `wanted`, or the oldest line held of its computer after it when it is not among `lines` and they are
    /// what is left of a longer record. A line held may be older than one let go of.
    static func oldestHeld(
        _ wanted: RecordLineID, in lines: [RecordLine], unreadable: [PresentedUnreadableLine], isCut: Bool
    ) -> RecordLineID {
        guard isCut, let oldest = lines.first(where: { $0.computer == wanted.scope && $0.seq >= wanted.seq }),
              !unreadable.contains(where: { $0.scope == wanted.scope && $0.line.seq == wanted.seq })
        else { return wanted }
        return oldest.lineID
    }

    func entry(for id: RecordLineID) -> DisplayEntry? {
        entryIndex(for: id).map { entries[$0] }
    }

    func newestLineID(inFoldKey foldKey: String) -> RecordLineID? {
        for entry in entries {
            if case .line(let row, _, let fk, _) = entry, fk == foldKey {
                return row.id
            }
        }
        return nil
    }

    func selectionSpan(for id: RecordLineID, fallbackComputer: UInt64) -> SelectedRecordTimeSpan? {
        guard let entry = entry(for: id) else { return nil }
        switch entry {
        case .segment, .day:
            return nil
        case .folded(let run):
            let cid: UInt64 = if case .computer(let c) = run.newest.id.scope { c } else { fallbackComputer }
            return SelectedRecordTimeSpan(computerId: cid, startNs: run.oldest.line.timeNs, endNs: run.newest.line.timeNs)
        case .line(let row, _, _, _):
            let cid: UInt64 = if case .computer(let c) = row.id.scope { c } else { fallbackComputer }
            return SelectedRecordTimeSpan(computerId: cid, startNs: row.line.timeNs, endNs: row.line.timeNs)
        }
    }

    /// `14:02:11.204` in the Mac's time zone, cutting milliseconds directly from integer nanoseconds.
    nonisolated static func clock(ns: Int64) -> String {
        WorkbenchFormat.clockWithMillis(ns: ns)
    }

    /// Whether two texts are the same bytes.
    nonisolated static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        FilePath.sameUTF8Bytes(lhs, rhs)
    }

    /// A snapshot can share its revision with the preceding one only if the rows that survived eviction still have the same identities and bytes.
    private func revision(after previous: RecorderModel, index: LatestFirstRecordIndex, version: Int) -> LatestFirstRevision {
        guard key?.context == previous.key?.context, let first = rows.first,
              let oldDisplay = previous.displayRow(first.id), let last = previous.rows.last,
              let newDisplay = index.displayRow(last.id, in: rows.lazy.map(\.line)),
              oldDisplay + 1 == rows.count - newDisplay
        else { return LatestFirstRevision(generation: version, end: rows.count) }

        let oldStart = previous.rows.count - 1 - oldDisplay
        let overlap = oldDisplay + 1
        let unchanged = (0..<overlap).allSatisfy { offset in
            let old = previous.rows[oldStart + offset]
            let new = rows[offset]
            return old.id == new.id && Self.sameBytes(old.line.raw, new.line.raw)
        }
        return unchanged
            ? LatestFirstRevision(generation: previous.revision.generation, end: previous.revision.end + newDisplay)
            : LatestFirstRevision(generation: version, end: rows.count)
    }

    private func entriesRevision(after previous: RecorderModel, version: Int, rowsReusedGeneration: Bool) -> LatestFirstRevision {
        guard rowsReusedGeneration,
              key?.context == previous.key?.context,
              key?.unfoldedKeys == previous.key?.unfoldedKeys,
              key?.segments == previous.key?.segments,
              let oldTop = previous.entries.first,
              !entries.isEmpty
        else { return LatestFirstRevision(generation: version, end: entries.count) }

        func sameShape(_ lhs: DisplayEntry, _ rhs: DisplayEntry) -> Bool {
            switch (lhs, rhs) {
            case (.segment(let idA, let nameA, let detA), .segment(let idB, let nameB, let detB)):
                idA == idB && nameA == nameB && detA == detB
            case (.day(let idA, _), .day(let idB, _)):
                idA == idB
            case (.folded(let a), .folded(let b)):
                a.foldKey == b.foldKey && a.count == b.count && a.oldest.id == b.oldest.id && a.newest.id == b.newest.id
            case (.line(let a, let brA, let fkA, let fcA), .line(let b, let brB, let fkB, let fcB)):
                a.id == b.id && brA == brB && fkA == fkB && fcA == fcB
            default:
                false
            }
        }

        let scanLimit = min(entries.count, 512)
        var inserted: Int?
        for idx in 0..<scanLimit where sameShape(entries[idx], oldTop) {
            inserted = idx
            break
        }
        guard let inserted else { return LatestFirstRevision(generation: version, end: entries.count) }
        let overlap = entries.count - inserted
        guard overlap > 0, overlap <= previous.entries.count else {
            return LatestFirstRevision(generation: version, end: entries.count)
        }
        for offset in 0..<overlap {
            if !sameShape(entries[inserted + offset], previous.entries[offset]) {
                return LatestFirstRevision(generation: version, end: entries.count)
            }
        }
        return LatestFirstRevision(generation: previous.entriesRevision.generation, end: previous.entriesRevision.end + inserted)
    }

    /// Builds newest-first `DisplayEntry` list with `≥3` consecutive-run folding and cross-fork segment headers.
    nonisolated static func buildEntries(
        from rows: [DisplayRow],
        unfoldedKeys: Set<String>,
        foldEnabled: Bool,
        segments: [RecorderSegmentMeta]
    ) -> [DisplayEntry]? {
        guard !rows.isEmpty else { return [] }
        // Split oldest-first `rows` into contiguous slices by computer scope.
        var slices: [(scope: RecordScope, range: Range<Int>)] = []
        var sliceStart = 0
        while sliceStart < rows.count {
            let scope = rows[sliceStart].id.scope
            var sliceEnd = sliceStart + 1
            while sliceEnd < rows.count, rows[sliceEnd].id.scope == scope {
                sliceEnd += 1
            }
            slices.append((scope: scope, range: sliceStart..<sliceEnd))
            sliceStart = sliceEnd
        }

        let segmentByScope = Dictionary(segments.map { ($0.scope, $0) }, uniquingKeysWith: { _, last in last })
        let showSegmentHeaders = segments.count > 1 || slices.count > 1
        var entries: [DisplayEntry] = []
        entries.reserveCapacity(min(rows.count, 4096) + slices.count)

        enum RunItem {
            case single(Int)
            case folded(range: Range<Int>, key: String)
        }

        // The day of the line above, going down the list.
        var day = WorkbenchDay()
        func openDay(_ row: DisplayRow) {
            guard !day.takes(row.line.timeNs) else { return }
            entries.append(.day(id: "day:\(scopePrefix(row.id.scope)):\(row.id.seq)", ns: row.line.timeNs))
        }

        for slice in slices.reversed() {
            if showSegmentHeaders {
                let meta = segmentByScope[slice.scope]
                let name = meta?.computerName ?? scopeName(slice.scope)
                let detail = meta?.spanDetail ?? ""
                entries.append(.segment(id: "seg:\(slice.scope):\(slice.range.lowerBound)", computerName: name, spanDetail: detail))
            }
            var items: [RunItem] = []
            var i = slice.range.lowerBound
            let end = slice.range.upperBound
            var key = foldEnabled ? WorkbenchFormat.foldKey(for: rows[i].line) : nil
            var runDay = WorkbenchDay()
            while i < end {
                if i & 255 == 0, Task.isCancelled { return nil }
                // The run of lines that share the key of line `i`, and the key of the line after it.
                var j = i + 1
                var nextKey: String?
                _ = runDay.takes(rows[i].line.timeNs)
                while foldEnabled, j < end {
                    nextKey = WorkbenchFormat.foldKey(for: rows[j].line)
                    guard key != nil, nextKey == key, runDay.takes(rows[j].line.timeNs) else { break }
                    j += 1
                }
                if j - i >= 3 {
                    items.append(.folded(range: i..<j, key: "\(scopePrefix(rows[i].id.scope)):\(rows[i].id.seq)"))
                } else {
                    for index in i..<j { items.append(.single(index)) }
                }
                i = j
                key = nextKey
            }

            for item in items.reversed() {
                switch item {
                case .single(let idx):
                    openDay(rows[idx])
                    entries.append(.line(rows[idx], bracket: nil, foldKey: nil, foldCount: nil))
                case .folded(let range, let runKey):
                    openDay(rows[range.upperBound - 1])
                    let prefix = scopePrefix(rows[range.lowerBound].id.scope)
                    let matchedUnfoldKey: String? = if unfoldedKeys.contains(runKey) {
                        runKey
                    } else if !unfoldedKeys.isEmpty {
                        rows[range].lazy.map { "\(prefix):\($0.id.seq)" }.first { unfoldedKeys.contains($0) }
                    } else {
                        nil
                    }
                    if let activeKey = matchedUnfoldKey {
                        for x in stride(from: range.upperBound - 1, through: range.lowerBound, by: -1) {
                            let bracket: FoldBracket =
                                x == range.upperBound - 1 ? .top : x == range.lowerBound ? .bot : .mid
                            entries.append(.line(rows[x], bracket: bracket, foldKey: activeKey, foldCount: range.count))
                        }
                    } else {
                        entries.append(.folded(FoldedRun(foldKey: runKey, rows: Array(rows[range]))))
                    }
                }
            }
        }
        return entries
    }

    private nonisolated static func scopePrefix(_ scope: RecordScope) -> String {
        switch scope {
        case .engine: "engine"
        case .computer(let id): "c\(id)"
        }
    }

    private nonisolated static func scopeName(_ scope: RecordScope) -> String {
        switch scope {
        case .engine: "engine"
        case .computer(let id): "computer #\(id)"
        }
    }

    /// The rows of `lines` (already those of the window) for a pill and a search. `held` are the
    /// records the app holds of their computers, where a line can name what an earlier one says.
    @concurrent
    nonisolated static func build(
        lines: [RecordLine], key: RecorderKey, version: Int, reusing previous: RecorderModel = .empty,
        held: [[RecordLine]] = []
    ) async -> RecorderModel? {
        let query = key.search
        let allowedKinds = key.allowedKinds
        var counts: [RecordPill: Int] = [:]
        var matched = 0
        var rows: [DisplayRow] = []
        var built: [RecordLineID: DisplayRow] = [:]
        built.reserveCapacity(lines.count)
        if query.isEmpty, allowedKinds == nil, key.pill == .all { rows.reserveCapacity(lines.count) }
        var openedPorts: OpenedPorts?
        var answersTakenBack: AnswersTakenBack?
        for (index, line) in lines.enumerated() {
            if index & 255 == 0, Task.isCancelled { return nil }
            let id = RecordLineID(scope: line.computer, seq: line.seq)
            var kept = previous.built[id].flatMap { sameBytes($0.line.raw, line.raw) ? $0 : nil }
            var port: OpenedPort?
            if OpenedPorts.names(line), kept?.port == nil {
                if openedPorts == nil { openedPorts = OpenedPorts(held.isEmpty ? [lines] : held) }
                port = openedPorts?.port(of: line)
                if port != nil { kept = nil }
            }
            var takenBack: AskAction?
            if AnswersTakenBack.mayTakeBack(line), kept?.takenBack == nil {
                if answersTakenBack == nil { answersTakenBack = AnswersTakenBack(held.isEmpty ? [lines] : held) }
                takenBack = answersTakenBack?.yes(takenBackBy: line)
                if takenBack != nil { kept = nil }
            }
            let display = kept ?? DisplayRow(PresentedRecordLine(line), on: key.host, port: port, takenBack: takenBack)
            if !query.isEmpty {
                let rawMatches = line.raw.localizedStandardContains(query)
                if !rawMatches && !display.phrase.holds(query) {
                    if let kept { built[id] = kept }
                    continue
                }
            }
            built[id] = display
            let group = RecordPill.of(display.row)
            counts[group, default: 0] += 1
            matched += 1
            let passes: Bool
            if let allowedKinds {
                passes = allowedKinds.contains(RecordKindFilter.of(display.row))
            } else {
                passes = key.pill == .all || key.pill == group
            }
            if passes { rows.append(display) }
        }
        if matched > 0 { counts[.all] = matched }
        guard let entries = buildEntries(
            from: rows, unfoldedKeys: key.unfoldedKeys, foldEnabled: key.foldEnabled, segments: key.segments)
        else { return nil }
        var entryIndexByID: [RecordLineID: Int] = [:]
        entryIndexByID.reserveCapacity(rows.count)
        for (idx, entry) in entries.enumerated() {
            switch entry {
            case .segment, .day:
                break
            case .line(let row, _, _, _):
                entryIndexByID[row.id] = idx
            case .folded(let run):
                for member in run.rows {
                    entryIndexByID[member.id] = idx
                }
            }
        }
        let index = LatestFirstRecordIndex(lines: rows.lazy.map(\.line))
        var model = RecorderModel(
            rows: rows, entries: entries, entryIndexByID: entryIndexByID, index: index,
            revision: LatestFirstRevision(generation: version, end: rows.count),
            entriesRevision: LatestFirstRevision(generation: version, end: entries.count),
            counts: counts, totalInWindow: lines.count, version: version, key: key, built: built, helperRuns: HelperRuns(lines))
        model.revision = model.revision(after: previous, index: index, version: version)
        let rowsReused = model.revision.generation == previous.revision.generation
        model.entriesRevision = model.entriesRevision(after: previous, version: version, rowsReusedGeneration: rowsReused)
        return model
    }
}
