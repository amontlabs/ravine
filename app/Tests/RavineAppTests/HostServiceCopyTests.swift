import Foundation
import RavineClient
import Testing

@testable import RavineAppCore
@testable import RavineAppUI

// How the Extensions panel and the network mode read a computer's services of your Mac, with the
// wire JSON shaped as the engine writes it (`extensions/local-model/manifest.json`).

@Suite struct LocalModelRulesCopyTests {
    private static let models = ["llama3.2", "qwen3"]

    /// The grants of Local Model as `Grants.writeJson` writes them: a rule of a service has no
    /// host, fact or tool match.
    private static func grants() -> ExtensionGrants {
        func rule(_ id: String, _ action: String, method: String?, path: String?, field: [String: Any]?) -> [String: Any] {
            ["id": id, "action": action, "service": 11434, "method": method ?? NSNull(), "path": path ?? NSNull(), "field": field ?? NSNull()]
        }
        return Wire.decode(ExtensionGrants.self, [
            "id": "local-model", "name": "Local Model", "digest": String(repeating: "a", count: 64), "kind": "declarative",
            "needs_computer": false, "hosts_to_allow": [], "hosts_to_read": [], "secret_templates": [],
            "rules": [
                "allow": 2, "hold": 0, "deny": 2,
                "list": [
                    rule("allow-ollama-list-models", "allow", method: "GET", path: "/api/tags", field: nil),
                    rule("allow-ollama-chat-model", "allow", method: "POST", path: "/api/chat",
                         field: ["key": "model", "op": "equals", "values": models]),
                    rule("deny-ollama-pull", "deny", method: nil, path: "/api/pull", field: nil),
                    rule("deny-ollama-cloud-chat", "deny", method: "POST", path: "/api/chat",
                         field: ["key": "model", "op": "suffix", "values": ["-cloud", ":cloud"]]),
                ],
            ] as [String: Any],
            "decoders": [], "panels": [], "tools": [],
            "services": [["id": "ollama", "name": "Ollama", "port": 11434]],
        ])
    }

    @Test func aRuleOfAServiceNamesItsPortMethodPathAndField() {
        let rules = Self.grants().rules.list
        let lines = rules.map { ExtensionGrantsView.ruleWhere($0) + " " + ExtensionGrantsView.ruleWhat($0) }
        #expect(lines == [
            "on port 11434 GET /api/tags",
            "on port 11434 POST /api/chat when model is llama3.2 or qwen3",
            "on port 11434 /api/pull",
            "on port 11434 POST /api/chat when model ends with -cloud or :cloud",
        ])
        for line in lines { #expect(!line.contains("any tool"), "\(line)") }
    }

    @Test func aRuleOfAHostStillNamesItsHostAndTools() {
        let rule = Wire.decode(ExtensionRuleGrant.self, [
            "id": "hold-web-fetch", "action": "hold", "host": "api.anthropic.com", "fact": "tool_declared",
            "versioned_prefix": "web_fetch_", "ask": "Fetch?",
        ])
        #expect(ExtensionGrantsView.ruleWhat(rule) == "web_fetch_…")
        #expect(ExtensionGrantsView.ruleWhere(rule) == "on api.anthropic.com")
    }

    @Test func theEnablePlanNamesThePortOfEachRuleAndTheServicesItAsksFor() {
        let plan = Wire.decode(ExtensionPlan.self, [
            "computer": 1, "installed": false, "enabled": false, "hosts_to_allow": [], "hosts_to_read": [],
            "services_to_reach": [["id": "ollama", "name": "Ollama", "port": 11434], ["id": "lm-studio", "name": "LM Studio", "port": 1234]],
            "rules_to_add": [
                ["id": "allow-ollama-list-models", "action": "allow", "host": "", "service": 11434],
                ["id": "deny-ollama-pull", "action": "deny", "host": "", "service": 11434],
            ],
            "rules_replaced": [],
        ])
        #expect(plan.servicesToReach.map(\.port) == [11434, 1234])
        #expect(ExtensionPlanLines.lines(plan) == [
            "Asks to reach port 11434 on your Mac (Ollama)",
            "Asks to reach port 1234 on your Mac (LM Studio)",
            "+ allow allow-ollama-list-models on port 11434",
            "+ deny deny-ollama-pull on port 11434",
        ])
    }

    @Test func aPlanFromAnOlderEngineWithoutServicesStillReads() {
        let plan = Wire.decode(ExtensionPlan.self, [
            "computer": 1, "installed": true, "enabled": true, "hosts_to_allow": [], "hosts_to_read": [],
            "rules_to_add": [], "rules_replaced": [],
        ])
        #expect(plan.servicesToReach.isEmpty)
    }
}

@Suite struct ServiceModeCopyTests {
    @Test func aClosedComputerWithServicesDoesNotSayItReachesNothing() {
        #expect(NetworkMode.closed.summary(services: 0) == "No network access")
        #expect(NetworkMode.closed.summary(services: 1) == "No internet; 1 Mac service granted")
        #expect(NetworkMode.closed.summary(services: 2) == "No internet; 2 Mac services granted")
        #expect(NetworkMode.open.summary(services: 2) == "Public internet; no LAN; 2 Mac services granted")
        #expect(NetworkMode.limited.summary(services: 1) == "Only listed hosts; no LAN; 1 Mac service granted")
        #expect(NetworkMode.open.summary(services: 0) == "Public internet; no LAN or Mac")
    }

    @Test func theNoRulesWordsShowOnlyWhenNothingCanAllowOrHoldACall() {
        func r(_ a: RuleAction) -> Rule { Rule(id: "r", action: a, host: "", service: 11434) }
        #expect(ServiceView.refusesEveryCall([]))
        #expect(ServiceView.refusesEveryCall([r(.deny)]))
        #expect(!ServiceView.refusesEveryCall([r(.hold)]))
        #expect(!ServiceView.refusesEveryCall([r(.deny), r(.allow)]))
    }
}

@Suite struct ServiceHostListsWireTests {
    private static var grant: [String: Any] { ["port": 11434, "name": "ollama", "grant": 7] }

    @Test func hostListsAndSummariesDecodeTheServicesTheEngineSends() {
        let lists = Wire.decode(HostLists.self, [
            "allowed": ["api.anthropic.com"], "read": [], "seen": [], "denied": [], "services": [Self.grant],
        ])
        #expect(lists.services == [ServiceGrant(port: 11434, name: "ollama", grant: 7)])
        let summary = Wire.decode(ComputerSummary.self, [
            "id": 1, "name": "dev", "state": "running", "network_mode": "closed", "ssh_alias": "ravine-dev",
            "last_checkpoint": NSNull(), "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
            "services": [Self.grant],
        ])
        #expect(summary.services.map(\.port) == [11434])
    }

    @Test func aComputerWithNoServicesKeyDecodesAsNone() {
        let lists = Wire.decode(HostLists.self, ["allowed": [], "read": [], "seen": [], "denied": []])
        #expect(lists.services.isEmpty)
    }
}
