import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// Parametric Swift UI-to-engine contract parity tests (`feature-contracts-and-scenarios`).
//
// Ensures no Swift UI action, port kind, network mode, or epistemic record line kind drifts from
// the real engine + helper stack. Audited MVP gaps (`research/2026-12-08-mvp-contract-audit/README.md`)
// are explicitly quarantined with self-expiring assertions so fixing a bug forces removing the waiver.

@Suite struct UIContractParityTests {
    enum EngineSupport: Equatable {
        case supported
        case notExposedInMvp
        case quarantinedAuditGap(String)
    }

    static func portKindSupport(_ kind: PortKind) -> EngineSupport {
        switch kind {
        // B13 fixed: one-shot callback ports open automatically via `links.approve` (`BindFirst`);
        // persistent port forwarding waits for `ports-reached-from-your-mac` (`after-mvp`).
        case .oneshotCallback: .supported
        case .forward: .notExposedInMvp
        }
    }

    static func userActionSupport(_ kind: UserAction.Kind) -> EngineSupport {
        switch kind {
        case .setUpComputer, .start, .stop, .pause, .resume, .drop,
             .setNetworkMode, .allowHost, .revokeHost, .readHost, .unreadHost,
             .addSecret, .attachSecret, .detachSecret, .deleteSecret,
             .createCheckpoint, .restoreCheckpoint, .fork,
             .approveLink, .denyLink, .closePort:
            .supported
        // B13 fixed: manual `ports.open` is refused with `not_supported_in_mvp` and removed from UI;
        // sign-in callbacks open atomically via `approveLink`.
        case .openPort:
            .notExposedInMvp
        }
    }

    @Test func everyUserActionKindIsClassifiedAgainstEngineCapabilities() {
        var quarantined: Set<UserAction.Kind> = []
        for kind in UserAction.Kind.allCases {
            switch Self.userActionSupport(kind) {
            case .supported, .notExposedInMvp:
                #expect(!kind.title.isEmpty)
                #expect(!kind.progressText.isEmpty)
            case .quarantinedAuditGap(let tag):
                #expect(!tag.isEmpty)
                quarantined.insert(kind)
            }
        }
        // Zero quarantined audit waivers remain (B2 + B13 closed).
        #expect(quarantined.isEmpty)
        #expect(UserAction.Kind.allCases.count == 22)
    }

    @Test func everyPortKindAndNetworkModeMatchesProtocolCodes() {
        #expect(Set(PortKind.allCases) == [.oneshotCallback, .forward])
        #expect(Set(NetworkMode.allCases) == [.open, .limited, .closed])
        #expect(Self.portKindSupport(.oneshotCallback) == .supported)
        #expect(Self.portKindSupport(.forward) == .notExposedInMvp)
    }

    @Test func epistemicClassifierMarksGapDiskGapAndSilenceAsGaps() {
        let h = Wire.historyHex(7)
        let diskGap = Wire.recordLine(
            seq: 1, history: h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001,
            kind: "disk_gap", is: "fact", fields: ["reason": "ring_full"], outside: "disk")
        let silence = Wire.recordLine(
            seq: 2, history: h, eventSeq: 2, computer: 1, timeNs: 1_764_000_000_000_000_002,
            kind: "silence", is: "fact", fields: ["detail": "no_probe"], outside: "matcher")
        let realGap = Wire.recordLine(
            seq: 3, history: h, eventSeq: 3, computer: 1, timeNs: 1_764_000_000_000_000_003,
            kind: "gap", is: "fact", fields: ["dropped": 4], outside: "record")
        let reportDiskGap = Wire.recordLine(
            seq: 4, history: h, eventSeq: 4, computer: 1, timeNs: 1_764_000_000_000_000_004,
            kind: "disk_gap", is: "report", fields: ["reason": "spoofed"], outside: "probe")

        // All three outside gap kinds classify as `.gap` (B9 fixed); reports stay `.report`.
        #expect(EpistemicClassifier.classify(recordLine: realGap) == .gap)
        #expect(EpistemicClassifier.classify(recordLine: diskGap) == .gap)
        #expect(EpistemicClassifier.classify(recordLine: silence) == .gap)
        #expect(EpistemicClassifier.classify(recordLine: reportDiskGap) == .report)
    }

    /// The kinds a stored line names, as the engine's `api.StoredKind` lists them, read from
    /// its source: every name but `event` and `other`.
    static func engineStoredKinds(_ source: String) -> [String]? {
        guard let start = source.range(of: "pub const StoredKind = enum {") else { return nil }
        let body = source[start.upperBound...]
        guard let end = body.range(of: "pub fn ") else { return nil }
        var names: [String] = []
        for raw in body[..<end.lowerBound].split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasSuffix(","), !line.hasPrefix("//") else { continue }
            let name = String(line.dropLast())
            guard name.allSatisfy({ $0.isLetter || $0 == "_" }) else { continue }
            if name != "event" && name != "other" { names.append(name) }
        }
        return names
    }

    /// Where the engine's names and the app's differ: a name one side knows and the other keeps
    /// as `other`, or a name the app sorts unlike the engine.
    static func storedKindDrift(engine names: [String]) -> [String] {
        var drift: [String] = []
        let app = Set(RecordLineKind.named.map(\.rawValue))
        for name in names where !app.contains(name) { drift.append("app does not know \(name)") }
        for name in app where !names.contains(name) { drift.append("engine does not know \(name)") }
        let h = Wire.historyHex(11)
        for (i, name) in names.enumerated() {
            let line = Wire.recordLine(
                seq: UInt64(i + 1), history: h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_000 + Int64(i),
                kind: name, is: "fact", fields: [:], outside: "boundary")
            let want: EpistemicKind = ["gap", "disk_gap", "silence"].contains(name) ? .gap : name == "report" ? .report : .fact
            if line.kind == .other(name) { drift.append("\(name) reads as other") }
            if EpistemicClassifier.classify(recordLine: line) != want { drift.append("\(name) is not shown as \(want)") }
        }
        return drift
    }

    /// The app reads every stored kind the engine names, and sorts it as the engine does.
    @Test func everyStoredKindOfTheEngineIsKnownToTheApp() throws {
        let api = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/src/protocol/api.zig")
        let names = try #require(Self.engineStoredKinds(String(contentsOf: api, encoding: .utf8)))
        #expect(names.contains("disk_gap") && names.contains("silence") && names.contains("model_call"))
        #expect(Self.storedKindDrift(engine: names) == [])
    }

    /// Planted: a kind the engine adds that the app does not know is caught.
    @Test func plantedStoredKindTheAppDoesNotKnowIsCaught() {
        let planted = """
        pub const StoredKind = enum {
            gap,
            future_gap,
            event,
            other,
            pub fn of
        """
        let names = Self.engineStoredKinds(planted)
        #expect(names == ["gap", "future_gap"])
        #expect(Self.storedKindDrift(engine: names ?? []).contains("app does not know future_gap"))
        #expect(Self.storedKindDrift(engine: names ?? []).contains("future_gap reads as other"))
    }

    /// Fail-safe: a kind the app does not know is never classified as a fact.
    @Test func anUnknownKindNeverClassifiesAsAFact() {
        let h = Wire.historyHex(12)
        let line = Wire.recordLine(
            seq: 1, history: h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001,
            kind: "future_gap", is: "fact", fields: ["reason": "new"], outside: "recorder")
        #expect(line.kind == .other("future_gap"))
        #expect(EpistemicClassifier.classify(recordLine: line) != .fact)
        #expect(EpistemicClassifier.classify(recordLine: line) == .report)
    }

    @Test func trafficLensParsesRealBoundaryOneFactPerLineModelAndToolCalls() {
        let h = Wire.historyHex(9)
        let lines: [PresentedRecordLine] = [
            Wire.recordLine(
                seq: 1, history: h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001,
                kind: "model_call", is: "fact",
                fields: ["request": 1, "side": "request", "host": "api.anthropic.com", "fact": "model_asked=\"claude-sonnet-4\""],
                outside: "boundary"),
            Wire.recordLine(
                seq: 2, history: h, eventSeq: 2, computer: 1, timeNs: 1_764_000_000_000_000_002,
                kind: "model_call", is: "fact",
                fields: ["request": 1, "side": "reply", "fact": "tokens.input=1500"],
                outside: "boundary"),
            Wire.recordLine(
                seq: 3, history: h, eventSeq: 3, computer: 1, timeNs: 1_764_000_000_000_000_003,
                kind: "model_call", is: "fact",
                fields: ["request": 1, "side": "reply", "fact": "tokens.output=320"],
                outside: "boundary"),
            Wire.recordLine(
                seq: 4, history: h, eventSeq: 4, computer: 1, timeNs: 1_764_000_000_000_000_004,
                kind: "tool_call", is: "fact",
                fields: ["request": 1, "side": "reply", "fact": "tool_call index=0 runs=client kind=\"function\" id=\"c1\" name=\"bash\""],
                outside: "boundary"),
        ].map(PresentedRecordLine.init)

        let conversations = TrafficConversation.build(lines)
        #expect(conversations.count == 1)
        #expect(conversations[0].model == "claude-sonnet-4")
        #expect(conversations[0].provider == "api.anthropic.com")
        #expect(conversations[0].requests.count == 1)
        #expect(conversations[0].requests[0].tokensIn == 1500)
        #expect(conversations[0].requests[0].tokensOut == 320)
        #expect(conversations[0].requests[0].toolLines.count == 1)
        #expect(TrafficFactParser.tool(in: lines[3].line.fields) == "bash")
    }

    @Test func networkLensDoesNotDoubleCountMitmEndedAndClosedLines() {
        let h = Wire.historyHex(10)
        let lines = [
            Wire.recordLine(
                seq: 1, history: h, eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001,
                kind: "host_reached", is: "fact",
                fields: ["id": 7, "host": "api.anthropic.com", "way": "ended"],
                outside: "boundary"),
            Wire.recordLine(
                seq: 2, history: h, eventSeq: 2, computer: 1, timeNs: 1_764_000_000_000_000_002,
                kind: "host_reached", is: "fact",
                fields: ["id": 7, "host": "api.anthropic.com", "way": "closed", "bytes_out": 400, "bytes_in": 900],
                outside: "boundary"),
            // A connection opened before the span that only closes inside it still counts once.
            Wire.recordLine(
                seq: 3, history: h, eventSeq: 3, computer: 1, timeNs: 1_764_000_000_000_000_003,
                kind: "host_reached", is: "fact",
                fields: ["id": 4, "host": "api.anthropic.com", "way": "closed", "bytes_out": 100, "bytes_in": 200],
                outside: "boundary"),
        ]
        let entries = NetworkHostTally.of(lines)
        #expect(entries.count == 1)
        #expect(entries[0].reaches == 2)
        #expect(entries[0].bytesOut == 500)
        #expect(entries[0].bytesIn == 1100)
    }

    @Test func plantedFaultDetectsUnclassifiedActionMismatch() {
        // Planted fault check: claiming `.openPort` is `.supported` while quarantined must fail.
        #expect(Self.userActionSupport(.openPort) != .supported)
        #expect(Self.userActionSupport(.start) == .supported)
    }
}
