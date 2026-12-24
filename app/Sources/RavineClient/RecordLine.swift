internal import CRavineClient
import Foundation

/// Whether a record line is a fact Ravine saw from outside the computer, or a report a program
/// inside told it (`never-shown-as-a-fact`).
public enum RecordLineIs: String, Hashable, Sendable {
    case fact
    case report
}

/// Which lines `recordQuery` returns.
public enum RecordFilter: Hashable, Sendable {
    case all
    case facts
    case reports

    var rawCode: Int32 {
        switch self {
        case .all: 1
        case .facts: 2
        case .reports: 3
        }
    }
}

/// The kinds a query can ask for, one bit each in `ravine_record_query`'s `kinds`.
public enum RecordQueryKind: String, Hashable, Sendable, CaseIterable {
    case modelCall = "model_call"
    case toolCall = "tool_call"
    case fileChange = "file_change"
    case hostReached = "host_reached"
    case control
    case gap
    case report

    var bit: UInt64 {
        switch self {
        case .modelCall: 1 << 0
        case .toolCall: 1 << 1
        case .fileChange: 1 << 2
        case .hostReached: 1 << 3
        case .control: 1 << 4
        case .gap: 1 << 5
        case .report: 1 << 6
        }
    }
}

/// What `recordQuery` asks for.
public struct RecordQuery: Hashable, Sendable {
    /// The computer whose record is read, or nil for the engine's own, which holds every event.
    public var computer: UInt64?
    public var sinceNs: Int64?
    public var untilNs: Int64?
    /// nil is every kind.
    public var kinds: Set<RecordQueryKind>?
    public var filter: RecordFilter
    /// nil is no limit; 0 is no line.
    public var limit: UInt32?
    /// Only the lines whose seq is past this one; nil is from the first line. A reader that
    /// holds a record up to one line reads the rest with it: seq only grows, while the wall
    /// clock that stamps each line's time can step back.
    public var afterSeq: UInt64?

    public init(
        computer: UInt64?, sinceNs: Int64? = nil, untilNs: Int64? = nil, kinds: Set<RecordQueryKind>? = nil,
        filter: RecordFilter = .all, limit: UInt32? = nil, afterSeq: UInt64? = nil
    ) {
        self.computer = computer
        self.sinceNs = sinceNs
        self.untilNs = untilNs
        self.kinds = kinds
        self.filter = filter
        self.limit = limit
        self.afterSeq = afterSeq
    }

    var kindBits: UInt64? {
        kinds.map { $0.reduce(0) { $0 | $1.bit } }
    }
}

/// Newest-first disk paging and substring search over a record (`ravine_record_browse`).
public struct RecordBrowseQuery: Hashable, Sendable {
    public var computer: UInt64?
    public var sinceNs: Int64?
    public var untilNs: Int64?
    public var kinds: Set<RecordQueryKind>?
    public var filter: RecordFilter
    public var limit: UInt32?
    public var afterSeq: UInt64?
    public var beforeSeq: UInt64?
    public var search: String?

    public init(
        computer: UInt64?, sinceNs: Int64? = nil, untilNs: Int64? = nil,
        kinds: Set<RecordQueryKind>? = nil, filter: RecordFilter = .all,
        limit: UInt32? = nil, afterSeq: UInt64? = nil, beforeSeq: UInt64? = nil,
        search: String? = nil
    ) {
        self.computer = computer
        self.sinceNs = sinceNs
        self.untilNs = untilNs
        self.kinds = kinds
        self.filter = filter
        self.limit = limit
        self.afterSeq = afterSeq
        self.beforeSeq = beforeSeq
        self.search = search
    }

    var kindBits: UInt64? {
        kinds.map { $0.reduce(0) { $0 | $1.bit } }
    }
}

/// One page returned by `recordBrowse`, with matching lines ascending by `seq`, cursor to fetch
/// older lines, and exact on-disk totals for the scope.
public struct RecordBrowsePage: Equatable, Sendable {
    public let entries: [RecordEntry]
    public let nextBeforeSeq: UInt64?
    public let totalLines: UInt64
    public let reportCount: UInt64

    public init(entries: [RecordEntry], nextBeforeSeq: UInt64?, totalLines: UInt64, reportCount: UInt64) {
        self.entries = entries
        self.nextBeforeSeq = nextBeforeSeq
        self.totalLines = totalLines
        self.reportCount = reportCount
    }
}

/// The kind a record line names: an engine event, a kind Ravine's own sources write (the
/// recorder, the disk tap, the boundary), or a kind this build does not know, kept as written.
/// The named kinds are those of the engine's `api.StoredKind` (`engine/src/protocol/api.zig`),
/// which `UIContractParityTests` holds the same.
public enum RecordLineKind: Hashable, Sendable {
    case event(RavineEventKind)
    case modelCall
    case toolCall
    case fileChange
    case hostReached
    case control
    /// Lines the recorder lost.
    case gap
    /// Changes the disk tap could not see.
    case diskGap
    /// A source that said nothing when it should have.
    case silence
    case report
    /// The recorder's marks of where a count opens and ends.
    case mark
    /// Who called the engine, as the recorder writes it.
    case caller
    /// Where the engine keeps its keys, as the recorder writes it.
    case keychainStore
    /// A host the boundary saw named for the first time.
    case firstSeenHost
    /// A name the boundary looked up.
    case lookup
    /// A TLS handshake the boundary could not complete.
    case handshakeFailed
    /// A request the boundary refused to send.
    case requestRefused
    /// A credential that is not the computer's own, sent to a secret's host.
    case foreignCredential
    /// A placeholder the boundary swapped for its secret.
    case secretSwapped
    /// A secret's placeholder the boundary saw and did not swap.
    case placeholderSeen
    /// A request the boundary sent.
    case request
    /// A reply the boundary refused to pass on.
    case replyRefused
    /// A request whose body the boundary sent without reading it.
    case requestBodyNotRead
    /// A reply the boundary cut short.
    case replyCut
    /// A secret's value the boundary removed from a reply before the computer read it.
    case secretRemoved
    /// A reply the boundary passed on.
    case reply
    /// A reply the boundary changed before passing it on.
    case replyRewritten
    /// A WebSocket the boundary carried, and what of it the boundary did not read.
    case websocket
    /// A request or connection the boundary held for your answer.
    case held
    /// A held request that ended without going on: at Ravine's limit, by its program, by a stop,
    /// or by a rule.
    case holdEnded
    /// A yes the boundary spent on the request it let through.
    case yesSpent
    /// A host the boundary connected to again for a request it let through.
    case hostReconnected
    /// A host the boundary could not reach for a request it let through, and why.
    case hostNotReached
    /// A request whose body stopped on its way to its host, and why.
    case requestCut
    /// A yes of yours the boundary had no room to keep: not used, the same request takes it again.
    case yesNotKept
    /// A host the boundary reached, as records of the first version name it.
    case network
    /// A connection on a computer's channel to a service of your Mac: opened under a grant, or
    /// refused (no preamble, a port not granted, a grant revoked).
    case service
    /// A call on a channel to a service of your Mac, as the boundary decided it.
    case serviceCall
    /// A header the boundary set on a call to a service of your Mac (`Host`).
    case headerSet
    /// Headers the boundary removed from a call to a service of your Mac (`Origin`).
    case headerRemoved
    /// A service of your Mac the boundary connected to again for a call: it had closed its side.
    case serviceReconnected
    case other(String)

    /// Every kind named here that is not an engine event or `other`, as written.
    public static let named: [RecordLineKind] = [
        .modelCall, .toolCall, .fileChange, .hostReached, .control, .gap, .diskGap, .silence, .report,
        .mark, .caller, .keychainStore, .firstSeenHost, .lookup, .handshakeFailed,
    ] + boundary

    /// The kinds the boundary writes of what it did to a request or a reply, and the first
    /// version's `network`: facts, each shown under its own name.
    public static let boundary: [RecordLineKind] = [
        .requestRefused, .foreignCredential, .secretSwapped, .placeholderSeen, .request, .replyRefused,
        .requestBodyNotRead, .replyCut, .secretRemoved, .reply, .replyRewritten, .websocket,
        .held, .holdEnded, .yesSpent, .yesNotKept, .hostReconnected, .hostNotReached, .requestCut, .network, .service, .serviceCall, .headerSet, .headerRemoved, .serviceReconnected,
    ]

    private static let namedByRaw: [String: RecordLineKind] = Dictionary(uniqueKeysWithValues: named.map { ($0.rawValue, $0) })

    /// The kind a line names. Only a line whose source is an engine event names an engine
    /// event: the same name on a line from outside the engine is kept as `other`, so nothing
    /// written from outside is ever read as the engine's.
    public init(rawValue: String, fromEngine: Bool = true) {
        if let e = RavineEventKind(rawValue: rawValue) {
            self = fromEngine ? .event(e) : .other(rawValue)
            return
        }
        self = Self.namedByRaw[rawValue] ?? .other(rawValue)
    }

    public var rawValue: String {
        switch self {
        case .event(let e): e.rawValue
        case .modelCall: "model_call"; case .toolCall: "tool_call"; case .fileChange: "file_change"
        case .hostReached: "host_reached"; case .control: "control"; case .gap: "gap"
        case .diskGap: "disk_gap"; case .silence: "silence"; case .report: "report"
        case .mark: "mark"; case .caller: "caller"; case .keychainStore: "keychain_store"
        case .firstSeenHost: "first_seen_host"; case .lookup: "lookup"; case .handshakeFailed: "handshake_failed"
        case .requestRefused: "request_refused"; case .foreignCredential: "foreign_credential"
        case .secretSwapped: "secret_swapped"; case .placeholderSeen: "placeholder_seen"
        case .request: "request"; case .replyRefused: "reply_refused"
        case .requestBodyNotRead: "request_body_not_read"; case .replyCut: "reply_cut"
        case .secretRemoved: "secret_removed"; case .reply: "reply"; case .replyRewritten: "reply_rewritten"
        case .websocket: "websocket"; case .held: "held"; case .holdEnded: "hold_ended"
        case .yesSpent: "yes_spent"; case .hostReconnected: "host_reconnected"; case .network: "network"
        case .yesNotKept: "yes_not_kept"; case .hostNotReached: "host_not_reached"
        case .requestCut: "request_cut"; case .serviceReconnected: "service_reconnected"
        case .service: "service"; case .serviceCall: "service_call"
        case .headerSet: "header_set"; case .headerRemoved: "header_removed"
        case .other(let s): s
        }
    }
}

/// The scope a line belongs to: the engine's own, or one computer's.
public enum RecordScope: Hashable, Sendable {
    case engine
    case computer(UInt64)

    /// `engine`, or a computer's id after a `c`.
    init?(_ text: String) {
        if text == "engine" {
            self = .engine
        } else if let id = UInt64(text.dropFirst()) {
            self = .computer(id)
        } else { return nil }
    }
}

/// Where a line comes from.
public enum RecordSource: Hashable, Sendable {
    /// An event of the engine, by its number in its history. Records of the first version name
    /// no history (`old-records-stay-readable`).
    case engineEvent(seq: UInt64, history: String?)
    /// Something Ravine sees from outside the computer, by name: the boundary, the disk tap, the
    /// recorder. Records of the first version also named a probe here.
    case outside(String)
    /// A program inside the computer, by name: a probe, the kernel ring, a report of the
    /// command. Its lines are reports, never facts, and are written in version 2 alone.
    case inside(String)

    init?(_ value: JSONValue?) {
        guard case .object(let source)? = value else { return nil }
        if let seq = source["engine_event"]?.uint64Value {
            self = .engineEvent(seq: seq, history: source["history"]?.stringValue)
        } else if let who = source["outside"]?.stringValue {
            self = .outside(who)
        } else if let who = source["inside"]?.stringValue {
            self = .inside(who)
        } else { return nil }
    }
}

/// How a connection of a computer went, as its `host_reached` line says.
public enum HostOutcome: Equatable, Sendable {
    case reached
    /// Ravine kept the computer from the host.
    case refused
    /// Nobody refused it: the host did not answer, its name is nowhere, or the program left first. `why`
    /// is the boundary's word for it.
    case failed(why: String)
}

/// Where a computer came from.
public enum ComputerOrigin: Hashable, Sendable {
    /// Set up from nothing.
    case setUp
    /// Forked from `computer` at its checkpoint `checkpoint`.
    case fork(computer: UInt64, checkpoint: UInt64)
    /// What the app holds does not say.
    case unknown
}

/// Where a line of a helper's source says it belongs: after the checkpoint `since`, in the count `count`.
public struct LinePlace: Hashable, Sendable {
    public let source: String
    public let count: UInt64?
    public let since: UInt64

    /// As `ravine_line_places` and `ravine_receipt_cut` take it.
    public var json: String { "{\"source\":\"\(source)\",\"count\":\(count.map(String.init) ?? "null"),\"since\":\(since)}" }
}

/// What the engine's rules say of a line, as `ravine_record_read` answers it.
public struct RecordLineReading: Hashable, Sendable {
    /// What a line is shown as: something Ravine saw, something a program said, or the record's own word
    /// that something is missing (`StoredKind.shown` in `engine/src/protocol/api.zig`).
    public enum Shown: String, Hashable, Sendable {
        case fact, report, gap
    }

    fileprivate enum Ending: String, Hashable, Sendable {
        case refused, failed
    }

    public let shown: Shown
    fileprivate let query: RecordQueryKind
    fileprivate let isWrittenBack: Bool
    fileprivate let ending: Ending?
    fileprivate let isMoment: Bool
    /// The line says where others belong: it is kept to cut receipts by.
    public let tells: Bool
    public let place: LinePlace?
    /// Of the line of a computer added: where it came from.
    public let origin: ComputerOrigin?

    fileprivate init?(_ row: [String: JSONValue], isAdded: Bool) {
        guard let shown = row["shown"]?.stringValue.flatMap(Shown.init), let query = row["query"]?.stringValue.flatMap(RecordQueryKind.init)
        else { return nil }
        self.shown = shown
        self.query = query
        isWrittenBack = row["written_back"] != nil
        ending = row["outcome"]?.stringValue.flatMap(Ending.init)
        isMoment = row["moment"] != nil
        tells = row["tells"] != nil
        if case .object(let place)? = row["place"], let source = place["source"]?.stringValue, let since = place["since"]?.uint64Value {
            self.place = LinePlace(source: source, count: place["count"]?.uint64Value, since: since)
        } else { place = nil }
        guard isAdded else { origin = nil; return }
        guard case .object(let origin)? = row["origin"] else { self.origin = .unknown; return }
        if case .object(let fork)? = origin["fork"], let computer = fork["computer"]?.uint64Value, let cp = fork["checkpoint"]?.uint64Value {
            self.origin = .fork(computer: computer, checkpoint: cp)
        } else { self.origin = origin["set_up"] == nil ? .unknown : .setUp }
    }
}

/// One stored line of the record, as `engine/src/recorder/recorder.zig` writes it. A line whose
/// source is an engine event is a fact, and only such a line names an engine event's kind.
extension RecordLine {
    /// Whether the line says that something may be missing from the record: a gap of the disk is one
    /// only when its reason is a loss. The log a kernel found at its start and wrote in place is none.
    public var isLoss: Bool {
        switch kind {
        case .gap, .silence: true
        case .diskGap: !reading.isWrittenBack
        default: false
        }
    }

    /// The kind a query asks for this line by, as the engine sorts it.
    var queryKind: RecordQueryKind { reading.query }

    /// How the connection of a `host_reached` line went.
    public var hostOutcome: HostOutcome {
        switch reading.ending {
        case nil: .reached
        case .refused: .refused
        case .failed: .failed(why: fields["why"]?.stringValue ?? "")
        }
    }

    /// Whether the line is a mark of a checkpoint's moment, which each source of a computer's helper
    /// writes: a word of Ravine's to itself, by which it puts each line under the checkpoint it came
    /// before. Nothing happened: only the raw log shows it.
    public var isMomentMark: Bool { reading.isMoment }
}

extension RecordLine {
    /// The line `raw`, which `ravine_record_read` read as `row`; nil when `row` is of no line read.
    fileprivate init?(raw: UnsafeRawBufferPointer, row: [String: JSONValue]) {
        guard let timeNs = row["time_ns"]?.int64Value, var members = try? RavineJSON.object(raw) else { return nil }
        guard let v = members.removeValue(forKey: "v")?.int64Value, let seq = members.removeValue(forKey: "seq")?.uint64Value,
              let prev = members.removeValue(forKey: "prev")?.stringValue, let time = members.removeValue(forKey: "time")?.stringValue,
              let computer = members.removeValue(forKey: "computer")?.stringValue.flatMap(RecordScope.init),
              let source = RecordSource(members.removeValue(forKey: "source")),
              let isWhat = members.removeValue(forKey: "is")?.stringValue.flatMap(RecordLineIs.init),
              let kindName = members.removeValue(forKey: "kind")?.stringValue
        else { return nil }
        let isEngine = if case .engineEvent = source { true } else { false }
        let kind = RecordLineKind(rawValue: kindName, fromEngine: isEngine)
        guard let reading = RecordLineReading(row, isAdded: kind == .event(.computerAdded)) else { return nil }
        self.init(
            v: Int(v), seq: seq, prev: prev, time: Date(timeIntervalSince1970: TimeInterval(timeNs) / 1_000_000_000),
            timeString: time, timeNs: timeNs, computer: computer, source: source, is: isWhat, kind: kind, fields: members,
            raw: String(decoding: raw, as: UTF8.self), reading: reading)
    }
}

public struct RecordLine: Hashable, Sendable {
    /// The version every stored line is written with. It is the record's own, not the
    /// protocol's: lines keep it so that old records stay readable (`old-records-stay-readable`).
    public static let formatVersion = 1
    /// The newest version this build reads: version 2 adds sources inside the computer,
    /// `{"inside":...}`, and only their lines are written in it.
    public static let newestVersion = 2

    public let v: Int
    public let seq: UInt64
    /// The hash of the line before, 64 hex digits.
    public let prev: String
    public let time: Date
    /// The time as written: RFC 3339, UTC, nine digits of fraction.
    public let timeString: String
    /// The time in nanoseconds since 1970, exactly.
    public let timeNs: Int64
    public let computer: RecordScope
    public let source: RecordSource
    public let `is`: RecordLineIs
    public let kind: RecordLineKind
    /// Every field after `kind`, as written: an event's own fields (its `computer` and `kind`
    /// written `computer_id`, `operation_kind` and `port_kind`), or what a fact or report carries.
    public let fields: [String: JSONValue]
    /// The line as stored.
    public let raw: String
    public let reading: RecordLineReading

    public var computerId: UInt64? { fields["computer_id"]?.uint64Value }
    public var operationKind: OperationKind? { fields["operation_kind"]?.stringValue.flatMap(OperationKind.init(rawValue:)) }
    public var portKind: PortKind? { fields["port_kind"]?.stringValue.flatMap(PortKind.init(rawValue:)) }
    /// For `computer_checkpoint`: whether the checkpoint was just taken, rather than gone back to.
    public var taken: Bool? { fields["taken"]?.boolValue }
    /// For `computer_checkpoint`: the text the checkpoint was asked for with, if any.
    public var label: String? { fields["label"]?.stringValue }
    /// The engine event a fact of source `engine_event` records, read back from its fields.
    /// nil for any other line. Fails for a line that does not carry every field of its event,
    /// as the lines of the first version do not, with one exception: a `computer_added` line of a
    /// fork recorded by protocol v1, which names `parent_checkpoint` and no `parent_computer`, is
    /// read, with no parent computer.
    public func engineEvent() throws(RavineError) -> RavineEvent? {
        try engineEvent(decoder: Self.makeEventDecoder())
    }

    static func makeEventDecoder() -> JSONDecoder {
        let decoder = RavineJSON.decoder()
        decoder.userInfo[ParentFields.firstVersionForks] = true
        return decoder
    }

    func engineEvent(decoder: JSONDecoder) throws(RavineError) -> RavineEvent? {
        guard self.is == .fact, case .engineEvent = source, case .event(let kind) = kind else { return nil }
        var data: [String: JSONValue] = [:]
        data.reserveCapacity(fields.count + 1)
        for (key, value) in fields {
            switch (key, kind) {
            // The recorder renames the event's own `computer` and `kind`, which name the line.
            case ("computer_id", _): data["computer"] = value
            case ("operation_kind", .operationStarted): data["kind"] = value
            case ("port_kind", .portOpening): data["kind"] = value
            default: data[key] = value
            }
        }
        // Lines written before these four named their computer do not hold it; in a computer's
        // own scope, the scope names it.
        switch kind {
        case .linkResolved, .portState, .portClosed, .operationFinished:
            if data["computer"] == nil, case .computer(let id) = computer { data["computer"] = .uint(id) }
        default: break
        }
        let wrapped: JSONValue = .object(["kind": .string(kind.rawValue), "data": .object(data)])
        do {
            return try decoder.decode(RavineEvent.self, from: wrapped.json())
        } catch {
            throw .decodingFailed("RecordLine \(seq) event: \(RavineJSON.describe(error))")
        }
    }

    /// Reads one line. Fails on anything that is not a whole line of version 1, or of version 2
    /// with a source inside the computer that says it is a report.
    public static func decode(line: String) throws(RavineError) -> RecordLine {
        let entries = decodeEntries(Data(line.utf8))
        guard let entry = entries.first, entries.count == 1 else { throw .decodingFailed("RecordLine: not one line") }
        switch entry {
        case .line(let line): return line
        case .unreadable(let line): throw line.error
        }
    }

    /// Reads the lines `ravine_record_query` hands out: one per line, empty lines skipped.
    public static func decodeLines(_ data: Data) throws(RavineError) -> [RecordLine] {
        var lines: [RecordLine] = []
        for entry in decodeEntries(data) {
            switch entry {
            case .line(let line): lines.append(line)
            case .unreadable(let line): throw line.error
            }
        }
        return lines
    }
}

/// Reuses one `JSONDecoder` across a batch of `RecordLine.engineEvent` calls.
public struct RecordEventDecoder {
    private let decoder = RecordLine.makeEventDecoder()

    public init() {}

    public func decode(_ line: RecordLine) throws(RavineError) -> RavineEvent? {
        try line.engineEvent(decoder: decoder)
    }
}

/// A line of the record this build cannot read: text that is not a whole line of version 1, or
/// not UTF-8. It is kept beside the lines read, in its place, and never read as a fact, a report
/// or a gap: nothing in it is known but its bytes.
public struct UnreadableRecordLine: Hashable, Sendable {
    /// The line's own number, when the line is a JSON object that still names one. Nothing else
    /// is taken from it.
    public let seq: UInt64?
    /// The number of the line read before it in the same answer, or the one the read went on
    /// after; nil at the start of the record. It places a line that names no number of its own.
    public let after: UInt64?
    /// Which line with no number of its own this is among those after the same line: 0 for the
    /// first. 0 for a line that names a number.
    public let ordinal: Int
    /// The line as stored, its bytes that are not UTF-8 replaced by U+FFFD.
    public let raw: String
    /// The bytes the line takes as held: those of `raw`, which a byte that is not UTF-8 grows
    /// to the three of U+FFFD, and never fewer than the line's own.
    public let byteCount: Int
    /// Why it could not be read, for a log; never shown to a person as it is.
    public let reason: String
    /// The start of the line, escaped, as the app shows it: at most `shownCharacters`, then how
    /// many bytes of the line it leaves out. Worked out once, when the line is read, so showing
    /// it costs nothing however often a view asks.
    public let shownText: String
    /// The shorter start VoiceOver reads: at most `spokenCharacters`.
    public let spokenText: String
    /// The version the line says it is of, when that is one this build does not read.
    let version: Int?

    /// How much of a line is shown, and read aloud (`engine/src/appcore/record_rows.zig`).
    public static let shownCharacters = 2_000
    public static let spokenCharacters = 200

    var error: RavineError { version.map(RavineError.unsupportedVersion) ?? .decodingFailed(reason) }

    /// Where the line stands in its record: at its own number, or just after the line it follows.
    public var position: RecordPosition {
        if let seq { return RecordPosition(seq: seq, sub: 0) }
        return RecordPosition(seq: after, sub: 1 + ordinal)
    }
}

extension UnreadableRecordLine {
    /// The line `stored`, as the library's `row` says of it; `ordinal` counts from the first line with no
    /// number after the same line.
    init(stored: UnsafeRawBufferPointer, row: [String: JSONValue], after: UInt64?, ordinal: Int) {
        seq = row["seq"]?.uint64Value
        self.after = after
        self.ordinal = seq == nil ? ordinal : 0
        raw = String(decoding: stored, as: UTF8.self)
        byteCount = max(stored.count, raw.utf8.count)
        version = row["v"]?.int64Value.map(Int.init)
        reason = version.map { "RecordLine: version \($0), which this app does not read" }
            ?? row["unreadable"]?.stringValue ?? "the library did not read it"
        func start(_ key: String) -> String {
            let text = row[key]?.stringValue ?? "", more = row[key + "_more"]?.uint64Value ?? 0
            return more > 0 ? "\(text)… (\(more.formatted()) more bytes)" : text
        }
        shownText = start("text")
        spokenText = start("spoken")
    }
}

/// Where an entry stands in its record, oldest first: a line at its number, then the lines with
/// no number of their own that came after it, in the order read. A nil `seq` is the record's
/// start.
public struct RecordPosition: Hashable, Sendable, Comparable {
    public let seq: UInt64?
    public let sub: Int

    public init(seq: UInt64?, sub: Int) {
        self.seq = seq
        self.sub = sub
    }

    public static func < (a: RecordPosition, b: RecordPosition) -> Bool {
        switch (a.seq, b.seq) {
        case (nil, nil): a.sub < b.sub
        case (nil, _): true
        case (_, nil): false
        case (let x?, let y?): x != y ? x < y : a.sub < b.sub
        }
    }
}

/// One line `ravine_record_query` handed out: read, or kept as the line this build cannot read.
public enum RecordEntry: Hashable, Sendable {
    case line(RecordLine)
    case unreadable(UnreadableRecordLine)

    public var position: RecordPosition {
        switch self {
        case .line(let l): RecordPosition(seq: l.seq, sub: 0)
        case .unreadable(let u): u.position
        }
    }

    /// The bytes the line takes as stored.
    public var byteCount: Int {
        switch self {
        case .line(let l): l.raw.utf8.count
        case .unreadable(let u): u.byteCount
        }
    }

    /// The line number the entry names, for a read that goes on after it.
    public var seq: UInt64? {
        switch self {
        case .line(let l): l.seq
        case .unreadable(let u): u.seq
        }
    }
}

extension RecordLine {
    /// Reads the lines `ravine_record_query` hands out, one per line, empty lines skipped. A line
    /// that cannot be read is kept, as an `UnreadableRecordLine` in its place, and the lines
    /// before and after it are still read. `after` is the number the read went on after.
    public static func decodeEntries(_ data: Data, after: UInt64? = nil) -> [RecordEntry] {
        var decoder = RecordEntryDecoder(after: after)
        return decoder.decode(data)
    }
}

/// Reads the lines of one record query as they come, page after page: a line with no number of
/// its own is placed after the last line read, on an earlier page as on its own. Each line's text
/// is copied out of the page, so nothing it keeps holds on to the page.
public struct RecordEntryDecoder: Sendable {
    private var last: UInt64?
    private var ordinal = 0

    /// `after` is the number the read went on after.
    public init(after: UInt64?) {
        last = after
    }

    /// The lines of one page, whole lines each ending in a newline; empty lines are skipped.
    public mutating func decode(_ page: Data) -> [RecordEntry] {
        var out = emptyBuf
        let status = withRavineStr(page) { ravine_record_read($0, RavineOptU64(present: last != nil, value: last ?? 0), &out) }
        var message = status.message
        _ = consumeBuffer(&message)
        let answer = consumeBuffer(&out)
        return page.withUnsafeBytes { page in
            answer.withUnsafeBytes { answer in
                var rows = answer.split(separator: 0x0A).makeIterator()
                return page.split(separator: 0x0A).map { line in
                    let row = rows.next().flatMap { try? RavineJSON.object(UnsafeRawBufferPointer(rebasing: $0)) } ?? [:]
                    return read(UnsafeRawBufferPointer(rebasing: line), row)
                }
            }
        }
    }

    private mutating func read(_ stored: UnsafeRawBufferPointer, _ row: [String: JSONValue]) -> RecordEntry {
        // A byte order mark opens a text without being part of it.
        let text = stored.starts(with: [0xEF, 0xBB, 0xBF]) ? UnsafeRawBufferPointer(rebasing: stored.dropFirst(3)) : stored
        if let line = RecordLine(raw: text, row: row) {
            last = line.seq
            ordinal = 0
            return .line(line)
        }
        let line = UnreadableRecordLine(stored: stored, row: row, after: last, ordinal: ordinal)
        if let seq = line.seq {
            last = seq
            ordinal = 0
        } else {
            ordinal += 1
        }
        return .unreadable(line)
    }
}
