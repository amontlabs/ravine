import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

/// Asking on unlisted hosts and answering what a limited computer held, on the real store
/// against `FakeEngine` (`held-requests-and-asks`, `limited-ask-unlisted-hosts`).
@Suite @MainActor struct AskTests {
    struct Setup {
        let h: Harness
        let computer: UInt64
    }

    /// A limited computer, set up and settled.
    func setup() async throws -> Setup {
        let h = Harness()
        try await h.start()
        return Setup(h: h, computer: try await h.setUpComputer(mode: .limited))
    }

    func row(_ s: Setup) throws -> ComputerRow { try #require(s.h.store.projection?.computer(s.computer)) }

    /// Turning asking on widens what the computer may do: it is shown on once the helper applies
    /// it. Turning it off narrows it: it is shown off from the call on, before the helper confirms.
    @Test func askingIsOnOnceAppliedAndOffFromTheCall() async throws {
        let s = try await setup()
        let h = s.h
        #expect(try !row(s).askUnlisted)

        h.store.submit(.setAskUnlisted(computer: s.computer, on: true), history: h.store.projection?.history)
        try await h.eventually("asking sent") { h.engine.runningOps.count == 1 }
        try await h.converge("asking under way")
        #expect(try !row(s).askUnlisted, "a widening is not shown before it is applied")
        #expect(h.store.actions[.askUnlisted(computer: s.computer)]?.kind == .setAskUnlisted)
        h.engine.finishAll()
        try await h.eventually("asking on") { (try? row(s).askUnlisted) == true }
        try await h.eventually("action ended") { h.store.actions[.askUnlisted(computer: s.computer)] == nil }

        h.store.submit(.setAskUnlisted(computer: s.computer, on: false), history: h.store.projection?.history)
        try await h.eventually("asking off at the call") { (try? row(s).askUnlisted) == false }
        #expect(h.engine.runningOps.count == 1, "the helper has not confirmed yet")
        h.engine.finishAll()
        try await h.converge("asking off")
        h.checkConverged()
        await h.stop()
    }

    /// A burst of the same request is one line with its count, and the line shows until the
    /// answer is carried out. Allow & add adds rule `ask-<line>` that allows the host.
    @Test func aBurstIsOneLineAndAnAnswerClosesIt() async throws {
        let s = try await setup()
        let h = s.h
        let line = try #require(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad"))
        #expect(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad") == line)
        #expect(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad") == line)
        try await h.converge("held")
        let held = try #require(h.store.projection?.askLines(of: s.computer).first)
        #expect(h.store.projection?.askLines(of: s.computer).count == 1)
        #expect(held.line == line && held.copies == 3 && held.status == .held && held.awaitsAnswer)
        #expect(try row(s).askRevision == held.revision)

        h.store.submit(
            .answerAsk(
                computer: s.computer, fingerprint: held.fingerprint, line: line, action: .allowAndAdd,
                revision: try row(s).askRevision),
            history: h.store.projection?.history)
        try await h.eventually("answer sent") { h.engine.runningOps.count == 1 }
        try await h.converge("answered")
        let answered = try #require(h.store.projection?.askLines(of: s.computer).first)
        #expect(answered.status == .answered && answered.answer == .allowAndAdd && !answered.awaitsAnswer)
        // An answered line may be set aside: its answer is withdrawn at the helper.
        #expect(answered.mayBeSetAside)
        #expect(h.store.projection?.rules(of: s.computer) == [Rule(id: "ask-\(line)", action: .allow, host: "registry.npmjs.org")])

        h.engine.finishAll()
        try await h.eventually("line closed") { h.store.projection?.askLines(of: s.computer).isEmpty == true }
        try await h.eventually("action ended") { h.store.actions[.askLine(computer: s.computer, line: line)] == nil }
        #expect(h.store.actions.lastEnd(.askLine(computer: s.computer, line: line))?.end.text == nil)
        h.checkConverged()
        await h.stop()
    }

    /// An answer given on an ask that moved on since it was read is refused, and the line still
    /// waits for an answer: another request held after the read changed the ask.
    @Test func anAnswerToAnAskThatMovedOnIsRefused() async throws {
        let s = try await setup()
        let h = s.h
        let line = try #require(h.engine.holdRequest(s.computer, host: "uploads.example.net", method: "POST", path: "/v1/files"))
        try await h.converge("held")
        let read = try row(s).askRevision
        let fingerprint = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == line }?.fingerprint)
        h.engine.holdRequest(s.computer, host: "uploads.example.net", method: "POST", path: "/v1/files")
        try await h.converge("a copy held")
        #expect(try row(s).askRevision == read, "a copy joining keeps the ask's revision")
        h.engine.holdRequest(s.computer, host: "cdn.example.net", path: "/other")
        try await h.converge("another request held")

        await h.store.submitAnswered(
            .answerAsk(computer: s.computer, fingerprint: fingerprint, line: line, action: .allowOnce, revision: read),
            history: h.store.projection?.history)
        let key = ActionKey.askLine(computer: s.computer, line: line)
        try await h.eventually("refusal shown") { h.store.actions.lastEnd(key)?.end.text != nil }
        guard case .refused(let error)? = h.store.actions.lastEnd(key)?.end else {
            Issue.record("the answer was not refused")
            return
        }
        #expect(error.code == .expired)
        // The engine has the same code for a link that expired: the notice and the row speak of the ask.
        #expect(h.store.toasts.items.last?.message == DesignCopy.Asks.expired)
        #expect(h.store.lastProblem(key) == DesignCopy.Asks.expired)
        let still = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == line })
        #expect(still.status == .held && still.copies == 2 && still.awaitsAnswer)
        #expect(h.engine.runningOps.isEmpty)
        await h.stop()
    }

    /// What cannot be done names the server its computer is on. The row and the notice both show this.
    @Test func whyAnAnswerWasNotTakenNamesTheServer() async throws {
        let s = try await setup()
        let h = s.h
        h.store.host = .remote("devbox")
        let line = try #require(h.engine.holdRequest(s.computer, host: "", method: "GET", path: "/a", service: 11434))
        try await h.converge("held")
        let held = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == line })
        await h.store.submitAnswered(
            .answerAsk(computer: s.computer, fingerprint: held.fingerprint, line: line, action: .alwaysDeny, revision: try row(s).askRevision),
            history: h.store.projection?.history)
        let key = ActionKey.askLine(computer: s.computer, line: line)
        try await h.eventually("refused") { h.store.actions.lastEnd(key) != nil }
        #expect(h.store.lastProblem(key)?.hasPrefix("A call to a service on devbox is answered once") == true)
        await h.stop()
    }

    /// The engine has one code for refusals of several calls: what the person reads is true of the one
    /// they made, whatever it was refused for.
    @Test func aRefusalSaysWhatStandsInTheWayOfItsOwnAction() {
        func text(_ kind: UserAction.Kind, _ code: RavineErrorCode) -> String? {
            ActionEnded(
                id: ActionID(value: 1), key: .askLine(computer: 1, line: 1), kind: kind, end: .refused(.failed(code, message: ""))).text
        }
        for kind in UserAction.Kind.allCases {
            let busy = text(kind, .operationUnderWay), enabled = text(kind, .extensionEnabled), expired = text(kind, .expired)
            switch kind {
            case .attachSecret, .detachSecret:
                #expect(busy == "The secret is being attached, detached or deleted, or the computer is busy. Wait until that ends.")
            case .deleteSecret:
                #expect(busy == "The secret is being attached, detached or deleted. Wait until that ends.")
            case .openPort, .closePort:
                #expect(busy == "The port is being opened or closed, or its computer is busy. Wait until that ends.")
            case .answerAsk:
                #expect(busy == "This request is already answered, or its computer is busy.")
            case .dismissAsk:
                #expect(busy == "This request still waits for your answer, or its computer is being dropped.")
            default:
                #expect(busy == RavineErrorCode.operationUnderWay.userMessage, "\(kind)")
            }
            #expect(enabled == (kind == .enableExtension
                ? "This extension is already enabled on this computer." : RavineErrorCode.extensionEnabled.userMessage), "\(kind)")
            #expect(expired == (kind == .answerAsk || kind == .dismissAsk
                ? DesignCopy.Asks.expired : RavineErrorCode.expired.userMessage), "\(kind)")
        }
        // Said where the action is not known: of a remove, the change can be on its way still.
        #expect(RavineErrorCode.extensionEnabled.userMessage
            == "This extension is enabled on a computer, or being changed there. Disable it there first.")
    }

    /// A request Ravine read can name its port: the method says that it was read, and not the port.
    @Test func aHeldRequestToAnotherPortIsShownAsARequest() async throws {
        let s = try await setup()
        let h = s.h
        func held(_ host: String, method: String, path: String, port: UInt16) async throws -> AskLineRow {
            let line = try #require(h.engine.holdRequest(s.computer, host: host, method: method, path: path, port: port))
            try await h.converge("held")
            return try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == line })
        }
        let other = try await held("api.example.com", method: "POST", path: "/v1/x", port: 8443)
        #expect(!other.isConnection && other.destination == "api.example.com:8443")
        #expect(AskAnswers.whole(other, from: other.destination) == "POST api.example.com:8443/v1/x")
        for port: UInt16 in [0, 443] {
            let usual = try await held("api\(port).example.com", method: "GET", path: "/\(port)", port: port)
            #expect(!usual.isConnection && usual.destination == usual.host)
            #expect(AskAnswers.whole(usual, from: usual.destination) == "GET \(usual.host)/\(port)")
        }
        let unread = try await held("db.example.com", method: "", path: "", port: 8443)
        #expect(unread.isConnection && unread.destination == "db.example.com")
        #expect(AskAnswers.whole(unread, from: unread.destination) == "db.example.com, connection :8443")
        // History and the record name the same place.
        try await h.eventually("in History") { h.store.historyEntries.contains { $0.title == "Held a request to api.example.com:8443 on \(try! row(s).name) for your answer" } }
        let words = h.engine.recordLines(s.computer).filter { $0.kind == .event(.askLine) }.map { WorkbenchRecordFormatter.controlText($0) }
        #expect(words.contains("Held a request to api.example.com:8443 for your answer"))
        #expect(words.contains("Held a request to db.example.com for your answer"))
        let line = RecordWordsTests.line("held", ["host": "api.example.com", "port": 8443, "method": "POST", "path": "/v1/x"], outside: "boundary")
        #expect(WorkbenchRecordFormatter.controlText(line) == "Held a request to api.example.com:8443 for your answer: POST /v1/x")
        await h.stop()
    }

    /// A line whose request ended unanswered is set aside: it closes, and the action ends with
    /// nothing to say. One whose request still waits is not.
    @Test func aLineThatEndedUnansweredIsSetAside() async throws {
        let s = try await setup()
        let h = s.h
        let line = try #require(h.engine.holdRequest(s.computer, host: "telemetry.example.org"))
        try await h.converge("held")
        let held = try #require(h.store.projection?.askLines(of: s.computer).first)
        #expect(!held.mayBeSetAside)
        await h.store.submitAnswered(
            .dismissAsk(computer: s.computer, fingerprint: held.fingerprint, line: line), history: h.store.projection?.history)
        let key = ActionKey.askLine(computer: s.computer, line: line)
        try await h.eventually("refusal shown") { h.store.actions.lastEnd(key)?.end.text != nil }
        h.engine.endHold(s.computer, line: line)
        try await h.eventually("ended unanswered") { h.store.projection?.askLines(of: s.computer).first?.status == .notAnswered }
        #expect(try #require(h.store.projection?.askLines(of: s.computer).first).mayBeSetAside)
        await h.store.submitAnswered(
            .dismissAsk(computer: s.computer, fingerprint: held.fingerprint, line: line), history: h.store.projection?.history)
        try await h.eventually("line closed") { h.store.projection?.askLines(of: s.computer).isEmpty == true }
        try await h.eventually("action ended") { h.store.actions[key] == nil }
        h.checkConverged()
        await h.stop()
    }

    /// An answered line set aside is withdrawn: its answer becomes a Deny, sent to the helper, and
    /// the line closes once that is done, freeing its place in the ask.
    @Test func anAnsweredLineSetAsideIsWithdrawnAndCloses() async throws {
        let s = try await setup()
        let h = s.h
        let line = try #require(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad"))
        try await h.converge("held")
        let held = try #require(h.store.projection?.askLines(of: s.computer).first)
        h.store.submit(
            .answerAsk(computer: s.computer, fingerprint: held.fingerprint, line: line, action: .allowOnce, revision: try row(s).askRevision),
            history: h.store.projection?.history)
        try await h.eventually("answer sent") { h.engine.runningOps.count == 1 }
        // Whether the helper wrote the answer is not known: the line stays answered.
        h.engine.finish(try #require(h.engine.runningOps.first), outcome: .failed(.outcomeUnknown))
        try await h.eventually("answer ended") { h.store.actions[.askLine(computer: s.computer, line: line)] == nil }
        let answered = try #require(h.store.projection?.askLines(of: s.computer).first)
        #expect(answered.status == .answered && answered.mayBeSetAside)
        h.store.submit(.dismissAsk(computer: s.computer, fingerprint: answered.fingerprint, line: line), history: h.store.projection?.history)
        try await h.eventually("withdrawn") { h.store.projection?.askLines(of: s.computer).first?.answer == .deny }
        try await h.eventually("deny sent") { h.engine.runningOps.count == 1 }
        h.engine.finishAll()
        try await h.eventually("line closed") { h.store.projection?.askLines(of: s.computer).isEmpty == true }
        h.checkConverged()
        await h.stop()
    }

    /// An answer on its way for one line holds back no other line's withdrawal: setting aside
    /// an answered line sends its Deny while another line of the computer waits on its answer.
    @Test func anAnswerOnItsWayHoldsBackNoOtherLinesWithdrawal() async throws {
        let s = try await setup()
        let h = s.h
        let first = try #require(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad"))
        let second = try #require(h.engine.holdRequest(s.computer, host: "cdn.example.net", path: "/other"))
        try await h.converge("held")
        let one = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == first })
        h.store.submit(
            .answerAsk(computer: s.computer, fingerprint: one.fingerprint, line: first, action: .allowOnce, revision: try row(s).askRevision),
            history: h.store.projection?.history)
        try await h.eventually("first answer sent") { h.engine.runningOps.count == 1 }
        h.engine.finish(try #require(h.engine.runningOps.first), outcome: .failed(.outcomeUnknown))
        try await h.eventually("first answer ended") { h.store.actions[.askLine(computer: s.computer, line: first)] == nil }
        let two = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == second })
        h.store.submit(
            .answerAsk(computer: s.computer, fingerprint: two.fingerprint, line: second, action: .allowOnce, revision: try row(s).askRevision),
            history: h.store.projection?.history)
        try await h.eventually("second answer sent") { h.engine.runningOps.count == 1 }
        h.store.submit(.dismissAsk(computer: s.computer, fingerprint: one.fingerprint, line: first), history: h.store.projection?.history)
        try await h.eventually("first withdrawn") { h.store.projection?.askLines(of: s.computer).first { $0.line == first }?.answer == .deny }
        try await h.eventually("deny sent beside the second answer") { h.engine.runningOps.count == 2 }
        h.engine.finishAll()
        try await h.eventually("both lines closed") { h.store.projection?.askLines(of: s.computer).isEmpty == true }
        h.checkConverged()
        await h.stop()
    }

    /// An answer the helper could not carry out opens its line again, to be answered anew.
    @Test func aFailedAnswerOpensItsLineAgain() async throws {
        let s = try await setup()
        let h = s.h
        let line = try #require(h.engine.holdRequest(s.computer, host: "metrics.example-telemetry.io", method: "", path: "", port: 443))
        try await h.converge("held")
        let held = try #require(h.store.projection?.askLines(of: s.computer).first)
        #expect(held.port == 443)
        h.store.submit(
            .answerAsk(computer: s.computer, fingerprint: held.fingerprint, line: line, action: .deny, revision: try row(s).askRevision),
            history: h.store.projection?.history)
        try await h.eventually("answer sent") { h.engine.runningOps.count == 1 }
        h.engine.finishAll(outcome: .failed(.driverFailed))
        try await h.eventually("line open again") {
            h.store.projection?.askLines(of: s.computer).first?.status == .held
        }
        try await h.eventually("failure shown") { h.store.actions.lastEnd(.askLine(computer: s.computer, line: line))?.end.text != nil }
        #expect(h.store.projection?.askLines(of: s.computer).first?.answer == nil)
        #expect(h.store.projection?.rules(of: s.computer).isEmpty == true, "Deny adds no rule")
        h.checkConverged()
        await h.stop()
    }

    /// A sign-in that comes back to a port is approved once the port is open; the browser is asked after
    /// that, by an operation no action of the app waits for. That it did not open is said.
    @Test func aBrowserThatDidNotOpenIsSaid() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer("web")
        func opens(_ outcome: OperationOutcome) async throws -> [String] {
            let op = h.engine.locked { h.engine.start(.openLink, computer: c, holds: false) { _, _ in [] } }
            try await h.converge("asked the browser")
            h.engine.finish(op, outcome: outcome)
            try await h.converge("the browser answered")
            return h.store.toasts.items.map(\.message)
        }
        #expect(try await opens(.done).isEmpty)
        #expect(try await opens(.failed(.outcomeUnknown)).isEmpty)
        #expect(try await opens(.failed(.driverFailed))
            == ["The sign-in page did not open in your browser. Start the sign-in again in web."])
        await h.stop()
    }

    /// History says when a request was held and how it was answered, once each: the copies of a
    /// burst and the line's close are not told.
    @Test func historyTellsAHeldRequestAndItsAnswerOnce() async throws {
        let s = try await setup()
        let h = s.h
        h.engine.autoFinish = true
        let line = try #require(h.engine.holdRequest(s.computer, host: "registry.npmjs.org"))
        h.engine.holdRequest(s.computer, host: "registry.npmjs.org")
        try await h.converge("held")
        let fingerprint = try #require(h.store.projection?.askLines(of: s.computer).first?.fingerprint)
        await h.store.submitAnswered(
            .answerAsk(computer: s.computer, fingerprint: fingerprint, line: line, action: .alwaysDeny, revision: try row(s).askRevision),
            history: h.store.projection?.history)
        try await h.eventually("line closed") { h.store.projection?.askLines(of: s.computer).isEmpty == true }
        try await h.eventually("history read") {
            h.store.historyEntries.contains { $0.title.hasPrefix("Always deny") }
        }
        let titles = h.store.historyEntries.map(\.title)
        #expect(titles.filter { $0.hasPrefix("Held a request to registry.npmjs.org") }.count == 1)
        #expect(titles.filter { $0.hasPrefix("Always deny for registry.npmjs.org") }.count == 1)
        #expect(titles.contains { $0.hasPrefix("Added a rule that denies registry.npmjs.org") })
        await h.stop()
    }

    /// An answer that adds a rule is about the host on every port, and History names no port for it. One
    /// that lets a single request go, or refuses it, names where that request went.
    @Test func historyNamesThePortOnlyOfAnAnswerToOneRequest() async throws {
        let s = try await setup()
        let h = s.h
        h.engine.autoFinish = true
        for (action, place) in [
            (AskAction.allowOnce, "a.example.com:8443"), (.deny, "b.example.com:8443"),
            (.allowAndAdd, "c.example.com"), (.alwaysDeny, "d.example.com"),
        ] {
            let host = place.replacingOccurrences(of: ":8443", with: "")
            let line = try #require(h.engine.holdRequest(s.computer, host: host, method: "POST", path: "/v1/x", port: 8443))
            try await h.converge("held")
            let held = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == line })
            await h.store.submitAnswered(
                .answerAsk(computer: s.computer, fingerprint: held.fingerprint, line: line, action: action, revision: try row(s).askRevision),
                history: h.store.projection?.history)
            try await h.eventually("\(action) in History") {
                h.store.historyEntries.contains { $0.title.hasPrefix("\(action.title) for \(place) on ") }
            }
        }
        await h.stop()
    }

    /// A line a rule holds offers no Allow & add, and the engine refuses one, since a hold beats
    /// an allow. A line a tool rule holds names the tool, and its Always deny says it refuses
    /// that tool rather than every request to the host.
    @Test func aLineARuleHoldsOffersNoAllowAndAdd() async throws {
        let s = try await setup()
        let h = s.h
        let tool = try #require(h.engine.holdRequest(
            s.computer, host: "api.anthropic.com", method: "POST", path: "/v1/messages", rule: "hold-anthropic-web-fetch",
            tool: "web_fetch_20250910"))
        let path = try #require(h.engine.holdRequest(
            s.computer, host: "uploads.example.net", method: "POST", path: "/v1/files", rule: "hold-uploads"))
        let unlisted = try #require(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad"))
        try await h.converge("held")
        let lines = try #require(h.store.projection?.askLines(of: s.computer))
        let byTool = try #require(lines.first { $0.line == tool })
        let byRule = try #require(lines.first { $0.line == path })
        let asked = try #require(lines.first { $0.line == unlisted })
        #expect(byTool.rule == "hold-anthropic-web-fetch" && byTool.tool == "web_fetch_20250910")

        #expect(AskAnswers.offered(for: byTool).map(\.action) == [.deny, .alwaysDeny, .allowOnce])
        #expect(AskAnswers.offered(for: byRule).map(\.action) == [.deny, .alwaysDeny, .allowOnce])
        #expect(AskAnswers.offered(for: asked).map(\.action) == [.deny, .alwaysDeny, .allowAndAdd, .allowOnce])
        #expect(AskAnswers.offered(for: byTool).first { $0.action == .alwaysDeny }?.why == DesignCopy.Asks.toolAlwaysDenyWhy)
        #expect(AskAnswers.offered(for: byRule).first { $0.action == .alwaysDeny }?.why == DesignCopy.Asks.alwaysDenyWhy)
        #expect(AskAnswers.offered(for: asked).first { $0.action == .alwaysDeny }?.why == DesignCopy.Asks.alwaysDenyWhy)

        // The shared fixture's lines offer the same answers.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("design/fixtures/scenarios.json")
        let fixture = try #require(try JSONDecoder().decode(AskScenarioTests.Scenarios.self, from: Data(contentsOf: url)).scenarios.first { $0.id == "rule-held-asks" })
        let why = ["host": DesignCopy.Asks.alwaysDenyWhy, "tool": DesignCopy.Asks.toolAlwaysDenyWhy, "anyTool": DesignCopy.Asks.anyToolAlwaysDenyWhy]
        let fixtureLines = try #require(fixture.lines)
        #expect(fixtureLines.contains { $0.alwaysDenyScope == "anyTool" }, "the fixture holds a masked tool")
        for l in fixtureLines {
            let row = Wire.decode(AskLineRow.self, [
                "computer": 1, "fingerprint": String(repeating: "0", count: 64), "line": l.line, "host": l.host, "port": l.port,
                "method": l.method, "path": l.path, "body_sha256": NSNull(), "rule_version": 1, "status": l.status,
                "answer": NSNull(), "copies": l.copies, "revision": 1, "rule": l.rule ?? "", "tool": l.tool ?? "", "service": 0,
            ] as [String: Any])
            #expect(AskAnswers.offered(for: row).map(\.action.rawValue) == l.offers, "line \(l.line)")
            let scope = try #require(l.alwaysDenyScope)
            #expect(AskAnswers.offered(for: row).first { $0.action == .alwaysDeny }?.why == why[scope], "line \(l.line)")
        }

        // The engine refuses Allow & add on a line a rule holds; the row never offers it.
        await h.store.submitAnswered(
            .answerAsk(computer: s.computer, fingerprint: byRule.fingerprint, line: path, action: .allowAndAdd,
                       revision: try row(s).askRevision),
            history: h.store.projection?.history)
        let key = ActionKey.askLine(computer: s.computer, line: path)
        try await h.eventually("refused") { h.store.actions.lastEnd(key) != nil }
        guard case .refused? = h.store.actions.lastEnd(key)?.end else {
            Issue.record("Allow & add was taken on a line a rule holds")
            return
        }
        #expect(h.engine.currentState.rules.isEmpty)
        await h.stop()
    }

    /// Always deny on a line a tool rule holds denies what the core's `askRule` denies: that tool
    /// when a rule can name its kind, every tool on the host when it is masked of a secret, has a
    /// byte replaced or is no kind a rule can name, and every request to the host with no tool.
    /// The row's words say the same.
    @Test func alwaysDenyOfAMaskedToolDeniesEveryToolOnTheHost() async throws {
        #expect(AskDenyScope.toolMatch(of: "") == .none)
        #expect(AskDenyScope.toolMatch(of: "web_fetch_20250910") == .equals("web_fetch_20250910"))
        #expect(AskDenyScope.toolMatch(of: "web_fetch_****") == .any)
        #expect(AskDenyScope.toolMatch(of: "web_?etch") == .any)
        #expect(AskDenyScope.toolMatch(of: "web fetch") == .any)
        #expect(AskDenyScope.toolMatch(of: "web\"fetch") == .any)
        #expect(AskDenyScope.toolMatch(of: "web\\fetch") == .any)
        #expect(AskDenyScope.toolMatch(of: "café") == .any)
        #expect(AskDenyScope.toolMatch(of: String(repeating: "a", count: 64)) == .equals(String(repeating: "a", count: 64)))
        #expect(AskDenyScope.toolMatch(of: String(repeating: "a", count: 65)) == .any)
        #expect(AskAnswers.alwaysDenyWhy("") == DesignCopy.Asks.alwaysDenyWhy)
        #expect(AskAnswers.alwaysDenyWhy("web_fetch_20250910") == DesignCopy.Asks.toolAlwaysDenyWhy)
        #expect(AskAnswers.alwaysDenyWhy("web_fetch_****") == DesignCopy.Asks.anyToolAlwaysDenyWhy)
        #expect(DesignCopy.Asks.anyToolAlwaysDenyWhy.split(separator: " ").count <= 6)

        let s = try await setup()
        let h = s.h
        let masked = try #require(h.engine.holdRequest(
            s.computer, host: "api.anthropic.com", method: "POST", path: "/v1/messages", rule: "hold-anthropic-web-fetch",
            tool: "web_fetch_****"))
        let named = try #require(h.engine.holdRequest(
            s.computer, host: "api.anthropic.com", method: "POST", path: "/v1/messages/batches", rule: "hold-anthropic-web-fetch",
            tool: "web_fetch_20250910"))
        let unlisted = try #require(h.engine.holdRequest(s.computer, host: "registry.npmjs.org", path: "/left-pad"))
        try await h.converge("held")
        for line in [masked, named, unlisted] {
            let l = try #require(h.store.projection?.askLines(of: s.computer).first { $0.line == line })
            await h.store.submitAnswered(
                .answerAsk(computer: s.computer, fingerprint: l.fingerprint, line: line, action: .alwaysDeny, revision: try row(s).askRevision),
                history: h.store.projection?.history)
            try await h.converge("denied \(line)")
        }
        let rules = try #require(h.store.projection?.rules)
        #expect(rules.first { $0.rule.id == "ask-\(masked)" }?.rule.tool == .any, "every tool on the host")
        #expect(rules.first { $0.rule.id == "ask-\(named)" }?.rule.tool == .equals("web_fetch_20250910"), "that one tool")
        #expect(rules.first { $0.rule.id == "ask-\(unlisted)" }?.rule.tool == ToolMatch.none, "every request to the host")
        await h.stop()
    }
}

/// The workbench's `asks-unlisted` scenario is what the app reads: each held line of
/// `design/fixtures/scenarios.json` is a line of an ask in the engine's own words.
@Suite struct AskScenarioTests {
    struct Scenarios: Decodable { let scenarios: [Scenario] }
    struct Scenario: Decodable {
        let id: String
        let computer: String?
        let networkMode: String?
        let askUnlisted: Bool?
        let askRevision: UInt64?
        let lines: [Line]?
    }
    struct Line: Decodable {
        let line: UInt32
        let host: String
        let rule: String?
        let tool: String?
        let offers: [String]?
        let alwaysDenyScope: String?
        let port: UInt16
        let method: String
        let path: String
        let copies: UInt16
        let status: String
    }

    @Test func theAsksScenarioReadsAsTheEnginesAskLines() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("design/fixtures/scenarios.json")
        let all = try JSONDecoder().decode(Scenarios.self, from: Data(contentsOf: url)).scenarios
        let scenario = try #require(all.first { $0.id == "asks-unlisted" })
        #expect(scenario.networkMode == NetworkMode.limited.rawValue && scenario.askUnlisted == true)
        let lines = try #require(scenario.lines)
        let rows = lines.map { l in
            Wire.decode(AskLineRow.self, [
                "computer": 1, "fingerprint": String(repeating: "0", count: 64), "line": l.line, "host": l.host, "port": l.port,
                "method": l.method, "path": l.path, "body_sha256": NSNull(), "rule_version": 1, "status": l.status,
                "answer": NSNull(), "copies": l.copies, "revision": scenario.askRevision ?? 0,
                "rule": "", "tool": "", "service": 0,
            ] as [String: Any])
        }
        // A burst, a connection held whole, and a line that ended unanswered: each still waits.
        #expect(rows.contains { $0.copies > 1 && $0.port == 0 })
        #expect(rows.contains { $0.port != 0 })
        #expect(rows.contains { $0.status == .notAnswered })
        #expect(rows.allSatisfy { $0.awaitsAnswer })
    }
}
