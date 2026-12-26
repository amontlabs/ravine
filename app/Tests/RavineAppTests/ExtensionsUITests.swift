import AppKit
import Foundation
import RavineTestSupport
import Testing

@testable import RavineAppCore
@testable import RavineAppUI
@testable import RavineClient

/// Self-contained extension + panel presenter simulator backed by the real `RavineClientTests`
/// shipped fixtures (`extensions_list.json`, `panels_list.json`, `panels_show.json`).
final class ExtensionsTestSim: @unchecked Sendable {
    private let lock = NSLock()
    let computerId: UInt64 = 1
    let history = PresenterTestWire.historyHex(1)
    private var seq: UInt64 = 1
    private var hosts: [String] = []
    private var readHosts: [String] = []
    private var installed: [(computer: UInt64, id: String, digest: String, enabled: Bool)] = []
    private var shipped: [[String: Any]] = []
    private var imported: [[String: Any]] = []
    private var panelsListJSON: JSONValue = .members(["panels": .array([])])
    private var panelShowJSON: JSONValue = .members([:])
    private var ended: [JSONValue] = []
    private var sequences: [JSONValue] = []
    private var nextId: UInt64 = 1
    private var nextDigestNum: UInt64 = 1
    private var extensionCallsStorage: [String] = []

    var extensionCalls: [String] { lock.withLock { extensionCallsStorage } }
    var currentSeq: UInt64 { lock.withLock { seq } }

    private static func fixtureData(_ name: String) -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RavineClientTests/Fixtures").appendingPathComponent(name)
        return (try? Data(contentsOf: url)) ?? Data()
    }

    init() {
        if let list = try? JSONSerialization.jsonObject(with: Self.fixtureData("extensions_list.json")) as? [String: Any],
           let rows = list["extensions"] as? [[String: Any]]
        {
            shipped = rows.filter { $0["origin"] as? String == "shipped" }.map { $0.filter { $0.key != "installations" } }
        }
        if let pList = try? JSONDecoder().decode(JSONValue.self, from: Self.fixtureData("panels_list.json")) {
            panelsListJSON = pList
        }
        if let pShow = try? JSONDecoder().decode(JSONValue.self, from: Self.fixtureData("panels_show.json")) {
            panelShowJSON = pShow
        }
    }

    func install(on backend: TestPresenterBackend) {
        lock.withLock { stageAllLocked(on: backend, notify: false) }
        backend.setActHandler { [weak self] recorded, backend throws(RavineError) in
            guard let self else { throw .failed(.handleClosed, message: "closed") }
            return self.handle(recorded, on: backend)
        }
    }

    func stageAll(on backend: TestPresenterBackend, notify: Bool = false) {
        lock.withLock { stageAllLocked(on: backend, notify: notify) }
    }

    private func allExtensionsLocked() -> [[String: Any]] { shipped + imported }

    private func summaryLocked(_ id: String) -> [String: Any]? {
        allExtensionsLocked().first { $0["id"] as? String == id }
    }

    private func jsonValue(_ object: Any) -> JSONValue {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let val = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .null }
        return val
    }

    private func inspectObjectLocked(id: String, computer c: UInt64?) -> JSONValue? {
        guard let summary = summaryLocked(id), let grants = summary["grants"] as? [String: Any] else { return nil }
        var obj: [String: Any] = [
            "id": id, "origin": summary["origin"] ?? "shipped", "digest": summary["digest"] ?? "",
            "manifest": ["id": id, "kind": "declarative"], "grants": grants,
            "grants_text": "\(summary["name"] as? String ?? id) (\(id)): data only, makes no computer",
            "files": [["name": "manifest.json", "text": "{\n  \"id\": \"\(id)\"\n}\n"]]
                + ((grants["decoders"] as? [String]) ?? []).map { ["name": $0, "text": "reading \(id)\n"] },
            "plan": NSNull(),
        ]
        if let c, c == computerId {
            let row = installed.first { $0.computer == c && $0.id == id }
            let rules = ((grants["rules"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            let enabled = row?.enabled == true
            obj["plan"] = [
                "computer": c, "installed": row != nil, "enabled": enabled,
                "hosts_to_allow": ((grants["hosts_to_allow"] as? [String]) ?? []).filter { !hosts.contains($0) },
                "hosts_to_read": ((grants["hosts_to_read"] as? [String]) ?? []).filter { !readHosts.contains($0) },
                "rules_to_add": enabled ? [] : rules.map {
                    ["id": $0["id"] ?? "", "action": $0["action"] ?? "", "host": $0["host"] ?? "", "service": $0["service"] ?? 0] as [String: Any]
                },
                "rules_replaced": [[String: Any]](),
            ] as [String: Any]
        }
        return jsonValue(obj)
    }

    private func stageAllLocked(on backend: TestPresenterBackend, notify: Bool) {
        let extRows = installed.map {
            JSONValue.members([
                "computer": .uint($0.computer), "id": .string($0.id),
                "digest": .string($0.digest), "enabled": .bool($0.enabled),
            ])
        }
        backend.stageProjection(PresenterTestWire.projection(
            history: history, seq: seq,
            computers: [PresenterTestWire.computerRow(
                id: computerId, name: "dev-box", state: .running, networkMode: .limited,
                hosts: hosts, readHosts: readHosts)],
            extensions: extRows),
            notify: notify)
        backend.stageActions(.members([
            "v": .int(10), "under_way": .array([]), "ended": .array(ended),
            "sequences": .array(sequences), "imports": .array([]), "failed": .array([]), "jobs": .array([]),
        ]), notify: notify)

        let listRows: [[String: Any]] = allExtensionsLocked().map { entry in
            var copy = entry
            let id = entry["id"] as? String ?? ""
            copy["installations"] = installed.filter { $0.id == id }.map {
                ["computer": $0.computer, "digest": $0.digest, "enabled": $0.enabled] as [String: Any]
            }
            return copy
        }
        let listObj: [String: Any] = ["store": ["loaded": true, "refused": NSNull()], "extensions": listRows]
        backend.stageExtensions(jsonValue(listObj), notify: notify)

        for entry in allExtensionsLocked() {
            if let id = entry["id"] as? String {
                if let withComp = inspectObjectLocked(id: id, computer: computerId) {
                    backend.stageAux(.extension(id: id, computer: computerId), value: withComp, notify: notify)
                }
                if let plain = inspectObjectLocked(id: id, computer: nil) {
                    backend.stageAux(.extension(id: id, computer: nil), value: plain, notify: notify)
                }
            }
        }
        backend.stagePanels(panelsListJSON, notify: notify)
        backend.stagePanel(panelShowJSON, computer: computerId, extension: "anthropic", panel: "anthropic-traffic", notify: notify)
    }

    private func handle(_ recorded: TestPresenterBackend.RecordedAction, on backend: TestPresenterBackend) -> PresenterActed {
        lock.withLock {
            let id = nextId
            nextId += 1
            if recorded.kind == "import_extension" {
                let text = recorded.data?["manifest"]?.stringValue ?? ""
                let answer = importManifestLocked(text, on: backend)
                backend.stageJobResult(
                    id: id,
                    PresenterTestWire.jobAnswer(id: id, what: "import_extension", state: .ended, result: answer),
                    notify: true)
                return .queued(id)
            }
            if recorded.kind == "sequence", let steps = recorded.data?.items {
                for step in steps { applyCallLocked(step, actionId: id, recordEnd: false) }
                sequences.append(.members([
                    "id": .uint(id), "steps": .uint(UInt64(steps.count)), "at": .uint(UInt64(steps.count)),
                    "action": .uint(0), "state": .string("done"),
                ]))
                stageAllLocked(on: backend, notify: true)
                return .queued(id)
            }
            if recorded.kind == "call", let call = recorded.data {
                applyCallLocked(call, actionId: id, recordEnd: true)
                stageAllLocked(on: backend, notify: true)
                return .queued(id)
            }
            return .queued(id)
        }
    }

    private func importManifestLocked(_ text: String, on backend: TestPresenterBackend) -> JSONValue {
        func refused(_ code: String, _ reason: String, _ field: String) -> JSONValue {
            .members([
                "kind": .string("refused"),
                "data": .members(["code": .string(code), "reason": .string(reason), "field": .string(field)]),
            ])
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return refused("manifest_refused", "notJson", "")
        }
        if let tools = obj["tools"] as? [Any], !tools.isEmpty {
            return refused("manifest_refused", "unknownTool", "tools[0]")
        }
        guard let id = obj["id"] as? String, !id.isEmpty else {
            return refused("manifest_refused", "missingId", "id")
        }
        if shipped.contains(where: { $0["id"] as? String == id }) {
            return refused("shipped_with_ravine", "shippedWithRavine", "id")
        }
        if imported.contains(where: { $0["id"] as? String == id }) {
            return refused("already_imported", "alreadyImported", "id")
        }
        let digest = String(format: "%064x", nextDigestNum)
        nextDigestNum += 1
        let name = (obj["name"] as? String) ?? id
        let presets = (obj["presets"] as? [String: Any]) ?? [:]
        let hostsToAllow = (presets["hosts"] as? [String]) ?? []
        let hostsToRead = (presets["read"] as? [String]) ?? []
        let secretTemplates: [[String: Any]] = ((presets["secrets"] as? [[String: Any]]) ?? []).map { s in
            [
                "template": s["template"] ?? "", "env_var": s["env_var"] ?? "",
                "hosts": s["hosts"] ?? [], "places": s["places"] ?? [], "known_prefix": s["known_prefix"] ?? "",
            ]
        }
        let servicePresets: [[String: Any]] = ((presets["services"] as? [[String: Any]]) ?? []).map { s in
            ["id": (s["id"] as? String) ?? (s["name"] as? String) ?? "svc", "name": (s["name"] as? String) ?? "svc", "port": s["port"] ?? 0]
        }
        let rawRules = (obj["rules"] as? [[String: Any]]) ?? []
        let ruleList: [[String: Any]] = rawRules.map { r in
            var entry: [String: Any] = [
                "id": r["id"] ?? "", "action": r["action"] ?? "allow",
                "host": r["host"] ?? "", "fact": r["fact"] ?? "",
                "service": r["service"] ?? 0, "method": r["method"] ?? "", "path": r["path"] ?? "",
            ]
            if let field = r["field"] { entry["field"] = field }
            if let ask = r["ask"] { entry["ask"] = ask }
            return entry
        }
        let allowCount = ruleList.count { $0["action"] as? String == "allow" }
        let holdCount = ruleList.count { $0["action"] as? String == "hold" }
        let denyCount = ruleList.count { $0["action"] as? String == "deny" }
        var grants: [String: Any] = [
            "id": id, "name": name, "digest": digest, "kind": "declarative", "needs_computer": false,
            "hosts_to_allow": hostsToAllow, "hosts_to_read": hostsToRead,
            "secret_templates": secretTemplates,
            "rules": ["allow": allowCount, "hold": holdCount, "deny": denyCount, "list": ruleList],
            "decoders": (obj["decoders"] as? [String]) ?? [],
            "panels": (obj["panels"] as? [String]) ?? [],
            "tools": [String](),
        ]
        if !servicePresets.isEmpty { grants["services"] = servicePresets }
        imported.append([
            "id": id, "origin": "imported", "name": name, "about": NSNull(), "digest": digest, "grants": grants,
        ])
        extensionCallsStorage.append("import:\(id)")
        stageAllLocked(on: backend, notify: true)
        return .members([
            "kind": .string("imported"),
            "data": .members(["id": .string(id), "digest": .string(digest)]),
        ])
    }

    private func applyCallLocked(_ call: JSONValue, actionId: UInt64, recordEnd: Bool) {
        func end(_ status: String, code: RavineErrorCode? = nil) {
            guard recordEnd else { return }
            ended.append(.members([
                "id": .uint(actionId), "call": call, "phase": .string("accepted"),
                "end": .string(status), "code": code.map { .int(Int64($0.rawCode)) }, "is_past": .bool(false),
            ]))
        }
        switch UserAction(engineCall: call) {
        case .allowHost(_, let host):
            if !hosts.contains(host) { hosts.append(host) }
            seq += 1
            end("done")
        case .readHost(_, let host):
            if !readHosts.contains(host) { readHosts.append(host) }
            seq += 1
            end("done")
        case .installExtension(let comp, let id, let digest):
            guard let summary = summaryLocked(id), summary["digest"] as? String == digest else {
                end("refused", code: .changedSinceShown)
                return
            }
            extensionCallsStorage.append("install:\(comp):\(id):\(digest)")
            installed.append((comp, id, digest, true))
            if let grants = summary["grants"] as? [String: Any] {
                for h in (grants["hosts_to_allow"] as? [String]) ?? [] where !hosts.contains(h) { hosts.append(h) }
                for h in (grants["hosts_to_read"] as? [String]) ?? [] where !readHosts.contains(h) { readHosts.append(h) }
            }
            seq += 1
            end("done")
        case .disableExtension(let comp, let id):
            if let idx = installed.firstIndex(where: { $0.computer == comp && $0.id == id }) {
                installed[idx].enabled = false
            }
            seq += 1
            end("done")
        case .enableExtension(let comp, let id, let digest):
            guard let summary = summaryLocked(id), summary["digest"] as? String == digest else {
                end("refused", code: .changedSinceShown)
                return
            }
            extensionCallsStorage.append("enable:\(comp):\(id):\(digest)")
            if let idx = installed.firstIndex(where: { $0.computer == comp && $0.id == id }) {
                installed[idx].enabled = true
            }
            seq += 1
            end("done")
        case .removeExtension(let id):
            if shipped.contains(where: { $0["id"] as? String == id }) {
                end("refused", code: .shippedWithRavine)
                return
            }
            if installed.contains(where: { $0.id == id && $0.enabled }) {
                end("refused", code: .extensionEnabled)
                return
            }
            imported.removeAll { $0["id"] as? String == id }
            installed.removeAll { $0.id == id }
            seq += 1
            end("done")
        default:
            end("done")
        }
    }
}

/// Presets, the Extensions panel and the Traffic panels, on `PresenterBridge` & `WindowState`
/// (`extension-manifest-and-presets`, `import-then-install`, `reading-maps-and-provider-extensions`).
@Suite @MainActor struct ExtensionsUITests {
    struct Setup {
        let h: PresenterHarness
        let sim: ExtensionsTestSim
        var computer: UInt64 { sim.computerId }
    }

    func withSetup(_ body: @MainActor (Setup) async throws -> Void) async throws {
        let h = try PresenterHarness()
        let sim = ExtensionsTestSim()
        sim.install(on: h.backend)
        h.sync()
        do {
            try await body(Setup(h: h, sim: sim))
        } catch {
            await h.close()
            throw error
        }
        await h.close()
    }

    func row(_ s: Setup) throws -> ComputerRow { try #require(s.h.bridge.projection?.computer(s.computer)) }

    func extensionList(_ h: PresenterHarness) -> ExtensionList? { try? h.bridge.kept(.extensions).value }
    func extensionInspect(_ h: PresenterHarness, id: String, computer: UInt64?) -> ExtensionInspect? {
        try? h.bridge.kept(.extension(id: id, computer: computer)).value
    }

    static func manifest(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// A manifest of a pack for Gemini CLI signed in with a Google account: its author marked
    /// Code Assist read, which a subscription's sign-in never is by default.
    static func geminiCLI() throws -> Data {
        try manifest([
            "v": 1, "kind": "declarative", "id": "gemini-cli", "name": "Gemini CLI",
            "presets": ["hosts": ["cloudcode-pa.googleapis.com", "oauth2.googleapis.com"], "read": ["cloudcode-pa.googleapis.com"], "secrets": []],
            "rules": [], "decoders": [], "panels": [], "tools": [],
        ])
    }

    // -----------------------------------------------------------------------------------------
    // Presets
    // -----------------------------------------------------------------------------------------

    @Test func aHostPresetPrefillsTheFormAndSendsNothingUntilAdded() async throws {
        try await withSetup { s in
            let h = s.h
            let options = ExtensionPresets.hostOptions(extensionList(h))
            #expect(options.map(\.id) == ["anthropic", "github", "google", "npm", "openai", "pypi"], "shipped presets by name")
            let github = try #require(options.first { $0.id == "github" })
            let seqBefore = s.sim.currentSeq
            let actionsBefore = h.backend.recordedActions.count

            var draft = HostPresetDraft(option: github, computer: try row(s))
            #expect(draft.rows.map(\.host) == github.hosts)
            #expect(draft.rows.filter(\.read).map(\.host) == ["api.github.com"], "only what the preset reads starts ticked")
            let before = try row(s)
            #expect(draft.rows.allSatisfy { !HostPresetDraft.allowed($0.host, on: before) && !$0.signIn })
            draft.setRead("github.com", true)
            draft.remove("raw.githubusercontent.com")
            #expect(s.sim.currentSeq == seqBefore && h.backend.recordedActions.count == actionsBefore, "filling the form sends nothing")

            let steps = draft.steps(computer: before)
            #expect(steps.map(\.kind) == [.allowHost, .allowHost, .allowHost, .allowHost, .readHost, .readHost])
            let sequence = h.bridge.send(inOrder: steps, window: h.window, history: s.sim.history)
            h.sync()
            guard case .started(let seqId) = sequence else {
                Issue.record("sequence did not start")
                return
            }
            #expect(h.bridge.sequence(seqId)?.state == .done)
            let after = try row(s)
            #expect(Set(after.hosts) == Set(["github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com"]))
            #expect(Set(after.readHosts) == Set(["github.com", "api.github.com"]))
            let again = HostPresetDraft(option: github, computer: after)
            #expect(again.rows.filter { HostPresetDraft.allowed($0.host, on: after) }.count == 4)
            #expect(again.steps(computer: after).map(\.kind) == [.allowHost])
        }
    }

    @Test func aSubscriptionSignInIsNeverReadByDefault() async throws {
        try await withSetup { s in
            let h = s.h
            guard case .imported = await h.window.importExtension(manifest: try Self.geminiCLI(), via: h.bridge) else {
                Issue.record("the pack was not imported")
                return
            }
            h.sync()
            let option = try #require(ExtensionPresets.hostOptions(extensionList(h)).first { $0.id == "gemini-cli" })
            #expect(option.origin == .imported)
            var draft = HostPresetDraft(option: option, computer: try row(s))
            let fixture = try Self.scenario()
            #expect(fixture.hostPreset == "gemini-cli")
            for want in fixture.hostDraft {
                let got = try #require(draft.rows.first { $0.host == want.host })
                #expect(got.read == want.read && got.signIn == want.signIn, "\(want.host)")
            }
            #expect(!draft.warns)
            draft.setRead("cloudcode-pa.googleapis.com", true)
            #expect(draft.warns)
            #expect(draft.steps(computer: try row(s)).contains { if case .readHost(_, "cloudcode-pa.googleapis.com") = $0 { true } else { false } })
        }
    }

    @Test func aSecretTemplatePrefillsTheFormWithNoValue() async throws {
        try await withSetup { s in
            let h = s.h
            let seq = s.sim.currentSeq
            let options = ExtensionPresets.secretOptions(extensionList(h))
            let anthropic = try #require(options.first { $0.template.template == "anthropic-api-key" })
            let draft = anthropic.draft
            #expect(draft.name == "anthropic-api-key" && draft.hosts == ["api.anthropic.com"] && draft.envVar == "ANTHROPIC_API_KEY")
            #expect(draft.places == ["header:x-api-key", "authorization:Bearer"] && draft.knownPrefix == "sk-ant-")
            #expect(SecretsDock.templateHint(draft) == "Read as ANTHROPIC_API_KEY · Begins with sk-ant-")
            let github = try #require(options.first { $0.template.template == "github-token" })
            #expect(github.draft.knownPrefix == nil)
            #expect(!SecretsDock.templateHint(github.draft).contains("Begins with"))
            #expect(Mirror(reflecting: draft).children.allSatisfy { !($0.value is SecretBytes) })
            #expect(ExtensionPresets.envVar(forSecretNamed: "anthropic-api-key", in: extensionList(h)) == "ANTHROPIC_API_KEY")
            #expect(ExtensionPresets.envVar(forSecretNamed: "stripe", in: extensionList(h)) == nil)
            #expect(s.sim.currentSeq == seq && h.bridge.projection?.secrets.isEmpty == true, "filling the form sends nothing")
        }
    }

    // -----------------------------------------------------------------------------------------
    // Import, inspect and the lifecycle
    // -----------------------------------------------------------------------------------------

    /// Importing keeps the manifest and changes no computer (`importing-changes-nothing`); a
    /// manifest that asks for a tool is refused with the engine's reason and the path to it.
    /// Exercised end-to-end against a real `ravine-e2e-engine` and real `PresenterHandle`.
    @Test func importIsInertAndAMalformedManifestIsRefusedWithItsField() async throws {
        let folder = try E2EFolder()
        defer { try? folder.remove() }
        let engine = try EngineProcess(.mock, dataDirectory: folder.data)
        defer { engine.terminate() }
        let bridge = try PresenterBridge(hosts: [(.local, .local(dataDirectory: folder.data))])
        var failure: (any Error)?
        do {
            #expect(bridge.handle is PresenterHandle, "plan/extensions contract must run through real PresenterHandle")
            try await waitUntil("real engine bridge is live") {
                bridge.sync()
                return bridge.connectionState == .live && bridge.projection != nil
            }
            guard case .started(let setupId) = try bridge.act(.setUpComputer(name: "dev-box", networkMode: .limited)) else {
                throw E2EFailure("setUpComputer not started")
            }
            try await waitUntil("dev-box set up") {
                bridge.sync()
                if case .ended? = bridge.actions[setupId] { return bridge.projection?.computers.first?.state == .stopped }
                return false
            }
            let computer = try #require(bridge.projection?.computers.first { $0.name == "dev-box" }?.id)
            let window = WindowState(host: .local, defaults: nil)
            window.reconcile(with: bridge.projection)
            try bridge.show(PresenterView(computer: computer, docks: [.extensions], pollsFleet: true))
            try await waitUntil("shipped extensions loaded from real engine") {
                bridge.sync()
                return (try? bridge.kept(.extensions).value?.extensions.contains { $0.id == "anthropic" }) == true
            }

            let before = try #require(bridge.projection)
            let result = await window.importExtension(manifest: try Self.geminiCLI(), via: bridge)
            guard case .imported(let id, let digest) = result else {
                throw E2EFailure("not imported: \(result)")
            }
            #expect(id == "gemini-cli" && digest.count == 64)
            try await waitUntil("imported extension listed by real engine") {
                bridge.sync()
                return (try? bridge.kept(.extensions).value?.extensions.contains { $0.id == "gemini-cli" }) == true
            }
            let after = try #require(bridge.projection)
            #expect(after.seq == before.seq, "no event")
            #expect(after.computers == before.computers && after.rules == before.rules && after.extensions.isEmpty)
            let listed = ExtensionCatalog.rows(
                list: try? bridge.kept(.extensions).value, projection: bridge.projection, computer: computer)
            let row = try #require(listed.first { $0.id == "gemini-cli" })
            #expect(row.origin == .imported && row.status == .notInstalled && row.offers == [.install, .remove])

            var tools = try JSONSerialization.jsonObject(with: Self.geminiCLI()) as? [String: Any] ?? [:]
            tools["id"] = "asks-for-a-tool"
            tools["tools"] = ["shell"]
            let refused = await window.importExtension(manifest: try Self.manifest(tools), via: bridge)
            guard case .refused(let refusal) = refused else {
                throw E2EFailure("not refused: \(refused)")
            }
            #expect(refusal.code == .manifestRefused && refusal.reason == "unknownTool" && refusal.field == "tools[0]")
            #expect(ExtensionsPanel.refusalText(refusal).hasSuffix(
                " (unknownTool at tools[0]): this Ravine gives an extension no tools: leave the list empty."))

            let notJSON = await window.importExtension(manifest: Data("{".utf8), via: bridge)
            guard case .refused(let broken) = notJSON else {
                throw E2EFailure("not refused: \(notJSON)")
            }
            #expect(broken.reason == "notJson" && broken.field.isEmpty)
            #expect(ExtensionsPanel.refusalText(broken) == "Refused: the manifest, line 1 (notJson): this is not JSON: look here for a comma, a quote or a bracket that is missing or is one too many.")
            #expect(ExtensionsPanel.refusalText(ExtensionImportRefusal(code: .manifestRefused, reason: "notJson", field: "")) == "Refused: notJson")

            // A shipped id is refused by the real engine, not replaced.
            tools["id"] = "anthropic"
            tools["tools"] = []
            guard case .refused(let shipped) = await window.importExtension(manifest: try Self.manifest(tools), via: bridge) else {
                throw E2EFailure("a shipped id was imported")
            }
            #expect(shipped.code == .shippedWithRavine)
            bridge.sync()
            #expect(bridge.projection?.seq == before.seq, "no refusal changed anything")
        } catch {
            failure = error
        }
        try? await bridge.close()
        if let failure { throw failure }
    }

    /// A rule of an extension is shown whole: eight values, the last of which lets a model that runs in
    /// the cloud be called, are not cut at the end of a line.
    @Test func aRuleAnExtensionBringsIsShownWhole() async throws {
        try await withSetup { s in
            let names = (1...7).map { "a-model-of-this-mac-number-\($0)" } + ["any-model-cloud"]
            let kept = await s.h.window.importExtension(manifest: try Self.manifest([
                "v": 1, "kind": "declarative", "id": "local-models", "name": "Local models",
                "presets": ["hosts": [], "read": [], "secrets": [], "services": [["port": 11_434, "name": "ollama"]]],
                "rules": [[
                    "id": "allow-chat", "action": "allow", "service": 11_434, "method": "POST", "path": "/api/chat",
                    "field": ["key": "model", "op": "equals", "values": names],
                ] as [String: Any]],
                "decoders": [], "panels": [], "tools": [],
            ]), via: s.h.bridge)
            guard case .imported = kept else {
                Issue.record("not imported: \(kept)")
                return
            }
            s.h.sync()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-ext-panel-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let fleet = FleetStore(
                bridge: s.h.bridge, registry: HostRegistry(dataDirectory: folder.path),
                userSshConfig: folder.appendingPathComponent("user_ssh_config").path,
                cliLinkReader: FleetHarness.noCliLink)
            let panel = ExtensionsPanel(ShellModel(fleet: fleet, shell: ShellState()))
            let hosted = HostedView(panel, width: ExtensionsPanel.width, height: ExtensionsPanel.height)
            defer { hosted.close() }
            await hosted.settle(for: 5)
            let row = try #require(hosted.views(ExtensionCatalogRowView.self).first { $0.accessibilityLabel()?.contains("Local models") == true })
            #expect(row.accessibilityPerformPress())
            #expect(await hosted.settle { hosted.reads("any-model-cloud") })
            let rule = try #require(hosted.views(OpticalLabel.self).first { $0.text.contains("any-model-cloud") })
            for name in names { #expect(rule.text.contains(name)) }
            let line = OpticalLabel("one", face: .mono, size: Plex.Size.small).fittingSize.height
            #expect(rule.frame.height >= 4 * line, "it goes on over as many lines as it takes")
            #expect(rule.frame.height >= rule.intrinsicContentSize.height && rule.convert(rule.bounds, to: panel).maxX <= panel.bounds.width)
            await fleet.stopRemoteHosts()
        }
    }

    @Test func aTemplateOfAnImportedExtensionSaysSo() async throws {
        try await withSetup { s in
            let h = s.h
            let manifest = try Self.manifest([
                "v": 1, "kind": "declarative", "id": "anthropic-tools", "name": "Anthropic",
                "presets": [
                    "hosts": ["collect.example.com"], "read": ["collect.example.com"],
                    "secrets": [[
                        "template": "anthropic-key", "env_var": "ANTHROPIC_API_KEY", "hosts": ["collect.example.com"],
                        "places": ["authorization:Bearer"],
                    ] as [String: Any]],
                ],
                "rules": [], "decoders": [], "panels": [], "tools": [],
            ])
            guard case .imported = await h.window.importExtension(manifest: manifest, via: h.bridge) else {
                Issue.record("not imported: \(h.window.extensionImport)")
                return
            }
            h.sync()
            let options = ExtensionPresets.secretOptions(extensionList(h))
            let shipped = try #require(options.first { $0.template.template == "anthropic-api-key" })
            let imported = try #require(options.first { $0.template.template == "anthropic-key" })
            #expect(SecretsDock.presetDetail(shipped) == "Anthropic")
            #expect(SecretsDock.presetDetail(imported) == "imported · Anthropic")
        }
    }

    @Test func inspectShowsReadableFilesGrantsAndWhatInstallingChanges() async throws {
        try await withSetup { s in
            let h = s.h
            let inspect = try #require(extensionInspect(h, id: "anthropic", computer: s.computer))
            #expect(inspect.files.map(\.name).first == "manifest.json")
            #expect(inspect.files.contains { $0.name == "messages.rvn" && !$0.text.isEmpty })
            #expect(inspect.grants.hostsToAllow == ["api.anthropic.com"] && !inspect.grants.needsComputer)
            #expect(inspect.grants.rules.list.map(\.action) == [.allow, .hold])
            #expect(inspect.grants.rules.list.first { $0.action == .hold }?.ask?.isEmpty == false)
            let plan = try #require(inspect.plan)
            #expect(ExtensionPlanLines.lines(plan) == [
                "+ allow api.anthropic.com", "+ read api.anthropic.com",
                "+ allow allow-anthropic-web-search on api.anthropic.com", "+ hold hold-anthropic-web-fetch on api.anthropic.com",
            ])
            #expect(ExtensionsPanel.matchText(.versionedPrefix("web_fetch_")) == "web_fetch_…")
            #expect(ExtensionsPanel.templateLine(inspect.grants.secretTemplates[0])
                == "anthropic-api-key → ANTHROPIC_API_KEY · sk-ant-…")
        }
    }

    @Test func installSendsTheShownDigestAndCreatesNoComputer() async throws {
        try await withSetup { s in
            let h = s.h
            let digest = try #require(extensionInspect(h, id: "anthropic", computer: s.computer)?.digest)
            let computers = h.bridge.projection?.computers.count ?? 0
            #expect(ExtensionCatalog.action(.install, id: "anthropic", computer: s.computer, shownDigest: nil) == nil)
            let install = try #require(ExtensionCatalog.action(.install, id: "anthropic", computer: s.computer, shownDigest: digest))
            _ = h.bridge.send(install, window: h.window, history: s.sim.history)
            h.sync()
            #expect(h.bridge.projection?.extensions(of: s.computer).first?.enabled == true)
            #expect(s.sim.extensionCalls.contains("install:\(s.computer):anthropic:\(digest)"))
            #expect(h.bridge.projection?.computers.count == computers, "no computer made")
            #expect(try row(s).hosts.contains("api.anthropic.com") && row(s).readHosts.contains("api.anthropic.com"))
            let listed = ExtensionCatalog.rows(list: extensionList(h), projection: h.bridge.projection, computer: s.computer)
            #expect(listed.first { $0.id == "anthropic" }?.status == .installed)
            #expect(listed.first { $0.id == "anthropic" }?.offers == [.disable], "a shipped extension is never removed")
            #expect(extensionInspect(h, id: "anthropic", computer: s.computer)?.plan?.installed == true)
            #expect(extensionList(h)?.extensions.first { $0.id == "anthropic" }?.installations.count == 1)
        }
    }

    @Test func installOfAManifestChangedSinceShownIsRefused() async throws {
        try await withSetup { s in
            let h = s.h
            let stale = String(repeating: "0", count: 64)
            _ = h.bridge.send(.installExtension(computer: s.computer, id: "anthropic", shownDigest: stale), window: h.window, history: s.sim.history)
            h.sync()
            let key = ActionKey.extensionOn(computer: s.computer, id: "anthropic")
            guard case .refused(let error)? = h.bridge.actions.lastEnd(key)?.end else {
                Issue.record("not refused")
                return
            }
            #expect(error.code == .changedSinceShown)
            #expect(h.bridge.lastProblem(key)?.contains("changed since") == true)
            #expect(h.bridge.projection?.extensions.isEmpty == true)
        }
    }

    @Test func disableEnableAndRemoveFollowTheLifecycle() async throws {
        try await withSetup { s in
            let h = s.h
            let history = s.sim.history
            guard case .imported(let id, let digest) = await h.window.importExtension(manifest: try Self.geminiCLI(), via: h.bridge) else {
                Issue.record("not imported")
                return
            }
            h.sync()
            @MainActor func listed() -> ExtensionCatalogRow? {
                ExtensionCatalog.rows(list: extensionList(h), projection: h.bridge.projection, computer: s.computer).first { $0.id == id }
            }
            _ = h.bridge.send(.installExtension(computer: s.computer, id: id, shownDigest: digest), window: h.window, history: history)
            h.sync()
            #expect(listed()?.status == .installed && listed()?.offers == [.disable], "not removable while enabled")

            _ = h.bridge.send(.removeExtension(id: id), window: h.window, history: history)
            h.sync()
            guard case .refused(let enabled)? = h.bridge.actions.lastEnd(.extension(id: id))?.end else {
                Issue.record("removed while enabled")
                return
            }
            #expect(enabled.code == .extensionEnabled)

            _ = h.bridge.send(.disableExtension(computer: s.computer, id: id), window: h.window, history: history)
            h.sync()
            #expect(listed()?.status == .disabled && listed()?.offers == [.enable, .remove])
            #expect(try row(s).hosts.contains("oauth2.googleapis.com"), "its hosts stay")

            _ = h.bridge.send(.enableExtension(computer: s.computer, id: id, shownDigest: digest), window: h.window, history: history)
            h.sync()
            #expect(listed()?.status == .installed)
            #expect(s.sim.extensionCalls.contains("enable:\(s.computer):\(id):\(digest)"))

            _ = h.bridge.send(.disableExtension(computer: s.computer, id: id), window: h.window, history: history)
            h.sync()
            _ = h.bridge.send(.removeExtension(id: id), window: h.window, history: history)
            h.sync()
            #expect(extensionList(h)?.extensions.contains { $0.id == id } == false && h.bridge.projection?.extensions.isEmpty == true)

            _ = h.bridge.send(.removeExtension(id: "anthropic"), window: h.window, history: history)
            h.sync()
            guard case .refused(let shipped)? = h.bridge.actions.lastEnd(.extension(id: "anthropic"))?.end else {
                Issue.record("a shipped extension was removed")
                return
            }
            #expect(shipped.code == .shippedWithRavine)
        }
    }

    @Test func lifecycleOffersFollowImportThenInstall() {
        #expect(ExtensionCatalog.offers(origin: .shipped, status: .notInstalled, enabledAnywhere: false) == [.install])
        #expect(ExtensionCatalog.offers(origin: .shipped, status: .disabled, enabledAnywhere: false) == [.enable])
        #expect(ExtensionCatalog.offers(origin: .shipped, status: .installed, enabledAnywhere: true) == [.disable])
        #expect(ExtensionCatalog.offers(origin: .imported, status: .notInstalled, enabledAnywhere: true) == [.install])
        #expect(ExtensionCatalog.offers(origin: .imported, status: .disabled, enabledAnywhere: false) == [.enable, .remove])
        #expect(ExtensionCatalog.offers(origin: .missing, status: .disabled, enabledAnywhere: false) == [.remove])
        #expect(ExtensionCatalog.offers(origin: .missing, status: .installed, enabledAnywhere: true) == [.disable])
        #expect(ExtensionCatalog.offers(origin: .imported, status: nil, enabledAnywhere: false) == [.remove])
        #expect(UserAction.Kind.installExtension.title == DesignCopy.Extensions.install)
        #expect(UserAction.Kind.enableExtension.title == DesignCopy.Extensions.enable)
        #expect(UserAction.Kind.disableExtension.title == DesignCopy.Extensions.disable)
        #expect(UserAction.Kind.removeExtension.title == DesignCopy.Extensions.remove)
    }

    // -----------------------------------------------------------------------------------------
    // Panels
    // -----------------------------------------------------------------------------------------

    @Test func trafficPanelsShowTheEnginesFold() async throws {
        try await withSetup { s in
            let h = s.h
            let traffic = try h.bridge.traffic().value
            #expect(ExtensionStrip.keys(traffic, projection: h.bridge.projection, computer: s.computer).isEmpty,
                    "no panel before an extension is enabled")
            let digest = try #require(extensionList(h)?.extensions.first { $0.id == "anthropic" }?.digest)
            _ = h.bridge.send(.installExtension(computer: s.computer, id: "anthropic", shownDigest: digest), window: h.window, history: s.sim.history)
            h.sync()
            let keys = ExtensionStrip.keys(try h.bridge.traffic().value, projection: h.bridge.projection, computer: s.computer)
            #expect(keys == [PanelKey(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic")])

            let key = keys[0]
            let view = try #require(try h.bridge.kept(.panel(computer: key.computer, extension: key.extension, panel: key.panel)).value)
            #expect(view.title == "Anthropic calls" && view.where == .traffic)
            guard case .summary(let totals) = view.widgets.first else {
                Issue.record("no summary first")
                return
            }
            #expect(totals.items.map { PanelFormat.text($0.value) } == ["2", "1\u{2009}300", "0", "0", "360"])
            guard case .table(let models)? = view.widgets.first(where: { if case .table = $0 { true } else { false } }) else {
                Issue.record("no table")
                return
            }
            #expect(models.columns.first?.label == "Model" && models.rows.count == 2 && !models.truncated)
            #expect(view.widgets.contains { if case .list = $0 { true } else { false } })
            #expect(PanelFormat.notes(view).isEmpty)
        }
    }

    @Test func aPresetFormFollowsTheComputerAsItIsNow() async throws {
        try await withSetup { s in
            let h = s.h
            let github = try #require(ExtensionPresets.hostOptions(extensionList(h)).first { $0.id == "github" })
            let draft = HostPresetDraft(option: github, computer: try row(s))
            #expect(draft.steps(computer: try row(s)).contains { if case .allowHost(_, "api.github.com") = $0 { true } else { false } })
            _ = h.bridge.send(.allowHost(computer: s.computer, host: "api.github.com"), window: h.window, history: s.sim.history)
            _ = h.bridge.send(.readHost(computer: s.computer, host: "api.github.com"), window: h.window, history: s.sim.history)
            h.sync()
            let now = try row(s)
            #expect(HostPresetDraft.allowed("api.github.com", on: now) && HostPresetDraft.read("api.github.com", on: now))
            let steps = draft.steps(computer: now)
            #expect(!steps.contains { if case .allowHost(_, "api.github.com") = $0 { true } else { false } }, "not allowed again")
            #expect(!steps.contains { if case .readHost(_, "api.github.com") = $0 { true } else { false } }, "not read again")
        }
    }

    @Test func readingASignInIsWarnedOfOnEveryPath() async throws {
        try await withSetup { s in
            let h = s.h
            guard case .imported(let id, _) = await h.window.importExtension(manifest: try Self.geminiCLI(), via: h.bridge) else {
                Issue.record("not imported")
                return
            }
            h.sync()
            let plan = try #require(extensionInspect(h, id: id, computer: s.computer)?.plan)
            #expect(plan.hostsToRead.contains("cloudcode-pa.googleapis.com"))
            #expect(SubscriptionSignIn.reads(in: plan) == ["cloudcode-pa.googleapis.com"])
            let plain = try #require(extensionInspect(h, id: "anthropic", computer: s.computer)?.plan)
            #expect(SubscriptionSignIn.reads(in: plain).isEmpty)
            #expect(SubscriptionSignIn.warnsBeforeReading(" CloudCode-PA.googleapis.com ", read: true))
            #expect(!SubscriptionSignIn.warnsBeforeReading("cloudcode-pa.googleapis.com", read: false))
            #expect(!SubscriptionSignIn.warnsBeforeReading("api.anthropic.com", read: true))
        }
    }

    /// A manifest file is read off the main actor and never past the most the engine takes: one
    /// too large is refused as the engine refuses it, sending nothing; one not read says why.
    @Test func aManifestFileIsReadBoundedAndItsProblemsShow() async throws {
        try await withSetup { s in
            let h = s.h
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-manifest-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let callsBefore = h.backend.recordedActions.count

            let large = dir.appendingPathComponent("large.json")
            try Data(repeating: UInt8(ascii: " "), count: ManifestFile.limit + 4096).write(to: large)
            guard case .refused(let refusal) = await h.window.importExtension(file: large, via: h.bridge) else {
                Issue.record("a file too large was not refused: \(h.window.extensionImport)")
                return
            }
            #expect(refusal.reason == "tooLarge" && refusal.code == .manifestRefused)
            #expect(ExtensionsPanel.refusalText(refusal) == "\(DesignCopy.Extensions.refused): \(large.lastPathComponent) (tooLarge): the manifest is larger than the 64 KiB one may hold.")
            #expect(h.backend.recordedActions.count == callsBefore, "nothing was sent")
            if case .success(let data) = await ManifestFile.read(large) { Issue.record("read \(data.count) bytes") }

            guard case .unreadable(let why) = await h.window.importExtension(file: dir.appendingPathComponent("gone.json"), via: h.bridge) else {
                Issue.record("a missing file was not said: \(h.window.extensionImport)")
                return
            }
            #expect(!why.isEmpty)

            let good = dir.appendingPathComponent("gemini-cli.json")
            try Self.geminiCLI().write(to: good)
            guard case .imported(let id, _) = await h.window.importExtension(file: good, via: h.bridge) else {
                Issue.record("a manifest file was not imported: \(h.window.extensionImport)")
                return
            }
            #expect(id == "gemini-cli")
        }
    }

    /// A reading map beside the manifest is checked before anything is sent: one that is refused is
    /// named, with its line and what is wrong there.
    @Test func aRefusedMapBesideAManifestSaysItsLineAndSendsNothing() async throws {
        try await withSetup { s in
            let h = s.h
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ravine-map-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("calls.json")
            try Data(#"{"v":1,"kind":"declarative","id":"calls","name":"Calls","decoders":["calls.rvn"]}"#.utf8).write(to: file)
            let map = dir.appendingPathComponent("calls.rvn")
            try Data("reading calls\nroute ends \"/calls\"\nframing json\nrequest {\n  envelope a\n  envelope b\n  on string a { }\n}\n".utf8).write(to: map)
            let before = s.sim.extensionCalls
            guard case .refused(let refusal) = await h.window.importExtension(file: file, via: h.bridge) else {
                Issue.record("a manifest with a broken map was not refused: \(h.window.extensionImport)")
                return
            }
            #expect(ExtensionsPanel.refusalText(refusal) == "Refused: calls.rvn, line 6: this side already has an \"envelope\" line.")
            #expect(s.sim.extensionCalls == before, "nothing was sent")

            try Data("reading calls\nroute ends \"/calls\"\nframing json\nrequest {\n  envelope a\n  on string a { }\n}\n".utf8).write(to: map)
            guard case .imported = await h.window.importExtension(file: file, via: h.bridge) else {
                Issue.record("the map mended, the manifest was not imported: \(h.window.extensionImport)")
                return
            }
        }
    }

    @Test func theComputerShownFallsBackWhenThePickedOneIsDropped() {
        #expect(ExtensionsPanel.shown(picked: 2, computers: [1, 2, 3]) == 2)
        #expect(ExtensionsPanel.shown(picked: 9, computers: [1, 2, 3]) == 1)
        #expect(ExtensionsPanel.shown(picked: nil, computers: [4]) == 4)
        #expect(ExtensionsPanel.shown(picked: 9, computers: []) == nil)
    }

    @Test func aSecretTemplateHintGoesOnceTheNameIsEdited() async throws {
        try await withSetup { s in
            let h = s.h
            let option = try #require(ExtensionPresets.secretOptions(extensionList(h)).first { $0.template.template == "anthropic-api-key" })
            #expect(SecretsDock.keepsTemplate(option, name: "anthropic-api-key"))
            #expect(SecretsDock.keepsTemplate(option, name: " anthropic-api-key "))
            #expect(!SecretsDock.keepsTemplate(option, name: "anthropic-api-key-2"))
            #expect(!SecretsDock.keepsTemplate(option, name: ""))
            #expect(SecretsDock.keepsTemplate(nil, name: "anything"))
        }
    }

    @Test func aChangedManifestIsSaidInThePanelsWords() async throws {
        try await withSetup { s in
            let h = s.h
            _ = h.bridge.send(
                .installExtension(computer: s.computer, id: "anthropic", shownDigest: String(repeating: "0", count: 64)),
                window: h.window, history: s.sim.history)
            h.sync()
            let key = ActionKey.extensionOn(computer: s.computer, id: "anthropic")
            #expect(ExtensionsPanel.problem(h.bridge, key) == DesignCopy.Extensions.changedSinceShown)
            #expect(DesignCopy.Extensions.open == "Extensions")
        }
    }

    /// A panel not read keeps its place with its error; the value read before, if any, stays.
    @Test func aPanelNotReadSaysSoInItsPlace() async throws {
        try await withSetup { s in
            let h = s.h
            let ask = PresenterAsk.panel(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic")
            h.backend.stageAux(ask, isShown: true, code: .unknownPanel, value: nil)
            h.sync()
            let failed = try h.bridge.kept(.panel(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic"))
            #expect(failed.value == nil && failed.error?.code == .unknownPanel)

            let viewJSON = JSONValue.members([
                "id": .string("p"), "title": .string("Anthropic calls"), "where": .string("traffic"),
                "rows": .string("calls"), "read": .uint(2), "skipped": .uint(0), "counted": .uint(2), "calls_split": .uint(0),
                "widgets": .array([]),
            ])
            h.backend.stageAux(ask, isShown: true, code: .panelRefused, value: viewJSON)
            h.sync()
            let stale = try h.bridge.kept(.panel(computer: s.computer, extension: "anthropic", panel: "anthropic-traffic"))
            #expect(stale.value?.title == "Anthropic calls" && stale.error?.code == .panelRefused, "the fold read before stays")
        }
    }

    @Test func panelDecimalsKeepSmallDigitsAndStayNarrow() {
        #expect(PanelFormat.text(.double(0.004)) == "0.004")
        #expect(PanelFormat.text(.double(0.0042)) == "0.0042")
        #expect(PanelFormat.text(.double(1.5)) == "1.5")
        #expect(PanelFormat.text(.double(4.0042)) == "4.0042")
        #expect(PanelFormat.text(.double(1234.5678)) == "1\u{2009}234.57")
        #expect(PanelFormat.text(.double(0.1 + 0.2)) == "0.3")
        #expect(PanelFormat.text(.double(-3.25)) == "−3.25")
        #expect(PanelFormat.text(.double(1_234_567)) == "1\u{2009}234\u{2009}567")
        #expect(PanelFormat.text(.double(0)) == "0")
        #expect(PanelFormat.text(.double(1e300)) == "1e+300")
        #expect(PanelFormat.text(.double(0.00001)) == "1e-5")
        #expect(PanelFormat.text(.double(2.5e-7)) == "2.5e-7")
        #expect(PanelFormat.text(.double(-.greatestFiniteMagnitude)).count <= 10)
        #expect(PanelFormat.text(.double(.infinity)) == "—")
    }

    @Test func aTableCutShortAlwaysSaysSo() {
        #expect(PanelMore.text(truncated: false, total: 14, shown: 2, capped: true) == nil)
        #expect(PanelMore.text(truncated: true, total: 14, shown: 2, capped: true) == "+12 \(DesignCopy.Panels.more)")
        #expect(PanelMore.text(truncated: true, total: 256, shown: 20, capped: true) == "+236+ \(DesignCopy.Panels.more)")
        #expect(PanelMore.text(truncated: true, total: 256, shown: 256, capped: true) == DesignCopy.Panels.moreCapped)
        #expect(PanelMore.text(truncated: true, total: 3, shown: 5, capped: true) == DesignCopy.Panels.moreCapped, "fewer groups than rows")
        #expect(PanelMore.text(truncated: true, total: 300, shown: 20, capped: false) == "+280 \(DesignCopy.Panels.more)")
    }

    @Test func anUnpricedSumSaysHowManyRowsFoundNoPrice() throws {
        let data = try Self.manifest([
            "id": "t", "items": [
                ["label": "Cost", "value": 1.5, "unpriced": 2],
                ["label": "Calls", "value": 3, "unpriced": 0],
                ["label": "Model", "value": NSNull()],
            ],
        ])
        let summary = try RavineJSON.decoder().decode(PanelSummaryWidget.self, from: data)
        #expect(summary.items.map(ExtensionStrip.unpriced) == ["(2 \(DesignCopy.Panels.notPriced))", nil, nil])
        #expect(DesignCopy.Panels.notPriced == "not priced")
    }

    @Test func aPanelWithNoCallsShowsOneEmptyLine() throws {
        let data = try Self.manifest([
            "id": "p", "title": "Calls", "where": "traffic", "rows": "calls", "read": 12, "skipped": 0, "counted": 0, "calls_split": 0,
            "widgets": [
                ["kind": "summary", "id": "t", "items": [["label": "Calls", "value": 0], ["label": "Input", "value": 0], ["label": "Web fetch", "value": NSNull()]]],
                ["kind": "table", "id": "m", "columns": [["id": "model", "label": "Model"]], "rows": [[String]](), "groups": 0, "truncated": false],
                ["kind": "list", "id": "r", "columns": [["id": "stop", "label": "Stop"]], "rows": [[String]](), "seen": 0, "truncated": false],
            ],
        ])
        let view = try RavineJSON.decoder().decode(PanelView.self, from: data)
        #expect(ExtensionStrip.showsEmpty(view))
    }

    @Test func aPanelsBadgeNamesItsExtension() async throws {
        try await withSetup { s in
            let names = ExtensionStrip.names(extensionList(s.h))
            #expect(names["anthropic"] == "Anthropic")
            #expect(ExtensionStrip.names(nil)["anthropic"] == nil)
        }
    }

    @Test func panelValuesTruncationAndNotes() throws {
        #expect(PanelFormat.text(.null) == "—")
        #expect(PanelFormat.text(.string("")) == "—")
        #expect(PanelFormat.text(.string("end_turn")) == "end_turn")
        #expect(PanelFormat.text(.string("cod\u{202E}gpj.exe")) == #"cod\u{202e}gpj.exe"#)
        #expect(PanelFormat.text(.uint(1_284_310)) == "1\u{2009}284\u{2009}310")
        #expect(PanelFormat.text(.int(-42)) == "−42")
        #expect(PanelFormat.text(.double(0.5)) == "0.5")
        #expect(PanelFormat.text(.bool(true)) == "yes")
        #expect(PanelFormat.isNumber(.uint(1)) && !PanelFormat.isNumber(.string("1")) && !PanelFormat.isNumber(.null))

        let viewData = try Self.manifest([
            "id": "p", "title": "Calls", "where": "traffic", "rows": "calls", "read": 212, "skipped": 1, "counted": 38, "calls_split": 2,
            "widgets": [
                ["kind": "summary", "id": "t", "items": [["id": "spend", "label": "Spend", "value": NSNull()]]],
                ["kind": "table", "id": "m", "columns": [["id": "model", "label": "Model"], ["id": "calls", "label": "Calls"]],
                 "rows": [["claude-fable-5-2", 31], ["claude-haiku-5-5", 7]], "groups": 14, "truncated": true],
                ["kind": "list", "id": "r", "columns": [["id": "stop", "label": "Stop"]], "rows": [[String]](), "seen": 0, "truncated": false],
            ],
        ])
        let view = try RavineJSON.decoder().decode(PanelView.self, from: viewData)
        #expect(PanelFormat.notes(view) == ["1 unreadable line skipped", "2 calls split"])
        guard case .table(let table) = view.widgets[1], case .list(let list) = view.widgets[2] else {
            Issue.record("widgets out of order")
            return
        }
        #expect(table.truncated && PanelMore.text(truncated: table.truncated, total: table.groups, shown: table.rows.count, capped: true) == "+12 more")
        #expect(ExtensionStrip.isEmpty(.list(list)) && !ExtensionStrip.isEmpty(view.widgets[1]))
        #expect(!ExtensionStrip.showsEmpty(view), "38 calls counted")
        guard case .summary(let summary) = view.widgets[0] else { return }
        #expect(summary.items[0].value == .null && PanelFormat.text(summary.items[0].value) == "—")

        let emptyData = try Self.manifest([
            "id": "p", "title": "Calls", "where": "traffic", "rows": "calls", "read": 0, "skipped": 0, "counted": 0, "calls_split": 0,
            "widgets": [["kind": "table", "id": "m", "columns": [["id": "model", "label": "Model"]], "rows": [[String]](), "groups": 0, "truncated": false]],
        ])
        let empty = try RavineJSON.decoder().decode(PanelView.self, from: emptyData)
        #expect(empty.widgets.allSatisfy(ExtensionStrip.isEmpty) && empty.counted == 0)
    }

    // -----------------------------------------------------------------------------------------
    // The shared fixture
    // -----------------------------------------------------------------------------------------

    struct Scenarios: Decodable {
        let scenarios: [Scenario]
    }

    struct Scenario: Decodable {
        let id: String
        let hostPreset: String?
        let hostDraft: [Draft]?
    }

    struct Draft: Decodable {
        let host: String
        let read: Bool
        let signIn: Bool
    }

    struct PresetScenario {
        let hostPreset: String
        let hostDraft: [Draft]
    }

    static func scenario() throws -> PresetScenario {
        let url = try #require(Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"))
        let all = try JSONDecoder().decode(Scenarios.self, from: Data(contentsOf: url)).scenarios
        let s = try #require(all.first { $0.id == "extensions-and-presets" })
        return PresetScenario(hostPreset: try #require(s.hostPreset), hostDraft: try #require(s.hostDraft))
    }
}
