import Foundation
import RavineAppCore
import RavineClient

/// A line of the computer shown at or after the line its failed verification names: from that
/// line on, nothing in its record can be relied on, and its rail is drawn in carmine.
enum LensVerifyMark {
    static func isTampered(_ line: RecordLine, computer: UInt64, pin: VerifyPin?) -> Bool {
        line.computer == .computer(computer) && RecordIntegrity.isTampered(seq: line.seq, failedFrom: pin?.seq)
    }
}

/// The path of a file, told apart by its bytes: a disk can hold two files whose names differ only in
/// how an accent is written, which Swift's text calls equal.
struct FilePath: Hashable, Sendable {
    let text: String

    init(_ text: String) { self.text = text }

    static func sameUTF8Bytes(_ a: String, _ b: String) -> Bool {
        let (x, y) = (a.utf8, b.utf8)
        return x.count == y.count && x.elementsEqual(y)
    }

    static func == (a: FilePath, b: FilePath) -> Bool { sameUTF8Bytes(a.text, b.text) }

    func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

extension DiffRow {
    var file: FilePath { FilePath(path) }
}

/// The text of a `DiffRow`, from its own fields only: its kind as a letter and its size. The
/// engine's diff holds no line counts and no contents, so none are shown.
enum DiffRowText {
    static func letter(_ kind: DiffKind) -> String {
        switch kind {
        case .added: "A"
        case .removed: "D"
        case .changed: "M"
        }
    }

    /// `+1.2 KB` for a file added, `−420 B` for one removed, the change in size for one changed,
    /// and `–` when the size it needs is not known.
    static func size(_ row: DiffRow) -> String {
        switch row.kind {
        case .added:
            return row.sizeAfter.map { "+" + ByteText.of($0) } ?? "–"
        case .removed:
            return row.sizeBefore.map { "−" + ByteText.of($0) } ?? "–"
        case .changed:
            guard let before = row.sizeBefore, let after = row.sizeAfter else { return "–" }
            return ByteText.delta(from: before, to: after)
        }
    }

    /// What is said of a file the diff between two checkpoints does not list: one that changed after them,
    /// or was made and deleted between them.
    static func notListed(from: UInt64, to: UInt64) -> String { "Not among the changes from #\(from) to #\(to)." }

    /// The path as its row shows it.
    static func path(_ path: String) -> String { ShownText.inRow(path) }

    /// The rows whose path holds `query`, in any case.
    static func filter(_ rows: [DiffRow], query: String) -> [DiffRow] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rows }
        return rows.filter { RecordPhrase.finds(q, inName: $0.path) }
    }
}

/// A gap of the span, as a row of the file list: changes on the disk while Ravine missed lines
/// may have no line in the record.
struct DiffGapItem: Identifiable, Equatable {
    let id: String
    let text: String
    let time: String?
    /// The record's gap line; nil for a gap only the receipt names.
    let line: RecordLineID?
    var seq: UInt64? { line?.seq }
    var count: UInt64? = nil
    var source: String? = nil
    var why: String? = nil
    var tampered = false

    /// The record's gap lines, newest first, then the gaps the receipt names, but for those whose own
    /// line is listed. The receipt sends its oldest facts and the app holds the newest lines, so
    /// neither list has every gap of the span: one that cannot be told apart is listed twice. A line
    /// accounts for one gap, the last that matches it. A fact does not say whose record it is of, and
    /// each computer numbers its counts from one: across a fork a line is known to be among the facts
    /// only when the receipt sent them all.
    ///
    /// What files a diff is missing is the engine's to say (`diff`): some of it no line of the record
    /// says, some lines are held by the engine alone, and a line that says it (`fileGaps`, all that are
    /// held) can stand in the span of another checkpoint than the one it is about. Such a line gives its
    /// gap a time and a place to jump to. A last row counts the gaps the engine left out.
    ///
    /// `mayHideFiles` says whether a gap with these fields, of this computer or of one not known, may hide a
    /// change of a file: the others are in the Record and the receipt, not here.
    @MainActor
    static func of(
        lines: [RecordLine], receiptGaps: [PresentedFact], diff: CheckpointDiff? = nil, fileGaps: [RecordLine] = [],
        computer: UInt64, pin: VerifyPin?, acrossAFork: Bool = false, receiptIsWhole: Bool = false,
        mayHideFiles: (_ fields: [String: JSONValue], _ computer: UInt64?) -> Bool = { _, _ in true }
    ) -> [DiffGapItem] {
        let told = Told(diff, held: fileGaps)
        let lines = told.placed(among: lines).filter { line in
            guard EpistemicClassifier.classify(recordLine: line) == .gap, case .computer(let id) = line.computer else { return true }
            return mayHideFiles(line.fields, id)
        }
        let recorded = lines.filter { EpistemicClassifier.classify(recordLine: $0) == .gap }.reversed().map { line in
            DiffGapItem(
                id: "line:\(line.computer):\(line.seq)",
                text: WorkspaceRecordText.summary(line),
                time: WorkbenchFormat.clock(ns: line.timeNs),
                line: line.lineID,
                count: line.fields["count"]?.uint64Value,
                source: line.fields["source"]?.stringValue,
                why: line.fields["why"]?.stringValue,
                tampered: LensVerifyMark.isTampered(line, computer: computer, pin: pin))
        }
        var held: [[String: JSONValue]: Int] = [:]
        if !acrossAFork || receiptIsWhole {
            for line in lines where EpistemicClassifier.classify(recordLine: line) == .gap && !told.lines.contains(line.lineID) {
                held[line.fields, default: 0] += 1
            }
        }
        // A gap both the receipt and the diff name is one.
        var inReceipt: [String: Int] = [:]
        for fact in receiptGaps { inReceipt[fact.text, default: 0] += 1 }
        var facts = receiptGaps.enumerated().map { (id: "receipt:\($0.offset)", text: $0.element.text) }.filter { fact in
            !told.texts.contains(fact.text) && fields(of: fact.text).map { mayHideFiles($0, nil) } ?? true
        }
        for (index, gap) in (diff?.gaps ?? []).enumerated() where !told.texts.contains(gap.text) {
            if let left = inReceipt[gap.text], left > 0 {
                inReceipt[gap.text] = left - 1
            } else {
                facts.append((id: "diff:\(index)", text: gap.text))
            }
        }
        var named: [DiffGapItem] = []
        for (id, text) in facts.reversed() {
            if let fields = fieldsNamingALine(text), let left = held[fields], left > 0 {
                held[fields] = left - 1
            } else {
                named.append(DiffGapItem(id: id, text: RecordLineWords.gap(named: text) ?? text, time: nil, line: nil))
            }
        }
        var out = Array(recorded) + named.reversed()
        if let more = diff?.omittedGaps, more > 0 {
            out.append(DiffGapItem(id: "more", text: more == 1 ? "1 more gap" : "\(more.formatted()) more gaps", time: nil, line: nil))
        }
        return out
    }

    /// The lines held that say what the engine says a diff is missing.
    private struct Told {
        /// They, and the engine's words for each.
        var lines: Set<RecordLineID> = []
        var texts: Set<String> = []
        /// Those held that the engine does not say of this diff.
        private var others: Set<RecordLineID> = []
        private let held: [RecordLine]

        init(_ diff: CheckpointDiff?, held: [RecordLine]) {
            self.held = held
            guard let diff, let gaps = diff.gaps else { return }
            var named: [[String: JSONValue]: [RecordLine]] = [:]
            for line in held { named[line.fields, default: []].append(line) }
            let times = Dictionary(gaps.map { ($0.text, 1) }, uniquingKeysWith: +)
            // Two computers can each have a line with these fields: neither is then known to be the one.
            for gap in gaps where times[gap.text] == 1 {
                guard let fields = fieldsNamingALine(gap.text), let same = named[fields], same.count == 1 else { continue }
                lines.insert(same[0].lineID)
                texts.insert(gap.text)
            }
            if diff.omittedGaps == 0 { others = Set(held.map(\.lineID)).subtracting(lines) }
        }

        /// `span`, the lines of the diff's span by their places, with the lines about its missing files
        /// in the place of those that stand there, oldest first.
        func placed(among span: [RecordLine]) -> [RecordLine] {
            guard !lines.isEmpty || !others.isEmpty else { return span }
            let own = span.filter { !others.contains($0.lineID) }
            let there = Set(own.map(\.lineID))
            let elsewhere = held.filter { lines.contains($0.lineID) && !there.contains($0.lineID) }
            guard !elsewhere.isEmpty else { return own }
            var computers: [RecordScope: Int] = [:]
            for line in own where computers[line.computer] == nil { computers[line.computer] = computers.count }
            for line in elsewhere where computers[line.computer] == nil { computers[line.computer] = computers.count }
            return (own + elsewhere).sorted { (computers[$0.computer]!, $0.seq) < (computers[$1.computer]!, $1.seq) }
        }
    }

    /// Whether the Record, opened from the list, shows `line`: live, every line of this computer; for a
    /// receipt, its own lines.
    static func recordShows(_ line: RecordLineID, live: Bool, computer: UInt64, receiptLines: [RecordLine]) -> Bool {
        live ? line.scope == .computer(computer) : receiptLines.contains { $0.lineID == line }
    }

    /// Whether a gap with `fields`, attributed to `computer` or unknown across `computers`, may hide
    /// a change of a file according to the presenter's `sinceCheckpoint` answers.
    static func mayHideFiles(
        _ fields: [String: JSONValue],
        computer: UInt64?,
        among computers: [UInt64],
        since: [UInt64: PresenterSinceCheckpoint]
    ) -> Bool {
        (computer.map { [$0] } ?? computers).contains { since[$0]?.mayHideFiles(fields) ?? true }
    }

    /// Whether the receipt that begins at `from` holds lines of a computer `computer` was forked from.
    /// `own` are its own checkpoints. One that begins at the checkpoint it was forked at holds none.
    static func crossesAFork(
        segments: [PresenterReceiptSegment], bySeq: Bool, from: UInt64?, computer: UInt64, own: Set<UInt64>, forkedAt: UInt64?
    ) -> Bool {
        guard let from, from != forkedAt else { return false }
        return bySeq ? segments.contains { $0.computer != computer } : !own.contains(from)
    }

    static func crossesAFork(window: WorkspaceWindow, from: UInt64?, computer: UInt64, own: Set<UInt64>, forkedAt: UInt64?) -> Bool {
        guard let from, from != forkedAt else { return false }
        // Cut by line, the span names the computer of each piece: a restore makes several of one.
        return window.bySeq ? window.ancestors.contains { $0.computer != computer } : !own.contains(from)
    }

    private static func fields(of fact: String) -> [String: JSONValue]? {
        try? JSONDecoder().decode([String: JSONValue].self, from: Data(fact.utf8))
    }

    /// The fields of the line a fact was written from, when they name that line alone: the engine
    /// writes a fact as its line's own fields. A numbered line of a source holds its count and its
    /// number, and the recorder writes the lines missing at one place of a count once. Nil for a text
    /// cut to fit, for a line of no count, and for a silence, which a source can fall into twice at
    /// one place.
    private static func fieldsNamingALine(_ fact: String) -> [String: JSONValue]? {
        guard let fields = fields(of: fact),
              case .object(let count)? = fields["count"], count["n"] != nil || fields["missing"] != nil
        else { return nil }
        return fields
    }
}

extension DiffKind {
    var workspaceTitle: String {
        switch self {
        case .added: "Added"
        case .removed: "Removed"
        case .changed: "Changed"
        }
    }
}

/// The files the record says changed since the computer's disk was last at a checkpoint. The engine
/// diffs checkpoints alone and reads no disk that is still being written, so this list is the record's:
/// a file changed and changed back is on it.
struct DiffSince: Equatable {
    let checkpoint: UInt64
    /// One line for each path, the newest, newest first.
    let files: [RecordLine]
    /// All lines held that say changes of files are missing, oldest first.
    let fileGaps: [RecordLine]
    let whole: SpanWholeness
    private let source: PresenterSinceCheckpoint

    init?(since: PresenterSinceCheckpoint, isStale: Bool = false) {
        guard let checkpoint = since.checkpoint else { return nil }
        self.checkpoint = checkpoint
        source = since
        var seen: Set<FilePath> = []
        files = since.fileChangeLines.reversed().filter { line in
            line.fields["path"]?.stringValue.map { seen.insert(FilePath($0)).inserted } ?? true
        }
        fileGaps = since.fileGapLines
        whole = SpanWholeness(
            gapCount: since.fileGapCount, isCut: since.isCut, unreadableCount: since.unreadableCount, isStale: isStale)
    }

    @MainActor
    init?(bridge: PresenterBridge, computer: UInt64, on host: HostID? = nil, isStale: Bool = false) {
        guard let since = try? bridge.sinceCheckpoint(computer: computer, on: host) else { return nil }
        self.init(since: since, isStale: isStale)
    }

    /// Whether a gap with `fields` may hide a change of a file (`otherCounts`-backed).
    func mayHideFiles(_ fields: [String: JSONValue]) -> Bool { source.mayHideFiles(fields) }

    func shown(_ query: String) -> [RecordLine] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return files }
        return files.filter { RecordPhrase.finds(q, inName: $0.fields["path"]?.stringValue ?? "") }
    }

    /// What stands in place of the files when none is shown.
    func emptyText(filtered: Bool) -> String {
        if filtered, !files.isEmpty { return LensEmptyText.diff(filtered: true) }
        return "No file change recorded since #\(checkpoint)" + (whole.mayLackLines ? ", but lines may be missing." : ".")
    }
}
