import RavineClient

/// One reading of a record, from the lines held to its end, a few pages at a time. The connection carries
/// out one call at a time: what a person asks for, and every other read, goes in between.
///
/// It is a value: the store keeps it after each piece, so a reading that a lost connection or a refusal cut
/// goes on after the pieces it has. Nothing of it is shown before its end.
struct RecordReading: Sendable {
    /// How many lines the first piece has, and the most any has.
    static let firstLines: UInt32 = 128, mostLines: UInt32 = 1_024
    /// About how many bytes a piece has: over ssh each 60,000 of them are an answer waited for.
    static let pieceBytes = 256 * 1_024

    /// The computer whose record it is; nil for the engine's own.
    let computer: UInt64?
    /// Whether it reads the whole record, and not only what follows the lines held.
    let full: Bool
    /// The lines held when it began.
    private let before: RecordLog?
    /// It reads from the record's first line, asked to or because the record is another one now.
    private var fromFirst: Bool
    /// The record may be another one than the last line taken was read from: a start of the engine mends a
    /// record that lost lines, and gives their numbers to others.
    private var checksLast: Bool
    /// It was: nothing read before says anything of it.
    private var isAnother = false
    private var log: RecordLog
    /// Where the last line taken stands. One in which the app reads no number stands after the last that has
    /// one, so the next piece begins with it again.
    private var through: RecordPosition?
    private var limit = Self.firstLines
    private var merged = false
    /// A line came that was held already: it may have changed.
    private var rewroteExisting = false
    /// The lines of engine events that came after those held.
    private var newEngineEvents: [RecordLine] = []
    private var update: RecordFeedRead?
    /// The record had no line more when it was last asked.
    private(set) var isWhole = false

    /// `sameEngine`: the engine did not start again since the lines held were read.
    init(computer: UInt64?, before: RecordLog?, full: Bool, sameEngine: Bool = true, nowNs: Int64) {
        self.computer = computer
        self.full = full
        self.before = before
        fromFirst = full
        checksLast = !sameEngine && !full
        let base = full ? nil : before
        log = base ?? RecordLog()
        update = computer.map { _ in RecordFeedRead(before: before, base: base, observedAt: nowNs) }
    }

    private var base: RecordLog? { fromFirst ? nil : before }

    /// Goes on with one that was cut: lines may have come since the last piece.
    mutating func goOn(sameEngine: Bool) {
        isWhole = false
        limit = Self.firstLines
        if !sameEngine { checksLast = true }
    }

    /// Whether `entry` is the last line taken, byte for byte. Each line holds the hash of the one before it, so
    /// all before it are the same then too.
    private func isLast(_ entry: RecordEntry) -> Bool {
        guard let seq = log.lastSeq, entry.position == RecordPosition(seq: seq, sub: 0) else { return false }
        switch entry {
        case .line(let line): return log.lines.last.map { $0.seq == seq && RecordLog.sameBytes($0.raw, line.raw) } ?? false
        case .unreadable(let line):
            return log.unreadable.last { $0.seq == seq }.map { RecordLog.sameBytes($0.raw, line.raw) } ?? false
        }
    }

    /// The record is another one: it is read from its first line, and takes the place of the lines held.
    private mutating func startOver() {
        fromFirst = true
        checksLast = false
        isAnother = true
        log = RecordLog()
        (merged, rewroteExisting, through, limit) = (false, false, nil, Self.firstLines)
        newEngineEvents = []
        update = update.map { RecordFeedRead(before: before, base: nil, observedAt: $0.observedAt) }
    }

    /// Reads the next piece, page by page, so that no more than the lines kept and a page are held. One that
    /// fails leaves what was read of it in no whole answer.
    mutating func readPiece(from client: any RavineClientProtocol) throws(RavineError) {
        let held = base?.lastSeq.map { RecordPosition(seq: $0, sub: 0) }
        let after = log.lastSeq, asked = limit
        var lines = 0, bytes = 0
        // The last line taken comes first in the answer, when it is still there.
        let checked = checksLast ? after : nil
        var unseen = checked != nil
        let query = RecordQuery(
            computer: computer, limit: unseen ? asked + 1 : asked, afterSeq: checked.map { $0 > 1 ? $0 - 1 : nil } ?? after)
        try client.recordEntries(query) { page in
            var answered = page
            if unseen {
                guard let first = answered.first, isLast(first) else { return }
                answered.removeFirst()
                unseen = false
            }
            lines += answered.count
            bytes += answered.reduce(0) { $0 + $1.byteCount }
            let page = through.map { taken in Array(answered.drop { $0.position <= taken }) } ?? answered
            guard let last = page.last else { return }
            for entry in page {
                guard let held, !rewroteExisting else { continue }
                if entry.position <= held { rewroteExisting = true; continue }
                if case .line(let line) = entry, case .engineEvent = line.source { newEngineEvents.append(line) }
            }
            // No more items are kept than the log has room for lines.
            if newEngineEvents.count >= 2 * RecordLog.capacity {
                newEngineEvents.removeFirst(newEngineEvents.count - RecordLog.capacity)
            }
            if log.merge(entries: page) { merged = true }
            update?.append(page)
            through = last.position
        }
        if unseen { return startOver() }
        checksLast = false
        isWhole = lines < Int(asked) || asked == .max
        if log.lastSeq == after {
            // The app reads no number in any of these lines, so the next piece begins at them again: it has
            // to be longer.
            limit = asked > .max / 2 ? .max : asked * 2
        } else {
            limit = UInt32(min(max(Self.pieceBytes * lines / max(bytes, 1), 1), Int(Self.mostLines)))
        }
    }

    /// What a whole reading changed, and what is built from its lines. `items` are History's of the lines
    /// held, and `unplacedTime` the feed's time of lines that say none.
    struct Ended: Sendable {
        let log: RecordLog
        /// History's items, when they are others.
        let items: [HistoryBuilder.Item]?
        /// Whether `log` holds other lines than were held when the reading began.
        let changed: Bool
        /// Whether History items or record completeness changed.
        let historyDirty: Bool
        let feed: RecordFeedRead?
        let apertureNowNs: Int64
    }

    /// Decodes many lines: off the main actor, and in no call of the connection.
    @concurrent
    func ended(items: [HistoryBuilder.Item], unplacedTime: Int64?, nowNs: Int64) async -> Ended {
        let changed = base != nil ? merged : !log.sameBytes(as: before)
        var feed = update
        feed?.finish(
            log: log, changed: changed, computerId: computer, priorUnplacedUnreadableTime: unplacedTime, apertureNowNs: nowNs)
        let (next, dirty) = nextItems(after: items, changed: changed)
        return Ended(log: log, items: next, changed: changed, historyDirty: dirty, feed: feed, apertureNowNs: nowNs)
    }

    /// The app holds a record's newest lines alone. An item read from one it let go of stays, with its time:
    /// nothing else says when it was.
    private func nextItems(after held: [HistoryBuilder.Item], changed: Bool) -> ([HistoryBuilder.Item]?, Bool) {
        guard let before else { return (HistoryBuilder.recordItems(log.lines), true) }
        if !changed { return (nil, false) }
        if isAnother { return (HistoryBuilder.recordItems(log.lines), true) }
        if full || rewroteExisting {
            // A line still held may be older than one let go of, so each item's own line is looked up.
            let unread = Set(log.unreadable.compactMap(\.seq))
            let gone = held.filter { item in
                guard let seq = item.recordLineSeq, let leftOut = log.leftOut else { return false }
                return leftOut.seqs.contains(seq) && !log.holds(seq: seq) && !unread.contains(seq)
            }
            let items = (gone + HistoryBuilder.recordItems(log.lines)).sorted { ($0.recordLineSeq ?? 0) < ($1.recordLineSeq ?? 0) }
            return (Array(items.suffix(RecordLog.capacity)), true)
        }
        if newEngineEvents.isEmpty { return (nil, log.mayLackLines != before.mayLackLines) }
        return (Array((held + HistoryBuilder.recordItems(newEngineEvents)).suffix(RecordLog.capacity)), true)
    }
}
