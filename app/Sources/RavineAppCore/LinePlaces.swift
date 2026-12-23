import RavineClient

/// What the lines of one computer's record say of where the lines of its helper's sources belong, read
/// a line at a time in the order of the record, as the engine reads them (`Taps` in
/// `engine/src/receipts/tap.zig`, whose names these are). What a source says comes to the record by
/// another road than the line of the checkpoint that holds it, so where a line stands says nothing: a
/// source names in each of its lines the checkpoint that what it says came after.
///
/// Only the lines of the sources are placed here. What is missing of them is the engine's to say.
struct LinePlaces: Sendable {
    /// A source of the helper's.
    enum Which: CaseIterable, Sendable {
        case boundary, diskTap, kernelRing, programAccount

        /// The source that wrote a line; nil for the engine, the recorder and any other.
        init?(_ source: RecordSource) {
            switch source {
            case .outside("boundary"): self = .boundary
            case .outside("disk_tap"): self = .diskTap
            case .inside("kernel_ring"): self = .kernelRing
            case .inside("cli_report"): self = .programAccount
            default: return nil
            }
        }

        /// The source a count's opening names.
        init?(opening count: [String: JSONValue]) {
            guard case .object(let source)? = count["source"] else { return nil }
            if let who = source["outside"]?.stringValue {
                self.init(.outside(who))
            } else if let who = source["inside"]?.stringValue {
                self.init(.inside(who))
            } else { return nil }
        }
    }

    /// A checkpoint taken: what comes after `before`, the one taken just before it on the same
    /// computer or 0, up to it. `restored`: the computer went back to its parent in between.
    struct Stretch: Hashable, Sendable {
        let id: UInt64
        let seq: UInt64
        let before: UInt64
        let restored: Bool
    }

    /// The version from which a source's lines name checkpoints.
    private static let taggedVersion: UInt64 = 2

    private var taps: [Which: LineTap] = Dictionary(uniqueKeysWithValues: Which.allCases.map { ($0, LineTap()) })

    init() {}

    init(_ lines: [RecordLine]) {
        for line in lines { take(line) }
    }

    mutating func take(_ line: RecordLine) {
        switch line.source {
        case .engineEvent: for which in Which.allCases { taps[which]!.engineLine(line) }
        case .outside("recorder"): countLine(line)
        case .outside, .inside:
            guard let which = Which(line.source) else { return }
            taps[which]!.ownLine(line)
        }
    }

    private mutating func countLine(_ line: RecordLine) {
        guard line.kind == .mark, line.fields["mark"]?.stringValue == "count_open",
              case .object(let count)? = line.fields["count"], let id = count["id"]?.uint64Value, let which = Which(opening: count)
        else { return }
        let tagged = (line.fields["source_version"]?.uint64Value ?? 0) >= Self.taggedVersion
        taps[which]!.opened(id, seq: line.seq, process: line.fields["process"]?.uint64Value, tagged: tagged)
        // An older helper may lack a source: nothing is waited for of one that would name no
        // checkpoint. The disk tap named them before the others did, so one of those says nothing of it.
        if !tagged {
            for other in Which.allCases where other != .diskTap || which == .diskTap { taps[other]!.namesNone() }
        }
    }

    /// Whether some line of the record names a checkpoint, or may: else each stretch is cut by the
    /// places of its lines.
    var names: Bool { taps.values.contains(where: \.names) }

    /// The checkpoint `id`, taken on this computer. The engine's lines alone say it, so it is the same
    /// for each source.
    func stretch(of id: UInt64) -> Stretch? { taps[.diskTap]!.stretch(of: id) }

    /// The checkpoint the computer's disk was last at, taken or gone back to, and the line that says so.
    var lastPlace: (checkpoint: UInt64, seq: UInt64)? { taps[.diskTap]!.lastPlace }

    /// What comes after the last checkpoint taken. No line says yet where it ends.
    var open: Stretch { taps[.diskTap]!.open }

    /// Whether `line` belongs to one of `stretches`, which follow one another, the oldest first; nil for a
    /// line that is cut by its place, as all others are. One stretch alone can hold it: the first that ends
    /// after the checkpoint the line names.
    func holds(_ line: RecordLine, amongOldestFirst stretches: [Stretch]) -> Bool? {
        guard let which = Which(line.source) else { return nil }
        if line.isMomentMark { return false }
        guard let since = line.fields["since"]?.uint64Value else { return nil }
        let at = stretches.partitionPoint { $0.id <= since }
        return at < stretches.count && taps[which]!.holds(line, since: since, stretches[at])
    }

    /// Whether `line` says that changes of the disk are missing: a gap of a disk tap's count, or one it
    /// says itself.
    func saysFilesMissing(_ line: RecordLine) -> Bool {
        switch (line.kind, line.source) {
        case (.diskGap, .outside("disk_tap")): return true
        case (.gap, .outside("recorder")):
            guard case .object(let count)? = line.fields["count"], let id = count["id"]?.uint64Value else { return false }
            return taps[.diskTap]!.counts(id)
        default: return false
        }
    }

    /// Whether what a gap with `fields` lacks may be a change of a file. Only the disk tap says those: a
    /// gap that names another source, or a count another source opened, hides none. One whose source is
    /// not known may.
    func mayHideFiles(_ fields: [String: JSONValue]) -> Bool {
        if let which = Which(opening: fields) { return which == .diskTap }
        guard case .object(let count)? = fields["count"], let id = count["id"]?.uint64Value else { return true }
        return taps[.diskTap]!.counts(id) || !taps.values.contains { $0.counts(id) }
    }

    /// The lines that hold all `holds` may keep for `s`, the first and the last.
    func window(_ s: Stretch) -> ClosedRange<UInt64>? {
        taps.values.compactMap { $0.window(s) }.reduce(nil) { out, w in
            min(out?.lowerBound ?? w.lowerBound, w.lowerBound)...max(out?.upperBound ?? w.upperBound, w.upperBound)
        }
    }
}

/// What a record says of the lines of one source.
private struct LineTap: Sendable {
    typealias Stretch = LinePlaces.Stretch

    /// The time of one helper: whether it may still run, the line it began at, and the helper once it
    /// is heard.
    private struct Time {
        var on = false
        var from: UInt64 = 0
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

    /// A helper heard: its process, the line its first count opened at, the checkpoint its first mark
    /// named, and its marks read.
    private struct Helper {
        let process: UInt64
        let at: UInt64
        var born: UInt64?
        var marks = Marks()
    }

    /// The newest mark read of a helper, and the newest that says no line from before it is to come.
    private struct Marks {
        var any: UInt64?
        var whole: UInt64?
    }

    /// A count of the source; its helper, nil when its lines name no checkpoint; the marks read of the
    /// helper before the count opened; and the last line of the count that is one of those again.
    private struct Count {
        let helper: Int?
        var held = Marks()
        var again: UInt64 = 0

        /// Whether the line numbered `seq`, which names the checkpoint `since`, is one the record held in
        /// an earlier count, as the engine tells it (`sentAgain` in `engine/src/receipts/tap.zig`).
        func sentAgain(_ seq: UInt64, since: UInt64) -> Bool {
            seq < again || held.whole.map { since < $0 } ?? false
        }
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
    private(set) var lastPlace: (checkpoint: UInt64, seq: UInt64)?
    private var time = Time()
    private var helpers: [Helper] = []
    private var counts: [UInt64: Count] = [:]
    /// By `since`.
    private var spans: [Span] = []

    // MARK: The record's lines

    /// Takes in a line of the source.
    mutating func ownLine(_ line: RecordLine) {
        guard let count = Self.count(of: line), let since = line.fields["since"]?.uint64Value else { return }
        if line.isMomentMark {
            mark(count: count, seq: line.seq, since: since, unread: line.fields["unread"]?.boolValue == true)
        } else {
            fact(seq: line.seq, since: since)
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

    mutating func engineLine(_ line: RecordLine) {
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
                if !time.on { time = Time(on: true, from: line.seq) }
            }
        case .event(.operationStarted):
            guard ["create_checkpoint", "restore_checkpoint", "drop"].contains(line.fields["operation_kind"]?.stringValue) else { return }
            if !runs { time.on = false }
            ranWhenAsked = runs
        case .event(.computerCheckpoint):
            guard let id = line.fields["checkpoint"]?.uint64Value else { return }
            lastPlace = (id, line.seq)
            if line.taken == true { checkpoint(id, seq: line.seq) } else { back() }
        default: return
        }
    }

    // MARK: What the engine says

    private var lastTaken: UInt64 { taken.last?.id ?? 0 }

    var open: Stretch { Stretch(id: .max, seq: .max, before: lastTaken, restored: wentBack) }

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
        time = Time(on: runs, from: save.seq)
    }

    // MARK: What the recorder says of the source's counts

    mutating func opened(_ id: UInt64, seq: UInt64, process: UInt64?, tagged: Bool) {
        guard tagged else {
            counts[id] = Count(helper: nil)
            time = Time(on: true, from: time.on ? time.from : seq, heard: true)
            return
        }
        let known = process.flatMap { process in helpers.firstIndex { $0.process == process } }
        // A second helper heard across a restore: the first was the one from before the save.
        if time.on, time.helper != known, let save = time.swap { restarted(save) }
        let mine = time.on && (time.helper == nil ? !time.heard : time.helper == known)
        let helper = known ?? helpers.count
        if known == nil {
            helpers.append(Helper(process: process ?? 0, at: seq))
        }
        counts[id] = Count(helper: helper, held: helpers[helper].marks)
        if !mine { time = Time(on: true, from: seq) }
        time.helper = helper
        time.heard = true
    }

    /// The helper that runs names no checkpoint, if it has the source at all.
    mutating func namesNone() {
        if time.helper == nil { time.heard = true }
    }

    // MARK: What the source says

    /// `unread`: the mark says that some lines from before it may still come.
    private mutating func mark(count: UInt64, seq: UInt64, since: UInt64, unread: Bool) {
        guard let helper = counts[count]?.helper else { return }
        if helpers[helper].born == nil { firstMark(helper, since) }
        if let any = counts[count]?.held.any, since <= any { counts[count]?.again = seq }
        helpers[helper].marks.any = max(helpers[helper].marks.any ?? 0, since)
        if !unread { helpers[helper].marks.whole = max(helpers[helper].marks.whole ?? 0, since) }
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
        } else if let swap, swap.id > since, time.on {
            restarted(swap)
        }
    }

    // MARK: The answers

    var names: Bool { !helpers.isEmpty }

    /// Whether `id` is a count of the source.
    func counts(_ id: UInt64) -> Bool { counts[id] != nil }

    func stretch(of id: UInt64) -> Stretch? {
        let at = taken.partitionPoint { $0.id < id }
        return at < taken.count && taken[at].id == id ? taken[at] : nil
    }

    /// Whether `line` of the source, which names the checkpoint `since`, belongs to the stretch `s`.
    func holds(_ line: RecordLine, since: UInt64, _ s: Stretch) -> Bool {
        guard since >= s.before, since < s.id else { return false }
        // A count that opened before the lines the app holds is taken at its word.
        guard let count = Self.count(of: line).flatMap({ counts[$0] }) else { return true }
        if count.sentAgain(line.seq, since: since) { return false }
        // What a helper from before the save did after it was put away.
        if s.restored, let helper = count.helper, let born = helpers[helper].born, born < s.before { return false }
        return true
    }

    func window(_ s: Stretch) -> ClosedRange<UInt64>? {
        var out: ClosedRange<UInt64>?
        for span in spans[spans.partitionPoint { $0.since < s.before }...] {
            guard span.since < s.id else { break }
            out = min(out?.lowerBound ?? span.first, span.first)...max(out?.upperBound ?? span.last, span.last)
        }
        return out
    }
}
