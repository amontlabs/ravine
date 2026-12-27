import Darwin
import RavineClient
import Synchronization

/// The number of one read the store asked of the engine. Numbers are given by the store in
/// order and never twice, not even after a wipe, a drop or a new connection, so an answer is
/// tied to the one read that asked for it.
struct ReadNumber: Hashable, Sendable, Comparable {
    let value: UInt64

    static func < (a: ReadNumber, b: ReadNumber) -> Bool { a.value < b.value }
}

/// What asking for a read does.
enum ReadAsk: Equatable, Sendable {
    /// Read `number` now; `full` asks for the whole of a record.
    case start(ReadNumber, full: Bool)
    /// A read is under way: wait for `number`, which starts once it answered.
    case wait(ReadNumber)

    /// The read whose end answers this ask.
    var number: ReadNumber {
        switch self {
        case .start(let n, _), .wait(let n): n
        }
    }
}

/// What a read's answer that was kept leads to.
enum ReadSettled: Equatable, Sendable {
    /// Nothing more is under way.
    case done
    /// Read `number` now, as the next one asked.
    case startNext(ReadNumber, full: Bool)
}

/// Where one read of the engine stands: what the last read answered, and which read is under
/// way. A value once read is kept while it is read again and when a later read fails, so a
/// refresh never blanks what is shown. A read the engine cannot do yet shows as unsupported,
/// never as empty data.
///
/// At most one read of an entry is under way at a time; one asked meanwhile waits as the next,
/// and every ask made while that next waits joins it. Only the answer of the read under way is
/// kept (`OneLiveReadPerKey`, `NoOlderAnswerKept`), so an older answer never replaces a newer.
public struct LoadState<Value: Sendable & Equatable>: Equatable, Sendable {
    /// What the last read kept said.
    public enum Answer: Equatable, Sendable {
        case value(Value)
        /// The last read failed; `kept` is the value read before it, if any.
        case failed(RavineError, kept: Value?)
        /// The engine answered `not_supported_in_mvp`: the text says so to the person.
        case unsupported(reason: String)
    }

    /// The read under way, and the one asked to follow it.
    enum Reading: Equatable, Sendable {
        case one(ReadNumber)
        /// `next` starts once the first answered. `full` is whether any ask it holds asked for
        /// the whole of a record.
        case oneThenAgain(ReadNumber, next: ReadNumber, full: Bool)

        /// The read whose answer is kept.
        var current: ReadNumber {
            switch self {
            case .one(let n), .oneThenAgain(let n, _, _): n
            }
        }
    }

    public private(set) var answer: Answer?
    private(set) var reading: Reading?

    public init() {}

    /// An entry that holds `value` and reads nothing.
    public init(value: Value) {
        answer = .value(value)
    }

    /// An entry that holds `answer` and reads nothing.
    public init(answer: Answer) {
        self.answer = answer
    }

    public static var idle: LoadState { LoadState() }

    public var isLoading: Bool { reading != nil }

    /// The last value read, if any: kept when a later read failed.
    public var value: Value? {
        switch answer {
        case .value(let v): v
        case .failed(_, let kept): kept
        case .unsupported, nil: nil
        }
    }

    /// Why the last read failed, if it did.
    public var error: RavineError? {
        if case .failed(let e, _) = answer { return e }
        return nil
    }

    /// Set when the engine answered `not_supported_in_mvp`.
    public var unsupportedReason: String? {
        if case .unsupported(let reason) = answer { return reason }
        return nil
    }

    /// A read is asked. `number` gives a new read number, and is called only when one is needed.
    mutating func ask(full: Bool, number: () -> ReadNumber) -> ReadAsk {
        switch reading {
        case nil:
            let n = number()
            reading = .one(n)
            return .start(n, full: full)
        case .one(let n):
            let m = number()
            reading = .oneThenAgain(n, next: m, full: full)
            return .wait(m)
        case .oneThenAgain(let n, let m, let f):
            // A whole read asked once stays asked, whatever is asked after it.
            reading = .oneThenAgain(n, next: m, full: f || full)
            return .wait(m)
        }
    }

    /// Read `number` answered `result`. Kept only when `number` is the read under way; nil when
    /// the answer is dropped and nothing changed.
    mutating func settle(_ number: ReadNumber, _ result: Result<Value, RavineError>) -> ReadSettled? {
        guard let reading, reading.current == number else { return nil }
        switch result {
        case .success(let v):
            answer = .value(v)
        case .failure(let e) where e.code == .notSupportedInMvp:
            answer = .unsupported(reason: e.userMessage)
        case .failure(let e):
            answer = .failed(e, kept: value)
        }
        switch reading {
        case .one:
            self.reading = nil
            return .done
        case .oneThenAgain(_, let m, let f):
            self.reading = .one(m)
            return .startNext(m, full: f)
        }
    }

    /// Every read under way or asked is dropped: their answers are not kept. Returns their
    /// numbers, so whoever waits on them is told. What was read stays.
    mutating func abandon() -> [ReadNumber] {
        defer { reading = nil }
        switch reading {
        case nil: return []
        case .one(let n): return [n]
        case .oneThenAgain(let n, let m, _): return [n, m]
        }
    }
}

/// A cache that keeps the `capacity` most recently used entries. Reading an entry counts as a
/// use. The order of use is kept apart from the values, so a read from a view marks it used
/// without changing anything a view observes.
///
/// It is a value: a change to one copy is copied first (copy on write), so it never reaches
/// another copy. A read of a copy that shares the order with another before either changed
/// marks the entry used in both; only the order of use is shared, never a value.
public struct LRUCache<Key: Hashable & Sendable, Value: Sendable & Equatable>: Equatable, Sendable {
    public let capacity: Int
    private var values: [Key: Value] = [:]
    private var recency = Recency()

    /// The keys, least recently used first.
    private final class Recency: Sendable {
        let order = Mutex<[Key]>([])

        func touch(_ key: Key) {
            order.withLock { o in
                if let i = o.firstIndex(of: key) { o.remove(at: i) }
                o.append(key)
            }
        }

        func copy() -> Recency {
            let c = Recency()
            let order = self.order.withLock { $0 }
            c.order.withLock { $0 = order }
            return c
        }
    }

    /// Gives this copy an order of its own before it changes.
    private mutating func ownRecency() {
        if !isKnownUniquelyReferenced(&recency) { recency = recency.copy() }
    }

    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
    }

    public static func == (a: LRUCache, b: LRUCache) -> Bool {
        a.capacity == b.capacity && a.values == b.values
    }

    public var count: Int { values.count }
    public var keys: [Key] { recency.order.withLock { $0 } }

    /// The value, which counts as a use.
    public subscript(key: Key) -> Value? {
        guard let v = values[key] else { return nil }
        recency.touch(key)
        return v
    }

    /// The value, without counting as a use.
    func peek(_ key: Key) -> Value? { values[key] }

    /// Sets `key` to `value`, which counts as a use, and returns the values evicted to stay
    /// within `capacity`. An entry for which `protecting` is true is never evicted: the cache
    /// then holds more than `capacity` only while more than `capacity` entries are protected.
    @discardableResult
    public mutating func set(_ key: Key, _ value: Value, protecting: (Value) -> Bool = { _ in false }) -> [Value] {
        ownRecency()
        values[key] = value
        recency.touch(key)
        let values = self.values
        let evicted: [Key] = recency.order.withLock { o in
            guard o.count > capacity else { return [] }
            var over = o.count - capacity
            var drop: [Key] = []
            for k in o where over > 0 && k != key {
                guard let v = values[k], !protecting(v) else { continue }
                drop.append(k)
                over -= 1
            }
            let dropped = Set(drop)
            o.removeAll { dropped.contains($0) }
            return drop
        }
        return evicted.compactMap { self.values.removeValue(forKey: $0) }
    }

    /// Removes the entries whose key `shouldRemove` names, and returns their values.
    @discardableResult
    public mutating func removeAll(where shouldRemove: (Key) -> Bool = { _ in true }) -> [Value] {
        ownRecency()
        let gone = values.keys.filter(shouldRemove)
        let removed = gone.compactMap { values.removeValue(forKey: $0) }
        let goneSet = Set(gone)
        recency.order.withLock { $0.removeAll { goneSet.contains($0) } }
        return removed
    }

    /// Changes every value in place, without counting as a use.
    mutating func modifyAll(_ change: (inout Value) -> Void) {
        for key in Array(values.keys) { change(&values[key]!) }
    }
}

/// Exact on-disk line and report counts for a computer's record, returned by `record.browse`.
public struct RecordDiskStats: Equatable, Sendable {
    public let totalLines: UInt64
    public let reportCount: UInt64

    public init(totalLines: UInt64, reportCount: UInt64) {
        self.totalLines = totalLines
        self.reportCount = reportCount
    }
}

/// The lines of one computer's record the app holds: sorted by `seq`, each `seq` once, at most
/// `capacity` of them and at most `byteCapacity` bytes of them (the newest). Lines this build
/// cannot read are held in their place beside them, and count toward both bounds.
public struct RecordLog: Equatable, Sendable {
    public static let capacity = 10_000
    /// The bytes of lines held, as stored: a few lines of a megabyte each must not hold the app's
    /// memory where 10,000 short ones would not.
    public static let byteCapacity = 64 * 1024 * 1024
    /// The part of each bound that reports keep when facts would fill it. Past it, the oldest
    /// report goes before any fact does: a kernel reports more of one boot than the app holds,
    /// and what Ravine observed itself must not go to make room for that.
    private static let reportShare = 4
    /// What the app holds of a record, said to the person: "the newest 10,000 lines, up to
    /// 64 MiB, with older reports left out before facts".
    public static var limitText: String {
        "the newest \(capacity.formatted()) lines, up to \(byteCapacity / (1024 * 1024)) MiB, with older reports left out before facts"
    }

    /// The span the lines left out lie in. Lines held may lie in it too: a fact stays where the
    /// reports around it went.
    public struct LeftOut: Equatable, Sendable {
        public private(set) var seqs: ClosedRange<UInt64>
        public private(set) var times: ClosedRange<Int64>

        fileprivate mutating func add(seqs s: ClosedRange<UInt64>, times t: ClosedRange<Int64>) {
            seqs = min(seqs.lowerBound, s.lowerBound)...max(seqs.upperBound, s.upperBound)
            times = min(times.lowerBound, t.lowerBound)...max(times.upperBound, t.upperBound)
        }

        fileprivate init(seqs: ClosedRange<UInt64>, times: ClosedRange<Int64>) {
            self.seqs = seqs
            self.times = times
        }
    }

    /// The lines read, oldest first.
    public private(set) var lines: [RecordLine] = []
    /// The lines this build cannot read, oldest first. None of them is a fact, a report or a gap.
    public private(set) var unreadable: [UnreadableRecordLine] = []
    /// Where the lines left out to stay within `capacity` and `byteCapacity` lie; nil when none was.
    public private(set) var leftOut: LeftOut?
    /// Where facts (or unreadable lines) left out lie; nil when every fact stayed in memory.
    public private(set) var factsLeftOut: LeftOut?
    /// Where unverified inside reports left out lie; nil when every report stayed in memory.
    public private(set) var reportsLeftOut: LeftOut?
    /// Lines were left out to stay within `capacity` and `byteCapacity`.
    public var isTruncated: Bool { leftOut != nil }
    /// The bytes of every line held, as stored, kept as lines come and go.
    public private(set) var byteCount = 0
    /// How many of `lines` are reports, and their bytes as stored (used for eviction share).
    private var reportCount = 0
    /// How many visible (non-`checkpoint_moment`) reports are currently held in memory.
    public private(set) var visibleReportCount = 0
    public var heldReportCount: Int { visibleReportCount }
    private var reportBytes = 0
    /// The highest seq read: a read that goes on from here asks for the lines past it. It stays
    /// when the line itself was left out to stay within the bounds.
    public private(set) var lastSeq: UInt64?
    /// Whether `lines` has non-decreasing `timeNs`, maintained incrementally so callers like
    /// `StratumProfile` can stop scanning once past the rolling time window.
    private(set) var timestampsMonotonic = true
    /// The record's first `computer_added` line read, and what it says of where its computer came from. It
    /// stays when the line itself was left out to stay within the bounds.
    private var added: Added?
    var origin: ComputerOrigin? { added?.origin }
    /// Where the lines of the helper's sources belong, as every line read says: it stays when lines were left
    /// out to stay within the bounds.
    private(set) var places = LinePlaces()

    private struct Added: Equatable, Sendable {
        let seq: UInt64
        let origin: ComputerOrigin

        init?(_ line: RecordLine) {
            guard let origin = line.reading.origin else { return nil }
            seq = line.seq
            self.origin = origin
        }
    }

    public static func == (lhs: RecordLog, rhs: RecordLog) -> Bool {
        lhs.lines == rhs.lines && lhs.unreadable == rhs.unreadable && lhs.leftOut == rhs.leftOut
            && lhs.factsLeftOut == rhs.factsLeftOut && lhs.reportsLeftOut == rhs.reportsLeftOut
            && lhs.byteCount == rhs.byteCount && lhs.lastSeq == rhs.lastSeq && lhs.added == rhs.added
    }

    public init(lines: [RecordLine] = []) {
        merge(lines)
    }

    public init(entries: [RecordEntry]) {
        merge(entries: entries)
    }

    /// Whether lines of the record may be missing from `lines`: older ones were left out, or a
    /// line held could not be read.
    public var mayLackLines: Bool { isTruncated || !unreadable.isEmpty }

    /// Whether the line numbered `seq` is held and was read.
    public func holds(seq: UInt64) -> Bool {
        let at = lines.partitionPoint { $0.seq < seq }
        return at < lines.count && lines[at].seq == seq
    }

    /// Every line held, read or not, oldest first.
    public var entries: [RecordEntry] {
        guard !unreadable.isEmpty else { return lines.map(RecordEntry.line) }
        var out: [RecordEntry] = []
        out.reserveCapacity(lines.count + unreadable.count)
        var li = 0
        var ui = 0
        while li < lines.count || ui < unreadable.count {
            if ui < unreadable.count,
               li == lines.count || unreadable[ui].position < RecordPosition(seq: lines[li].seq, sub: 0) {
                out.append(.unreadable(unreadable[ui]))
                ui += 1
            } else {
                out.append(.line(lines[li]))
                li += 1
            }
        }
        return out
    }

    /// Whether this log and `other` hold the same lines byte for byte, including the truncation
    /// flag and where the computer came from. Swift's `String ==` treats canonically equivalent Unicode sequences as equal; this
    /// compares raw UTF-8 bytes so a re-read that changes only encoding counts as a change. A
    /// line is decoded from its bytes alone (`RecordLine.decode(line:)`), so the same bytes are
    /// the same line.
    public func sameBytes(as other: RecordLog?) -> Bool {
        guard let other, isTruncated == other.isTruncated, added == other.added, lines.count == other.lines.count,
              unreadable.count == other.unreadable.count
        else {
            return false
        }
        for (a, b) in zip(unreadable, other.unreadable) {
            if a.position != b.position || !Self.sameBytes(a.raw, b.raw) { return false }
        }
        let sameStorage = lines.withUnsafeBufferPointer { a in
            other.lines.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
        }
        if sameStorage { return true }
        for (a, b) in zip(lines, other.lines) {
            if a.seq != b.seq || !Self.sameBytes(a.raw, b.raw) { return false }
        }
        return true
    }

    /// Whether two texts are the same bytes. Text that shares its storage, as a line kept from
    /// one read to the next does, is the same at once; other text is compared with `memcmp`, not
    /// one byte at a time, so comparing every line held stays cheap however long the lines are.
    public static func sameBytes(_ a: String, _ b: String) -> Bool {
        let (x, y) = (a.utf8, b.utf8)
        guard x.count == y.count else { return false }
        guard !x.isEmpty else { return true }
        let compared = x.withContiguousStorageIfAvailable { p in
            y.withContiguousStorageIfAvailable { q in
                p.baseAddress == q.baseAddress || memcmp(p.baseAddress!, q.baseAddress!, p.count) == 0
            }
        }
        if let compared, let compared { return compared }
        return x.elementsEqual(y)
    }

    @discardableResult
    public mutating func merge(_ new: [RecordLine]) -> Bool {
        merge(entries: new.map(RecordEntry.line))
    }

    private var lastHeldPosition: RecordPosition? {
        [lines.last.map { RecordPosition(seq: $0.seq, sub: 0) }, unreadable.last?.position].compactMap { $0 }.max()
    }

    /// Adds `new`; a line already held is replaced by the newer read of it.
    @discardableResult
    public mutating func merge(entries new: [RecordEntry]) -> Bool {
        guard !new.isEmpty else { return false }
        var addedReplaced = false
        for entry in new {
            if case .line(let line) = entry, let new = Added(line) {
                if let held = added, held.seq < line.seq { continue }
                added = new
            } else if let seq = entry.seq, seq == added?.seq {
                added = nil
                addedReplaced = true
            }
        }

        // O(k) fast path: `new` is strictly increasing and lies strictly past every held entry.
        var strictTail = lastHeldPosition.map { new[0].position > $0 } ?? true
        if strictTail {
            for i in 1..<new.count where new[i].position <= new[i - 1].position { strictTail = false; break }
        }
        if strictTail {
            var lastTime = lines.last?.timeNs
            for entry in new {
                if let seq = entry.seq { lastSeq = max(lastSeq ?? seq, seq) }
                switch entry {
                case .line(let line):
                    places.take(line)
                    if timestampsMonotonic, let prev = lastTime, line.timeNs < prev { timestampsMonotonic = false }
                    lastTime = line.timeNs
                case .unreadable: break
                }
                append(entry)
            }
            leaveOutPastBounds()
            return true
        }

        // Fallback: sort only `new` stably (last entry wins per position), then two-pointer merge
        // with sorted `lines` and `unreadable` (zero hash table).
        var indexed = new.enumerated().map { (pos: $0.element.position, idx: $0.offset, entry: $0.element) }
        for item in indexed { if let seq = item.entry.seq { lastSeq = max(lastSeq ?? seq, seq) } }
        indexed.sort { $0.pos != $1.pos ? $0.pos < $1.pos : $0.idx < $1.idx }
        var dedup: [(pos: RecordPosition, entry: RecordEntry, internalChanged: Bool)] = []
        dedup.reserveCapacity(indexed.count)
        for item in indexed {
            if let last = dedup.last, last.pos == item.pos {
                dedup[dedup.count - 1] = (item.pos, item.entry, last.internalChanged || !Self.sameEntry(last.entry, item.entry))
            } else {
                dedup.append((item.pos, item.entry, false))
            }
        }

        var merged: [RecordEntry] = []
        merged.reserveCapacity(lines.count + unreadable.count + dedup.count)
        var changed = false, li = 0, ui = 0, ni = 0
        func nextExistingPos() -> (pos: RecordPosition, isUnreadable: Bool)? {
            if ui < unreadable.count, li == lines.count || unreadable[ui].position < RecordPosition(seq: lines[li].seq, sub: 0) {
                return (unreadable[ui].position, true)
            }
            return li < lines.count ? (RecordPosition(seq: lines[li].seq, sub: 0), false) : nil
        }
        func takeExisting(_ isUnreadable: Bool) -> RecordEntry {
            if isUnreadable { defer { ui += 1 }; return .unreadable(unreadable[ui]) }
            defer { li += 1 }; return .line(lines[li])
        }
        while li < lines.count || ui < unreadable.count || ni < dedup.count {
            let ex = nextExistingPos()
            if ni < dedup.count, ex.map({ dedup[ni].pos < $0.pos }) ?? true {
                let e = dedup[ni].entry; merged.append(e); changed = true; ni += 1
            } else if ni < dedup.count, let ex, dedup[ni].pos == ex.pos {
                let before = takeExisting(ex.isUnreadable), item = dedup[ni]
                merged.append(item.entry)
                if !changed, item.internalChanged || !Self.sameEntry(before, item.entry) { changed = true }
                ni += 1
            } else if let ex {
                merged.append(takeExisting(ex.isUnreadable))
            }
        }

        lines = []; unreadable = []; byteCount = 0; reportCount = 0; visibleReportCount = 0; reportBytes = 0
        lines.reserveCapacity(merged.count)
        for entry in merged { append(entry) }
        leaveOutPastBounds()
        timestampsMonotonic = zip(lines, lines.dropFirst()).allSatisfy { $0.timeNs <= $1.timeNs }
        // A line changed, or one came before others: what the lines held say is read again.
        if changed { places = LinePlaces(lines) }
        // The line that said it is another one now: the first that still does, if any, among those held.
        if addedReplaced, let first = lines.lazy.compactMap(Added.init).first, added.map({ first.seq < $0.seq }) ?? true {
            added = first
        }
        return changed
    }

    /// Adds `entry`, which lies past every entry of its sort, and counts it.
    private mutating func append(_ entry: RecordEntry) {
        byteCount += entry.byteCount
        switch entry {
        case .line(let line):
            if line.is == .report {
                reportCount += 1
                if !line.isMomentMark { visibleReportCount += 1 }
                reportBytes += entry.byteCount
            }
            lines.append(line)
        case .unreadable(let u): unreadable.append(u)
        }
    }

    /// Leaves lines out until both bounds hold: the oldest reports down to their share of the
    /// bound passed, then the oldest of the rest. A line that cannot be read may be a fact, so
    /// it goes as one. What is held of each sort is then always its newest lines, whichever way
    /// the lines came.
    private mutating func leaveOutPastBounds() {
        var count = lines.count + unreadable.count
        guard count > Self.capacity || byteCount > Self.byteCapacity else { return }
        // The next of each sort to go: every one of that sort before it is gone.
        var nextReport = 0, nextFact = 0, nextUnreadable = 0
        var lastGap: UInt64?
        while count > Self.capacity || byteCount > Self.byteCapacity {
            while nextReport < lines.count, lines[nextReport].is != .report { nextReport += 1 }
            while nextFact < lines.count, lines[nextFact].is == .report { nextFact += 1 }
            let reportsPastShare = byteCount > Self.byteCapacity
                ? reportBytes > Self.byteCapacity / Self.reportShare
                : reportCount > Self.capacity / Self.reportShare
            let factsLeft = nextFact < lines.count || nextUnreadable < unreadable.count
            if nextReport < lines.count, reportsPastShare || !factsLeft {
                let line = lines[nextReport], bytes = line.raw.utf8.count
                byteCount -= bytes; reportBytes -= bytes; reportCount -= 1
                if !line.isMomentMark { visibleReportCount -= 1 }
                noteLeftOut(line)
                nextReport += 1
            } else if nextUnreadable < unreadable.count,
                      nextFact == lines.count
                        || unreadable[nextUnreadable].position < RecordPosition(seq: lines[nextFact].seq, sub: 0) {
                let u = unreadable[nextUnreadable]
                byteCount -= u.byteCount
                noteLeftOut(u)
                nextUnreadable += 1
            } else {
                byteCount -= lines[nextFact].raw.utf8.count
                noteLeftOut(lines[nextFact])
                if lines[nextFact].reading.shown == .gap { lastGap = lines[nextFact].seq }
                nextFact += 1
            }
            count -= 1
        }
        let reach = max(nextReport, nextFact)
        let kept = lines[..<reach].enumerated().filter { $0.offset >= ($0.element.is == .report ? nextReport : nextFact) }
        lines.replaceSubrange(..<reach, with: kept.map(\.element))
        unreadable.removeFirst(nextUnreadable)
        if let lastGap { places.forgetGaps(through: lastGap) }
    }

    private mutating func noteLeftOut(_ line: RecordLine) {
        noteLeftOut(seqs: line.seq...line.seq, times: line.timeNs...line.timeNs, isReport: line.is == .report)
    }

    /// A line that cannot be read has no time: it lies between those of the lines beside it. One
    /// that names no number lies past the line it follows.
    private mutating func noteLeftOut(_ u: UnreadableRecordLine) {
        let at = lines.partitionPoint { RecordPosition(seq: $0.seq, sub: 0) < u.position }
        let before = at > 0 ? lines[at - 1].timeNs : Int64.min
        let after = at < lines.count ? lines[at].timeNs : Int64.max
        let seq = u.seq ?? (u.after ?? 0) &+ 1
        noteLeftOut(seqs: seq...seq, times: min(before, after)...max(before, after), isReport: false)
    }

    private mutating func noteLeftOut(seqs: ClosedRange<UInt64>, times: ClosedRange<Int64>, isReport: Bool) {
        if leftOut == nil { leftOut = LeftOut(seqs: seqs, times: times) } else { leftOut!.add(seqs: seqs, times: times) }
        if isReport {
            if reportsLeftOut == nil { reportsLeftOut = LeftOut(seqs: seqs, times: times) } else { reportsLeftOut!.add(seqs: seqs, times: times) }
        } else {
            if factsLeftOut == nil { factsLeftOut = LeftOut(seqs: seqs, times: times) } else { factsLeftOut!.add(seqs: seqs, times: times) }
        }
    }

    /// The lines held that the app cannot read and that may lie after line `after` (nil: from
    /// the start) up to and with line `through` (nil: to the end). One that names no number lies
    /// just after the line it follows.
    public func unreadable(after: UInt64?, through: UInt64?) -> [UnreadableRecordLine] {
        unreadable.filter { u in
            if let seq = u.seq {
                return (after.map { seq > $0 } ?? true) && (through.map { seq <= $0 } ?? true)
            }
            guard let follows = u.after else { return after == nil }
            return (after.map { follows >= $0 } ?? true) && (through.map { follows < $0 } ?? true)
        }
    }

    /// The lines held that the app cannot read and that may lie after `fromNs` up to and with
    /// `toNs`. Such a line has no time the app can read: it is left out only when a line read
    /// after it is at or before `fromNs`, or one read before it is past `toNs`.
    public func unreadable(fromNs: Int64?, toNs: Int64?) -> [UnreadableRecordLine] {
        unreadable.filter { u in
            let p = u.position
            let at = lines.partitionPoint { RecordPosition(seq: $0.seq, sub: 0) < p }
            if let fromNs, at < lines.count, lines[at].timeNs <= fromNs { return false }
            if let toNs, at > 0, lines[at - 1].timeNs > toNs { return false }
            return true
        }
    }

    private static func sameEntry(_ a: RecordEntry, _ b: RecordEntry) -> Bool {
        switch (a, b) {
        case (.line(let x), .line(let y)): sameBytes(x.raw, y.raw)
        case (.unreadable(let x), .unreadable(let y)): sameBytes(x.raw, y.raw)
        default: false
        }
    }
}

/// How each operation of one history ended, as `follow` said: the most recent `capacity`.
public struct CompletedOps: Equatable, Sendable {
    public static let capacity = 2_048

    private var outcomes: [UInt64: OperationOutcome] = [:]
    private var order: [UInt64] = []

    public init() {}

    public subscript(op: UInt64) -> OperationOutcome? { outcomes[op] }
    public var count: Int { outcomes.count }
    public var isEmpty: Bool { outcomes.isEmpty }
    public var values: [OperationOutcome] { order.compactMap { outcomes[$0] } }

    mutating func record(_ op: UInt64, _ outcome: OperationOutcome) {
        if outcomes.updateValue(outcome, forKey: op) == nil { order.append(op) }
        if order.count > Self.capacity {
            let drop = order.prefix(order.count - Self.capacity)
            for op in drop { outcomes.removeValue(forKey: op) }
            order.removeFirst(drop.count)
        }
    }
}

/// Which receipt a cached detail is.
public enum ReceiptKey: Hashable, Sendable {
    case receipt(UInt64)
    case between(computer: UInt64, from: UInt64, to: UInt64)
}

/// Which list of receipts was read.
public struct ReceiptQueryKey: Hashable, Sendable {
    public let computer: UInt64
    public let sinceNs: Int64?
    public let untilNs: Int64?

    public init(computer: UInt64, sinceNs: Int64? = nil, untilNs: Int64? = nil) {
        self.computer = computer
        self.sinceNs = sinceNs
        self.untilNs = untilNs
    }
}

/// Which diff a cached list of changes is.
public struct DiffKey: Hashable, Sendable {
    public let computer: UInt64
    public let from: UInt64
    public let to: UInt64

    public init(computer: UInt64, from: UInt64, to: UInt64) {
        self.computer = computer
        self.from = from
        self.to = to
    }
}

extension Array {
    /// The index of the first element for which `isBefore` is false, in an array where every
    /// element for which it is true comes first.
    func partitionPoint(_ isBefore: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if isBefore(self[mid]) { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
