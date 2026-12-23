import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

// What Boundary's host list shows and takes back when a rule decides a host, not only the list:
// the answers Allow & add and Always deny each add such a rule.

@Suite(.serialized) @MainActor struct BoundaryHostRowsTests {
    private func rows(_ h: Harness, _ c: UInt64) throws -> [BoundaryHostRow] {
        let p = try #require(h.store.projection)
        return BoundaryHostRow.rows(of: try #require(p.computer(c)), rules: p.rules)
    }

    /// The hosts Boundary offers to allow, of the computer's lists as the engine reads them.
    private func seen(_ h: Harness, _ c: UInt64, _ hosts: [String]) throws -> [String] {
        BoundarySeenHost.build(
            lists: HostLists(allowed: [], read: [], seen: hosts, denied: []), lines: [],
            allowed: try rows(h, c).map(\.host)).map(\.host)
    }

    private func answer(_ h: Harness, _ c: UInt64, host: String, tool: String = "", _ action: AskAction) async throws {
        let line = try #require(h.engine.holdRequest(c, host: host, rule: tool.isEmpty ? "" : "hold-tools", tool: tool))
        try await h.converge("held")
        let row = try #require(h.store.projection?.askLines.first { $0.line == line })
        await h.store.submitAnswered(
            .answerAsk(
                computer: c, fingerprint: row.fingerprint, line: line, action: action,
                revision: try #require(h.store.projection?.computer(c)).askRevision))
        try await h.converge("answered")
    }

    /// A request let in with Allow & add: its host is in the list, is not offered again, and its x
    /// leaves nothing that lets it through.
    @Test func aHostLetInByAllowAndAddIsListedAndTakenBack() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        h.engine.autoFinish = true
        try await answer(h, c, host: "registry.npmjs.org", .allowAndAdd)

        #expect(try rows(h, c).map(\.host) == ["registry.npmjs.org"])
        #expect(try rows(h, c).allSatisfy(\.isAllowed))
        #expect(try seen(h, c, ["registry.npmjs.org", "pypi.org"]) == ["pypi.org"])

        // Allowed once more in Boundary, it is let through twice: one x takes both back.
        await h.store.submitAnswered(.allowHost(computer: c, host: "registry.npmjs.org"))
        try await h.converge("allowed")
        let row = try #require(try rows(h, c).first)
        #expect(row.onList && row.allowRules.count == 1)
        let revoke = h.store.submitInOrder(row.revoke(computer: c))
        try await h.eventually("revoked") { h.store.sequences[revoke]?.isDone == true }
        try await h.converge("revoked")
        #expect(try rows(h, c).isEmpty)
        let p = try #require(h.store.projection)
        #expect(p.rules.isEmpty && p.computer(c)?.hosts.isEmpty == true, "\(p.rules)")
        h.checkConverged()
        await h.stop()
    }

    /// Always deny of a host, then Allow of it by its name: every request to it is still refused, so
    /// its row says so, "Seen" does not offer Allow for it, and its x takes the rule back.
    @Test func aHostAlwaysDeniedSaysSoAndIsUndoneThere() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        h.engine.autoFinish = true
        try await answer(h, c, host: "cdn.playwright.dev", .alwaysDeny)

        var row = try #require(try rows(h, c).first)
        #expect(row.host == "cdn.playwright.dev" && row.isDenied && !row.isAllowed)
        #expect(try seen(h, c, ["cdn.playwright.dev"]).isEmpty, "Allow there would list it and let nothing through")

        await h.store.submitAnswered(.allowHost(computer: c, host: "cdn.playwright.dev"))
        try await h.converge("allowed")
        row = try #require(try rows(h, c).first)
        #expect(row.isDenied && row.onList)

        let undo = h.store.submitInOrder(row.revoke(computer: c))
        try await h.eventually("undone") { h.store.sequences[undo]?.isDone == true }
        try await h.converge("undone")
        #expect(h.store.projection?.rules.isEmpty == true)
        row = try #require(try rows(h, c).first)
        #expect(!row.isDenied && row.isAllowed, "what let it through before is as it was")
        await h.stop()
    }

    /// Always deny of a model call held for its tool denies that tool alone: the tool has a row of its
    /// own to take it back, and its host is neither allowed nor denied.
    @Test func aToolAlwaysDeniedHasARowThatTakesItBack() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        h.engine.autoFinish = true
        try await answer(h, c, host: "api.anthropic.com", tool: "web_search_20250305", .alwaysDeny)
        let denies = { BoundaryRuleRow.rows(of: c, rules: h.store.projection?.rules ?? []) }
        #expect(denies().map(\.rule.host) == ["api.anthropic.com"] && denies().map(\.what) == ["web_search_20250305"])
        #expect(try rows(h, c).isEmpty)
        await h.store.submitAnswered(.removeServiceRule(computer: c, id: try #require(denies().first).rule.id))
        try await h.converge("removed")
        #expect(denies().isEmpty)
        await h.stop()
    }

    /// The x of a host shows its work from the click until the last step ended, and a step refused
    /// says why beside the row, which stays: the host is still let through.
    @Test func aRevokeInTwoStepsStaysBusyAndSaysWhatStoppedIt() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        h.engine.autoFinish = true
        try await answer(h, c, host: "registry.npmjs.org", .allowAndAdd)
        await h.store.submitAnswered(.allowHost(computer: c, host: "registry.npmjs.org"))
        try await h.converge("allowed")
        h.engine.autoFinish = false

        let steps = try #require(try rows(h, c).first).revoke(computer: c)
        try #require(steps.count == 2)
        #expect(!h.store.isUnderWay(anyOf: steps) && h.store.lastProblem(of: steps) == nil)
        let sent = h.store.submitInOrder(steps)
        #expect(h.store.isUnderWay(anyOf: [steps[1]]), "the second step waits for the first")
        try await h.eventually("first step taken") { !h.engine.runningOps.isEmpty }
        h.engine.finishAll(outcome: .failed(.driverFailed))
        try await h.eventually("stopped") { h.store.sequences[sent]?.isBusy == false }
        #expect(!h.store.isUnderWay(anyOf: steps) && h.store.lastProblem(of: steps) != nil)
        #expect(try rows(h, c).map(\.host) == ["registry.npmjs.org"])
        await h.stop()
    }

    /// A rule that decides less than its whole host does not make the host allowed: it has a row of its
    /// own, so that Boundary never says that nothing is reached while such a rule lets a request through.
    @Test func aRuleOfAServiceAToolOrAPathListsNoHost() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        h.engine.autoFinish = true
        for rule in [
            Rule(id: "path", action: .allow, host: "api.example.com", path: "/v1"),
            Rule(id: "method", action: .allow, host: "api.example.com", method: "GET"),
            Rule(id: "tool", action: .allow, host: "api.example.com", tool: .any),
            Rule(id: "hold", action: .hold, host: "api.example.com"),
            Rule(id: "service", action: .allow, host: "", service: 11434),
        ] {
            await h.store.submitAnswered(.addServiceRule(computer: c, rule: rule))
            try await h.converge(rule.id)
        }
        #expect(h.store.projection?.rules.count == 5)
        #expect(try rows(h, c).isEmpty)
        let shown = BoundaryRuleRow.rows(of: c, rules: h.store.projection?.rules ?? [])
        #expect(shown.map(\.what) == ["", "/v1", "GET", "every tool"] && shown.map(\.id) == ["hold", "path", "method", "tool"])
        await h.stop()
    }

    /// Attach with "Read traffic on" ticked, while the switch of that host is still turning: the first
    /// step finds the switch's action under way, nothing is attached, and the form says why.
    @Test func aFormStoppedByAnotherControlSaysSo() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        await h.store.submitAnswered(.readHost(computer: c, host: "api.openai.com"))
        let sent = h.store.submitInOrder([
            .readHost(computer: c, host: "api.openai.com"), .attachSecret(secret: 1, computer: c, envVar: "OPENAI_API_KEY"),
        ])
        #expect(h.store.sequences[sent]?.isBusy == false)
        #expect(h.store.text(of: h.store.sequences[sent])
            == "Another action is still running on this computer. Wait for it to finish, then try again.")
        h.engine.finishAll()
        await h.stop()
    }

    /// A host let in with Allow & add is not one that "limited mode refuses": attaching a secret of it
    /// asks for no more than reading it.
    @Test func attachingASecretAsksForNoHostARuleLetsThrough() async throws {
        let h = Harness()
        try await h.start()
        let c = try await h.setUpComputer(mode: .limited)
        h.engine.autoFinish = true
        try await answer(h, c, host: "api.github.com", .allowAndAdd)
        let p = try #require(h.store.projection)
        let secret = Wire.decode(SecretRow.self, ["id": 1, "name": "github", "hosts": ["api.github.com", "uploads.github.com"]] as [String: Any])
        let needs = AttachNeeds(secret: secret, computer: try #require(p.computer(c)), rules: p.rules)
        #expect(needs.allow == ["uploads.github.com"] && needs.read == ["api.github.com", "uploads.github.com"])

        // What is sent is what the form named: the other host is not put on the list too.
        await h.store.submitAnswered(.addSecret(name: "github", allowedHosts: secret.hosts, value: SecretBytes(copying: Array("v".utf8))))
        try await h.converge("the secret")
        let id = try #require(h.store.projection?.secrets.first { $0.name == "github" }?.id)
        let sent = h.store.submitAttach(secret: id, computer: c, envVar: "GITHUB_KEY", allow: true, read: false)
        try await h.eventually("attached") { h.store.sequences[sent]?.isDone == true }
        try await h.converge("attached")
        #expect(h.store.projection?.computer(c)?.hosts == ["uploads.github.com"])
        await h.stop()
    }

    /// The variable the Secrets panel suggests is one the engine takes, whatever the secret is called.
    @Test func aSuggestedVariableIsOneTheEngineTakes() {
        #expect(SecretRowView.envVar(named: "stripe") == "STRIPE_KEY")
        #expect(SecretRowView.envVar(named: "1password") == "_1PASSWORD_KEY")
        for name in ["", "é", "3d", "a b-c", String(repeating: "x", count: 200)] {
            #expect(AttachNeeds.validEnvVar(SecretRowView.envVar(named: name)), "\(name)")
        }
    }
}
