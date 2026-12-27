import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

// What Boundary's host list shows and takes back when a rule decides a host, not only the list:
// the answers Allow & add and Always deny each add such a rule.

@Suite(.serialized) @MainActor struct BoundaryHostRowsTests {
    private static let history = PresenterTestWire.historyHex(1)
    private static let computerId: UInt64 = 1

    private func stage(
        _ h: PresenterHarness,
        hosts: [String] = [],
        readHosts: [String] = [],
        rules: [Rule] = [],
        secrets: [JSONValue] = [],
        attachments: [JSONValue] = [],
        underWay: [JSONValue] = [],
        ended: [JSONValue] = [],
        sequences: [JSONValue] = []
    ) {
        h.stageProjection(PresenterTestWire.projection(
            history: Self.history,
            computers: [PresenterTestWire.computerRow(
                id: Self.computerId, name: "dev", state: .running, networkMode: .limited,
                hosts: hosts, readHosts: readHosts)],
            secrets: secrets,
            attachments: attachments,
            rules: rules.map { PresenterTestWire.ruleRow(computer: Self.computerId, rule: $0) }),
            sync: false)
        h.backend.stageActions(.members([
            "v": .int(10),
            "under_way": .array(underWay),
            "ended": .array(ended),
            "sequences": .array(sequences),
            "imports": .array([]),
            "failed": .array([]),
            "jobs": .array([]),
        ]))
        h.sync()
    }

    private func rows(_ h: PresenterHarness, _ c: UInt64 = computerId) throws -> [BoundaryHostRow] {
        let p = try #require(h.bridge.projection)
        return BoundaryHostRow.rows(of: try #require(p.computer(c)), rules: p.rules)
    }

    /// The hosts Boundary offers to allow, of the computer's lists as the engine reads them.
    private func seen(_ h: PresenterHarness, _ c: UInt64, _ hosts: [String]) throws -> [String] {
        BoundarySeenHost.build(
            lists: HostLists(allowed: [], read: [], seen: hosts, denied: []), lines: [],
            allowed: try rows(h, c).map(\.host)).map(\.host)
    }

    /// A request let in with Allow & add: its host is in the list, is not offered again, and its x
    /// leaves nothing that lets it through.
    @Test func aHostLetInByAllowAndAddIsListedAndTakenBack() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        let allowRule = Rule(id: "allow-npm", action: .allow, host: "registry.npmjs.org")
        stage(h, hosts: [], rules: [allowRule])

        #expect(try rows(h, c).map(\.host) == ["registry.npmjs.org"])
        #expect(try rows(h, c).allSatisfy(\.isAllowed))
        #expect(try seen(h, c, ["registry.npmjs.org", "pypi.org"]) == ["pypi.org"])

        // Allowed once more in Boundary, it is let through twice: one x takes both back.
        stage(h, hosts: ["registry.npmjs.org"], rules: [allowRule])
        let row = try #require(try rows(h, c).first)
        #expect(row.onList && row.allowRules.count == 1)
        let steps = row.revoke(computer: c)
        #expect(steps.map(\.engineCall) == [
            UserAction.revokeHost(computer: c, host: "registry.npmjs.org").engineCall,
            UserAction.removeServiceRule(computer: c, id: "allow-npm").engineCall,
        ])

        let revoke = h.bridge.send(inOrder: steps, window: h.window, history: Self.history)
        guard case .started(let seqId) = revoke else {
            Issue.record("expected sequence to start, got \(revoke)")
            await h.close()
            return
        }
        let sent = try #require(h.backend.recordedActions.last)
        #expect(sent.kind == "sequence")
        #expect(sent.data?.items.compactMap(UserAction.init(engineCall:)).map(\.engineCall) == steps.map(\.engineCall))

        stage(h, hosts: [], rules: [], sequences: [.members([
            "id": .uint(seqId.value), "steps": .uint(2), "at": .uint(2), "action": .uint(0), "state": .string("done"),
        ])])
        #expect(h.bridge.sequence(seqId)?.state == .done)
        #expect(try rows(h, c).isEmpty)
        let p = try #require(h.bridge.projection)
        #expect(p.rules.isEmpty && p.computer(c)?.hosts.isEmpty == true, "\(p.rules)")
        await h.close()
    }

    /// Always deny of a host, then Allow of it by its name: every request to it is still refused, so
    /// its row says so, "Seen" does not offer Allow for it, and its x takes the rule back.
    @Test func aHostAlwaysDeniedSaysSoAndIsUndoneThere() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        let denyRule = Rule(id: "deny-pw", action: .deny, host: "cdn.playwright.dev")
        stage(h, hosts: [], rules: [denyRule])

        var row = try #require(try rows(h, c).first)
        #expect(row.host == "cdn.playwright.dev" && row.isDenied && !row.isAllowed)
        #expect(try seen(h, c, ["cdn.playwright.dev"]).isEmpty, "Allow there would list it and let nothing through")

        stage(h, hosts: ["cdn.playwright.dev"], rules: [denyRule])
        row = try #require(try rows(h, c).first)
        #expect(row.isDenied && row.onList)
        let steps = row.revoke(computer: c)
        #expect(steps.map(\.engineCall) == [UserAction.removeServiceRule(computer: c, id: "deny-pw").engineCall])

        let undo = h.bridge.send(inOrder: steps, window: h.window, history: Self.history)
        guard case .started(let seqId) = undo else {
            Issue.record("expected sequence to start, got \(undo)")
            await h.close()
            return
        }
        #expect(h.backend.recordedActions.last?.data?.items.compactMap(UserAction.init(engineCall:)).map(\.engineCall) == steps.map(\.engineCall))

        stage(h, hosts: ["cdn.playwright.dev"], rules: [], sequences: [.members([
            "id": .uint(seqId.value), "steps": .uint(1), "at": .uint(1), "action": .uint(0), "state": .string("done"),
        ])])
        #expect(h.bridge.sequence(seqId)?.state == .done)
        #expect(h.bridge.projection?.rules.isEmpty == true)
        row = try #require(try rows(h, c).first)
        #expect(!row.isDenied && row.isAllowed, "what let it through before is as it was")
        await h.close()
    }

    /// Always deny of a model call held for its tool denies that tool alone: the tool has a row of its
    /// own to take it back, and its host is neither allowed nor denied.
    @Test func aToolAlwaysDeniedHasARowThatTakesItBack() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        let toolDeny = Rule(id: "deny-tool", action: .deny, host: "api.anthropic.com", tool: .equals("web_search_20250305"))
        stage(h, rules: [toolDeny])

        let denies = { BoundaryRuleRow.rows(of: c, rules: h.bridge.projection?.rules ?? []) }
        #expect(denies().map(\.rule.host) == ["api.anthropic.com"] && denies().map(\.what) == ["web_search_20250305"])
        #expect(try rows(h, c).isEmpty)

        _ = h.bridge.send(.removeServiceRule(computer: c, id: try #require(denies().first).rule.id), window: h.window, history: Self.history)
        #expect(h.backend.recordedActions.last?.data.flatMap(UserAction.init(engineCall:))?.engineCall
            == UserAction.removeServiceRule(computer: c, id: "deny-tool").engineCall)
        stage(h, rules: [])
        #expect(denies().isEmpty)
        await h.close()
    }

    /// The x of a host shows its work from the click until the last step ended, and a step refused
    /// says why beside the row, which stays: the host is still let through.
    @Test func aRevokeInTwoStepsStaysBusyAndSaysWhatStoppedIt() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        let allowRule = Rule(id: "allow-npm", action: .allow, host: "registry.npmjs.org")
        stage(h, hosts: ["registry.npmjs.org"], rules: [allowRule])

        let steps = try #require(try rows(h, c).first).revoke(computer: c)
        try #require(steps.count == 2)
        #expect(!h.bridge.isUnderWay(anyOf: steps) && h.bridge.lastProblem(of: steps) == nil)
        let sent = h.bridge.send(inOrder: steps, window: h.window, history: Self.history)
        guard case .started(let seqId) = sent else {
            Issue.record("expected sequence to start, got \(sent)")
            await h.close()
            return
        }

        // First step running: the sequence holds the whole revoke busy (even checking `[steps[1]]` with `sequence: sent`).
        stage(
            h, hosts: ["registry.npmjs.org"], rules: [allowRule],
            underWay: [.members(["id": .uint(10), "call": steps[0].engineCall, "phase": .string("accepted"), "op": .uint(1)])],
            sequences: [.members([
                "id": .uint(seqId.value), "steps": .uint(2), "at": .uint(0), "action": .uint(10), "state": .string("running"),
            ])])
        #expect(h.bridge.isUnderWay(anyOf: [steps[1]], sequence: sent), "the second step waits for the first")

        // First step fails: sequence stops and `lastProblem(of: steps)` reports why, while host stays allowed.
        stage(
            h, hosts: ["registry.npmjs.org"], rules: [allowRule],
            ended: [.members([
                "id": .uint(10), "call": steps[0].engineCall, "phase": .string("accepted"),
                "end": .string("failed"), "code": .int(Int64(RavineErrorCode.driverFailed.rawCode)), "is_past": .bool(false),
            ])],
            sequences: [.members([
                "id": .uint(seqId.value), "steps": .uint(2), "at": .uint(0), "action": .uint(10), "state": .string("stopped"),
            ])])
        #expect(h.bridge.sequence(seqId)?.state == .stopped)
        #expect(!h.bridge.isUnderWay(anyOf: steps, sequence: sent) && h.bridge.lastProblem(of: steps) != nil)
        #expect(try rows(h, c).map(\.host) == ["registry.npmjs.org"])
        await h.close()
    }

    /// A rule that decides less than its whole host does not make the host allowed: it has a row of its
    /// own, so that Boundary never says that nothing is reached while such a rule lets a request through.
    @Test func aRuleOfAServiceAToolOrAPathListsNoHost() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        stage(h, rules: [
            Rule(id: "path", action: .allow, host: "api.example.com", path: "/v1"),
            Rule(id: "method", action: .allow, host: "api.example.com", method: "GET"),
            Rule(id: "tool", action: .allow, host: "api.example.com", tool: .any),
            Rule(id: "hold", action: .hold, host: "api.example.com"),
            Rule(id: "service", action: .allow, host: "", service: 11434),
        ])
        #expect(h.bridge.projection?.rules.count == 5)
        #expect(try rows(h, c).isEmpty)
        let shown = BoundaryRuleRow.rows(of: c, rules: h.bridge.projection?.rules ?? [])
        #expect(shown.map(\.what) == ["", "/v1", "GET", "every tool"] && shown.map(\.id) == ["hold", "path", "method", "tool"])
        await h.close()
    }

    /// Attach with "Read traffic on" ticked, while the switch of that host is still turning: the first
    /// step finds the switch's action under way, nothing is attached, and the form says why.
    @Test func aFormStoppedByAnotherControlSaysSo() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        let readStep = UserAction.readHost(computer: c, host: "api.openai.com")
        stage(h, underWay: [.members(["id": .uint(4), "call": readStep.engineCall, "phase": .string("accepted"), "op": .uint(1)])])
        let sent = h.bridge.send(
            inOrder: [readStep, .attachSecret(secret: 1, computer: c, envVar: "OPENAI_API_KEY")],
            window: h.window, history: Self.history)
        guard case .started(let seqId) = sent else {
            Issue.record("expected sequence submission, got \(sent)")
            await h.close()
            return
        }
        // Presenter stops the sequence at step 0 with `.operationUnderWay` because another control holds the host key.
        stage(
            h,
            underWay: [.members(["id": .uint(4), "call": readStep.engineCall, "phase": .string("accepted"), "op": .uint(1)])],
            sequences: [.members([
                "id": .uint(seqId.value), "steps": .uint(2), "at": .uint(0), "action": .uint(0),
                "state": .string("stopped"), "code": .int(Int64(RavineErrorCode.operationUnderWay.rawCode)),
            ])])
        #expect(h.bridge.sequence(seqId)?.state == .stopped)
        #expect(h.bridge.text(of: sent)
            == "Another action is still running on this computer. Wait for it to finish, then try again.")
        await h.close()
    }

    /// A host let in with Allow & add is not one that "limited mode refuses": attaching a secret of it
    /// asks for no more than reading it.
    @Test func attachingASecretAsksForNoHostARuleLetsThrough() async throws {
        let h = try PresenterHarness()
        let c = Self.computerId
        let allowRule = Rule(id: "allow-gh", action: .allow, host: "api.github.com")
        let secretJSON = PresenterTestWire.secretRow(id: 1, name: "github", hosts: ["api.github.com", "uploads.github.com"])
        stage(h, rules: [allowRule], secrets: [secretJSON])

        let p = try #require(h.bridge.projection)
        let secret = try RavineJSON.decoder().decode(SecretRow.self, from: secretJSON.json())
        let needs = AttachNeeds(secret: secret, computer: try #require(p.computer(c)), rules: p.rules)
        #expect(needs.allow == ["uploads.github.com"] && needs.read == ["api.github.com", "uploads.github.com"])

        // What is sent asks the presenter to attach with allow=true, read=false (so only the missing host is added).
        let sent = h.bridge.sendAttach(
            secret: secret.id, computer: c, envVar: "GITHUB_KEY", allow: true, read: false,
            window: h.window, history: Self.history)
        guard case .started = sent else {
            Issue.record("expected attach to start, got \(sent)")
            await h.close()
            return
        }
        let recorded = try #require(h.backend.recordedActions.last)
        #expect(recorded.kind == "attach")
        #expect(recorded.data?["secret"]?.uint64Value == 1)
        #expect(recorded.data?["computer"]?.uint64Value == c)
        #expect(recorded.data?["env_var"] == .string("GITHUB_KEY"))
        #expect(recorded.data?["allows_hosts"] == .bool(true))
        #expect(recorded.data?["reads_hosts"] == .bool(false))
        await h.close()
    }

    /// The variable the Secrets panel suggests is one the engine takes, whatever the secret is called.
    @Test func aSuggestedVariableIsOneTheEngineTakes() {
        #expect(SecretsDock.envVar(named: "stripe") == "STRIPE_KEY")
        #expect(SecretsDock.envVar(named: "1password") == "_1PASSWORD_KEY")
        #expect(SecretsDock.envVar(named: "anthropic-key") == "ANTHROPIC_KEY")
        #expect(SecretsDock.envVar(named: "openai_api_key") == "OPENAI_API_KEY")
        #expect(SecretsDock.envVar(named: "github-token") == "GITHUB_TOKEN")
        #expect(SecretsDock.envVar(named: "webhook-secret") == "WEBHOOK_SECRET")
        #expect(SecretsDock.envVar(named: "db-password") == "DB_PASSWORD")
        for name in ["", "é", "3d", "a b-c", "-key", String(repeating: "x", count: 200), String(repeating: "x", count: 200) + "-key"] {
            #expect(TextKind.envVar.takes(SecretsDock.envVar(named: name)), "\(name)")
        }
    }
}
