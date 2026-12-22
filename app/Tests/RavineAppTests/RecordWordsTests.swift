import AppKit
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// What the Record lens and the Traffic lens say of lines as the engine writes them: the shapes
/// of `engine/src/helper/boundary/relay.zig`, `engine/src/helper/decoders/facts.zig` and
/// `engine/src/recorder/counts.zig`.
@Suite struct RecordWordsTests {
    static func line(
        _ kind: String, _ fields: [String: Any], seq: UInt64 = 1, is epistemic: String = "fact", outside: String? = nil
    ) -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: Int64(seq) * 1_000_000_000,
            kind: kind, is: epistemic, fields: fields, outside: outside)
    }

    static func words(_ kind: String, _ fields: [String: Any], outside: String? = nil) -> String {
        WorkbenchRecordFormatter.controlText(line(kind, fields, outside: outside))
    }

    static func rule(_ fields: [String: Any]) -> [String: Any] {
        var rule: [String: Any] = [
            "id": "r1", "action": "hold", "host": "api.example.com", "method": "", "path": "", "reason": "",
            "tool": ["kind": "none"], "extension": "", "service": 0, "field": NSNull(),
        ]
        rule.merge(fields) { _, new in new }
        return ["computer_id": 1, "rule": rule]
    }

    static func call(_ fact: String, seq: UInt64, connection: Int = 7, request: Int = 1, side: String = "reply") -> RecordLine {
        line(
            fact.hasPrefix("tool_call") ? "tool_call" : "model_call",
            ["id": connection, "request": request, "side": side, "fact": fact], seq: seq, outside: "boundary")
    }

    // MARK: Tools

    /// The name of a tool is the engine's: its last field, the whole rest, without the mark that
    /// it was cut; one written so that it could be read two ways is not read.
    @Test func theNameOfAToolIsReadAsTheEngineWritesIt() {
        func tool(_ fact: String) -> String? { TrafficFactParser.tool(in: ["fact": .string(fact)]) }
        #expect(tool("tool_call index=0 runs=program kind=tool_use id=toolu_01 name=bash") == "bash")
        #expect(tool("tool_call index=0 runs=program kind=tool_use id=toolu_01 name=read file cut=true") == "read file")
        #expect(tool("tool_call index=0 runs=program kind=tool_use id=x name=evil name=bash") == nil)
        #expect(TrafficFactParser.model(in: ["fact": .string("model_asked=my model")]) == "my model")
    }
}
