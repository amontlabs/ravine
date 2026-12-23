import RavineClient

/// What the lines of one computer's record say of where its file changes belong, read a line at a
/// time in the order of the record, as the engine reads them (`engine/src/receipts/disk_tap.zig`,
/// whose names these are). A file's line comes to the record by another road than the line of the
/// checkpoint that holds the file, so where it stands says nothing: a disk tap names in each of its
/// lines the checkpoint the change came after.
///
/// Only the lines about files are placed here. What is missing of them is the engine's to say.
struct DiskPlaces: Sendable {
    /// A checkpoint taken: what comes after `before`, the one taken just before it on the same
    /// computer or 0, up to it. `restored`: the computer went back to its parent in between.
    struct Stretch: Hashable, Sendable {
        let id: UInt64
        let seq: UInt64
        let before: UInt64
        let restored: Bool
    }

    /// The version from which a disk tap's lines name checkpoints.
    private static let taggedVersion: UInt64 = 2

    /// The time of one helper: whether it may still run, the line it began at, the newest checkpoint
    /// before it, and the helper once it is heard.
    private struct Time {
        var on = false
        var from: UInt64 = 0
        var floor: UInt64 = 0
        var helper: Int?
        var heard = false
        /// The computer, which ran, went back from the checkpoint `id`: whether this helper is the one
        /// from before or the one after is not known until its first mark.
        var swap: Save?
    }

    private struct Save {
        let id: UInt64
        let seq: UInt64
    }

    /// A helper heard: its process, the checkpoint its first mark named, the line its first count
    /// opened at, and the newest mark read of it.
    private struct Helper {
        let process: UInt64
        let at: UInt64
        var newest: UInt64
        var born: UInt64?
    }

    /// A count of a disk tap; its helper, nil when its lines name no checkpoint; and the newest mark
    /// read of the helper before the count opened: an older line in it is one sent again.
    private struct Count {
        let helper: Int?
        let held: UInt64?
    }

    /// The first and the last line that name a checkpoint.
    private struct Span {
        let since: UInt64
        var first: UInt64
        var last: UInt64
    }

    private var runs = false
    private var ranWhenAsked = false
    private var wentBack = false
    private var taken: [Stretch] = []
    private var time = Time()
    private var helpers: [Helper] = []
    private var counts: [UInt64: Count] = [:]
    /// By `since`.
    private var spans: [Span] = []

    init() {}

    init(_ lines: [RecordLine]) {
        for line in lines { take(line) }
    }

    // MARK: The record's lines

    mutating func take(_ line: RecordLine) {
        switch line.source {
        case .engineEvent: engineLine(line)
        case .outside("disk_tap"):
            guard let count = Self.count(of: line), let since = line.fields["since"]?.uint64Value else { return }
            if line.isMomentMark { mark(count: count, since: since) } else { fact(seq: line.seq, since: since) }
        case .outside("recorder"): countLine(line)
        case .outside, .inside: return
        }
    }

    private static func count(of line: RecordLine) -> UInt64? {
        guard case .object(let count)? = line.fields["count"], count["n"]?.uint64Value != nil else { return nil }
        return count["id"]?.uint64Value
    }

    private mutating func fact(seq: UInt64, since: UInt64) {
        let at = spans.partitionPoint { $0.since < since }
        if at < spans.count, spans[at].since == since {
            spans[at].last = seq
        } else {
            spans.insert(Span(since: since, first: seq, last: seq), at: at)
        }
    }

    private mutating func engineLine(_ line: RecordLine) {
        switch line.kind {
        case .event(.computerState):
            switch line.fields["state"]?.stringValue {
            // A computer being made, restored or dropped keeps the helper it has until another line
            // says otherwise.
            case nil, "setting_up", "restoring", "dropping": return
            case "stopped":
                runs = false
                time.on = false
            default:
                runs = true
                if !time.on { time = Time(on: true, from: line.seq, floor: lastTaken) }
            }
        case .event(.operationStarted):
            guard ["create_checkpoint", "restore_checkpoint", "drop"].contains(line.fields["operation_kind"]?.stringValue) else { return }
            if !runs { time.on = false }
            ranWhenAsked = runs
        case .event(.computerCheckpoint):
            guard let id = line.fields["checkpoint"]?.uint64Value else { return }
            if line.taken == true { checkpoint(id, seq: line.seq) } else { back() }
        default: return
        }
    }

    private mutating func countLine(_ line: RecordLine) {
        guard line.kind == .mark, line.fields["mark"]?.stringValue == "count_open",
              case .object(let count)? = line.fields["count"], let id = count["id"]?.uint64Value,
              case .object(let source)? = count["source"], source["outside"]?.stringValue == "disk_tap"
        else { return }
        opened(
            id, seq: line.seq, process: line.fields["process"]?.uint64Value,
            tagged: (line.fields["source_version"]?.uint64Value ?? 0) >= Self.taggedVersion)
    }

    // MARK: What the engine says

    private var lastTaken: UInt64 { taken.last?.id ?? 0 }

    private mutating func checkpoint(_ id: UInt64, seq: UInt64) {
        // A record that shows a checkpoint twice, or one older than the last, is cut by the first.
        guard id > lastTaken else { return }
        taken.append(Stretch(id: id, seq: seq, before: lastTaken, restored: wentBack))
        wentBack = false
    }

    /// The computer went back to a checkpoint, from the last one taken. If it ran, another helper
    /// runs now, or ran.
    private mutating func back() {
        guard let last = taken.last else { return }
        let save = Save(id: last.id, seq: last.seq)
        // A time that begins at the save's own line is that other helper's, heard before this.
        if ranWhenAsked, time.from < save.seq {
            let unsure = time.helper.map { helpers[$0].born == nil && helpers[$0].at > save.seq } ?? false
            if unsure { time.swap = save } else { restarted(save) }
        }
        wentBack = true
    }

    /// The helper that ran is gone, and one started from the save runs, or ran.
    private mutating func restarted(_ save: Save) {
        time = Time(on: runs, from: save.seq, floor: save.id)
    }

    // MARK: What the recorder says of a disk tap's counts

    private mutating func opened(_ id: UInt64, seq: UInt64, process: UInt64?, tagged: Bool) {
        guard tagged else {
            counts[id] = Count(helper: nil, held: nil)
            time = Time(on: true, from: time.on ? time.from : seq, floor: lastTaken, heard: true)
            return
        }
        let known = process.flatMap { process in helpers.firstIndex { $0.process == process } }
        // A second helper heard across a restore: the first was the one from before the save.
        if time.on, time.helper != known, let save = time.swap { restarted(save) }
        let mine = time.on && (time.helper == nil ? !time.heard : time.helper == known)
        let helper = known ?? helpers.count
        if known == nil {
            helpers.append(Helper(process: process ?? 0, at: seq, newest: mine ? time.floor : lastTaken))
        }
        counts[id] = Count(helper: helper, held: helpers[helper].born == nil ? nil : helpers[helper].newest)
        if !mine { time = Time(on: true, from: seq, floor: lastTaken) }
        time.helper = helper
        time.heard = true
    }

    // MARK: What the disk tap says

    private mutating func mark(count: UInt64, since: UInt64) {
        guard let helper = counts[count]?.helper else { return }
        if helpers[helper].born == nil { firstMark(helper, since) }
        helpers[helper].newest = max(helpers[helper].newest, since)
    }

    /// A helper's first mark says where its disk was as it started. Checkpoints taken in its time and
    /// before that are an earlier helper's, never heard. One older than a save the computer went back
    /// from is of the helper from before.
    private mutating func firstMark(_ helper: Int, _ since: UInt64) {
        helpers[helper].born = since
        guard time.helper == helper else { return }
        let swap = time.swap
        time.swap = nil
        if let older = taken.last(where: { $0.seq <= time.from || $0.id <= since }), older.seq > time.from {
            time.from = older.seq
            time.floor = since
        } else if let swap, swap.id > since, time.on {
            restarted(swap)
        }
    }

    // MARK: The answers

    /// Whether some line of the record names a checkpoint, or may: else each stretch is cut by the
    /// places of its lines.
    var names: Bool { !helpers.isEmpty }

    /// The checkpoint `id`, taken on this computer.
    func stretch(of id: UInt64) -> Stretch? {
        let at = taken.partitionPoint { $0.id < id }
        return at < taken.count && taken[at].id == id ? taken[at] : nil
    }

    /// Whether `line` belongs to the stretch `s`; nil for a line that is cut by its place, as all
    /// others are.
    func holds(_ line: RecordLine, _ s: Stretch) -> Bool? {
        guard line.source == .outside("disk_tap") else { return nil }
        if line.isMomentMark { return false }
        guard let since = line.fields["since"]?.uint64Value else { return nil }
        guard since >= s.before, since < s.id else { return false }
        // A count that opened before the lines the app holds is taken at its word.
        guard let count = Self.count(of: line).flatMap({ counts[$0] }) else { return true }
        // One sent again in a new count names an older checkpoint than a mark the record held of an
        // earlier one, and so held the line before it.
        if let held = count.held, since < held { return false }
        // What a helper from before the save wrote after it was put away.
        if s.restored, let helper = count.helper, let born = helpers[helper].born, born < s.before { return false }
        return true
    }

    /// Whether `line` belongs to one of `stretches`, which follow one another; nil as `holds` says. One
    /// alone can hold it: the first that ends after the checkpoint the line names.
    func holds(_ line: RecordLine, amongOldestFirst stretches: [Stretch]) -> Bool? {
        guard line.source == .outside("disk_tap") else { return nil }
        if line.isMomentMark { return false }
        guard let since = line.fields["since"]?.uint64Value else { return nil }
        let at = stretches.partitionPoint { $0.id <= since }
        return at < stretches.count ? holds(line, stretches[at]) : false
    }

    /// Whether `line` says that changes of the disk are missing: a gap of a disk tap's count, or one it
    /// says itself.
    func saysMissing(_ line: RecordLine) -> Bool {
        switch (line.kind, line.source) {
        case (.diskGap, .outside("disk_tap")): return true
        case (.gap, .outside("recorder")):
            guard case .object(let count)? = line.fields["count"], let id = count["id"]?.uint64Value else { return false }
            return counts[id] != nil
        default: return false
        }
    }

    /// The lines that hold all `holds` may keep for `s`, the first and the last.
    func window(_ s: Stretch) -> ClosedRange<UInt64>? {
        var out: ClosedRange<UInt64>?
        for span in spans[spans.partitionPoint { $0.since < s.before }...] {
            guard span.since < s.id else { break }
            out = min(out?.lowerBound ?? span.first, span.first)...max(out?.upperBound ?? span.last, span.last)
        }
        return out
    }
}
