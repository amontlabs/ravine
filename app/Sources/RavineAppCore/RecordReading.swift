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

    init(computer: UInt64?, before: RecordLog?, full: Bool, nowNs: Int64) {
        self.computer = computer
        self.full = full
        self.before = before
        let base = full ? nil : before
        log = base ?? RecordLog()
        update = computer.map { _ in RecordFeedRead(before: before, base: base, observedAt: nowNs) }
    }

    private var base: RecordLog? { full ? nil : before }

    /// Goes on with one that was cut: lines may have come since the last piece.
    mutating func goOn() {
        isWhole = false
        limit = Self.firstLines
    }

    /// Reads the next piece, page by page, so that no more than the lines kept and a page are held. One that
    /// fails leaves what was read of it in no whole answer.
    mutating func readPiece(from client: any RavineClientProtocol) throws(RavineError) {
        let held = base?.lastSeq.map { RecordPosition(seq: $0, sub: 0) }
        let after = log.lastSeq, asked = limit
        var lines = 0, bytes = 0
        try client.recordEntries(RecordQuery(computer: computer, limit: asked, afterSeq: after)) { answered in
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

    private func nextItems(after held: [HistoryBuilder.Item], changed: Bool) -> ([HistoryBuilder.Item]?, Bool) {
        guard let before else { return (HistoryBuilder.recordItems(log.lines), true) }
        if !changed { return (nil, false) }
        if full || rewroteExisting { return (HistoryBuilder.recordItems(log.lines), true) }
        let oldest = log.lines.first?.seq
        let evicted = held.first?.recordLineSeq.map { seq in oldest.map { seq < $0 } ?? true } ?? false
        if newEngineEvents.isEmpty && !evicted { return (nil, log.mayLackLines != before.mayLackLines) }
        var next = evicted ? held.filter { $0.recordLineSeq.map { s in oldest.map { s >= $0 } ?? false } ?? true } : held
        if !newEngineEvents.isEmpty {
            let decoder = RecordEventDecoder()
            for line in newEngineEvents where oldest.map({ line.seq >= $0 }) ?? false {
                if let item = HistoryBuilder.recordItem(line, using: decoder) { next.append(item) }
            }
        }
        return (next, true)
    }
}
