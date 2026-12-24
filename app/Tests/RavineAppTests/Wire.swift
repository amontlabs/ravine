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

    static func event(_ kind: RavineEventKind, _ data: [String: Any]) -> RavineEvent {
        decode(RavineEvent.self, ["kind": kind.rawValue, "data": data])
    }

    static func record(_ seq: UInt64, ends: Bool, _ kind: RavineEventKind, _ data: [String: Any]) -> EventRecord {
        decode(EventRecord.self, ["seq": seq, "ends_input": ends, "event": ["kind": kind.rawValue, "data": data]])
    }

    static func null(_ v: UInt64?) -> Any { v.map { $0 as Any } ?? NSNull() }

    /// The JSON a projection is written in, as `ravine_engine_snapshot` writes it.
    static func json(_ p: FakeState) -> [String: Any] {
        [
            "v": 7, "history": p.history, "seq": p.seq,
            "computers": p.computers.map { c in
                [
                    "id": c.id, "name": c.name, "state": c.state.rawValue,
                    "network_mode": c.networkMode.rawValue, "last_checkpoint": null(c.lastCheckpoint),
                    "parent_computer": null(c.parentComputer), "parent_checkpoint": null(c.parentCheckpoint), "op": null(c.op),
                    "hosts": c.hosts, "read_hosts": c.readHosts,
                    "ask_unlisted": c.askUnlisted, "ask_revision": c.askRevision,
                    "services": c.services.map { ["port": $0.port, "name": $0.name, "grant": $0.grant] as [String: Any] },
                    "pause_cause": c.pauseCause.map { $0.rawValue as Any } ?? NSNull(),
                ] as [String: Any]
            },
            "secrets": p.secrets.map { ["id": $0.id, "name": $0.name, "hosts": $0.hosts] as [String: Any] },
            "attachments": p.attachments.map { ["secret": $0.secret, "computer": $0.computer, "env_var": $0.envVar] as [String: Any] },
            "links": p.links.map { l in
                [
                    "id": l.id, "computer": l.computer, "url": l.url,
                    "callback_port": l.callbackPort.map { $0 as Any } ?? NSNull(),
                    "requested_awake_ns": l.requestedAwakeNs,
                ] as [String: Any]
            },
            "ports": p.ports.map { o in
                [
                    "id": o.id, "computer": o.computer, "guest_port": o.guestPort, "host_port": o.hostPort,
                    "kind": o.kind.rawValue, "state": o.state.rawValue, "granted_by": o.grantedBy.rawValue,
                ] as [String: Any]
            },
            "listeners": p.listeners.map {
                ["computer": $0.computer, "port": $0.port, "loopback_only": $0.loopbackOnly, "passed": $0.passed] as [String: Any]
            },
            "port_grants": p.portGrants.map { ["computer": $0.computer, "first": $0.first, "last": $0.last] as [String: Any] },
            "operations": p.operations.map { o in
                ["id": o.id, "computer": null(o.computer), "kind": o.kind.rawValue] as [String: Any]
            },
            "rules": p.rules.map(rule),
            "ask_lines": p.askLines.map(askLine),
            "extensions": p.extensions.map { ["computer": $0.computer, "id": $0.id, "digest": $0.digest, "enabled": $0.enabled] as [String: Any] },
        ]
    }

    /// A rule as the engine writes its row: the computer, then the rule.
    static func rule(_ r: FakeState.Rule) -> [String: Any] {
        [
            "computer": r.computer,
            "rule": ["id": r.id, "action": r.action.rawValue, "host": r.host, "method": r.method, "path": r.path, "reason": "",
                     "tool": toolMatch(r.tool), "extension": "", "service": r.service,
                     "field": r.field.map { fieldMatch($0) } ?? NSNull()] as [String: Any],
        ]
    }

    /// A field of a service rule as the engine writes it.
    static func fieldMatch(_ f: FieldMatch) -> [String: Any] {
        ["key": f.key, "op": f.op.rawValue, "values": f.values]
    }

    /// A rule's tools as the engine writes them: `{"kind":"equals","data":"web_fetch_20250910"}`.
    static func toolMatch(_ m: ToolMatch) -> [String: Any] {
        switch m {
        case .none: ["kind": "none"]
        case .any: ["kind": "any"]
        case .equals(let k): ["kind": "equals", "data": k]
        case .versionedPrefix(let k): ["kind": "versioned_prefix", "data": k]
        }
    }

    static func askLine(_ l: FakeState.AskLine) -> [String: Any] {
        [
            "computer": l.computer, "fingerprint": l.fingerprint, "line": l.line, "host": l.host, "port": l.port,
            "method": l.method, "path": l.path, "body_sha256": NSNull(), "rule_version": 1, "status": l.status.rawValue,
            "answer": l.answer.map { $0.rawValue as Any } ?? NSNull(), "copies": l.copies, "revision": l.revision,
            "rule": l.rule, "tool": l.tool, "service": l.service,
        ]
    }

    static func projection(_ p: FakeState) -> RavineProjection {
        decode(RavineProjection.self, json(p))
    }

    static func historyHex(_ generation: UInt64) -> String {
        HistoryId.hex(hi: 0x5110_0000_0000_0000, lo: generation)
    }

    static func historyId(_ hex: String) -> HistoryId {
        guard let id = HistoryId(hex: hex) else { preconditionFailure("not a history: \(hex)") }
        return id
    }

    /// A fixture of `RavineClientTests`: answers of a real `ravine-engine`.
    static func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RavineClientTests/Fixtures").appendingPathComponent(name)
        return try Data(contentsOf: url)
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
