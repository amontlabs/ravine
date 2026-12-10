import Foundation
import Testing

@testable import RavineClient

/// The answers of `ravine-e2e-engine` about extensions and panels, kept in `Fixtures/` by
/// `RavineE2ETests/WireFixtureTests.swift` (`extensionAndPanelAnswersHaveTheFieldsOfTheFixtures`):
/// the extensions it ships, Anthropic inspected for computer 1, a manifest imported and one
/// refused, Anthropic and an imported `fixture` installed on computer 1 beside a tool rule added
/// by hand, and Anthropic's Traffic panel over two model calls written in computer 1's record.
@Suite struct ExtensionWireTests {
    static let anthropicDigest = "823ce329fac714e1309356e2421a9a33a634e967dd6b04eb973ce56d62d00582"
    static let fixtureDigest = "31d42d1068f628955ac472503add9569a50aa9f79906e1a287e46147062d765b"

    @Test func theExtensionListDecodes() throws {
        let list = try RavineJSON.decodeText(ExtensionList.self, from: fixture("extensions_list.json"))
        #expect(list.store == ExtensionStore(loaded: true, refused: nil))
        #expect(list.extensions.map(\.id) == ["anthropic", "openai", "google", "github", "npm", "pypi", "local-model"])
        #expect(list.extensions.allSatisfy { $0.origin == .shipped && $0.installations.isEmpty && $0.grants?.id == $0.id })
        let anthropic = try #require(list.extensions.first)
        #expect(anthropic.name == "Anthropic" && anthropic.digest == Self.anthropicDigest && anthropic.about != nil)
        let grants = try #require(anthropic.grants)
        #expect(grants.kind == "declarative" && !grants.needsComputer && grants.tools.isEmpty)
        #expect(grants.hostsToAllow == ["api.anthropic.com"] && grants.hostsToRead == ["api.anthropic.com"])
        #expect(grants.secretTemplates == [ExtensionSecretTemplate(
            template: "anthropic-api-key", envVar: "ANTHROPIC_API_KEY", hosts: ["api.anthropic.com"],
            places: ["header:x-api-key", "authorization:Bearer"], knownPrefix: "sk-ant-")])
        #expect(grants.rules.allow == 1 && grants.rules.hold == 1 && grants.rules.deny == 0)
        #expect(grants.rules.list.map(\.id) == ["allow-anthropic-web-search", "hold-anthropic-web-fetch"])
        #expect(grants.rules.list.map(\.match) == [.versionedPrefix("web_search_"), .versionedPrefix("web_fetch_")])
        #expect(grants.rules.list.map(\.action) == [.allow, .hold])
        #expect(grants.rules.list[0].ask == nil && grants.rules.list[1].ask?.isEmpty == false)
        #expect(grants.rules.list.allSatisfy { $0.fact == "tool_declared" && $0.host == "api.anthropic.com" })
        #expect(grants.decoders == ["messages.rvn"] && grants.panels == ["traffic.json"])
    }

    /// A row of an extension whose manifest left the store has its id and its installations
    /// alone; a held one without its name, digest or grants is refused.
    @Test func aMissingExtensionHasOnlyItsInstallations() throws {
        let missing = try RavineJSON.decodeText(ExtensionSummary.self, from: json(
            #"{"id":"gone","origin":"missing","installations":[{"computer":2,"digest":"\#(Self.fixtureDigest)","enabled":false}]}"#))
        #expect(missing.name == nil && missing.digest == nil && missing.grants == nil)
        #expect(missing.installations == [ExtensionInstallation(computer: 2, digest: Self.fixtureDigest, enabled: false)])
        #expect(throws: RavineError.self) {
            try RavineJSON.decodeText(ExtensionSummary.self, from: json(#"{"id":"half","origin":"imported","installations":[]}"#))
        }
    }

    @Test func anInspectionWithAPlanDecodes() throws {
        let inspect = try ExtensionInspect.decode(fixture("extensions_inspect.json"))
        #expect(inspect.id == "anthropic" && inspect.origin == .shipped && inspect.digest == Self.anthropicDigest)
        #expect(inspect.grants.digest == Self.anthropicDigest)
        #expect(inspect.grantsText.hasPrefix("Anthropic (anthropic): data only, makes no computer\n"))
        #expect(inspect.files.map(\.name) == ["manifest.json", "messages.rvn", "traffic.json"])
        #expect(inspect.files.allSatisfy { !$0.text.isEmpty })
        let plan = try #require(inspect.plan)
        #expect(plan.computer == 1 && !plan.installed && !plan.enabled)
        #expect(plan.hostsToAllow == ["api.anthropic.com"] && plan.hostsToRead == ["api.anthropic.com"])
        #expect(plan.rulesToAdd == [
            .init(id: "allow-anthropic-web-search", action: .allow, host: "api.anthropic.com"),
            .init(id: "hold-anthropic-web-fetch", action: .hold, host: "api.anthropic.com"),
        ])
        #expect(plan.rulesReplaced.isEmpty)
        // The manifest keeps its own keys: none is renamed as the answer's are.
        guard case .object(let manifest) = inspect.manifest, case .object(let presets)? = manifest["presets"],
              case .array(let secrets)? = presets["secrets"], case .object(let secret)? = secrets.first
        else {
            Issue.record("the manifest is not read whole")
            return
        }
        #expect(manifest["id"] == .string("anthropic"))
        #expect(secret["env_var"] == .string("ANTHROPIC_API_KEY") && secret["envVar"] == nil)
    }

    @Test func anImportedExtensionInspectedForNoComputerHasNoPlan() throws {
        let inspect = try ExtensionInspect.decode(fixture("extensions_inspect_imported.json"))
        #expect(inspect.id == "fixture" && inspect.origin == .imported && inspect.digest == Self.fixtureDigest)
        #expect(inspect.plan == nil)
        #expect(inspect.files.map(\.name) == ["manifest.json"])
        #expect(inspect.grants.hostsToAllow == ["example.com"] && inspect.grants.rules.list.isEmpty)
    }

    @Test func anImportAndItsRefusalDecode() throws {
        let imported = try RavineJSON.decode(ExtensionImported.self, from: fixture("extensions_import.json"))
        #expect(imported.id == "fixture" && imported.digest == Self.fixtureDigest)
        let message = String(decoding: try fixture("extensions_import_refused.json"), as: UTF8.self)
        let refusal = ExtensionImportRefusal.of(.failed(.manifestRefused, message: message))
        #expect(refusal == ExtensionImportRefusal(code: .manifestRefused, reason: "badHost", field: "presets.hosts[1]"))
        // The same form under every code an import is refused with.
        for code: RavineErrorCode in [.alreadyImported, .shippedWithRavine, .tableFull, .writeFailed] {
            #expect(ExtensionImportRefusal.of(.failed(code, message: #"{"error":"x","field":""}"#))?.code == code)
        }
        // Any other failure is not a refusal of the manifest: the call fails with it.
        #expect(ExtensionImportRefusal.of(.failed(.outcomeUnknown, message: #"{"error":"x","field":""}"#)) == nil)
        #expect(ExtensionImportRefusal.of(.failed(.writeFailed, message: "write_failed")) == nil)
        #expect(ExtensionImportRefusal.of(.decodingFailed("x")) == nil)
    }

    @Test func aStateWithExtensionsAndToolRulesDecodes() throws {
        let p = try RavineJSON.decode(RavineProjection.self, from: fixture("snapshot_extensions.json"))
        #expect(p.extensions(of: 1) == [
            ExtensionRow(computer: 1, id: "anthropic", digest: Self.anthropicDigest, enabled: true),
            ExtensionRow(computer: 1, id: "fixture", digest: Self.fixtureDigest, enabled: false),
        ])
        let rules = p.rules(of: 1)
        #expect(rules.map(\.id) == ["allow-anthropic-web-search", "hold-anthropic-web-fetch", "no-code-execution"])
        #expect(rules.map(\.extension) == ["anthropic", "anthropic", ""])
        #expect(rules.map(\.tool) == [.versionedPrefix("web_search_"), .versionedPrefix("web_fetch_"), .versionedPrefix("code_execution_")])
        #expect(rules.allSatisfy { $0.isToolRule && $0.method.isEmpty && $0.path.isEmpty })
        #expect(rules[2] == Rule(
            id: "no-code-execution", action: .deny, host: "api.anthropic.com", reason: "No running code at Anthropic",
            tool: .versionedPrefix("code_execution_")))
    }

    @Test func theEventsOfExtensionsDecode() throws {
        let events = try FollowResult.decodeEvents(fixture("extension_events.json")).map(\.event)
        #expect(events.map(\.kind) == [.ruleAdded, .ruleAdded, .extensionRow, .ruleAdded, .extensionRow, .extensionRow, .extensionRowRemoved])
        #expect(events[2] == .extensionRow(ExtensionRow(computer: 1, id: "anthropic", digest: Self.anthropicDigest, enabled: true)))
        #expect(events[5] == .extensionRow(ExtensionRow(computer: 1, id: "fixture", digest: Self.fixtureDigest, enabled: false)))
        #expect(events[6] == .extensionRowRemoved(computer: 1, id: "fixture"))
        guard case .ruleAdded(let row) = events[1] else {
            Issue.record("not a rule added")
            return
        }
        #expect(row.rule.extension == "anthropic" && row.rule.action == .hold && row.rule.tool == .versionedPrefix("web_fetch_"))
        #expect(!row.rule.reason.isEmpty)
    }

    @Test func thePanelListDecodes() throws {
        let list = try RavineJSON.decodeText(PanelList.self, from: fixture("panels_list.json"))
        #expect(list.panels.map(\.panel) == ["anthropic-traffic", "openai-responses-traffic", "openai-chat-traffic", "google-traffic"])
        #expect(list.panels.allSatisfy { $0.where == .traffic && $0.refused == nil && $0.title != nil })
        // A panel whose spec is refused names why, and no screen.
        let refused = try RavineJSON.decodeText(PanelListRow.self, from: json(
            #"{"extension":"x","panel":"a.json","title":null,"where":null,"refused":"MissingFile"}"#))
        #expect(refused.refused == "MissingFile" && refused.where == nil && refused.title == nil)
        for bad in [
            #"{"extension":"x","panel":"a","title":"A","where":"traffic","refused":"MissingFile"}"#,
            #"{"extension":"x","panel":"a","title":null,"where":null,"refused":null}"#,
            #"{"extension":"x","panel":"a","title":"A","where":"elsewhere","refused":null}"#,
        ] {
            #expect(throws: RavineError.self, "\(bad)") { try RavineJSON.decodeText(PanelListRow.self, from: json(bad)) }
        }
    }

    @Test func aPanelOverRecordedModelCallsDecodes() throws {
        let view = try RavineJSON.decodeText(PanelView.self, from: fixture("panels_show.json"))
        #expect(view.id == "anthropic-traffic" && view.title == "Anthropic calls" && view.where == .traffic && view.rows == .calls)
        #expect(view.counted == 2 && view.skipped == 0 && view.callsSplit == 0 && view.read > 0)
        #expect(view.widgets.map(\.id) == ["totals", "tools", "models", "stops", "recent"])
        guard case .summary(let totals) = view.widgets[0], case .summary(let tools) = view.widgets[1],
              case .table(let models) = view.widgets[2], case .table(let stops) = view.widgets[3],
              case .list(let recent) = view.widgets[4]
        else {
            Issue.record("the widgets are not a panel's")
            return
        }
        #expect(totals.items.map(\.id) == ["calls", "input", "cache-read", "cache-write", "output"])
        #expect(totals.items.map(\.value) == [.int(2), .int(1300), .int(0), .int(0), .int(360)])
        #expect(totals.items.allSatisfy { $0.unpriced == nil })
        #expect(tools.items.map(\.value) == [.int(1), .int(0), .int(1), .int(0), .int(0)])
        #expect(models.columns.map(\.id) == ["model", "calls", "input", "cache-read", "output", "provider-calls"])
        #expect(models.rows == [
            [.string("claude-fable-5-2-20261101"), .int(1), .int(1200), .int(0), .int(340), .int(1)],
            [.string("claude-sonnet-5-5"), .int(1), .int(100), .int(0), .int(20), .int(0)],
        ])
        #expect(models.groups == 2 && !models.truncated)
        #expect(stops.rows == [[.string("end_turn"), .int(1)], [.string("tool_use"), .int(1)]])
        #expect(recent.columns.map(\.label) == ["Model", "Input", "Output", "Stop", "Error"] && recent.columns.allSatisfy { $0.id == nil })
        #expect(recent.rows.map { $0.last } == [.null, .null])
        #expect(recent.seen == 2 && !recent.truncated)
    }

    @Test func aWidgetOfAnotherKindIsRefused() {
        #expect(throws: RavineError.self) {
            try RavineJSON.decodeText(PanelWidget.self, from: json(#"{"kind":"chart","id":"x"}"#))
        }
        // A sum priced from a table says how many rows found no price.
        let priced = try? RavineJSON.decodeText(PanelWidget.self, from: json(
            #"{"kind":"summary","items":[{"label":"Cost","value":1.5,"unpriced":3}]}"#))
        #expect(priced == .summary(PanelSummaryWidget(id: nil, items: [.init(id: nil, label: "Cost", value: .double(1.5), unpriced: 3)])))
    }

    @Test func theToolMatchesAreTheHeadersNumbers() {
        #expect(ToolMatch.none.rawCode == 1 && ToolMatch.any.rawCode == 2)
        #expect(ToolMatch.equals("x").rawCode == 3 && ToolMatch.versionedPrefix("x").rawCode == 4)
        #expect(ToolMatch.any.kind.isEmpty && ToolMatch.versionedPrefix("web_").kind == "web_")
        #expect(PanelWhere.allCases.map(\.rawCode) == [1, 2, 3])
    }
}
