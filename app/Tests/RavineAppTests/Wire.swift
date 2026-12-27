import Foundation
@testable import RavineClient

@testable import RavineAppCore

/// Builds the values the engine hands out from their JSON, as `libravine_client` does: the rows of
/// `RavineClient` have no initializer of their own.
enum Wire {
    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    static func decode<T: Decodable>(_ type: T.Type, _ object: Any) -> T {
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return try decoder().decode(T.self, from: data)
        } catch {
            preconditionFailure("Wire: \(T.self) does not decode: \(error)")
        }
    }

    static func null(_ v: UInt64?) -> Any { v.map { $0 as Any } ?? NSNull() }

    static func historyHex(_ generation: UInt64) -> String {
        HistoryId.hex(hi: 0x5110_0000_0000_0000, lo: generation)
    }

    /// A line of the record for an engine event, as `engine/src/recorder/recorder.zig` writes it.
    static func recordLine(
        seq: UInt64, history: String, eventSeq: UInt64, computer: UInt64?, timeNs: Int64,
        kind: String, is isText: String = "fact", fields: [String: Any], outside: String? = nil, inside: String? = nil
    ) -> RecordLine {
        var object: [String: Any] = fields
        object["v"] = inside == nil ? 1 : 2
        object["seq"] = seq
        object["prev"] = String(repeating: "0", count: 64)
        object["time"] = rfc3339(timeNs)
        object["computer"] = computer.map { "c\($0)" } ?? "engine"
        object["source"] = outside.map { ["outside": $0] as [String: Any] }
            ?? inside.map { ["inside": $0] as [String: Any] }
            ?? ["engine_event": eventSeq, "history": history] as [String: Any]
        object["is"] = isText
        object["kind"] = kind
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return try RecordLine.decode(line: String(decoding: data, as: UTF8.self))
        } catch {
            preconditionFailure("Wire: record line does not decode: \(error)")
        }
    }

    static func rfc3339(_ ns: Int64) -> String {
        var seconds = time_t(ns / 1_000_000_000)
        var frac = ns % 1_000_000_000
        if frac < 0 {
            seconds -= 1
            frac += 1_000_000_000
        }
        var tm = tm()
        gmtime_r(&seconds, &tm)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%09lldZ",
            tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
            tm.tm_hour, tm.tm_min, tm.tm_sec, frac)
    }
}

extension UnreadableRecordLine {
    /// A line that is none, shown as the library shows one it reads.
    init(
        seq: UInt64?, after: UInt64?, ordinal: Int = 0, raw: String, byteCount: Int? = nil, reason: String, bytes: Data? = nil
    ) {
        guard case .unreadable(let read)? = RecordLine.decodeEntries(bytes ?? Data(raw.utf8)).first else {
            preconditionFailure("Wire: a line, or none at all: \(raw)")
        }
        self.init(
            seq: seq, after: after, ordinal: seq == nil ? ordinal : 0, raw: raw, byteCount: max(byteCount ?? 0, raw.utf8.count),
            reason: reason, shownText: read.shownText, spokenText: read.spokenText, version: nil)
    }
}
