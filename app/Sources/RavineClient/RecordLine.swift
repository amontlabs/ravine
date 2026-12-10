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
        .held, .holdEnded, .yesSpent, .hostReconnected, .network, .service, .serviceCall, .headerSet, .headerRemoved,
    ]

    /// The kind a line names. Only a line whose source is an engine event names an engine
    /// event: the same name on a line from outside the engine is kept as `other`, so nothing
    /// written from outside is ever read as the engine's.
    public init(rawValue: String, fromEngine: Bool = true) {
        if let e = RavineEventKind(rawValue: rawValue) {
            self = fromEngine ? .event(e) : .other(rawValue)
            return
        }
        self = Self.named.first { $0.rawValue == rawValue } ?? .other(rawValue)
    }

    public var rawValue: String {
        switch self {
        case .event(let e): e.rawValue
        case .modelCall: "model_call"
        case .toolCall: "tool_call"
        case .fileChange: "file_change"
        case .hostReached: "host_reached"
        case .control: "control"
        case .gap: "gap"
        case .diskGap: "disk_gap"
        case .silence: "silence"
        case .report: "report"
        case .mark: "mark"
        case .caller: "caller"
        case .keychainStore: "keychain_store"
        case .firstSeenHost: "first_seen_host"
        case .lookup: "lookup"
        case .handshakeFailed: "handshake_failed"
        case .requestRefused: "request_refused"
        case .foreignCredential: "foreign_credential"
        case .secretSwapped: "secret_swapped"
        case .placeholderSeen: "placeholder_seen"
        case .request: "request"
        case .replyRefused: "reply_refused"
        case .requestBodyNotRead: "request_body_not_read"
        case .replyCut: "reply_cut"
        case .secretRemoved: "secret_removed"
        case .reply: "reply"
        case .replyRewritten: "reply_rewritten"
        case .websocket: "websocket"
        case .held: "held"
        case .holdEnded: "hold_ended"
        case .yesSpent: "yes_spent"
        case .hostReconnected: "host_reconnected"
        case .network: "network"
        case .service: "service"
        case .serviceCall: "service_call"
        case .headerSet: "header_set"
        case .headerRemoved: "header_removed"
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

    /// The fields common to every line, which `fields` does not repeat.
    static let commonKeys: Set<String> = ["v", "seq", "prev", "time", "computer", "source", "is", "kind"]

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
        guard self.is == .fact, case .engineEvent = source, case .event(let kind) = kind else { return nil }
        var data: [String: JSONValue] = [:]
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
            let bytes = try JSONEncoder().encode(wrapped)
            // A fork recorded by protocol v1 names its checkpoint only; it is still read.
            let decoder = RavineJSON.decoder()
            decoder.userInfo[ParentFields.firstVersionForks] = true
            return try decoder.decode(RavineEvent.self, from: bytes)
        } catch {
            throw .decodingFailed("RecordLine \(seq) event: \(RavineJSON.describe(error))")
        }
    }

    /// Reads one line. Fails on anything that is not a whole line of version 1, or of version 2
    /// with a source inside the computer that says it is a report.
    public static func decode(line: String) throws(RavineError) -> RecordLine {
        let bytes = Data(line.utf8)
        try RavineJSON.checkDepth(bytes)
        let object: [String: JSONValue]
        do {
            object = try JSONDecoder().decode([String: JSONValue].self, from: bytes)
        } catch {
            throw .decodingFailed("RecordLine: \(RavineJSON.describe(error))")
        }
        func fail(_ what: String) -> RavineError { .decodingFailed("RecordLine: \(what)") }
        guard let vNumber = object["v"]?.int64Value else { throw fail("no v") }
        guard vNumber >= Int64(formatVersion), vNumber <= Int64(newestVersion) else { throw .unsupportedVersion(Int(clamping: vNumber)) }
        guard let seq = object["seq"]?.uint64Value else { throw fail("no seq") }
        guard let prev = object["prev"]?.stringValue, isLowerHex(prev, count: 64) else { throw fail("no prev") }
        guard let timeString = object["time"]?.stringValue, let timeNs = parseRFC3339(timeString) else {
            throw fail("no time")
        }
        guard let scopeText = object["computer"]?.stringValue, let scope = RecordScope(scopeText) else {
            throw fail("no computer")
        }
        guard case .object(let sourceObject)? = object["source"] else { throw fail("no source") }
        guard hasCanonicalSource(in: bytes) else { throw fail("unknown source") }
        let source: RecordSource
        if let name = sourceObject["outside"]?.stringValue, sourceObject.count == 1 {
            source = .outside(name)
        } else if let name = sourceObject["inside"]?.stringValue, sourceObject.count == 1 {
            source = .inside(name)
        } else if let eventSeq = sourceObject["engine_event"]?.uint64Value,
                  sourceObject.keys.allSatisfy({ $0 == "engine_event" || $0 == "history" }) {
            var history: String?
            if let value = sourceObject["history"] {
                guard let text = value.stringValue, HistoryId(hex: text) != nil else { throw fail("unknown source") }
                history = text
            }
            source = .engineEvent(seq: eventSeq, history: history)
        } else {
            throw fail("unknown source")
        }
        guard let isText = object["is"]?.stringValue, let isValue = RecordLineIs(rawValue: isText) else {
            throw fail("no is")
        }
        let fromEngine = if case .engineEvent = source { true } else { false }
        let fromInside = if case .inside = source { true } else { false }
        // The recorder writes every engine event as a fact.
        guard !fromEngine || isValue == .fact else { throw fail("an engine event that is a report") }
        // A program inside the computer only ever reports: a line of it that says it is a fact
        // is not one Ravine wrote. Its lines, and only its, are of version 2.
        guard !fromInside || isValue == .report else { throw fail("a source inside the computer that says it is a fact") }
        guard fromInside == (vNumber == 2) else { throw fail("a source inside the computer is written in version 2 alone") }
        guard let kindText = object["kind"]?.stringValue else { throw fail("no kind") }
        return RecordLine(
            v: Int(vNumber), seq: seq, prev: prev,
            time: Date(timeIntervalSince1970: TimeInterval(timeNs) / 1_000_000_000),
            timeString: timeString, timeNs: timeNs, computer: scope, source: source, is: isValue,
            kind: RecordLineKind(rawValue: kindText, fromEngine: fromEngine),
            fields: object.filter { !commonKeys.contains($0.key) },
            raw: line)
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

    /// Checks the raw JSON bytes of a decoded record line so top-level `"source"` appears once,
    /// holds no repeated keys, and when `"engine_event"` is present it is written as an integer
    /// token (no `.`, `e`, or `E`, which `JSONDecoder` converts to `Int64`/`UInt64` for `3.0`,
    /// `3e0`, or `-0.0`, while Zig's `std.json` reads them as floats).
    private static func hasCanonicalSource(in bytes: Data) -> Bool {
        let raw = Array(bytes)
        var i = 0

        func skipWS() {
            while i < raw.count {
                switch raw[i] {
                case 0x20, 0x09, 0x0A, 0x0D: i += 1
                default: return
                }
            }
        }

        func readString() -> String? {
            skipWS()
            guard i < raw.count, raw[i] == UInt8(ascii: "\"") else { return nil }
            let open = i
            i += 1
            var hasEscape = false
            while i < raw.count {
                let b = raw[i]
                if b == UInt8(ascii: "\\") {
                    hasEscape = true
                    i += 2
                    continue
                }
                if b == UInt8(ascii: "\"") {
                    let close = i
                    i += 1
                    if !hasEscape {
                        return String(decoding: raw[(open + 1)..<close], as: UTF8.self)
                    }
                    return try? JSONDecoder().decode(String.self, from: Data(raw[open...close]))
                }
                i += 1
            }
            return nil
        }

        func skipString() -> Bool {
            skipWS()
            guard i < raw.count, raw[i] == UInt8(ascii: "\"") else { return false }
            i += 1
            while i < raw.count {
                let b = raw[i]
                if b == UInt8(ascii: "\\") {
                    i += 2
                    continue
                }
                if b == UInt8(ascii: "\"") {
                    i += 1
                    return true
                }
                i += 1
            }
            return false
        }

        func skipValue() -> Bool {
            skipWS()
            guard i < raw.count else { return false }
            switch raw[i] {
            case UInt8(ascii: "\""):
                return skipString()
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var depth = 0
                while i < raw.count {
                    let b = raw[i]
                    if b == UInt8(ascii: "\"") {
                        guard skipString() else { return false }
                        continue
                    }
                    if b == UInt8(ascii: "{") || b == UInt8(ascii: "[") {
                        depth += 1
                    } else if b == UInt8(ascii: "}") || b == UInt8(ascii: "]") {
                        depth -= 1
                        if depth == 0 {
                            i += 1
                            return true
                        }
                    }
                    i += 1
                }
                return false
            default:
                let start = i
                while i < raw.count {
                    switch raw[i] {
                    case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D:
                        return i > start
                    default:
                        i += 1
                    }
                }
                return i > start
            }
        }

        func scanSourceObject() -> Bool {
            skipWS()
            guard i < raw.count, raw[i] == UInt8(ascii: "{") else { return false }
            i += 1
            var seenKeys: Set<String> = []
            skipWS()
            if i < raw.count, raw[i] == UInt8(ascii: "}") {
                i += 1
                return false
            }
            while true {
                guard let key = readString() else { return false }
                guard seenKeys.insert(key).inserted else { return false }
                skipWS()
                guard i < raw.count, raw[i] == UInt8(ascii: ":") else { return false }
                i += 1
                skipWS()
                if key == "engine_event" {
                    let start = i
                    while i < raw.count {
                        switch raw[i] {
                        case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D:
                            break
                        default:
                            i += 1
                            continue
                        }
                        break
                    }
                    let token = raw[start..<i]
                    guard !token.isEmpty,
                          token.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else {
                        return false
                    }
                } else {
                    guard skipValue() else { return false }
                }
                skipWS()
                guard i < raw.count else { return false }
                if raw[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                if raw[i] == UInt8(ascii: "}") {
                    i += 1
                    return true
                }
                return false
            }
        }

        skipWS()
        guard i < raw.count, raw[i] == UInt8(ascii: "{") else { return false }
        i += 1
        var sources = 0
        skipWS()
        if i < raw.count, raw[i] == UInt8(ascii: "}") { return false }
        while true {
            guard let key = readString() else { return false }
            skipWS()
            guard i < raw.count, raw[i] == UInt8(ascii: ":") else { return false }
            i += 1
            if key == "source" {
                sources += 1
                guard sources == 1 else { return false }
                guard scanSourceObject() else { return false }
            } else {
                guard skipValue() else { return false }
            }
            skipWS()
            guard i < raw.count else { return false }
            if raw[i] == UInt8(ascii: ",") {
                i += 1
                continue
            }
            if raw[i] == UInt8(ascii: "}") {
                return sources == 1
            }
            return false
        }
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
        guard (try? RavineJSON.checkDepth(data)) != nil,
              let object = try? JSONDecoder().decode([String: JSONValue].self, from: data)
        else { return nil }
        return object["seq"]?.uint64Value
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
        var entries: [RecordEntry] = []
        for bytes in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let lineData = Data(bytes)
            let reason: String
            if let text = String(data: lineData, encoding: .utf8) {
                do {
                    let line = try RecordLine.decode(line: text)
                    entries.append(.line(line))
                    last = line.seq
                    ordinal = 0
                    continue
                } catch {
                    reason = RecordLine.describe(error)
                }
            } else {
                reason = "the line is not UTF-8"
            }
            let seq = RecordLine.seqOfUnreadable(lineData)
            entries.append(.unreadable(UnreadableRecordLine(
                seq: seq, after: last, ordinal: ordinal, raw: String(decoding: lineData, as: UTF8.self),
                byteCount: lineData.count, reason: reason, bytes: lineData)))
            if let seq {
                last = seq
                ordinal = 0
            } else {
                ordinal += 1
            }
        }
        return entries
    }
}

/// Reads a time as the engine writes it (`2026-11-28T10:01:00.000000000Z`): exactly that form, a
/// real instant of the UTC calendar from 1970 to the last nanosecond an `Int64` holds. Anything
/// else is nil.
public func parseRFC3339(_ text: String) -> Int64? {
    let s = Array(text.utf8)
    guard s.count == 30, s[4] == UInt8(ascii: "-"), s[7] == UInt8(ascii: "-"), s[10] == UInt8(ascii: "T"),
          s[13] == UInt8(ascii: ":"), s[16] == UInt8(ascii: ":"), s[19] == UInt8(ascii: "."),
          s[29] == UInt8(ascii: "Z")
    else { return nil }
    func digits(_ r: Range<Int>) -> UInt64? { parseDecimalDigits(s[r]) }
    guard let year = digits(0..<4), let month = digits(5..<7), let day = digits(8..<10),
          let hour = digits(11..<13), let minute = digits(14..<16), let second = digits(17..<19),
          let frac = digits(20..<29)
    else { return nil }
    guard year >= 1970, (1...12).contains(month) else { return nil }
    func isLeap(_ y: UInt64) -> Bool { (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }
    func daysIn(_ m: UInt64, _ y: UInt64) -> UInt64 {
        switch m {
        case 2: isLeap(y) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }
    guard day >= 1, day <= daysIn(month, year), hour <= 23, minute <= 59, second <= 59 else { return nil }
    var days: UInt64 = 0
    var y: UInt64 = 1970
    while y < year {
        days += isLeap(y) ? 366 : 365
        y += 1
    }
    var m: UInt64 = 1
    while m < month {
        days += daysIn(m, year)
        m += 1
    }
    days += day - 1
    let secs = ((days * 24 + hour) * 60 + minute) * 60 + second
    let (ns, overflow) = secs.multipliedReportingOverflow(by: 1_000_000_000)
    guard !overflow else { return nil }
    let (total, overflow2) = ns.addingReportingOverflow(frac)
    guard !overflow2, total <= UInt64(Int64.max) else { return nil }
    return Int64(total)
}

private func isLowerHex(_ text: String, count: Int) -> Bool {
    text.utf8.count == count && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}

private func parseDecimalDigits(_ bytes: ArraySlice<UInt8>) -> UInt64? {
    var n: UInt64 = 0
    for b in bytes {
        guard b >= 0x30, b <= 0x39 else { return nil }
        n = n * 10 + UInt64(b - 0x30)
    }
    return n
}

/// A decimal number as the engine writes one: digits only, no sign, no leading zero.
private func parseDecimal(_ text: Substring) -> UInt64? {
    let bytes = Array(text.utf8)
    guard !bytes.isEmpty, bytes.count == 1 || bytes[0] != UInt8(ascii: "0") else { return nil }
    guard bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
    return UInt64(String(decoding: bytes, as: UTF8.self))
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}
