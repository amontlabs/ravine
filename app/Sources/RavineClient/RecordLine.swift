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
public enum RecordQueryKind: Hashable, Sendable, CaseIterable {
    case modelCall
    case toolCall
    case fileChange
    case hostReached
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

    init?(_ text: String) {
        if text == "engine" {
            self = .engine
            return
        }
        guard text.hasPrefix("c"), let id = parseDecimal(text.dropFirst()), id != 0 else { return nil }
        self = .computer(id)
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
}

/// One stored line of the record, as `engine/src/recorder/recorder.zig` writes it. A line whose
/// source is an engine event is a fact, and only such a line names an engine event's kind.
extension RecordLine {
    /// Whether the line says that something may be missing from the record: a gap of the disk is one
    /// only when its reason is a loss, as the engine sorts it (`ravine_record_disk_gap_is_loss`). The log
    /// a kernel found at its start and wrote in place is none.
    public var isLoss: Bool {
        switch kind {
        case .gap, .silence: return true
        case .diskGap:
            guard let reason = fields["reason"]?.stringValue else { return true }
            var loss = true
            let status = withRavineStr(reason) { ravine_record_disk_gap_is_loss($0, &loss) }
            var message = status.message
            _ = consumeBuffer(&message)
            return loss
        default: return false
        }
    }

    /// The kind a query asks for this line by, as the engine sorts it (`StoredKind.queryKind` in
    /// `engine/src/protocol/api.zig`): every fact that is not one of the six kinds a query names is
    /// `control`, the boundary's own kinds among them.
    var queryKind: RecordQueryKind {
        if self.is == .report { return .report }
        return switch kind {
        case .modelCall: .modelCall
        case .toolCall: .toolCall
        case .fileChange: .fileChange
        case .hostReached: .hostReached
        case .gap, .diskGap, .silence: isLoss ? .gap : .control
        default: .control
        }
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

    public var computerId: UInt64? { fields["computer_id"]?.uint64Value }
    public var operationKind: OperationKind? { fields["operation_kind"]?.stringValue.flatMap(OperationKind.init(rawValue:)) }
    public var portKind: PortKind? { fields["port_kind"]?.stringValue.flatMap(PortKind.init(rawValue:)) }
    /// For `computer_checkpoint`: whether the checkpoint was just taken, rather than gone back to.
    public var taken: Bool? { fields["taken"]?.boolValue }
    /// For `computer_checkpoint`: the text the checkpoint was asked for with, if any.
    public var label: String? { fields["label"]?.stringValue }
    /// Whether the line is a mark of a checkpoint's moment, which each source of a computer's helper
    /// writes: a word of Ravine's to itself, by which it puts each line under the checkpoint it came
    /// before. Nothing happened: only the raw log shows it (`engine/src/receipts/tap.zig`, `isMark`).
    public var isMomentMark: Bool {
        guard kind == .control, fields["control"]?.stringValue == "checkpoint_moment" else { return false }
        return switch (source) {
        case .outside("boundary"), .outside("disk_tap"), .inside("kernel_ring"), .inside("cli_report"): true
        default: false
        }
    }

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
        var copy = line
        let result: Result<RecordLine, RavineError> = copy.withUTF8 { bytes in
            Result { () throws(RavineError) -> RecordLine in
                var parser = RecordJSONParser(bytes: bytes)
                try parser.parseRecordLine()
                return try parser.finishRecordLine(raw: line)
            }
        }
        return try result.get()
    }

    /// Reads the lines `ravine_record_query` hands out: one per line, empty lines skipped.
    public static func decodeLines(_ data: Data) throws(RavineError) -> [RecordLine] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw .decodingFailed("RecordLine: text is not UTF-8")
        }
        var lines: [RecordLine] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            lines.append(try decode(line: String(line)))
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

/// Single-pass strict UTF-8 JSON parser for record lines: enforces UTF-8/no-NUL, bounded depth
/// (`<= RavineJSON.maxDepth`), canonical top-level `"source"` (no duplicates, and
/// `engine_event` written with digits alone, since Zig's `std.json` reads `3.0` as a float),
/// and extracts the 8 common fields directly without a throwaway dictionary.
private struct RecordJSONParser {
    private static let syntaxError = RavineError.decodingFailed("RecordLine: invalid JSON")
    private static let notUTF8Error = RavineError.decodingFailed("JSON is not UTF-8")
    private static let tooDeepError = RavineError.decodingFailed("JSON nesting too deep")

    enum SourceState { case missing, notObject, invalid, valid(RecordSource) }
    enum TopKey { case v, seq, prev, time, computer, source, `is`, kind, other(String) }

    let bytes: UnsafeBufferPointer<UInt8>
    var pos = 0
    var v, seq, prev, time, computer, isVal, kind: JSONValue?
    var source: SourceState = .missing
    var sourceCount = 0
    var fields: [String: JSONValue] = [:]

    mutating func parseRecordLine(seqOnly: Bool = false) throws(RavineError) {
        guard let first = bytes.first else { throw Self.syntaxError }
        if first >= 0x80 || first == 0 { throw Self.notUTF8Error }
        try skipWS()
        try parseObjectMembers(depth: 1) { p throws(RavineError) in
            let key = try p.parseTopKey(seqOnly: seqOnly)
            try p.expectColon()
            if seqOnly {
                if case .seq = key { p.seq = try p.parseValue(depth: 1) } else { _ = try p.parseValue(depth: 1) }
                return
            }
            switch key {
            case .v: p.v = try p.parseValue(depth: 1)
            case .seq: p.seq = try p.parseValue(depth: 1)
            case .prev: p.prev = try p.parseValue(depth: 1)
            case .time: p.time = try p.parseValue(depth: 1)
            case .computer: p.computer = try p.parseValue(depth: 1)
            case .source:
                p.sourceCount += 1
                try p.parseSource(depth: 1)
            case .is: p.isVal = try p.parseValue(depth: 1)
            case .kind: p.kind = try p.parseValue(depth: 1)
            case .other(let name): p.fields[name] = try p.parseValue(depth: 1)
            }
        }
        try skipWS()
        guard pos == bytes.count else { throw Self.syntaxError }
    }

    func finishRecordLine(raw: String) throws(RavineError) -> RecordLine {
        func fail(_ what: String) -> RavineError { .decodingFailed("RecordLine: \(what)") }
        guard let vNum = v?.int64Value else { throw fail("no v") }
        guard vNum >= Int64(RecordLine.formatVersion), vNum <= Int64(RecordLine.newestVersion) else {
            throw .unsupportedVersion(Int(clamping: vNum))
        }
        guard let seqNum = seq?.uint64Value else { throw fail("no seq") }
        guard let prevText = prev?.stringValue, isLowerHex(prevText, count: 64) else { throw fail("no prev") }
        guard let timeStr = time?.stringValue, let timeNs = parseRFC3339(timeStr) else { throw fail("no time") }
        guard let scopeText = computer?.stringValue, let scope = RecordScope(scopeText) else { throw fail("no computer") }
        let parsedSource: RecordSource
        switch source {
        case .missing, .notObject: throw fail("no source")
        case .invalid: throw fail("unknown source")
        case .valid(let s): parsedSource = s
        }
        guard let isText = isVal?.stringValue, let isVal = RecordLineIs(rawValue: isText) else { throw fail("no is") }
        let fromEngine = if case .engineEvent = parsedSource { true } else { false }
        let fromInside = if case .inside = parsedSource { true } else { false }
        // The recorder writes every engine event as a fact.
        guard !fromEngine || isVal == .fact else { throw fail("an engine event that is a report") }
        // A program inside the computer only ever reports: a line of it that says it is a fact
        // is not one Ravine wrote. Its lines, and only its, are of version 2.
        guard !fromInside || isVal == .report else { throw fail("a source inside the computer that says it is a fact") }
        guard fromInside == (vNum == 2) else { throw fail("a source inside the computer is written in version 2 alone") }
        guard let kindText = kind?.stringValue else { throw fail("no kind") }
        return RecordLine(
            v: Int(vNum), seq: seqNum, prev: prevText,
            time: Date(timeIntervalSince1970: TimeInterval(timeNs) / 1_000_000_000),
            timeString: timeStr, timeNs: timeNs, computer: scope, source: parsedSource, is: isVal,
            kind: RecordLineKind(rawValue: kindText, fromEngine: fromEngine), fields: fields, raw: raw)
    }

    private mutating func parseSource(depth: Int) throws(RavineError) {
        guard pos < bytes.count else { throw Self.syntaxError }
        if sourceCount > 1 { _ = try parseValue(depth: depth); source = .invalid; return }
        if bytes[pos] != 0x7B { _ = try parseValue(depth: depth); source = .notObject; return }
        let nextDepth = depth + 1
        var seen: UInt8 = 0 // bit0=outside, bit1=inside, bit2=engine_event, bit3=history
        var outsideName, insideName, historyHex: String?
        var engineSeq: UInt64?
        var valid = true
        try parseObjectMembers(depth: nextDepth) { p throws(RavineError) in
            let key = try p.parseString()
            try p.expectColon()
            let tokStart = p.pos
            let val = try p.parseValue(depth: nextDepth)
            switch key {
            case "outside":
                if (seen & 1) != 0 { valid = false }; seen |= 1
                if case .string(let s) = val { outsideName = s } else { valid = false }
            case "inside":
                if (seen & 2) != 0 { valid = false }; seen |= 2
                if case .string(let s) = val { insideName = s } else { valid = false }
            case "engine_event":
                if (seen & 4) != 0 { valid = false }; seen |= 4
                let digits = tokStart < p.pos && (tokStart..<p.pos).allSatisfy { p.bytes[$0] >= 0x30 && p.bytes[$0] <= 0x39 }
                if digits, let u = val.uint64Value { engineSeq = u } else { valid = false }
            case "history":
                if (seen & 8) != 0 { valid = false }; seen |= 8
                if case .string(let s) = val, HistoryId(hex: s) != nil { historyHex = s } else { valid = false }
            default: valid = false
            }
        }
        if !valid { source = .invalid }
        else if seen == 1, let n = outsideName { source = .valid(.outside(n)) }
        else if seen == 2, let n = insideName { source = .valid(.inside(n)) }
        else if (seen == 4 || seen == 12), let s = engineSeq { source = .valid(.engineEvent(seq: s, history: historyHex)) }
        else { source = .invalid }
    }

    private mutating func parseObjectMembers(depth: Int, _ member: (inout RecordJSONParser) throws(RavineError) -> Void) throws(RavineError) {
        if depth > RavineJSON.maxDepth { throw Self.tooDeepError }
        guard pos < bytes.count, bytes[pos] == 0x7B else { throw Self.syntaxError }
        pos += 1; try skipWS()
        if pos < bytes.count, bytes[pos] == 0x7D { pos += 1; return }
        while true {
            try member(&self)
            try skipWS()
            guard pos < bytes.count else { throw Self.syntaxError }
            let sep = bytes[pos]; pos += 1
            if sep == 0x2C { try skipWS(); continue }
            if sep == 0x7D { return }
            throw Self.syntaxError
        }
    }

    @inline(__always)
    private mutating func expectColon() throws(RavineError) {
        try skipWS()
        guard pos < bytes.count, bytes[pos] == 0x3A else { throw Self.syntaxError }
        pos += 1; try skipWS()
    }

    @inline(__always)
    private mutating func skipWS() throws(RavineError) {
        while pos < bytes.count {
            let b = bytes[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos += 1 }
            else if b == 0 { throw Self.notUTF8Error }
            else { return }
        }
    }

    /// Scans a JSON string; returns raw UTF-8 byte range when unescaped, or decoded String when escaped.
    private enum RawStr { case slice(Range<Int>), decoded(String) }

    private mutating func scanString() throws(RavineError) -> RawStr {
        guard pos < bytes.count, bytes[pos] == 0x22 else { throw Self.syntaxError }
        pos += 1
        let start = pos
        while pos < bytes.count {
            let b = bytes[pos]
            if b == 0x22 { let end = pos; pos += 1; return .slice(start..<end) }
            if b == 0x5C { return .decoded(try parseEscapedString(prefix: start..<pos)) }
            if b < 0x20 { throw b == 0 ? Self.notUTF8Error : Self.syntaxError }
            pos += 1
        }
        throw Self.syntaxError
    }

    private mutating func parseString() throws(RavineError) -> String {
        switch try scanString() {
        case .slice(let r): String(decoding: bytes[r], as: UTF8.self)
        case .decoded(let s): s
        }
    }

    private mutating func parseTopKey(seqOnly: Bool) throws(RavineError) -> TopKey {
        @inline(__always) func eq(_ r: Range<Int>, _ lit: StaticString) -> Bool {
            lit.withUTF8Buffer { b in (0..<b.count).allSatisfy { bytes[r.lowerBound + $0] == b[$0] } }
        }
        switch try scanString() {
        case .slice(let r):
            switch r.count {
            case 1 where bytes[r.lowerBound] == UInt8(ascii: "v"): return .v
            case 2 where eq(r, "is"): return .is
            case 3 where eq(r, "seq"): return .seq
            case 4:
                if eq(r, "prev") { return .prev }
                if eq(r, "time") { return .time }
                if eq(r, "kind") { return .kind }
            case 6 where eq(r, "source"): return .source
            case 8 where eq(r, "computer"): return .computer
            default: break
            }
            return seqOnly ? .other("") : .other(String(decoding: bytes[r], as: UTF8.self))
        case .decoded(let s):
            return switch s {
            case "v": .v; case "seq": .seq; case "prev": .prev; case "time": .time
            case "computer": .computer; case "source": .source; case "is": .is; case "kind": .kind
            default: .other(s)
            }
        }
    }

    private mutating func parseValue(depth: Int) throws(RavineError) -> JSONValue {
        guard pos < bytes.count else { throw Self.syntaxError }
        switch bytes[pos] {
        case 0: throw Self.notUTF8Error
        case 0x22: return .string(try parseString())
        case 0x7B:
            var dict: [String: JSONValue] = [:]
            try parseObjectMembers(depth: depth + 1) { p throws(RavineError) in
                let k = try p.parseString(); try p.expectColon(); dict[k] = try p.parseValue(depth: depth + 1)
            }
            return .object(dict)
        case 0x5B:
            if depth + 1 > RavineJSON.maxDepth { throw Self.tooDeepError }
            pos += 1; try skipWS()
            var arr: [JSONValue] = []
            if pos < bytes.count, bytes[pos] == 0x5D { pos += 1; return .array(arr) }
            while true {
                arr.append(try parseValue(depth: depth + 1)); try skipWS()
                guard pos < bytes.count else { throw Self.syntaxError }
                let sep = bytes[pos]; pos += 1
                if sep == 0x2C { try skipWS(); continue }
                if sep == 0x5D { return .array(arr) }
                throw Self.syntaxError
            }
        case UInt8(ascii: "t"): try expectLiteral("true"); return .bool(true)
        case UInt8(ascii: "f"): try expectLiteral("false"); return .bool(false)
        case UInt8(ascii: "n"): try expectLiteral("null"); return .null
        case UInt8(ascii: "-"), 0x30...0x39: return try parseNumber()
        default: throw Self.syntaxError
        }
    }

    private mutating func expectLiteral(_ lit: StaticString) throws(RavineError) {
        let err: RavineError? = lit.withUTF8Buffer { buf in
            for i in 0..<buf.count {
                guard pos + i < bytes.count else { return Self.syntaxError }
                let b = bytes[pos + i]
                if b != buf[i] { return b == 0 ? Self.notUTF8Error : Self.syntaxError }
            }
            return nil
        }
        if let err { throw err }
        pos += lit.utf8CodeUnitCount
    }

    private mutating func parseEscapedString(prefix: Range<Int>) throws(RavineError) -> String {
        var out: [UInt8] = []; out.reserveCapacity(prefix.count + 16); out.append(contentsOf: bytes[prefix])
        while pos < bytes.count {
            let b = bytes[pos]
            if b == 0x22 { pos += 1; return String(decoding: out, as: UTF8.self) }
            if b == 0x5C {
                pos += 1
                guard pos < bytes.count else { throw Self.syntaxError }
                let esc = bytes[pos]; pos += 1
                switch esc {
                case 0x22, 0x5C, 0x2F: out.append(esc)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    let u1 = try readHex4()
                    let code: UInt32
                    if (0xD800...0xDBFF).contains(u1) {
                        guard pos + 2 <= bytes.count, bytes[pos] == 0x5C, bytes[pos + 1] == UInt8(ascii: "u") else { throw Self.syntaxError }
                        pos += 2
                        let u2 = try readHex4()
                        guard (0xDC00...0xDFFF).contains(u2) else { throw Self.syntaxError }
                        code = 0x10000 + (UInt32(u1 - 0xD800) << 10) + UInt32(u2 - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(u1) { throw Self.syntaxError }
                    else { code = UInt32(u1) }
                    guard let scalar = Unicode.Scalar(code) else { throw Self.syntaxError }
                    out.append(contentsOf: scalar.utf8)
                case 0: throw Self.notUTF8Error
                default: throw Self.syntaxError
                }
                continue
            }
            if b < 0x20 { throw b == 0 ? Self.notUTF8Error : Self.syntaxError }
            out.append(b); pos += 1
        }
        throw Self.syntaxError
    }

    private mutating func readHex4() throws(RavineError) -> UInt16 {
        guard pos + 4 <= bytes.count else { throw Self.syntaxError }
        var val: UInt16 = 0
        for _ in 0..<4 {
            let b = bytes[pos]; pos += 1
            let d: UInt16
            if b >= 0x30 && b <= 0x39 { d = UInt16(b - 0x30) }
            else if b >= 0x61 && b <= 0x66 { d = UInt16(b - 0x57) }
            else if b >= 0x41 && b <= 0x46 { d = UInt16(b - 0x37) }
            else { throw b == 0 ? Self.notUTF8Error : Self.syntaxError }
            val = (val << 4) | d
        }
        return val
    }

    private mutating func parseNumber() throws(RavineError) -> JSONValue {
        let start = pos
        let neg = bytes[pos] == UInt8(ascii: "-")
        if neg { pos += 1 }
        guard pos < bytes.count else { throw Self.syntaxError }
        let intStart = pos
        if bytes[pos] == 0x30 {
            pos += 1
            if pos < bytes.count, bytes[pos] >= 0x30, bytes[pos] <= 0x39 { throw Self.syntaxError }
        } else if bytes[pos] >= 0x31, bytes[pos] <= 0x39 {
            while pos < bytes.count, bytes[pos] >= 0x30, bytes[pos] <= 0x39 { pos += 1 }
        } else { throw bytes[pos] == 0 ? Self.notUTF8Error : Self.syntaxError }
        var isFloat = false
        if pos < bytes.count, bytes[pos] == UInt8(ascii: ".") {
            isFloat = true; pos += 1; let s = pos
            while pos < bytes.count, bytes[pos] >= 0x30, bytes[pos] <= 0x39 { pos += 1 }
            guard pos > s else { throw Self.syntaxError }
        }
        if pos < bytes.count, bytes[pos] == UInt8(ascii: "e") || bytes[pos] == UInt8(ascii: "E") {
            isFloat = true; pos += 1
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "+") || bytes[pos] == UInt8(ascii: "-") { pos += 1 }
            let s = pos
            while pos < bytes.count, bytes[pos] >= 0x30, bytes[pos] <= 0x39 { pos += 1 }
            guard pos > s else { throw Self.syntaxError }
        }
        if !isFloat {
            var acc: UInt64 = 0, overflow = false
            for i in intStart..<pos {
                let (m, o1) = acc.multipliedReportingOverflow(by: 10)
                let (s, o2) = m.addingReportingOverflow(UInt64(bytes[i] - 0x30))
                if o1 || o2 { overflow = true; break }
                acc = s
            }
            if !overflow {
                if neg {
                    if acc <= UInt64(Int64.max) { return .int(-Int64(acc)) }
                    if acc == UInt64(Int64.max) &+ 1 { return .int(Int64.min) }
                } else {
                    return acc <= UInt64(Int64.max) ? .int(Int64(acc)) : .uint(acc)
                }
            }
        }
        guard let d = Double(String(decoding: bytes[start..<pos], as: UTF8.self)), d.isFinite else { throw Self.syntaxError }
        return .double(d)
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

    /// How much of a line is shown, and read aloud.
    public static let shownCharacters = 2_000
    public static let spokenCharacters = 200

    /// `bytes` is the line as stored, which the previews are read from, so that a byte that is
    /// not UTF-8 shows as itself and the bytes left out are counted as stored; without it, the
    /// bytes of `raw`.
    public init(
        seq: UInt64?, after: UInt64?, ordinal: Int = 0, raw: String, byteCount: Int? = nil, reason: String,
        bytes: Data? = nil
    ) {
        self.seq = seq
        self.after = after
        self.ordinal = seq == nil ? ordinal : 0
        self.raw = raw
        self.byteCount = max(byteCount ?? 0, raw.utf8.count)
        self.reason = reason
        if let bytes {
            shownText = Self.preview(bytes, Self.shownCharacters)
            spokenText = Self.preview(bytes, Self.spokenCharacters)
        } else {
            shownText = Self.preview(raw.utf8, Self.shownCharacters)
            spokenText = Self.preview(raw.utf8, Self.spokenCharacters)
        }
    }

    private static func preview(_ bytes: some Collection<UInt8>, _ max: Int) -> String {
        let (start, more) = escapedPrefix(of: bytes, maxCharacters: max)
        return more > 0 ? "\(start)… (\(more.formatted()) more bytes)" : start
    }

    /// Where the line stands in its record: at its own number, or just after the line it follows.
    public var position: RecordPosition {
        if let seq { return RecordPosition(seq: seq, sub: 0) }
        return RecordPosition(seq: after, sub: 1 + ordinal)
    }

    /// The start of the line as text that shows every character, at most `maxCharacters` of
    /// it, and how many bytes of the line come after what it shows. A control character, a
    /// backslash, and a character that is invisible or turns text around are written as escapes,
    /// as `engine/src/io/printable.zig` shows text, so nothing in the line can pass for
    /// something else on screen. Only the start is read: a line of a megabyte costs what it shows.
    public func escapedPrefix(maxCharacters: Int) -> (text: String, moreBytes: Int) {
        Self.escapedPrefix(of: raw.utf8, maxCharacters: maxCharacters)
    }

    /// `escapedPrefix` of the bytes of a line as stored: a byte that is not UTF-8 is written
    /// `\xNN`, as `engine/src/io/printable.zig` writes it, and the bytes left out are those of the
    /// line as stored.
    public static func escapedPrefix(of bytes: some Collection<UInt8>, maxCharacters: Int) -> (text: String, moreBytes: Int) {
        var out = ""
        var shown = 0
        var used = 0
        var at = bytes.startIndex
        var parser = Unicode.UTF8.ForwardParser()
        var input = bytes.makeIterator()
        reading: while true {
            let piece: String
            let length: Int
            switch parser.parseScalar(from: &input) {
            case .emptyInput:
                break reading
            case .error(let n):
                // One escape for each byte the parser could not read.
                piece = bytes[at..<bytes.index(at, offsetBy: n)].map { "\\x\(String($0, radix: 16).leftPadded(to: 2))" }.joined()
                length = n
            case .valid(let encoded):
                let scalar = Unicode.UTF8.decode(encoded)
                length = encoded.count
                switch scalar {
                case "\\": piece = "\\\\"
                case "\n": piece = "\\n"
                case "\r": piece = "\\r"
                case "\t": piece = "\\t"
                default:
                    piece = isShown(scalar.value) ? String(scalar) : "\\u{\(String(scalar.value, radix: 16))}"
                }
            }
            if shown + piece.count > maxCharacters { break }
            out += piece
            shown += piece.count
            used += length
            at = bytes.index(at, offsetBy: length)
        }
        return (out, bytes.count - used)
    }

    /// Whether a character is shown as itself: printable ASCII, or one past the C1 controls
    /// that is not invisible. The same set as `isShown` in `engine/src/io/printable.zig`.
    static func isShown(_ v: UInt32) -> Bool {
        if v >= 0x20 && v < 0x7F { return true }
        return v >= 0xA0 && !isInvisible(v)
    }

    /// The characters that show nothing, join or turn text around: `isInvisible` in
    /// `engine/src/io/printable.zig`.
    static func isInvisible(_ v: UInt32) -> Bool {
        switch v {
        case 0xAD, 0x34F, 0x61C, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F, 0x200B...0x200F,
             0x2028...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB,
             0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF:
            true
        default:
            false
        }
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

    /// The number a line this build cannot read still names: its top-level `seq`, when the line
    /// is a JSON object of bounded depth.
    static func seqOfUnreadable(_ data: Data) -> UInt64? {
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        return text.withUTF8 { bytes in
            var parser = RecordJSONParser(bytes: bytes)
            guard (try? parser.parseRecordLine(seqOnly: true)) != nil else { return nil }
            return parser.seq?.uint64Value
        }
    }

    static func describe(_ error: RavineError) -> String {
        switch error {
        case .decodingFailed(let what): what
        case .unsupportedVersion(let v): "RecordLine: version \(v), which this app does not read"
        default: "\(error)"
        }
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
    public mutating func decode(_ data: Data) -> [RecordEntry] {
        data.withUnsafeBytes { page in
            page.split(separator: 0x0A, omittingEmptySubsequences: true).map { read(UnsafeRawBufferPointer(rebasing: $0)) }
        }
    }

    private mutating func read(_ bytes: UnsafeRawBufferPointer) -> RecordEntry {
        // A byte order mark opens a text without being part of it.
        let marked = bytes.starts(with: [0xEF, 0xBB, 0xBF])
        let text = UnsafeRawBufferPointer(rebasing: bytes.dropFirst(marked ? 3 : 0))
        let reason: String
        if let text = String(validating: text, as: UTF8.self) {
            do {
                let line = try RecordLine.decode(line: text)
                last = line.seq
                ordinal = 0
                return .line(line)
            } catch {
                reason = RecordLine.describe(error)
            }
        } else {
            reason = "the line is not UTF-8"
        }
        let stored = Data(bytes)
        let seq = RecordLine.seqOfUnreadable(stored)
        defer {
            if let seq {
                last = seq
                ordinal = 0
            } else {
                ordinal += 1
            }
        }
        return .unreadable(UnreadableRecordLine(
            seq: seq, after: last, ordinal: ordinal, raw: String(decoding: stored, as: UTF8.self),
            byteCount: stored.count, reason: reason, bytes: stored))
    }
}

/// Reads a time as the engine writes it (`2026-11-28T10:01:00.000000000Z`): exactly that form, a
/// real instant of the UTC calendar from 1970 to the last nanosecond an `Int64` holds. Anything
/// else is nil.
public func parseRFC3339(_ text: String) -> Int64? {
    var copy = text
    return copy.withUTF8 { s in
        guard s.count == 30, s[4] == 0x2D, s[7] == 0x2D, s[10] == 0x54,
              s[13] == 0x3A, s[16] == 0x3A, s[19] == 0x2E, s[29] == 0x5A else { return nil }
        @inline(__always) func digits(_ lo: Int, _ hi: Int) -> UInt64? {
            var n: UInt64 = 0
            for i in lo..<hi {
                let b = s[i]; guard b >= 0x30, b <= 0x39 else { return nil }
                n = n * 10 + UInt64(b - 0x30)
            }
            return n
        }
        guard let year = digits(0, 4), let month = digits(5, 7), let day = digits(8, 10),
              let hour = digits(11, 13), let minute = digits(14, 16), let second = digits(17, 19),
              let frac = digits(20, 29),
              year >= 1970, (1...12).contains(month), hour <= 23, minute <= 59, second <= 59 else { return nil }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let maxDay: UInt64 = month == 2 ? (isLeap ? 29 : 28) : ([4, 6, 9, 11].contains(month) ? 30 : 31)
        guard day >= 1, day <= maxDay else { return nil }
        let y = month <= 2 ? year - 1 : year, era = y / 400, yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        let secs = ((days * 24 + hour) * 60 + minute) * 60 + second
        let (ns, o1) = secs.multipliedReportingOverflow(by: 1_000_000_000)
        guard !o1 else { return nil }
        let (total, o2) = ns.addingReportingOverflow(frac)
        return (!o2 && total <= UInt64(Int64.max)) ? Int64(total) : nil
    }
}

private func isLowerHex(_ text: String, count: Int) -> Bool {
    text.utf8.count == count && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}

private func parseDecimal(_ text: Substring) -> UInt64? {
    var count = 0, first: UInt8 = 0, n: UInt64 = 0
    for b in text.utf8 {
        guard b >= 0x30, b <= 0x39 else { return nil }
        if count == 0 { first = b }
        let (m, o1) = n.multipliedReportingOverflow(by: 10)
        let (s, o2) = m.addingReportingOverflow(UInt64(b - 0x30))
        guard !o1, !o2 else { return nil }
        n = s; count += 1
    }
    return (count > 0 && (count == 1 || first != 0x30)) ? n : nil
}

private extension String {
    func leftPadded(to width: Int) -> String { count >= width ? self : String(repeating: "0", count: width - count) + self }
}
