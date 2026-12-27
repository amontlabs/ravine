import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

/// Asking on unlisted hosts and answering what a limited computer held, on `PresenterBridge` +
/// `FleetStore` against `TestPresenterBackend` (`held-requests-and-asks`, `limited-ask-unlisted-hosts`).
@Suite @MainActor struct AskTests {
    @MainActor final class Setup {
        let harness: PresenterHarness
        let fleet: FleetStore
        let computer: UInt64 = 1
        var host: HostID
        var hostIndex: UInt32 { harness.hostIndex(of: host) }
        var bridge: PresenterBridge { harness.bridge }
        var backend: TestPresenterBackend { harness.backend }
        var window: WindowState { fleet.window(for: host) }
        var history: String { PresenterTestWire.historyHex(UInt64(hostIndex + 1)) }

        private var seq: UInt64 = 1
        var askUnlisted = false
        var askRevision: UInt64 = 0
        var askLines: [JSONValue] = []
        var rules: [JSONValue] = []

        init(host: HostID = .local) throws {
            self.host = host
            let hosts: [HostID] = host == .local ? [.local] : [.local, host]
            harness = try PresenterHarness(hosts: hosts)
            fleet = FleetStore(
                bridge: harness.bridge,
                registry: nil,
                defaults: nil,
                cliLinkReader: FleetHarness.noCliLink)
            if host != .local {
                harness.stageProjection(PresenterTestWire.projection(history: PresenterTestWire.historyHex(1)), on: .local)
                fleet.select(host: host)
            }
            stage()
        }

        func stage() {
            seq += 1
            let comp = PresenterTestWire.computerRow(
                id: computer, name: "web", state: .running, networkMode: .limited,
                askUnlisted: askUnlisted, askRevision: askRevision)
            harness.stageProjection(
                PresenterTestWire.projection(
                    history: history, seq: seq, computers: [comp], rules: rules, askLines: askLines),
                on: host)
            fleet.sync()
        }

        func stageActions(
            underWay: [JSONValue] = [],
            ended: [JSONValue] = [],
            failed: [JSONValue] = []
        ) {
            backend.stageActions(.members([
                "v": .int(10),
                "under_way": .array(underWay),
                "ended": .array(ended),
                "sequences": .array([]),
                "imports": .array([]),
                "failed": .array(failed),
                "jobs": .array([]),
            ]), host: hostIndex)
            fleet.sync()
        }

        func row() throws -> ComputerRow { try #require(bridge.projection?.computer(computer)) }

        func recordedCalls() -> [UserAction] {
            backend.recordedActions
                .filter { $0.kind == "call" }
                .compactMap { $0.data.flatMap(UserAction.init(engineCall:)) }
        }

        func close() async {
            await fleet.stopRemoteHosts()
            await harness.close()
        }
    }

    static func decodeAskLine(_ json: JSONValue) throws -> AskLineRow {
        try RavineJSON.decoder().decode(AskLineRow.self, from: json.json())
    }

    /// Turning asking on widens what the computer may do: it is shown on once the helper applies
    /// it. Turning it off narrows it: it is shown off from the call on, before the helper confirms.
    @Test func askingIsOnOnceAppliedAndOffFromTheCall() async throws {
        let s = try Setup()
        #expect(try !s.row().askUnlisted)

        let turnOn = UserAction.setAskUnlisted(computer: s.computer, on: true)
        let sub = try s.bridge.act(turnOn, on: s.host, history: s.history)
        guard case .started(let id) = sub else {
            Issue.record("expected started, got \(sub)")
            await s.close()
            return
        }
        #expect(s.recordedCalls().last?.engineCall == turnOn.engineCall)
        s.stageActions(underWay: [.members([
            "id": .uint(id.value), "call": turnOn.engineCall, "phase": .string("accepted"), "op": .uint(10),
        ])])
        #expect(try !s.row().askUnlisted, "a widening is not shown before it is applied")
        #expect(s.bridge.actions[.askUnlisted(computer: s.computer)]?.kind == .setAskUnlisted)

        s.askUnlisted = true
        s.stage()
        s.stageActions(ended: [.members([
            "id": .uint(id.value), "call": turnOn.engineCall, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false),
        ])])
        #expect(try s.row().askUnlisted)
        #expect(s.bridge.actions[.askUnlisted(computer: s.computer)] == nil)

        let turnOff = UserAction.setAskUnlisted(computer: s.computer, on: false)
        _ = try s.bridge.act(turnOff, on: s.host, history: s.history)
        #expect(s.recordedCalls().last?.engineCall == turnOff.engineCall)
        s.askUnlisted = false
        s.stage()
        #expect(try !s.row().askUnlisted)
        await s.close()
    }

    /// A burst of the same request is one line with its count, and the line shows until the
    /// answer is carried out. Allow & add adds rule `ask-<line>` that allows the host.
    @Test func aBurstIsOneLineAndAnAnswerClosesIt() async throws {
        let s = try Setup()
        let line: UInt32 = 1
        let fp = String(repeating: "a", count: 64)
        s.askRevision = 1
        s.askLines = [PresenterTestWire.askLine(
            computer: s.computer, fingerprint: fp, line: line, host: "registry.npmjs.org", path: "/left-pad",
            status: .held, copies: 3, revision: 1)]
        s.stage()

        let held = try #require(s.bridge.projection?.askLines(of: s.computer).first)
        #expect(s.bridge.projection?.askLines(of: s.computer).count == 1)
        #expect(held.line == line && held.copies == 3 && held.status == .held && held.awaitsAnswer)
        #expect(try s.row().askRevision == held.revision)

        let answer = UserAction.answerAsk(
            computer: s.computer, fingerprint: held.fingerprint, line: line, action: .allowAndAdd,
            revision: try s.row().askRevision)
        guard case .started(let actionId) = try s.bridge.act(answer, on: s.host, history: s.history) else {
            Issue.record("expected started")
            await s.close()
            return
        }
        #expect(s.recordedCalls().last?.engineCall == answer.engineCall)

        s.askLines = [PresenterTestWire.askLine(
            computer: s.computer, fingerprint: fp, line: line, host: "registry.npmjs.org", path: "/left-pad",
            status: .answered, answer: .allowAndAdd, copies: 3, revision: 1)]
        s.rules = [PresenterTestWire.ruleRow(computer: s.computer, rule: Rule(id: "ask-\(line)", action: .allow, host: "registry.npmjs.org"))]
        s.stage()
        let answered = try #require(s.bridge.projection?.askLines(of: s.computer).first)
        #expect(answered.status == .answered && answered.answer == .allowAndAdd && !answered.awaitsAnswer)
        #expect(answered.mayBeSetAside)
        #expect(s.bridge.projection?.rules(of: s.computer) == [Rule(id: "ask-\(line)", action: .allow, host: "registry.npmjs.org")])

        s.askLines = []
        s.stage()
        s.stageActions(ended: [.members([
            "id": .uint(actionId.value), "call": answer.engineCall, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false),
        ])])
        #expect(s.bridge.projection?.askLines(of: s.computer).isEmpty == true)
        #expect(s.bridge.actions[.askLine(computer: s.computer, line: line)] == nil)
        #expect(s.bridge.actions.lastEnd(.askLine(computer: s.computer, line: line))?.end.text == nil)
        await s.close()
    }

    /// An answer given on an ask that moved on since it was read is refused, and the line still
    /// waits for an answer: another request held after the read changed the ask.
    @Test func anAnswerToAnAskThatMovedOnIsRefused() async throws {
        let s = try Setup()
        let line: UInt32 = 1
        let fp = String(repeating: "b", count: 64)
        s.askRevision = 2
        s.askLines = [
            PresenterTestWire.askLine(
                computer: s.computer, fingerprint: fp, line: line, host: "uploads.example.net", method: "POST",
                path: "/v1/files", status: .held, copies: 2, revision: 1),
            PresenterTestWire.askLine(
                computer: s.computer, fingerprint: String(repeating: "c", count: 64), line: 2, host: "cdn.example.net",
                path: "/other", status: .held, copies: 1, revision: 2),
        ]
        s.stage()

        let stale = UserAction.answerAsk(
            computer: s.computer, fingerprint: fp, line: line, action: .allowOnce, revision: 1)
        guard case .started(let actionId) = try s.bridge.act(stale, on: s.host, history: s.history) else {
            Issue.record("expected started")
            await s.close()
            return
        }
        s.stageActions(ended: [.members([
            "id": .uint(actionId.value), "call": stale.engineCall, "phase": .string("accepted"),
            "end": .string("refused"), "code": .int(Int64(RavineErrorCode.expired.rawCode)), "is_past": .bool(false),
        ])])

        let key = ActionKey.askLine(computer: s.computer, line: line)
        guard case .refused(let error)? = s.bridge.actions.lastEnd(key)?.end else {
            Issue.record("the answer was not refused")
            await s.close()
            return
        }
        #expect(error.code == .expired)
        // The engine has the same code for a link that expired: the notice and the row speak of the ask.
        #expect(s.window.toasts.items.last?.message == DesignCopy.Asks.expired)
        #expect(s.bridge.lastProblem(key, on: s.host) == DesignCopy.Asks.expired)
        let still = try #require(s.bridge.projection?.askLines(of: s.computer).first { $0.line == line })
        #expect(still.status == .held && still.copies == 2 && still.awaitsAnswer)
        await s.close()
    }

    /// What cannot be done names the server its computer is on. The row and the notice both show this.
    @Test func whyAnAnswerWasNotTakenNamesTheServer() async throws {
        let s = try Setup(host: .remote("devbox"))
        let line: UInt32 = 1
        let fp = String(repeating: "d", count: 64)
        s.askRevision = 1
        s.askLines = [PresenterTestWire.askLine(
            computer: s.computer, fingerprint: fp, line: line, host: "", method: "GET", path: "/a",
            status: .held, revision: 1, service: 11434)]
        s.stage()

        let call = UserAction.answerAsk(
            computer: s.computer, fingerprint: fp, line: line, action: .alwaysDeny, revision: 1)
        s.stageActions(ended: [.members([
            "id": .uint(1), "call": call.engineCall, "phase": .string("accepted"),
            "end": .string("refused"), "code": .int(Int64(RavineErrorCode.onceOnly.rawCode)), "is_past": .bool(false),
        ])])
        let key = ActionKey.askLine(computer: s.computer, line: line)
        #expect(s.bridge.lastProblem(key, on: s.host)?.hasPrefix("A call to a service on devbox is answered once") == true)
        #expect(s.window.toasts.items.last?.message.hasPrefix("A call to a service on devbox is answered once") == true)
        await s.close()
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
    @Test func aHeldRequestToAnotherPortIsShownAsARequest() throws {
        let other = try Self.decodeAskLine(PresenterTestWire.askLine(
            computer: 1, line: 1, host: "api.example.com", port: 8443, method: "POST", path: "/v1/x"))
        #expect(!other.isConnection && other.destination == "api.example.com:8443")
        #expect(AskAnswers.whole(other, from: other.destination) == "POST api.example.com:8443/v1/x")
        for port: UInt16 in [0, 443] {
            let usual = try Self.decodeAskLine(PresenterTestWire.askLine(
                computer: 1, line: 2, host: "api\(port).example.com", port: port, method: "GET", path: "/\(port)"))
            #expect(!usual.isConnection && usual.destination == usual.host)
            #expect(AskAnswers.whole(usual, from: usual.destination) == "GET \(usual.host)/\(port)")
        }
        let unread = try Self.decodeAskLine(PresenterTestWire.askLine(
            computer: 1, line: 3, host: "db.example.com", port: 8443, method: "", path: ""))
        #expect(unread.isConnection && unread.destination == "db.example.com")
        #expect(AskAnswers.whole(unread, from: unread.destination) == "db.example.com, connection :8443")

        let rowJSON = PresenterTestWire.recordRow(
            seq: 1, computer: 1, kind: "held",
            fields: ["host": .string("api.example.com"), "port": .int(8443), "method": .string("POST"), "path": .string("/v1/x")],
            outside: "boundary")
        let recordRow = try #require(PresenterRecordRow(rowJSON))
        guard case .line(let line) = recordRow.entry else {
            Issue.record("expected record line")
            return
        }
        #expect(WorkbenchRecordFormatter.controlText(line) == "Held a request to api.example.com:8443 for your answer: POST /v1/x")
    }

    /// A line whose request ended unanswered is set aside: it closes, and the action ends with
    /// nothing to say. One whose request still waits is not.
    @Test func aLineThatEndedUnansweredIsSetAside() async throws {
        let s = try Setup()
        let line: UInt32 = 1
        let fp = String(repeating: "e", count: 64)
        s.askLines = [PresenterTestWire.askLine(computer: s.computer, fingerprint: fp, line: line, host: "telemetry.example.org", status: .held)]
        s.stage()
        let held = try #require(s.bridge.projection?.askLines(of: s.computer).first)
        #expect(!held.mayBeSetAside)

        let dismiss = UserAction.dismissAsk(computer: s.computer, fingerprint: fp, line: line)
        s.stageActions(ended: [.members([
            "id": .uint(1), "call": dismiss.engineCall, "phase": .string("accepted"),
            "end": .string("refused"), "code": .int(Int64(RavineErrorCode.operationUnderWay.rawCode)), "is_past": .bool(false),
        ])])
        let key = ActionKey.askLine(computer: s.computer, line: line)
        #expect(s.bridge.actions.lastEnd(key)?.end.text != nil)

        s.askLines = [PresenterTestWire.askLine(computer: s.computer, fingerprint: fp, line: line, host: "telemetry.example.org", status: .notAnswered)]
        s.stage()
        #expect(try #require(s.bridge.projection?.askLines(of: s.computer).first).mayBeSetAside)

        _ = try s.bridge.act(dismiss, on: s.host, history: s.history)
        #expect(s.recordedCalls().last?.engineCall == dismiss.engineCall)
        s.askLines = []
        s.stage()
        s.stageActions(ended: [.members([
            "id": .uint(2), "call": dismiss.engineCall, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false),
        ])])
        #expect(s.bridge.projection?.askLines(of: s.computer).isEmpty == true)
        #expect(s.bridge.actions[key] == nil)
        await s.close()
    }

    /// An answered line set aside is withdrawn: its answer becomes a Deny, sent to the helper, and
    /// the line closes once that is done, freeing its place in the ask.
    @Test func anAnsweredLineSetAsideIsWithdrawnAndCloses() async throws {
        let s = try Setup()
        let line: UInt32 = 1
        let fp = String(repeating: "f", count: 64)
        s.askLines = [PresenterTestWire.askLine(
            computer: s.computer, fingerprint: fp, line: line, host: "registry.npmjs.org", path: "/left-pad",
            status: .answered, answer: .allowOnce)]
        s.stage()
        let answered = try #require(s.bridge.projection?.askLines(of: s.computer).first)
        #expect(answered.status == .answered && answered.mayBeSetAside)

        let dismiss = UserAction.dismissAsk(computer: s.computer, fingerprint: fp, line: line)
        _ = try s.bridge.act(dismiss, on: s.host, history: s.history)
        #expect(s.recordedCalls().last?.engineCall == dismiss.engineCall)
        s.askLines = [PresenterTestWire.askLine(
            computer: s.computer, fingerprint: fp, line: line, host: "registry.npmjs.org", path: "/left-pad",
            status: .answered, answer: .deny)]
        s.stage()
        #expect(s.bridge.projection?.askLines(of: s.computer).first?.answer == .deny)
        s.askLines = []
        s.stage()
        #expect(s.bridge.projection?.askLines(of: s.computer).isEmpty == true)
        await s.close()
    }

    /// An answer on its way for one line holds back no other line's withdrawal: each ask line has its own key.
    @Test func anAnswerOnItsWayHoldsBackNoOtherLinesWithdrawal() async throws {
        let s = try Setup()
        let fp1 = String(repeating: "1", count: 64), fp2 = String(repeating: "2", count: 64)
        s.askLines = [
            PresenterTestWire.askLine(computer: s.computer, fingerprint: fp1, line: 1, host: "registry.npmjs.org", status: .answered, answer: .allowOnce),
            PresenterTestWire.askLine(computer: s.computer, fingerprint: fp2, line: 2, host: "cdn.example.net", status: .held),
        ]
        s.stage()

        let answerSecond = UserAction.answerAsk(computer: s.computer, fingerprint: fp2, line: 2, action: .allowOnce, revision: 0)
        guard case .started(let secondId) = try s.bridge.act(answerSecond, on: s.host, history: s.history) else {
            Issue.record("expected started")
            await s.close()
            return
        }
        s.stageActions(underWay: [.members([
            "id": .uint(secondId.value), "call": answerSecond.engineCall, "phase": .string("accepted"), "op": .uint(20),
        ])])
        #expect(s.bridge.blocked(.askLine(computer: s.computer, line: 2)) != nil)
        #expect(s.bridge.blocked(.askLine(computer: s.computer, line: 1)) == nil)

        let dismissFirst = UserAction.dismissAsk(computer: s.computer, fingerprint: fp1, line: 1)
        _ = try s.bridge.act(dismissFirst, on: s.host, history: s.history)
        #expect(s.recordedCalls().map(\.engineCall).contains(dismissFirst.engineCall))
        await s.close()
    }

    /// An answer the helper could not carry out opens its line again, to be answered anew.
    @Test func aFailedAnswerOpensItsLineAgain() async throws {
        let s = try Setup()
        let line: UInt32 = 1
        let fp = String(repeating: "3", count: 64)
        s.askLines = [PresenterTestWire.askLine(
            computer: s.computer, fingerprint: fp, line: line, host: "metrics.example-telemetry.io", port: 443,
            method: "", path: "", status: .held)]
        s.stage()
        let held = try #require(s.bridge.projection?.askLines(of: s.computer).first)
        #expect(held.port == 443)

        let deny = UserAction.answerAsk(computer: s.computer, fingerprint: fp, line: line, action: .deny, revision: 0)
        _ = try s.bridge.act(deny, on: s.host, history: s.history)
        s.stageActions(ended: [.members([
            "id": .uint(1), "call": deny.engineCall, "phase": .string("accepted"),
            "end": .string("failed"), "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_past": .bool(false),
        ])])
        #expect(s.bridge.projection?.askLines(of: s.computer).first?.status == .held)
        #expect(s.bridge.projection?.askLines(of: s.computer).first?.answer == nil)
        #expect(s.bridge.actions.lastEnd(.askLine(computer: s.computer, line: line))?.end.text != nil)
        #expect(s.bridge.projection?.rules(of: s.computer).isEmpty == true, "Deny adds no rule")
        await s.close()
    }

    /// A sign-in that comes back to a port is approved once the port is open; the browser is asked after
    /// that, by an operation no action of the app waits for. That it did not open is said.
    @Test func aBrowserThatDidNotOpenIsSaid() async throws {
        let s = try Setup()
        s.stageActions(failed: [
            .members([
                "op": .uint(1), "kind": .string(OperationKind.openLink.rawValue), "computer": .uint(s.computer),
                "code": .int(Int64(RavineErrorCode.outcomeUnknown.rawCode)), "is_waited_for": .bool(false),
            ]),
        ])
        #expect(s.window.toasts.items.isEmpty)

        s.stageActions(failed: [
            .members([
                "op": .uint(2), "kind": .string(OperationKind.openLink.rawValue), "computer": .uint(s.computer),
                "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_waited_for": .bool(false),
            ]),
        ])
        #expect(s.window.toasts.items.map(\.message) == [
            "The sign-in page did not open in your browser. Start the sign-in again in web.",
        ])
        await s.close()
    }

    /// History rows returned by the presenter keep the held request and its answer once each, naming
    /// the port only for single-request answers.
    @Test func historyTellsAHeldRequestAndItsAnswerOnce() async throws {
        let s = try Setup()
        s.backend.stageHistory(rows: [
            PresenterTestWire.historyRow(seq: 3, history: s.history, computer: s.computer, category: .boundary, title: "Added a rule that denies registry.npmjs.org on web"),
            PresenterTestWire.historyRow(seq: 2, history: s.history, computer: s.computer, category: .boundary, title: "Always deny for registry.npmjs.org on web"),
            PresenterTestWire.historyRow(seq: 1, history: s.history, computer: s.computer, category: .boundary, title: "Held a request to registry.npmjs.org on web for your answer"),
        ], computerNames: [s.computer: "web"])
        s.fleet.sync()
        let page = try s.bridge.historyRows(count: 20)
        let titles = page.rows.map(\.title)
        #expect(titles.filter { $0.hasPrefix("Held a request to registry.npmjs.org") }.count == 1)
        #expect(titles.filter { $0.hasPrefix("Always deny for registry.npmjs.org") }.count == 1)
        #expect(titles.contains { $0.hasPrefix("Added a rule that denies registry.npmjs.org") })
        await s.close()
    }

    /// A line a rule holds offers no Allow & add, and the engine refuses one, since a hold beats
    /// an allow. A line a tool rule holds names the tool, and its Always deny says it refuses
    /// that tool rather than every request to the host.
    @Test func aLineARuleHoldsOffersNoAllowAndAdd() async throws {
        let s = try Setup()
        let byTool = try Self.decodeAskLine(PresenterTestWire.askLine(
            computer: s.computer, line: 1, host: "api.anthropic.com", method: "POST", path: "/v1/messages",
            rule: "hold-anthropic-web-fetch", tool: "web_fetch_20250910"))
        let byRule = try Self.decodeAskLine(PresenterTestWire.askLine(
            computer: s.computer, line: 2, host: "uploads.example.net", method: "POST", path: "/v1/files",
            rule: "hold-uploads"))
        let asked = try Self.decodeAskLine(PresenterTestWire.askLine(
            computer: s.computer, line: 3, host: "registry.npmjs.org", path: "/left-pad"))
        #expect(byTool.rule == "hold-anthropic-web-fetch" && byTool.tool == "web_fetch_20250910")

        #expect(AskAnswers.offered(for: byTool).map(\.action) == [.deny, .alwaysDeny, .allowOnce])
        #expect(AskAnswers.offered(for: byRule).map(\.action) == [.deny, .alwaysDeny, .allowOnce])
        #expect(AskAnswers.offered(for: asked).map(\.action) == [.deny, .alwaysDeny, .allowAndAdd, .allowOnce])
        #expect(AskAnswers.offered(for: byTool).first { $0.action == .alwaysDeny }?.why == DesignCopy.Asks.toolAlwaysDenyWhy)
        #expect(AskAnswers.offered(for: byRule).first { $0.action == .alwaysDeny }?.why == DesignCopy.Asks.alwaysDenyWhy)
        #expect(AskAnswers.offered(for: asked).first { $0.action == .alwaysDeny }?.why == DesignCopy.Asks.alwaysDenyWhy)

        // The shared fixture's lines offer the same answers.
        let url = try #require(Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try #require(try JSONDecoder().decode(AskScenarioTests.Scenarios.self, from: Data(contentsOf: url)).scenarios.first { $0.id == "rule-held-asks" })
        let why = ["host": DesignCopy.Asks.alwaysDenyWhy, "tool": DesignCopy.Asks.toolAlwaysDenyWhy, "anyTool": DesignCopy.Asks.anyToolAlwaysDenyWhy]
        let fixtureLines = try #require(fixture.lines)
        #expect(fixtureLines.contains { $0.alwaysDenyScope == "anyTool" }, "the fixture holds a masked tool")
        for l in fixtureLines {
            let row = try Self.decodeAskLine(PresenterTestWire.askLine(
                computer: 1, fingerprint: String(repeating: "0", count: 64), line: l.line, host: l.host, port: l.port,
                method: l.method, path: l.path, status: try #require(AskLineStatus(rawValue: l.status)),
                copies: l.copies, revision: 1, rule: l.rule ?? "", tool: l.tool ?? ""))
            #expect(AskAnswers.offered(for: row).map(\.action.rawValue) == l.offers, "line \(l.line)")
            let scope = try #require(l.alwaysDenyScope)
            #expect(AskAnswers.offered(for: row).first { $0.action == .alwaysDeny }?.why == why[scope], "line \(l.line)")
        }

        // A refusal on Allow & add on a rule-held line surfaces via `actions.lastEnd(key)`.
        let allowAndAdd = UserAction.answerAsk(
            computer: s.computer, fingerprint: byRule.fingerprint, line: 2, action: .allowAndAdd, revision: 0)
        s.stageActions(ended: [.members([
            "id": .uint(1), "call": allowAndAdd.engineCall, "phase": .string("accepted"),
            "end": .string("refused"), "code": .int(Int64(RavineErrorCode.notAllowed.rawCode)), "is_past": .bool(false),
        ])])
        let key = ActionKey.askLine(computer: s.computer, line: 2)
        guard case .refused? = s.bridge.actions.lastEnd(key)?.end else {
            Issue.record("Allow & add was taken on a line a rule holds")
            await s.close()
            return
        }
        #expect(s.bridge.projection?.rules.isEmpty == true)
        await s.close()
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

        let s = try Setup()
        s.rules = [
            PresenterTestWire.ruleRow(computer: s.computer, rule: Rule(id: "ask-1", action: .deny, host: "api.anthropic.com", tool: .any)),
            PresenterTestWire.ruleRow(computer: s.computer, rule: Rule(id: "ask-2", action: .deny, host: "api.anthropic.com", tool: .equals("web_fetch_20250910"))),
            PresenterTestWire.ruleRow(computer: s.computer, rule: Rule(id: "ask-3", action: .deny, host: "registry.npmjs.org", tool: .none)),
        ]
        s.stage()
        let rules = try #require(s.bridge.projection?.rules)
        #expect(rules.first { $0.rule.id == "ask-1" }?.rule.tool == .any, "every tool on the host")
        #expect(rules.first { $0.rule.id == "ask-2" }?.rule.tool == .equals("web_fetch_20250910"), "that one tool")
        #expect(rules.first { $0.rule.id == "ask-3" }?.rule.tool == ToolMatch.none, "every request to the host")
        await s.close()
    }
}

/// Each held line of `Fixtures/scenarios.json` (`asks-unlisted`) is a line of an ask in the
/// engine's own words.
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
        let url = try #require(Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"))
        let all = try JSONDecoder().decode(Scenarios.self, from: Data(contentsOf: url)).scenarios
        let scenario = try #require(all.first { $0.id == "asks-unlisted" })
        #expect(scenario.networkMode == NetworkMode.limited.rawValue && scenario.askUnlisted == true)
        let lines = try #require(scenario.lines)
        let rows = try lines.map { l in
            try RavineJSON.decoder().decode(AskLineRow.self, from: PresenterTestWire.askLine(
                computer: 1, fingerprint: String(repeating: "0", count: 64), line: l.line, host: l.host, port: l.port,
                method: l.method, path: l.path, status: try #require(AskLineStatus(rawValue: l.status)),
                copies: l.copies, revision: scenario.askRevision ?? 0).json())
        }
        // A burst, a connection held whole, and a line that ended unanswered: each still waits.
        #expect(rows.contains { $0.copies > 1 && $0.port == 0 })
        #expect(rows.contains { $0.port != 0 })
        #expect(rows.contains { $0.status == .notAnswered })
        #expect(rows.allSatisfy { $0.awaitsAnswer })
    }
}
