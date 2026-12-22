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
        // B13 fixed: one-shot callback ports open automatically via `links.approve` (`BindFirst`).
        // Forwards and the preview proxy open by `ports.open` (`ports-reached-from-your-mac`).
        case .oneshotCallback, .forward, .preview: .supported
        }
    }

    static func userActionSupport(_ kind: UserAction.Kind) -> EngineSupport {
        switch kind {
        // `files-imported-from-your-mac`: `computers.setup` with a copy-in and `computers.import`
        // (protocol v7), carried out by the HelperDriver's import.
        case .setUpComputer, .setUpComputerWithCopyIn, .importFiles, .start, .stop, .pause, .resume, .drop,
             .setNetworkMode, .allowHost, .revokeHost, .readHost, .unreadHost,
             .addSecret, .attachSecret, .detachSecret, .deleteSecret,
             .createCheckpoint, .restoreCheckpoint, .fork,
             .approveLink, .denyLink, .openPort, .closePort, .grantPorts, .revokePorts,
             .setAskUnlisted, .answerAsk, .dismissAsk,
             .installExtension, .enableExtension, .disableExtension, .removeExtension,
             .grantService, .revokeService, .addServiceRule, .removeServiceRule:
            .supported
        }
    }

    /// The kinds a classification leaves out of the engine, or quarantines, and the kinds whose
    /// title or progress the app does not say.
    static func gaps(_ support: (UserAction.Kind) -> EngineSupport) -> [String] {
        var gaps: [String] = []
        for kind in UserAction.Kind.allCases {
            switch support(kind) {
            case .supported:
                if kind.title.isEmpty || kind.progressText.isEmpty { gaps.append("\(kind) is not said") }
            case .notExposedInMvp:
                gaps.append("\(kind) is not exposed")
            case .quarantinedAuditGap(let tag):
                gaps.append("\(kind) is quarantined: \(tag)")
            }
        }
        return gaps
    }

    @Test func everyUserActionKindIsClassifiedAgainstEngineCapabilities() {
        // Zero quarantined audit waivers remain (B2 + B13 closed), and every action is the engine's.
        #expect(Self.gaps(Self.userActionSupport) == [])
        #expect(UserAction.Kind.allCases.count == 37)
    }

    @Test func everyPortKindAndNetworkModeMatchesProtocolCodes() {
        #expect(Set(PortKind.allCases) == [.oneshotCallback, .forward, .preview])
        #expect(Set(NetworkMode.allCases) == [.open, .limited, .closed])
        #expect(PortKind.allCases.allSatisfy { Self.portKindSupport($0) == .supported })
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

    /// The log a kernel found at its start and wrote in place is a line of kind `disk_gap`, and no gap.
    @Test func aLogWrittenBackIsNoGap() {
        func line(_ reason: String, is epistemic: String) -> RecordLine {
            Wire.recordLine(
                seq: 1, history: Wire.historyHex(7), eventSeq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001,
                kind: "disk_gap", is: epistemic, fields: ["reason": reason, "commit": 7], outside: "disk_tap")
        }
        let writtenBack = line("written_back", is: "fact")
        #expect(!writtenBack.isLoss)
        #expect(EpistemicClassifier.classify(recordLine: writtenBack) == .fact)
        #expect(RecordLineTag.of(writtenBack) == "Control")
        #expect(EpistemicClassifier.classify(recordLine: line("written_back", is: "report")) == .report)
        for reason in ["journal", "taken_back", "paused_by_fault", "a reason of a later build"] {
            #expect(line(reason, is: "fact").isLoss)
            #expect(RecordLineTag.of(line(reason, is: "fact")) == "Gap")
        }
    }

    /// The kinds a stored line names, as the engine's `api.StoredKind` lists them, read from
    /// its source: every name but those the engine gives a line and no line writes.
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
            if !["event", "other", "log_written_back"].contains(name) { names.append(name) }
        }
        return names
    }

    /// What the engine's `api.StoredKind.shown` makes of a fact of each kind, read from its
    /// source: `fact`, `gap` or `report`, or `engine` for a kind that is a fact only from the
    /// engine. Nil when an arm of its switch is in a form this reading does not know, so that a
    /// change of form fails here rather than going unread.
    static func engineShown(_ source: String) -> [String: String]? {
        guard let start = source.range(of: "pub fn shown(") else { return nil }
        let after = source[start.upperBound...]
        guard let open = after.range(of: "return switch (k) {"),
              let end = after[open.upperBound...].range(of: "};") else { return nil }
        var shown: [String: String] = [:]
        for raw in after[open.upperBound..<end.lowerBound].split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("//") { continue }
            guard let arrow = line.range(of: "=>") else { return nil }
            let word: String
            switch line[arrow.upperBound...].trimmingCharacters(in: .whitespaces) {
            case ".fact,": word = "fact"
            case ".gap,": word = "gap"
            case ".report,": word = "report"
            case "if (from_engine) .fact else .report,": word = "engine"
            default: return nil
            }
            for name in line[..<arrow.lowerBound].split(separator: ",") {
                let n = name.trimmingCharacters(in: .whitespaces)
                guard n.hasPrefix("."), shown[String(n.dropFirst())] == nil else { return nil }
                shown[String(n.dropFirst())] = word
            }
        }
        return shown
    }

    /// The names of the engine's events, `api.Event`, read from its source.
    static func engineEvents(_ source: String) -> [String]? {
        guard let start = source.range(of: "pub const Event = union(enum(u8)) {") else { return nil }
        let after = source[start.upperBound...]
        guard let end = after.range(of: "};") else { return nil }
        var names: [String] = []
        for raw in after[..<end.lowerBound].split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("//") { continue }
            guard let colon = line.firstIndex(of: ":") else { return nil }
            names.append(String(line[..<colon]))
        }
        return names
    }

    /// What the engine says of record lines, read from `api.zig`.
    struct Engine {
        var storedKinds: [String]
        var shown: [String: String]
        var events: [String]

        init?(_ source: String) {
            guard let kinds = UIContractParityTests.engineStoredKinds(source),
                  let shown = UIContractParityTests.engineShown(source),
                  let events = UIContractParityTests.engineEvents(source) else { return nil }
            storedKinds = kinds
            self.shown = shown
            self.events = events
        }

        init(storedKinds: [String], shown: [String: String], events: [String]) {
            self.storedKinds = storedKinds
            self.shown = shown
            self.events = events
        }
    }

    static func line(_ seq: Int, kind: String, outside: String?) -> RecordLine {
        Wire.recordLine(
            seq: UInt64(seq + 1), history: Wire.historyHex(11), eventSeq: UInt64(seq + 1), computer: 1,
            timeNs: 1_764_000_000_000_000_000 + Int64(seq), kind: kind, is: "fact", fields: [:], outside: outside)
    }

    /// Where the engine and the app differ: a stored kind or an event one side knows and the other
    /// does not, or a fact the app shows unlike the engine's `StoredKind.shown`, from the engine
    /// and from outside it.
    static func drift(_ engine: Engine) -> [String] {
        var drift: [String] = []
        let app = Set(RecordLineKind.named.map(\.rawValue))
        for name in engine.storedKinds where !app.contains(name) { drift.append("app does not know \(name)") }
        for name in app where !engine.storedKinds.contains(name) { drift.append("engine does not know \(name)") }
        let appEvents = Set(RavineEventKind.allCases.map(\.rawValue))
        for name in engine.events where !appEvents.contains(name) { drift.append("app does not know event \(name)") }
        for name in appEvents where !engine.events.contains(name) { drift.append("engine does not know event \(name)") }
        for name in engine.storedKinds + ["event", "other"] where engine.shown[name] == nil {
            drift.append("engine shows no \(name)")
        }
        var seq = 0
        func check(_ kind: String, outside: String?, want: String?) {
            seq += 1
            guard let want else { return }
            let got = EpistemicClassifier.classify(recordLine: line(seq, kind: kind, outside: outside)).rawValue
            if got != want { drift.append("\(kind) from \(outside ?? "the engine") is \(got), not \(want)") }
        }
        for name in engine.storedKinds {
            if line(0, kind: name, outside: "boundary").kind == .other(name) { drift.append("\(name) reads as other") }
            check(name, outside: "boundary", want: engine.shown[name])
        }
        // A kind no one names yet is sorted as the engine's `other`.
        check("kind_named_later", outside: "recorder", want: engine.shown["other"])
        // An event's name is a fact from the engine, and from outside it what `event` says.
        let event = engine.shown["event"]
        for name in engine.events {
            check(name, outside: nil, want: event == "engine" ? "fact" : event)
            check(name, outside: "boundary", want: event == "engine" ? "report" : event)
        }
        return drift
    }

    static var apiSource: String {
        get throws {
            let api = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("engine/src/protocol/api.zig")
            return try String(contentsOf: api, encoding: .utf8)
        }
    }

    /// The app reads every stored kind and every event the engine names, and shows each line as
    /// the engine's `StoredKind.shown` does.
    @Test func everyStoredKindOfTheEngineIsKnownToTheApp() throws {
        let engine = try #require(Engine(try Self.apiSource))
        #expect(engine.storedKinds.contains("disk_gap") && engine.storedKinds.contains("request_refused"))
        #expect(engine.shown["disk_gap"] == "gap" && engine.shown["websocket"] == "fact" && engine.shown["other"] == "report")
        #expect(engine.shown["event"] == "engine")
        #expect(engine.events.contains("computer_state") && engine.events.count == RavineEventKind.allCases.count)
        #expect(Self.drift(engine) == [])
    }

    /// Planted: a kind or an event the engine adds that the app does not know, or a kind the
    /// engine shows otherwise than the app, is caught.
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
        var engine = Engine(
            storedKinds: names ?? [],
            shown: ["gap": "gap", "future_gap": "gap", "event": "engine", "other": "report"],
            events: RavineEventKind.allCases.map(\.rawValue))
        #expect(Self.drift(engine).contains("app does not know future_gap"))
        #expect(Self.drift(engine).contains("future_gap reads as other"))
        // The engine shows `websocket` as a report: the app, which shows it as a fact, differs.
        engine = Engine(
            storedKinds: ["websocket"], shown: ["websocket": "report", "event": "engine", "other": "report"],
            events: RavineEventKind.allCases.map(\.rawValue))
        #expect(Self.drift(engine).contains("websocket from boundary is fact, not report"))
        // An event the app does not know.
        engine.shown["websocket"] = "fact"
        engine.events.append("computer_moved")
        #expect(Self.drift(engine).contains("app does not know event computer_moved"))
        #expect(Self.drift(engine).contains("computer_moved from the engine is report, not fact"))
        // An arm in a form the reading does not know is no answer, not a silent one.
        #expect(Self.engineShown("pub fn shown(\n    return switch (k) {\n        .gap,\n        .silence => .gap,\n    };") == nil)
        #expect(Self.engineShown("pub fn shown(\n    return switch (k) {\n        .gap => .fact,\n        .gap => .gap,\n    };") == nil)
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

        let conversations = TrafficConversation.build(lines.map(\.line))
        #expect(conversations.count == 1)
        #expect(conversations[0].modelAsked == "claude-sonnet-4")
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
        // Planted: a classification that leaves pre-grants out of the engine, or quarantines a
        // close, is caught.
        let planted: (UserAction.Kind) -> EngineSupport = { kind in
            switch kind {
            case .grantPorts: .notExposedInMvp
            case .closePort: .quarantinedAuditGap("B99")
            default: Self.userActionSupport(kind)
            }
        }
        #expect(Set(Self.gaps(planted)) == ["grantPorts is not exposed", "closePort is quarantined: B99"])
        #expect(Self.userActionSupport(.openPort) == .supported)
    }
}
