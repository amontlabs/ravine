import Foundation
import RavineClient
import Testing

@testable import RavineAppCore

// `never-shown-as-a-fact`: a report or an opinion is never shown as a fact.
// `kinds-look-different`: facts, reports, opinions and gaps look different on screen.

@Suite struct EpistemicTests {
    static let h = Wire.historyHex(3)

    static func line(_ seq: UInt64, kind: String, is isText: String, outside: String? = "probe") -> RecordLine {
        Wire.recordLine(
            seq: seq, history: h, eventSeq: seq, computer: 1, timeNs: 1_764_000_000_000_000_000 + Int64(seq),
            kind: kind, is: isText, fields: ["text": "line \(seq)"], outside: outside)
    }

    /// Every kind looks unlike every other, on every attribute a person can see or hear.
    @Test func noTwoKindsLookAlike() {
        let specs = EpistemicKind.allCases.map(EpistemicVisualSpec.of)
        for (i, a) in specs.enumerated() {
            #expect(a.kind == EpistemicKind.allCases[i])
            for b in specs[(i + 1)...] {
                #expect(a.railStyle != b.railStyle, "\(a.kind) and \(b.kind) share a rail")
                #expect(a.badgeText != b.badgeText, "\(a.kind) and \(b.kind) share a badge")
                #expect(a.accessibilityPrefix != b.accessibilityPrefix, "\(a.kind) and \(b.kind) read the same")
            }
        }
        #expect(Set(specs.map(\.railStyle)).count == RailStyle.allCases.count)
    }

    /// Only a fact reads as one: no badge, a solid rail. Everything else is marked.
    @Test func onlyAFactIsShownAsAFact() {
        for kind in EpistemicKind.allCases {
            let spec = EpistemicVisualSpec.of(kind)
            #expect(spec.isVerifiedFact == (kind == .fact))
            #expect((spec.badgeText == nil) == (kind == .fact))
            #expect((spec.railStyle == .solid) == (kind == .fact))
            #expect(spec.usesItalicText == (kind == .report))
            #expect(spec.accessibilityText("x").hasPrefix(spec.accessibilityPrefix))
        }
        #expect(EpistemicVisualSpec.of(.report).badgeText == "UNVERIFIED REPORT")
        #expect(EpistemicVisualSpec.of(.opinion).badgeText == "OPINION")
        #expect(EpistemicVisualSpec.of(.gap).badgeText == "RECORD GAP")
    }

    /// A line is a fact only when the recorder says it is one and it names a kind Ravine's own
    /// sources write that is neither a gap nor a report. A report stays a report whatever kind
    /// it names, `gap` too, and a kind this build does not know is never a fact.
    @Test func recordLinesAreClassifiedByWhatTheRecorderSays() {
        let kinds = [
            "model_call", "tool_call", "file_change", "host_reached", "control", "gap", "disk_gap", "silence",
            "report", "agent_summary", "something_new", "future_gap", "mark", "lookup",
        ]
        var seq: UInt64 = 1
        for kind in kinds {
            for isText in ["fact", "report"] {
                let line = Self.line(seq, kind: kind, is: isText)
                seq += 1
                let got = EpistemicClassifier.classify(recordLine: line)
                let presented = PresentedRecordLine(line)
                #expect(presented.kind == got)
                if isText == "report" || ["report", "agent_summary", "something_new", "future_gap"].contains(kind) {
                    #expect(got == .report, "\(kind) is \(isText) shown as \(got)")
                    #expect(!presented.visual.isVerifiedFact)
                } else if ["gap", "disk_gap", "silence"].contains(kind) {
                    #expect(got == .gap)
                } else {
                    #expect(got == .fact)
                }
            }
        }
        // An engine event the recorder wrote is a fact.
        let event = Wire.recordLine(
            seq: 99, history: Self.h, eventSeq: 4, computer: 1, timeNs: 1_764_000_000_000_000_000,
            kind: "computer_state", fields: ["computer_id": 1, "state": "running"])
        #expect(EpistemicClassifier.classify(recordLine: event) == .fact)
    }

    /// A kind written after this build, a gap's name among them, is never shown as a fact,
    /// whoever wrote it (`never-shown-as-a-fact`).
    @Test func aKindThisBuildDoesNotKnowIsNeverAFact() {
        for (i, outside) in ["recorder", "disk_tap", "boundary"].enumerated() {
            let line = Self.line(UInt64(200 + i), kind: "future_gap", is: "fact", outside: outside)
            #expect(line.kind == .other("future_gap"))
            #expect(EpistemicClassifier.classify(recordLine: line) == .report)
            #expect(!PresentedRecordLine(line).visual.isVerifiedFact)
        }
        // An engine event's name from outside the engine is not the engine's.
        let forged = Self.line(210, kind: "computer_state", is: "fact", outside: "boundary")
        #expect(forged.kind == .other("computer_state"))
        #expect(EpistemicClassifier.classify(recordLine: forged) == .report)
    }

    /// The reference of `classify`, written out name by name.
    static func expected(kind: String, is isText: String) -> EpistemicKind {
        if isText == "report" { return .report }
        if ["gap", "disk_gap", "silence"].contains(kind) { return .gap }
        let facts = [
            "model_call", "tool_call", "file_change", "host_reached", "control",
            "mark", "caller", "keychain_store", "first_seen_host", "lookup", "handshake_failed",
        ] + boundaryKinds
        return facts.contains(kind) ? .fact : .report
    }

    /// The kinds the boundary's relay writes of a request or a reply, the first version's
    /// `network`, and the kinds its channel to a service of your Mac writes.
    static let boundaryKinds = [
        "request_refused", "foreign_credential", "secret_swapped", "placeholder_seen", "request", "reply_refused",
        "request_body_not_read", "reply_cut", "secret_removed", "reply", "reply_rewritten", "websocket",
        "held", "hold_ended", "yes_spent", "yes_not_kept", "host_reconnected", "host_not_reached", "network",
        "request_cut", "service", "service_call", "header_set", "header_removed", "service_reconnected",
    ]

    /// What the boundary writes of a request or a reply is a fact, never demoted to a report, and
    /// so is the first version's `network`; a program inside that names one is still a report.
    @Test func everyBoundaryKindIsAFact() {
        for (i, kind) in Self.boundaryKinds.enumerated() {
            let fact = Self.line(UInt64(300 + i), kind: kind, is: "fact", outside: "boundary")
            #expect(fact.kind != .other(kind), "\(kind) reads as other")
            #expect(fact.kind.rawValue == kind)
            #expect(EpistemicClassifier.classify(recordLine: fact) == .fact, "\(kind)")
            #expect(RecordLineTag.of(fact) == kind)
            let report = Self.line(UInt64(400 + i), kind: kind, is: "report")
            #expect(EpistemicClassifier.classify(recordLine: report) == .report, "\(kind)")
        }
        #expect(Set(RecordLineKind.boundary.map(\.rawValue)) == Set(Self.boundaryKinds))
    }

    /// The frozen record of the first version: its boundary's `network` line is a fact.
    @Test func theFirstVersionsNetworkLineIsAFact() throws {
        let v1 = #"{"v":1,"seq":2,"prev":"84b22e001ce7dce3a35566b05634a97aa2ffaafe02529fe76ab21a8ebe3db9ef","time":"2025-11-28T00:00:01.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"network","host":"pypi.org"}"#
        let line = try #require(try RecordLine.decodeLines(Data(v1.utf8)).first)
        #expect(line.kind == .network)
        #expect(EpistemicClassifier.classify(recordLine: line) == .fact)
    }

    static func checkAgainstReference(_ classify: (RecordLine) -> EpistemicKind, seed: UInt64) -> [String] {
        var rng = SplitMix64(seed: seed)
        let pool = [
            "model_call", "tool_call", "file_change", "host_reached", "control", "gap", "disk_gap", "silence",
            "report", "mark", "caller", "keychain_store", "first_seen_host", "lookup", "handshake_failed",
            "agent_summary", "process", "connection", "first-seen-host", "Gap", "gap_", "",
            "request-refused", "replies", "future_gap",
        ] + boundaryKinds
        let letters = Array("abcdeglmnoprst_")
        var wrong: [String] = []
        for n in 0..<2000 {
            let kind = rng.next() % 2 == 0
                ? pool[Int(rng.next() % UInt64(pool.count))]
                : String((0..<Int(rng.next() % 12)).map { _ in letters[Int(rng.next() % UInt64(letters.count))] })
            let isText = rng.next() % 2 == 0 ? "fact" : "report"
            let line = Self.line(UInt64(1000 + n), kind: kind, is: isText, outside: isText == "report" ? "probe" : "boundary")
            let want = expected(kind: kind, is: isText)
            if classify(line) != want { wrong.append("\(kind) \(isText)") }
        }
        return wrong
    }

    /// Random kinds, known or not, against the reference: the classifier agrees on every one.
    @Test func everyKindIsClassifiedAsTheReferenceSays() {
        #expect(Self.checkAgainstReference(EpistemicClassifier.classify(recordLine:), seed: 0x5EED).isEmpty)
    }

    /// Planted: a classifier that lets a kind it does not know through as a fact is caught.
    @Test func plantedFactForAnUnknownKindIsCaught() {
        let planted: (RecordLine) -> EpistemicKind = { line in
            if line.is == .fact, case .other = line.kind { return .fact }
            return EpistemicClassifier.classify(recordLine: line)
        }
        #expect(!Self.checkAgainstReference(planted, seed: 0x5EED).isEmpty)
    }

    /// A receipt shows what Ravine saw: facts, and gaps where it saw nothing, and nothing beside
    /// them (`agent-summary-beside-receipt` was dropped).
    @Test func aReceiptShowsOnlyWhatRavineSaw() {
        let detail = Wire.decode(ReceiptDetail.self, [
            "summary": ["id": 1, "computer": 1, "from": 3, "to": 4, "started_ns": 1, "ended_ns": 2, "title": "Fix login"] as [String: Any],
            "facts": [
                ["kind": "model_call", "text": "anthropic: 12 calls"],
                ["kind": "file_change", "text": "wrote src/login.ts"],
                ["kind": "gap", "text": "no line from 10:01 to 10:02"],
            ],
            "omitted_facts": 3,
        ] as [String: Any])
        let presentation = ReceiptPresentation(detail: detail)
        #expect(presentation.verifiedFacts.map(\.kind) == [.fact, .fact, .gap])
        #expect(presentation.verifiedFacts.allSatisfy { $0.kind != .report && $0.kind != .opinion })
        #expect(presentation.verifiedFacts.last?.visual.badgeText == "RECORD GAP")
        // The facts the engine left out are counted, never shown as a fact or a gap.
        #expect(presentation.omittedFacts == 3)
        #expect(Mirror(reflecting: presentation).children.map(\.label) == ["summary", "verifiedFacts", "omittedFacts"])
    }

    /// The strip counts facts and gaps apart, and says when the engine left facts out: never a
    /// count that reads as all of them, and never a fact left out shown as a gap.
    @Test func aReceiptsFactsAreCountedWithThoseLeftOut() {
        func facts(_ kinds: [String], omitted: Int) -> WorkspaceReceiptFacts {
            let detail = Wire.decode(ReceiptDetail.self, [
                "summary": ["id": 1, "computer": 1, "from": 3, "to": 4, "started_ns": 1, "ended_ns": 2, "title": "t"] as [String: Any],
                "facts": kinds.map { ["kind": $0, "text": "t"] },
                "omitted_facts": omitted,
            ] as [String: Any])
            return WorkspaceReceiptFacts(ReceiptPresentation(detail: detail))
        }
        let none = facts([], omitted: 0)
        #expect(none.items.isEmpty && none.leftOut == nil && none.gapCount == 0)
        #expect(none.countText == "0 facts")
        let one = facts(["model_call"], omitted: 0)
        #expect(one.leftOut == nil && one.countText == "1 fact")
        let mixed = facts(["model_call", "gap", "file_change", "gap"], omitted: 0)
        #expect(mixed.gapCount == 2 && mixed.countText == "2 facts · 2 gaps")
        // Facts left out: counted apart, the count marked as a floor, the gaps those sent.
        let cut = facts(["model_call", "gap"], omitted: 5)
        #expect(cut.leftOut == 5 && cut.gapCount == 1)
        #expect(cut.countText == "1+ facts · 1 gap")
        let onlyLeftOut = facts([], omitted: 1)
        #expect(onlyLeftOut.items.isEmpty && onlyLeftOut.leftOut == 1)
        #expect(onlyLeftOut.countText == "0+ facts")
    }

    /// History is made of engine events, which are facts: an entry is shown as one, and a row of a kind
    /// History does not have, a report's among them, makes none.
    @Test func historyHoldsNoReport() {
        let rows = (HistoryCategory.allCases.map(\.rawValue) + ["report", "agent_summary", "gap"]).enumerated().map {
            PresenterHistoryRow(seq: UInt64($0.offset + 1), history: Self.h, computer: 1, category: $0.element, title: "x")
        }
        let entries = rows.compactMap { $0.historyEntry(in: Self.h) }
        #expect(entries.map(\.category) == HistoryCategory.allCases)
        #expect(entries.allSatisfy { $0.kind == .fact })
    }

    /// A secret's value is in nothing the app keeps or shows once it was sent.
    @Test @MainActor func aSecretsValueIsNowhereInWhatTheAppKeeps() async throws {
        let h = try PresenterHarness()
        let history = PresenterTestWire.historyHex(3)
        func stage(secrets: [JSONValue]) {
            h.stageProjection(PresenterTestWire.projection(
                history: history, computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .running)], secrets: secrets))
        }
        stage(secrets: [])
        let secret = "hunter2-value-never-shown"
        let value = SecretBytes(copying: Array(secret.utf8))
        let add = UserAction.addSecret(name: "github", allowedHosts: ["api.github.com"], value: value)
        guard case .started(let id) = try h.bridge.act(add) else { throw TimedOut(description: "the secret was not sent") }
        #expect(h.backend.recordedActions.last?.matchesSecret(secret.utf8) == true, "the engine was not given it")
        #expect(value.isWiped)
        value.withUnsafeBytes { #expect($0.allSatisfy { $0 == 0 }) }
        // Under way, then done and shown.
        for ended in [false, true] {
            let action = JSONValue.members(["id": .uint(id.value), "call": add.engineCall, "phase": .string("sending")]
                .merging(ended ? ["end": .string("done"), "code": .int(0), "is_past": .bool(false)] : [:]) { $1 })
            h.backend.stageActions(.members([
                "ended": .array(ended ? [action] : []), "under_way": .array(ended ? [] : [action]),
            ]))
            if ended { stage(secrets: [PresenterTestWire.secretRow(id: 4, name: "github", hosts: ["api.github.com"])]) }
            h.sync()
            #expect((h.bridge.actions[id] != nil) && (h.bridge.projection?.secrets.isEmpty == !ended))
            var everything = ""
            dump(h.bridge.projection, to: &everything)
            dump(h.bridge.fleet, to: &everything)
            dump(h.bridge.actions, to: &everything)
            dump(h.bridge.activity, to: &everything)
            dump(h.window.toasts, to: &everything)
            dump(add, to: &everything)
            for sent in h.backend.recordedActions { everything += String(decoding: sent.raw, as: UTF8.self) }
            #expect(!everything.contains(secret))
            #expect(everything.contains("github"), "what is kept was looked through")
        }
        #expect(add.key == .newSecret(name: "github"))
        await h.close()
    }
}
