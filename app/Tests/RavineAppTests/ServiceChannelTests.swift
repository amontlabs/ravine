import Foundation
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

// The channel a computer is granted to a port of your Mac (`host-service-channel`): what you type
// for it, how its rules read, what the dock shows of it, and how it is granted, revoked and
// answered through `PresenterBridge`.

// MARK: - What is typed

@Suite struct ServicePortAndLabelTests {
    @Test func aPortIsAWholeNumberFrom1024To65535() {
        #expect(ServicePort.parse("11434") == 11434)
        #expect(ServicePort.parse(" 1024 ") == 1024)
        #expect(ServicePort.parse("65535") == 65535)
        for bad in ["", "80", "1023", "0", "65536", "-1", "11434x", "1.5", "0x2c", "١٢٣٤"] {
            #expect(ServicePort.parse(bad) == nil, "\(bad)")
        }
    }

    @Test func aNameStartsWithALetterAndHoldsLowerCaseDigitsAndDashes() {
        for good in ["ollama", "lm-studio", "a", "notes-api2", String(repeating: "a", count: 32)] {
            #expect(ServiceName.isValid(good), "\(good)")
        }
        for bad in ["", "Ollama", "1ollama", "-a", "a b", "a_b", "é", String(repeating: "a", count: 33)] {
            #expect(!ServiceName.isValid(bad), "\(bad)")
        }
    }

    /// A suggestion from what was typed is always a name, or nothing.
    @Test func aSuggestedNameIsAlwaysValidOrEmpty() {
        #expect(ServiceName.suggested(from: "LM Studio") == "lm-studio")
        #expect(ServiceName.suggested(from: "  9lives ") == "lives")
        #expect(ServiceName.suggested(from: "123") == "")
        for text in ["Ollama!", "a--b", String(repeating: "x", count: 80), "über", "", "---",
            // The mark before the next word is where the length ends.
            String(repeating: "x", count: 31) + " y", String(repeating: "x", count: 30) + " y"] {
            let s = ServiceName.suggested(from: text)
            #expect(s.isEmpty || ServiceName.isValid(s), "\(text) -> \(s)")
        }
    }
}

// MARK: - A rule as it is written

@Suite struct ServiceRuleDraftTests {
    private func draft(
        action: RuleAction = .allow, method: String = "", path: String = "", key: String = "", op: FieldOp = .equals,
        values: [String] = []
    ) -> ServiceRuleDraft {
        var d = ServiceRuleDraft()
        d.action = action
        d.method = method
        d.path = path
        d.fieldKey = key
        d.fieldOp = op
        d.fieldValues = values
        return d
    }

    @Test func aRuleNamesAMethodAPathOrAFieldAndIsForOnePort() throws {
        let rule = try #require(draft(method: "POST", path: "/api/chat", key: "model", op: .prefix, values: ["llama3:", "qwen3:"]).rule(port: 11434))
        #expect(rule.service == 11434 && rule.host.isEmpty && rule.tool == .none && rule.isServiceRule)
        #expect(rule.method == "POST" && rule.path == "/api/chat")
        #expect(rule.field == FieldMatch(key: "model", op: .prefix, values: ["llama3:", "qwen3:"]))
        #expect(rule.id.hasPrefix("service-11434-") && !rule.id.hasPrefix("ask-"))
        #expect(!rule.isAllCalls)
    }

    /// A rule that names nothing would let every call through: it is never made from the form, and
    /// the warning is the way to All calls.
    @Test func aDraftThatNamesNothingIsNeverAnAllCallsRule() {
        #expect(draft().rule(port: 8787) == nil)
        #expect(draft().problem?.contains("All calls") == true)
        // Contrast: the rule All calls adds is one, and a field alone is not.
        #expect(ServiceRuleText.allCallsRule(port: 8787).isAllCalls)
        let fieldOnly = draft(key: "model", values: ["x"]).rule(port: 8787)
        #expect(fieldOnly != nil && fieldOnly?.isAllCalls == false)
        // A path is how the calls start: `/` alone lets every call through, and names none either.
        #expect(draft(path: "/").rule(port: 8787) == nil && draft(path: "/").problem == draft().problem)
        #expect(Rule(id: "cli", action: .allow, host: "", path: "/", service: 8787).isAllCalls)
        #expect(!Rule(id: "cli", action: .allow, host: "", method: "GET", path: "/", service: 8787).isAllCalls)
        #expect(ServiceRuleText.callsPhrase(method: "", path: "/", field: nil) == "all calls")
        #expect(ServiceRuleText.callsPhrase(method: "GET", path: "/", field: nil) == "GET")
        #expect(draft(action: .deny, path: "/").rule(port: 8787)?.isAllCalls == false, "denying every call is a rule")
        // Whatever a draft names, the rule it makes is not All calls.
        for method in ["", "GET"] {
            for path in ["", "/", "//", "/a"] {
                for key in ["", "k"] {
                    if let rule = draft(method: method, path: path, key: key, values: key.isEmpty ? [] : ["v"]).rule(port: 2000) {
                        #expect(!rule.isAllCalls, "\(method) \(path) \(key)")
                    }
                }
            }
        }
    }

    @Test func eachMistakeIsNamedInWords() {
        for method in ["get", String(repeating: "A", count: 17)] {
            #expect(draft(method: method).problem == "A method is 1 to 16 capital letters, such as GET or POST.")
        }
        #expect(draft(path: "api/tags").problem?.contains("starts with /") == true)
        #expect(draft(key: "model").problem?.contains("1 to 8 values") == true)
        #expect(draft(key: "model", values: Array(repeating: "x", count: 9)).problem?.contains("1 to 8 values") == true)
        #expect(draft(key: "mo\"del", values: ["x"]).problem?.contains("no quote or backslash") == true)
        #expect(draft(key: "model", values: ["a\\b"]).problem?.contains("no quote or backslash") == true)
        #expect(draft(key: "model", values: [String(repeating: "x", count: 65)]).problem?.contains("visible characters") == true)
        #expect(draft(values: ["x"]).problem?.contains("Name the field") == true)
        #expect(draft(method: "GET").problem == nil)
    }

    /// A path the engine takes in no rule is refused before it is sent: one a host may read as another,
    /// one no request holds, or one too long.
    @Test func aPathTheEngineRefusesIsNamedInWords() {
        for path in ["/a/../b", "/a/./b", "/a/%2e%2E/b", "/a%2Fb", "/a%5cb", "/a;b", "/a?b", "/a#b", "/a%zz", "/a\"b", "/a\\b",
                     "/" + String(repeating: "a", count: 256)] {
            #expect(draft(path: path).problem != nil && draft(path: path).rule(port: 2000) == nil, "\(path)")
        }
        for path in ["/api/tags", "/a..b", "/.well-known/x", "/a%20b", "/" + String(repeating: "a", count: 255)] {
            #expect(draft(path: path).problem == nil, "\(path)")
        }
    }

    /// The same rule is the same id, so adding it twice is refused as taken; another rule is another id.
    @Test func theIdComesFromWhatTheRuleNames() throws {
        let a = try #require(draft(method: "GET", path: "/api/tags").rule(port: 11434))
        let b = try #require(draft(method: "GET", path: "/api/tags").rule(port: 11434))
        let c = try #require(draft(method: "GET", path: "/api/version").rule(port: 11434))
        let d = try #require(draft(action: .deny, method: "GET", path: "/api/tags").rule(port: 11434))
        #expect(a.id == b.id && a.id != c.id && a.id != d.id)
        #expect(a.id.utf8.count <= 64 && a.id.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d })
    }

    @Test func aRuleReadsAsTheCallsItNames() throws {
        #expect(ServiceRuleText.callsPhrase(ServiceRuleText.allCallsRule(port: 1)) == "all calls")
        #expect(ServiceRuleText.callsPhrase(Rule(id: "a", action: .allow, host: "", method: "GET", path: "/api/tags", service: 1)) == "GET /api/tags")
        let withField = Rule(
            id: "b", action: .allow, host: "", method: "POST", path: "/api/chat", service: 1,
            field: FieldMatch(key: "model", op: .prefix, values: ["llama3:", "qwen3:"]))
        #expect(ServiceRuleText.callsPhrase(withField) == "POST /api/chat when model starts with llama3: or qwen3:")
    }
}

// MARK: - What the row and the rules say

@Suite struct ServiceViewTests {
    private func row(_ id: UInt64, services: [(UInt16, String, UInt64)]) throws -> ComputerRow {
        let raw = PresenterTestWire.computerRow(
            id: id, name: "dev-box", state: .running, networkMode: .closed,
            services: services.map { ServiceGrant(port: $0.0, name: $0.1, grant: $0.2) })
        return try RavineJSON.decoder().decode(ComputerRow.self, from: raw.json())
    }

    @Test func eachGrantCountsTheRulesOfItsOwnPortAndComputer() throws {
        func ruleRow(_ computer: UInt64, _ id: String, _ action: RuleAction, host: String = "", method: String = "", path: String = "", service: UInt16 = 0) throws -> RuleRow {
            let raw = PresenterTestWire.ruleRow(
                computer: computer,
                rule: Rule(id: id, action: action, host: host, method: method, path: path, service: service))
            return try RavineJSON.decoder().decode(RuleRow.self, from: raw.json())
        }
        let rows = [
            try ruleRow(1, "a", .allow, method: "GET", service: 11434),
            try ruleRow(1, "b", .deny, path: "/api/pull", service: 11434),
            try ruleRow(1, "c", .allow, service: 8787),
            // Another computer's, and a rule on the network: neither is this service's.
            try ruleRow(2, "d", .allow, service: 11434),
            try ruleRow(1, "e", .allow, host: "11434.example"),
        ]
        let views = ServiceView.of(
            computer: try row(1, services: [(8787, "notes-api", 9), (11434, "ollama", 5), (1234, "lm-studio", 8)]), rules: rows)
        // By port, whatever the order of the grants.
        #expect(views.map(\.grant.port) == [1234, 8787, 11434])
        #expect(views.map(\.rulesCount) == [0, 1, 2])
        #expect(views.map(\.allCalls) == [false, true, false])
        #expect(views[1].limitingRules.isEmpty && views[2].limitingRules.count == 2)
        #expect(views[0].grant.address == "127.0.0.1:1234")
    }

    @Test func aComputerWithNoGrantHasNoService() throws {
        #expect(ServiceView.of(computer: try row(1, services: []), rules: []).isEmpty)
    }
}

// MARK: - The actions

@Suite struct ServiceActionTests {
    @Test func grantingAndRevokingAreOneAtATimePerPort() {
        let grant = UserAction.grantService(computer: 1, port: 11434, name: "ollama")
        let revoke = UserAction.revokeService(computer: 1, port: 11434)
        #expect(grant.key == .service(computer: 1, port: 11434) && revoke.key == grant.key)
        #expect(UserAction.revokeService(computer: 1, port: 1234).key != grant.key)
        #expect(UserAction.revokeService(computer: 2, port: 11434).key != grant.key)
        #expect(grant.key.computer == 1 && grant.key.subject == "port 11434")
        #expect(grant.kind == .grantService && revoke.kind == .revokeService)
        #expect(grant.namesByNumber && revoke.namesByNumber)
        #expect(!grant.kind.isDestructive && !revoke.kind.isDestructive)
    }

    @Test func aRuleIsAddedAndRemovedByItsId() {
        let rule = ServiceRuleText.allCallsRule(port: 8787)
        let add = UserAction.addServiceRule(computer: 1, rule: rule)
        let remove = UserAction.removeServiceRule(computer: 1, id: rule.id)
        #expect(add.key == .serviceRule(computer: 1, id: rule.id) && remove.key == add.key)
        #expect(add.kind == .addServiceRule && remove.kind == .removeServiceRule)
        #expect(add.ghostIntent == .addServiceRule(rule) && remove.ghostIntent == .removeServiceRule(id: rule.id))
        #expect(rule.id == "service-8787-all")
    }

    @Test func everyNewKindHasItsWords() {
        for kind in [UserAction.Kind.grantService, .revokeService, .addServiceRule, .removeServiceRule] {
            #expect(!kind.title.isEmpty && !kind.progressText.isEmpty && kind.consequence == nil)
        }
        #expect(DesignCopy.Progress.grantService == UserAction.Kind.grantService.progressText)
        #expect(DesignCopy.Progress.revokeService == UserAction.Kind.revokeService.progressText)
        #expect(DesignCopy.Progress.addServiceRule == "Adding rule" && DesignCopy.Progress.removeServiceRule == "Removing rule")
    }

    @Test func theDockShowsAGrantAndARevokeUnderWayAsDashedRows() {
        let actions = [
            ActionUnderWay(
                id: ActionID(value: 1), key: .service(computer: 1, port: 11434), kind: .grantService, connectionId: 1, phase: .sending,
                intent: .grantService(port: 11434, name: "ollama")),
            ActionUnderWay(
                id: ActionID(value: 2), key: .service(computer: 1, port: 1234), kind: .revokeService, connectionId: 1, phase: .sending,
                intent: .revokeService(port: 1234)),
            // Another computer's, and a rule under way: neither is a row.
            ActionUnderWay(
                id: ActionID(value: 3), key: .service(computer: 2, port: 9999), kind: .grantService, connectionId: 1, phase: .sending,
                intent: .grantService(port: 9999, name: "other")),
            ActionUnderWay(
                id: ActionID(value: 4), key: .serviceRule(computer: 1, id: "service-1234-all"), kind: .addServiceRule, connectionId: 1,
                phase: .sending, intent: .addServiceRule(ServiceRuleText.allCallsRule(port: 1234))),
        ]
        let ghosts = BoundaryGhosts(actions: actions, computer: 1, ports: [])
        #expect(ghosts.granting == [.init(port: 11434, name: "ollama")])
        #expect(ghosts.revokingServices == [1234])
        #expect(ghosts.allowing.isEmpty && ghosts.revoking.isEmpty)
    }

    /// History tells a grant, and offers to revoke it while the grant is still in the row.
    @Test func historyTellsAGrantAndARevokeAndOffersToTakeTheGrantBack() throws {
        func record(_ seq: UInt64, _ kind: RavineEventKind, _ data: JSONValue) throws -> EventRecord {
            let raw = JSONValue.members([
                "seq": .uint(seq), "ends_input": .bool(true),
                "event": .members(["kind": .string(kind.rawValue), "data": data]),
            ])
            return try RavineJSON.decoder().decode(EventRecord.self, from: raw.json())
        }
        func projection(history: String, services: [ServiceGrant]) throws -> RavineProjection {
            let raw = PresenterTestWire.projection(
                history: history, seq: 4,
                computers: [PresenterTestWire.computerRow(id: 1, name: "dev-box", state: .stopped, networkMode: .closed, services: services)])
            return try RavineJSON.decoder().decode(RavineProjection.self, from: raw.json())
        }
        let h = PresenterTestWire.historyHex(1)
        let baseRecords = [
            try record(1, .computerAdded, .members([
                "computer": .uint(1), "name": .string("dev-box"),
                "state": .string(ComputerState.stopped.rawValue), "network_mode": .string(NetworkMode.closed.rawValue),
            ])),
            try record(2, .serviceGranted, .members([
                "computer": .uint(1),
                "grant": .members(["port": .uint(11434), "name": .string("ollama"), "grant": .uint(5)]),
            ])),
            try record(3, .serviceRevoked, .members(["computer": .uint(1), "port": .uint(1234)])),
            try record(4, .ruleAdded, PresenterTestWire.ruleRow(
                computer: 1,
                rule: Rule(id: "service-11434-1", action: .allow, host: "", method: "GET", path: "/api/tags", service: 11434))),
        ]
        let p = try projection(history: h, services: [ServiceGrant(port: 11434, name: "ollama", grant: 5)])
        let entries = Array(HistoryBuilder.build(recordItems: [], liveEvents: baseRecords, projection: p, names: [:]).reversed())
        #expect(entries[1].title == "Let dev-box reach port 11434 on this Mac, as ollama")
        #expect(entries[1].revert == HistoryRevertAction(history: h, call: .revokeService(computer: 1, port: 11434)))
        #expect(entries[1].revert?.action.kind == .revokeService)
        #expect(entries[2].title == "Took back port 1234 of this Mac from dev-box" && entries[2].revert == nil)
        #expect(entries[3].title == "Added a rule that allows GET /api/tags of port 11434 on this Mac for dev-box")
        // A server's computer reaches the server's ports, and is copied the server's files.
        func ask(_ seq: UInt64, _ status: AskLineStatus, _ answer: AskAction?) throws -> EventRecord {
            try record(seq, .askLine, PresenterTestWire.askLine(
                computer: 1, fingerprint: String(repeating: "0", count: 64), line: 3, host: "", port: 0,
                method: "POST", path: "/api/chat", status: status, answer: answer, service: 11434))
        }
        let serverRecords = baseRecords + [try ask(5, .held, nil), try ask(6, .answered, .allowOnce)]
        let onServer = Array(HistoryBuilder.build(recordItems: [], liveEvents: serverRecords, projection: p, names: [:], host: .remote("devbox")).reversed())
        #expect(onServer.dropFirst().map(\.title) == [
            "Let dev-box reach port 11434 on devbox, as ollama",
            "Took back port 1234 of devbox from dev-box",
            "Added a rule that allows GET /api/tags of port 11434 on devbox for dev-box",
            "Held a call to port 11434 on devbox for dev-box for your answer",
            "Allow once for a call to port 11434 on devbox for dev-box",
        ])
        // Once the grant is gone from the row, the entry offers nothing.
        let none = try projection(history: h, services: [])
        #expect(Array(HistoryBuilder.build(recordItems: [], liveEvents: baseRecords, projection: none, names: [:]).reversed())[1].revert == nil)
        // A grant of the same port under another id is not the one the entry made.
        let other = try projection(history: h, services: [ServiceGrant(port: 11434, name: "ollama", grant: 9)])
        #expect(Array(HistoryBuilder.build(recordItems: [], liveEvents: baseRecords, projection: other, names: [:]).reversed())[1].revert == nil)
    }
}

// MARK: - A held call is answered once

@Suite struct ServiceAskAnswerTests {
    private func line(service: UInt16, rule: String = "", host: String = "registry.npmjs.org", path: String = "/api/chat") -> AskLineRow {
        let raw = PresenterTestWire.askLine(
            computer: 1, fingerprint: String(repeating: "0", count: 64), line: 3, host: service == 0 ? host : "",
            port: 0, method: "POST", path: path, status: .held, answer: nil, copies: 1, revision: 1, rule: rule, tool: "", service: service)
        return try! RavineJSON.decoder().decode(AskLineRow.self, from: raw.json())
    }

    /// Only Allow once and Deny: never a rule, whether a rule holds the call or not. Contrast: a held
    /// request on the network offers four.
    @Test func aServiceCallOffersAllowOnceAndDenyAndNothingElse() {
        #expect(AskAnswers.offered(for: line(service: 11434)).map(\.action) == [.deny, .allowOnce])
        #expect(AskAnswers.offered(for: line(service: 11434, rule: "service-11434-e19b6d02")).map(\.action) == [.deny, .allowOnce])
        #expect(AskAnswers.offered(for: line(service: 0)).map(\.action) == [.deny, .alwaysDeny, .allowAndAdd, .allowOnce])
        #expect(AskAction.serviceAnswers == [.allowOnce, .deny])
        #expect(AskAnswers.offered(for: line(service: 11434)).allSatisfy { !$0.why.isEmpty })
    }

    /// A host no rule can name offers no rule either.
    @Test func aHostNoRuleCanNameOffersAllowOnceAndDenyAndNothingElse() {
        let tooLong = String(repeating: "a.", count: 126) + "com"
        for host in [
            "_dmarc.example.com", "a_.example.com", "example.a_b", "a-.example.com", "example.1com", "single",
            "foo.local", "foo.internal", "foo.home.arpa", "foo.localhost", tooLong,
        ] {
            #expect(AskAnswers.offered(for: line(service: 0, host: host)).map(\.action) == [.deny, .allowOnce], "\(host)")
        }
        for host in ["my_app.example.com", "cdn.playwright.dev", "a-b.example.com", "xn--caf-dma.fr", "1.example.com"] {
            #expect(AskAnswers.offered(for: line(service: 0, host: host)).count == 4, "\(host)")
        }
    }

    /// What a request asks for besides its path is read apart from its host.
    @Test func theWholeOfARequestKeepsItsHostApart() {
        #expect(AskAnswers.whole(line(service: 0), from: "api.acme.dev") == "POST api.acme.dev/api/chat")
        #expect(AskAnswers.whole(line(service: 0, path: "(asks for DELETE) /v1/x"), from: "api.acme.dev") == "POST api.acme.dev (asks for DELETE) /v1/x")
    }

    /// The shared fixture's held line of a service offers what the app offers.
    @Test func theSharedFixtureAgrees() throws {
        let url = try #require(Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"))
        let all = try JSONDecoder().decode(Scenarios.self, from: Data(contentsOf: url)).scenarios
        let fixture = try #require(all.first { $0.id == "services-on-this-mac" })
        let states = try #require(fixture.states)
        #expect(states.map(\.id) == ["none", "one", "several", "revoking", "all-calls", "held"])
        let lines = try #require(states.first { $0.id == "held" }?.lines)
        #expect(!lines.isEmpty)
        for l in lines {
            let row = line(service: l.service ?? 0, rule: l.rule ?? "")
            #expect(AskAnswers.offered(for: row).map(\.action.rawValue) == l.offers, "line \(l.line)")
        }
        // Every state's rules read as the app reads them: the one rule All calls is the one that warns.
        for state in states {
            for g in state.services ?? [] {
                let rules = (g.rules ?? []).map { r in
                    Rule(
                        id: r.id, action: RuleAction(rawValue: r.action) ?? .allow, host: "", method: r.method ?? "", path: r.path ?? "",
                        service: g.port)
                }
                // A fixture rule that names a method or a path is never All calls.
                #expect(ServiceRuleText.hasAllCalls(rules) == (g.rules ?? []).contains { $0.allCalls == true }, "\(state.id) \(g.name)")
            }
        }
        // Contrast: the fixture's All calls state is the one that warns, and the one of rules is not.
        #expect(states.first { $0.id == "all-calls" }?.warning == true && states.first { $0.id == "one" }?.warning == nil)
    }

    struct Scenarios: Decodable {
        struct Scenario: Decodable {
            struct State: Decodable {
                struct Service: Decodable {
                    struct Rule: Decodable {
                        let id: String
                        let action: String
                        let method: String?
                        let path: String?
                        let allCalls: Bool?
                    }

                    let port: UInt16
                    let name: String
                    let rules: [Rule]?
                }

                struct Line: Decodable {
                    let line: Int
                    let service: UInt16?
                    let rule: String?
                    let offers: [String]
                }

                let id: String
                let warning: Bool?
                let services: [Service]?
                let lines: [Line]?
            }

            let id: String
            let states: [State]?

            private enum Keys: String, CodingKey { case id, states }

            /// A scenario whose `states` are words, as the edge states' are, has none of these.
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)
                id = try c.decode(String.self, forKey: .id)
                states = try? c.decodeIfPresent([State].self, forKey: .states)
            }
        }

        let scenarios: [Scenario]
    }
}

// MARK: - What the record says

@Suite struct ServiceRecordTextTests {
    private func line(kind: String, fields: [String: JSONValue], outside: String? = "boundary") -> RecordLine {
        let row = PresenterTestWire.recordRow(
            seq: 1, computer: 1, timeNs: 1_764_000_000_000_000_001, kind: kind, is: .fact, fields: fields,
            outside: outside, eventSeq: 1, history: PresenterTestWire.historyHex(4))
        return try! RecordLine.decode(line: row["raw"]!.stringValue!)
    }

    /// A stored line of the boundary, as the recorder keeps it: the boundary's line
    /// (`engine/src/helper/boundary/service.zig`) with its kind's `-` written `_`
    /// (`managed_record.boundaryLine`) and the recorder's own fields before it.
    private func stored(_ kindAndFields: String) throws -> RecordLine {
        try RecordLine.decode(line: """
            {"v":1,"seq":7,"prev":"\(String(repeating: "0", count: 64))","time":"2026-12-10T10:00:00.000000000Z","computer":"c1",\
            "source":{"outside":"boundary"},"is":"fact",\(kindAndFields)}
            """)
    }

    @Test func aCallShowsItsPortLabelMethodPathVerdictRuleAndField() throws {
        let allowed = try stored("""
            "kind":"service_call","id":3,"call":1,"port":11434,"label":"ollama","grant":5,"method":"POST","path":"/api/chat",\
            "path_bytes":9,"verdict":"allow","why":"","rule":"chat","rule_version":1,"field":"model","value":"llama3.2"
            """)
        #expect(allowed.kind == .serviceCall)
        #expect(EpistemicClassifier.classify(recordLine: allowed) == .fact)
        #expect(WorkbenchRecordFormatter.controlText(allowed) == "Call to port 11434 (ollama) allowed by chat (model llama3.2): POST /api/chat")
        let denied = try stored("""
            "kind":"service_call","id":3,"call":2,"port":11434,"label":"ollama","grant":5,"method":"POST","path":"/api/pull",\
            "path_bytes":9,"verdict":"deny","why":"","rule":"deny-pull","rule_version":1
            """)
        #expect(WorkbenchRecordFormatter.controlText(denied) == "Call to port 11434 (ollama) denied by deny-pull: POST /api/pull")
        let unclear = try stored("""
            "kind":"service_call","id":3,"call":3,"port":11434,"label":"ollama","grant":5,"method":"POST","path":"/api/chat",\
            "path_bytes":9,"verdict":"deny","why":"","rule":"deny-cloud","rule_version":1,"field":"model","value":null
            """)
        #expect(WorkbenchRecordFormatter.controlText(unclear) == "Call to port 11434 (ollama) denied by deny-cloud (model unclear): POST /api/chat")
        let refused = try stored("""
            "kind":"service_call","id":3,"call":4,"port":11434,"label":"ollama","grant":5,"method":"GET","path":"/a/../b",\
            "path_bytes":7,"verdict":"refused","why":"dot-segment-in-path","rule":"","rule_version":0
            """)
        #expect(WorkbenchRecordFormatter.controlText(refused) == "Call to port 11434 (ollama) refused, dot segment in path: GET /a/../b")
        let byYou = try stored("""
            "kind":"service_call","id":3,"call":5,"port":11434,"label":"ollama","grant":5,"method":"POST","path":"/api/show",\
            "path_bytes":9,"verdict":"allow","why":"","rule":"show","rule_version":1,"by":"you"
            """)
        #expect(WorkbenchRecordFormatter.controlText(byYou) == "Call to port 11434 (ollama) allowed by you: POST /api/show")
        for by in ["", #","by":"you""#] {
            let wentNowhere = try stored("""
                "kind":"service_call","id":3,"call":6,"port":11434,"label":"ollama","grant":5,"method":"GET","path":"/api/tags",\
                "path_bytes":9,"verdict":"refused","why":"not-recorded","rule":"all","rule_version":1\(by)
                """)
            #expect(WorkbenchRecordFormatter.controlText(wentNowhere) == "Call to port 11434 (ollama) refused, not recorded: GET /api/tags")
        }
    }

    /// A program chooses the path: it comes last, set as a name, and never reads as the verdict. What
    /// the line leaves out of it, and another method asked of the server, are said.
    @Test func aCallsPathNeverPassesForItsVerdict() throws {
        let posing = try stored("""
            "kind":"service_call","id":3,"call":6,"port":11434,"label":"ollama","grant":5,"method":"GET","path":"/x,%20allowed%20by%20chat",\
            "path_bytes":4096,"verdict":"deny","why":"no-rule-allows","rule":"","rule_version":0,"override":"method"
            """)
        let words = "Call to port 11434 (ollama) denied, no rule allows, asking its server for another method, its path cut (4.1 KB in all): "
        #expect(WorkbenchRecordFormatter.controlText(posing) == words + "GET /x,%20allowed%20by%20chat")
        let phrase = try #require(RecordLineWords.phrase(of: posing))
        #expect(phrase.pieces.filter(\.isName).map(\.typed) == ["ollama", "GET /x,%20allowed%20by%20chat"])
    }

    @Test func theHeadersTheBoundaryChangedAreSaidOnTheirOwnLines() throws {
        let set = try stored(#""kind":"header_set","id":3,"call":1,"port":11434,"name":"host","was":"localhost:11434""#)
        #expect(set.kind == .headerSet && EpistemicClassifier.classify(recordLine: set) == .fact)
        #expect(WorkbenchRecordFormatter.controlText(set) == "Host set on call 1 to port 11434 (was localhost:11434)")
        let again = try stored(#""kind":"service_reconnected","id":3,"call":2,"port":11434"#)
        #expect(WorkbenchRecordFormatter.controlText(again) == "Connected to port 11434 again")
        let removed = try stored(#""kind":"header_removed","id":3,"call":1,"port":11434,"name":"origin","count":2"#)
        #expect(removed.kind == .headerRemoved && EpistemicClassifier.classify(recordLine: removed) == .fact)
        #expect(WorkbenchRecordFormatter.controlText(removed) == "Origin removed from call 1 to port 11434 (2)")
        let one = try stored(#""kind":"header_removed","id":3,"call":2,"port":11434,"name":"origin","count":1"#)
        #expect(WorkbenchRecordFormatter.controlText(one) == "Origin removed from call 2 to port 11434")
    }

    @Test func aChannelOpenedOrRefusedIsSaid() throws {
        let opened = try stored(#""kind":"service","id":3,"port":11434,"label":"ollama","grant":5,"way":"opened""#)
        #expect(opened.kind == .service && EpistemicClassifier.classify(recordLine: opened) == .fact)
        #expect(WorkbenchRecordFormatter.controlText(opened) == "Channel to port 11434 (ollama) opened")
        let refused = try stored(#""kind":"service","id":4,"port":9999,"way":"refused","why":"not-granted""#)
        #expect(WorkbenchRecordFormatter.controlText(refused) == "Channel to port 9999 refused: not granted")
        let cut = try stored(#""kind":"service","id":4,"port":9999,"way":"cut","why":"grant-revoked""#)
        #expect(WorkbenchRecordFormatter.controlText(cut) == "Channel to port 9999 cut: grant revoked")
        let noPreamble = try stored(#""kind":"service","id":5,"port":0,"way":"refused","why":"no-preamble""#)
        #expect(WorkbenchRecordFormatter.controlText(noPreamble) == "Channel to port 0 refused: no preamble")
    }

    /// Contrast: the same kinds from inside the computer are reports, never the boundary's facts.
    @Test func aServiceKindFromInsideTheComputerIsAReport() throws {
        let inside = try RecordLine.decode(line: """
            {"v":2,"seq":8,"prev":"\(String(repeating: "0", count: 64))","time":"2026-12-10T10:00:00.000000000Z","computer":"c1",\
            "source":{"inside":"probe"},"is":"report","kind":"service_call","port":11434,"verdict":"allow"}
            """)
        #expect(EpistemicClassifier.classify(recordLine: inside) == .report)
    }

    @Test func aGrantAndARevokeOfTheControlLineAreSaid() {
        let grant = line(kind: "control", fields: ["action": .string("grant_service"), "port": .uint(11434), "name": .string("ollama")], outside: nil)
        #expect(WorkbenchRecordFormatter.controlText(grant) == "Let this computer reach port 11434 on this Mac, as ollama")
        #expect(WorkbenchRecordFormatter.controlText(grant, on: .remote("devbox")) == "Let this computer reach port 11434 on devbox, as ollama")
        let revoke = line(kind: "control", fields: ["action": .string("revoke_service"), "port": .uint(11434)], outside: nil)
        #expect(WorkbenchRecordFormatter.controlText(revoke) == "Took back port 11434 of this Mac")
        #expect(WorkbenchRecordFormatter.controlText(revoke, on: .remote("devbox")) == "Took back port 11434 of devbox")
        for (action, words) in [("grant_service", "Let this computer reach port 11434 on devbox, as ollama"),
                                ("revoke_service", "Took back port 11434 of devbox (ollama)")] {
            let asked = line(kind: "control", fields: ["action": .string(action), "port": .uint(11434), "name": .string("ollama")], outside: nil)
            #expect(WorkbenchRecordFormatter.controlText(asked, on: .remote("devbox")) == words)
        }
    }

    /// Contrast: no other line is read as a service's, whatever it names.
    @Test func aLineThatIsNotAboutAServiceSaysNothing() {
        for other in [
            line(kind: "host_reached", fields: ["host": .string("pypi.org"), "port": .uint(443)]),
            line(kind: "control", fields: ["action": .string("allow_host"), "host": .string("pypi.org")], outside: nil),
            line(kind: "reply", fields: ["port": .uint(11434), "status": .uint(200)]),
        ] {
            let words = WorkbenchRecordFormatter.controlText(other)
            #expect(!["Call", "Channel", "Let", "Took"].contains { words.hasPrefix($0) }, "\(words)")
        }
    }
}

// MARK: - A preset that names a service

@Suite struct ServicePresetTests {
    @Test func theGrantsOfAnExtensionNameThePortsItsPresetsAsk() throws {
        let text = """
        {"id":"local-model","name":"Local Model","digest":"\(String(repeating: "ab", count: 32))","kind":"declarative","needs_computer":false,
         "hosts_to_allow":[],"hosts_to_read":[],"secret_templates":[],
         "rules":{"allow":1,"hold":0,"deny":1,"list":[
           {"id":"allow-tags","action":"allow","service":11434,"method":"GET","path":"/api/tags"},
           {"id":"deny-pull","action":"deny","service":11434,"method":"POST","path":"/api/pull",
            "field":{"key":"model","op":"suffix","values":["-cloud"]}}]},
         "decoders":[],"panels":[],"tools":[],
         "services":[{"id":"ollama","name":"Ollama","port":11434}]}
        """
        let g = try RavineJSON.decoder().decode(ExtensionGrants.self, from: Data(text.utf8))
        #expect(g.servicePresets == [ExtensionServicePreset(id: "ollama", name: "Ollama", port: 11434)])
        #expect(g.rules.list.map(\.service) == [11434, 11434] && g.rules.list.map(\.host) == ["", ""])
        #expect(g.rules.list[1].field == FieldMatch(key: "model", op: .suffix, values: ["-cloud"]))
        #expect(CopyTemplate.fill(DesignCopy.Extensions.servicePreset, ["port": "11434", "name": "Ollama"]) == "Asks to reach port 11434 on your Mac (Ollama)")
    }

    /// Contrast: an extension of none (the shipped ones) has no service line and no step.
    @Test func anExtensionThatNamesNoServiceHasNone() throws {
        let text = """
        {"id":"anthropic","name":"Anthropic","digest":"\(String(repeating: "cd", count: 32))","kind":"declarative","needs_computer":false,
         "hosts_to_allow":["api.anthropic.com"],"hosts_to_read":[],"secret_templates":[],
         "rules":{"allow":0,"hold":0,"deny":0,"list":[]},"decoders":[],"panels":[],"tools":[]}
        """
        let g = try RavineJSON.decoder().decode(ExtensionGrants.self, from: Data(text.utf8))
        #expect(g.servicePresets.isEmpty)
    }

    /// The id of a service in a manifest may start with a digit, which the name of a grant may not:
    /// the step of the extension grants the port under a name the engine takes.
    @Test func theStepGrantsAPortUnderANameTheEngineTakes() {
        func name(_ id: String, _ label: String = "Renderer") -> String {
            ServicePresetLines.grantName(ExtensionServicePreset(id: id, name: label, port: 8188))
        }
        #expect(name("ollama") == "ollama")
        #expect(name("3d-renderer") == "d-renderer")
        #expect(name("123") == "renderer" && name("123", "456") == "service-8188")
        for id in ["ollama", "3d-renderer", "0", String(repeating: "9", count: 64), String(repeating: "a", count: 64)] {
            #expect(ServiceName.isValid(name(id)) && ServiceName.isValid(name(id, "")), "\(id)")
        }
    }

    @Test func theWordsOfTheStepNameTheComputerAndThePort() {
        #expect(CopyTemplate.fill(DesignCopy.Extensions.serviceGrantStep, ["computer": "dev-box", "port": "11434"]) == "Let dev-box reach port 11434 on this Mac")
        #expect(CopyTemplate.fill(DesignCopy.Hosts.serviceConfirm, ["computer": "dev-box", "port": "11434"]) == "Let dev-box reach port 11434 on this Mac")
        #expect(DesignCopy.Extensions.serviceGrantStepWhy.contains("Enabling does not give this access"))
        #expect(DesignCopy.Hosts.serviceAllCallsWarning == "The computer can ask this service to do anything it supports, including sending your data on, for example through a model that runs in the cloud.")
        #expect(ServiceCopy.rulesCount(1) == "1 rule" && ServiceCopy.rulesCount(0) == "0 rules" && ServiceCopy.rulesCount(3) == "3 rules")
    }
}

// MARK: - Through PresenterBridge

/// Minimal in-memory service/rule/ask simulator for `ServiceStoreTests` driving `TestPresenterBackend`.
final class ServiceSim: @unchecked Sendable {
    private let lock = NSLock()
    let computer: UInt64 = 1
    let history = PresenterTestWire.historyHex(1)
    var mode: NetworkMode
    var services: [ServiceGrant] = []
    var rules: [Rule] = []
    var askLines: [JSONValue] = []
    var underWay: [JSONValue] = []
    var ended: [JSONValue] = []
    var nextGrantId: UInt64 = 1
    var nextActionId: UInt64 = 1
    var autoFinish = true
    private var pendingGrants: [(actionId: UInt64, call: JSONValue, grant: ServiceGrant)] = []
    private var pendingRevokes: [(actionId: UInt64, call: JSONValue)] = []

    init(mode: NetworkMode = .closed) { self.mode = mode }

    func install(on backend: TestPresenterBackend) {
        stage(on: backend)
        backend.setActHandler { [weak self] recorded, backend throws(RavineError) in
            guard let self else { throw .failed(.handleClosed, message: "closed") }
            return self.handle(recorded, on: backend)
        }
    }

    func holdServiceCall(port: UInt16, rule: String = "service-11434-e19b6d02", on backend: TestPresenterBackend) {
        lock.withLock {
            askLines = [PresenterTestWire.askLine(
                computer: computer, line: 1, host: "", port: 0, method: "POST", path: "/api/chat",
                status: .held, rule: rule, service: port)]
            stageLocked(on: backend)
        }
    }

    func finishAll(on backend: TestPresenterBackend) {
        lock.withLock {
            for g in pendingGrants {
                if !services.contains(where: { $0.port == g.grant.port }) { services.append(g.grant) }
                ended.append(.members(["id": .uint(g.actionId), "call": g.call, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false)]))
            }
            pendingGrants.removeAll()
            for r in pendingRevokes {
                ended.append(.members(["id": .uint(r.actionId), "call": r.call, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false)]))
            }
            pendingRevokes.removeAll()
            underWay.removeAll()
            stageLocked(on: backend)
        }
    }

    func stage(on backend: TestPresenterBackend) { lock.withLock { stageLocked(on: backend) } }

    private func stageLocked(on backend: TestPresenterBackend) {
        backend.stageProjection(PresenterTestWire.projection(
            history: history,
            computers: [PresenterTestWire.computerRow(
                id: computer, name: "dev-box", state: .running, networkMode: mode, askRevision: 1, services: services)],
            rules: rules.map { PresenterTestWire.ruleRow(computer: computer, rule: $0) },
            askLines: askLines))
        backend.stageActions(.members([
            "v": .int(10), "under_way": .array(underWay), "ended": .array(ended),
            "sequences": .array([]), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]))
    }

    private func handle(_ recorded: TestPresenterBackend.RecordedAction, on backend: TestPresenterBackend) -> PresenterActed {
        lock.withLock {
            let id = nextActionId
            nextActionId += 1
            guard let call = recorded.data else { return .queued(id) }
            func refuse(_ code: RavineErrorCode) -> PresenterActed {
                ended.append(.members([
                    "id": .uint(id), "call": call, "phase": .string("accepted"),
                    "end": .string("refused"), "code": .int(Int64(code.rawCode)), "is_past": .bool(false),
                ]))
                stageLocked(on: backend)
                return .queued(id)
            }
            func finish() -> PresenterActed {
                ended.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "end": .string("done"), "is_past": .bool(false)]))
                stageLocked(on: backend)
                return .queued(id)
            }

            switch UserAction(engineCall: call) {
            case .grantService(_, let port, let name):
                if port < 1024 { return refuse(.invalidPort) }
                if services.contains(where: { $0.port == port }) { return refuse(.serviceGranted) }
                let g = ServiceGrant(port: port, name: name, grant: nextGrantId)
                nextGrantId += 1
                if autoFinish {
                    services.append(g)
                    return finish()
                }
                pendingGrants.append((id, call, g))
                underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id)]))
                stageLocked(on: backend)
                return .queued(id)
            case .revokeService(_, let port):
                guard services.contains(where: { $0.port == port }) else { return refuse(.unknownService) }
                services.removeAll { $0.port == port }
                if autoFinish { return finish() }
                pendingRevokes.append((id, call))
                underWay.append(.members(["id": .uint(id), "call": call, "phase": .string("accepted"), "op": .uint(id)]))
                stageLocked(on: backend)
                return .queued(id)
            case .addServiceRule(_, let rule):
                if rules.contains(where: { $0.id == rule.id }) { return refuse(.ruleIdTaken) }
                rules.append(rule)
                return finish()
            case .removeServiceRule(_, let rid):
                rules.removeAll { $0.id == rid }
                return finish()
            case .answerAsk(_, _, _, let action, _):
                if action == .allowAndAdd || action == .alwaysDeny { return refuse(.onceOnly) }
                askLines.removeAll()
                return finish()
            default:
                return finish()
            }
        }
    }
}

@Suite @MainActor struct ServiceStoreTests {
    struct Setup {
        let h: PresenterHarness
        let sim: ServiceSim
        var computer: UInt64 { sim.computer }
    }

    func setup(mode: NetworkMode = .closed, autoFinish: Bool = false) throws -> Setup {
        let h = try PresenterHarness()
        let sim = ServiceSim(mode: mode)
        sim.autoFinish = autoFinish
        sim.install(on: h.backend)
        h.sync()
        return Setup(h: h, sim: sim)
    }

    func row(_ s: Setup) throws -> ComputerRow { try #require(s.h.bridge.projection?.computer(s.computer)) }

    /// A grant widens: it is in the row once the helper confirms, whatever the network mode, and a
    /// revoke narrows: it is in the row from the call on. Closed reaches the port all the same.
    @Test func aGrantIsInTheRowOnceAppliedAndARevokeFromTheCall() async throws {
        let s = try setup(mode: .closed, autoFinish: false)
        let h = s.h
        _ = h.bridge.send(.grantService(computer: s.computer, port: 11434, name: "ollama"), window: h.window, history: s.sim.history)
        h.sync()
        #expect(try row(s).services.isEmpty, "a widening is not shown before it is applied")
        #expect(h.bridge.actions[.service(computer: s.computer, port: 11434)]?.kind == .grantService)
        s.sim.finishAll(on: h.backend)
        h.sync()
        #expect(try row(s).services.map(\.port) == [11434])
        let grant = try #require(row(s).services.first)
        let mode = try row(s).networkMode
        #expect(grant.name == "ollama" && grant.grant > 0 && mode == .closed)

        _ = h.bridge.send(.revokeService(computer: s.computer, port: 11434), window: h.window, history: s.sim.history)
        h.sync()
        #expect(try row(s).services.isEmpty, "revoked at the call")
        #expect(h.bridge.actions[.service(computer: s.computer, port: 11434)]?.kind == .revokeService)
        s.sim.finishAll(on: h.backend)
        h.sync()
        #expect(h.bridge.actions[.service(computer: s.computer, port: 11434)] == nil)
        await h.close()
    }

    @Test func theQuestionBeforeAGrantSaysTheRulesAlreadyThere() async throws {
        let s = try setup(mode: .limited, autoFinish: true)
        let h = s.h
        func kept(_ port: UInt16) -> (text: String, allCalls: Bool)? {
            ServiceRulesKept.kept(h.bridge.projection?.rules ?? [], computer: s.computer, port: port)
        }
        func run(_ action: UserAction) {
            _ = h.bridge.send(action, window: h.window, history: s.sim.history)
            h.sync()
        }
        run(.grantService(computer: s.computer, port: 1234, name: "lm-studio"))
        run(.addServiceRule(computer: s.computer, rule: ServiceRuleText.allCallsRule(port: 1234)))
        run(.revokeService(computer: s.computer, port: 1234))
        #expect(kept(1234)?.text == "Rules for this port are here already: 1 rule." && kept(1234)?.allCalls == true)
        #expect(kept(11434) == nil)
        let tags = Rule(id: "local-models", action: .allow, host: "", method: "GET", path: "/v1/models", service: 11434)
        run(.addServiceRule(computer: s.computer, rule: tags))
        #expect(kept(11434)?.allCalls == false)
        await h.close()
    }

    @Test func aGrantAfterARevokeHasAnotherId() async throws {
        let s = try setup(autoFinish: true)
        let h = s.h
        _ = h.bridge.send(.grantService(computer: s.computer, port: 11434, name: "ollama"), window: h.window, history: s.sim.history)
        h.sync()
        let first = try #require(row(s).services.first?.grant)
        _ = h.bridge.send(.revokeService(computer: s.computer, port: 11434), window: h.window, history: s.sim.history)
        h.sync()
        _ = h.bridge.send(.grantService(computer: s.computer, port: 11434, name: "ollama"), window: h.window, history: s.sim.history)
        h.sync()
        let second = try #require(row(s).services.first?.grant)
        #expect(second != first)
        await h.close()
    }

    @Test func theEngineRefusesWhatItRefusesAndTheActionSaysWhy() async throws {
        let s = try setup(autoFinish: true)
        let h = s.h
        let key = ActionKey.service(computer: s.computer, port: 80)
        _ = h.bridge.send(.grantService(computer: s.computer, port: 80, name: "web"), window: h.window, history: s.sim.history)
        h.sync()
        #expect(h.bridge.actions.lastEnd(key)?.end.text == RavineErrorCode.invalidPort.userMessage)

        _ = h.bridge.send(.grantService(computer: s.computer, port: 11434, name: "ollama"), window: h.window, history: s.sim.history)
        h.sync()
        let again = ActionKey.service(computer: s.computer, port: 11434)
        _ = h.bridge.send(.grantService(computer: s.computer, port: 11434, name: "ollama"), window: h.window, history: s.sim.history)
        h.sync()
        #expect(h.bridge.actions.lastEnd(again)?.end.text == RavineErrorCode.serviceGranted.userMessage)

        let unknown = ActionKey.service(computer: s.computer, port: 4000)
        _ = h.bridge.send(.revokeService(computer: s.computer, port: 4000), window: h.window, history: s.sim.history)
        h.sync()
        #expect(h.bridge.actions.lastEnd(unknown)?.end.text == RavineErrorCode.unknownService.userMessage)
        #expect(try row(s).services.map(\.port) == [11434])
        await h.close()
    }

    /// A held call to a service is answered Allow once or Deny; the engine refuses a rule from it
    /// with `once_only`, and the line still waits.
    @Test func aHeldServiceCallTakesOnlyAnAnswerOfOnce() async throws {
        let s = try setup(mode: .limited, autoFinish: true)
        let h = s.h
        s.sim.holdServiceCall(port: 11434, on: h.backend)
        h.sync()
        let held = try #require(h.bridge.projection?.askLines(of: s.computer).first)
        #expect(held.isServiceCall && held.service == 11434 && held.host.isEmpty)
        let key = ActionKey.askLine(computer: s.computer, line: held.line)

        for refused in [AskAction.allowAndAdd, .alwaysDeny] {
            _ = h.bridge.send(
                .answerAsk(computer: s.computer, fingerprint: held.fingerprint, line: held.line, action: refused, revision: try row(s).askRevision),
                window: h.window, history: s.sim.history)
            h.sync()
            #expect(h.bridge.actions.lastEnd(key)?.end.text == RavineErrorCode.onceOnly.userMessage)
            #expect(h.bridge.projection?.askLines(of: s.computer).first?.status == .held, "the line still waits")
            #expect(h.bridge.projection?.rules(of: s.computer).isEmpty == true, "no rule was added")
        }
        _ = h.bridge.send(
            .answerAsk(computer: s.computer, fingerprint: held.fingerprint, line: held.line, action: .allowOnce, revision: try row(s).askRevision),
            window: h.window, history: s.sim.history)
        h.sync()
        #expect(h.bridge.projection?.askLines(of: s.computer).isEmpty == true)
        #expect(h.bridge.projection?.rules(of: s.computer).isEmpty == true)
        await h.close()
    }

    /// Whatever order grants, revokes and rules come in, the row and the rules are what a model of
    /// them says after every step: a port is granted once, a revoke takes the grant and no rule, and
    /// a rule is added and removed on its own.
    @Test func randomGrantsRevokesAndRulesMatchAModelAfterEveryStep() async throws {
        let s = try setup(mode: .limited, autoFinish: true)
        let h = s.h
        var generator = SplitMix(seed: 0x5e12_0042)
        var model = ServiceModel()
        let ports: [UInt16] = [1234, 8787, 11434, 5000]
        for step in 0..<60 {
            let port = ports[Int(generator.next() % UInt64(ports.count))]
            let pick = generator.next() % 6
            let action: UserAction
            switch pick {
            case 0, 1: action = .grantService(computer: s.computer, port: port, name: "svc-\(port)")
            case 2: action = .revokeService(computer: s.computer, port: port)
            case 3: action = .addServiceRule(computer: s.computer, rule: ServiceRuleText.allCallsRule(port: port))
            case 4:
                var d = ServiceRuleDraft()
                d.method = "GET"
                d.path = "/p\(generator.next() % 3)"
                action = .addServiceRule(computer: s.computer, rule: try #require(d.rule(port: port)))
            default:
                let id = model.someRule(port: port, choice: generator.next()) ?? ServiceRuleText.allCallsId(port: port)
                action = .removeServiceRule(computer: s.computer, id: id)
            }
            model.apply(action)
            _ = h.bridge.send(action, window: h.window, history: s.sim.history)
            h.sync()
            let now = try row(s)
            #expect(now.services.map(\.port).sorted() == model.granted.sorted(), "step \(step): \(action.kind)")
            let rules = ServiceView.of(computer: now, rules: h.bridge.projection?.rules ?? [])
            for view in rules {
                #expect(Set(view.rules.map(\.id)) == model.rules[view.grant.port, default: []], "step \(step): port \(view.grant.port)")
            }
            #expect(Set(now.services.map(\.port)).count == now.services.count, "a port is granted once")
        }
        await h.close()
    }
}

/// What the engine does with the actions of the test above, as a model: a grant of a port granted
/// is refused, a revoke of one not granted is refused, a rule id is added once, and a rule is added
/// and removed on its own. (The fake keeps the rules of a revoked port, as the core does: a rule
/// is removed by you.)
struct ServiceModel {
    var granted: [UInt16] = []
    var rules: [UInt16: Set<String>] = [:]

    mutating func apply(_ action: UserAction) {
        switch action {
        case .grantService(_, let port, _):
            if !granted.contains(port) { granted.append(port) }
        case .revokeService(_, let port):
            granted.removeAll { $0 == port }
        case .addServiceRule(_, let rule):
            rules[rule.service, default: []].insert(rule.id)
        case .removeServiceRule(_, let id):
            for (port, ids) in rules where ids.contains(id) { rules[port]?.remove(id) }
        default:
            break
        }
    }

    func someRule(port: UInt16, choice: UInt64) -> String? {
        let ids = (rules[port] ?? []).sorted()
        return ids.isEmpty ? nil : ids[Int(choice % UInt64(ids.count))]
    }
}

/// A small generator that gives the same numbers for the same seed.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
